#!/usr/bin/env bash
# Behavior tests for the turn-end guard's idle refusal (bin/fm-turnend-guard.sh
# plus the Pi adapter's follow-up text) over the orphaned-work sweep
# (bin/fm-progress-sweep.sh). The refusal is opt-in: it needs both
# config/progress-turnend-guard and config/progress-sweep.
#
# The anchor case replays the 31 October stall: an In-flight row whose worker
# had died and a finished row nobody landed, with no blocker, hold, or wait.
# It must refuse the turn end. A paused, a held, and a blocked row must each
# stay silent.
# All hermetic over temp homes with a real markdown tasks-axi backlog, a fake
# tmux that answers only which panes are alive, and a canned fm-crew-state.sh.
# Subshells below deliberately scope their exports to one watcher or guard run.
# shellcheck disable=SC2030,SC2031
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-progress-sweep)
fm_git_identity fmtest fmtest@example.invalid
SWEEP="$ROOT/bin/fm-progress-sweep.sh"
WATCH="$ROOT/bin/fm-watch.sh"
OLD=$(( $(date +%s) - 7200 ))

reap() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

# A fake tmux that reports FM_FAKE_LIVE_PANES (space-separated %ids) as the
# only live panes, and a canned crew-state that answers FM_FAKE_CREW_STATE_<id>.
make_fakebin() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = list-panes ]; then
  for p in ${FM_FAKE_LIVE_PANES:-}; do printf '%s\n' "$p"; done
  exit 0
fi
exit 1
SH
  cat > "$fb/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
key=$(printf '%s' "${1:-}" | tr -c 'A-Za-z0-9' '_')
var="FM_FAKE_CREW_STATE_$key"
printf '%s\n' "${!var:-state: unknown · source: none · fake default}"
SH
  chmod +x "$fb/tmux" "$fb/fm-crew-state.sh"
  printf '%s\n' "$fb"
}

make_home() {  # <name> -> home dir
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  # The idle refusal is opt-in (config/progress-turnend-guard, which also needs
  # config/progress-sweep); a home has both unless the case names
  # MAKE_HOME_SWITCH=off, or MAKE_HOME_SWITCH=sweep-only for the sweep alone.
  case "${MAKE_HOME_SWITCH:-on}" in
    on) : > "$home/config/progress-sweep"; : > "$home/config/progress-turnend-guard" ;;
    sweep-only) : > "$home/config/progress-sweep" ;;
  esac
  make_fakebin "$home" >/dev/null
  printf '%s\n' "$home"
}

axi() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" "$@" >/dev/null \
    || fail "tasks-axi $* failed in $home"
}

# An In-flight row with a task record whose endpoint is the tmux pane <pane>,
# and an optional status log; every grace anchor is two hours old.
add_inflight() {  # <home> <id> <pane> <status-line-or-empty> [meta kv...]
  local home=$1 id=$2 pane=$3 line=$4
  shift 4
  axi "$home" add "$id" "Row $id" --kind ship --repo demo
  axi "$home" start "$id"
  fm_write_meta "$home/state/$id.meta" "window=$pane" backend=tmux kind=ship mode=no-mistakes yolo=off "$@"
  [ -z "$line" ] || printf '%s\n' "$line" > "$home/state/$id.status"
  age_anchors "$home" "$id"
}

age_anchors() {  # <home> <id>
  local f
  for f in "$1/state/$2.meta" "$1/state/$2.status"; do
    [ -e "$f" ] && fm_touch_epoch "$OLD" "$f"
  done
  return 0
}

run_sweep() {  # <home> [env...]
  local home=$1
  shift
  env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" "$@" "$SWEEP" --all
}

row_of() {  # <output> <id> -> "<class> <reason>"
  printf '%s\n' "$1" | awk -F '\t' -v id="$2" '$2 == id { print $1 " " $3 }'
}

# The 31 October state: a dead worker's row still In flight with no blocker,
# hold, or wait, and finished work whose worker is gone and nobody landed.
seed_oct31() {  # <home>
  add_inflight "$1" witness %91 "working [at=$OLD]: handing back the witness run"
  add_inflight "$1" accessory %92 "done [at=$OLD]: fix landed on the local branch"
}

# A paused, a held, and a blocked row: each has one typed reason.
seed_quiet() {  # <home>
  add_inflight "$1" waiting %93 "paused [at=$OLD]: upstream CI queued for runners"
  add_inflight "$1" held %94 "needs-decision [at=$OLD]: which route"
  axi "$1" hold held --kind captain --reason "route choice is the captain's"
  axi "$1" add gate "Gate the blocked row" --repo demo
  axi "$1" hold gate --kind external --reason "upstream release"
  add_inflight "$1" blocked %95 "blocked [at=$OLD]: needs the gate first"
  axi "$1" block blocked --by gate
}

# --- turn-end guard -----------------------------------------------------------

make_guard_home() {  # <name> -> primary-shaped home with a live, healthy watcher
  local home
  home=$(make_home "$1")
  git init -q "$home"
  git -C "$home" commit -q --allow-empty -m init
  : > "$home/AGENTS.md"
  cp -R "$ROOT/bin" "$home/bin"
  mkdir -p "$home/docs"
  cp -R "$ROOT/docs/supervision-protocols" "$home/docs/supervision-protocols"
  printf '%s\n' "$home"
}

GUARD_WATCHER_PID=
arm_fake_watcher() {  # <home>
  local home=$1 identity
  sleep 120 &
  GUARD_WATCHER_PID=$!
  identity=$(FM_STATE_OVERRIDE="$home/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$home/bin/fm-wake-lib.sh" "$GUARD_WATCHER_PID") \
    || { reap "$GUARD_WATCHER_PID"; fail "could not identify the fake watcher"; }
  mkdir -p "$home/state/.watch.lock"
  printf '%s\n' "$GUARD_WATCHER_PID" > "$home/state/.watch.lock/pid"
  printf '%s\n' "$home" > "$home/state/.watch.lock/fm-home"
  printf '%s\n' "$home/bin/fm-watch.sh" > "$home/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$home/state/.watch.lock/pid-identity"
  touch "$home/state/.last-watcher-beat"
}

run_guard() {  # <home> <payload> [guard-args...]
  local home=$1 payload=$2
  shift 2
  # wake-helpers.sh points FM_ROOT_OVERRIDE at its own tangle root; the guard
  # must scope itself to this primary-shaped home instead.
  printf '%s' "$payload" | env -u FM_ROOT_OVERRIDE PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" bash "$home/bin/fm-turnend-guard.sh" "$@" 2>&1
}

test_guard_refuses_idle_turn_on_oct31_state() {
  local home out status
  home=$(make_guard_home guard-oct31)
  seed_oct31 "$home"
  arm_fake_watcher "$home"
  out=$(run_guard "$home" '{"stop_hook_active":false}'); status=$?
  reap "$GUARD_WATCHER_PID"
  expect_code 2 "$status" "a healthy-but-idle turn with orphans must be refused"
  assert_contains "$out" "TURN WOULD END IDLE - 2 item(s)" "the refusal must count the idle items"
  assert_contains "$out" "witness - worker-dead" "the refusal must name the dead worker's row and why"
  assert_contains "$out" "accessory - worker-dead-after-done" "the refusal must name the unlanded finished work"
  assert_contains "$out" "never cleared with --force" "the refusal must say a refusal is not bypassed by force"
  assert_not_contains "$out" "TURN WOULD END BLIND" "a healthy watcher must not be reported as blind"
  pass "turn-end guard: the 31 October state refuses the turn end as IDLE"
}

test_guard_silent_for_paused_held_blocked_rows() {
  local home out status
  home=$(make_guard_home guard-quiet)
  seed_quiet "$home"
  arm_fake_watcher "$home"
  out=$(run_guard "$home" '{"stop_hook_active":false}'); status=$?
  reap "$GUARD_WATCHER_PID"
  expect_code 0 "$status" "rows that each have a typed reason must let the turn end"
  assert_equals "" "$out" "the guard must stay silent for paused, held, and blocked rows"
  pass "turn-end guard: paused, held, and blocked rows let the turn end silently"
}

test_guard_refuses_idle_with_nothing_in_flight() {
  local home out status
  home=$(make_guard_home guard-queued)
  axi "$home" add next-unit "Next unit" --repo demo
  out=$(run_guard "$home" '{"stop_hook_active":false}'); status=$?
  expect_code 2 "$status" "finished work with a ready next unit and nothing dispatched must be refused"
  assert_contains "$out" "next-unit - queued-ready" "the refusal must name the undispatched ready row"
  out=$(run_guard "$home" '{"stop_hook_active":true}'); status=$?
  expect_code 0 "$status" "the forced follow-up's own stop must end (one bounded continuation)"
  pass "turn-end guard: a ready Queued row with nothing in flight is refused once per turn"
}

test_guard_claude_mode_bounds_idle_followup() {
  local home out status payload
  home=$(make_guard_home guard-claude)
  seed_oct31 "$home"
  arm_fake_watcher "$home"
  payload='{"stop_hook_active":true,"session_id":"sess-1"}'
  out=$(run_guard "$home" "$payload" --claude); status=$?
  expect_code 2 "$status" "Claude must refuse the first idle stop even when stop_hook_active is set"
  assert_contains "$out" "TURN WOULD END IDLE" "Claude's refusal must carry the IDLE banner"
  out=$(run_guard "$home" "$payload" --claude); status=$?
  expect_code 0 "$status" "the forced follow-up's own stop must end, so the session is never wedged"
  out=$(run_guard "$home" "$payload" --claude); status=$?
  reap "$GUARD_WATCHER_PID"
  expect_code 2 "$status" "a later turn that is still idle must be refused again"
  pass "turn-end guard: Claude allows exactly one forced idle follow-up per turn"
}

test_guard_claude_idle_followup_is_per_session() {
  local home out status a b
  home=$(make_guard_home guard-claude-two)
  seed_oct31 "$home"
  arm_fake_watcher "$home"
  a='{"stop_hook_active":true,"session_id":"sess-a"}'
  b='{"stop_hook_active":true,"session_id":"sess-b"}'
  out=$(run_guard "$home" "$a" --claude); status=$?
  expect_code 2 "$status" "session A's idle stop must be refused"
  out=$(run_guard "$home" "$b" --claude); status=$?
  expect_code 2 "$status" "session B's idle stop must be refused"
  out=$(run_guard "$home" "$a" --claude); status=$?
  expect_code 0 "$status" "session A's follow-up must end even after B was refused: $out"
  out=$(run_guard "$home" "$b" --claude); status=$?
  expect_code 0 "$status" "session B's follow-up must end even after A ended: $out"
  out=$(run_guard "$home" "$a" --claude); status=$?
  expect_code 2 "$status" "a later idle stop must be refused again"
  reap "$GUARD_WATCHER_PID"
  out=$(run_guard "$home" "$a" --claude); status=$?
  assert_contains "$out" "TURN WOULD END BLIND" "a follow-up that finds supervision down gets the blind refusal"
  arm_fake_watcher "$home"
  out=$(run_guard "$home" "$a" --claude); status=$?
  reap "$GUARD_WATCHER_PID"
  expect_code 2 "$status" "a follow-up that took the blind path must not let the next idle stop pass unswept"
  assert_contains "$out" "TURN WOULD END IDLE" "the next idle stop must carry the IDLE banner"
  pass "turn-end guard: each Claude session gets its own one forced idle follow-up"
}

# No watcher is up when the Stop begins, and the Stop-owned auto-arm already
# owns recovery (a fresh rewake epoch). That handoff settles supervision only:
# the orphans must still refuse the turn end as IDLE, once.
test_guard_claude_autoarm_handoff_still_refuses_idle() {
  local home out status payload
  home=$(make_guard_home guard-claude-autoarm)
  seed_oct31 "$home"
  printf 'epoch=3 owner_pid=999 outcome=rewake updated_at=%s\n' "$(date +%s)" > "$home/state/.claude-autoarm-epoch"
  payload='{"stop_hook_active":true,"session_id":"sess-arm"}'
  out=$(run_guard "$home" "$payload" --claude); status=$?
  expect_code 2 "$status" "an auto-arm handoff with orphans present must be refused: $out"
  assert_contains "$out" "TURN WOULD END IDLE - 2 item(s)" "the handoff refusal must carry the IDLE banner"
  assert_not_contains "$out" "TURN WOULD END BLIND" "an auto-arm that owns recovery is not blind"
  out=$(run_guard "$home" "$payload" --claude); status=$?
  expect_code 0 "$status" "the forced follow-up's own stop must still end: $out"
  pass "turn-end guard: a Claude auto-arm handoff still refuses an idle turn end"
}

# Runs the guard as its own harness process (argv0 codex), so its session
# ancestry is fixed by the test rather than by whatever launched the suite.
# With <own-lock>, that harness pid is first written as the home lock owner.
run_guard_as_harness() {  # <home> <payload> [own-lock-path]
  local home=$1 payload=$2 lock=${3:-}
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  printf '%s' "$payload" | env -u FM_ROOT_OVERRIDE PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
    bash -c '[ -z "$1" ] || printf "%s\n" "$$" > "$1"; exec -a codex bash "$2"' _ "$lock" "$home/bin/fm-turnend-guard.sh" 2>&1
}

test_guard_readonly_session_not_refused_idle() {
  local home out status owner
  home=$(make_guard_home guard-readonly)
  seed_oct31 "$home"
  arm_fake_watcher "$home"
  bash -c 'exec -a claude sleep 120' &
  owner=$!
  printf '%s\n' "$owner" > "$home/state/.lock"
  out=$(run_guard_as_harness "$home" '{"stop_hook_active":false}'); status=$?
  reap "$owner"
  if [ "$status" -ne 0 ]; then reap "$GUARD_WATCHER_PID"; fi
  expect_code 0 "$status" "a session whose home lock another live session owns is read-only and must not be refused: $out"
  assert_not_contains "$out" "TURN WOULD END IDLE" "a read-only session must not be told to dispatch or land"
  out=$(run_guard_as_harness "$home" '{"stop_hook_active":false}' "$home/state/.lock"); status=$?
  reap "$GUARD_WATCHER_PID"
  expect_code 2 "$status" "the session that owns the home lock must still be refused for idle items: $out"
  assert_contains "$out" "TURN WOULD END IDLE" "the lock-owning session must get the IDLE banner"
  pass "turn-end guard: a read-only second session is never refused for idle items"
}

test_pi_adapter_relays_idle_banner_unframed() {
  local repo ext out status
  repo="$TMP_ROOT/pi-idle-root"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions/lib" "$repo/bin" "$repo/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf '●  TURN WOULD END IDLE - 1 item(s) in flight or ready with no worker, wait, hold, or blocker:\n' >&2
exit 2
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-arm-pretool-check.sh"
  chmod +x "$repo/bin/fm-turnend-guard.sh" "$repo/bin/fm-arm-pretool-check.sh"
  command -v node >/dev/null 2>&1 || { pass "Pi adapter idle relay skipped: node not found"; return 0; }
  out=$(PLUGIN="$ext" FM_HOME="$repo" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
const handlers = new Map();
let seen = "";
const pi = {
  on(event, handler) { handlers.set(event, handler); },
  async sendUserMessage(message) { seen = message; },
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await handlers.get("agent_settled")?.({ type: "agent_settled" }, {});
if (!seen.includes("TURN WOULD END IDLE")) throw new Error(`idle banner not relayed: ${seen}`);
if (seen.includes("TURN WOULD END BLIND")) throw new Error(`idle refusal framed as blind: ${seen}`);
EOF
)
  status=$?
  expect_code 0 "$status" "the Pi adapter must relay the idle banner without the blind framing: $out"
  pass "Pi adapter: an idle refusal is relayed without the supervision-outage framing"
}

# A successful arm ("armed") settles supervision only, so both OpenCode
# turn-end handlers must still run the guard and relay its IDLE refusal.
test_opencode_adapter_runs_idle_guard_after_arming() {
  local repo out status
  command -v node >/dev/null 2>&1 || { pass "OpenCode idle-after-arm skipped: node not found"; return 0; }
  repo="$TMP_ROOT/opencode-idle-root"
  mkdir -p "$repo/bin" "$repo/config"
  # The idle refusal after an arm is opt-in: both presence flags in the home.
  : > "$repo/config/progress-sweep"
  : > "$repo/config/progress-turnend-guard"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf '●  TURN WOULD END IDLE - 1 item(s) in flight or ready with no worker, wait, hold, or blocker:\n' >&2
exit 2
SH
  chmod +x "$repo/bin/fm-turnend-guard.sh"
  out=$(NODE_NO_WARNINGS=1 PLUGIN="$ROOT/.opencode/plugins/fm-primary-turnend-guard.js" REPO="$repo" \
    node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
globalThis.__firstmateOpenCodeWatchArm = { ensureArmed: async () => "armed" };
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
const check = (handler, text) => {
  if (!text.includes("TURN WOULD END IDLE")) throw new Error(`${handler}: idle refusal not delivered after arming: ${text}`);
  if (text.includes("TURN WOULD END BLIND")) throw new Error(`${handler}: idle refusal framed as blind: ${text}`);
};
let serverSeen = "";
const hooks = await mod.FmPrimaryTurnendGuard({
  client: { session: { promptAsync: async (request) => { serverSeen = request.body.parts[0].text; } } },
  directory: process.env.REPO,
  worktree: process.env.REPO,
});
await hooks.event({ event: { type: "session.idle", properties: { sessionID: "server-session" } } });
check("server handler", serverSeen);
let setupSeen = "";
mod.default.setup({
  location: { project: { directory: process.env.REPO } },
  event: {
    subscribe: async () => (async function* () {
      yield { type: "session.execution.succeeded", properties: { sessionID: "setup-session" } };
    })(),
  },
  session: { prompt: async ({ text }) => { setupSeen = text; } },
});
for (let i = 0; i < 100 && !setupSeen; i += 1) await new Promise((r) => setTimeout(r, 50));
check("setup handler", setupSeen);
EOF
)
  status=$?
  expect_code 0 "$status" "both OpenCode handlers must run the guard after a successful arm: $out"
  pass "OpenCode adapter: a successful arm still delivers the IDLE refusal from both handlers"
}

# The refusal needs both switches: with neither, or with only the sweep's, the
# same 31 October orphans never refuse the turn end and the guard says nothing.
test_guard_idle_refusal_is_off_without_the_switches() {
  local home out rc sw
  for sw in off sweep-only; do
    home=$(MAKE_HOME_SWITCH=$sw make_guard_home "guard-switch-$sw")
    seed_oct31 "$home"
    arm_fake_watcher "$home"
    rc=0
    out=$(run_guard "$home" '{}') || rc=$?
    reap "$GUARD_WATCHER_PID"
    [ "$rc" -eq 0 ] || fail "the guard refused the turn end without the idle switches ($sw, rc=$rc): $out"
    assert_not_contains "$out" 'TURN WOULD END IDLE' "the idle banner appeared without the switches ($sw)"
  done
  pass "without config/progress-turnend-guard and config/progress-sweep the guard never refuses an idle turn end"
}

# A zero sweep bound must not disable the bound: the guard falls back to its
# 20s default, so a sweep that hangs past it still lets the turn end silently.
test_guard_zero_sweep_timeout_still_bounds_a_hung_sweep() {
  local home out rc start elapsed
  home=$(make_guard_home guard-zero-timeout)
  arm_fake_watcher "$home"
  cat > "$home/bin/fm-progress-sweep.sh" <<'SH'
#!/usr/bin/env bash
sleep 30
printf 'orphan\tlate\tworker-dead\n'
SH
  chmod +x "$home/bin/fm-progress-sweep.sh"
  start=$(date +%s)
  rc=0
  out=$(FM_PROGRESS_SWEEP_TIMEOUT_SECS=0 run_guard "$home" '{"stop_hook_active":false}') || rc=$?
  elapsed=$(( $(date +%s) - start ))
  reap "$GUARD_WATCHER_PID"
  expect_code 0 "$rc" "a hung sweep under a zero bound must let the turn end: $out"
  assert_not_contains "$out" "TURN WOULD END IDLE" "a sweep killed by its bound must not refuse the turn"
  [ "$elapsed" -lt 28 ] || fail "a zero bound left the hung sweep unbounded (${elapsed}s)"
  pass "turn-end guard: FM_PROGRESS_SWEEP_TIMEOUT_SECS=0 still bounds a hung sweep"
}

fm_test_run \
  test_guard_refuses_idle_turn_on_oct31_state \
  test_guard_silent_for_paused_held_blocked_rows \
  test_guard_refuses_idle_with_nothing_in_flight \
  test_guard_claude_mode_bounds_idle_followup \
  test_guard_claude_idle_followup_is_per_session \
  test_guard_claude_autoarm_handoff_still_refuses_idle \
  test_guard_readonly_session_not_refused_idle \
  test_pi_adapter_relays_idle_banner_unframed \
  test_opencode_adapter_runs_idle_guard_after_arming \
  test_guard_idle_refusal_is_off_without_the_switches \
  test_guard_zero_sweep_timeout_still_bounds_a_hung_sweep
