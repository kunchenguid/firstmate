#!/usr/bin/env bash
# Pin the Pi/OpenCode recovery-loop fix: one announcement per generation, and a
# handling successor that keeps supervising instead of going blind.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-recovery-loop)
export NODE_NO_WARNINGS=1

install_pi_watch_extension_fixture() {
  local repo=$1
  mkdir -p \
    "$repo/.pi/extensions/lib" \
    "$repo/node_modules/@earendil-works/pi-coding-agent" \
    "$repo/node_modules/@earendil-works/pi-tui" \
    "$repo/node_modules/typebox" \
    "$repo/bin"
  cp "$ROOT/.pi/extensions/fm-primary-pi-watch.ts" "$repo/.pi/extensions/fm-primary-pi-watch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$repo/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-native-contract.ts" "$repo/.pi/extensions/lib/fm-native-contract.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$repo/.pi/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.pi/extensions/lib/fm-calm-visibility.ts" "$repo/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  chmod +x "$repo/bin/fm-operational-input.sh"
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/package.json" <<'JSON'
{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
export function getMarkdownTheme() { return {}; }
export class UserMessageComponent {
  render() { return []; }
  invalidate() {}
}
JS
  cat > "$repo/node_modules/@earendil-works/pi-tui/package.json" <<'JSON'
{"name":"@earendil-works/pi-tui","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-tui/index.js" <<'JS'
export class Box {
  addChild() {}
  clear() {}
  setBgFn() {}
}
export class Container {}
export class Text {}
JS
  cat > "$repo/node_modules/typebox/package.json" <<'JSON'
{"name":"typebox","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/typebox/index.js" <<'JS'
export const Type = {
  Object(properties) {
    return { type: "object", properties, additionalProperties: false };
  },
};
JS
}

# T1: a lost --handling-delivered handshake must not re-announce forever.
# The real Pi extension drives the real arm/watcher, with only the handshake
# RPC forced to fail. After the first recovery follow-up, wait past the old
# ~52s loop period so a regression would emit a second follow-up.
test_unacknowledged_recovery_is_announced_once_per_generation() {
  local repo home plugin fakebin out status lock_pid messages
  repo="$TMP_ROOT/t1-root"
  home="$TMP_ROOT/t1-home"
  fakebin="$TMP_ROOT/t1-fakebin"
  mkdir -p "$repo/bin" "$home/state" "$home/config" "$fakebin"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/fm-primary-pi-watch.ts"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$repo/bin/fm-watch-arm.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --handling-delivered ]; then
  exit 1
fi
export FM_ROOT_OVERRIDE="$ROOT"
export PATH="$fakebin:\$PATH"
exec "$ROOT/bin/fm-watch-arm.sh" "\$@"
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  : > "$home/state/seed.meta"
  printf 'pending:downtime:seed.1.aaa\n' > "$home/state/.watcher-down"
  chmod 600 "$home/state/.watcher-down"
  printf '%s\t1\tcheck\tseed\tcheck: seed recovery\n' "$(date +%s)" > "$home/state/.wake-queue"
  out=$(
    PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" \
      FM_STATE_OVERRIDE="$home/state" PATH="$fakebin:$PATH" \
      FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const prompts = [];
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async (message) => {
    prompts.push(String(message));
  },
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!tool) throw new Error("Pi watch tool was not registered");
await tool.execute("tool-call-t1", {}, undefined, undefined, {});
const deadline = Date.now() + 75000;
let firstAt = 0;
while (Date.now() < deadline) {
  const rearm = prompts.filter((message) => message.includes("check: rearm-resurface"));
  if (rearm.length > 1) {
    throw new Error(`unbounded recovery loop: ${rearm.length} rearm-resurface follow-ups`);
  }
  if (rearm.length === 1 && firstAt === 0) firstAt = Date.now();
  if (firstAt && Date.now() - firstAt >= 55000) break;
  await new Promise((resolve) => setTimeout(resolve, 200));
}
const rearm = prompts.filter((message) => message.includes("check: rearm-resurface"));
if (rearm.length !== 1) {
  throw new Error(`expected exactly one recovery follow-up, got ${rearm.length}: ${prompts.join(" || ")}`);
}
const lockPid = existsSync(`${process.env.FM_HOME}/state/.watch.lock/pid`)
  ? readFileSync(`${process.env.FM_HOME}/state/.watch.lock/pid`, "utf8").trim()
  : "";
if (!/^[0-9]+$/.test(lockPid)) throw new Error("successor watcher lock pid missing");
try {
  process.kill(Number(lockPid), 0);
} catch {
  throw new Error(`successor watcher ${lockPid} is not alive`);
}
const marker = readFileSync(`${process.env.FM_HOME}/state/.watcher-down`, "utf8").trim();
if (!marker.startsWith("announced:") && !marker.startsWith("pending:")) {
  throw new Error(`successor did not keep a live recovery episode: ${marker}`);
}
console.log(`T1_MESSAGES=${rearm.length}`);
console.log(`T1_LOCK_PID=${lockPid}`);
console.log(`T1_MARKER=${marker}`);
process.exit(0);
EOF
  )
  status=$?
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '%s\n' "$out"
  fi
  lock_pid=$(sed -n 's/^T1_LOCK_PID=//p' <<<"$out" | tail -1)
  messages=$(sed -n 's/^T1_MESSAGES=//p' <<<"$out" | tail -1)
  if [ -n "$lock_pid" ]; then
    kill -TERM "$lock_pid" 2>/dev/null || true
  fi
  expect_code 0 "$status" "an unacknowledged recovery must be announced at most once per generation: $out"
  [ "$messages" = 1 ] || fail "T1 did not report a single recovery follow-up: $out"
  pass "unacknowledged recovery is announced at most once per generation and the successor stays alive"
}

# T4/T5: exercise the publication/recovery boundary through the real Pi host,
# arm and watcher. A captured result stays unhandled throughout repeated
# reconciles, including simultaneous publishers; an idle source is the
# empty-queue control. Only a genuinely new result may wake the successor.
run_repeated_rearm_case() {
  local mode=$1 dir repo home claims fakebin out status
  dir=$(make_case "repeated-rearm-$mode")
  repo="$dir/root"
  home="$dir/home"
  claims="$home/procevent-claims"
  fakebin="$dir/fakebin"
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/procevent-publish-once"
  fm_test_track_watcher_state "$home/state"
  fm_test_track_procevent_home "$home" "$claims"
  install_pi_watch_extension_fixture "$repo"
  # A stored argv runs only as its installed adapter's listener, so the idle
  # source registers through a fixture code root whose other commands are the
  # real Lavish adapter, and every runner call in this case uses that root.
  fm_test_procevent_listener_adapter "$dir/stub-root" lavish "$ROOT/bin/fm-procevent-lavish.sh"
  cat > "$repo/bin/fm-watch-arm.sh" <<SH
#!/usr/bin/env bash
export FM_ROOT_OVERRIDE="$dir/stub-root"
export PATH="$fakebin:\$PATH"
exec "$ROOT/bin/fm-watch-arm.sh" "\$@"
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  cat > "$dir/idle-source.sh" <<'SH'
#!/usr/bin/env bash
while [ "$SECONDS" -lt 180 ]; do sleep 0.1; done
exit 1
SH
  chmod +x "$dir/idle-source.sh"
  FM_ROOT_OVERRIDE="$dir/stub-root" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_PROCEVENT_CLAIM_ROOT="$claims" \
    "$ROOT/bin/fm-procevent.sh" register lavish idle -- \
    "$dir/stub-root/bin/fm-procevent-lavish.sh" poll "$dir/idle-source.sh" \
    >/dev/null || fail "could not register idle source"
  out=$(
    TEST_MODE="$mode" PRODUCTION_ROOT="$ROOT" ADAPTER_ROOT="$dir/stub-root" \
      PLUGIN="$repo/.pi/extensions/fm-primary-pi-watch.ts" \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_STATE_OVERRIDE="$home/state" \
      FM_PROCEVENT_CLAIM_ROOT="$claims" \
      PATH="$fakebin:$PATH" FM_POLL=1 FM_SIGNAL_GRACE=0 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      node --input-type=module 2>&1 <<'EOF'
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { pathToFileURL } from "node:url";
const exec = promisify(execFile);
const state = process.env.FM_STATE_OVERRIDE;
const root = process.env.PRODUCTION_ROOT;
const captured = process.env.TEST_MODE === "captured";
const prompts = [];
let tool;
const pi = {
  on() {}, registerCommand() {},
  registerTool(candidate) { if (candidate.name === "fm_watch_arm_pi") tool = candidate; },
  async sendUserMessage(message) { prompts.push(String(message)); },
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const read = (name) => existsSync(`${state}/${name}`) ? readFileSync(`${state}/${name}`, "utf8").trim() : "";
const rows = () => read(".wake-queue").split("\n").filter(Boolean).map((row) => row.split("\t"));
const deliveries = () => prompts.filter((message) => message.includes("FIRSTMATE WATCHER WAKE:"));
async function waitFor(predicate, description) {
  for (let i = 0; i < 200; i++) {
    if (predicate()) return;
    await sleep(100);
  }
  throw new Error(`timed out: ${description}; prompts=${prompts.join(" || ")}; marker=${read(".watcher-down")}`);
}
async function command(script, ...args) {
  return exec("bash", [`${root}/bin/${script}`, ...args], { env: { ...process.env, FM_ROOT_OVERRIDE: process.env.ADAPTER_ROOT } });
}
function capture(seq) {
  mkdirSync(`${state}/procevent-inbox`, { recursive: true });
  writeFileSync(`${state}/procevent-inbox/review.${seq}.result`, "session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  feedback,repair\n", { mode: 0o600 });
  writeFileSync(`${state}/procevent-inbox/review.${seq}.adapter`, "lavish\n", { mode: 0o600 });
}
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
try {
  const mod = await import(pathToFileURL(process.env.PLUGIN).href);
  mod.default(pi);
  if (!tool) throw new Error("Pi watch tool was not registered");
  if (captured) capture(1);
  await Promise.all([command("fm-procevent.sh", "reconcile"), command("fm-procevent.sh", "reconcile")]);
  if (!captured) writeFileSync(`${state}/.watcher-down`, "pending:downtime:empty.1.fixture\n", { mode: 0o600 });
  await tool.execute("initial-arm", {}, undefined, undefined, {});
  await waitFor(() => deliveries().length >= 1 && read(".watcher-down").startsWith("announced:handling:"), "first delivery and handling successor");
  const successor = read(".watch.lock/pid");
  const beat = statSync(`${state}/.last-watcher-beat`).mtimeMs;
  for (let cycle = 0; cycle < 4; cycle++) {
    // Two publishers enter the real source/queue serialization together.
    await Promise.all([command("fm-procevent.sh", "reconcile"), command("fm-procevent.sh", "reconcile")]);
    await tool.execute(`rearm-${cycle}`, {}, undefined, undefined, {});
    await sleep(1200);
    if (deliveries().length !== 1) throw new Error(`recovery flood for one unresolved result: ${deliveries().length} announcements`);
    if (rows().length !== (captured ? 1 : 0)) throw new Error(`duplicate queued result: ${JSON.stringify(rows())}`);
    if (captured && existsSync(`${state}/procevent-inbox/review.1.handled`)) throw new Error("publication acknowledged the result");
  }
  if (read(".watch.lock/pid") !== successor) throw new Error("quiet handling successor was replaced");
  process.kill(Number(successor), 0);
  if (statSync(`${state}/.last-watcher-beat`).mtimeMs <= beat) throw new Error("successor beacon did not advance");
  if (captured && rows()[0][3] !== "procevent:review:1") throw new Error("result identity was lost");
  const sources = await command("fm-procevent.sh", "list");
  if (!/^idle\s+lavish\s+live\s+0$/m.test(sources.stdout)) throw new Error(`idle long-poll source was not live: ${sources.stdout}`);
  console.log(`REPEATED_REARM_${process.env.TEST_MODE}: announcements=1 rows=${rows().length} cycles=4 concurrent-publishers=2 beacon=advanced`);

  // New logical work must reopen recovery even while the first is unhandled.
  capture(2);
  await command("fm-procevent.sh", "reconcile");
  await waitFor(() => deliveries().length >= 2 && read(".watcher-down").startsWith("announced:handling:"), "distinct result delivery");
  if (deliveries().length !== 2 || !rows().some((row) => row[3] === "procevent:review:2")) throw new Error("distinct result was swallowed");
  if (captured) await command("fm-procevent.sh", "handled", "review", "1");
  await command("fm-procevent.sh", "handled", "review", "2");
  const drain = await command("fm-wake-drain.sh");
  const ack = drain.stderr.match(/--ack-through ([0-9]+) --recovery-generation ([A-Za-z0-9._-]+)/);
  if (!ack) throw new Error(`drain did not offer acknowledgement: ${drain.stderr}`);
  await command("fm-wake-drain.sh", "--ack-through", ack[1], "--recovery-generation", ack[2]);
  if (rows().length || !read(".watcher-down").startsWith("acked:")) throw new Error("handling and row acknowledgement did not settle recovery");
  await command("fm-procevent.sh", "reconcile");
  if (rows().length) throw new Error("handled result was republished");
  console.log(`REPEATED_REARM_${process.env.TEST_MODE}: distinct-result=delivered marker=acked queue=empty`);
  process.exit(0);
} catch (error) {
  console.error(error);
  process.exit(1);
}
EOF
  )
  status=$?
  [ "${FM_TEST_EVIDENCE:-0}" != 1 ] || printf '%s\n' "$out"
  expect_code 0 "$status" "repeated reconcile/re-arm ($mode): $out"
  pass "repeated reconcile/re-arm ($mode) announces once, delivers new work and settles after acknowledgement"
}

test_repeated_rearm_with_no_new_actionable_result_announces_once() {
  run_repeated_rearm_case captured
}

test_repeated_rearm_with_empty_queue_announces_once() {
  run_repeated_rearm_case empty
}

# T2: a handling successor must enter its poll loop and surface a real crew
# event within a bounded startup-and-poll budget instead of sitting in a
# pre-loop wait that refreshes the liveness beacon and then exits with a
# synthetic rearm-resurface.
test_handling_successor_does_not_go_blind() {
  local dir home state fakebin child event_start now out
  dir=$(make_case recovery-gap-successor)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  : > "$state/crew.meta"
  printf 'pending:downtime:gap.1.aaa\n' > "$state/.watcher-down"
  chmod 600 "$state/.watcher-down"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" > "$out" 2>&1 &
  child=$!
  now=0
  while [ "$now" -lt 40 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] && break
    sleep 0.1
    now=$((now + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not take the watcher lock"; }
  sleep 0.4
  printf 'done: crew finished its task\n' >> "$state/crew.status"
  event_start=$(date +%s)
  now=0
  while [ "$now" -lt 20 ]; do
    if grep -q '^signal:' "$out" 2>/dev/null; then
      break
    fi
    sleep 0.5
    now=$((now + 1))
  done
  if ! grep -q '^signal:' "$out" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "handling successor did not surface the crew event within the bounded startup-and-poll budget (waited $(( $(date +%s) - event_start ))s): $(cat "$out")"
  fi
  grep -F 'crew.status' "$out" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not name the crew status file: $(cat "$out")"; }
  grep "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not enqueue a durable row for the crew event"; }
  ! grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor emitted synthetic recovery instead of supervising: $(cat "$out")"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T2_WATCH_OUTPUT=%s\n' "$(tr '\n' ' ' < "$out")"
    printf 'T2_QUEUE_ROW=%s\n' "$(grep "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" | tail -1)"
  fi
  kill -TERM "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  pass "a resurfacing handling successor stays alive and supervises instead of going blind"
}

# T3: a row appended after the predecessor closes but before its handling
# successor can inspect the queue must survive the handoff and reach main.
test_handling_successor_resurfaces_a_row_appended_during_startup() {
  local dir home state fakebin child blocker now out
  dir=$(make_case recovery-startup-append)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  printf 'pending:downtime:later.1.aaa\n' > "$state/.watcher-down"
  chmod 600 "$state/.watcher-down"
  printf '%s\t1\tstale\tfm-demo\tstale: fm-demo (the delivered wake)\n' "$(date +%s)" > "$state/.wake-queue"
  printf '1\n' > "$state/.wake-queue.seq"
  out="$dir/watch.out"

  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    : > "$2/queue-held"
    while [ ! -e "$2/append-now" ]; do sleep 0.02; done
    fm_wake_append_locked check inbox:n1 "check: captain inbox note n1 - from Basecamp" || exit 1
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" &
  blocker=$!
  now=0
  while [ "$now" -lt 100 ] && [ ! -e "$state/queue-held" ]; do
    sleep 0.02
    now=$((now + 1))
  done
  [ -e "$state/queue-held" ] || { kill "$blocker" 2>/dev/null || true; fail "fixture: queue lock was not held"; }

  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" > "$out" 2>&1 &
  child=$!
  now=0
  while [ "$now" -lt 40 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] && break
    sleep 0.1
    now=$((now + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] \
    || { kill -TERM "$child" "$blocker" 2>/dev/null || true; fail "handling successor did not take the watcher lock"; }
  : > "$state/append-now"
  wait "$blocker" || { kill -TERM "$child" 2>/dev/null || true; fail "fixture: startup append failed"; }
  now=0
  while [ "$now" -lt 40 ] && [ ! -e "$state/.last-watcher-beat" ]; do
    sleep 0.1
    now=$((now + 1))
  done
  [ -e "$state/.last-watcher-beat" ] \
    || { kill -TERM "$child" 2>/dev/null || true; fail "fixture: handling successor never finished startup"; }
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_begin_handling "$2/.watcher-down" later.1.aaa || exit 1
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    awk -F "\t" "\$2 != 1" "$FM_WAKE_QUEUE" > "$FM_WAKE_QUEUE.tmp" \
      && mv -f "$FM_WAKE_QUEUE.tmp" "$FM_WAKE_QUEUE" || exit 1
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    fm_recovery_marker_handling_settled "$2/.watcher-down"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" \
    || { kill -TERM "$child" 2>/dev/null || true; fail "fixture: handled-turn settlement failed"; }

  now=0
  while [ "$now" -lt 40 ] && kill -0 "$child" 2>/dev/null; do
    sleep 0.25
    now=$((now + 1))
  done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "handling successor never resurfaced the startup-window row: $(cat "$out"; cat "$state/.watcher-down")"
  fi
  wait "$child" 2>/dev/null || true
  [ "$(grep -c '^check: rearm-resurface$' "$out")" -eq 1 ] \
    || fail "handling successor did not close once with the recovery wake: $(cat "$out")"
  grep "$(printf '\tcheck\tinbox:n1\t')" "$state/.wake-queue" >/dev/null \
    || fail "the resurfaced inbox row must stay queued for main"
  grep -E '^(pending|announced):downtime:' "$state/.watcher-down" >/dev/null \
    || fail "the resurfaced close must leave a deliverable downtime episode: $(cat "$state/.watcher-down")"
  pass "a handling successor resurfaces a row appended during startup"
}

test_repeated_rearm_with_no_new_actionable_result_announces_once
test_repeated_rearm_with_empty_queue_announces_once
test_handling_successor_does_not_go_blind
test_handling_successor_resurfaces_a_row_appended_during_startup
test_unacknowledged_recovery_is_announced_once_per_generation
