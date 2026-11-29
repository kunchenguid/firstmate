#!/usr/bin/env bash
# Behavior tests for both native session-open tiers: the nudge wrapper that
# only asks the agent to take the helm, and the run wrapper that takes it.
#
# The run-wrapper cases drive the REAL bin/fm-session-start.sh against a
# throwaway home, so they prove routing by the digest that actually appears,
# not by inspecting the wrapper's source. docs/sessionstart-nudge.md owns the
# tier assignment and the source table these pin.
set -u

# Run the whole suite beneath one long-lived fixture harness, matching the real
# lifecycle in which startup and later clear/compact hooks share one harness
# ancestor. This also prevents a developer's ambient harness from making the
# portable regression pass locally while failing on a harness-free CI runner.
if [ "${FM_SESSIONSTART_TEST_HARNESS:-0}" != 1 ]; then
  HARNESS_FIXTURE=$(mktemp -d "${TMPDIR:-/tmp}/fm-sessionstart-harness.XXXXXX") || exit 1
  ln -s /bin/bash "$HARNESS_FIXTURE/codex" || exit 1
  # shellcheck disable=SC2016 # Expand in the fixture shell, not this parent.
  FM_SESSIONSTART_TEST_HARNESS=1 "$HARNESS_FIXTURE/codex" \
    -c '"$@"; rc=$?; :; exit "$rc"' _ "$0" "$@"
  HARNESS_STATUS=$?
  rm -rf "$HARNESS_FIXTURE"
  exit "$HARNESS_STATUS"
fi

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset NO_MISTAKES_GATE

TMP_ROOT=$(fm_test_tmproot fm-sessionstart-nudge)
NUDGE="$ROOT/bin/fm-sessionstart-nudge.sh"
RUN="$ROOT/bin/fm-sessionstart-run.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-operational-input.sh"
NUDGE_TEXT="Run \`bin/fm-session-start.sh\` now, exactly once, before executing any other instructions."
fm_operational_input_encode session-start "$NUDGE_TEXT" NUDGE_LINE \
  || fail "could not construct expected session-start nudge"
fm_git_identity fmtest fmtest@example.invalid

make_primary() {
  local dir=$1
  mkdir -p "$dir/bin" "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
}

run_nudge() {
  local root=$1
  FM_GATE_REFUSE_BYPASS=0 FM_ROOT_OVERRIDE="$root" FM_HOME="$root" "$NUDGE"
}

expect_silent_zero() {
  local label=$1
  shift
  local out status=0
  out=$("$@" 2>&1) || status=$?
  expect_code 0 "$status" "$label must exit 0"
  [ -z "$out" ] || fail "$label must be silent, got: $out"
}

test_genuine_primary_nudges() {
  local root="$TMP_ROOT/primary" out prefix_hex status=0
  make_primary "$root"
  out=$(run_nudge "$root") || status=$?
  expect_code 0 "$status" "genuine primary nudge"
  [ "$out" = "$NUDGE_LINE" ] || fail "genuine primary printed unexpected output: $out"
  prefix_hex=$(printf '%s' "$out" | head -c 3 | od -An -tx1 | tr -d ' \n')
  [ "$prefix_hex" = e281a3 ] || fail "genuine primary nudge lost its U+2063 operational marker: $prefix_hex"
  pass "fm-sessionstart-nudge: a genuine primary gets one explicitly marked instruction line"
}

test_gate_env_is_silent() {
  local root="$TMP_ROOT/gate-env"
  make_primary "$root"
  expect_silent_zero "gate env nudge" env NO_MISTAKES_GATE=1 FM_GATE_REFUSE_BYPASS=0 \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$root" "$NUDGE"
  pass "fm-sessionstart-nudge: NO_MISTAKES_GATE is silent"
}

test_gate_common_dir_is_silent() {
  local source="$TMP_ROOT/gate-source" bare="$TMP_ROOT/.no-mistakes/repos/gate.git"
  local root="$TMP_ROOT/gate-worktree"
  fm_git_init_commit "$source"
  mkdir -p "$(dirname "$bare")"
  git clone --quiet --bare "$source" "$bare"
  git --git-dir="$bare" worktree add --quiet -b gate-test "$root" HEAD
  mkdir -p "$root/bin" "$root/state"
  : > "$root/AGENTS.md"
  printf 'gate-test\n' > "$root/.fm-secondmate-home"
  expect_silent_zero "gate common-dir nudge" env FM_GATE_REFUSE_BYPASS=0 \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$root" "$NUDGE"
  pass "fm-sessionstart-nudge: .no-mistakes gate common-dir is silent"
}

test_unmarked_linked_worktree_is_silent() {
  local base="$TMP_ROOT/worktree-base" root="$TMP_ROOT/worktree-child"
  fm_git_worktree "$base" "$root" fm/sessionstart-linked
  mkdir -p "$root/bin" "$root/state"
  : > "$root/AGENTS.md"
  expect_silent_zero "linked worktree nudge" run_nudge "$root"
  pass "fm-sessionstart-nudge: an unmarked linked task worktree is silent"
}

test_linked_secondmate_primary_nudges() {
  local base="$TMP_ROOT/secondmate-base" root="$TMP_ROOT/secondmate-home" out status=0
  fm_git_worktree "$base" "$root" fm/sessionstart-secondmate
  mkdir -p "$root/bin" "$root/state"
  : > "$root/AGENTS.md"
  printf 'sessionstart-sm\n' > "$root/.fm-secondmate-home"
  out=$(run_nudge "$root") || status=$?
  expect_code 0 "$status" "linked secondmate nudge"
  [ "$out" = "$NUDGE_LINE" ] || fail "linked secondmate printed unexpected output: $out"
  pass "fm-sessionstart-nudge: a marked linked secondmate home is a primary"
}

test_missing_state_is_silent() {
  local root="$TMP_ROOT/missing-state"
  make_primary "$root"
  rmdir "$root/state"
  expect_silent_zero "missing state nudge" run_nudge "$root"
  pass "fm-sessionstart-nudge: a checkout without state is silent"
}

test_owned_lock_is_silent() {
  local root="$TMP_ROOT/already-ran"
  make_primary "$root"
  printf '%s\n' "$$" > "$root/state/.lock"
  expect_silent_zero "owned lock nudge" run_nudge "$root"
  pass "fm-sessionstart-nudge: a lock holder in process ancestry is already run"
}

# A firstmate running inside a PID namespace - a container, or `codex sandbox` -
# holds its home lock from a harness that IS pid 1, so this hook must recognize
# that owner. The old walk rejected a lock pid of 1 outright and stopped before
# comparing pid 1, so the hook nudged a session that had already run.
# A fake ps cannot reach this path: `kill -0` is a shell builtin gating the lock
# pid, and on a host `kill -0 1` fails for an unprivileged user, so the case
# needs a real namespace where pid 1 is this user's own process.
test_namespace_pid1_lock_holder_is_silent() {
  local root="$TMP_ROOT/namespace-pid1" out status=0
  if ! command -v unshare >/dev/null 2>&1 \
    || ! unshare -rpf --mount-proc true >/dev/null 2>&1; then
    printf '# skip: unprivileged PID namespaces are unavailable here, so the namespace pid 1 lock owner is unverified\n'
    return 0
  fi
  make_primary "$root"

  # Non-vacuity: inside the same namespace, with no lock at all, the hook must
  # still produce its nudge, so silence below means the owner was recognized.
  out=$(unshare -rpf --mount-proc bash -c \
    "FM_GATE_REFUSE_BYPASS=0 FM_ROOT_OVERRIDE='$root' FM_HOME='$root' '$NUDGE'; exit \$?") || status=$?
  expect_code 0 "$status" "namespace nudge without a lock"
  [ "$out" = "$NUDGE_LINE" ] \
    || fail "the namespace fixture did not nudge without a lock, so its silence proves nothing: $out"

  printf '1\n' > "$root/state/.lock"
  status=0
  out=$(unshare -rpf --mount-proc bash -c \
    "FM_GATE_REFUSE_BYPASS=0 FM_ROOT_OVERRIDE='$root' FM_HOME='$root' '$NUDGE'; exit \$?") || status=$?
  expect_code 0 "$status" "namespace pid 1 lock nudge"
  [ -z "$out" ] \
    || fail "a lock held by the harness at namespace pid 1 was not recognized, got: $out"
  pass "fm-sessionstart-nudge: a lock holder that is pid 1 of its own namespace is already run"
}

test_opencode_plugin_delivers_exact_nudge_once() {
  local root="$TMP_ROOT/opencode-primary" out status=0
  make_primary "$root"
  cp "$ROOT/bin/fm-sessionstart-nudge.sh" "$ROOT/bin/fm-primary-scope-lib.sh" \
    "$ROOT/bin/fm-gate-refuse-lib.sh" "$ROOT/bin/fm-operational-input.sh" "$root/bin/"
  chmod +x "$root/bin/fm-sessionstart-nudge.sh"
  out=$(PLUGIN="$ROOT/.opencode/plugins/fm-primary-sessionstart-nudge.js" \
    WORKTREE="$root" EXPECTED="$NUDGE_LINE" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

const prompts = [];
const client = {
  session: {
    promptAsync: async (request) => {
      prompts.push(request.body.parts[0].text);
    },
  },
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
const hooks = await mod.FmPrimarySessionstartNudge({
  client,
  directory: process.env.WORKTREE,
  worktree: process.env.WORKTREE,
});
const event = {
  type: "session.created",
  properties: { sessionID: "session-nudge-test", info: { id: "session-nudge-test" } },
};
await hooks.event({ event });
await hooks.event({ event });
if (prompts.length !== 1) throw new Error(`expected one prompt, got ${prompts.length}`);
if (prompts[0] !== process.env.EXPECTED) throw new Error(`unexpected prompt: ${prompts[0]}`);
EOF
  ) || status=$?
  expect_code 0 "$status" "OpenCode exact nudge delivery"
  [ -z "$out" ] || fail "OpenCode exact nudge delivery printed output: $out"
  pass "OpenCode session.created delivers the exact wrapper nudge once per session"
}

# --- run tier ----------------------------------------------------------------
#
# make_run_primary builds a primary the run wrapper accepts and the REAL
# fm-session-start.sh can execute: a git repo on main so the tangle check
# behaves, plus the home directories the digest reads. The deliberately bare
# PATH keeps every bootstrap probe fast and hermetic - it reports missing tools
# instead of reaching the host's real gh/tmux/tasks-axi.
RUN_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

make_run_primary() {
  local dir=$1
  mkdir -p "$dir/bin" "$dir/state" "$dir/data" "$dir/config"
  git init -q -b main "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
}

run_hook() {  # <root> [args...]
  local root=$1
  shift
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_GATE_REFUSE_BYPASS=0 FM_ROOT_OVERRIDE="$root" FM_HOME="$root" PATH="$RUN_PATH" "$RUN" "$@"
}

run_hook_pi() {  # <root> [args...]
  local root=$1
  shift
  env -u CLAUDECODE -u GROK_AGENT PI_CODING_AGENT=true FM_PI_HARNESS=pi \
    FM_GATE_REFUSE_BYPASS=0 FM_ROOT_OVERRIDE="$root" FM_HOME="$root" PATH="$RUN_PATH" "$RUN" "$@"
}

# A Pi session's hooks run beneath its own pi process, the nearest harness
# ancestor; the suite's codex fixture sits further up, and a real codex
# ancestor outranks a Pi marker that has no pi process beneath it. pi_session
# runs one case's Pi hook calls beneath a single pi-named process, so they share
# one harness ancestor the way a real Pi session's hooks do. The trailing no-op
# keeps bash from exec-replacing that process with the case's last command.
PI_SESSION_BIN="$TMP_ROOT/pi-session/pi"
mkdir -p "${PI_SESSION_BIN%/*}"
ln -s /bin/bash "$PI_SESSION_BIN"
export RUN RUN_PATH
export -f run_hook_pi
pi_session() {  # <script> [args...]
  local script=$1
  shift
  # shellcheck disable=SC2016 # The status expands in the pi session shell.
  "$PI_SESSION_BIN" -c "$script"'; rc=$?; :; exit "$rc"' _ "$@"
}

# Every run-tier assertion keys off the digest banner, which fm-session-start.sh
# prints before the lock result, so routing is proven whether or not the lock
# was won in the test environment.
FULL_BANNER="SESSION START - "
REEMIT_BANNER="SESSION START (CONTEXT RE-EMIT) - "

test_run_startup_runs_the_full_digest() {
  local root="$TMP_ROOT/run-startup" out status=0
  make_run_primary "$root"
  out=$(run_hook "$root" --source startup </dev/null) || status=$?
  expect_code 0 "$status" "run wrapper startup"
  assert_contains "$out" "$FULL_BANNER$root" "startup did not run the full digest"
  assert_contains "$out" "lock acquired: harness pid" \
    "the portable startup fixture did not supply a real harness process"
  assert_not_contains "$out" "$REEMIT_BANNER" "startup was misrouted to a context re-emit"
  assert_not_contains "$out" "FIRSTMATE_OP" "a run-tier open also emitted the nudge instruction"
  assert_contains "$out" "NEXT STEP" "the run wrapper did not deliver a complete digest"
  pass "run wrapper: startup runs the full digest and never also nudges"
}

test_run_clear_and_compact_reemit() {
  local root out source status
  for source in clear compact; do
    root="$TMP_ROOT/run-$source"
    make_run_primary "$root"
    run_hook "$root" --source startup </dev/null >/dev/null
    assert_present "$root/state/.session-start-complete" \
      "startup did not publish the completion proof needed by $source"
    status=0
    out=$(run_hook "$root" --source "$source" </dev/null) || status=$?
    expect_code 0 "$status" "run wrapper $source"
    assert_contains "$out" "$REEMIT_BANNER$root" "$source did not re-emit the digest"
    assert_contains "$out" "are NOT repeated" "$source did not report the skipped startup sweeps"
    assert_contains "$out" "Queued wakes ARE still drained" "$source did not preserve the wake-queue drain"
    assert_not_contains "$out" "FIRSTMATE_OP" "a $source open also emitted the nudge instruction"
  done
  pass "run wrapper: clear and compact re-emit the digest without repeating startup sweeps"
}

test_pi_compact_reemit_leaves_wake_presentation_pending() {
  local root="$TMP_ROOT/pi-compact-wakes" out
  make_run_primary "$root"
  : > "$root/config/supervision-host-off"
  printf '%s\n' 'note: baseline' > "$root/state/task1.status"
  # shellcheck disable=SC2016
  pi_session '
    set -e
    root=$1
    state=$root/state
    run_hook_pi "$root" --source startup </dev/null > "$root/startup.out"
    cp "$state/.status-presentation-cursor" "$root/status.before"
    cp "$state/.task1.open-decisions-cursor" "$root/decisions.before"
    printf "%s\n" "note: captain approved the REST endpoint" \
      "needs-decision [key=api-shape]: choose response format" >> "$state/task1.status"
    printf "100\t7\tcheck\tcompact-wake\tcheck: wake retained across compaction\n" > "$state/.wake-queue"
    cp "$state/.wake-queue" "$root/queue.before"
    run_hook_pi "$root" --source compact --pi-prerequisite </dev/null > "$root/compact.out"
    cmp "$root/queue.before" "$state/.wake-queue"
    cmp "$root/status.before" "$state/.status-presentation-cursor"
    cmp "$root/decisions.before" "$state/.task1.open-decisions-cursor"
    run_hook_pi "$root" --source compact </dev/null > "$root/ordinary.out"
    ! cmp -s "$root/status.before" "$state/.status-presentation-cursor" || exit 1
    ! cmp -s "$root/decisions.before" "$state/.task1.open-decisions-cursor" || exit 1
    run_hook_pi "$root" --source compact </dev/null > "$root/subsequent.out"' "$root" || fail "Pi compact re-emit changed pending wake presentation state or ordinary re-emit failed"
  out=$(cat "$root/compact.out")
  assert_contains "$out" "$REEMIT_BANNER$root" "Pi prerequisite did not exercise re-emit mode"
  assert_not_contains "$out" "WAKE QUEUE" "Pi compact prerequisite entered wake presentation"
  out=$(cat "$root/ordinary.out")
  assert_contains "$out" "$REEMIT_BANNER$root" "ordinary compact did not exercise re-emit mode"
  assert_contains "$out" "check: wake retained across compaction" "ordinary drain lost the queued wake"
  assert_contains "$out" "UNREAD STATUS" "ordinary drain omitted unread status"
  assert_contains "$out" "task1 note: captain approved the REST endpoint" "ordinary drain lost the captain reply"
  assert_contains "$out" "OPEN DECISIONS" "ordinary drain omitted open decisions"
  assert_contains "$out" "choose response format" "ordinary drain lost the decision"
  assert_not_contains "$(cat "$root/subsequent.out")" "task1 note: captain approved the REST endpoint" \
    "ordinary re-emit failed to advance past the presented reply"
  pass "Pi compact re-emit leaves wakes and presentation cursors for the next ordinary drain"
}

test_run_rebuild_forwards_source_to_drifted_instruction_refresh() {
  local root="$TMP_ROOT/run-instruction-refresh" baseline compact_out clear_out resume_out
  make_run_primary "$root"
  printf '%s\n' 'RUN_TIER_AGENTS=original' > "$root/AGENTS.md"
  mkdir -p "$root.out"
  # shellcheck disable=SC2016 # Expand in the pi session shell, not here.
  pi_session '
    run_hook_pi "$1" --source startup </dev/null >/dev/null
    cp "$1/state/.session-start-agents-baseline" "$2/baseline" 2>/dev/null
    printf "%s\n" RUN_TIER_AGENTS=updated > "$1/AGENTS.md"
    run_hook_pi "$1" --source compact </dev/null > "$2/compact"
    run_hook_pi "$1" --source clear </dev/null > "$2/clear"
    run_hook_pi "$1" --source resume </dev/null > "$2/resume"' "$root" "$root.out"
  assert_present "$root.out/baseline" \
    "run-tier startup did not record an instruction baseline"
  baseline=$(cat "$root.out/baseline")
  compact_out=$(cat "$root.out/compact")
  clear_out=$(cat "$root.out/clear")
  resume_out=$(cat "$root.out/resume")

  assert_contains "$compact_out" "RUN_TIER_AGENTS=updated" \
    "the compact run wrapper did not forward its source to instruction refresh"
  assert_not_contains "$clear_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "the clear run wrapper emitted a replacement contract despite Pi's fresh runtime"
  [ "$baseline" = "$(cat "$root/state/.session-start-agents-baseline")" ] \
    || fail "a run-tier rebuild rewrote the true-start instruction baseline"
  [ -z "$resume_out" ] \
    || fail "an already-owned resume should preserve context without re-running the digest"

  pass "run wrapper forwards only stale-cache rebuild sources to immutable-baseline instruction refresh"
}

test_run_compact_without_completion_refreshes_before_finishing_startup() {
  local root="$TMP_ROOT/run-compact-incomplete" out status=0 refresh_line bootstrap_line
  make_run_primary "$root"
  printf '%s\n' 'INCOMPLETE_START_AGENTS=current' > "$root/AGENTS.md"

  # shellcheck disable=SC2016 # Expand in the pi session shell, not here.
  out=$(pi_session 'run_hook_pi "$1" --source compact </dev/null' "$root") || status=$?
  expect_code 0 "$status" "run wrapper compact without completion proof"
  assert_contains "$out" "$FULL_BANNER$root" \
    "compact skipped full startup when no completed startup could be proven"
  assert_contains "$out" "INCOMPLETE_START_AGENTS=current" \
    "compact after an incomplete startup did not conservatively inject current instructions"
  refresh_line=$(printf '%s\n' "$out" | grep -n '^CURRENT AGENTS.md - INSTRUCTION REFRESH$' | head -1 | cut -d: -f1)
  bootstrap_line=$(printf '%s\n' "$out" | grep -n '^BOOTSTRAP$' | head -1 | cut -d: -f1)
  [ -n "$refresh_line" ] && [ -n "$bootstrap_line" ] && [ "$refresh_line" -lt "$bootstrap_line" ] \
    || fail "compact recovery did not emit current instructions before the bulky digest"
  assert_absent "$root/state/.session-start-agents-baseline" \
    "compact recovery fabricated a true-start instruction baseline"

  pass "run wrapper refreshes a compact even when startup completion is unproven"
}

test_run_clear_without_completion_finishes_startup() {
  local root="$TMP_ROOT/run-clear-incomplete" out status=0
  make_run_primary "$root"
  out=$(run_hook "$root" --source clear </dev/null) || status=$?
  expect_code 0 "$status" "run wrapper clear without completion proof"
  assert_contains "$out" "$FULL_BANNER$root" \
    "clear skipped full startup when no completed startup could be proven"
  assert_not_contains "$out" "$REEMIT_BANNER" \
    "clear trusted lock ownership as proof that startup completed"
  assert_present "$root/state/.session-start-complete" \
    "the recovery full startup did not publish completion proof"
  pass "run wrapper: clear falls back to full startup when completion is unproven"
}

test_run_clear_rejects_previous_owner_completion() {
  local root="$TMP_ROOT/run-clear-previous-owner" out status=0 previous_pid
  make_run_primary "$root"
  sleep 0 &
  previous_pid=$!
  wait "$previous_pid"
  printf '%s\n' "$previous_pid" > "$root/state/.lock"
  printf '%s\n' "$previous_pid" > "$root/state/.session-start-complete"

  out=$(run_hook "$root" --source clear </dev/null) || status=$?
  expect_code 0 "$status" "run wrapper clear with previous owner completion"
  assert_contains "$out" "$FULL_BANNER$root" \
    "clear treated a previous session's completion as current"
  assert_not_contains "$out" "$REEMIT_BANNER" \
    "clear skipped startup sweeps completed only by a previous session"
  [ "$(cat "$root/state/.lock")" != "$previous_pid" ] \
    || fail "the recovery startup did not replace the previous session's stale lock"
  pass "run wrapper: clear accepts completion only from the current harness"
}

test_pi_startup_classifies_cli_continuations() {
  local fixture out expected actual status=0
  command -v node >/dev/null 2>&1 || {
    echo "skip: node not found for Pi continuation classification test"
    return 0
  }
  fixture="$TMP_ROOT/pi-continuation-source"
  mkdir -p "$fixture/.pi/extensions/lib" "$fixture/bin" "$fixture/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$fixture/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" \
    "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$fixture/.pi/extensions/lib/"
  cat > "$fixture/bin/fm-sessionstart-run.sh" <<'SH'
#!/usr/bin/env bash
source_name=
while [ $# -gt 0 ]; do
  case "$1" in
    --source) source_name=${2:-}; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s\n' "$source_name" >> "${FM_HOME:?}/state/sources"
SH
  cat > "$fixture/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fixture/bin/"*.sh

  out=$(EXT="$fixture/.pi/extensions/fm-primary-turnend-guard.ts" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" \
    node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
const handlers = new Map();
const pi = {
  on(event, handler) { handlers.set(event, handler); },
  sendMessage() {},
};
const extension = await import(`${pathToFileURL(process.env.EXT).href}?continuation=${Date.now()}`);
extension.default(pi);
let sessionNumber = 0;
const fire = async (args, entries = [], timestamp = new Date().toISOString()) => {
  process.argv.splice(1, process.argv.length, "pi", ...args);
  const sessionId = `continuation-${++sessionNumber}`;
  const ctx = {
    sessionManager: {
      getEntries: () => entries,
      getHeader: () => ({ timestamp }),
      getSessionId: () => sessionId,
    },
  };
  handlers.get("session_start")({ reason: "startup" }, ctx);
  await handlers.get("before_agent_start")({ prompt: "test" }, ctx);
};
const oldTimestamp = "2000-01-01T00:00:00.000Z";
const nameEntry = [{ type: "session_info", name: "named" }];
await fire([]);
await fire(["-c"]);
await fire(["--continue"], [{ type: "message" }], oldTimestamp);
await fire(["--resume"]);
await fire(["-r"], [{ type: "message" }], oldTimestamp);
await fire(["--session", "new-session"]);
await fire(["--session=existing-session"], [{ type: "message" }], oldTimestamp);
await fire(["--session-id", "new-id"]);
await fire(["--session-id=existing-id"], [{ type: "message" }], oldTimestamp);
await fire(["--session-id", "empty-existing-id"], [], oldTimestamp);
await fire(["-c", "--name", "new-named"], nameEntry);
await fire(["-c", "--name", "restored-named"], nameEntry, oldTimestamp);
await fire(["--session-id", "new-named-id", "--name", "new-named"], nameEntry);
await fire(["--session", "existing-named", "--name", "restored-named"], nameEntry, oldTimestamp);
await fire(["--fork=session-id"]);
await fire([], [{ type: "message" }], oldTimestamp);
JS
  ) || status=$?
  expect_code 0 "$status" "Pi continuation classification"
  [ -z "$out" ] || fail "Pi continuation classification printed output: $out"
  expected=$(printf '%s\n' \
    'startup' \
    'startup' \
    'resume' \
    'startup' \
    'resume' \
    'startup' \
    'resume' \
    'startup' \
    'resume' \
    'resume' \
    'startup' \
    'resume' \
    'startup' \
    'resume' \
    'fork' \
    'startup')
  actual=$(cat "$fixture/state/sources")
  [ "$actual" = "$expected" ] \
    || fail "Pi continuation classification produced unexpected sources: $actual"
  pass "Pi distinguishes header-proven restored CLI sessions from named create-if-missing startups"
}

test_pi_sessionstart_generation_prerequisite() {
  local fixture out status=0
  command -v node >/dev/null 2>&1 || {
    echo "skip: node not found for Pi session-start generation prerequisite test"
    return 0
  }
  fixture="$TMP_ROOT/pi-sessionstart-generation"
  mkdir -p "$fixture/.pi/extensions/lib" "$fixture/bin" "$fixture/state"
  printf '%s\n' 'Current Firstmate instructions' > "$fixture/AGENTS.md"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$fixture/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" \
    "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$fixture/.pi/extensions/lib/"
  cp "$ROOT/bin/fm-operational-input.sh" "$fixture/bin/"
  cat > "$fixture/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fixture/bin/fm-sessionstart-run.sh" <<'SH'
#!/usr/bin/env bash
set -u
state=${FM_HOME:?}/state
source_name=
while [ $# -gt 0 ]; do
  case "$1" in
    --source) source_name=${2:-}; shift 2 ;;
    *) shift ;;
  esac
done
count=$(( $(wc -l < "$state/launches" 2>/dev/null || printf '0') + 1 ))
behavior=$(cat "$state/behavior-$count")
printf 'launch:%s:%s:%s:%s:%s\n' \
  "$count" "$behavior" "$source_name" "$$" "${FM_SESSIONSTART_SUPERVISOR_PID:-}" >> "$state/launches"
printf 'launch:%s\n' "$count" >> "$state/events"
case "$behavior" in
  success)
    printf 'GENERATION_DIGEST_%s source=%s\n' "$count" "$source_name"
    if [ "$source_name" = compact ]; then
      printf 'Apply it as the current Firstmate instruction contract.\n\n'
      node -e '
        const fs = require("node:fs");
        const bytes = fs.readFileSync(process.argv[1]);
        const fingerprint = require("node:crypto").createHash("sha256").update(bytes).digest("hex");
        process.stdout.write(bytes);
        fs.writeSync(4, "unavailable\nagents sha256:" + fingerprint + " block\n");
      ' "$FM_HOME/AGENTS.md"
    fi
    : > "$state/completed-$count"
    ;;
  slow|timeout)
    (
      trap '' TERM INT
      while :; do sleep 30; done
    ) </dev/null >/dev/null 2>&1 &
    grandchild=$!
    printf '%s\n' "$grandchild" > "$state/grandchild-$count"
    trap 'printf "term:'"$count"'\n" >> "$state/events"; exit 143' TERM INT
    : > "$state/started-$count"
    while [ ! -f "$state/release-$count" ]; do sleep 0.02; done
    if [ "$behavior" = timeout ]; then
      printf 'STARTUP TRUNCATED - stage=bootstrap generation=%s\n' "$count"
    else
      printf 'GENERATION_DIGEST_%s source=%s\n' "$count" "$source_name"
    fi
    : > "$state/completed-$count"
    kill -KILL "$grandchild" 2>/dev/null || true
    wait "$grandchild" 2>/dev/null || true
    ;;
  stale)
    trap 'printf "stale-close:'"$count"'\n" >> "$state/events"; printf "STALE_DIGEST_'"$count"'\n"; : > "$state/completed-'"$count"'"; exit 0' TERM INT
    : > "$state/started-$count"
    while [ ! -f "$state/release-$count" ]; do sleep 0.02; done
    printf 'STALE_DIGEST_%s\n' "$count"
    : > "$state/completed-$count"
    ;;
  empty)
    : > "$state/completed-$count"
    ;;
  ineligible)
    : > "$state/completed-$count"
    exit 3
    ;;
  error)
    : > "$state/completed-$count"
    exit 7
    ;;
  truncate)
    printf 'TRUNCATION_PREFIX_%s\n' "$count"
    i=0
    while [ "$i" -lt 700 ]; do
      printf '%01024d' 0
      i=$((i + 1))
    done
    printf '\nTRUNCATION_SUFFIX_%s\n' "$count"
    : > "$state/completed-$count"
    ;;
  *)
    exit 9
    ;;
esac
SH
  chmod +x "$fixture/bin/"*.sh
  : > "$fixture/state/launches"
  : > "$fixture/state/events"

  out=$(EXT="$fixture/.pi/extensions/fm-primary-turnend-guard.ts" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" \
    node --input-type=module 2>&1 <<'JS'
import {
  existsSync,
  readFileSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import { pathToFileURL } from "node:url";

const state = `${process.env.FM_HOME}/state`;
const runner = `${process.env.FM_HOME}/bin/fm-sessionstart-run.sh`;
const handlers = new Map();
const sent = [];
const entries = [];
const pi = {
  on(event, handler) { handlers.set(event, handler); },
  sendMessage(message) { sent.push(message); },
  appendEntry(customType, data) { entries.push({ customType, data }); },
};
const extension = await import(`${pathToFileURL(process.env.EXT).href}?generation=${Date.now()}`);
extension.default(pi);
process.argv.splice(1, process.argv.length, "pi");

const assert = (condition, message) => {
  if (!condition) throw new Error(message);
};
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const waitFor = async (predicate, message) => {
  for (let i = 0; i < 400; i += 1) {
    if (predicate()) return;
    await delay(5);
  }
  throw new Error(message);
};
const alive = (pid) => {
  try { process.kill(Number(pid), 0); return true; } catch { return false; }
};
const waitDead = async (pid, message) => {
  await waitFor(() => !alive(pid), message);
};
const ctx = (sessionId) => ({
  sessionManager: {
    getHeader: () => ({ timestamp: new Date().toISOString() }),
    getSessionId: () => sessionId,
  },
});
const begin = (reason, sessionId) => {
  const current = ctx(sessionId);
  handlers.get("session_start")({ reason }, current);
  return current;
};
const providerCalls = [];
const providerCall = async (current, prompt) => {
  const preflight = await handlers.get("before_agent_start")({ prompt }, current);
  providerCalls.push({ prompt, message: preflight?.message });
  return preflight;
};
const plan = (index, behavior) => {
  writeFileSync(`${state}/behavior-${index}`, `${behavior}\n`);
};
const release = (index) => writeFileSync(`${state}/release-${index}`, "\n");
const launchLines = () => readFileSync(`${state}/launches`, "utf8").trim().split("\n").filter(Boolean);
const pidFor = (index) => Number(launchLines().find((line) => line.startsWith(`launch:${index}:`))?.split(":")[4]);
const supervisorFor = (index) => Number(launchLines().find((line) => line.startsWith(`launch:${index}:`))?.split(":")[5]);
const grandchildFor = (index) => Number(readFileSync(`${state}/grandchild-${index}`, "utf8").trim());
const startupMessages = () => providerCalls.map((call) => call.message).filter(Boolean);

// The failing immediate-prompt path is now a prerequisite: no provider call is
// observable until the matching slow native generation settles.
plan(1, "slow");
const immediate = begin("startup", "session-immediate");
await waitFor(() => existsSync(`${state}/started-1`), "immediate generation never started");
const immediateCall = providerCall(immediate, "immediate prompt");
await delay(100);
assert(providerCalls.length === 0, "provider call escaped before the startup prerequisite settled");
release(1);
const immediateResult = await immediateCall;
assert(immediateResult?.message?.content.includes("GENERATION_DIGEST_1"), "first payload lost matching startup context");
assert(launchLines().length === 1, "immediate generation executed more than once");
assert((await handlers.get("before_agent_start")({ prompt: "second prompt" }, immediate)) === undefined,
  "one generation delivered startup context more than once");
assert(startupMessages().length === 1, "immediate generation produced more than one model-visible startup context");
assert(sent.length === 0, "session start still used asynchronous sendMessage delivery");

// Proven non-racing path: native completion before submission produces the same
// first-payload guarantee without a manual fallback.
plan(2, "success");
const proven = begin("new", "session-proven");
await waitFor(() => existsSync(`${state}/completed-2`), "proven generation never completed");
const provenResult = await providerCall(proven, "proven prompt");
assert(provenResult?.message?.content.includes("GENERATION_DIGEST_2"), "proven path lost startup context");
assert(!provenResult.message.content.includes("Run `bin/fm-session-start.sh`"), "proven path used manual fallback");
const provenSupervisor = supervisorFor(2);
assert(alive(provenSupervisor), "completed generation lost its stable supervisor owner");
const originalKill = process.kill;
let ownedGroupSignalCount = 0;
process.kill = (pid, signal) => {
  if (pid === -provenSupervisor && signal !== 0) ownedGroupSignalCount += 1;
  return Reflect.apply(originalKill, process, [pid, signal]);
};

// Shutdown owns interruption and the whole child process group. The pending
// preflight settles without stale delivery.
plan(3, "slow");
const interrupted = begin("new", "session-interrupted");
process.kill = originalKill;
assert(ownedGroupSignalCount > 0, "replacement did not retire the completed generation's stable owner");
await waitFor(() => existsSync(`${state}/started-3`) && existsSync(`${state}/grandchild-3`),
  "interrupted generation never started its process tree");
const interruptedCall = handlers.get("before_agent_start")({ prompt: "interrupted" }, interrupted);
const interruptedPid = pidFor(3);
const interruptedGrandchild = grandchildFor(3);
await handlers.get("session_shutdown")({ reason: "new" }, interrupted);
assert((await interruptedCall) === undefined, "shutdown delivered cancelled startup context");
await waitDead(interruptedPid, "shutdown left the startup child alive");
await waitDead(interruptedGrandchild, "shutdown left a startup grandchild alive");

// Two rapid replacements serialize retirement. The middle generation never
// starts, stale completion is ignored, and only the newest generation delivers.
plan(4, "stale");
plan(5, "success");
const stale = begin("new", "session-stale");
await waitFor(() => existsSync(`${state}/started-4`), "stale generation never started");
const staleCall = handlers.get("before_agent_start")({ prompt: "stale" }, stale);
begin("new", "session-replaced-once");
const newest = begin("new", "session-replaced-twice");
const newestResult = await providerCall(newest, "newest");
assert(newestResult?.message?.content.includes("GENERATION_DIGEST_5"), "newest replacement lost its context");
assert((await staleCall) === undefined, "stale generation delivered after replacement");
assert(launchLines().length === 5, "rapid replacements launched the cancelled middle generation");
assert(!startupMessages().some((message) => message.content.includes("STALE_DIGEST_4")),
  "stale completion reached model context");
const events = readFileSync(`${state}/events`, "utf8");
assert(events.indexOf("stale-close:4") < events.indexOf("launch:5"),
  "newest generation started before stale child retirement completed");

// Empty output and spawn failure settle first, then inject the existing exact
// manual instruction. Intentional ineligibility remains silent.
plan(6, "empty");
const empty = begin("new", "session-empty");
const emptyResult = await providerCall(empty, "empty");
assert(existsSync(`${state}/completed-6`), "empty attempt had not settled before fallback delivery");
assert(emptyResult?.message?.content.includes("Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions."),
  "empty output lost the exact manual fallback");

renameSync(runner, `${runner}.missing`);
const spawnError = begin("new", "session-spawn-error");
const spawnErrorResult = await providerCall(spawnError, "spawn error");
renameSync(`${runner}.missing`, runner);
assert(spawnErrorResult?.message?.content.includes("Run `bin/fm-session-start.sh` now, exactly once"),
  "spawn error lost the manual fallback");

plan(7, "ineligible");
const ineligible = begin("new", "session-ineligible");
assert((await providerCall(ineligible, "ineligible")) === undefined,
  "intentional gate/scope stand-down injected a manual fallback");

plan(8, "error");
const failed = begin("new", "session-failed");
const failedResult = await providerCall(failed, "failed");
assert(failedResult?.message?.content.includes("Run `bin/fm-session-start.sh` now, exactly once"),
  "failed eligible attempt lost the manual fallback");

plan(9, "error");
const failedResume = begin("resume", "session-failed-resume");
const failedResumeResult = await providerCall(failedResume, "failed resume");
assert(failedResumeResult?.message?.content.includes("Run `bin/fm-session-start.sh` now, exactly once"),
  "failed eligible resume lost the manual fallback");

plan(10, "error");
const failedFork = begin("fork", "session-failed-fork");
const failedForkResult = await providerCall(failedFork, "failed fork");
assert(failedForkResult?.message?.content.includes("Run `bin/fm-session-start.sh` now, exactly once"),
  "failed eligible fork lost the manual fallback");

plan(11, "empty");
const emptyResume = begin("resume", "session-empty-resume");
assert((await providerCall(emptyResume, "empty resume")) === undefined,
  "empty context-restored resume injected a manual fallback");

plan(12, "empty");
const emptyFork = begin("fork", "session-empty-fork");
assert((await providerCall(emptyFork, "empty fork")) === undefined,
  "empty context-restored fork injected a manual fallback");

// The wrapper's bounded timeout result and the extension's 512 KiB containment
// remain loud provider prerequisites rather than falling back or going stale.
plan(13, "timeout");
const timed = begin("new", "session-timeout");
await waitFor(() => existsSync(`${state}/started-13`), "timeout generation never started");
const timedCall = providerCall(timed, "timeout");
await delay(100);
assert(!providerCalls.some((call) => call.prompt === "timeout"), "timeout provider call escaped before settlement");
release(13);
const timedResult = await timedCall;
assert(timedResult?.message?.content.includes("STARTUP TRUNCATED - stage=bootstrap"), "timeout banner was lost");
assert(!timedResult.message.content.includes("Run `bin/fm-session-start.sh`"), "bounded timeout incorrectly used manual fallback");

plan(14, "truncate");
const truncated = begin("new", "session-truncated");
const truncatedResult = await providerCall(truncated, "truncated");
assert(truncatedResult?.message?.content.includes("TRUNCATION_PREFIX_14"), "truncated digest lost its prefix");
assert(truncatedResult.message.content.includes("PI SESSION-START DELIVERY TRUNCATED"), "truncated digest was not loud");
assert(!truncatedResult.message.content.includes("TRUNCATION_SUFFIX_14"), "truncated digest exceeded its bound");

// Compaction shares the same generation cancellation and exactly-once claim as
// startup, but never delivers through sendMessage or before_agent_start: it
// stores a durable refresh entry that the context hook injects later instead.
plan(15, "success");
const compactContext = ctx("session-truncated");
await handlers.get("session_compact")({}, compactContext);
assert(sent.length === 0, "compaction used sendMessage instead of a durable refresh entry");
assert(entries.length === 1 && entries[0].data.raw.includes("GENERATION_DIGEST_15"),
  "compaction lost its existing persistent delivery");
assert((await handlers.get("before_agent_start")({ prompt: "post compact" }, compactContext)) === undefined,
  "compaction delivered the same context twice");

plan(16, "slow");
const compactPending = handlers.get("session_compact")({}, compactContext);
await waitFor(() => existsSync(`${state}/started-16`) && existsSync(`${state}/grandchild-16`),
  "cancelled compaction generation never started");
const compactPid = pidFor(16);
const compactGrandchild = grandchildFor(16);
await handlers.get("session_shutdown")({ reason: "quit" }, compactContext);
await compactPending;
assert(sent.length === 0, "cancelled compaction used sendMessage");
assert(entries.length === 1, "cancelled compaction delivered stale context");
await waitDead(compactPid, "shutdown left the compaction child alive");
await waitDead(compactGrandchild, "shutdown left a compaction grandchild alive");
JS
  ) || status=$?
  [ "$status" -eq 0 ] || fail "Pi session-start generation prerequisite failed: $out"
  [ -z "$out" ] || fail "Pi session-start generation prerequisite printed output: $out"
  pass "Pi provider preflight owns one generation-bound startup prerequisite with deterministic fallback, replacement, cancellation, timeout, and truncation"
}

test_pi_reload_releases_sessionstart_exit_listener() {
  local fixture out status=0
  command -v node >/dev/null 2>&1 || {
    echo "skip: node not found for Pi reload exit-listener test"
    return 0
  }
  fixture="$TMP_ROOT/pi-reload-exit-listener"
  mkdir -p "$fixture/.pi/extensions/lib" "$fixture/bin" "$fixture/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$fixture/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" \
    "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$fixture/.pi/extensions/lib/"
  cp "$ROOT/bin/fm-operational-input.sh" "$fixture/bin/"
  cat > "$fixture/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fixture/bin/fm-sessionstart-run.sh" <<'SH'
#!/usr/bin/env bash
set -u
state=${FM_HOME:?}/state
index=$(( $(wc -l < "$state/launches" 2>/dev/null || printf '0') + 1 ))
printf '%s:%s:%s\n' "$index" "$$" "${FM_SESSIONSTART_SUPERVISOR_PID:-}" >> "$state/launches"
(
  trap '' TERM INT HUP
  while :; do sleep 30; done
) </dev/null >/dev/null 2>&1 &
grandchild=$!
printf '%s\n' "$grandchild" > "$state/grandchild-$index"
: > "$state/started-$index"
if [ "$index" -eq 3 ]; then
  exit 0
fi
trap 'exit 143' TERM INT
while :; do sleep 30; done
SH
  chmod +x "$fixture/bin/"*.sh
  : > "$fixture/state/launches"

  out=$(EXT="$fixture/.pi/extensions/fm-primary-turnend-guard.ts" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

const state = `${process.env.FM_HOME}/state`;
const baselineListeners = process.listeners("exit");
const baselineCount = baselineListeners.length;
const assert = (condition, message) => {
  if (!condition) throw new Error(message);
};
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const waitFor = async (predicate, message) => {
  for (let i = 0; i < 600; i += 1) {
    if (predicate()) return;
    await delay(5);
  }
  throw new Error(message);
};
const alive = (pid) => {
  try { process.kill(Number(pid), 0); } catch { return false; }
  const status = spawnSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf8" });
  return status.status === 0 && !status.stdout.trim().startsWith("Z");
};
const ctx = (sessionId) => ({
  sessionManager: {
    getHeader: () => ({ timestamp: new Date().toISOString() }),
    getSessionId: () => sessionId,
  },
});

let launchIndex = 0;
for (let instance = 1; instance <= 2; instance += 1) {
  const handlers = new Map();
  const pi = {
    on(event, handler) { handlers.set(event, handler); },
    sendMessage() {},
  };
  const extension = await import(
    `${pathToFileURL(process.env.EXT).href}?reload=${instance}-${Date.now()}`
  );
  extension.default(pi);
  assert(process.listenerCount("exit") === baselineCount + 1,
    `reload ${instance} did not own exactly one exit listener`);
  const sessionCount = instance === 1 ? 2 : 1;
  for (let session = 1; session <= sessionCount; session += 1) {
    launchIndex += 1;
    const current = ctx(`reload-${instance}-session-${session}`);
    handlers.get("session_start")({ reason: "new" }, current);
    assert(process.listenerCount("exit") === baselineCount + 1,
      `reload ${instance} session ${session} did not own exactly one exit listener`);
    await waitFor(() => existsSync(`${state}/started-${launchIndex}`),
      `reload ${instance} session ${session} startup generation never started`);
    const launch = readFileSync(`${state}/launches`, "utf8").trim().split("\n")[launchIndex - 1];
    const child = Number(launch.split(":")[1]);
    const supervisor = Number(launch.split(":")[2]);
    const grandchild = Number(readFileSync(`${state}/grandchild-${launchIndex}`, "utf8").trim());
    if (launchIndex === 3) {
      await waitFor(() => !alive(child), "leader did not close before process-exit cleanup");
      assert(alive(grandchild), "TERM-resistant descendant exited with its leader");
      assert(alive(supervisor), "leader close lost the stable supervisor owner");
      assert(process.listenerCount("exit") === baselineCount + 1,
        "leader close removed the active instance exit listener");
      const ownedListener = process.listeners("exit").find(
        (listener) => !baselineListeners.includes(listener)
      );
      assert(ownedListener, "active reload had no process-exit cleanup listener");
      ownedListener(0);
      await waitFor(() => !alive(grandchild),
        "active process-exit cleanup left the leaderless process group alive");
    }
    await handlers.get("session_shutdown")({ reason: "reload" }, current);
    assert(process.listenerCount("exit") === baselineCount,
      `reload ${instance} session ${session} retained its exit listener after shutdown`);
    assert((await handlers.get("before_agent_start")({ prompt: "stale" }, current)) === undefined,
      `reload ${instance} session ${session} retained model-visible startup context after shutdown`);
    assert(!alive(child) && !alive(grandchild),
      `reload ${instance} session ${session} retained its stale startup process group`);
    if (session < sessionCount) {
      assert(process.listenerCount("exit") === baselineCount,
        "same-instance replacement started with a stale exit listener");
    }
  }
}
JS
  ) || status=$?
  [ -z "$out" ] || fail "Pi reload exit-listener ownership printed output: $out"
  expect_code 0 "$status" "Pi reload exit-listener ownership"
  pass "Pi reload shutdown releases its exit listener and stale startup generation"
}

test_pi_large_sessionstart_digest_is_delivered_loudly() {
  local fixture out status=0
  command -v node >/dev/null 2>&1 || {
    echo "skip: node not found for Pi large session-start delivery test"
    return 0
  }
  fixture="$TMP_ROOT/pi-large-digest"
  mkdir -p "$fixture/.pi/extensions/lib" "$fixture/bin" "$fixture/state" "$fixture/data" "$fixture/config"
  git init -q -b main "$fixture"
  git -C "$fixture" commit -q --allow-empty -m init
  : > "$fixture/AGENTS.md"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$fixture/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" \
    "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$fixture/.pi/extensions/lib/"
  cp "$ROOT/bin/fm-sessionstart-run.sh" "$ROOT/bin/fm-sessionstart-nudge.sh" \
    "$ROOT/bin/fm-primary-scope-lib.sh" "$ROOT/bin/fm-gate-refuse-lib.sh" \
    "$ROOT/bin/fm-hook-host-lib.sh" \
    "$ROOT/bin/fm-operational-input.sh" "$fixture/bin/"
  cat > "$fixture/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
printf 'PI_LARGE_DIGEST_PREFIX\n'
i=0
while [ "$i" -lt 700 ]; do
  printf '%01024d' 0
  i=$((i + 1))
done
printf '\nPI_LARGE_DIGEST_SUFFIX\n'
SH
  chmod +x "$fixture/bin/"*.sh

  out=$(EXT="$fixture/.pi/extensions/fm-primary-turnend-guard.ts" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
    node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
const handlers = new Map();
const pi = {
  on(event, handler) { handlers.set(event, handler); },
  sendMessage() { throw new Error("session start must use provider preflight"); },
};
const extension = await import(`${pathToFileURL(process.env.EXT).href}?large=${Date.now()}`);
extension.default(pi);
const ctx = { sessionManager: { getEntries: () => [], getSessionId: () => "large-digest" } };
handlers.get("session_start")({ reason: "startup" }, ctx);
const result = await handlers.get("before_agent_start")({ prompt: "test" }, ctx);
if (!result?.message) throw new Error("expected one persistent preflight message");
const content = result.message.content;
if (!content.includes("PI_LARGE_DIGEST_PREFIX")) throw new Error("digest prefix was lost");
if (!content.includes("PI SESSION-START DELIVERY TRUNCATED")) throw new Error("truncation marker was lost");
if (content.includes("PI_LARGE_DIGEST_SUFFIX")) throw new Error("delivery exceeded its declared bound");
if (!content.includes("FIRSTMATE_OP: v1 session-start:")) throw new Error("operational provenance was lost");
JS
  ) || status=$?
  expect_code 0 "$status" "Pi large session-start delivery"
  [ -z "$out" ] || fail "Pi large session-start delivery printed output: $out"
  pass "Pi retains a bounded digest prefix and loudly marks oversized preflight delivery"
}

test_pi_compact_refresh_is_nontriggering_bounded_and_restorable() {
  local fixture out status=0
  command -v node >/dev/null 2>&1 || {
    echo "skip: node not found for Pi compact-refresh behavior test"
    return 0
  }
  fixture="$TMP_ROOT/pi-compact-refresh"
  mkdir -p "$fixture/.pi/extensions/lib" "$fixture/bin" "$fixture/state" "$fixture/config"
  : > "$fixture/config/supervision-host-off"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$fixture/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" \
    "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$fixture/.pi/extensions/lib/"
  git init -q "$fixture"
  printf '%s\n' "AGENTS_REVISION=A" > "$fixture/AGENTS.md"
  cp "$ROOT"/bin/*-lib.sh "$ROOT"/bin/{fm-operational-input,fm-sessionstart-run,fm-session-start,fm-lock,fm-backend,fm-wake-drain,fm-afk-contract}.sh "$fixture/bin/"
  cp "$ROOT/bin/fm-startup-network.sh" "$fixture/bin/fm-startup-network.real"
  cp "$ROOT/bin/fm-bootstrap.sh" "$fixture/bin/fm-bootstrap.fixture"
  cp "$ROOT/bin/fm-public-followup.sh" "$fixture/bin/"
  cp "$ROOT/bin/fm-guard.sh" "$fixture/bin/fm-guard.real"
  cp "$ROOT/bin/fm-supervision-instructions.sh" "$fixture/bin/fm-supervision-instructions.real"
  mv "$fixture/bin/fm-session-start.sh" "$fixture/bin/fm-session-start.real"
  ln -s /bin/bash "$fixture/bin/codex"
  cat > "$fixture/bin/fm-startup-network.sh" <<'SH'
#!/usr/bin/env bash
if [ "$1" = start ]; then
  printf '%s %s\n' "$2" "$3" >> "$FM_HOME/state/network-starts"
fi
if [ "$1" = start ] && [ -f "$FM_HOME/state/detach-network" ]; then
  sleep 30 </dev/null >/dev/null 2>&1 &
  printf '%s\n' "$!" > "$FM_HOME/state/network-pid"
fi
SH
  cat > "$fixture/bin/fm-supervision-instructions.sh" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = --repair-line ]; then
    exec "${0%/*}/fm-supervision-instructions.real" "$@"
  fi
done
if [ -f "$FM_HOME/state/late-invalid-lock" ]; then
  mv "$FM_HOME/state/.lock" "$FM_HOME/state/.lock.saved"
  mkfifo "$FM_HOME/state/.lock"
fi
if [ -f "$FM_HOME/state/late-timeout" ]; then
  : > "$FM_HOME/state/late-timeout-reached"
  sleep 30
fi
SH
  cat > "$fixture/bin/fm-role.sh" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_HOME/state/agents-render-race" ]; then
  printf '%s\n' 'AGENTS_REVISION=B' > "$FM_HOME/AGENTS.md"
fi
printf '%s\n' 'ROLE_REPORT_FIXTURE'
if [ -f "$FM_HOME/state/failed" ]; then
  printf '%s\n' 'partial digest'
  sleep 30
else
  head -c 260000 /dev/zero | tr '\0' D
  printf '\n'
fi
SH
  cat > "$fixture/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --pi-compact-prerequisite ]; then
  printf 'owned\n' >&4
  node -e 'const bytes = require("node:fs").readFileSync(process.argv[1]); console.log("agents sha256:" + require("node:crypto").createHash("sha256").update(bytes).digest("hex") + " block")' "$FM_HOME/AGENTS.md" >&4
fi
printf 'CURRENT AGENTS.md - INSTRUCTION REFRESH\n'
printf 'Apply it as the current Firstmate instruction contract.\n\n'
cat "$FM_HOME/AGENTS.md"
printf 'COMPACT_REFRESH_CURRENT_INSTRUCTIONS\n'
head -c 260000 /dev/zero | tr '\0' D
SH
  cat > "$fixture/bin/fm-harness.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' pi
SH
  for script in fm-branch-outcome.sh fm-lease.sh fm-guard.sh; do
    cat > "$fixture/bin/$script" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_HOME/state/track-recovery" ]; then
  completion=pending
  [ ! -e "$FM_HOME/state/.session-start-complete" ] || completion=published
  printf '%s %s %s\n' "${0##*/}" "${1:-check}" "$completion" >> "$FM_HOME/state/recovery-log"
fi
if [ "${0##*/}" = fm-guard.sh ] && [ -f "$FM_HOME/state/test-stale-watcher" ]; then
  FM_SUPERVISION_MODEL=persistent exec "${0%/*}/fm-guard.real"
fi
SH
  done
  for script in fm-turnend-guard.sh fm-arm-pretool-check.sh fm-cd-pretool-check.sh fm-herdr-session-cleanup.sh; do
    cat > "$fixture/bin/$script" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  done
  chmod +x "$fixture/bin/"*.sh

  out=$(EXT="$fixture/.pi/extensions/fm-primary-turnend-guard.ts" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" \
    PI_FIXTURE_ENTRY="$(command -v pi || true)" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
import { spawn, spawnSync } from "node:child_process";
process.title = "pi";
delete process.env.NO_MISTAKES_GATE;
process.env.FM_GATE_REFUSE_BYPASS = "0";
import { createHash } from "node:crypto";
import { existsSync, promises as fs, readFileSync, readdirSync, renameSync, symlinkSync, writeFileSync, unlinkSync } from "node:fs";

function makePi() {
  const handlers = new Map();
  const sent = [];
  const entries = [];
  return {
    handlers,
    sent,
    entries,
    api: {
      on(event, handler) { handlers.set(event, handler); },
      sendMessage(message, options) { sent.push({ message, options }); },
      sendUserMessage() {},
      appendEntry(customType, data) { entries.push({ type: "custom", customType, data }); },
      getActiveTools() { return ["read", "bash"]; },
      getAllTools() {
        return [
          { name: "read", description: "Read a file", parameters: { type: "object" } },
          { name: "bash", description: "Run a command", parameters: { type: "object" } },
        ];
      },
    },
  };
}

const stderrNotices = [];
console.error = (notice) => stderrNotices.push(notice);
const first = makePi();
first.api.getSettings = () => ({
  compaction: { reserveTokens: 1024, modelOverrides: { "local/wide": { reserveTokens: 16000 } } },
});
const extension = await import(`${pathToFileURL(process.env.EXT).href}?compact=${Date.now()}`);
extension.default(first.api);
const sessionCtx = {
  sessionManager: {
    getHeader: () => ({ timestamp: new Date().toISOString() }),
    getBranch: () => [],
    getSessionId: () => "compact-session",
  },
  hasUI: false,
};
await first.handlers.get("session_start")({ reason: "startup" }, sessionCtx);
const startupResult = await first.handlers.get("before_agent_start")({ prompt: "test" }, sessionCtx);
if (!startupResult?.message) throw new Error("expected one persistent preflight message from before_agent_start");
if (first.sent.length !== 0) throw new Error(`startup used sendMessage instead of before_agent_start delivery, got ${first.sent.length}`);
const syntheticLock = `${process.env.FM_HOME}/state/.lock`;
writeFileSync(syntheticLock, `${process.pid}\n`);
// The projection cases use a synthetic owner. Keep the real snapshot checks
// while avoiding repeated harness ancestry probes under concurrent test load.
const lockLibrary = `${process.env.FM_HOME}/bin/fm-session-lock-lib.sh`;
renameSync(lockLibrary, lockLibrary + ".real");
writeFileSync(lockLibrary, `fm_session_lock_ownership_status() {
  [ "$2" = "${process.pid}" ] || return 2
}
`);
await first.handlers.get("session_before_compact")({
  preparation: { settings: { reserveTokens: 1024, keepRecentTokens: 512 } },
});
await first.handlers.get("session_compact")({}, sessionCtx);
if (first.sent.length !== 0) throw new Error("session_compact queued or persisted a model message");
if (first.entries.length !== 1) throw new Error(`expected one durable refresh entry, got ${first.entries.length}`);
const contextCtx = {
  model: { api: "openai-completions", id: "local-model", contextWindow: 65536 },
  hasUI: false,
};
const contextEvent = { messages: [{ role: "user", content: "next prompt 🚀" }] };
async function providerRequest(fixture, ctx, finalPrompt = "S".repeat(4000), tools = [], outputSchema) {
  const staged = await fixture.handlers.get("context")(contextEvent, ctx);
  if (!staged) return;
  const slot = staged.messages.at(-1);
  const messages = [
    { role: "system", content: finalPrompt },
    ...contextEvent.messages,
    { role: "user", content: slot.content },
  ];
  const result = await fixture.handlers.get("before_provider_request")({
    payload: { model: ctx.model?.id, messages, tools, response_format: outputSchema },
  }, ctx);
  if (!result || result.messages.some((message) => message.content === slot.content)) {
    throw new Error("provider hook left the staging slot in the request");
  }
  return result.messages.length === messages.length ? result.messages.at(-1).content : undefined;
}
const refresh = await providerRequest(first, contextCtx);
if (!refresh?.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS") ||
    !refresh.includes("PI POST-COMPACTION REFRESH TRUNCATED FOR CONTEXT SAFETY") ||
    !refresh.includes("/AGENTS.md completely")) {
  throw new Error("provider request lacked a bounded current instruction refresh");
}
if (first.sent.length !== 0) throw new Error("refresh delivery triggered a model turn");

const selected = await providerRequest(first, {
  ...contextCtx, model: { ...contextCtx.model, provider: "local", id: "wide" },
});
if (!selected || Buffer.byteLength(refresh) - Buffer.byteLength(selected) !== 16000 - 1024) {
  throw new Error("refresh ignored the selected model's reserve override");
}
const oversized = "X".repeat(70000);
if (await providerRequest(first, contextCtx, undefined, [], { json_schema: { description: oversized } }) !== refresh ||
    await providerRequest(first, contextCtx, oversized) ||
    await providerRequest(first, contextCtx, undefined, [{ description: oversized }])) {
  throw new Error("refresh budget confused output schemas with input context");
}
contextEvent.messages.push({ role: "user", content: oversized });
try {
  if (await providerRequest(first, contextCtx)) throw new Error("large rebuilt message did not consume refresh budget");
} finally {
  contextEvent.messages.pop();
}
const wrappedCtx = { ...contextCtx, model: { ...contextCtx.model, api: "pi-messages" } };
const wrappedToolRefresh = async (text, details) => {
  const staged = await first.handlers.get("context")(contextEvent, wrappedCtx);
  const result = await first.handlers.get("before_provider_request")({ payload: {
    model: wrappedCtx.model.id,
    context: { messages: [
      { role: "toolResult", content: [{ type: "text", text }], details },
      { role: "user", content: staged.messages.at(-1).content },
    ] },
  } }, wrappedCtx);
  return result.context.messages[1]?.content;
};
const shortToolRefresh = await wrappedToolRefresh("short result", {});
if (!shortToolRefresh?.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS") ||
    await wrappedToolRefresh("short result", { diagnostic: oversized }) !== shortToolRefresh ||
    await wrappedToolRefresh(oversized, {})) {
  throw new Error("wrapped Pi message budgeting confused tool details with model-facing result content");
}
const embeddedSchema = { type: "object", properties: { ["K".repeat(34000)]: { type: "string" } } };
const embeddedTool = { name: "fixture", description: "Fixture tool", parameters: embeddedSchema };
for (const api of ["pi-messages", "anthropic-messages"]) {
  const ctx = { ...contextCtx, model: { ...contextCtx.model, api } };
  const makeRequest = async (embed, topLevel = false, details) => {
    const stage = await first.handlers.get("context")(contextEvent, ctx);
    const declaration = api === "pi-messages" ? embeddedTool :
      { name: embeddedTool.name, description: embeddedTool.description, input_schema: embeddedSchema };
    const system = api === "pi-messages"
      ? { role: "system", content: "", details, ...(embed ? { toolsAdded: [declaration] } : {}) }
      : { role: "system", content: embed ? [{ type: "tool_addition", tool: { type: "tool_definition", definition: declaration } }] : [] };
    const messages = [system, { role: "user", content: stage.messages.at(-1).content }];
    const tools = topLevel ? [declaration] : [];
    const payload = api === "pi-messages"
      ? { model: ctx.model.id, context: { messages, tools } }
      : { model: ctx.model.id, messages, tools };
    const result = await first.handlers.get("before_provider_request")({ payload }, ctx);
    return (result.context?.messages ?? result.messages)[1]?.content;
  };
  const ordinary = await makeRequest(false);
  const embedded = await makeRequest(true);
  const repeated = await makeRequest(true, true);
  const withDetails = api === "pi-messages" ? await makeRequest(false, false, embeddedSchema) : ordinary;
  if (!ordinary || !embedded || Buffer.byteLength(ordinary) - Buffer.byteLength(embedded) < 34000 ||
      repeated || withDetails !== ordinary) {
    const sizes = [ordinary, embedded, repeated, withDetails].map(text => Buffer.byteLength(text ?? ""));
    throw new Error(`${api} did not count embedded declaration keys and each transmitted occurrence: ${sizes}`);
  }
}
const verifyProjectedField = async (api, systemFields, deniedFields = {}) => {
  const ctx = { ...contextCtx, model: { ...contextCtx.model, api } };
  const request = async fields => {
    const staged = await first.handlers.get("context")(contextEvent, ctx);
    const messages = [{ role: "system", content: "", ...fields },
      { role: "user", content: staged.messages.at(-1).content }];
    const payload = { model: ctx.model.id, ...(api === "pi-messages" ? { context: { messages } } : { messages }) };
    const result = await first.handlers.get("before_provider_request")({ payload }, ctx);
    return (result.context?.messages ?? result.messages)[1]?.content;
  };
  const control = await request(deniedFields);
  const charged = await request({ ...deniedFields, ...systemFields });
  if (!control?.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS") ||
      !charged?.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS") ||
      Buffer.byteLength(control) - Buffer.byteLength(charged) < 30000) {
    throw new Error(`${api} did not charge provider-visible fields while excluding local metadata`);
  }
};
const largeField = "X".repeat(34000);
const localFields = Object.fromEntries([
  "details", "usage", "nestedCalls", "timestamp", "durationMs", "api", "provider", "model", "responseModel",
  "responseId", "providerThinkingLevel", "thinkingLevel", "diagnostics", "stopReason", "deferred", "errorMessage",
  "rawStopReason", "endTurn", "customType", "display",
].map(key => [key, largeField]));
await verifyProjectedField("pi-messages", { sections: { instructions: largeField } }, localFields);
await verifyProjectedField("openai-completions", { tools: [{ type: "function", function: embeddedTool }] });
await verifyProjectedField("pi-messages", { futureProviderField: largeField }, localFields);
const ownedGuidance = "Fleet lock ownership verified for this session.";
const instructionFixture = `${process.env.FM_HOME}/AGENTS.md`;
const originalInstructions = readFileSync(instructionFixture);
let tight;
try {
  writeFileSync(instructionFixture, "temporarily changed instructions\n");
  tight = await providerRequest(first, contextCtx);
} finally {
  writeFileSync(instructionFixture, originalInstructions);
}
if (!tight?.includes("POST-COMPACTION REFRESH OMITTED")) throw new Error("stale instructions did not use the pointer");

const budgetNotices = [];
const warningCtx = {
  ...contextCtx, model: { ...contextCtx.model, contextWindow: 100 },
  hasUI: true, ui: { notify: (...args) => budgetNotices.push(args) },
};
const noWindow = { ...warningCtx, model: { ...warningCtx.model, contextWindow: undefined } };
await providerRequest(first, warningCtx);
await providerRequest(first, warningCtx);
await providerRequest(first, warningCtx, "larger".repeat(1000));
await providerRequest(first, noWindow);
await providerRequest(first, noWindow, "larger".repeat(1000));
if (budgetNotices.length !== 4 || budgetNotices.some(([, level]) => level !== "warning") ||
    budgetNotices[0][0] === budgetNotices[1][0] || budgetNotices[2][0] === budgetNotices[3][0] ||
    !budgetNotices.slice(2).every(([notice]) => notice.includes("window unavailable, headroom unavailable"))) {
  throw new Error("suppression warnings did not track changing figures and unavailable budgets");
}

stderrNotices.length = 0;
const headlessCtx = { ...warningCtx, hasUI: false };
await providerRequest(first, headlessCtx);
await providerRequest(first, headlessCtx);
await providerRequest(first, headlessCtx, "larger".repeat(1000));
if (stderrNotices.length !== 2 || stderrNotices.some((notice, index) => notice !== budgetNotices[index][0])) {
  throw new Error("headless stderr did not report the same figure-keyed suppression as the UI");
}

const expanded = await providerRequest(first, contextCtx, "forced".repeat(2000), [{ description: "A".repeat(10000) }]);
if (!expanded || Buffer.byteLength(refresh) - Buffer.byteLength(expanded) < 18000) {
  throw new Error("refresh budget excluded the effective provider prompt or tools");
}
const unsupportedCtx = {
  ...contextCtx, model: { ...contextCtx.model, api: "unsupported-provider-api" },
};
if (await first.handlers.get("context")(contextEvent, unsupportedCtx) ||
    !stderrNotices.at(-1)?.includes("finalized provider hook is unavailable") ||
    !stderrNotices.at(-1)?.includes("delivered 0 bytes")) {
  throw new Error("provider without a finalized hook did not report suppression");
}
const staged = await first.handlers.get("context")(contextEvent, contextCtx);
const marker = staged.messages.at(-1).content;
const coalesced = { role: "user", content: [
  { type: "text", text: "preserved user text" },
  { type: "text", text: marker },
  { type: "text", text: marker },
] };
const providerHook = first.handlers.get("before_provider_request");
const coalescedResult = await providerHook({ payload: { model: contextCtx.model.id, messages: [coalesced] } }, contextCtx);
const blocks = coalescedResult.messages[0].content;
if (blocks.length !== 2 || blocks[0].text !== "preserved user text" ||
    !blocks[1].text.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS") || JSON.stringify(blocks).includes(marker)) {
  throw new Error("provider hook leaked or duplicated a coalesced refresh marker");
}
const responsesCtx = { ...contextCtx, model: { ...contextCtx.model, api: "openai-responses" } };
await first.handlers.get("context")(contextEvent, responsesCtx);
const flattened = await providerHook({ payload: { model: responsesCtx.model.id, input: `original\n${marker}\n${marker}` } }, responsesCtx);
if (!flattened.input.startsWith("original\n") || flattened.input.includes(marker) ||
    flattened.input.split("COMPACT_REFRESH_CURRENT_INSTRUCTIONS").length !== 2) {
  throw new Error("Responses string input did not replace the marker exactly once");
}
await first.handlers.get("context")(contextEvent, responsesCtx);
const moved = await providerHook({ payload: { input: "ordinary", instructions: `keep ${marker}` } }, responsesCtx);
if (moved.input !== "ordinary" || moved.instructions !== "keep " ||
    !stderrNotices.at(-1)?.includes("staged content was unavailable")) {
  throw new Error("moved Responses marker was not scrubbed and reported");
}
const originalArg = process.argv[1];
const originalDeploymentMap = process.env.AZURE_OPENAI_DEPLOYMENT_NAME_MAP;
if (process.env.PI_FIXTURE_ENTRY) process.argv[1] = process.env.PI_FIXTURE_ENTRY;
process.env.AZURE_OPENAI_DEPLOYMENT_NAME_MAP = "catalog=deployment";
for (const api of ["azure-openai-responses", "openai-completions"]) {
  const azureCtx = {
    ...contextCtx, model: { ...contextCtx.model, api, provider: "azure", id: "catalog", maxTokens: 8192 },
  };
  const getAzureResponse = async (model) => {
    await first.handlers.get("context")(contextEvent, azureCtx);
    const payload = api === "azure-openai-responses"
      ? { model, input: marker, instructions: "P".repeat(4000), max_output_tokens: 8192 }
      : { model, max_completion_tokens: 8192, messages: [
          { role: "system", content: "P".repeat(4000) },
          { role: "user", content: marker },
        ] };
    const response = await providerHook({ payload }, azureCtx);
    return response.input ?? response.messages.find((message) => message.role === "user")?.content;
  };
  if (await getAzureResponse("unrelated")) throw new Error("unverified Azure deployment received a refresh");
  if (api === "openai-completions" && await getAzureResponse("deployment")) {
    throw new Error("Azure Chat Completions accepted the Responses deployment");
  }
  const azure = await getAzureResponse(api === "openai-completions" ? "catalog" : "deployment");
  if ((api === "openai-completions" || process.env.PI_FIXTURE_ENTRY) && (!azure?.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS") ||
      Buffer.byteLength(azure) + 4000 + 8192 > 65536)) {
    throw new Error(`${api} resolved Azure deployment did not receive an output-budgeted refresh: ${azure?.slice(0, 350)} (${azure ? Buffer.byteLength(azure) : 0} bytes)`);
  }
}
process.argv[1] = originalArg;
if (originalDeploymentMap === undefined) delete process.env.AZURE_OPENAI_DEPLOYMENT_NAME_MAP;
else process.env.AZURE_OPENAI_DEPLOYMENT_NAME_MAP = originalDeploymentMap;

await first.handlers.get("context")(contextEvent, contextCtx);
const toolCall = { id: "call_fixture", type: "function", function: { name: "fixture", arguments: "{}" } };
const toolResult = { role: "tool", tool_call_id: toolCall.id, content: "fixture result" };
const inlineTools = [{ type: "function", function: embeddedTool }];
for (const content of [marker, [{ type: "text", text: marker }]]) {
  await first.handlers.get("context")(contextEvent, contextCtx);
  const projected = await providerHook({ payload: { model: contextCtx.model.id, messages: [
    { role: "system", content, tools: inlineTools },
    { role: "assistant", content, tool_calls: [toolCall] },
    toolResult,
  ] } }, contextCtx);
  const empty = typeof content === "string" ? "" : [];
  const expected = [
    { role: "system", content: empty, tools: inlineTools },
    { role: "assistant", content: empty, tool_calls: [toolCall] },
    toolResult,
  ];
  if (JSON.stringify(projected.messages) !== JSON.stringify(expected)) {
    throw new Error("removing a displaced marker changed the tool declaration or call/result pair");
  }
}
await first.handlers.get("context")(contextEvent, contextCtx);
const displacedRole = await providerHook({ payload: {
  model: contextCtx.model.id, messages: [{ role: "developer", content: `keep ${marker}` }],
} }, contextCtx);
if (displacedRole.messages[0].content !== "keep " ||
    !stderrNotices.at(-1)?.includes("staged content was unavailable")) {
  throw new Error("displaced marker elevated the refresh or was not reported");
}
await first.handlers.get("context")(contextEvent, responsesCtx);
const savedPrompt = await providerHook({ payload: {
  model: responsesCtx.model.id, input: `original\n${marker}`, prompt: { id: "saved-template" },
} }, responsesCtx);
if (savedPrompt.input !== "original\n" || !stderrNotices.at(-1)?.includes("headroom unavailable")) {
  throw new Error("server-held prompt did not suppress the refresh");
}
await first.handlers.get("context")(contextEvent, responsesCtx);
const conversation = await providerHook({
  payload: { model: responsesCtx.model.id, input: `original\n${marker}`, conversation: { id: "stored-history" } },
}, responsesCtx);
if (conversation.input !== "original\n" || conversation.conversation.id !== "stored-history" ||
    !stderrNotices.at(-1)?.includes("window unavailable, headroom unavailable")) {
  throw new Error("server-held Responses history did not suppress the refresh with a diagnostic");
}
for (const [ctx, field, part] of [
  [responsesCtx, "input", { type: "input_image", file_id: "file-image" }],
  [responsesCtx, "input", { type: "input_file", file_data: "data:application/pdf;base64,AA==" }],
  [contextCtx, "messages", { type: "image_url", image_url: { url: "data:image/png;base64,AA==" } }],
  [contextCtx, "messages", { type: "image_url", image_url: { url: "https://example.invalid/image" } }],
  [contextCtx, "messages", { type: "document", source: { type: "url", url: "https://example.invalid/file" } }],
]) {
  await first.handlers.get("context")(contextEvent, ctx);
  const result = await providerHook({ payload: {
    model: ctx.model.id, [field]: [
      { role: "user", content: [part] },
      { role: "user", content: marker },
    ],
  } }, ctx);
  if (result[field].length !== 1 || !stderrNotices.at(-1)?.includes("delivered 0 bytes, window unavailable, headroom unavailable")) {
    throw new Error("remote media or file reference did not suppress the refresh");
  }
}
await first.handlers.get("context")(contextEvent, responsesCtx);
const toolOutput = { type: "function_call_output", call_id: "call_fixture",
  output: [{ type: "input_image", file_id: "file-tool-image" }] };
const withToolOutput = await providerHook({ payload: {
  model: responsesCtx.model.id, input: [toolOutput, { role: "user", content: marker }],
} }, responsesCtx);
if (withToolOutput.input.length !== 1 || withToolOutput.input[0].output[0].file_id !== "file-tool-image" ||
    !stderrNotices.at(-1)?.includes("headroom unavailable")) {
  throw new Error("media in a structured tool output did not suppress the refresh");
}
const decideWarm = first.handlers.get("cache_warming_decision");
if ((await decideWarm({ action: "warm" }, contextCtx))?.action !== "stop") {
  throw new Error("cache replay could recalculate the bounded refresh");
}
const mistralCtx = { ...contextCtx, model: { ...contextCtx.model, api: "mistral-conversations" } };
const mistralStage = await first.handlers.get("context")(contextEvent, mistralCtx);
const mistral = await providerHook({ payload: {
  model: mistralCtx.model.id, maxTokens: 8192,
  messages: [{ role: "system", content: "F".repeat(32000) },
    { role: "user", content: mistralStage.messages.at(-1).content }],
} }, mistralCtx);
if (!mistral?.messages.at(-1)?.content.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS") ||
    Buffer.byteLength(mistral.messages.map(message => message.content).join("")) + 8192 > 65536) {
  throw new Error("Mistral did not budget the finalized system prompt and output allowance");
}
for (const api of ["google-generative-ai", "google-vertex"]) {
  const ctx = { ...contextCtx, model: { ...contextCtx.model, api } };
  const stage = await first.handlers.get("context")(contextEvent, ctx);
  const slot = stage.messages.at(-1).content;
  const config = {
    systemInstruction: "F".repeat(16000), maxOutputTokens: 8192,
    tools: [{ functionDeclarations: [{ name: "read", description: "T".repeat(12000) }] }],
    abortSignal: new AbortController().signal,
  };
  const result = await providerHook({ payload: {
    model: ctx.model.id, config, contents: [{ role: "user", parts: [{ functionResponse: { response: { output: { type: "file" } } } }] }, { role: "user", parts: [{ text: slot }] }],
  } }, ctx);
  const delivered = result?.contents.at(-1)?.parts[0]?.text;
  if (!delivered?.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS") ||
      Buffer.byteLength(delivered) + 16000 + 12000 + 8192 > 65536 ||
      result.config.abortSignal !== config.abortSignal) {
    throw new Error(`${api} did not budget the finalized prompt, tools, and output`);
  }
}
const anthropicModel = { ...contextCtx.model, api: "anthropic-messages", provider: "local" };
const anthropicCtx = {
  ...contextCtx, model: anthropicModel,
  modelRegistry: { find(provider, id) {
    return provider === "local" && id === "smaller" ?
      { ...anthropicModel, id, contextWindow: 32000 } : undefined;
  } },
};
const getAnthropicRefresh = async (fallback) => {
  const stage = await first.handlers.get("context")(contextEvent, anthropicCtx);
  const result = await providerHook({ payload: {
    model: anthropicModel.id, max_tokens: 8192, fallbacks: [{ model: fallback }],
    messages: [
      { role: "assistant", content: [{ type: "tool_use", input: { file_id: "invoice-123" } }] },
      { role: "user", content: stage.messages.at(-1).content },
    ],
  } }, anthropicCtx);
  return result.messages[1]?.content;
};
const smaller = await getAnthropicRefresh("smaller");
if (!smaller?.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS") || Buffer.byteLength(smaller) + 8192 > 32000) {
  throw new Error(`Anthropic refresh ignored the smaller fallback or mistook tool data for media: ${smaller?.slice(0, 240)}`);
}
if (await getAnthropicRefresh("unverified") || !stderrNotices.at(-1)?.includes("headroom unavailable")) {
  throw new Error("unverified Anthropic fallback did not suppress the refresh");
}

for (const [api, call] of [
  ["pi-messages", { type: "toolCall", arguments: { document: "invoice-123", parts: [{ type: "image" }] } }],
  ["anthropic-messages", { type: "tool_use", input: { document: "invoice-123", parts: [{ type: "image" }] } }],
  ["bedrock-converse-stream", { toolUse: { input: { document: "invoice-123", parts: [{ type: "image" }] } } }],
]) {
  const ctx = { ...contextCtx, model: { ...contextCtx.model, api } };
  const stage = await first.handlers.get("context")(contextEvent, ctx);
  const slot = stage.messages.at(-1).content;
  const messages = [
    { role: "assistant", content: [call] },
    { role: "user", content: [{ text: slot }] },
  ];
  const body = api === "pi-messages" ? { context: { messages } } : { messages };
  const result = await providerHook({ payload: { model: ctx.model.id, ...body } }, ctx);
  const delivered = (result.context?.messages ?? result.messages).at(-1)?.content?.[0]?.text;
  if (!delivered?.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS")) {
    throw new Error(`${api} classified opaque tool arguments as media`);
  }
}
const cacheControl = { type: "ephemeral", ttl: "1h" };
const originalBlocks = [{ type: "text", text: "original prompt" },
  { type: "image", source: { type: "base64", data: "AA==" } }];
const anthropicUser = { role: "user", content: originalBlocks };
const anthropicAssistant = { role: "assistant", content: [{ type: "text", text: "answer" }] };
const anthropicSystem = { role: "system", content: "system instruction" };
const ineligibleTail = { role: "system", content: [{ type: "text", text: "earlier text" }, { type: "thinking", thinking: "tail" }] };
for (const [original, expected] of [
  [[anthropicUser], [{ ...anthropicUser, content: [originalBlocks[0], { ...originalBlocks[1], cache_control: cacheControl }] }]],
  [[anthropicUser, anthropicAssistant], [anthropicUser, anthropicAssistant]],
  [[anthropicUser, anthropicSystem], [anthropicUser, { ...anthropicSystem, content: [
    { type: "text", text: anthropicSystem.content, cache_control: cacheControl },
  ] }]],
  [[anthropicUser, ineligibleTail], [anthropicUser, ineligibleTail]],
]) {
  const stage = await first.handlers.get("context")(contextEvent, anthropicCtx);
  const suppression = await providerHook({ payload: {
    model: anthropicModel.id, messages: [
      ...original,
      { role: "user", content: [{ type: "text", text: stage.messages.at(-1).content, cache_control: cacheControl }] },
    ],
  } }, anthropicCtx);
  if (JSON.stringify(suppression.messages) !== JSON.stringify(expected) || originalBlocks[1].cache_control) {
    throw new Error(`Anthropic suppression changed cache placement for a ${original.at(-1).role}-ended request`);
  }
}
const bedrockCtx = { ...contextCtx, model: { ...contextCtx.model, api: "bedrock-converse-stream" } };
const cachePoint = { cachePoint: { type: "default" } };
const bedrockBlocks = [{ text: "original prompt" }, { image: { format: "png", source: { bytes: "AA==" } } }];
const originalUser = { role: "user", content: bedrockBlocks };
const originalAssistant = { role: "assistant", content: [{ text: "original answer" }] };
for (const [original, expected] of [
  [[originalUser], [{ ...originalUser, content: [...bedrockBlocks, cachePoint] }]],
  [[originalUser, originalAssistant], [originalUser, originalAssistant]],
]) {
  const stage = await first.handlers.get("context")(contextEvent, bedrockCtx);
  const suppression = await providerHook({ payload: {
    modelId: bedrockCtx.model.id, messages: [
      ...original,
      { role: "user", content: [{ text: stage.messages.at(-1).content }, cachePoint] },
    ],
  } }, bedrockCtx);
  if (JSON.stringify(suppression.messages) !== JSON.stringify(expected) || bedrockBlocks.length !== 2) {
    throw new Error(`Bedrock suppression changed cache placement for a ${original.at(-1).role}-ended request`);
  }
}
const pointerPayload = {
  model: contextCtx.model.id, tools: [],
  messages: [{ role: "system", content: "S".repeat(4000) },
    ...contextEvent.messages, { role: "user", content: tight }],
};
const rawMessageBytes = messages => messages.reduce((sum, { role, content }) =>
  sum + Buffer.byteLength("role" + role + "content" + content), 0);
const tightLimit = rawMessageBytes(pointerPayload.messages) + 1024;
const exact = { ...contextCtx, model: { ...contextCtx.model, contextWindow: tightLimit } };
try {
  writeFileSync(instructionFixture, "temporarily changed instructions\n");
  const atLimit = await providerRequest(first, exact);
  const below = await providerRequest(first, { ...exact, model: { ...exact.model, contextWindow: tightLimit - 1 } });
  if (atLimit !== tight || below) {
    throw new Error(`tight pointer did not respect the raw UTF-8 limit: ${tightLimit}, ${JSON.stringify([tight, atLimit, below])}`);
  }
} finally {
  writeFileSync(instructionFixture, originalInstructions);
}
const inactiveTools = { get description() { throw new Error("inactive payload was measured"); } };
if (await providerHook({ payload: { input: "ordinary request", tools: inactiveTools } }, responsesCtx)) {
  throw new Error("inactive Responses payload was rewritten");
}
await first.handlers.get("context")(contextEvent, warningCtx);
await providerHook({ payload: { messages: contextEvent.messages } }, warningCtx);
if (!budgetNotices.at(-1)?.[0].includes("staged content was unavailable")) {
  throw new Error("lost refresh marker did not produce a measured warning");
}

const routedCtx = { ...warningCtx, model: { api: "pi-virtual", contextWindow: 131072 } };
if (await providerRequest(first, routedCtx) ||
    !budgetNotices.at(-1)?.[0].includes("routed model window (catalog window 131072")) {
  throw new Error("unresolved virtual model received a refresh or lacked a measured warning");
}

const restored = makePi();
const restoredExtension = await import(`${pathToFileURL(process.env.EXT).href}?restore=${Date.now()}`);
restoredExtension.default(restored.api);
const branch = [
  { type: "compaction" },
  first.entries[0],
  { type: "message", message: { role: "assistant" } },
];
await restored.handlers.get("session_start")(
  { reason: "reload" },
  { sessionManager: { getHeader: () => ({ timestamp: new Date().toISOString() }), getBranch: () => branch }, hasUI: false },
);
const restoredResult = await providerRequest(restored, contextCtx);
if (!restoredResult?.includes("COMPACT_REFRESH_CURRENT_INSTRUCTIONS")) {
  throw new Error("durable non-context refresh state was not restored after reload");
}
if (restored.sent.length !== 0) throw new Error("reload restoration persisted or triggered a model message");

if (Buffer.byteLength(refresh) - Buffer.byteLength(restoredResult) < 15000) {
  throw new Error("older Pi did not conservatively reserve the default");
}
const navigate = (getBranch) => restored.handlers.get("session_tree")(
  { type: "session_tree" }, { ...sessionCtx, sessionManager: { ...sessionCtx.sessionManager, getBranch } },
);
await navigate(() => [...branch, { type: "compaction" }]);
if (await providerRequest(restored, contextCtx)) {
  throw new Error("tree navigation leaked the previous branch's refresh");
}
await navigate(() => branch);
if (!(await providerRequest(restored, contextCtx))) {
  throw new Error("tree navigation did not restore the selected branch's refresh");
}

process.env.NO_MISTAKES_GATE = "1";
await first.handlers.get("session_compact")({}, sessionCtx);
if (first.entries.length !== 1) throw new Error("ineligible compaction persisted refresh state");
if (await providerRequest(first, contextCtx)) {
  throw new Error("ineligible compaction retained or injected refresh context");
}
if (await decideWarm({ action: "warm" }, contextCtx)) {
  throw new Error("cache warming changed after the refresh was cleared");
}
delete process.env.NO_MISTAKES_GATE;

for (const reason of ["reload", "resume", "fork"]) {
  for (const tail of [[], [{ type: "custom", customType: first.entries[0].customType, data: { version: 1 } }]]) {
    await restored.handlers.get("session_start")(
      { reason },
      { ...sessionCtx, sessionManager: { ...sessionCtx.sessionManager,
        getBranch: () => [...branch, { type: "compaction" }, ...tail] } },
    );
    if (await providerRequest(restored, contextCtx)) {
      throw new Error(`${reason} synthesized refresh without valid state after latest compaction`);
    }
    await restored.handlers.get("session_shutdown")({});
  }
}

const home = process.env.FM_HOME;
unlinkSync(syntheticLock);
renameSync(lockLibrary + ".real", lockLibrary);
renameSync(`${home}/bin/fm-session-start.real`, `${home}/bin/fm-session-start.sh`);
process.env.FM_SESSION_START_TIMEOUT = "20";
process.env.FM_TASKS_AXI_COMPATIBLE = "0";
const initialRunner = `${home}/bin/fm-sessionstart-run.sh`;
const initialCompletion = `${home}/state/.session-start-complete`;
const networkStarts = `${home}/state/network-starts`;
const compactBeforeStartup = spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
if (compactBeforeStartup.status !== 0 || existsSync(initialCompletion) || existsSync(networkStarts)) {
  throw new Error("compact before startup marked ordinary work complete");
}
function compactDiagnosticSummary(result, allowEmpty = false) {
  const lines = result.stdout.split("\n").filter(line => line.startsWith("Bootstrap reported diagnostics needing review"));
  if (result.status !== 0 || (lines.length !== 1 && !(allowEmpty && lines.length === 0))) {
    throw new Error(`expected one compact diagnostic summary: ${result.status} ${result.stdout.slice(0, 1800)}`);
  }
  return lines[0] ?? "";
}

const bootstrap = `${home}/bin/fm-bootstrap.sh`;
const invalidData = `${home}/inaccessible-backlog`;
const bootstrapTask = `${home}/state/bootstrap-fixture.meta`;
writeFileSync(invalidData, "not a directory\n");
writeFileSync(bootstrapTask, "kind=ship\n");
renameSync(`${home}/bin/fm-bootstrap.fixture`, bootstrap);
try {
  const env = { ...process.env, FM_DATA_OVERRIDE: invalidData, FM_BOOTSTRAP_NETWORK: "skip" };
  const failedBootstrap = spawnSync(bootstrap, [], { encoding: "utf8", env });
  const failedRefresh = spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8", env });
  if (failedBootstrap.status !== 1 || !failedBootstrap.stderr.includes("cannot access configured backlog data directory") ||
      failedRefresh.status !== 0 || !failedRefresh.stdout.includes("Bootstrap failed during digest rendering (exit 1).") ||
      failedRefresh.stdout.includes("cannot access configured backlog data directory")) {
    throw new Error(`compact lost the neutral backlog failure fact: ${failedBootstrap.stderr} / ${failedRefresh.stdout.slice(0, 1200)}`);
  }
  await fs.mkdir(`${home}/data`, { recursive: true });
  const backlogConfig = `${home}/config/backlog-backend`;
  const prFlag = `${home}/config/pr-health-monitor`;
  const prHealth = `${home}/bin/fm-pr-health.sh`;
  writeFileSync(backlogConfig, "manual\n");
  writeFileSync(prFlag, "");
  writeFileSync(prHealth, "#!/bin/sh\nexit 1\n", { mode: 0o755 });
  try {
    const ordinaryBootstrap = spawnSync(bootstrap, [], {
      encoding: "utf8", env: { ...process.env, FM_BOOTSTRAP_NETWORK: "skip" },
    });
    const coverageRefresh = spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
    if (ordinaryBootstrap.status !== 0 || !ordinaryBootstrap.stdout.includes("MISSING: the PR health monitor could not be armed") ||
        ordinaryBootstrap.stdout.includes("BOOTSTRAP_COVERAGE_FAILED") || coverageRefresh.status !== 0 ||
        !compactDiagnosticSummary(coverageRefresh).includes("MISSING") ||
        coverageRefresh.stdout.includes("could not be armed") || coverageRefresh.stdout.includes("Bootstrap failed during")) {
      throw new Error(`compact lost the zero-exit coverage failure: ${ordinaryBootstrap.status} ${ordinaryBootstrap.stdout} / ${coverageRefresh.stdout.slice(0, 1800)}`);
    }
    const relayEnv = `${home}/.env`;
    writeFileSync(relayEnv, "FMX_PAIRING_TOKEN=fixture-relay-token\n");
    try {
      for (const artifact of ["state/x-watch.check.sh", "config/x-mode.env"]) {
        const blockedPath = `${home}/${artifact}`;
        await fs.mkdir(blockedPath);
        try {
          const ordinaryRelay = spawnSync(bootstrap, [], {
            encoding: "utf8", env: { ...process.env, FM_BOOTSTRAP_NETWORK: "skip" },
          });
          const compactRelay = spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
          if (ordinaryRelay.status !== 0 || !ordinaryRelay.stdout.includes("failed to arm relay poll shim or 30s cadence") ||
              ordinaryRelay.stdout.includes("BOOTSTRAP_COVERAGE_FAILED") || compactRelay.status !== 0 ||
              !compactDiagnosticSummary(compactRelay).includes("FMX") ||
              compactRelay.stdout.includes("failed to arm relay poll shim") || compactRelay.stdout.includes("Bootstrap failed during")) {
            throw new Error(`compact lost the Relay coverage failure for ${artifact}: ${ordinaryRelay.status} ${ordinaryRelay.stdout} / ${compactRelay.stdout.slice(0, 1800)}`);
          }
        } finally {
          await fs.rmdir(blockedPath);
        }
      }
    } finally {
      unlinkSync(relayEnv);
    }
  } finally {
    unlinkSync(backlogConfig);
    unlinkSync(prFlag);
    unlinkSync(prHealth);
  }

  const transitionLib = `${home}/bin/fm-backlog-transition-lib.sh`;
  const originalTransitionLib = readFileSync(transitionLib);
  const outcomes = ["closed_incomplete", "retained_incomplete", "closed"];
  const replayMarkers = outcomes.map(outcome => `${home}/state/fixture-${outcome}.backlog-close`);
  const bootstrapEnv = { ...process.env, FM_BOOTSTRAP_NETWORK: "skip" };
  const runCompact = () => spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
  try {
    await fs.appendFile(transitionLib, `
fm_backlog_transition_applies() { return 0; }
fm_backlog_close_marker_replay() {
  FM_BACKLOG_CLOSE_REPLAY_RESULT=\${2##*/}
  FM_BACKLOG_CLOSE_REPLAY_RESULT=\${FM_BACKLOG_CLOSE_REPLAY_RESULT%.backlog-close}
  FM_BACKLOG_CLOSE_REPLAY_RESULT=\${FM_BACKLOG_CLOSE_REPLAY_RESULT#fixture-}
  if [ "\${FM_TEST_RETIRE_CLOSE_MARKER:-0}" = 1 ]; then rm -f -- "$2"; fi
}
`);
    const baseline = compactDiagnosticSummary(runCompact(), true);
    const count = line => line ? Number(line.match(/\((\d+) lines; prefixes:/)?.[1]) : 0;
    for (const [index, outcome] of outcomes.entries()) {
      const label = `fixture-${outcome}`;
      const marker = replayMarkers[index];
      writeFileSync(marker, "");
      const ordinary = spawnSync(bootstrap, [], { encoding: "utf8", env: bootstrapEnv });
      const compact = runCompact();
      unlinkSync(marker);
      const summary = compactDiagnosticSummary(compact, true);
      const incomplete = outcome.endsWith("_incomplete");
      const detail = `Backlog cleanup for ${label} reported ${outcome}. Its endpoint or local copy may remain.`;
      if (ordinary.status !== 0 ||
          !ordinary.stdout.split("\n").some(line => line.startsWith("BOOTSTRAP_INFO:") && line.includes(`for ${label} `)) ||
          count(summary) !== count(baseline) + Number(incomplete) ||
          compact.stdout.includes(detail) !== incomplete ||
          compact.stdout.includes(`for ${label} that an interrupted cleanup`) ||
          compact.stdout.includes("should be reconciled")) {
        throw new Error(`compact mishandled cleanup outcome ${outcome}: ${ordinary.stdout} / ${summary}`);
      }
      if (outcome === "retained_incomplete") {
        writeFileSync(marker, "");
        const stallFlag = `${home}/config/pr-health-monitor`;
        const stallScript = `${home}/bin/fm-pr-health.sh`;
        const stallStarted = `${home}/state/cleanup-stall-started`;
        writeFileSync(stallFlag, "");
        writeFileSync(stallScript, `#!/bin/sh\n: > "${stallStarted}"\nexec sleep 60\n`, { mode: 0o755 });
        process.env.FM_TEST_RETIRE_CLOSE_MARKER = "1";
        try {
          await restored.handlers.get("session_compact")({}, sessionCtx);
        } finally {
          delete process.env.FM_TEST_RETIRE_CLOSE_MARKER;
          unlinkSync(stallFlag);
          unlinkSync(stallScript);
        }
        const saved = restored.entries.at(-1);
        if (!existsSync(stallStarted) || existsSync(marker) || saved?.data.raw !== "" ||
            saved?.data.cleanup?.filter(row => row.task === label && row.outcome === outcome).length !== 1) {
          throw new Error("retired cleanup outcome was not saved with the refresh");
        }
        await navigate(() => [...branch, { type: "compaction" }, saved]);
        const pointerContext = contextCtx;
        const instructionsBeforePointer = readFileSync(instructionFixture);
        let pointer;
        try {
          writeFileSync(instructionFixture, "temporarily changed instructions while restoring cleanup\n");
          pointer = await providerRequest(restored, pointerContext);
          if (pointer) {
            const notices = [];
            const window = Math.max(saved.data.reserveTokens, 16384) + rawMessageBytes([...pointerPayload.messages.slice(0, 1), ...contextEvent.messages, { role: "user", content: pointer }]) - 1;
            const below = { ...pointerContext, model: { ...pointerContext.model, contextWindow: window },
              hasUI: true, ui: { notify: notice => notices.push(notice) } };
            if (await providerRequest(restored, below) || !notices.some(notice => notice.includes("SUPPRESSED") && notice.includes(detail))) {
              throw new Error("refresh did not suppress and warn when mandatory cleanup details could not fit");
            }
          }
        } finally {
          writeFileSync(instructionFixture, instructionsBeforePointer);
        }
        if (!pointer?.includes("POST-COMPACTION REFRESH OMITTED") || pointer.split(detail).length !== 2) {
          throw new Error("restored pointer lost the retired cleanup outcome");
        }
      }
    }
  } finally {
    writeFileSync(transitionLib, originalTransitionLib);
    for (const marker of replayMarkers) if (existsSync(marker)) unlinkSync(marker);
  }

  const treehouseRoot = `${home}/treehouse-fixture`;
  const poolFlag = `${home}/config/treehouse-pool-report`;
  const handoffDir = `${home}/data/handoff`;
  const outbox = `${handoffDir}/fixture.outbox.md`;
  const shimDir = `${home}/bootstrap-fixture-bin`;
  await fs.mkdir(`${treehouseRoot}/pool`, { recursive: true });
  await fs.mkdir(handoffDir, { recursive: true });
  await fs.mkdir(shimDir);
  writeFileSync(poolFlag, "");
  const poolState = `${treehouseRoot}/pool/treehouse-state.json`;
  writeFileSync(poolState, JSON.stringify({ worktrees: [{ path: home }] }));
  writeFileSync(outbox, "# Handoff outbox\n");
  const awkShim = `${shimDir}/awk`;
  writeFileSync(awkShim,
    '#!/bin/sh\ncase "$2" in */fixture.outbox.md) exit 2;; esac\n' +
    'PATH=$BOOTSTRAP_FIXTURE_PATH exec awk "$@"\n', { mode: 0o755 });
  try {
    const env = { ...process.env, TREEHOUSE_ROOT: treehouseRoot, FM_BOOTSTRAP_NETWORK: "skip",
      PATH: `${shimDir}:${process.env.PATH}`, BOOTSTRAP_FIXTURE_PATH: process.env.PATH };
    const healthy = spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8", env });
    const healthySummary = compactDiagnosticSummary(healthy);
    writeFileSync(poolState, JSON.stringify({ worktrees: [{ path: `${home}/missing-treehouse-checkout` }] }));
    const ordinary = spawnSync(bootstrap, [], { encoding: "utf8", env });
    const compact = spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8", env });
    const summary = compactDiagnosticSummary(compact);
    const diagnosticCount = line => Number(line.match(/\((\d+) lines; prefixes:/)?.[1]);
    const readableEnv = { ...env, PATH: process.env.PATH };
    const ordinaryReadable = spawnSync(bootstrap, [], { encoding: "utf8", env: readableEnv });
    const readable = spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], {
      encoding: "utf8", env: readableEnv,
    });
    const readableSummary = compactDiagnosticSummary(readable);
    if (ordinaryReadable.status !== 0 ||
        !ordinaryReadable.stdout.includes("SECONDMATE_HANDOFF: secondmate fixture: pending delivery: 0 item(s)") ||
        readableSummary.includes("SECONDMATE_HANDOFF") ||
        diagnosticCount(summary) !== diagnosticCount(readableSummary) + 1) {
      throw new Error(`empty handoff outbox affected compact diagnostics: ${ordinaryReadable.stdout} / ${readableSummary}`);
    }
    if (ordinary.status !== 0 || !ordinary.stdout.includes("project path unavailable:") ||
        !ordinary.stdout.includes("TREEHOUSE_POOL_REPORT: scanned 1 pools") ||
        healthySummary.includes("TREEHOUSE_POOL_REPORT") ||
        diagnosticCount(summary) !== diagnosticCount(healthySummary) + 1 ||
        !ordinary.stdout.includes("pending delivery: unknown item(s)") ||
        !summary.includes("TREEHOUSE_POOL_REPORT") || !summary.includes("SECONDMATE_HANDOFF") ||
        compact.stdout.includes("missing-treehouse-checkout") || compact.stdout.includes("pending delivery: unknown")) {
      throw new Error(`compact lost or leaked bootstrap diagnostics: ${ordinary.stdout} / ${summary}`);
    }
  } finally {
    unlinkSync(poolFlag);
    unlinkSync(outbox);
  }

  const realBootstrap = `${bootstrap}.real`;
  renameSync(bootstrap, realBootstrap);
  try {
    writeFileSync(bootstrap,
      "#!/bin/sh\nprintf '%s\\n' 'BOOTSTRAP_INFO: quiet fact' 'FUTURE-CHECK_2: secret diagnostic' " +
      "'FUTURE-CHECK_2: another secret' '' 'unprefixed private detail' >&2\n", { mode: 0o755 });
    const compact = spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
    if (compactDiagnosticSummary(compact) !==
        "Bootstrap reported diagnostics needing review (3 lines; prefixes: FUTURE-CHECK_2, (unprefixed))." ||
        /quiet fact|secret diagnostic|another secret|private detail/.test(compact.stdout)) {
      throw new Error(`compact mishandled unknown bootstrap diagnostics: ${compactDiagnosticSummary(compact)}`);
    }
  } finally {
    renameSync(realBootstrap, bootstrap);
  }

} finally {
  unlinkSync(bootstrap);
  unlinkSync(bootstrapTask);
}
const clear = spawnSync(initialRunner, ["--source", "clear", "--pi-prerequisite"], { encoding: "utf8" });
if (clear.status !== 0 || !clear.stdout.includes("SESSION START - ") ||
    !existsSync(initialCompletion) || readFileSync(networkStarts, "utf8") !== "--locked 1\n") {
  throw new Error(`clear after compact skipped initial locked network sweeps: ${clear.status} ${clear.stderr}`);
}
const beforeCompactStat = await fs.stat(initialCompletion);
const beforeCompactMarker = readFileSync(initialCompletion);
const compactAfterStartup = spawnSync(initialRunner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
const afterCompactStat = await fs.stat(initialCompletion);
if (compactAfterStartup.status !== 0 || !readFileSync(initialCompletion).equals(beforeCompactMarker) ||
    beforeCompactStat.ino !== afterCompactStat.ino || beforeCompactStat.mtimeMs !== afterCompactStat.mtimeMs ||
    readFileSync(networkStarts, "utf8") !== "--locked 1\n") {
  throw new Error("compact rewrote the ordinary startup completion marker");
}
const detachFlag = `${home}/state/detach-network`;
const networkPid = `${home}/state/network-pid`;
writeFileSync(detachFlag, "");
let startupDeadline;
try {
  await first.handlers.get("session_start")({ reason: "startup" }, sessionCtx);
  const firstPrompt = await Promise.race([
    first.handlers.get("before_agent_start")({ prompt: "first prompt" }, sessionCtx),
    new Promise((_, reject) => {
      startupDeadline = setTimeout(() => reject(new Error("lingering network worker delayed the first prompt")), 15000);
    }),
  ]);
  if (!JSON.stringify(firstPrompt)?.includes("NETWORK CHECKS") || !existsSync(networkPid)) {
    throw new Error("real startup digest or detached network worker did not run");
  }
  process.kill(Number(readFileSync(networkPid, "utf8")), 0);
} finally {
  clearTimeout(startupDeadline);
  unlinkSync(detachFlag);
  if (existsSync(networkPid)) {
    try { process.kill(Number(readFileSync(networkPid, "utf8"))); } catch {}
  }
}
process.env.FM_SESSION_START_TIMEOUT = "12";
writeFileSync(`${home}/state/failed`, "");
const runner = `${home}/bin/fm-sessionstart-run.sh`;
const ordinary = spawnSync(runner, ["--source", "compact"], { encoding: "utf8" });
if (ordinary.status !== 0 || !ordinary.stdout.includes("partial digest")) {
  throw new Error(`ordinary compact hook lost its partial output or always-zero behavior: ${ordinary.status} ${ordinary.stdout} ${ordinary.stderr}`);
}
const prerequisite = spawnSync(runner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
if (prerequisite.status !== 124 || !prerequisite.stdout.includes("partial digest")) {
  throw new Error(`timed partial digest did not propagate failure: ${prerequisite.status} ${prerequisite.stdout}`);
}
const notices = [];
await first.handlers.get("session_compact")({}, {
  ...sessionCtx, hasUI: true, ui: { notify: (...args) => notices.push(args) },
});
const failedRefresh = first.entries.at(-1)?.data;
if (first.entries.length !== 2 || failedRefresh?.raw !== "" || failedRefresh.lockVerdict !== "owned" ||
    !(failedRefresh.observedBytes >= Buffer.byteLength("partial digest"))) {
  throw new Error("eligible failure lost its measured durable fallback");
}
if (!notices.some(([notice, level]) => level === "warning" &&
    notice.includes(`observed ${failedRefresh.observedBytes} refresh bytes, delivered 0 bytes, headroom unavailable`))) {
  throw new Error("eligible failure lost its measured warning");
}
const fallback = await providerRequest(first, contextCtx);
if (!fallback?.includes("/AGENTS.md completely") ||
    !fallback.includes("captain.md, captain-shared.md, and learnings.md") ||
    fallback.includes("READ-ONLY SESSION")) {
  throw new Error("eligible failure lost its fallback or inferred a refusal from quoted prose");
}
unlinkSync(`${home}/state/failed`);
const lockScript = `${home}/bin/fm-lock.sh`;
renameSync(lockScript, lockScript + ".real");
writeFileSync(lockScript, "#!/usr/bin/env bash\nsleep 30\n", { mode: 0o755 });
try {
  await first.handlers.get("session_compact")({}, sessionCtx);
} finally {
  renameSync(lockScript + ".real", lockScript);
}
const heldLock = readFileSync(syntheticLock);
if (!(await providerRequest(first, contextCtx))?.includes("POST-COMPACTION REFRESH OMITTED")) {
  throw new Error("an unavailable digest did not fall back after an owned probe");
}
unlinkSync(syntheticLock);
const unavailable = await providerRequest(first, contextCtx);
if (first.entries.at(-1)?.data.lockVerdict !== "unavailable" ||
    !unavailable?.includes("Verify this session owns the fleet lock before mutating fleet state.")) {
  throw new Error("failure before the lock check gave the model an unrestricted fallback");
}
stderrNotices.length = 0;
if (await providerRequest(first, exact) || !stderrNotices.at(-1)?.includes("SUPPRESSED")) {
  throw new Error("unavailable-verdict fallback was not loudly suppressed at the owned pointer budget");
}

const unavailableEntry = first.entries.at(-1);
const currentInstructionBlock = () => "Apply it as the current Firstmate instruction contract.\n\n" +
  readFileSync(`${home}/AGENTS.md`, "utf8");
restored.api.getSettings = first.api.getSettings;
await navigate(() => [...branch, { type: "compaction" }, {
  ...unavailableEntry, data: { ...unavailableEntry.data, raw: currentInstructionBlock() + "Short saved digest", hardTruncated: false, agentsBlock: true,
    agentsFingerprint: first.entries[0].data.agentsFingerprint },
}]);
const fullUnavailable = await providerRequest(restored, contextCtx);
if (!fullUnavailable?.includes("Verify this session owns the fleet lock before mutating fleet state.") ||
    !fullUnavailable.includes("POST-COMPACTION REFRESH OMITTED") ||
    fullUnavailable.includes("Short saved digest")) {
  throw new Error("full restored digest bypassed mandatory ownership verification");
}

writeFileSync(syntheticLock, heldLock);
const shortFull = await providerRequest(restored, contextCtx);
if (!shortFull?.includes("Short saved digest")) throw new Error("verified lock did not restore the full digest");
const fullLimit = rawMessageBytes([...pointerPayload.messages.slice(0, -1), { role: "user", content: shortFull }]) + 1024;
const tightFullCtx = { ...contextCtx, model: { ...contextCtx.model, contextWindow: fullLimit } };
if (await providerRequest(restored, tightFullCtx) !== shortFull ||
    await providerRequest(restored, { ...tightFullCtx, model: { ...tightFullCtx.model, contextWindow: fullLimit - 1 } })) {
  throw new Error("full refresh was not preferred when only the full digest fit");
}

process.env.FM_SESSION_START_TIMEOUT = "20";
const stateDir = `${home}/state`;
const drain = `${home}/bin/fm-wake-drain.sh`;
writeFileSync(`${stateDir}/task1.status`, "note: baseline\n");
const primeDrain = spawnSync(drain, { encoding: "utf8" });
if (primeDrain.status !== 0 || primeDrain.stderr) {
  throw new Error(`could not prime wake presentation: ${primeDrain.error ?? primeDrain.stderr}`);
}
writeFileSync(`${stateDir}/task1.status`,
  "note: baseline\nnote: captain approved the REST endpoint\nneeds-decision [key=api-shape]: choose response format\n");
writeFileSync(`${stateDir}/.wake-queue`, "100\t7\tcheck\tcompact-wake\tcheck: wake retained across compaction\n");
const presentationPaths = [".wake-queue", ".status-presentation-cursor", ".task1.open-decisions-cursor"]
  .map((file) => `${stateDir}/${file}`);
const presentationBefore = presentationPaths.map((file) => readFileSync(file));
const assertWakesPending = () => {
  if (!presentationPaths.every((file, index) => readFileSync(file).equals(presentationBefore[index]))) {
    throw new Error("full Pi compact digest advanced wake presentation");
  }
};
const completion = `${stateDir}/.session-start-complete`;
if (existsSync(completion)) unlinkSync(completion);
const lateTimeout = `${stateDir}/late-timeout`;
const staleWatcher = `${stateDir}/test-stale-watcher`;
const watcherTask = `${stateDir}/watcher-task.meta`;
const watcherBanner = `${stateDir}/.guard-watcher-stale-banner`;
writeFileSync(staleWatcher, "");
writeFileSync(watcherTask, "window=firstmate:fm-task\nkind=ship\n");
writeFileSync(lateTimeout, "");
const late = spawnSync(runner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
unlinkSync(lateTimeout);
if (late.status !== 124 || !existsSync(`${stateDir}/late-timeout-reached`) || !late.stdout.includes("CURRENT AGENTS.md") ||
    !late.stdout.includes("SESSION START - ")) {
  throw new Error(`full Pi compact digest did not time out after the wake stage: ${late.status} ${late.stderr} ${late.stdout.slice(-2400)}`);
}
assertWakesPending();
if (existsSync(watcherBanner)) throw new Error("failed compaction consumed the watcher alarm");
const agentsFile = `${home}/AGENTS.md`;
writeFileSync(agentsFile, "AGENTS_REVISION=B\n");
const recoveryFlag = `${stateDir}/track-recovery`;
writeFileSync(recoveryFlag, "");
try {
  await first.handlers.get("session_compact")({}, sessionCtx);
} finally {
  unlinkSync(recoveryFlag);
}
const recovery = readFileSync(`${stateDir}/recovery-log`, "utf8").trim().split("\n");
if (JSON.stringify(recovery) !== JSON.stringify([
  "fm-branch-outcome.sh seed-tail pending",
  "fm-lease.sh sweep pending",
  "fm-guard.sh check pending",
]) || existsSync(completion)) {
  throw new Error(`full compact did not recover locally without marking startup complete: ${recovery}`);
}
const ownedEntry = first.entries.at(-1);
const ownedDelivery = await providerRequest(first, contextCtx);
if (ownedEntry?.data.lockVerdict !== "owned" ||
    !ownedEntry.data.raw.includes("SESSION START - ") || !ownedEntry.data.raw.includes("AGENTS_REVISION=B") ||
    !ownedEntry.data.raw.includes("ROLE_REPORT_FIXTURE") || ownedEntry.data.raw.includes("READ-ONLY SESSION") ||
    !ownedEntry.data.queuedWork ||
    !ownedDelivery?.includes("present current rows with bin/fm-wake-drain.sh")) {
  throw new Error(`successful owned refresh lost guidance: ${ownedEntry?.data.lockVerdict} / ${ownedEntry?.data.queuedWork} / ${ownedDelivery?.slice(0, 400)}`);
}
assertWakesPending();
if (existsSync(watcherBanner)) throw new Error("pointer-only compaction consumed the watcher alarm");
const watcherDrain = spawnSync(drain, { encoding: "utf8" });
const bannerText = "WATCHER DOWN - SUPERVISION IS OFF";
const repairText = "repair a missing or failed watcher cycle with the Pi tool fm_watch_arm_pi";
if (watcherDrain.status !== 0 || watcherDrain.stderr.split(bannerText).length !== 2 ||
    watcherDrain.stderr.split(repairText).length !== 2 || !existsSync(watcherBanner)) {
  throw new Error(`next ordinary drain lost the full watcher alarm: ${watcherDrain.stderr}`);
}
const repeatedWatcherDrain = spawnSync(drain, { encoding: "utf8" });
if (repeatedWatcherDrain.status !== 0 || repeatedWatcherDrain.stderr.includes(bannerText) ||
    repeatedWatcherDrain.stderr.includes(repairText) ||
    !repeatedWatcherDrain.stderr.includes("full banner already printed this episode")) {
  throw new Error(`ordinary drain repeated or lost the watcher episode: ${repeatedWatcherDrain.stderr}`);
}
unlinkSync(staleWatcher);
unlinkSync(watcherTask);
const ordinaryDrain = watcherDrain;
const stderrWithoutBanner = ordinaryDrain.stderr.replace(/^●[^\n]*\n/gm, "");
const unexpectedDrainStderr = stderrWithoutBanner.split("\n").some((line) =>
  line && !line.startsWith("WARNING: queued wakes pending") &&
  !line.startsWith("WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-through 7 "));
if (ordinaryDrain.status !== 0 || unexpectedDrainStderr || !["check: wake retained across compaction", "UNREAD STATUS",
    "task1 note: captain approved the REST endpoint", "OPEN DECISIONS", "choose response format"]
    .every((record) => ordinaryDrain.stdout.includes(record))) {
  throw new Error(`ordinary drain lost pending records: ${ordinaryDrain.error ?? ordinaryDrain.stderr}\n${ordinaryDrain.stdout}`);
}
unlinkSync(`${stateDir}/.wake-queue`);
const roomyCtx = { ...contextCtx, model: { ...contextCtx.model, contextWindow: 1000000 } };
const revisionBRefresh = await providerRequest(first, roomyCtx);
if (!revisionBRefresh?.includes("AGENTS_REVISION=B")) throw new Error("revision B never reached the model");
contextEvent.messages.push({ role: "assistant", content: "The current instructions say AGENTS_REVISION=B." });
writeFileSync(agentsFile, "AGENTS_REVISION=A\n");
try {
  await restored.handlers.get("session_compact")({}, sessionCtx);
  const reverted = restored.entries.at(-1)?.data;
  const delivered = await providerRequest(restored, roomyCtx);
  const instructions = delivered?.split("Apply it as the current Firstmate instruction contract.\n\n")[1];
  const revisionA = "AGENTS_REVISION=A\n";
  if (!instructions?.startsWith(revisionA) || delivered.includes("AGENTS_REVISION=B") ||
      reverted?.agentsFingerprint !== "sha256:" + createHash("sha256")
        .update(instructions.slice(0, revisionA.length)).digest("hex")) {
    throw new Error("compaction attested startup revision A without delivering its instruction bytes");
  }
  const legacy = { ...reverted, version: 1, raw: "Legacy digest without reverted instructions" };
  delete legacy.agentsBlock;
  await navigate(() => [...branch, { type: "compaction" }, { ...ownedEntry, data: legacy }]);
  const legacyDelivery = await providerRequest(restored, roomyCtx);
  if (!legacyDelivery?.includes("supersedes every retained instruction copy and must be read before fleet action") ||
      legacyDelivery.includes(legacy.raw)) {
    throw new Error("legacy refresh attested omitted instructions after A-to-B-to-A restore");
  }
} finally {
  contextEvent.messages.pop();
  writeFileSync(agentsFile, "AGENTS_REVISION=B\n");
}
const longRevision = "AGENTS_REVISION=B-long\n" + "I".repeat(30000) + "\nCHANGED_FLEET_RULE=wait\n";
writeFileSync(agentsFile, longRevision);
try {
  await restored.handlers.get("session_compact")({}, sessionCtx);
  const longDigest = restored.entries.at(-1)?.data.raw;
  const partialBudget = { ...contextCtx, model: { ...contextCtx.model, contextWindow: 24000 } };
  const delivery = await providerRequest(restored, partialBudget);
  if (!longDigest?.includes("CHANGED_FLEET_RULE=wait") ||
      !delivery?.includes("supersedes every retained instruction copy and must be read before fleet action") ||
      delivery.includes("The complete on-disk AGENTS.md below") ||
      delivery.includes("AGENTS_REVISION=B-long")) {
    throw new Error("compaction delivered a partial instruction block instead of a superseding pointer");
  }
} finally {
  writeFileSync(agentsFile, "AGENTS_REVISION=B\n");
}
const escapeUnit = ('"' + String.fromCharCode(92)).repeat(32) + "🚀";
const escapeDigest = currentInstructionBlock() + escapeUnit.repeat(1000);
await navigate(() => [...branch, { type: "compaction" }, {
  ...ownedEntry, data: { ...ownedEntry.data, raw: escapeDigest, agentsBlock: true, observedBytes: Buffer.byteLength(escapeDigest) },
}]);
const escapeCtx = { ...contextCtx, model: { ...contextCtx.model, contextWindow: 24000 } };
const escapeRefresh = await providerRequest(restored, escapeCtx);
const retainedEscapeUnits = escapeRefresh?.split(escapeUnit).length - 1;
const escapeRequest = {
  ...pointerPayload, messages: [...pointerPayload.messages.slice(0, -1), { role: "user", content: escapeRefresh }],
};
if (!(retainedEscapeUnits >= 100) || !escapeRefresh.isWellFormed() ||
    !escapeRefresh.includes("REFRESH TRUNCATED") ||
    rawMessageBytes(escapeRequest.messages) + 1024 > 24000) {
  throw new Error("escape-heavy digest lost a fitting UTF-8 prefix or exceeded the provider budget");
}

const ownedBranch = () => [...branch, { type: "compaction" }, ownedEntry];
const assertRestoredOwnershipUnavailable = async () => {
  const refresh = await providerRequest(restored, contextCtx);
  if (!refresh?.includes("Verify this session owns the fleet lock before mutating fleet state.") ||
      await providerRequest(restored, exact)) {
    throw new Error("restored refresh treated historical ownership as a fresh verdict");
  }
};
writeFileSync(agentsFile, "AGENTS_REVISION=C\n");
const liveChangedInstructions = await providerRequest(first, contextCtx);
if (!liveChangedInstructions?.includes("POST-COMPACTION REFRESH OMITTED") ||
    !liveChangedInstructions.includes("/AGENTS.md completely") ||
    liveChangedInstructions.includes("AGENTS_REVISION=B")) {
  throw new Error("live refresh replayed instructions superseded on disk");
}
await restored.handlers.get("session_start")({ reason: "resume" }, {
  ...sessionCtx, sessionManager: { ...sessionCtx.sessionManager, getBranch: ownedBranch },
});
const changedInstructions = await providerRequest(restored, contextCtx);
if (!changedInstructions?.includes("POST-COMPACTION REFRESH OMITTED") ||
    !changedInstructions.includes("/AGENTS.md completely") ||
    changedInstructions.includes("AGENTS_REVISION=B")) {
  throw new Error("a resumed refresh replayed instructions superseded on disk");
}
await restored.handlers.get("session_shutdown")({});
writeFileSync(agentsFile, "AGENTS_REVISION=B\n");
await navigate(ownedBranch);
if (!(await providerRequest(restored, roomyCtx))?.includes("AGENTS_REVISION=B")) {
  throw new Error("restored ownership did not match the live session lineage");
}

const fleetLock = `${stateDir}/.lock`;
const lockTarget = fleetLock + ".saved";
renameSync(fleetLock, lockTarget);
symlinkSync(lockTarget, fleetLock);
try {
  await restored.handlers.get("session_start")({ reason: "resume" }, {
    ...sessionCtx, sessionManager: { ...sessionCtx.sessionManager, getBranch: ownedBranch },
  });
  await assertRestoredOwnershipUnavailable();
  await restored.handlers.get("session_shutdown")({});
  await restored.handlers.get("session_compact")({}, sessionCtx);
  const symlinkRefresh = restored.entries.at(-1)?.data;
  if (symlinkRefresh?.lockVerdict !== "read-only" ||
      symlinkRefresh.raw.includes("session lock is not a regular file")) {
    throw new Error("authoritative lock check did not refuse the symlinked lock");
  }
} finally {
  unlinkSync(fleetLock);
  renameSync(lockTarget, fleetLock);
}

const instructionBackup = agentsFile + ".saved";
const expectInstructionPointer = async () => {
  const content = await providerRequest(restored, contextCtx);
  if (!content?.includes("POST-COMPACTION REFRESH OMITTED") ||
      content.includes("AGENTS_REVISION=B")) {
    throw new Error("an uncertain instruction snapshot did not use the bounded pointer");
  }
};
await navigate(ownedBranch);
renameSync(agentsFile, instructionBackup);
try {
  if (spawnSync("mkfifo", [agentsFile]).status !== 0) throw new Error("could not create instruction FIFO");
  const fifoRender = spawnSync(`${home}/bin/fm-session-start.sh`, ["--source", "compact", "--pi-compact-prerequisite"], {
    encoding: "utf8", stdio: ["ignore", "pipe", "pipe", "ignore", "pipe"],
  });
  if (fifoRender.status !== 0 || !fifoRender.output[4]?.includes("agents unavailable\n") ||
      !fifoRender.stdout.includes("The current on-disk AGENTS.md supersedes every retained instruction copy.")) {
    throw new Error(`compact renderer did not emit the unavailable verdict and pointer for a FIFO: ${fifoRender.status} ${fifoRender.output[4]} ${fifoRender.stdout.slice(-1800)} ${fifoRender.stderr}`);
  }
  await expectInstructionPointer();
} finally {
  if (existsSync(agentsFile)) unlinkSync(agentsFile);
  renameSync(instructionBackup, agentsFile);
}
const stalledSnapshot = `${home}/stall-instruction-snapshot.cjs`;
const stalledSnapshotStarted = `${home}/stall-instruction-snapshot.started`;
writeFileSync(stalledSnapshot, `
const fs = require("node:fs").promises;
const lstat = fs.lstat;
fs.lstat = async (path, ...args) => {
  if (path === ${JSON.stringify(agentsFile)}) {
    require("node:fs").writeFileSync(${JSON.stringify(stalledSnapshotStarted)}, "");
    await new Promise((resolve) => setTimeout(resolve, 30000));
  }
  return lstat(path, ...args);
};
`);
const stalledRender = spawnSync(`${home}/bin/fm-session-start.sh`, ["--source", "compact", "--pi-compact-prerequisite"], {
  encoding: "utf8", stdio: ["ignore", "pipe", "pipe", "ignore", "pipe"], timeout: 18000,
  env: { ...process.env, NODE_OPTIONS: `--require=${stalledSnapshot}` },
});
if (!existsSync(stalledSnapshotStarted) || stalledRender.status !== 0 || !stalledRender.output[4]?.includes("agents unavailable\n") ||
    !stalledRender.stdout.includes("The current on-disk AGENTS.md supersedes every retained instruction copy.")) {
  throw new Error(`compact renderer did not release a stalled snapshot: ${stalledRender.error ?? stalledRender.stderr}`);
}
await navigate(ownedBranch);
const replaceInstructionPreload = `${home}/replace-instruction-snapshot.cjs`;
writeFileSync(replaceInstructionPreload, `
const fs = require("node:fs");
const open = fs.promises.open;
fs.promises.open = async (path, ...args) => {
  const file = await open(path, ...args);
  if (path === ${JSON.stringify(agentsFile)}) {
    fs.renameSync(path, ${JSON.stringify(instructionBackup)});
    fs.writeFileSync(path, "AGENTS_REVISION=C\\n");
  }
  return file;
};
`);
const replacementNodeOptions = process.env.NODE_OPTIONS;
process.env.NODE_OPTIONS = `--require=${replaceInstructionPreload}`;
try {
  await expectInstructionPointer();
  if (!existsSync(instructionBackup)) throw new Error("instruction replacement did not occur during the snapshot");
} finally {
  if (replacementNodeOptions === undefined) delete process.env.NODE_OPTIONS;
  else process.env.NODE_OPTIONS = replacementNodeOptions;
  if (existsSync(instructionBackup)) renameSync(instructionBackup, agentsFile);
}
const raceFlag = `${stateDir}/agents-render-race`;
writeFileSync(raceFlag, "");
renameSync(lockScript, lockScript + ".real");
writeFileSync(lockScript, `#!/usr/bin/env bash\n"${lockScript}.real" || exit $?\nprintf '%s\\n' 'AGENTS_REVISION=C' > "$FM_HOME/AGENTS.md"\n`, { mode: 0o755 });
try {
  await first.handlers.get("session_compact")({}, sessionCtx);
  const raced = first.entries.at(-1).data;
  const renderedRace = await providerRequest(first, contextCtx);
  if (!raced.raw.includes("AGENTS_REVISION=C") ||
      readFileSync(agentsFile, "utf8") !== "AGENTS_REVISION=B\n" ||
      !renderedRace?.includes("POST-COMPACTION REFRESH OMITTED") ||
      renderedRace.includes("AGENTS_REVISION=C")) {
    throw new Error("a B-to-C-to-B render race delivered the superseded instruction snapshot");
  }
} finally {
  renameSync(lockScript + ".real", lockScript);
  unlinkSync(raceFlag);
}
const lateInvalidLock = `${stateDir}/late-invalid-lock`;
if (existsSync(completion)) unlinkSync(completion);
writeFileSync(lateInvalidLock, "");
try {
  const lateFifo = spawnSync(runner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
  if (lateFifo.status !== 0 || lateFifo.stdout.includes("SESSION_START_COMPLETION:") ||
      existsSync(completion)) {
    throw new Error(`completion read blocked on or accepted a FIFO: ${lateFifo.status} ${lateFifo.stderr}`);
  }
} finally {
  unlinkSync(lateInvalidLock);
  if (existsSync(lockTarget)) {
    unlinkSync(fleetLock);
    renameSync(lockTarget, fleetLock);
  }
}
renameSync(lockScript, lockScript + ".real");
try {
  for (const replacement of [":", 'mkfifo "$FM_HOME/state/.lock"', 'ln -s .lock.saved "$FM_HOME/state/.lock"']) {
    writeFileSync(lockScript, `#!/usr/bin/env bash\nmv "$FM_HOME/state/.lock" "$FM_HOME/state/.lock.saved"\n${replacement}\n`, { mode: 0o755 });
    try {
      const rejected = spawnSync(runner, ["--source", "compact", "--pi-prerequisite"], {
        encoding: "utf8", stdio: ["ignore", "pipe", "pipe", "ignore", "pipe"],
      });
      if (rejected.status !== 0 || !rejected.output[4]?.startsWith("unavailable\n") ||
          rejected.stdout.includes("READ-ONLY SESSION") || existsSync(completion)) {
        throw new Error(`invalid lock did not fail closed promptly: ${replacement}, ${rejected.status}, ${rejected.output[4]}`);
      }
    } finally {
      if (existsSync(lockTarget)) {
        if (existsSync(fleetLock)) unlinkSync(fleetLock);
        renameSync(lockTarget, fleetLock);
      }
    }
  }
} finally {
  renameSync(lockScript + ".real", lockScript);
}

const competitor = spawn(`${home}/bin/codex`, ["-c", "read -r _; :"], { stdio: ["pipe", "ignore", "ignore"] });
try {
  const verifiedLock = readFileSync(fleetLock);
  const ownershipWarning = "Fleet lock ownership could not be verified. Verify this session owns the fleet lock before mutating fleet state.";
  const stalePointer = tight.replace(ownedGuidance, ownershipWarning);
  const stalePointerLimit = rawMessageBytes([...pointerPayload.messages.slice(0, -1), { role: "user", content: stalePointer }]) + 1024;
  const stalePointerCtx = { ...contextCtx, model: { ...contextCtx.model, contextWindow: stalePointerLimit } };
  const staleFullCtx = { ...contextCtx, model: { ...contextCtx.model, contextWindow: 1000000 } };
  await first.handlers.get("session_compact")({}, sessionCtx);
  const fresh = first.entries.at(-1).data;
  if (fresh.lockVerdict !== "owned" || !fresh.raw || fresh.raw.includes("lock acquired:")) {
    throw new Error("fixture did not render a lock acquisition");
  }
  writeFileSync(fleetLock, `${competitor.pid}\n`);
  const refused = await providerRequest(first, staleFullCtx);
  if (!refused?.includes("READ-ONLY SESSION") || !refused.includes("AGENTS_REVISION=B") ||
      refused.includes("lock acquired:")) {
    throw new Error(`live lock refusal lost fresh guidance: ${refused?.slice(0, 1200)}`);
  }

  const probePreload = `${home}/probe-lock-test.cjs`;
  const probeStarted = probePreload + ".started";
  writeFileSync(fleetLock, verifiedLock);
  const worker = `${home}/.pi/extensions/lib/fm-sessionstart-supervisor.mjs`;
  const probeArgs = [worker, "--probe-lock", fleetLock, `${home}/bin/fm-session-lock-lib.sh`];
  const outer = spawnSync(process.execPath, probeArgs, { encoding: "utf8", timeout: 3500 });
  const inner = spawnSync(process.execPath, ["-e", `
    process.title = "pi";
    const result = require("node:child_process").spawnSync(process.execPath, process.argv.slice(1),
      { encoding: "utf8", timeout: 3500 });
    process.stdout.write(result.stdout ?? "");
    process.exitCode = result.status ?? 1;
  `, ...probeArgs], { encoding: "utf8", timeout: 4500 });
  if (outer.status !== 0 || outer.stdout !== "owned\n" || inner.status !== 0 || inner.stdout !== "read-only\n") {
    throw new Error(`nested Pi crossed the harness boundary: ${outer.stdout} / ${inner.stdout}`);
  }
  const replacement = fleetLock + ".next";
  writeFileSync(replacement, `${competitor.pid}\n`);
  writeFileSync(probePreload, `
const fs = require("node:fs");
if (process.argv[2] === "--delivery-snapshot") {
  fs.writeFileSync(${JSON.stringify(probeStarted)}, "");
  const { lstat, open } = fs.promises;
  const path = ${JSON.stringify(fleetLock)};
  if (process.env.FM_TEST_LOCK_PROBE === "state") {
    fs.promises.lstat = async (name, ...args) => {
      if (name === path) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 30000);
      return lstat(name, ...args);
    };
  } else if (process.env.FM_TEST_LOCK_PROBE === "instructions") {
    let lockStats = 0;
    fs.promises.lstat = async (name, ...args) => {
      if (name === path && ++lockStats === 3) {
        fs.writeFileSync(${JSON.stringify(agentsFile)}, "AGENTS_REVISION=C\\n");
      }
      return lstat(name, ...args);
    };
  } else if (process.env.FM_TEST_LOCK_PROBE === "final-stat") {
    const agents = ${JSON.stringify(agentsFile)};
    let instructionStats = 0;
    let lastInstructionStat;
    let lockStats = 0;
    fs.promises.lstat = async (name, ...args) => {
      if (name === agents && ++instructionStats === 5) {
        lastInstructionStat = lstat(name, ...args);
        return lastInstructionStat;
      }
      if (name === path && ++lockStats === 7) {
        await lastInstructionStat;
        fs.writeFileSync(agents, "AGENTS_REVISION=C\\n");
      }
      return lstat(name, ...args);
    };
  } else if (process.env.FM_TEST_LOCK_PROBE === "final-lock") {
    let lockStats = 0;
    fs.promises.lstat = async (name, ...args) => {
      const captured = await lstat(name, ...args);
      if (name === path && ++lockStats === 7) fs.writeFileSync(path, ${JSON.stringify(competitor.pid + "\n")});
      return captured;
    };
  } else if (process.env.FM_TEST_LOCK_PROBE === "final-read") {
    const readSync = fs.readSync;
    fs.readSync = (fd, ...args) => {
      const size = readSync(fd, ...args);
      if (args[3] === 0) fs.renameSync(${JSON.stringify(replacement)}, path);
      return size;
    };
    require("node:module").syncBuiltinESMExports();
  } else if (process.env.FM_TEST_LOCK_PROBE === "handoff") {
    fs.promises.open = async (name, ...args) => {
      const file = await open(name, ...args);
      if (name === ${JSON.stringify(agentsFile)}) fs.writeFileSync(path, ${JSON.stringify(competitor.pid + "\n")});
      return file;
    };
  } else if (process.env.FM_TEST_LOCK_PROBE === "replace") {
    fs.promises.open = async (name, ...args) => {
      const file = await open(name, ...args);
      if (name === path) fs.renameSync(${JSON.stringify(replacement)}, path);
      return file;
    };
  }
}
`);
  const psDir = `${home}/probe-lock-path`;
  const psStarted = `${home}/probe-lock-ps.started`;
  if (spawnSync("mkdir", [psDir]).status !== 0) throw new Error("could not create probe fixture directory");
  writeFileSync(`${psDir}/ps`, `#!/bin/sh\n: > "${psStarted}"\nexec sleep 30\n`, { mode: 0o755 });
  const oldNodeOptions = process.env.NODE_OPTIONS;
  const oldPath = process.env.PATH;
  try {
    process.env.NODE_OPTIONS = `--require=${probePreload}`;
    for (const mode of ["state", "ps", "replace"]) {
      process.env.FM_TEST_LOCK_PROBE = mode;
      process.env.PATH = mode === "ps" ? `${psDir}:${oldPath}` : oldPath;
      writeFileSync(fleetLock, mode === "ps" ? `${competitor.pid}\n` : verifiedLock);
      if (existsSync(probeStarted)) unlinkSync(probeStarted);
      const started = Date.now();
      let turnAdvanced = false;
      const tick = setTimeout(() => { turnAdvanced = true; }, 0);
      const delivered = await providerRequest(first, stalePointerCtx);
      clearTimeout(tick);
      if (!existsSync(probeStarted) || !turnAdvanced || Date.now() - started > 4000 ||
          (mode === "ps" && !existsSync(psStarted)) || (mode === "replace" && existsSync(replacement)) ||
          delivered !== stalePointer) {
        throw new Error(`lock probe ${mode} did not promptly fall back to the unverified pointer`);
      }
    }
    for (const mode of ["instructions", "handoff", "final-stat", "final-lock", "final-read"]) {
      process.env.FM_TEST_LOCK_PROBE = mode;
      if (mode === "final-read") writeFileSync(replacement, `${competitor.pid}\n`);
      writeFileSync(fleetLock, verifiedLock);
      const changed = await providerRequest(first, staleFullCtx);
      try {
        const raceOccurred = mode === "instructions" || mode === "final-stat"
          ? readFileSync(agentsFile, "utf8") === "AGENTS_REVISION=C\n"
          : readFileSync(fleetLock, "utf8") === `${competitor.pid}\n`;
        if (!raceOccurred || !changed?.includes("POST-COMPACTION REFRESH OMITTED") ||
            !changed.includes(ownershipWarning) || changed.includes(ownedGuidance) ||
            changed.includes("AGENTS_REVISION=B")) {
          throw new Error(`delivery snapshot accepted stale state during ${mode}`);
        }
      } finally {
        writeFileSync(agentsFile, "AGENTS_REVISION=B\n");
        writeFileSync(fleetLock, verifiedLock);
      }
    }
  } finally {
    delete process.env.FM_TEST_LOCK_PROBE;
    if (oldNodeOptions === undefined) delete process.env.NODE_OPTIONS;
    else process.env.NODE_OPTIONS = oldNodeOptions;
    process.env.PATH = oldPath;
  }

  await navigate(() => [...branch, { type: "compaction" }, {
    ...ownedEntry, data: { ...ownedEntry.data, version: 2, lockOwner: { pid: String(competitor.pid), sessionId: "prior-session" },
      raw: fresh.raw + `lock acquired: harness pid ${competitor.pid}` },
  }]);
  writeFileSync(fleetLock, verifiedLock);
  const nowOwned = await providerRequest(restored, staleFullCtx);
  if (!nowOwned?.includes("POST-COMPACTION REFRESH OMITTED") ||
      !nowOwned.includes(ownedGuidance) || nowOwned.includes(ownershipWarning) ||
      nowOwned.includes("lock acquired:")) {
    throw new Error("a prior owner’s acquisition survived resume by the current owner");
  }
  writeFileSync(fleetLock, `${competitor.pid}\n`);

  if (existsSync(completion)) unlinkSync(completion);
  unlinkSync(`${stateDir}/recovery-log`);
  writeFileSync(recoveryFlag, "");
  renameSync(lockScript, lockScript + ".real");
  writeFileSync(lockScript, `#!/usr/bin/env bash\nprintf '%s\\n' '${competitor.pid}' > "$FM_HOME/state/.lock"\n`, { mode: 0o755 });
  try {
    await first.handlers.get("session_compact")({}, sessionCtx);
    const raced = first.entries.at(-1).data;
    const recoveryCalls = readFileSync(`${stateDir}/recovery-log`, "utf8").trim();
    if (raced.lockVerdict !== "unavailable" || raced.raw.includes("READ-ONLY SESSION") ||
        recoveryCalls !== "fm-guard.sh check pending" || existsSync(completion)) {
      throw new Error(`lock replacement after successful acquisition allowed startup recovery: ${recoveryCalls}`);
    }
  } finally {
    renameSync(lockScript + ".real", lockScript);
    unlinkSync(recoveryFlag);
  }

  await restored.handlers.get("session_start")({ reason: "resume" }, {
    ...sessionCtx, sessionManager: {
      ...sessionCtx.sessionManager, getBranch: () => [...branch, { type: "compaction" }, ownedEntry],
    },
  });
  const resumed = await providerRequest(restored, contextCtx);
  if (!resumed?.includes("READ-ONLY SESSION") || !resumed.includes("AGENTS_REVISION=B") ||
      resumed.includes("lock acquired:") ||
      await providerRequest(restored, exact)) {
    throw new Error("resumed refresh reused historical lock ownership after a competitor took the lock");
  }
  await restored.handlers.get("session_shutdown")({});
  await first.handlers.get("session_compact")({}, sessionCtx);
  if (first.entries.at(-1)?.data.lockVerdict !== "read-only" ||
      first.entries.at(-1)?.data.raw.includes("another live firstmate session holds the lock")) {
    throw new Error("real lock did not refuse ownership to the competing primary");
  }
  const lockVerdict = [
    "●  READ-ONLY SESSION - FLEET LOCK OWNERSHIP WAS NOT VERIFIED",
    "●  Operate read-only until this resolves - do not spawn, steer, merge, or",
    "●  otherwise mutate fleet state from this session.",
  ].join("\n");
  const lockPointer = tight.replace(ownedGuidance, lockVerdict);
  const lockLimit = rawMessageBytes([...pointerPayload.messages.slice(0, -1), { role: "user", content: lockPointer }]) + 1024;
  const lockCtx = { ...contextCtx, model: { ...contextCtx.model, contextWindow: lockLimit } };
  if (await providerRequest(first, lockCtx) !== lockPointer) {
    throw new Error("pointer-only delivery lost the exact competing-primary verdict");
  }
  const belowLockLimit = await providerRequest(first, { ...lockCtx, model: { ...lockCtx.model, contextWindow: lockLimit - 1 } });
  if (belowLockLimit) {
    throw new Error(`refresh was delivered when its mandatory lock verdict could not fit: ${belowLockLimit}`);
  }
  const lockTruncated = await providerRequest(first, contextCtx);
  if (!lockTruncated?.includes(lockVerdict) || !lockTruncated.includes("REFRESH TRUNCATED")) {
    throw new Error("truncation displaced the competing-primary verdict");
  }
  await navigate(() => [...branch, { type: "compaction" }, first.entries.at(-1)]);
  if (await providerRequest(restored, lockCtx) !== lockPointer) {
    throw new Error("restoration lost the structured competing-primary verdict");
  }

  const brokenNodeDir = `${home}/missing-probe-node`;
  if (spawnSync("mkdir", [brokenNodeDir]).status !== 0) throw new Error("could not create probe PATH fixture");
  writeFileSync(`${brokenNodeDir}/node`, "#!/bin/sh\nexit 127\n", { mode: 0o755 });
  const probe = (env) => spawnSync(process.execPath, probeArgs, { encoding: "utf8", timeout: 3500, env });
  const refusedProbe = probe(process.env);
  const failedRead = probe({ ...process.env, PATH: `${brokenNodeDir}:${process.env.PATH}` });
  if (refusedProbe.status !== 0 || refusedProbe.stdout !== "read-only\n" ||
      failedRead.status !== 0 || failedRead.stdout !== "unavailable\n") {
    throw new Error(`lock read failure was confused with a live-owner refusal: ${refusedProbe.stdout} / ${failedRead.stdout}`);
  }

  const git = (...args) => {
    const result = spawnSync("git", ["-C", home, ...args], { encoding: "utf8" });
    if (result.status !== 0) throw new Error(result.stderr);
  };
  git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "fixture");
  git("branch", "-M", "main");
  git("checkout", "-b", "tangle-fixture");
  const queuePath = `${stateDir}/.wake-queue`;
  const pendingRow = "100\t8\tcheck\tcompact-work\tcheck: work remains pending\n";
  writeFileSync(queuePath, pendingRow);
  const foreignLock = `${competitor.pid}\n`;
  const ownedRepair = "obtain current guarded repair guidance";
  const refusedRepair = "Leave worktree repair to a verified fleet-lock holder.";
  const ownedWake = "present current rows with bin/fm-wake-drain.sh";
  const refusedWake = "Do not drain or acknowledge wakes.";
  process.env.FMX_PAIRING_TOKEN = "fixture-relay-token";
  const relayRegistry = `${stateDir}/public-followup/registry`;
  if (spawnSync("mkdir", ["-p", relayRegistry]).status !== 0) throw new Error("could not create Relay fixture");
  await fs.chmod(`${stateDir}/public-followup`, 0o700);
  await fs.chmod(relayRegistry, 0o700);
  const relayRows = [
    ["commitment.v2", "pending-work", "open", "request.17"],
    ["fulfilled.v2", "posted", "delivered", "request.23"],
    ["waived.v2", "waived", "delivered", "request.29"],
  ];
  const relayListing = `${home}/relay-listing.json`;
  const listingBytes = JSON.stringify({ public_followups: relayRows.map(([id, state, , request]) => ({
    id, state: "active", public_followup: { delivery: { state }, request: { request_id: request } },
  })) });
  writeFileSync(relayListing, listingBytes);
  const relayPath = process.env.PATH;
  process.env.PATH = `${home}/bin:${relayPath}`;
  writeFileSync(`${home}/bin/tasks-axi`, "#!/bin/sh\nexit 99\n", { mode: 0o755 });
  writeFileSync(`${home}/bin/fm-tasks-axi.sh`, `#!/bin/sh
[ "$*" = "public-followup list --json" ] || exit 99
cat "${relayListing}"
`, { mode: 0o755 });
  const registration = (request) => `work_id=task1\nstate=open\nrequest_id=${request}\n`;
  for (const [id, , , request] of relayRows) {
    writeFileSync(`${relayRegistry}/${id}`, registration(request), { mode: 0o600 });
  }
  writeFileSync(`${stateDir}/.afk-contract`, "version: 2\nentered: 2026-09-20T01:00:00Z\nmode: quiet\n");
  const forbiddenRaw = /lock acquired:|Lock ownership is re-verified|READ-ONLY SESSION|another live firstmate session holds the lock|git -C .*checkout|leave restore work|Restore the primary|wake-drain\.sh|before anything else|Queued wakes ARE still drained|do not drain them|WATCHER.*repair|fm-public-followup\.sh|\brechain\b|\bretire <id>|Load fmx-respond|ordinary attended authority|only an explicit \/quiet off|daemon owns the watcher/i;
  for (const [renderLock, renderVerdict, freshLock, required, forbidden] of [
    [verifiedLock, "owned", foreignLock, [refusedRepair, refusedWake], [ownedRepair, ownedWake]],
    [foreignLock, "read-only", verifiedLock, [ownedRepair, ownedWake], [refusedRepair, refusedWake]],
  ]) {
    writeFileSync(fleetLock, renderLock);
    await first.handlers.get("session_compact")({}, sessionCtx);
    const saved = first.entries.at(-1);
    if (saved?.data.lockVerdict !== renderVerdict || !saved.data.tanglePresent || !saved.data.queuedWork ||
        !saved.data.raw.includes("TANGLE: At digest render time") ||
        !saved.data.raw.includes("Recorded posture: quiet; daemon marker: absent.") || forbiddenRaw.test(saved.data.raw) ||
        readFileSync(queuePath, "utf8") !== pendingRow) {
      throw new Error(`compact prerequisite lost neutral durable facts: ${saved?.data.raw.slice(0, 1800)}`);
    }
    const relayRecords = saved.data.raw.split("\n").filter((line) => line.startsWith("PUBLIC_FOLLOWUP: "))
      .map((line) => JSON.parse(line.slice("PUBLIC_FOLLOWUP: ".length)));
    if (!relayRows.every(([id, , state, request]) =>
      relayRecords.some((row) => row.id === id && row.state === state && row.requestId === request) &&
      readFileSync(`${relayRegistry}/${id}`, "utf8") === registration(request)) ||
      readFileSync(relayListing, "utf8") !== listingBytes) {
      throw new Error("compact digest misclassified or mutated Relay records");
    }
    const legacy = { ...saved, data: { ...saved.data, version: 4,
      raw: saved.data.raw + "Legacy authority: git -C primary checkout main\n" } };
    await navigate(() => [...branch, { type: "compaction" }, legacy]);
    writeFileSync(fleetLock, freshLock);
    const legacyPointer = await providerRequest(restored, staleFullCtx);
    if (!legacyPointer?.includes("POST-COMPACTION REFRESH OMITTED") ||
        !legacyPointer.includes(required[0]) || legacyPointer.includes("Legacy authority")) {
      throw new Error("v4 restoration lost neutral tangle guidance or replayed its raw digest");
    }
    await navigate(() => [...branch, { type: "compaction" }, saved]);
    const assertGuidance = (delivered) => {
      if (!required.every((text) => delivered?.includes(text)) ||
          forbidden.some((text) => delivered?.includes(text))) {
        throw new Error(`restored digest contradicted fresh ownership: ${delivered}`);
      }
    };
    assertGuidance(await providerRequest(restored, staleFullCtx));
    writeFileSync(agentsFile, "AGENTS_REVISION=C\n");
    try {
      for (let turn = 0; turn < 2; turn += 1) {
        const pointer = await providerRequest(restored, staleFullCtx);
        assertGuidance(pointer);
        if (!pointer?.includes("POST-COMPACTION REFRESH OMITTED") || pointer.includes("AGENTS_REVISION=B")) {
          throw new Error("stale instruction refresh did not use the pointer");
        }
      }
    } finally {
      writeFileSync(agentsFile, "AGENTS_REVISION=B\n");
    }
  }
  const pending = spawnSync(`${home}/bin/fm-public-followup.sh`, ["pending"], { encoding: "utf8" });
  if (pending.status !== 0 || !relayRows.every(([id, , state]) =>
    pending.stdout.includes(`${state === "open" ? "unresolved" : "open-loop"} ${id} `))) {
    throw new Error(`ordinary pending disagreed with compact facts: ${pending.stdout} ${pending.stderr}`);
  }
  process.env.PATH = relayPath;
  unlinkSync(`${stateDir}/.afk-contract`);
  delete process.env.FMX_PAIRING_TOKEN;
  unlinkSync(queuePath);
  git("checkout", "main");
  writeFileSync(fleetLock, verifiedLock);
  const completedClear = spawnSync(runner, ["--source", "clear", "--pi-prerequisite"], { encoding: "utf8" });
  if (completedClear.status !== 0 || !existsSync(completion)) throw new Error("ordinary clear did not complete startup");
  const network = `${home}/bin/fm-startup-network.sh`;
  renameSync(`${home}/bin/fm-startup-network.real`, network);
  writeFileSync(`${home}/bin/fm-bootstrap.sh`, `#!/bin/sh
if [ "$FM_BOOTSTRAP_NETWORK" = only ]; then
  printf '%s\n' 'failed network diagnostic one' 'failed network diagnostic two'
  exit 1
fi
`, { mode: 0o755 });
  const networkFiles = () => readdirSync(stateDir).filter((name) => name.startsWith(".startup-network.")).sort();
  const compact = () => spawnSync(runner, ["--source", "compact", "--pi-prerequisite"], { encoding: "utf8" });
  const emptyCompact = compact();
  if (emptyCompact.status !== 0 || !emptyCompact.stdout.includes("SESSION START (CONTEXT RE-EMIT)") || networkFiles().length !== 0) {
    throw new Error("compact re-emit started a network generation");
  }
  const claimant = spawn("sleep", ["90"], { stdio: "ignore" });
  try {
    const env = { ...process.env, FM_SESSION_START_TIMEOUT: "65" };
    const start = spawnSync(network, ["start", "--locked", "0", "--harvest-pid", String(claimant.pid)], { env });
    const wait = spawnSync(network, ["wait", "30"], { env });
    const expectedReport = "failed network diagnostic one\nfailed network diagnostic two\n";
    const statusPath = `${stateDir}/.startup-network.status`;
    const reportPath = `${stateDir}/.startup-network.report`;
    const claimPath = `${stateDir}/.startup-network.claim`;
    const deliveredPath = `${stateDir}/.startup-network.delivered`;
    if (start.status !== 0 || wait.status !== 0 || !readFileSync(statusPath, "utf8").includes("state=failed\n") ||
        !readFileSync(reportPath, "utf8").startsWith(expectedReport) || !existsSync(claimPath) || existsSync(deliveredPath)) {
      throw new Error("ordinary network worker did not publish a complete claimed failure");
    }
    const before = [statusPath, reportPath, claimPath].map((path) => readFileSync(path, "utf8"));
    const queueBeforeCompact = existsSync(queuePath) ? readFileSync(queuePath, "utf8") : "";
    const nextCompact = compact();
    if (nextCompact.status !== 0 ||
        [statusPath, reportPath, claimPath].some((path, i) => readFileSync(path, "utf8") !== before[i]) ||
        existsSync(deliveredPath) || (existsSync(queuePath) ? readFileSync(queuePath, "utf8") : "") !== queueBeforeCompact) {
      throw new Error("compact re-emit touched the existing network generation");
    }
    const workerPid = Number(/^pid=(\d+)$/m.exec(before[0])?.[1]);
    claimant.kill();
    for (let i = 0; i < 100; i += 1) {
      try { process.kill(workerPid, 0); } catch { break; }
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    const wakes = readFileSync(queuePath, "utf8").split("\n").filter((row) => row.includes("\tcheck\tstartup-network\t"));
    if (wakes.length !== 1 ||
        readFileSync(reportPath, "utf8") !== before[1] || existsSync(deliveredPath)) {
      throw new Error("ordinary network worker lost or duplicated the complete failed report");
    }
  } finally {
    claimant.kill();
  }
  writeFileSync(fleetLock, foreignLock);
} finally {
  competitor.stdin.end();
}
unlinkSync(`${home}/state/.lock`);
first.api.appendEntry = () => { throw new Error("refresh write failed"); };
stderrNotices.length = 0;
await first.handlers.get("session_compact")({}, sessionCtx);
if (await first.handlers.get("before_agent_start")({ prompt: "next" }, sessionCtx)) {
  throw new Error("failed refresh write reopened persistent startup delivery");
}
if (await providerRequest(first, contextCtx)) {
  throw new Error("failed refresh write left a refresh active without a saved entry");
}
if (stderrNotices.length !== 1 || !/could not save the refresh entry .*observed [1-9][0-9]* refresh bytes, delivered 0 bytes, headroom unavailable/.test(stderrNotices[0])) {
  throw new Error("failed refresh write was not reported");
}
await first.handlers.get("session_shutdown")({});

JS
  ) || status=$?
  [ "$status" -eq 0 ] || fail "Pi compact refresh behavior failed: $out"
  [ -z "$out" ] || fail "Pi compact refresh behavior printed output: $out"
  pass "Pi compact refresh stays non-triggering, model-bounded, model-readable, and reload-restorable"
}

test_run_resume_delegates_to_the_nudge() {
  local root="$TMP_ROOT/run-resume" out status=0
  make_run_primary "$root"
  out=$(run_hook "$root" --source resume </dev/null) || status=$?
  expect_code 0 "$status" "run wrapper resume"
  [ "$out" = "$NUDGE_LINE" ] || fail "resume did not delegate to the exact nudge line, got: $out"
  assert_absent "$root/state/.lock" "resume acquired the fleet lock instead of delegating"
  pass "run wrapper: resume delegates to the nudge instead of re-running the digest"
}

test_run_reads_source_from_the_hook_payload() {
  local root="$TMP_ROOT/run-payload" out status=0
  make_run_primary "$root"
  run_hook "$root" --source startup </dev/null >/dev/null
  out=$(printf '{"session_id":"s1","hook_event_name":"SessionStart","source":"compact"}' |
    run_hook "$root") || status=$?
  expect_code 0 "$status" "run wrapper payload compact"
  assert_contains "$out" "$REEMIT_BANNER$root" "a compact hook payload was not routed to a re-emit"

  # A fresh root, because the compact case above legitimately took the lock and
  # an owned lock is exactly when the nudge is supposed to stay silent.
  root="$TMP_ROOT/run-payload-resume"
  make_run_primary "$root"
  status=0
  out=$(printf '{"source":"resume","cwd":"/nowhere"}' | run_hook "$root") || status=$?
  expect_code 0 "$status" "run wrapper payload resume"
  assert_contains "$out" "FIRSTMATE_OP" "a resume hook payload did not delegate to the nudge"
  assert_not_contains "$out" "SESSION START" "a resume hook payload still ran the digest"
  pass "run wrapper: the hook payload's source field drives routing with no explicit argument"
}

test_run_unknown_source_takes_the_helm() {
  local root="$TMP_ROOT/run-unknown" out status=0
  make_run_primary "$root"
  out=$(run_hook "$root" --source somethingnew </dev/null) || status=$?
  expect_code 0 "$status" "run wrapper unknown source"
  assert_contains "$out" "$FULL_BANNER$root" "an unrecognized source did not fall through to the full digest"

  status=0
  out=$(printf '{"hook_event_name":"SessionStart"}' | run_hook "$root") || status=$?
  expect_code 0 "$status" "run wrapper sourceless payload"
  assert_contains "$out" "$FULL_BANNER$root" "a payload with no source did not fall through to the full digest"
  pass "run wrapper: an unrecognized or absent source takes the helm rather than skipping it"
}

test_run_gate_and_scope_are_silent() {
  local root="$TMP_ROOT/run-gate" base="$TMP_ROOT/run-linked-base" linked="$TMP_ROOT/run-linked"
  local out status=0
  make_run_primary "$root"
  expect_silent_zero "gate env run" env NO_MISTAKES_GATE=1 FM_GATE_REFUSE_BYPASS=0 \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$root" PATH="$RUN_PATH" "$RUN" --source startup
  assert_absent "$root/state/.lock" "a gate agent's session open still took the fleet lock"
  out=$(env NO_MISTAKES_GATE=1 FM_GATE_REFUSE_BYPASS=0 \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$root" PATH="$RUN_PATH" \
    "$RUN" --source startup --pi-prerequisite 2>&1) || status=$?
  expect_code 3 "$status" "gate env Pi prerequisite stand-down"
  [ -z "$out" ] || fail "gate env Pi prerequisite stand-down must be silent, got: $out"

  fm_git_worktree "$base" "$linked" fm/run-linked
  mkdir -p "$linked/bin" "$linked/state"
  : > "$linked/AGENTS.md"
  expect_silent_zero "linked worktree run" run_hook "$linked" --source startup
  status=0
  out=$(run_hook "$linked" --source startup --pi-prerequisite 2>&1) || status=$?
  expect_code 3 "$status" "linked worktree Pi prerequisite stand-down"
  [ -z "$out" ] || fail "linked worktree Pi prerequisite stand-down must be silent, got: $out"
  assert_absent "$linked/state/.lock" "an unmarked task worktree still took the fleet lock"
  pass "run wrapper: ordinary ineligible opens stay silent-zero and Pi preflight gets an explicit silent stand-down"
}

test_run_creates_missing_state_on_a_fresh_primary() {
  local root="$TMP_ROOT/run-fresh-primary" base="$TMP_ROOT/run-fresh-linked-base"
  local linked="$TMP_ROOT/run-fresh-linked" out status=0
  make_run_primary "$root"
  rmdir "$root/state"
  assert_absent "$root/state" "the fixture still had a state dir before the assertion began"

  out=$(run_hook "$root" --source startup </dev/null) || status=$?
  expect_code 0 "$status" "run wrapper startup on a fresh primary with no state dir"
  assert_present "$root/state" "a fresh primary root did not get its state dir created"
  assert_contains "$out" "$FULL_BANNER$root" \
    "creating the state dir did not let a fresh primary's session start run"
  assert_contains "$out" "lock acquired: harness pid" \
    "creating the state dir did not let a fresh primary take the fleet lock"
  assert_not_contains "$out" "$REEMIT_BANNER" \
    "a fresh primary's first session was misrouted to a context re-emit"
  assert_contains "$out" "NEXT STEP" "a fresh primary did not receive the complete digest"

  # An unmarked linked task worktree stays ineligible: it must not have a state
  # dir manufactured for it, so the existing scope refusal is unchanged.
  fm_git_worktree "$base" "$linked" fm/run-fresh-linked
  mkdir -p "$linked/bin"
  : > "$linked/AGENTS.md"
  assert_absent "$linked/state" "the linked fixture already had a state dir before the assertion began"
  expect_silent_zero "linked worktree fresh state run" run_hook "$linked" --source startup
  assert_absent "$linked/state" "an unmarked linked task worktree got a state dir created for it"
  pass "run wrapper: a fresh primary checkout gets its missing state dir created, a linked worktree still does not"
}

test_run_reports_a_state_dir_it_cannot_create() {
  local root="$TMP_ROOT/run-fresh-readonly" out err_file="$TMP_ROOT/run-fresh-readonly.err" status=0
  make_run_primary "$root"
  rmdir "$root/state"
  chmod 0500 "$root"
  out=$(run_hook "$root" --source startup </dev/null 2>"$err_file") || status=$?
  chmod 0700 "$root"
  expect_code 0 "$status" "run wrapper on a fresh primary whose state dir cannot be created"
  [ -z "$out" ] || fail "a failed state dir creation must still stand down without a digest, got: $out"
  assert_absent "$root/state" "a read-only fresh primary somehow got a state dir"
  [ "$(wc -l <"$err_file")" -eq 1 ] || fail "expected exactly one stderr line, got: $(cat "$err_file")"
  assert_contains "$(cat "$err_file")" \
    "startup could not create the state directory $root/state: Permission denied" \
    "a failed state dir creation did not say what failed and why"
  pass "run wrapper: a fresh primary that cannot create its state dir says so on stderr, then stands down"
}

test_run_reports_a_failed_session_start_as_digest_text() {
  local root="$TMP_ROOT/run-invalid-lock" out status=0
  make_run_primary "$root"
  ln -s /dev/null "$root/state/.lock"
  out=$(run_hook "$root" --source startup </dev/null) || status=$?
  expect_code 0 "$status" "run wrapper with an invalid session lock"
  assert_contains "$out" "READ-ONLY SESSION" "a failed lock did not reach the agent as digest text"
  pass "run wrapper: a session start that cannot take the lock still opens the session and says so"
}

test_genuine_primary_nudges
test_gate_env_is_silent
test_gate_common_dir_is_silent
test_unmarked_linked_worktree_is_silent
test_linked_secondmate_primary_nudges
test_missing_state_is_silent
test_owned_lock_is_silent
test_namespace_pid1_lock_holder_is_silent
test_opencode_plugin_delivers_exact_nudge_once
test_run_startup_runs_the_full_digest
test_run_clear_and_compact_reemit
test_pi_compact_reemit_leaves_wake_presentation_pending
test_run_rebuild_forwards_source_to_drifted_instruction_refresh
test_run_compact_without_completion_refreshes_before_finishing_startup
test_run_clear_without_completion_finishes_startup
test_run_clear_rejects_previous_owner_completion
test_run_resume_delegates_to_the_nudge
test_run_reads_source_from_the_hook_payload
test_run_unknown_source_takes_the_helm
test_run_gate_and_scope_are_silent
test_run_creates_missing_state_on_a_fresh_primary
test_run_reports_a_state_dir_it_cannot_create
test_run_reports_a_failed_session_start_as_digest_text
test_pi_startup_classifies_cli_continuations
test_pi_sessionstart_generation_prerequisite
test_pi_reload_releases_sessionstart_exit_listener
test_pi_large_sessionstart_digest_is_delivered_loudly
test_pi_compact_refresh_is_nontriggering_bounded_and_restorable
