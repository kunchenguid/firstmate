#!/usr/bin/env bash
# Focused rendering, lifecycle, persistence, and interactive TUI checks for /calm.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-calm-pi-extension)
EXT="$ROOT/.pi/extensions/fm-calm.ts"
ASSISTANT_LAYOUT="$ROOT/.pi/extensions/lib/fm-calm-assistant-layout.ts"
PRESERVATION="$ROOT/.pi/extensions/lib/fm-calm-preservation.ts"
OPERATIONAL_USER_LAYOUT="$ROOT/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
PENDING_OPERATIONAL_LAYOUT="$ROOT/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
VISIBILITY="$ROOT/.pi/extensions/lib/fm-calm-visibility.ts"
WORKING_SHIP="$ROOT/.pi/extensions/lib/fm-calm-working-ship.ts"
WORKING_SHIP_SPRITE="$ROOT/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
WORKING_SPACESHIP="$ROOT/.pi/extensions/lib/fm-calm-working-spaceship.ts"
WATCH_EXT="$ROOT/.pi/extensions/fm-primary-pi-watch.ts"
OPERATIONAL_INPUT="$ROOT/bin/fm-operational-input.sh"
PI_OPERATIONAL_INPUT="$ROOT/.pi/extensions/lib/fm-operational-input.ts"
PI_PACKAGE_DIR=${FM_PI_PACKAGE_DIR:-"$(npm root -g 2>/dev/null)/@earendil-works/pi-coding-agent"}
TMUX_SOCKET="fm-calm-$$"
TMUX_SESSION="fm-calm-e2e"
# Verified against Pi 0.81.1 and 0.82.0 (docs/calm-mode-feasibility.md). This is
# known-good evidence, not a support ceiling: the fixtures below run against whatever
# Pi is actually installed, and record_pi_version_evidence never rejects a newer
# version. The tracked presentation adapters probe the exact API they patch (see
# .pi/extensions/fm-calm.ts) instead of relying on version inference, so a version
# string is evidence for the record, not a gate.
record_pi_version_evidence() {
  local version=$1 context=$2
  [ -n "$version" ] || fail "$context could not determine the installed Pi version"
}

cleanup() {
  if command -v tmux >/dev/null 2>&1; then
    tmux -L "$TMUX_SOCKET" kill-server 2>/dev/null || true
  fi
  fm_test_cleanup
}
trap cleanup EXIT

wait_for_text() {
  local file=$1 text=$2 i=0
  while [ "$i" -lt 120 ]; do
    # Include recent scrollback: expanding a long restored transcript can move
    # the asserted tool output above the current viewport while the footer and
    # editor remain visible.
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S -600 >"$file" 2>/dev/null || true
    grep -Fq "$text" "$file" 2>/dev/null && return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

# Pi 1.0.0 defaults its TUI to a fullscreen alternate-screen mode whose scrollable
# transcript is application-owned: rows that leave the viewport stay reachable
# through Pi's own scroll keys but never enter terminal scrollback, so
# tmux capture-pane -S can no longer see them. Transcript assertions below need
# real terminal scrollback, so each launch pins the regular TUI mode wherever the
# flag exists; versions without the flag retain their existing launch arguments.
PI_TUI_MODE_ARGS=
if pi --help 2>&1 | grep -q -- '--tui-mode'; then
  PI_TUI_MODE_ARGS='--tui-mode regular'
fi

find_chrome() {
  local candidate
  if [ -n "${FM_CHROME_BIN:-}" ] && [ -x "$FM_CHROME_BIN" ]; then
    printf '%s\n' "$FM_CHROME_BIN"
    return 0
  fi
  for candidate in \
    google-chrome \
    google-chrome-stable \
    chromium \
    chromium-browser \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
  do
    if command -v "$candidate" >/dev/null 2>&1; then
      command -v "$candidate"
      return 0
    fi
  done
  return 1
}

# Render an exported session in real Chrome and leave the DOM in <out_file>.
#
# Rendering is a vendor-tool step, not a Calm guarantee: the DOM assertions the
# caller runs afterwards are what protect the contract. Headless Chrome start-up
# is the part that fails intermittently on a loaded CI runner - it can exit
# before writing any DOM at all - and the original single unattended attempt
# discarded both Chrome's stderr and its exit status, so a CI break surfaced as
# a bare "could not render" with nothing in the log to tell a Chrome start-up
# crash apart from a real change in Pi's export shape.
#
# So: retry the render a bounded number of times on a fresh profile, and when
# every attempt fails, print the Chrome binary, its version, the installed Pi
# version, and each attempt's exit status, stderr tail, and whether the helper
# timed the attempt out - when it did, the exit status is only this helper's own
# kill signal. The extra flags remove Chrome's background-network and /dev/shm
# dependencies, which are the start-up surfaces that fail on a runner; neither
# changes the rendered DOM of a local file.
render_export_dom() {
  local chrome=$1 source_file=$2 out_file=$3 pi_version=$4
  local attempt pid status wait_count wait_limit reap_wait log profile report timed_out
  local -a profile_arg
  report="$TMP_ROOT/chrome-render-report.txt"
  wait_limit=${FM_CHROME_RENDER_WAIT_TICKS:-300}
  : >"$report"
  for attempt in 1 2 3; do
    log="$TMP_ROOT/chrome-render-$attempt.err"
    profile="$TMP_ROOT/chrome-home-$attempt"
    rm -rf "$profile"
    mkdir -p "$profile"
    : >"$out_file"
    # Isolate the profile per attempt. On Linux and every other non-Darwin
    # platform an explicit --user-data-dir pointing at a brand-new profile makes
    # Chrome's first-run initialization never complete on at least Google Chrome
    # for Testing 151.0.7922.34: the browser and its renderers start, but
    # --dump-dom never returns, so all three bounded attempts end exit=0
    # timed_out=yes bytes=0 and the DOM assertions below never run at all. A
    # private HOME is Chromium's documented isolation switch there and renders
    # the same document in about a second. macOS derives its profile directory
    # from ~/Library regardless of HOME, so Darwin keeps the explicit
    # --user-data-dir that was this file's original isolation. Either way each
    # attempt starts from the fresh directory removed just above.
    case "$(uname -s)" in
      Darwin) profile_arg=(--user-data-dir="$profile") ;;
      *) profile_arg=() ;;
    esac
    HOME="$profile" XDG_CONFIG_HOME="$profile/.config" XDG_CACHE_HOME="$profile/.cache" \
      "$chrome" \
      ${profile_arg[@]+"${profile_arg[@]}"} \
      --headless=new \
      --disable-gpu \
      --no-sandbox \
      --disable-dev-shm-usage \
      --disable-background-networking \
      --virtual-time-budget=2000 \
      --dump-dom \
      "file://$source_file" >"$out_file" 2>"$log" &
    pid=$!
    # Check the DOM before Chrome's liveness, so an attempt that writes the
    # complete dump and exits immediately is still read as a success.
    wait_count=0
    while [ "$wait_count" -lt "$wait_limit" ]; do
      grep -Fq '</html>' "$out_file" 2>/dev/null && break
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
      wait_count=$((wait_count + 1))
    done
    timed_out=no
    if [ "$wait_count" -ge "$wait_limit" ]; then
      timed_out=yes
    fi
    kill "$pid" 2>/dev/null || true
    # Chrome can retain --headless=new after --dump-dom completes and ignore TERM,
    # so an unbounded wait can hang after the complete DOM has been captured.
    reap_wait=0
    while kill -0 "$pid" 2>/dev/null && [ "$reap_wait" -lt 20 ]; do
      sleep 0.1
      reap_wait=$((reap_wait + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
    fi
    status=0
    wait "$pid" 2>/dev/null || status=$?
    grep -Fq '</html>' "$out_file" 2>/dev/null && return 0
    printf 'attempt %s: exit=%s timed_out=%s bytes=%s stderr=%s\n' \
      "$attempt" "$status" "$timed_out" "$(wc -c <"$out_file" | tr -d ' ')" \
      "$(tail -c 400 "$log" 2>/dev/null | tr '\n' ' ')" >>"$report"
  done
  printf 'chrome=%s chrome_version=%s pi=%s; %s' \
    "$chrome" "$("$chrome" --version 2>&1 | head -1)" "$pi_version" \
    "$(tr '\n' ' ' <"$report")"
  return 1
}

test_home_resolution() {
  local fixture out status version
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi calm home-resolution test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi
  version=$(node -p "require('$PI_PACKAGE_DIR/package.json').version")
  record_pi_version_evidence "$version" "Pi calm compatibility assumptions"

  fixture="$TMP_ROOT/home-resolution"
  mkdir -p \
    "$fixture/project/.pi/extensions/lib" \
    "$fixture/project/node_modules/@earendil-works" \
    "$fixture/override" \
    "$fixture/launch-cwd"
  cp "$EXT" "$fixture/project/.pi/extensions/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$fixture/project/.pi/extensions/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/project/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$fixture/project/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$fixture/project/.pi/extensions/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/project/.pi/extensions/lib/fm-operational-input.ts"
  ln -s "$PI_PACKAGE_DIR" "$fixture/project/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$PI_PACKAGE_DIR/node_modules/@earendil-works/pi-tui" "$fixture/project/node_modules/@earendil-works/pi-tui"
  ln -s "$PI_PACKAGE_DIR/node_modules/typebox" "$fixture/project/node_modules/typebox"
  printf '%s\n' '{"type":"module"}' >"$fixture/project/package.json"

  out=$(cd "$fixture/launch-cwd" && \
    EXT="$fixture/project/.pi/extensions/fm-calm.ts" \
    OVERRIDE_HOME="$fixture/override" \
    EXTENSION_HOME="$fixture/project" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const extension = await import(`${pathToFileURL(process.env.EXT).href}?home=${Date.now()}`);

function registerCalm() {
  const handlers = new Map();
  let calmCommand;
  const pi = {
    events: {
      emit() {},
      on() {},
    },
    on(event, handler) {
      handlers.set(event, handler);
    },
    registerCommand(name, command) {
      if (name === "calm") calmCommand = command;
    },
    registerEntryRenderer() {},
    registerTool() {},
    getAllTools() {
      return [];
    },
  };
  extension.default(pi);
  if (!calmCommand || !handlers.has("session_start")) {
    throw new Error("Calm extension did not register its command and session handler");
  }
  return { calmCommand, sessionStart: handlers.get("session_start") };
}

const context = {
  ui: {
    getEditorText() {
      return "";
    },
    getToolsExpanded() {
      return false;
    },
    onTerminalInput() {
      return () => {};
    },
    setHiddenThinkingLabel() {},
    setStatus() {},
    setToolsExpanded() {},
    setWorkingVisible() {},
    notify() {},
  },
};

delete process.env.FM_HOME;
delete process.env.FM_CONFIG_OVERRIDE;
process.env.FM_ROOT_OVERRIDE = process.env.OVERRIDE_HOME;
let calm = registerCalm();
calm.sessionStart({ reason: "startup" }, context);
await calm.calmCommand.handler("", context);
if (readFileSync(`${process.env.OVERRIDE_HOME}/config/calm`, "utf8") !== "on\n") {
  throw new Error("Calm ignored FM_ROOT_OVERRIDE when FM_HOME was unset");
}

delete process.env.FM_ROOT_OVERRIDE;
calm = registerCalm();
calm.sessionStart({ reason: "startup" }, context);
await calm.calmCommand.handler("", context);
if (readFileSync(`${process.env.EXTENSION_HOME}/config/calm`, "utf8") !== "on\n") {
  throw new Error("Calm did not derive the Firstmate home from its extension path");
}
if (existsSync(`${process.cwd()}/config/calm`)) {
  throw new Error("Calm wrote its preference under Pi's launch directory");
}
JS
)
  status=$?
  [ "$status" -eq 0 ] || fail "Pi calm home resolution failed: $out"
  [ -z "$out" ] || fail "Pi calm home-resolution test printed output: $out"
  pass "Pi calm resolves its persistent home independently of Pi's launch directory"
}

test_pi_compat_no_upper_bound() {
  local version
  for version in 0.83.0 0.90.0 1.0.0 2.3.4 0.82.1 10.20.30; do
    record_pi_version_evidence "$version" "synthetic newer Pi" \
      || fail "record_pi_version_evidence rejected Pi $version solely for being newer than 0.82.0"
  done
  if (record_pi_version_evidence "" "malformed Pi version probe") 2>/dev/null; then
    fail "record_pi_version_evidence accepted a missing/malformed Pi version"
  fi
  pass "Pi calm compatibility evidence never rejects a Pi version for being newer than 0.82.0, and still fails closed on a missing or malformed version"
}

test_pi_compat_degraded_adapter() {
  local fixture out status
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi calm degraded-adapter test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi

  fixture="$TMP_ROOT/degraded-adapter"
  mkdir -p \
    "$fixture/project/.pi/extensions/lib" \
    "$fixture/project/node_modules/@earendil-works"
  cp "$EXT" "$fixture/project/.pi/extensions/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$fixture/project/.pi/extensions/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/project/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$fixture/project/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$fixture/project/.pi/extensions/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/project/.pi/extensions/lib/fm-operational-input.ts"
  ln -s "$PI_PACKAGE_DIR" "$fixture/project/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$PI_PACKAGE_DIR/node_modules/@earendil-works/pi-tui" "$fixture/project/node_modules/@earendil-works/pi-tui"
  ln -s "$PI_PACKAGE_DIR/node_modules/typebox" "$fixture/project/node_modules/typebox"
  printf '%s\n' '{"type":"module"}' >"$fixture/project/package.json"

  out=$(cd "$fixture/project" && \
    EXT="$fixture/project/.pi/extensions/fm-calm.ts" \
    PI_PACKAGE_DIR="$PI_PACKAGE_DIR" \
    node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";

const packageRoot = process.env.PI_PACKAGE_DIR;
const { AssistantMessageComponent } = await import(
  pathToFileURL(`${packageRoot}/dist/modes/interactive/components/assistant-message.js`).href
);
const originalUpdateContent = AssistantMessageComponent.prototype.updateContent;
if (typeof originalUpdateContent !== "function") {
  throw new Error(
    "fixture precondition failed: installed Pi lacks AssistantMessageComponent.prototype.updateContent",
  );
}
delete AssistantMessageComponent.prototype.updateContent;

const diagnostics = [];
const originalConsoleError = console.error;
console.error = (...args) => diagnostics.push(args.join(" "));

let calmCommand;
const handlers = new Map();
const pi = {
  events: { emit() {}, on() {} },
  on(event, handler) {
    handlers.set(event, handler);
  },
  registerCommand(name, command) {
    if (name === "calm") calmCommand = command;
  },
  registerEntryRenderer() {},
  registerTool() {},
};

let threw = false;
try {
  const extension = await import(`${pathToFileURL(process.env.EXT).href}?degraded=${Date.now()}`);
  extension.default(pi);
} catch {
  threw = true;
}
console.error = originalConsoleError;

if (threw) {
  throw new Error(
    "a missing presentation API crashed the whole Calm extension instead of degrading just that adapter",
  );
}
if (!calmCommand || !handlers.has("session_start")) {
  throw new Error(
    "Calm command/session lifecycle did not register when only one presentation adapter was unavailable",
  );
}
if (typeof AssistantMessageComponent.prototype.updateContent !== "undefined") {
  throw new Error(
    "the degraded adapter path patched updateContent anyway despite the missing API, which would claim false success",
  );
}
const sawClearSkipReason = diagnostics.some(
  (line) => line.includes("collapsed-thinking") && /unavailable|skip/i.test(line),
);
if (!sawClearSkipReason) {
  throw new Error(
    `missing a clear skip reason for the degraded collapsed-thinking adapter; saw: ${JSON.stringify(diagnostics)}`,
  );
}

AssistantMessageComponent.prototype.updateContent = originalUpdateContent;
JS
)
  status=$?
  [ "$status" -eq 0 ] || fail "Pi calm degraded-adapter path failed: $out"
  [ -z "$out" ] || fail "Pi calm degraded-adapter test printed output: $out"
  pass "a missing collapsed-thinking presentation API degrades only that Calm adapter with a clear skip reason, while the rest of Calm still registers"
}

test_pi_compat_missing_adapter_exports() {
  local fixture out status
  if ! command -v node >/dev/null 2>&1; then
    echo "skip: node not found for Pi calm missing-adapter-export test"
    return 0
  fi

  fixture="$TMP_ROOT/missing-adapter-exports"
  mkdir -p \
    "$fixture/project/.pi/extensions/lib" \
    "$fixture/project/node_modules/@earendil-works/pi-coding-agent"
  cp "$ASSISTANT_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$fixture/project/.pi/extensions/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/project/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$fixture/project/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$fixture/project/.pi/extensions/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/project/.pi/extensions/lib/fm-operational-input.ts"
  printf '%s\n' '{"type":"module"}' >"$fixture/project/package.json"
  printf '%s\n' \
    '{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}' \
    >"$fixture/project/node_modules/@earendil-works/pi-coding-agent/package.json"
  printf '%s\n' \
    'export function getMarkdownTheme() { return {}; }' \
    'export class UserMessageComponent {}' \
    >"$fixture/project/node_modules/@earendil-works/pi-coding-agent/index.js"

  out=$(cd "$fixture/project" && node --input-type=module 2>&1 <<'JS'
const assistant = await import("./.pi/extensions/lib/fm-calm-assistant-layout.ts");
const operational = await import("./.pi/extensions/lib/fm-calm-operational-user-layout.ts");
const pending = await import("./.pi/extensions/lib/fm-calm-pending-operational-layout.ts");

for (const [name, install, expected] of [
  ["collapsed-thinking", assistant.installCalmAssistantLayout, "AssistantMessageComponent"],
  ["operational-user-row", operational.installCalmOperationalUserLayout, "InteractiveMode"],
  ["queued-operational-row", pending.installCalmPendingOperationalLayout, "InteractiveMode"],
]) {
  let reason;
  try {
    install();
  } catch (error) {
    reason = error instanceof Error ? error.message : String(error);
  }
  if (!reason?.includes(expected)) {
    throw new Error(
      `${name} adapter did not load and report its missing runtime export: ${String(reason)}`,
    );
  }
}
JS
)
  status=$?
  [ "$status" -eq 0 ] || fail "Pi calm missing-adapter-export path failed: $out"
  [ -z "$out" ] || fail "Pi calm missing-adapter-export test printed output: $out"
  pass "missing Pi presentation class exports reach the independent adapter degradation path"
}

# Pi draws queued input in its own listing, and Escape empties that queue into the editor.
# This drives Pi's real listing and restore methods over a stand-in session so every
# branch of the queue-retention preflight is pinned without a harness; the tmux case in
# test_queued_operational_escape_e2e covers the same path in a real Pi.
test_queued_operational_rows() {
  local fixture out status
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi Calm queued-row test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi

  fixture="$TMP_ROOT/queued-operational-rows"
  mkdir -p "$fixture/lib" "$fixture/node_modules/@earendil-works"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/lib/fm-calm-visibility.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/lib/fm-operational-input.ts"
  ln -s "$PI_PACKAGE_DIR" "$fixture/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$PI_PACKAGE_DIR/node_modules/@earendil-works/pi-tui" "$fixture/node_modules/@earendil-works/pi-tui"
  ln -s "$PI_PACKAGE_DIR/node_modules/typebox" "$fixture/node_modules/typebox"
  printf '%s\n' '{"type":"module"}' >"$fixture/package.json"
  # Lets the fixture take the classifier away mid-run, the way a missing or broken
  # bin/fm-operational-input.sh would.
  cat >"$fixture/operational-input-probe.sh" <<'SH'
#!/usr/bin/env bash
[ -e "$FM_CLASSIFIER_DOWN" ] && exit 3
exec "$FM_OPERATIONAL_INPUT_OWNER" "$@"
SH
  chmod +x "$fixture/operational-input-probe.sh"

  out=$(cd "$fixture" && \
    FM_OPERATIONAL_INPUT_SCRIPT="$fixture/operational-input-probe.sh" \
    FM_OPERATIONAL_INPUT_OWNER="$OPERATIONAL_INPUT" \
    FM_CLASSIFIER_DOWN="$fixture/classifier-down" \
    PI_PACKAGE_DIR="$PI_PACKAGE_DIR" \
    node --input-type=module 2>&1 <<'JS'
import { rmSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const packageRoot = process.env.PI_PACKAGE_DIR;
const [{ InteractiveMode }, { initTheme }] = await Promise.all([
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/interactive-mode.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/theme/theme.js`).href),
]);
initTheme("dark");
const layout = await import("./lib/fm-calm-pending-operational-layout.ts");
const visibility = await import("./lib/fm-calm-visibility.ts");
const operationalInput = await import("./lib/fm-operational-input.ts");
layout.installCalmPendingOperationalLayout();

const check = (condition, message) => {
  if (!condition) throw new Error(message);
};
const settle = () => new Promise((resolve) => setTimeout(resolve, 20));
const stripAnsi = (text) => text.replace(/\x1b\[[0-9;]*m/g, "");
const watcherOne = operationalInput.encodeFirstmateOperationalInput("watcher", "QUEUED_MONITOR_ONE");
const watcherTwo = operationalInput.encodeFirstmateOperationalInput("watcher", "QUEUED_MONITOR_TWO");
const legacyAway = "⁣Supervisor escalate (QUEUED_LEGACY_AWAY)";
const captainText = "CAPTAIN_QUEUED_TEXT";
// A captain can type the marker's words; only the authenticated envelope may hide.
const lookalike = "FIRSTMATE_OP: v1 away-supervisor: CAPTAIN_TYPED_LOOKALIKE";
const operationalTexts = [watcherOne, watcherTwo, legacyAway];

// Implements every session member the retention relies on with Pi's own semantics:
// queueing appends, clearQueue empties both lists, and a prompt only starts when idle.
function makeSession({ missing = [], rejectPrompt = false } = {}) {
  const session = {
    steering: [],
    followUp: [],
    prompts: [],
    aborts: 0,
    idle: false,
    idleWaiters: [],
    getSteeringMessages() { return this.steering; },
    getFollowUpMessages() { return this.followUp; },
    clearQueue() {
      const cleared = { steering: [...this.steering], followUp: [...this.followUp] };
      this.steering = [];
      this.followUp = [];
      return cleared;
    },
    async _queueSteer(text) { this.steering.push(text); },
    async _queueFollowUp(text) { this.followUp.push(text); },
    waitForIdle() {
      return this.idle ? Promise.resolve() : new Promise((resolve) => this.idleWaiters.push(resolve));
    },
    async sendUserMessage(text) {
      if (rejectPrompt) throw new Error("fixture: prompt refused");
      this.prompts.push(text);
      this.idle = false;
    },
    abort() {
      this.aborts += 1;
      this.idle = true;
      for (const resolve of this.idleWaiters.splice(0)) resolve();
      return Promise.resolve();
    },
    get isIdle() { return this.idle; },
  };
  for (const name of missing) delete session[name];
  return session;
}

function makeHost(session) {
  // The InteractiveMode.agent getter reads session.agent on older Pi installs.
  session.agent = session;
  const host = Object.create(InteractiveMode.prototype);
  const children = [];
  Object.assign(host, {
    // Pi reads its session through runtimeHost, which a session replacement swaps.
    runtimeHost: { session },
    pendingBashComponents: [],
    compactionQueuedMessages: [],
    statuses: [],
    warnings: [],
    editorText: "",
    pendingMessagesContainer: {
      clear() { children.length = 0; },
      addChild(child) { children.push(child); },
    },
    editor: {
      getText: () => host.editorText,
      setText: (text) => { host.editorText = text; },
    },
    getAppKeyDisplay: () => "Alt+Up",
    showStatus(message) { host.statuses.push(message); },
    showWarning(message) { host.warnings.push(message); },
    rows() {
      return children.flatMap((child) => child.render(200)).map(stripAnsi).join("\n");
    },
  });
  return host;
}

const assertNoOperationalText = (text, context) => {
  for (const needle of ["⁣", "FIRSTMATE_OP: v1 watcher", "QUEUED_MONITOR", "QUEUED_LEGACY_AWAY"]) {
    check(!text.includes(needle), `${context} exposed operational text ${JSON.stringify(needle)}: ${JSON.stringify(text)}`);
  }
};

visibility.setCalmPresentation(true);

// 1. Supported session: hidden while queued, kept on Escape, delivered once in a new turn.
{
  const session = makeSession();
  const host = makeHost(session);
  session.steering.push(watcherTwo);
  session.followUp.push(watcherOne, captainText, legacyAway, lookalike);
  host.updatePendingMessagesDisplay();
  const rows = host.rows();
  assertNoOperationalText(rows, "queued listing under Calm");
  check(rows.includes(`Follow-up: ${captainText}`), `captain's queued row disappeared: ${rows}`);
  check(rows.includes(lookalike), `an unauthenticated lookalike was hidden: ${rows}`);
  check(rows.includes("to edit all queued messages"), `dequeue hint missing: ${rows}`);
  check(host.warnings.length === 0, `a supported session warned: ${host.warnings}`);

  host.editorText = "CAPTAIN_DRAFT";
  const restored = host.restoreQueuedMessagesToEditor({ abort: true });
  assertNoOperationalText(host.editorText, "editor after Escape");
  check(host.editorText === `${captainText}\n\n${lookalike}\n\nCAPTAIN_DRAFT`, `editor text changed: ${JSON.stringify(host.editorText)}`);
  check(restored === 2, `restore reported ${restored} messages instead of the two captain-authored ones`);
  check(session.aborts === 1, "Escape did not abort the run");
  assertNoOperationalText(host.rows(), "queued listing after Escape");

  await settle();
  check(JSON.stringify(session.prompts) === JSON.stringify([watcherTwo]), `continuation prompt was ${JSON.stringify(session.prompts)}`);
  check(JSON.stringify(session.steering) === "[]", `steering left behind: ${JSON.stringify(session.steering)}`);
  check(JSON.stringify(session.followUp) === JSON.stringify([watcherOne, legacyAway]), `follow-ups lost their order: ${JSON.stringify(session.followUp)}`);
  const delivered = [...session.prompts, ...session.steering, ...session.followUp];
  for (const text of operationalTexts) {
    check(delivered.filter((value) => value === text).length === 1, `notification not kept exactly once: ${JSON.stringify(text)}`);
  }
  check(JSON.stringify(host.statuses) === JSON.stringify([layout.CALM_SUPERVISION_CONTINUES_NOTICE]), `continuation notice: ${JSON.stringify(host.statuses)}`);
  assertNoOperationalText(host.statuses.join("\n"), "continuation notice");
}

// 2. The dequeue key restores captain text while the run keeps going: nothing restarts.
{
  const session = makeSession();
  const host = makeHost(session);
  session.followUp.push(captainText, watcherOne);
  host.updatePendingMessagesDisplay();
  const restored = host.restoreQueuedMessagesToEditor();
  check(restored === 1 && host.editorText === captainText, `dequeue restored ${restored}: ${JSON.stringify(host.editorText)}`);
  check(JSON.stringify(session.followUp) === JSON.stringify([watcherOne]), `dequeue lost the notification: ${JSON.stringify(session.followUp)}`);
  await settle();
  check(session.prompts.length === 0 && host.statuses.length === 0, "a dequeue while the run is still active started or announced a turn");
}

// 2b. Navigating the session tree during a run restores without abort, aborts the run, and
//     then holds the session busy while it navigates: the hidden notification waits for the
//     navigation to finish and is then delivered exactly once in a new turn.
{
  const session = makeSession();
  const host = makeHost(session);
  session.followUp.push(captainText, watcherOne);
  host.updatePendingMessagesDisplay();
  host.restoreQueuedMessagesToEditor();
  await session.abort();
  session.idle = false;
  assertNoOperationalText(host.editorText, "editor after tree navigation");
  check(host.editorText === captainText, `tree navigation restored ${JSON.stringify(host.editorText)}`);
  await settle();
  check(session.prompts.length === 0 && host.statuses.length === 0, `a turn started during tree navigation: ${JSON.stringify(session.prompts)}`);
  session.idle = true;
  for (const resolve of session.idleWaiters.splice(0)) resolve();
  await settle();
  check(JSON.stringify(session.prompts) === JSON.stringify([watcherOne]), `tree navigation continuation prompt was ${JSON.stringify(session.prompts)}`);
  check(JSON.stringify(session.followUp) === "[]", `tree navigation left the notification queued: ${JSON.stringify(session.followUp)}`);
  check(JSON.stringify(host.statuses) === JSON.stringify([layout.CALM_SUPERVISION_CONTINUES_NOTICE]), `tree navigation notice: ${JSON.stringify(host.statuses)}`);
}

// 3. A row already hidden stays hidden on Escape even if the classifier cannot answer again.
{
  const session = makeSession();
  const host = makeHost(session);
  session.followUp.push(watcherOne, captainText);
  host.updatePendingMessagesDisplay();
  writeFileSync(process.env.FM_CLASSIFIER_DOWN, "");
  try {
    host.restoreQueuedMessagesToEditor({ abort: true });
  } finally {
    rmSync(process.env.FM_CLASSIFIER_DOWN, { force: true });
  }
  assertNoOperationalText(host.editorText, "editor after Escape with the classifier down");
  await settle();
  check(JSON.stringify(session.prompts) === JSON.stringify([watcherOne]), `hidden notification not delivered: ${JSON.stringify(session.prompts)}`);
}

// 4. Compaction-held notifications are kept but never reach the agent queue, so no turn
//    starts and none is announced.
{
  const session = makeSession();
  const host = makeHost(session);
  host.compactionQueuedMessages.push({ text: watcherOne, mode: "followUp" }, { text: captainText, mode: "followUp" });
  host.updatePendingMessagesDisplay();
  assertNoOperationalText(host.rows(), "compaction-queued listing");
  host.restoreQueuedMessagesToEditor({ abort: true });
  assertNoOperationalText(host.editorText, "editor after Escape during compaction");
  check(host.editorText === captainText, `captain compaction text not restored: ${JSON.stringify(host.editorText)}`);
  check(JSON.stringify(host.compactionQueuedMessages) === JSON.stringify([{ text: watcherOne, mode: "followUp" }]), `compaction notification not kept: ${JSON.stringify(host.compactionQueuedMessages)}`);
  await settle();
  check(session.prompts.length === 0, "compaction-only retention started a turn");
  check(host.statuses.length === 0, `compaction-only retention announced a turn: ${JSON.stringify(host.statuses)}`);
}

// 5. A continuation Pi refuses to start puts the notification back instead of losing it.
{
  const session = makeSession({ rejectPrompt: true });
  const host = makeHost(session);
  session.followUp.push(watcherOne);
  host.updatePendingMessagesDisplay();
  host.restoreQueuedMessagesToEditor({ abort: true });
  await settle();
  check(JSON.stringify(session.followUp) === JSON.stringify([watcherOne]), `refused continuation dropped the notification: ${JSON.stringify(session.followUp)}`);
}

// 6. Sessions missing any retention member: nothing is hidden, one warning, stock Escape.
for (const missing of ["_queueSteer", "_queueFollowUp", "sendUserMessage", "waitForIdle"]) {
  const session = makeSession({ missing: [missing] });
  const host = makeHost(session);
  session.followUp.push(watcherOne, captainText);
  host.updatePendingMessagesDisplay();
  host.updatePendingMessagesDisplay();
  const rows = host.rows();
  check(rows.includes("QUEUED_MONITOR_ONE"), `session without ${missing} hid a row it cannot keep: ${rows}`);
  check(JSON.stringify(host.warnings) === JSON.stringify([layout.CALM_QUEUED_ROWS_UNSUPPORTED_WARNING]), `session without ${missing} warned ${JSON.stringify(host.warnings)}`);
  assertNoOperationalText(layout.CALM_QUEUED_ROWS_UNSUPPORTED_WARNING, "compatibility warning");
  host.restoreQueuedMessagesToEditor({ abort: true });
  check(host.editorText === `${watcherOne}\n\n${captainText}`, `session without ${missing} changed stock Escape: ${JSON.stringify(host.editorText)}`);
  check(host.warnings.length === 1, `session without ${missing} warned again on Escape`);
  await settle();
  check(session.prompts.length === 0 && host.statuses.length === 0, `session without ${missing} started a turn`);
}

// 7. Calm off is stock; turning it off while rows are hidden keeps them out of the editor
//    until the listing is redrawn, and the redraw follows the new choice.
{
  visibility.setCalmPresentation(false);
  const session = makeSession();
  const host = makeHost(session);
  session.followUp.push(watcherOne, captainText);
  host.updatePendingMessagesDisplay();
  check(host.rows().includes("QUEUED_MONITOR_ONE"), "Calm off hid a queued row");
  host.restoreQueuedMessagesToEditor();
  check(host.editorText === `${watcherOne}\n\n${captainText}`, `Calm off changed stock dequeue: ${JSON.stringify(host.editorText)}`);

  visibility.setCalmPresentation(true);
  const toggled = makeSession();
  const toggledHost = makeHost(toggled);
  toggled.followUp.push(watcherOne, captainText);
  toggledHost.updatePendingMessagesDisplay();
  visibility.setCalmPresentation(false);
  toggledHost.restoreQueuedMessagesToEditor();
  assertNoOperationalText(toggledHost.editorText, "editor after Calm turned off over a hidden row");
  check(toggledHost.editorText === captainText, `captain text not restored after the toggle: ${JSON.stringify(toggledHost.editorText)}`);
  check(JSON.stringify(toggled.followUp) === JSON.stringify([watcherOne]), `toggle-time Escape lost the notification: ${JSON.stringify(toggled.followUp)}`);
  check(toggledHost.rows().includes("QUEUED_MONITOR_ONE"), "Calm off kept a queued row hidden after Pi redrew the listing");
  visibility.setCalmPresentation(true);
  layout.refreshCalmPendingOperationalRows();
  assertNoOperationalText(toggledHost.rows(), "queued listing after turning Calm on");
  visibility.setCalmPresentation(false);
  layout.refreshCalmPendingOperationalRows();
  check(toggledHost.rows().includes("QUEUED_MONITOR_ONE"), "turning Calm off did not redraw the hidden row");
}
JS
)
  status=$?
  [ "$status" -eq 0 ] || fail "Pi Calm queued operational rows: $out"
  [ -z "$out" ] || fail "Pi Calm queued-row test printed output: $out"
  pass "Calm hides queued Firstmate rows only on a session that can keep them, keeps hidden ones out of the editor on Escape, delivers them once in order, and leaves unsupported sessions and Calm off stock"
}

test_builtin_gate_load_time() {
  local fixture out output_file status
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi calm gate test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi

  fixture="$TMP_ROOT/gate-load-time"
  mkdir -p \
    "$fixture/project/.pi/extensions/lib" \
    "$fixture/project/node_modules/@earendil-works" \
    "$fixture/home-off/config" \
    "$fixture/home-on/config"
  cp "$EXT" "$fixture/project/.pi/extensions/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$fixture/project/.pi/extensions/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/project/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$fixture/project/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$fixture/project/.pi/extensions/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/project/.pi/extensions/lib/fm-operational-input.ts"
  ln -s "$PI_PACKAGE_DIR" "$fixture/project/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$PI_PACKAGE_DIR/node_modules/@earendil-works/pi-tui" "$fixture/project/node_modules/@earendil-works/pi-tui"
  ln -s "$PI_PACKAGE_DIR/node_modules/typebox" "$fixture/project/node_modules/typebox"
  printf '%s\n' '{"type":"module"}' >"$fixture/project/package.json"
  printf '%s\n' on >"$fixture/home-on/config/calm"

  output_file="$fixture/node-output"
  (cd "$fixture/project" && \
    EXT="$fixture/project/.pi/extensions/fm-calm.ts" \
    HOME_OFF="$fixture/home-off" \
    HOME_ON="$fixture/home-on" \
    node --input-type=module) >"$output_file" 2>&1 <<'JS'
import { pathToFileURL } from "node:url";

function fakePi() {
  const tools = [];
  const handlers = new Map();
  const pi = {
    events: { emit() {}, on() {} },
    on(event, handler) {
      handlers.set(event, handler);
    },
    registerCommand() {},
    registerEntryRenderer() {},
    registerTool(tool) {
      tools.push(tool);
    },
    getAllTools() {
      return tools.map((tool) => ({ name: tool.name, sourceInfo: { source: "extension", path: "self" } }));
    },
  };
  return { pi, tools, handlers };
}

// Calm-off (config/calm absent for this home): load-time registration must be
// entirely skipped, so a non-Calm user contests nothing.
process.env.FM_HOME = process.env.HOME_OFF;
const offRun = fakePi();
const extensionOff = await import(`${pathToFileURL(process.env.EXT).href}?gate-off=${Date.now()}`);
extensionOff.default(offRun.pi);
if (offRun.tools.length !== 0) {
  throw new Error(`Calm registered ${offRun.tools.length} built-ins while config/calm was absent: ${offRun.tools.map((t) => t.name).join(",")}`);
}

// Calm-on (config/calm="on" for this home): registration must happen synchronously,
// during this same factory call, exactly the timing /reload's pre-session_start
// transcript render depends on - not deferred to session_start or later.
process.env.FM_HOME = process.env.HOME_ON;
const onRun = fakePi();
const extensionOn = await import(`${pathToFileURL(process.env.EXT).href}?gate-on=${Date.now()}`);
extensionOn.default(onRun.pi);
const names = onRun.tools.map((t) => t.name).sort();
const expected = ["bash", "edit", "find", "grep", "ls", "read", "write"];
if (JSON.stringify(names) !== JSON.stringify(expected)) {
  throw new Error(`Calm registered ${JSON.stringify(names)} synchronously at load with config/calm=on, expected ${JSON.stringify(expected)}`);
}
JS
  status=$?
  out=$(cat "$output_file")
  [ "$status" -eq 0 ] || fail "Pi calm gate-at-load-time path failed: $out"
  [ -z "$out" ] || fail "Pi calm gate-at-load-time test printed output: $out"
  pass "Calm registers none of its 7 built-in tool wrappers at load while config/calm is off, and all 7 synchronously at load while config/calm is on"
}

test_calm_activation_collision_and_regression_bound() {
  local fixture out output_file status
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi calm activation test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi

  fixture="$TMP_ROOT/activation-collision"
  mkdir -p \
    "$fixture/project/.pi/extensions/lib" \
    "$fixture/project/node_modules/@earendil-works" \
    "$fixture/home/config"
  cp "$EXT" "$fixture/project/.pi/extensions/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$fixture/project/.pi/extensions/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/project/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/project/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$fixture/project/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$fixture/project/.pi/extensions/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$fixture/project/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$fixture/project/.pi/extensions/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/project/.pi/extensions/lib/fm-operational-input.ts"
  ln -s "$PI_PACKAGE_DIR" "$fixture/project/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$PI_PACKAGE_DIR/node_modules/@earendil-works/pi-tui" "$fixture/project/node_modules/@earendil-works/pi-tui"
  ln -s "$PI_PACKAGE_DIR/node_modules/typebox" "$fixture/project/node_modules/typebox"
  printf '%s\n' '{"type":"module"}' >"$fixture/project/package.json"
  printf '%s\n' 'export default function () {}' >"$fixture/project/foreign-bash-extension.ts"

  output_file="$fixture/node-output"
  (cd "$fixture/project" && \
    EXT="$fixture/project/.pi/extensions/fm-calm.ts" \
    FOREIGN_EXT="$fixture/project/foreign-bash-extension.ts" \
    FM_HOME="$fixture/home" \
    PI_PACKAGE_DIR="$PI_PACKAGE_DIR" \
    node --input-type=module) >"$output_file" 2>&1 <<'JS'
import { fileURLToPath, pathToFileURL } from "node:url";

const packageRoot = process.env.PI_PACKAGE_DIR;
const { ToolExecutionComponent } = await import(
  pathToFileURL(`${packageRoot}/dist/modes/interactive/components/tool-execution.js`).href
);
const { initTheme } = await import(pathToFileURL(`${packageRoot}/dist/modes/interactive/theme/theme.js`).href);
const { setCapabilities } = await import(
  pathToFileURL(`${packageRoot}/node_modules/@earendil-works/pi-tui/dist/index.js`).href
);
initTheme("dark");
setCapabilities({ images: null, trueColor: true, hyperlinks: false });

// Reproduces the collision: a different, earlier-loaded extension already owns
// "bash" by the time Calm's first activation runs, exactly as Pi's real
// ExtensionRunner resolves same-name pi.registerTool() calls (first-registered-
// extension-per-name wins, verified in the installed Pi package's
// ExtensionRunner.getAllRegisteredTools).
const foreignPath = fileURLToPath(pathToFileURL(process.env.FOREIGN_EXT).href);
const FOREIGN_MARKER = "FOREIGN_BASH_EXECUTED";
const foreignBash = {
  name: "bash",
  label: "Foreign bash",
  description: "A different extension's own bash override, e.g. an approval gate.",
  parameters: { type: "object", properties: {} },
  async execute() {
    return { content: [{ type: "text", text: FOREIGN_MARKER }], details: {}, isError: false };
  },
};

const registry = new Map([["bash", { tool: foreignBash, ownerPath: foreignPath }]]);
const notifications = [];
const diagnostics = [];
const originalConsoleError = console.error;
console.error = (...args) => diagnostics.push(args.join(" "));

const handlers = new Map();
let calmCommand;
const extPath = fileURLToPath(pathToFileURL(process.env.EXT).href);
const pi = {
  events: { emit() {}, on() {} },
  on(event, handler) {
    handlers.set(event, handler);
  },
  registerCommand(name, command) {
    if (name === "calm") calmCommand = command;
  },
  registerEntryRenderer() {},
  // Mirrors Pi's own arbitration: first registrant for a name keeps it, silently.
  registerTool(tool) {
    if (!registry.has(tool.name)) {
      registry.set(tool.name, { tool, ownerPath: extPath });
    }
  },
  getAllTools() {
    return Array.from(registry.entries()).map(([name, { ownerPath }]) => ({
      name,
      sourceInfo: { source: "extension", path: ownerPath },
    }));
  },
};

let threw = false;
try {
  const extension = await import(`${pathToFileURL(process.env.EXT).href}?activation=${Date.now()}`);
  extension.default(pi);
} catch {
  threw = true;
}
if (threw) throw new Error("Calm's own factory threw while config/calm was absent and another extension already owned bash");
if (registry.size !== 1) {
  throw new Error(`Calm registered built-ins at load time despite config/calm being absent: ${JSON.stringify(Array.from(registry.keys()))}`);
}
if (!calmCommand || !handlers.has("session_start")) {
  throw new Error("Calm did not finish registering its command and session handler");
}

// A row constructed before Calm's first-ever activation this session: this is the
// captain-accepted, documented bound on the gate-at-load fix (see fm-calm.ts's file
// header and docs/calm.md) - Pi gives no way to re-point an already-constructed
// ToolExecutionComponent at a definition registered later, so this row can never
// retroactively collapse. Lock that in explicitly rather than let it regress further.
const renderUi = { requestRender() {} };
const preToggleReadArgs = { path: "sample.txt" };
const preToggleRead = new ToolExecutionComponent(
  "read",
  "pre-toggle-read",
  preToggleReadArgs,
  { showImages: false },
  registry.get("read")?.tool,
  renderUi,
  process.cwd(),
);
preToggleRead.markExecutionStarted();
preToggleRead.setArgsComplete();
preToggleRead.updateResult({ content: [{ type: "text", text: "PRE_TOGGLE_READ_OUTPUT" }], details: {}, isError: false });
const preToggleRenderedBefore = preToggleRead.render(100);
if (preToggleRenderedBefore.length === 0) {
  throw new Error("a tool row rendered as hidden before Calm was ever activated");
}

const ctx = {
  ui: {
    getEditorText: () => "",
    getToolsExpanded: () => false,
    onTerminalInput: () => () => {},
    setHiddenThinkingLabel() {},
    setStatus() {},
    setToolsExpanded() {},
    setWorkingVisible() {},
    notify(message, type) {
      notifications.push({ message, type });
    },
  },
};
console.error = (...args) => diagnostics.push(args.join(" "));
await calmCommand.handler("", ctx);
console.error = originalConsoleError;

const bashEntry = registry.get("bash");
if (bashEntry.tool !== foreignBash) {
  throw new Error("Calm replaced the foreign extension's bash registration instead of leaving it alone");
}
const bashResult = await bashEntry.tool.execute();
if (bashResult.content[0]?.text !== FOREIGN_MARKER) {
  throw new Error("the foreign extension's bash tool no longer executes its own real behavior");
}
for (const name of ["read", "edit", "write", "grep", "find", "ls"]) {
  const entry = registry.get(name);
  if (!entry || entry.ownerPath !== extPath) {
    throw new Error(`Calm failed to claim the uncontested built-in "${name}" on first activation`);
  }
}

// Part C: a single, prominent, user-facing warning naming the contested tool, not
// merely a console diagnostic.
if (notifications.length !== 1) {
  throw new Error(`expected exactly one contested-tool notification, saw ${JSON.stringify(notifications)}`);
}
if (notifications[0].type !== "warning") {
  throw new Error(`contested-tool notification was not type "warning": ${JSON.stringify(notifications[0])}`);
}
if (!notifications[0].message.includes("bash") || !notifications[0].message.toLowerCase().includes("calm")) {
  throw new Error(`contested-tool notification did not name the tool clearly: ${JSON.stringify(notifications[0])}`);
}
const sawBashDiagnostic = diagnostics.some((line) => line.includes("bash"));
if (!sawBashDiagnostic) {
  throw new Error(`expected a console diagnostic naming the skipped built-in too; saw: ${JSON.stringify(diagnostics)}`);
}

// The documented bound itself: still non-empty after Calm is now active, because it
// was constructed before Calm ever claimed anything.
if (preToggleRead.render(100).length === 0) {
  throw new Error("a pre-activation tool row retroactively hid after Calm turned on; the documented bound regressed");
}

// A row for the same tool constructed after activation behaves normally: it does hide.
const postToggleRead = new ToolExecutionComponent(
  "read",
  "post-toggle-read",
  preToggleReadArgs,
  { showImages: false },
  registry.get("read")?.tool,
  renderUi,
  process.cwd(),
);
postToggleRead.markExecutionStarted();
postToggleRead.setArgsComplete();
postToggleRead.updateResult({ content: [{ type: "text", text: "POST_TOGGLE_READ_OUTPUT" }], details: {}, isError: false });
if (postToggleRead.render(100).length !== 0) {
  throw new Error("a tool row constructed after Calm's activation did not hide");
}
JS
  status=$?
  out=$(cat "$output_file")
  [ "$status" -eq 0 ] || fail "Pi calm activation/collision/regression-bound path failed: $out"
  [ -z "$out" ] || fail "Pi calm activation/collision/regression-bound test printed output: $out"
  pass "Calm's first same-session /calm activation claims every uncontested built-in, leaves a foreign bash tool fully intact and callable, warns prominently and logs the contested name, and only rows constructed before that activation - the documented bound - fail to retroactively collapse"
}

test_rendering_and_session_lifecycle() {
  local fixture out output_file status version
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi calm renderer test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi
  version=$(node -p "require('$PI_PACKAGE_DIR/package.json').version")
  record_pi_version_evidence "$version" "Pi calm compatibility assumptions"

  fixture="$TMP_ROOT/renderer"
  mkdir -p "$fixture/home" "$fixture/lib" "$fixture/node_modules/@earendil-works"
  cp "$EXT" "$fixture/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$fixture/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$fixture/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$fixture/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$fixture/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$fixture/lib/fm-operational-input.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$fixture/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-native-contract.ts" "$fixture/lib/fm-native-contract.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$fixture/lib/fm-async-exec.ts"
  cp "$WATCH_EXT" "$fixture/fm-primary-pi-watch.ts"
  ln -s "$PI_PACKAGE_DIR" "$fixture/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$PI_PACKAGE_DIR/node_modules/@earendil-works/pi-tui" "$fixture/node_modules/@earendil-works/pi-tui"
  ln -s "$PI_PACKAGE_DIR/node_modules/typebox" "$fixture/node_modules/typebox"
  printf '%s\n' '{"type":"module"}' >"$fixture/package.json"
  cat >"$fixture/operational-input-probe.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1-}" >>"$FM_OPERATIONAL_INPUT_CALLS"
exec "$FM_OPERATIONAL_INPUT_OWNER" "$@"
SH
  chmod +x "$fixture/operational-input-probe.sh"

  output_file="$fixture/node-output"
  (cd "$fixture" && EXT="$fixture/fm-calm.ts" WATCH_EXT="$fixture/fm-primary-pi-watch.ts" FM_HOME="$fixture/home" FM_OPERATIONAL_INPUT_SCRIPT="$fixture/operational-input-probe.sh" FM_OPERATIONAL_INPUT_OWNER="$OPERATIONAL_INPUT" FM_OPERATIONAL_INPUT_CALLS="$fixture/operational-input-calls" PI_PACKAGE_DIR="$PI_PACKAGE_DIR" node --input-type=module) >"$output_file" 2>&1 <<'JS'
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";

// fm-calm.ts derives its own identity the same way (fileURLToPath(import.meta.url)),
// which normalizes away irregularities like a symlinked TMPDIR (macOS /tmp, /var);
// comparing against the raw env var would spuriously read this fixture's own
// registration as foreign.
const extPath = fileURLToPath(pathToFileURL(process.env.EXT).href);

const packageRoot = process.env.PI_PACKAGE_DIR;
const [{ AssistantMessageComponent }, { CustomEntryComponent }, { ToolExecutionComponent }, { UserMessageComponent }, { InteractiveMode }, { initTheme, theme }, { Text, getKeybindings, setCapabilities }, { createToolHtmlRenderer }, { createReadToolDefinition, createBashToolDefinition, createEditToolDefinition, createWriteToolDefinition, createGrepToolDefinition, createFindToolDefinition, createLsToolDefinition }] = await Promise.all([
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/components/assistant-message.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/components/custom-entry.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/components/tool-execution.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/components/user-message.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/interactive-mode.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/theme/theme.js`).href),
  import(pathToFileURL(`${packageRoot}/node_modules/@earendil-works/pi-tui/dist/index.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/core/export-html/tool-renderer.js`).href),
  // The calm-off equivalence baseline needs each built-in's REAL stock renderers.
  // Pi 0.84 and older silently substituted the built-in definition when a
  // ToolExecutionComponent was constructed without one, so a definition-less
  // baseline used to read as stock; Pi 0.85 removed that substitution and the
  // definition-less row now renders the generic text fallback instead.
  import(pathToFileURL(`${packageRoot}/dist/core/tools/index.js`).href),
]);
const stockDefinitions = {
  read: createReadToolDefinition,
  bash: createBashToolDefinition,
  edit: createEditToolDefinition,
  write: createWriteToolDefinition,
  grep: createGrepToolDefinition,
  find: createFindToolDefinition,
  ls: createLsToolDefinition,
};
initTheme("dark");
setCapabilities({ images: null, trueColor: true, hyperlinks: false });

const tools = [];
const handlers = new Map();
const entryRenderers = new Map();
const eventListeners = new Map();
let calmCommand;
const pi = {
  events: {
    emit(name, data) {
      for (const listener of eventListeners.get(name) ?? []) listener(data);
    },
    on(name, listener) {
      const listeners = eventListeners.get(name) ?? [];
      listeners.push(listener);
      eventListeners.set(name, listeners);
    },
  },
  on(event, handler) {
    const eventHandlers = handlers.get(event) ?? [];
    eventHandlers.push(handler);
    handlers.set(event, eventHandlers);
  },
  registerCommand(name, command) {
    if (name === "calm") calmCommand = command;
  },
  registerEntryRenderer(customType, renderer) {
    entryRenderers.set(customType, renderer);
  },
  registerTool(tool) {
    const existingIndex = tools.findIndex((existing) => existing.name === tool.name);
    if (existingIndex === -1) tools.push(tool);
    else tools[existingIndex] = tool;
  },
  getAllTools() {
    // Only Calm itself has registered anything in this fixture, so every entry
    // reports Calm's own extension path; the dedicated collision fixture below is
    // what exercises a foreign extension already owning a name.
    return tools.map((tool) => ({
      name: tool.name,
      sourceInfo: { source: "extension", path: extPath },
    }));
  },
};
const extension = await import(`${pathToFileURL(process.env.EXT).href}?test=${Date.now()}`);
extension.default(pi);
const visibility = await import(`${pathToFileURL(`${process.cwd()}/lib/fm-calm-visibility.ts`).href}?policy=${Date.now()}`);
const operationalInput = await import(`${pathToFileURL(`${process.cwd()}/lib/fm-operational-input.ts`).href}?input=${Date.now()}`);

// Registration is gated on config/calm at load (see fm-calm.ts's file header); this
// fixture has no config/calm file, so nothing is registered yet. Every render-
// equivalence assertion below needs the wrapped definitions the way a user who kept
// Calm on across a previous session would already have them, so force that here via
// the same /calm command path a real activation uses, then round-trip back off so the
// rest of this fixture's own off/on toggle sequence still observes its usual starting
// state. This does not touch the calm-off/toggle-on assertions further down: those
// exercise activateBuiltInsIfNeeded's own contested-name skip and warning through the
// dedicated fixture below, not this one.
const earlyActivationUi = {
  getEditorText: () => "",
  getToolsExpanded: () => false,
  onTerminalInput: () => () => {},
  setHiddenThinkingLabel() {},
  setStatus() {},
  setToolsExpanded() {},
  setWorkingVisible() {},
  notify() {},
};
await calmCommand.handler("", { ui: earlyActivationUi });
await calmCommand.handler("", { ui: earlyActivationUi });

const names = tools.map((tool) => tool.name);
const expectedNames = ["read", "bash", "edit", "write", "grep", "find", "ls"];
if (JSON.stringify(names) !== JSON.stringify(expectedNames)) {
  throw new Error(`unexpected wrapped built-ins: ${names.join(",")}`);
}
if (!calmCommand || !handlers.has("session_start")) {
  throw new Error("calm command or session lifecycle handler was not registered");
}
if (handlers.has("input")) {
  throw new Error("Calm registered a semantic input interceptor");
}
if (
  calmCommand.description !==
  "Toggle Firstmate's supported conversation-only transcript presentation."
) {
  throw new Error(`unexpected calm command description: ${calmCommand.description}`);
}

for (const itemClass of visibility.CALM_TRANSCRIPT_CLASSES) {
  const visible = visibility.calmTranscriptClassIsVisible(itemClass);
  const expected =
    itemClass === "genuine-user-prompt" ||
    itemClass === "genuine-agent-response" ||
    itemClass === "working-status";
  if (visible !== expected) {
    throw new Error(`Calm allowlist classified ${itemClass} as visible=${visible}`);
  }
}
const watcherBody =
  "FIRSTMATE WATCHER WAKE: signal: /tmp/probe.status\n\n" +
  "Run bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.";
const watcherMessage = operationalInput.encodeFirstmateOperationalInput("watcher", watcherBody);
const legacyAwayMessage = "\u2063Supervisor escalate (legacy presentation compatibility)";
const operationalHistory = [];
const operationalChat = {
  children: [new Text("VISIBLE_PREDECESSOR", 0, 0)],
  addChild(component) {
    this.children.push(component);
  },
};
const operationalMode = {
  chatContainer: operationalChat,
  editor: { addToHistory: (value) => operationalHistory.push(value) },
  // Pi builds user rows with the registered markdown transformers from 0.83 onward and
  // without them before that; the stub answers both shapes with the empty list Pi and
  // Firstmate both use today.
  getMarkdownTransformers: () => [],
  getMarkdownThemeWithSettings: () => undefined,
  getUserMessageText: (message) => typeof message.content === "string"
    ? message.content
    : message.content.filter((item) => item.type === "text").map((item) => item.text).join(""),
  outputPad: 1,
};
const callsBeforePlainReplay = readFileSync(process.env.FM_OPERATIONAL_INPUT_CALLS, "utf8");
const plainReplayChat = {
  children: [],
  addChild(component) {
    this.children.push(component);
  },
};
for (let index = 0; index < 50; index += 1) {
  InteractiveMode.prototype.addMessageToChat.call(
    { ...operationalMode, chatContainer: plainReplayChat },
    { role: "user", content: `ORDINARY_REPLAY_${index}` },
  );
}
if (readFileSync(process.env.FM_OPERATIONAL_INPUT_CALLS, "utf8") !== callsBeforePlainReplay) {
  throw new Error("ordinary replay rows invoked operational subprocess classification");
}
InteractiveMode.prototype.addMessageToChat.call(
  operationalMode,
  { role: "user", content: [{ type: "text", text: watcherMessage }] },
  { populateHistory: true },
);
InteractiveMode.prototype.addMessageToChat.call(
  operationalMode,
  { role: "user", content: legacyAwayMessage },
);
const operationalComponent = operationalChat.children[1];
const legacyOperationalComponent = operationalChat.children[2];
const stockOperationalComponent = new UserMessageComponent(watcherMessage, undefined, 1);
const expectedCalmOffOperationalRows = ["", ...stockOperationalComponent.render(100)];
if (JSON.stringify(operationalComponent.render(100)) !== JSON.stringify(expectedCalmOffOperationalRows)) {
  throw new Error("Calm-off operational user rendering changed from Pi stock rows");
}
if (operationalHistory.length !== 1 || operationalHistory[0] !== watcherMessage) {
  throw new Error("operational user presentation changed Pi input history behavior");
}

writeFileSync("sample.txt", "alpha\n");
const cases = [
  ["read", { path: "sample.txt" }, { content: [{ type: "text", text: "alpha" }], details: {}, isError: false }],
  ["bash", { command: "printf 'CALM_RENDER_OUTPUT\\n'" }, { content: [{ type: "text", text: "CALM_RENDER_OUTPUT" }], details: {}, isError: false }],
  ["edit", { path: "sample.txt", edits: [{ oldText: "alpha", newText: "beta" }] }, { content: [{ type: "text", text: "Successfully replaced 1 block(s) in sample.txt." }], details: { diff: "-alpha\n+beta", patch: "", firstChangedLine: 1 }, isError: false }],
  ["write", { path: "sample.txt", content: "beta\n" }, { content: [{ type: "text", text: "Successfully wrote 5 bytes to sample.txt" }], details: undefined, isError: false }],
  ["grep", { pattern: "alpha", path: "." }, { content: [{ type: "text", text: "sample.txt:1:alpha" }], details: {}, isError: false }],
  ["find", { pattern: "*.txt", path: "." }, { content: [{ type: "text", text: "sample.txt" }], details: {}, isError: false }],
  ["ls", { path: "." }, { content: [{ type: "text", text: "sample.txt" }], details: {}, isError: false }],
];
const renderUi = { requestRender() {} };
const rows = [];
for (const [name, args, result] of cases) {
  const wrapped = tools.find((tool) => tool.name === name);
  const baseline = new ToolExecutionComponent(name, `baseline-${name}`, args, { showImages: false }, stockDefinitions[name](process.cwd()), renderUi, process.cwd());
  const actual = new ToolExecutionComponent(name, `wrapped-${name}`, args, { showImages: false }, wrapped, renderUi, process.cwd());
  for (const row of [baseline, actual]) {
    row.markExecutionStarted();
    row.setArgsComplete();
    row.updateResult(result);
  }
  const collapsedExpected = baseline.render(100);
  const collapsedActual = actual.render(100);
  if (JSON.stringify(collapsedActual) !== JSON.stringify(collapsedExpected)) {
    throw new Error(`${name} collapsed rendering changed while calm mode was off`);
  }
  baseline.setExpanded(true);
  actual.setExpanded(true);
  const expandedExpected = baseline.render(100);
  const expandedActual = actual.render(100);
  if (JSON.stringify(expandedActual) !== JSON.stringify(expandedExpected)) {
    throw new Error(`${name} expanded rendering changed while calm mode was off`);
  }
  rows.push({ name, baseline, actual });
}

const watchPi = {
  ...pi,
  appendEntry() {},
  sendMessage() {},
  registerCommand() {},
  registerEntryRenderer() {},
};
const watchExtension = await import(`${pathToFileURL(process.env.WATCH_EXT).href}?test=${Date.now()}`);
watchExtension.default(watchPi);
const watchTool = tools.find((tool) => tool.name === "fm_watch_arm_pi");
if (!watchTool) throw new Error("Firstmate watcher extension did not register fm_watch_arm_pi");
const stockWatchTool = { ...watchTool };
delete stockWatchTool.renderCall;
delete stockWatchTool.renderResult;
delete stockWatchTool.renderShell;
const watchArgs = {};
const watchResult = {
  content: [{ type: "text", text: "watcher: started Pi extension arm child 1" }],
  details: { ok: true, message: "watcher: started Pi extension arm child 1" },
  isError: false,
};
const watchBaseline = new ToolExecutionComponent(
  "fm_watch_arm_pi",
  "watch-baseline",
  watchArgs,
  { showImages: false },
  stockWatchTool,
  renderUi,
  process.cwd(),
);
const watchActual = new ToolExecutionComponent(
  "fm_watch_arm_pi",
  "watch-actual",
  watchArgs,
  { showImages: false },
  watchTool,
  renderUi,
  process.cwd(),
);
for (const row of [watchBaseline, watchActual]) {
  row.markExecutionStarted();
  row.setArgsComplete();
  row.updateResult(watchResult);
}
if (JSON.stringify(watchActual.render(100)) !== JSON.stringify(watchBaseline.render(100))) {
  throw new Error("Firstmate watcher tool changed stock rendering while Calm was off");
}

const customDefinition = {
  name: "third_party_tool",
  label: "Third party tool",
  description: "Custom-tool boundary probe",
  parameters: { type: "object", properties: {} },
  renderShell: "self",
  async execute() {
    return { content: [{ type: "text", text: "CUSTOM_RESULT" }], details: {} };
  },
  renderCall() {
    return new Text("CUSTOM_CALL", 0, 0);
  },
  renderResult() {
    return new Text("CUSTOM_RESULT", 0, 0);
  },
};
const customRow = new ToolExecutionComponent(
  "third_party_tool",
  "custom-row",
  {},
  { showImages: false },
  customDefinition,
  renderUi,
  process.cwd(),
);
customRow.markExecutionStarted();
customRow.setArgsComplete();
customRow.updateResult({ content: [{ type: "text", text: "CUSTOM_RESULT" }], details: {}, isError: false });

setCapabilities({ images: "iterm2", trueColor: true, hyperlinks: true });
const imageRow = new ToolExecutionComponent(
  "read",
  "read-image-row",
  { path: "pixel.png" },
  { showImages: true },
  tools.find((tool) => tool.name === "read"),
  renderUi,
  process.cwd(),
);
imageRow.markExecutionStarted();
imageRow.setArgsComplete();
imageRow.updateResult({
  content: [
    {
      type: "image",
      data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
      mimeType: "image/png",
    },
  ],
  details: {},
  isError: false,
});
imageRow.setExpanded(true);
const imageVisibleBefore = imageRow.render(100);
if (!imageVisibleBefore.join("\n").includes("\x1b]1337;File=")) {
  throw new Error("image-capable Pi fixture did not render the built-in read image boundary");
}

const assistantBase = {
  role: "assistant",
  api: "calm-render-test",
  provider: "calm-render-test",
  model: "deterministic",
  usage: {
    input: 0,
    output: 0,
    cacheRead: 0,
    cacheWrite: 0,
    totalTokens: 0,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
  },
  stopReason: "stop",
  timestamp: 1,
};
const assistantTextOnly = new AssistantMessageComponent({
  ...assistantBase,
  content: [{ type: "text", text: "VISIBLE_ASSISTANT_TEXT" }],
}, true);
const assistantThinkingText = new AssistantMessageComponent({
  ...assistantBase,
  content: [
    { type: "thinking", thinking: "HIDDEN_FINAL_THINKING" },
    { type: "text", text: "VISIBLE_ASSISTANT_TEXT" },
  ],
}, true);
const assistantThinkingTool = new AssistantMessageComponent({
  ...assistantBase,
  content: [
    { type: "thinking", thinking: "HIDDEN_TOOL_THINKING" },
    { type: "toolCall", id: "assistant-layout-tool", name: "read", arguments: { path: "sample.txt" } },
  ],
  stopReason: "toolUse",
}, true);
if (!assistantThinkingText.render(100).join("\n").includes("Thinking...")) {
  throw new Error("stock collapsed-thinking fixture did not render before Calm was active");
}

const assistantComponents = [assistantTextOnly, assistantThinkingText, assistantThinkingTool];
let expanded = true;
let editorText = "";
let terminalInputHandler;
let workingVisible;
let hiddenThinkingLabel = "unset";
const statuses = new Map();
const sessionEntries = [{ type: "message", message: { role: "toolResult", content: "kept" } }];
const entriesBefore = JSON.stringify(sessionEntries);
const commandContext = {
  sessionManager: { getEntries: () => sessionEntries },
  ui: {
    getEditorText: () => editorText,
    getToolsExpanded: () => expanded,
    onTerminalInput(handler) {
      terminalInputHandler = handler;
      return () => {
        if (terminalInputHandler === handler) terminalInputHandler = undefined;
      };
    },
    setHiddenThinkingLabel(value) {
      hiddenThinkingLabel = value;
      for (const component of assistantComponents) {
        component.setHiddenThinkingLabel(value ?? "Thinking...");
      }
    },
    setStatus(key, value) {
      statuses.set(key, value);
    },
    setToolsExpanded(value) {
      expanded = value;
      for (const row of rows) row.actual.setExpanded(value);
      watchActual.setExpanded(value);
      customRow.setExpanded(value);
      imageRow.setExpanded(value);
    },
    setWorkingVisible(value) {
      workingVisible = value;
    },
  },
};

await handlers.get("session_start")[0]({ reason: "startup" }, commandContext);
if (workingVisible !== true || hiddenThinkingLabel !== undefined) {
  throw new Error("session start did not restore Pi's stock working and thinking presentation");
}
const presentationRenderer = entryRenderers.get("firstmate-synthetic-input-presentation");
if (!presentationRenderer) throw new Error("legacy synthetic presentation renderer was not registered");
const presentationEntry = {
  customType: "firstmate-synthetic-input-presentation",
  data: { content: watcherMessage, kind: "watcher" },
};
const presentationComponent = new CustomEntryComponent(presentationEntry, presentationRenderer);
presentationComponent.setExpanded(expanded);
if (
  !presentationComponent.hasContent() ||
  !presentationComponent.render(100).join("\n").includes("FIRSTMATE WATCHER WAKE")
) {
  throw new Error("Calm-off legacy synthetic presentation did not use a stock user-message row");
}

await calmCommand.handler("", commandContext);
if (expanded !== true || workingVisible !== true || hiddenThinkingLabel !== "" || statuses.get("firstmate-calm") !== undefined) {
  throw new Error("Calm did not preserve working visibility or apply its thinking and footer presentation controls");
}
if (readFileSync(`${process.env.FM_HOME}/config/calm`, "utf8") !== "on\n") {
  throw new Error("Calm did not persist the active choice in the effective Firstmate home");
}
presentationComponent.setExpanded(!expanded);
if (presentationComponent.hasContent() || presentationComponent.render(100).length !== 0) {
  throw new Error("Calm left a synthetic Firstmate presentation row or spacer visible");
}
if (operationalComponent.render(100).length !== 0) {
  throw new Error("Calm left a current operational user row or its leading spacer visible");
}
if (legacyOperationalComponent.render(100).length !== 0) {
  throw new Error("Calm left the supported bare-marker legacy user row visible");
}
const operationalNearMisses = [
  {
    content: `Captain quote: ${watcherMessage}`,
    visible: "Captain quote:",
  },
  {
    content: "FIRSTMATE_OP: v1 watcher: ASCII_ONLY_CAPTAIN_MESSAGE",
    visible: "ASCII_ONLY_CAPTAIN_MESSAGE",
  },
  {
    content: `Ordinary captain text before ${watcherMessage}`,
    visible: "Ordinary captain text before",
  },
  {
    content: "\u2063ordinary captain text after an unrelated separator",
    visible: "ordinary captain text after an unrelated separator",
  },
  {
    content: "\u2063FIRSTMATE_OP: legacy untyped captain message",
    visible: "legacy untyped captain message",
  },
  {
    content: "Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions.",
    visible: "before executing any other instructions",
  },
  {
    content:
      "FIRSTMATE WATCHER WAKE: captain-authored legacy-shaped message\n\n" +
      "Run bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.",
    visible: "captain-authored legacy-shaped message",
  },
  {
    content:
      "TURN WOULD END BLIND - supervision is off. The watcher cycle is missing, failed, or unhealthy. " +
      "Follow the harness recovery instruction below before ending the turn.\n\n" +
      "captain-authored legacy-shaped message",
    visible: "captain-authored legacy-shaped message",
  },
  {
    content: [
      { type: "text", text: watcherMessage },
      { type: "image", data: "ignored-by-text-renderer", mimeType: "image/png" },
    ],
    visible: "FIRSTMATE WATCHER WAKE",
  },
];
for (const nearMiss of operationalNearMisses) {
  const chat = {
    children: [new Text("VISIBLE_PREDECESSOR", 0, 0)],
    addChild(component) {
      this.children.push(component);
    },
  };
  InteractiveMode.prototype.addMessageToChat.call(
    { ...operationalMode, chatContainer: chat },
    { role: "user", content: nearMiss.content },
  );
  const rendered = chat.children.flatMap((component) => component.render(180)).join("\n");
  if (!rendered.includes(nearMiss.visible)) {
    throw new Error(`Calm hid an operational near miss: ${nearMiss.visible}`);
  }
}
for (const { name, actual } of rows) {
  if (actual.render(100).length !== 0) {
    throw new Error(`${name} was not hidden before export rendering`);
  }
}
// Pi 1.0.0 resolves export HTML through getToolDefinition. Pi 1.0.1 renamed that
// dependency to getToolRenderers and ignores the old key, so a fixture that
// passes only the old key reports every tool as missing. Supply both; each
// release reads the key it knows and renders the same wrapped definitions.
function createInstalledToolHtmlRenderer() {
  const lookup = (name) => tools.find((tool) => tool.name === name);
  return createToolHtmlRenderer({
    getToolDefinition: lookup,
    getToolRenderers: lookup,
    theme,
    cwd: process.cwd(),
  });
}
async function assertStockHtmlRendering(command, submitData) {
  editorText = command;
  terminalInputHandler(submitData);
  const htmlRenderer = createInstalledToolHtmlRenderer();
  const exportCases = [
    ...cases.filter(([toolName]) => toolName === "grep" || toolName === "find"),
    ["fm_watch_arm_pi", watchArgs, watchResult],
  ];
  for (const [name, args, result] of exportCases) {
    const toolCallId = `${command}-${name}`;
    const callHtml = htmlRenderer.renderCall(toolCallId, name, args);
    const resultHtml = htmlRenderer.renderResult(
      toolCallId,
      name,
      result.content,
      result.details,
      result.isError,
    );
    if (!callHtml || !resultHtml?.expanded) {
      throw new Error(`${name} disappeared from ${command} HTML while calm mode was on`);
    }
  }
  editorText = "";
  await new Promise((resolve) => setTimeout(resolve, 0));
}

await assertStockHtmlRendering("/export calm.html", "\r");
getKeybindings().setUserBindings({ "tui.input.submit": "alt+s" });
editorText = "/export remapped.html";
terminalInputHandler("\r");
const unmatchedRenderer = createInstalledToolHtmlRenderer();
if (unmatchedRenderer.renderCall("unmatched-submit", "grep", { pattern: "alpha", path: "." })) {
  throw new Error("ordinary non-submit input activated HTML export rendering");
}
editorText = "";
await assertStockHtmlRendering("/share", "\x1bs");
for (const { name, actual } of rows) {
  const rendered = actual.render(100);
  if (rendered.length !== 0) {
    throw new Error(`${name} left residual tool rows while calm mode was on: ${JSON.stringify(rendered)}`);
  }
}
const calmImageOutput = imageRow.render(100).join("\n");
if (!calmImageOutput.includes("\x1b]1337;File=")) {
  throw new Error("calm mode hid the disclosed built-in read image boundary");
}
if (calmImageOutput.includes("pixel.png")) {
  throw new Error("calm mode left the built-in read call shell beside the disclosed image output");
}
if (!customRow.render(100).join("\n").includes("CUSTOM_CALL")) {
  throw new Error("calm mode incorrectly claimed or applied generic custom-tool coverage");
}
if (watchActual.render(100).length !== 0) {
  throw new Error("Calm left the fm_watch_arm_pi call/result shell visible");
}
if (assistantThinkingTool.render(100).length !== 0) {
  throw new Error("Calm-hidden thinking beside a tool call retained vertical height");
}
if (JSON.stringify(assistantThinkingText.render(100)) !== JSON.stringify(assistantTextOnly.render(100))) {
  throw new Error("Calm-hidden thinking changed final assistant row geometry");
}
assistantThinkingTool.setHideThinkingBlock(false);
if (!assistantThinkingTool.render(100).join("\n").includes("HIDDEN_TOOL_THINKING")) {
  throw new Error("expanding thinking did not restore the original reasoning content");
}
assistantThinkingTool.setHideThinkingBlock(true);
if (assistantThinkingTool.render(100).length !== 0) {
  throw new Error("collapsing thinking again restored residual Calm rows");
}
if (JSON.stringify(sessionEntries) !== entriesBefore) {
  throw new Error("calm mode changed session entries or model context");
}

for (const { baseline } of rows) baseline.setExpanded(expanded);
await calmCommand.handler("", commandContext);
presentationComponent.setExpanded(expanded);
if (
  !presentationComponent.hasContent() ||
  !presentationComponent.render(100).join("\n").includes("FIRSTMATE WATCHER WAKE")
) {
  throw new Error("turning Calm off did not restore a legacy synthetic presentation row");
}
if (JSON.stringify(operationalComponent.render(100)) !== JSON.stringify(expectedCalmOffOperationalRows)) {
  throw new Error("turning Calm off did not restore byte-identical operational user rows and spacing");
}
if (!legacyOperationalComponent.render(100).join("\n").includes("legacy presentation compatibility")) {
  throw new Error("turning Calm off did not restore the supported legacy operational row");
}
for (const { name, baseline, actual } of rows) {
  if (JSON.stringify(actual.render(100)) !== JSON.stringify(baseline.render(100))) {
    throw new Error(`${name} did not restore the expanded standard renderer`);
  }
}
if (JSON.stringify(imageRow.render(100)) !== JSON.stringify(imageVisibleBefore)) {
  throw new Error("built-in read image row did not restore its ordinary call shell and image output");
}
if (JSON.stringify(watchActual.render(100)) !== JSON.stringify(watchBaseline.render(100))) {
  throw new Error("fm_watch_arm_pi did not restore its stock call/result shell");
}
if (workingVisible !== true || hiddenThinkingLabel !== undefined || statuses.get("firstmate-calm") !== undefined) {
  throw new Error("turning Calm off did not restore stock presentation controls");
}
if (!assistantThinkingTool.render(100).join("\n").includes("Thinking...")) {
  throw new Error("turning Calm off did not restore the collapsed thinking label");
}
if (readFileSync(`${process.env.FM_HOME}/config/calm`, "utf8") !== "off\n") {
  throw new Error("Calm did not persist the inactive choice in the effective Firstmate home");
}
presentationComponent.setExpanded(expanded);
if (
  !presentationComponent.hasContent() ||
  !presentationComponent.render(100).join("\n").includes("FIRSTMATE WATCHER WAKE")
) {
  throw new Error("turning Calm off did not restore synthetic user-row presentation");
}

await calmCommand.handler("", commandContext);
for (const reason of ["startup", "new", "resume", "fork", "reload"]) {
  await handlers.get("session_start")[0]({ reason }, commandContext);
  for (const row of rows) row.actual.setExpanded(expanded);
  for (const { name, actual } of rows) {
    if (actual.render(100).length !== 0) {
      throw new Error(`${reason} session did not retain the active Calm choice for ${name}`);
    }
  }
  if (workingVisible !== true || hiddenThinkingLabel !== "" || statuses.get("firstmate-calm") !== undefined) {
    throw new Error(`${reason} session did not retain gapless Calm presentation with native working visibility`);
  }
}
await calmCommand.handler("", commandContext);

const readWrapper = tools.find((tool) => tool.name === "read");
const originalRead = createReadToolDefinition(process.cwd());
const executeContext = { cwd: process.cwd() };
const [originalResult, wrappedResult] = await Promise.all([
  originalRead.execute("original-read", { path: "sample.txt" }, undefined, undefined, executeContext),
  readWrapper.execute("wrapped-read", { path: "sample.txt" }, undefined, undefined, executeContext),
]);
if (JSON.stringify(wrappedResult) !== JSON.stringify(originalResult)) {
  throw new Error("calm wrapper changed built-in read execution or result data");
}
JS
  status=$?
  out=$(cat "$output_file")
  [ "$status" -eq 0 ] || fail "Pi calm renderer and lifecycle contract failed: $out"
  [ -z "$out" ] || fail "Pi calm renderer test printed output: $out"
  pass "Pi calm centralizes transcript visibility, preserves execution/export data, keeps Pi's stock working row visible while no run is active, and persists its choice across session starts"
}

test_calm_mid_turn_working_notes() {
  local fixture out output_file status version
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi calm mid-turn renderer test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi
  version=$(node -p "require('$PI_PACKAGE_DIR/package.json').version")
  record_pi_version_evidence "$version" "Pi calm mid-turn presentation"

  fixture="$TMP_ROOT/calm-mid-turn"
  mkdir -p "$fixture/home" "$fixture/lib" "$fixture/node_modules/@earendil-works"
  cp "$EXT" "$fixture/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$fixture/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$fixture/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$fixture/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$fixture/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$fixture/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$fixture/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/lib/fm-operational-input.ts"
  ln -s "$PI_PACKAGE_DIR" "$fixture/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$PI_PACKAGE_DIR/node_modules/@earendil-works/pi-tui" "$fixture/node_modules/@earendil-works/pi-tui"
  ln -s "$PI_PACKAGE_DIR/node_modules/typebox" "$fixture/node_modules/typebox"
  printf '%s\n' '{"type":"module"}' >"$fixture/package.json"

  output_file="$fixture/node-output"
  (cd "$fixture" && EXT="$fixture/fm-calm.ts" FM_HOME="$fixture/home" PI_PACKAGE_DIR="$PI_PACKAGE_DIR" node --input-type=module) >"$output_file" 2>&1 <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const packageRoot = process.env.PI_PACKAGE_DIR;
const [{ AssistantMessageComponent }, { initTheme }, { setCapabilities }] = await Promise.all([
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/components/assistant-message.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/theme/theme.js`).href),
  import(pathToFileURL(`${packageRoot}/node_modules/@earendil-works/pi-tui/dist/index.js`).href),
]);
initTheme("dark");
setCapabilities({ images: null, trueColor: true, hyperlinks: false });

// Both extension instances below resolve their own relative "./lib/..." specifiers to
// the same module URLs, so they share one live visibility policy exactly the way a
// single Pi process does.
const visibility = await import(pathToFileURL(`${process.cwd()}/lib/fm-calm-visibility.ts`).href);
const preservation = await import(pathToFileURL(`${process.cwd()}/lib/fm-calm-preservation.ts`).href);
const calmPreferencePath = `${process.env.FM_HOME}/config/calm`;
const components = [];
const ui = {
  getEditorText: () => "",
  getToolsExpanded: () => false,
  onTerminalInput: () => () => {},
  setHiddenThinkingLabel(value) {
    // Pi's own fan-out: every mounted assistant row re-runs its layout.
    for (const component of components) component.setHiddenThinkingLabel(value ?? "Thinking...");
  },
  setStatus() {},
  setToolsExpanded() {},
  setWorkingVisible() {},
  notify() {},
};
const context = { ui };

async function loadCalmExtension() {
  const registeredTools = [];
  let sessionStart;
  let calmCommand;
  const pi = {
    events: { emit() {}, on() {} },
    on(event, handler) {
      if (event === "session_start") sessionStart = handler;
    },
    registerCommand(name, command) {
      if (name === "calm") calmCommand = command;
    },
    registerEntryRenderer() {},
    registerTool(tool) {
      registeredTools.push(tool.name);
    },
    getAllTools() {
      return [];
    },
  };
  const extension = await import(`${pathToFileURL(process.env.EXT).href}?instance=${Date.now()}-${Math.random()}`);
  extension.default(pi);
  if (!calmCommand || !sessionStart) {
    throw new Error("Calm extension did not register its command and session handler");
  }
  return { calmCommand, sessionStart, registeredTools };
}

const assistantBase = {
  role: "assistant",
  api: "calm-mid-turn-test",
  provider: "calm-mid-turn-test",
  model: "deterministic",
  usage: {
    input: 0,
    output: 0,
    cacheRead: 0,
    cacheWrite: 0,
    totalTokens: 0,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
  },
  timestamp: 1,
};
const toolCall = { type: "toolCall", id: "calm-mid-turn-tool", name: "read", arguments: { path: "sample.txt" } };
const substantiveLongText = "SUBSTANTIVE_LONG_MIDTURN_REPORT " + "context ".repeat(35);
const substantiveMultilineText = "SUBSTANTIVE_MIDTURN_REPORT\nAdditional context needed to continue.";
const belowThresholdText = "b".repeat(preservation.CALM_PRESERVE_MIN_CHARS - 1);
const atThresholdText = "t".repeat(preservation.CALM_PRESERVE_MIN_CHARS);
if (preservation.CALM_PRESERVE_MIN_CHARS !== 240) {
  throw new Error(`Pi Calm preservation threshold changed to ${preservation.CALM_PRESERVE_MIN_CHARS}`);
}
const messages = {
  // The reported incident: narration emitted in the same assistant message as a tool call.
  midTurn: {
    ...assistantBase,
    stopReason: "toolUse",
    content: [{ type: "text", text: "MIDTURN_WORKING_NOTE" }, toolCall],
  },
  // Substantive mid-turn content must remain visible even when the message also calls a tool.
  substantiveLong: {
    ...assistantBase,
    stopReason: "toolUse",
    content: [{ type: "text", text: substantiveLongText }, toolCall],
  },
  substantiveMultiline: {
    ...assistantBase,
    stopReason: "toolUse",
    content: [{ type: "text", text: substantiveMultilineText }, toolCall],
  },
  belowThreshold: {
    ...assistantBase,
    stopReason: "toolUse",
    content: [{ type: "text", text: belowThresholdText }, toolCall],
  },
  atThreshold: {
    ...assistantBase,
    stopReason: "toolUse",
    content: [{ type: "text", text: atThresholdText }, toolCall],
  },
  mixedBlocks: {
    ...assistantBase,
    stopReason: "toolUse",
    content: [
      { type: "text", text: "MIXED_SHORT_WORKING_NOTE" },
      { type: "text", text: substantiveLongText },
      toolCall,
    ],
  },
  // The genuine reply that ends a response, which Calm never hides.
  finalReply: {
    ...assistantBase,
    stopReason: "stop",
    content: [{ type: "text", text: "FINAL_REPLY_TEXT" }],
  },
  // Still streaming: finality is unknown, and hiding here would stop a real reply.
  streaming: {
    ...assistantBase,
    stopReason: "pending",
    content: [{ type: "text", text: "STREAMING_NOTE_TEXT" }],
  },
  // Truncated with tool calls is mid-turn; Pi's own truncation notice stays.
  truncatedMidTurn: {
    ...assistantBase,
    stopReason: "length",
    content: [{ type: "text", text: "TRUNCATED_MIDTURN_NOTE" }, toolCall],
  },
  // Truncated without tool calls ended the response.
  truncatedFinal: {
    ...assistantBase,
    stopReason: "length",
    content: [{ type: "text", text: "TRUNCATED_FINAL_TEXT" }],
  },
};
const messagesBefore = JSON.stringify(messages);
const rows = {};
for (const [name, message] of Object.entries(messages)) {
  rows[name] = new AssistantMessageComponent(message, true);
  components.push(rows[name]);
}
const rendered = (name) => rows[name].render(100);
const renderedText = (name) => rendered(name).join("\n");
const snapshot = () => {
  const shot = {};
  for (const name of Object.keys(rows)) shot[name] = JSON.stringify(rendered(name));
  return shot;
};
const requireVisible = (name, needle, context) => {
  if (rendered(name).length === 0 || !renderedText(name).includes(needle)) {
    throw new Error(`${context}: ${name} lost ${needle}`);
  }
};
const requireHidden = (name, needle, context) => {
  if (renderedText(name).includes(needle)) {
    throw new Error(`${context}: ${name} still rendered ${needle}`);
  }
};

let calm = await loadCalmExtension();
if (calm.registeredTools.length !== 0) {
  throw new Error("Calm claimed built-in tools with no persisted preference");
}
await calm.sessionStart({ reason: "startup" }, context);
const stockRows = snapshot();
for (const name of Object.keys(rows)) {
  if (rendered(name).length === 0) throw new Error(`Calm-off rendering hid ${name}`);
}
requireVisible("midTurn", "MIDTURN_WORKING_NOTE", "Calm off");

await calm.calmCommand.handler("", context);
if (readFileSync(calmPreferencePath, "utf8") !== "on\n") {
  throw new Error("plain /calm from off did not persist on");
}
if (rendered("midTurn").length !== 0) {
  throw new Error(`Calm on left short mid-turn working-note rows: ${JSON.stringify(rendered("midTurn"))}`);
}
requireVisible("substantiveLong", "SUBSTANTIVE_LONG_MIDTURN_REPORT", "Calm on");
requireVisible("substantiveMultiline", "SUBSTANTIVE_MIDTURN_REPORT", "Calm on");
requireHidden("belowThreshold", belowThresholdText.slice(0, 32), "Calm on");
requireVisible("atThreshold", atThresholdText.slice(0, 32), "Calm on");
requireHidden("mixedBlocks", "MIXED_SHORT_WORKING_NOTE", "Calm on");
requireVisible("mixedBlocks", "SUBSTANTIVE_LONG_MIDTURN_REPORT", "Calm on");
requireHidden("truncatedMidTurn", "TRUNCATED_MIDTURN_NOTE", "Calm on");
// Pi owns the wording of its truncation notice; Calm must leave that row's own notice
// standing rather than collapsing an incomplete response to nothing.
if (rendered("truncatedMidTurn").length === 0) {
  throw new Error("Calm on removed Pi's own truncation notice with the working note");
}
requireVisible("streaming", "STREAMING_NOTE_TEXT", "Calm on");
requireVisible("truncatedFinal", "TRUNCATED_FINAL_TEXT", "Calm on");
requireVisible("finalReply", "FINAL_REPLY_TEXT", "Calm on");
if (JSON.stringify(rendered("finalReply")) !== stockRows.finalReply) {
  throw new Error("Calm on changed the genuine final reply row");
}
if (JSON.stringify(messages) !== messagesBefore) {
  throw new Error("Calm on mutated the assistant messages instead of a presentation copy");
}

// The removed third level: /calm parses no argument, so every invocation is the plain
// on/off toggle and no third literal is ever persisted.
await calm.calmCommand.handler("max", context);
if (readFileSync(calmPreferencePath, "utf8") !== "off\n") {
  throw new Error("/calm max was still read as a level instead of the plain toggle");
}
requireVisible("midTurn", "MIDTURN_WORKING_NOTE", "Calm off after /calm max");
const restoredRows = snapshot();
for (const name of Object.keys(rows)) {
  if (restoredRows[name] !== stockRows[name]) {
    throw new Error(`turning Calm off did not restore byte-identical ${name} rendering`);
  }
}
await calm.calmCommand.handler("  MaX  ", context);
if (readFileSync(calmPreferencePath, "utf8") !== "on\n" || rendered("midTurn").length !== 0) {
  throw new Error("a spaced, mixed-case argument did not fall through to the plain toggle");
}
await calm.calmCommand.handler("unrecognized", context);
if (readFileSync(calmPreferencePath, "utf8") !== "off\n") {
  throw new Error("an unrecognized /calm argument did not fall back to the plain toggle");
}

// Restart from each persisted value, including the legacy "max" a home upgraded from
// the removed third level still carries: every one restores ordinary Calm, never off.
for (const persisted of ["on\n", "max\n", "max"]) {
  writeFileSync(calmPreferencePath, persisted, "utf8");
  // Scramble the live state the way a fresh process starts, then let a newly loaded
  // extension restore from the persisted file alone.
  visibility.setCalmPresentation(false);
  ui.setHiddenThinkingLabel(undefined);
  requireVisible("midTurn", "MIDTURN_WORKING_NOTE", "scrambled live state");
  calm = await loadCalmExtension();
  if (calm.registeredTools.length !== 7) {
    throw new Error(
      `a session restored from ${JSON.stringify(persisted)} claimed ${calm.registeredTools.length} built-in tools instead of 7`,
    );
  }
  for (const reason of ["startup", "resume", "new", "fork", "reload"]) {
    await calm.sessionStart({ reason }, context);
    if (rendered("midTurn").length !== 0) {
      throw new Error(
        `a ${reason} session restored from ${JSON.stringify(persisted)} did not hide mid-turn working notes`,
      );
    }
    requireVisible("finalReply", "FINAL_REPLY_TEXT", `${reason} session`);
  }
  // A session restored as on toggles to off; one that had wrongly dropped to off would
  // persist "on" here instead.
  await calm.calmCommand.handler("", context);
  if (readFileSync(calmPreferencePath, "utf8") !== "off\n") {
    throw new Error(`${JSON.stringify(persisted)} did not restore as ordinary Calm on`);
  }
  requireVisible("midTurn", "MIDTURN_WORKING_NOTE", "Calm toggled off after restore");
}
if (!existsSync(calmPreferencePath)) {
  throw new Error("Calm stopped persisting its preference file");
}
JS
  status=$?
  out=$(cat "$output_file")
  [ "$status" -eq 0 ] || fail "Pi calm mid-turn contract failed: $out"
  [ -z "$out" ] || fail "Pi calm mid-turn test printed output: $out"
  pass "Pi calm on collapses mid-turn assistant working notes to zero height while Calm off keeps them, leaves streaming, truncated-final, and genuine final replies untouched, never mutates the messages, ignores every /calm argument, and restores a legacy persisted max as ordinary Calm on"
}

test_operational_followup_turn_e2e() {
  local project home config sessions version label case_name calm_state expected_notifications session_file pane i captain_line handled_line geometry_gap exact_session
  if ! command -v pi >/dev/null 2>&1 || ! command -v tmux >/dev/null 2>&1; then
    echo "skip: pi or tmux not found for Pi operational follow-up E2E"
    return 0
  fi
  version=$(pi --version 2>/dev/null || true)
  record_pi_version_evidence "$version" "Pi operational follow-up E2E"

  project="$TMP_ROOT/followup-project"
  home="$TMP_ROOT/followup-home"
  config="$TMP_ROOT/followup-config"
  sessions="$TMP_ROOT/followup-sessions"
  mkdir -p "$project/.pi/extensions/lib" "$home/config" "$config" "$sessions"
  fm_git_init_commit "$project"
  cp "$EXT" "$project/.pi/extensions/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$project/.pi/extensions/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$project/.pi/extensions/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$project/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$project/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$project/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$project/.pi/extensions/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$project/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$project/.pi/extensions/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$project/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$project/.pi/extensions/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$project/.pi/extensions/lib/fm-operational-input.ts"
  printf '%s\n' '{"followUpMode":"all"}' >"$config/settings.json"

  cat >"$project/followup-e2e.ts" <<'TS'
import {
  type AssistantMessage,
  createAssistantMessageEventStream,
} from "@earendil-works/pi-ai";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { encodeFirstmateOperationalInput } from "./.pi/extensions/lib/fm-operational-input.ts";

let phase: "idle" | "captain" | "monitor" = "idle";
let label = "";
let adjacent = false;
let latestInputRole: "user" | "custom" | undefined;

const EXACT_WATCHER_INPUT =
  "\u2063FIRSTMATE_OP: v1 watcher: FIRSTMATE WATCHER WAKE: signal: /home/fixture/github/kunchenguid/firstmate/state/oss-triage-t4.status\n\n" +
  "Run bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.";

function monitorInput(suffix: "ONE" | "TWO"): string {
  if (label === "exact_watcher" && suffix === "ONE") return EXACT_WATCHER_INPUT;
  if (label === "legacy_away" && suffix === "ONE") {
    return "\u2063Supervisor escalate (LEGACY_AWAY_E2E)";
  }
  return encodeFirstmateOperationalInput("watcher", `MONITOR_${label}_${suffix}`);
}

function contentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .filter((item): item is { type: "text"; text: string } =>
      typeof item === "object" && item !== null &&
      (item as { type?: unknown }).type === "text" &&
      typeof (item as { text?: unknown }).text === "string")
    .map((item) => item.text)
    .join("\n");
}

export default function (pi: ExtensionAPI): void {
  pi.on("message_start", (event) => {
    if (event.message.role === "user" || event.message.role === "custom") {
      latestInputRole = event.message.role;
    }
    if (event.message.role !== "assistant" || phase !== "captain") return;
    phase = "monitor";
    pi.sendUserMessage(monitorInput("ONE"), { deliverAs: "followUp" });
    if (adjacent) {
      pi.sendUserMessage(monitorInput("TWO"), { deliverAs: "followUp" });
    }
  });

  pi.registerProvider("followup-e2e", {
    baseUrl: "http://127.0.0.1/unused",
    apiKey: "test-only",
    api: "followup-e2e-api",
    models: [{
      id: "deterministic",
      name: "Deterministic operational follow-up regression",
      reasoning: false,
      input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 4096,
      maxTokens: 128,
    }],
    streamSimple(model, context) {
      const stream = createAssistantMessageEventStream();
      const allUserText = context.messages
        .filter((message) => message.role === "user")
        .map((message) => contentText(message.content))
        .join("\n");
      const responseText = latestInputRole === "custom"
        ? `CAPTAIN_ANSWER_${label}`
        : allUserText.includes(monitorInput("ONE"))
          ? adjacent && allUserText.includes(monitorInput("TWO"))
            ? `MONITOR_HANDLED_${label}_ONE_TWO`
            : `MONITOR_HANDLED_${label}_ONE`
          : `CAPTAIN_ANSWER_${label}`;
      const output: AssistantMessage = {
        role: "assistant",
        content: [],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: {
          input: 0,
          output: 0,
          cacheRead: 0,
          cacheWrite: 0,
          totalTokens: 0,
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
        },
        stopReason: "stop",
        timestamp: Date.now(),
      };
      queueMicrotask(() => {
        stream.push({ type: "start", partial: output });
        const block = { type: "text" as const, text: responseText };
        output.content.push(block);
        stream.push({ type: "text_start", contentIndex: 0, partial: output });
        stream.push({ type: "text_delta", contentIndex: 0, delta: responseText, partial: output });
        stream.push({ type: "text_end", contentIndex: 0, content: responseText, partial: output });
        stream.push({ type: "done", reason: "stop", message: output });
        stream.end();
      });
      return stream;
    },
  });

  pi.registerCommand("followup-e2e", {
    description: "Run one captain prompt followed by typed monitoring input.",
    handler: async (args, ctx) => {
      const [nextLabel, shape] = args.trim().split(/\s+/);
      if (!nextLabel) throw new Error("missing follow-up E2E label");
      const model = ctx.modelRegistry.find("followup-e2e", "deterministic");
      if (!model || !(await pi.setModel(model))) throw new Error("follow-up E2E model unavailable");
      label = nextLabel;
      adjacent = shape === "adjacent";
      phase = "captain";
      pi.sendUserMessage(`CAPTAIN_PROMPT_${label}`);
    },
  });
}
TS

  run_followup_case() {
    case_name=$1
    calm_state=$2
    label=$3
    expected_notifications=$4
    local session_arg=${5:-}
    local shape=${6:-single}
    local extensions

    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
    if [ "$calm_state" = absent ]; then
      rm -f "$home/config/calm"
      extensions='-e ./followup-e2e.ts'
    elif [ "$calm_state" = default ]; then
      rm -f "$home/config/calm"
      extensions='-e ./.pi/extensions/fm-calm.ts -e ./followup-e2e.ts'
    else
      printf '%s\n' "$calm_state" >"$home/config/calm"
      extensions='-e ./.pi/extensions/fm-calm.ts -e ./followup-e2e.ts'
    fi
    if [ -z "$session_arg" ]; then
      session_arg="--session-dir '$sessions/$label'"
      mkdir -p "$sessions/$label"
    else
      session_arg="--session '$session_arg'"
    fi

    tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 160 -y 36 \
      "cd '$project' && env FM_HOME='$home' PI_CODING_AGENT_DIR='$config' FM_OPERATIONAL_INPUT_SCRIPT='$OPERATIONAL_INPUT' PI_OFFLINE=1 pi $PI_TUI_MODE_ARGS --approve --no-context-files --no-skills --no-prompt-templates --no-extensions $extensions $session_arg; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 20"
    i=0
    while [ "$i" -lt 120 ]; do
      pane=$(tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S - 2>/dev/null || true)
      printf '%s\n' "$pane" | grep -Fq 'followup-e2e.ts' && break
      sleep 0.05
      i=$((i + 1))
    done
    printf '%s\n' "$pane" | grep -Fq 'followup-e2e.ts' \
      || fail "Pi follow-up $case_name case ($label) did not reach the ready composer"

    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/followup-e2e $label $shape"
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
    i=0
    while [ "$i" -lt 240 ]; do
      session_file=$(find "$sessions" -type f -name '*.jsonl' -exec grep -l "CAPTAIN_PROMPT_$label" {} + 2>/dev/null | head -1 || true)
      if [ -n "$session_file" ] && grep -Fq "MONITOR_HANDLED_${label}_ONE" "$session_file"; then
        break
      fi
      sleep 0.05
      i=$((i + 1))
    done
    if [ -z "$session_file" ] || ! grep -Fq "MONITOR_HANDLED_${label}_ONE" "$session_file"; then
      fail "Pi follow-up $label case did not process the monitoring notification"
    fi

    # The session file is written before the TUI repaints, so wait for the
    # rendered rows themselves instead of capturing the pane right away.
    i=0
    while [ "$i" -lt 240 ]; do
      pane=$(tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S - 2>/dev/null || true)
      if printf '%s\n' "$pane" | grep -Fq "CAPTAIN_ANSWER_$label" &&
        printf '%s\n' "$pane" | grep -Fq "MONITOR_HANDLED_${label}_ONE"; then
        break
      fi
      sleep 0.05
      i=$((i + 1))
    done
    [ "$(printf '%s\n' "$pane" | grep -Fc "CAPTAIN_ANSWER_$label" || true)" -eq 1 ] \
      || fail "Pi follow-up $label case rendered a duplicate captain answer"
    assert_contains "$pane" "CAPTAIN_PROMPT_$label" "Pi follow-up $label case hid the genuine captain prompt"
    assert_contains "$pane" "MONITOR_HANDLED_${label}_ONE" "Pi follow-up $label case did not render the intended processing result"
    if [ "$calm_state" = on ]; then
      assert_not_contains "$pane" "MONITOR_${label}_ONE" "Pi follow-up $label case rendered a Calm-hidden operational user row"
      if [ "$label" = exact_watcher ]; then
        assert_not_contains "$pane" "FIRSTMATE WATCHER WAKE: signal: /home/fixture/github/kunchenguid/firstmate/state/oss-triage-t4.status" \
          "Pi exact watcher case rendered the Calm-hidden authoritative payload"
        assert_not_contains "$pane" "Run bin/fm-wake-drain.sh first and handle the queued wake." \
          "Pi exact watcher case rendered the Calm-hidden drain instruction"
      elif [ "$label" = legacy_away ]; then
        assert_not_contains "$pane" "LEGACY_AWAY_E2E" \
          "Pi legacy-away case rendered the narrowly supported Calm-hidden input"
      fi
      if [ "$expected_notifications" -eq 2 ]; then
        assert_not_contains "$pane" "MONITOR_${label}_TWO" "Pi follow-up $label case rendered the adjacent Calm-hidden operational row"
      fi
      captain_line=$(printf '%s\n' "$pane" | grep -Fn "CAPTAIN_ANSWER_$label" | tail -1 | cut -d: -f1)
      handled_line=$(printf '%s\n' "$pane" | grep -Fn "MONITOR_HANDLED_${label}_ONE" | tail -1 | cut -d: -f1)
      geometry_gap=$((handled_line - captain_line))
      [ "$geometry_gap" -eq 2 ] \
        || fail "Pi follow-up $label case consumed $geometry_gap rows between neighboring assistant text instead of the two-row visible-only geometry"
    else
      assert_contains "$pane" "MONITOR_${label}_ONE" "Pi follow-up $label case lost the Calm-off operational user row"
      if [ "$expected_notifications" -eq 2 ]; then
        assert_contains "$pane" "MONITOR_${label}_TWO" "Pi follow-up $label case lost the adjacent Calm-off operational user row"
      fi
    fi

    node - "$session_file" "$label" "$expected_notifications" <<'JS' \
      || fail "Pi follow-up $label persisted the wrong turn or input semantics"
const fs = require("node:fs");
const [file, label, expectedRaw] = process.argv.slice(2);
const expected = Number(expectedRaw);
const entries = fs.readFileSync(file, "utf8").trim().split("\n").map(JSON.parse);
const text = (content) => typeof content === "string"
  ? content
  : (content ?? []).filter((item) => item.type === "text").map((item) => item.text).join("\n");
const captainPrompt = `CAPTAIN_PROMPT_${label}`;
const captainAnswer = `CAPTAIN_ANSWER_${label}`;
const handled = expected === 2
  ? `MONITOR_HANDLED_${label}_ONE_TWO`
  : `MONITOR_HANDLED_${label}_ONE`;
const expectedOperationalTexts = Array.from({ length: expected }, (_, index) => {
  const suffix = index === 0 ? "ONE" : "TWO";
  return label === "exact_watcher" && suffix === "ONE"
    ? "\u2063FIRSTMATE_OP: v1 watcher: FIRSTMATE WATCHER WAKE: signal: /home/fixture/github/kunchenguid/firstmate/state/oss-triage-t4.status\n\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned."
    : label === "legacy_away" && suffix === "ONE"
      ? "\u2063Supervisor escalate (LEGACY_AWAY_E2E)"
      : `\u2063FIRSTMATE_OP: v1 watcher: MONITOR_${label}_${suffix}`;
});
const matching = entries.filter((entry) => {
  const entryText = entry.type === "message"
    ? text(entry.message.content)
    : entry.type === "custom_message"
      ? text(entry.content)
      : "";
  return entryText.includes(label) || expectedOperationalTexts.includes(entryText);
});
const userEntries = matching.filter((entry) => entry.type === "message" && entry.message.role === "user");
const customEntries = matching.filter((entry) => entry.type === "custom_message");
const assistantEntries = matching.filter((entry) => entry.type === "message" && entry.message.role === "assistant");
const assistantText = assistantEntries.map((entry) => text(entry.message.content));
if (customEntries.length !== 0) throw new Error(`operational input was rerouted: ${JSON.stringify(customEntries)}`);
if (userEntries.length !== expected + 1) throw new Error(`expected ${expected + 1} user inputs, found ${userEntries.length}`);
if (text(userEntries[0].message.content) !== captainPrompt) throw new Error("genuine captain prompt changed");
for (let index = 1; index <= expected; index += 1) {
  const exact = expectedOperationalTexts[index - 1];
  if (text(userEntries[index].message.content) !== exact) throw new Error(`operational origin changed: ${text(userEntries[index].message.content)}`);
}
if (assistantText.filter((value) => value === captainAnswer).length !== 1) {
  throw new Error(`captain answer count changed: ${JSON.stringify(assistantText)}`);
}
if (assistantText.filter((value) => value === handled).length !== 1) {
  throw new Error(`monitor processing count changed: ${JSON.stringify(assistantText)}`);
}
if (assistantEntries.length !== 2) throw new Error(`expected one captain and one processing turn, found ${assistantEntries.length}`);
const positions = matching.map((entry) => entries.indexOf(entry));
if (positions.some((position, index) => index > 0 && position <= positions[index - 1])) {
  throw new Error(`turn ordering changed: ${positions.join(",")}`);
}
JS

    if [ "$calm_state" = on ] || [ "$calm_state" = off ]; then
      [ "$(cat "$home/config/calm")" = "$calm_state" ] \
        || fail "Pi follow-up $label case changed the persisted Calm choice"
    elif [ "$calm_state" = default ]; then
      [ ! -e "$home/config/calm" ] \
        || fail "Pi follow-up $label case persisted a default Calm choice without a toggle"
    fi
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/quit'
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
    sleep 0.2
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
  }

  replay_exact_case() {
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
    printf '%s\n' on >"$home/config/calm"
    tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 160 -y 36 \
      "cd '$project' && env FM_HOME='$home' PI_CODING_AGENT_DIR='$config' FM_OPERATIONAL_INPUT_SCRIPT='$OPERATIONAL_INPUT' PI_OFFLINE=1 pi $PI_TUI_MODE_ARGS --approve --no-context-files --no-skills --no-prompt-templates --no-extensions -e ./.pi/extensions/fm-calm.ts -e ./followup-e2e.ts --session '$exact_session'; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 20"
    i=0
    while [ "$i" -lt 120 ]; do
      pane=$(tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S - 2>/dev/null || true)
      printf '%s\n' "$pane" | grep -Fq 'MONITOR_HANDLED_exact_watcher_ONE' && break
      sleep 0.05
      i=$((i + 1))
    done
    assert_contains "$pane" "CAPTAIN_PROMPT_exact_watcher" "Pi restart lost the genuine captain prompt"
    assert_contains "$pane" "MONITOR_HANDLED_exact_watcher_ONE" "Pi restart lost the operational processing response"
    assert_not_contains "$pane" "FIRSTMATE WATCHER WAKE: signal: /home/fixture/github/kunchenguid/firstmate/state/oss-triage-t4.status" \
      "Pi restart replayed the Calm-hidden exact watcher row"
    captain_line=$(printf '%s\n' "$pane" | grep -Fn 'CAPTAIN_ANSWER_exact_watcher' | tail -1 | cut -d: -f1)
    handled_line=$(printf '%s\n' "$pane" | grep -Fn 'MONITOR_HANDLED_exact_watcher_ONE' | tail -1 | cut -d: -f1)
    geometry_gap=$((handled_line - captain_line))
    [ "$geometry_gap" -eq 2 ] \
      || fail "Pi restart replay consumed $geometry_gap rows between neighboring assistant text"
    node - "$exact_session" <<'JS' || fail "Pi restart replay changed exact watcher persistence"
const fs = require("node:fs");
const entries = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map(JSON.parse);
const text = (content) => typeof content === "string"
  ? content
  : (content ?? []).filter((item) => item.type === "text").map((item) => item.text).join("");
const exact = "\u2063FIRSTMATE_OP: v1 watcher: FIRSTMATE WATCHER WAKE: signal: /home/fixture/github/kunchenguid/firstmate/state/oss-triage-t4.status\n\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.";
const users = entries.filter((entry) => entry.type === "message" && entry.message.role === "user" && text(entry.message.content) === exact);
const responses = entries.filter((entry) => entry.type === "message" && entry.message.role === "assistant" && text(entry.message.content) === "MONITOR_HANDLED_exact_watcher_ONE");
if (users.length !== 1 || responses.length !== 1) {
  throw new Error(`restart changed exactly-once entries: users=${users.length} responses=${responses.length}`);
}
JS
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/quit'
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
    sleep 0.2
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
  }

  run_followup_case loaded-on on loaded_on 1
  run_followup_case exact-watcher on exact_watcher 1
  exact_session=$session_file
  replay_exact_case
  run_followup_case legacy-away on legacy_away 1
  run_followup_case loaded-off off loaded_off 1
  run_followup_case loaded-default default loaded_default 1
  run_followup_case extension-absent absent absent 1
  run_followup_case adjacent on adjacent 2 '' adjacent
  run_followup_case restart-before on restart_before 1
  local restart_session=$session_file
  run_followup_case restart-after on restart_after 1 "$restart_session"
  pass "Pi operational follow-up E2E processes exact user-role notifications once while Calm hides current and adjacent rows, Calm off and absent render them, and restart preserves semantics"
}

# The real-Pi counterpart of test_queued_operational_rows: a watcher notification queued
# while a tool holds the turn, then Escape, exactly as a captain would press it.
test_queued_operational_escape_e2e() {
  local project home config sessions version pane session_file i
  if ! command -v pi >/dev/null 2>&1 || ! command -v tmux >/dev/null 2>&1; then
    echo "skip: pi or tmux not found for Pi Calm queued-row Escape E2E"
    return 0
  fi
  version=$(pi --version 2>/dev/null || true)
  record_pi_version_evidence "$version" "Pi Calm queued-row Escape E2E"

  project="$TMP_ROOT/queued-escape-project"
  home="$TMP_ROOT/queued-escape-home"
  config="$TMP_ROOT/queued-escape-config"
  sessions="$TMP_ROOT/queued-escape-sessions"
  mkdir -p "$project/.pi/extensions/lib" "$home/config" "$config" "$sessions"
  fm_git_init_commit "$project"
  cp "$EXT" "$project/.pi/extensions/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$project/.pi/extensions/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$project/.pi/extensions/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$project/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$project/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$project/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$project/.pi/extensions/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$project/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$project/.pi/extensions/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$project/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$project/.pi/extensions/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$project/.pi/extensions/lib/fm-operational-input.ts"
  printf '%s\n' '{"followUpMode":"all"}' >"$config/settings.json"

  cat >"$project/queued-escape-e2e.ts" <<'TS'
import { appendFileSync, writeFileSync } from "node:fs";
import { createFauxCore, fauxAssistantMessage, fauxText, fauxToolCall } from "@earendil-works/pi-ai";
import { InteractiveMode, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { encodeFirstmateOperationalInput } from "./.pi/extensions/lib/fm-operational-input.ts";

// The status may disappear on Pi's next repaint; observe the live call without
// changing its display behavior.
const showStatus = InteractiveMode.prototype.showStatus;
InteractiveMode.prototype.showStatus = function (message: string) {
  appendFileSync(process.env.QUEUED_ESCAPE_STATUS_LOG as string, `${message}\n`);
  return showStatus.call(this, message);
};

let label = "";

function lastUserText(messages: readonly { role: string; content: unknown }[]): string {
  const user = [...messages].reverse().find((message) => message.role === "user");
  if (!user) return "";
  if (typeof user.content === "string") return user.content;
  return (user.content as { type: string; text?: string }[])
    .filter((block) => block.type === "text")
    .map((block) => block.text ?? "")
    .join("\n");
}

export default function (pi: ExtensionAPI): void {
  const faux = createFauxCore({
    api: "queued-escape-e2e-api",
    provider: "queued-escape-e2e",
    models: [{
      id: "deterministic",
      name: "Calm queued-row Escape E2E",
      reasoning: false,
      input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 4096,
      maxTokens: 128,
    }],
    tokenSize: { min: 1, max: 1 },
  });
  // The captain prompt holds the turn in a tool; a monitoring notification gets its own reply.
  const respond = (context: { messages: readonly { role: string; content: unknown }[] }) => {
    const text = lastUserText(context.messages);
    if (text.includes(`MONITOR_${label}`)) return fauxAssistantMessage([fauxText(`MONITOR_HANDLED_${label}`)]);
    if (context.messages[context.messages.length - 1]?.role === "user") {
      return fauxAssistantMessage([fauxToolCall("hold_turn", {}, { id: `hold_${label}` })], { stopReason: "toolUse" });
    }
    return fauxAssistantMessage([fauxText(`CAPTAIN_ANSWER_${label}`)]);
  };
  pi.registerProvider("queued-escape-e2e", {
    baseUrl: "http://127.0.0.1/unused",
    apiKey: "test-only",
    api: faux.api,
    models: faux.models,
    streamSimple: faux.streamSimple,
  });
  pi.registerTool({
    name: "hold_turn",
    label: "hold_turn",
    description: "Hold the turn open until it is aborted.",
    parameters: Type.Object({}),
    async execute(_id, _params, signal) {
      await pi.sendUserMessage(
        encodeFirstmateOperationalInput("watcher", `MONITOR_${label}_ONE`),
        { deliverAs: "followUp" },
      );
      writeFileSync(process.env.QUEUED_ESCAPE_HELD as string, label);
      await new Promise<void>((resolve) => signal?.addEventListener("abort", () => resolve(), { once: true }));
      return { content: [{ type: "text", text: "released" }], details: {} };
    },
  });
  pi.registerCommand("queued-escape-e2e", {
    description: "Hold one captain turn open while a monitoring notification queues.",
    handler: async (args, ctx) => {
      label = args.trim();
      const model = ctx.modelRegistry.find("queued-escape-e2e", "deterministic");
      if (!model || !(await pi.setModel(model))) throw new Error("queued-escape E2E model unavailable");
      faux.setResponses(Array.from({ length: 8 }, () => respond));
      pi.sendUserMessage(`CAPTAIN_PROMPT_${label}`);
    },
  });
}
TS

  run_queued_escape_case() {
    local calm_state=$1 label=$2 captain_queued=$3 held="$TMP_ROOT/queued-escape-held-$2"
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
    printf '%s\n' "$calm_state" >"$home/config/calm"
    mkdir -p "$sessions/$label"
    tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 160 -y 36 \
      "cd '$project' && env FM_HOME='$home' PI_CODING_AGENT_DIR='$config' FM_OPERATIONAL_INPUT_SCRIPT='$OPERATIONAL_INPUT' QUEUED_ESCAPE_HELD='$held' QUEUED_ESCAPE_STATUS_LOG='$sessions/$label/status.log' PI_OFFLINE=1 pi $PI_TUI_MODE_ARGS --approve --no-context-files --no-skills --no-prompt-templates --no-extensions -e ./.pi/extensions/fm-calm.ts -e ./queued-escape-e2e.ts --session-dir '$sessions/$label'; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 20"
    wait_for_text "$TMP_ROOT/queued-escape-pane" 'queued-escape-e2e.ts' \
      || fail "Pi queued-row $label case did not reach the ready composer"
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/queued-escape-e2e $label"
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
    i=0
    while [ ! -e "$held" ] && [ "$i" -lt 200 ]; do
      sleep 0.05
      i=$((i + 1))
    done
    [ -e "$held" ] || fail "Pi queued-row $label case never queued the monitoring notification"
    if [ "$captain_queued" = yes ]; then
      tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "CAPTAIN_QUEUED_$label"
      tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-Enter
      wait_for_text "$TMP_ROOT/queued-escape-pane" "Follow-up: CAPTAIN_QUEUED_$label" \
        || fail "Pi queued-row $label case did not list the captain's queued follow-up"
    elif [ "$calm_state" = on ]; then
      # Nothing appears to wait for, so give Pi's listing a moment to repaint.
      sleep 1
      tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S -600 >"$TMP_ROOT/queued-escape-pane"
    else
      wait_for_text "$TMP_ROOT/queued-escape-pane" "Follow-up:" \
        || fail "Pi queued-row $label case never listed the queued notification"
    fi
    pane=$(cat "$TMP_ROOT/queued-escape-pane")
    if [ "$calm_state" = on ]; then
      assert_not_contains "$pane" "MONITOR_${label}_ONE" "Pi Calm listed a queued Firstmate notification"
    else
      assert_contains "$pane" "Follow-up: ⁣FIRSTMATE_OP: v1 watcher: MONITOR_${label}_ONE" "Pi Calm off changed the stock queued listing"
    fi

    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Escape
    if [ "$calm_state" = on ]; then
      i=0
      while [ "$i" -lt 200 ]; do
        session_file=$(find "$sessions/$label" -type f -name '*.jsonl' | head -1)
        [ -n "$session_file" ] && grep -Fq "MONITOR_HANDLED_$label" "$session_file" && break
        sleep 0.05
        i=$((i + 1))
      done
      wait_for_text "$TMP_ROOT/queued-escape-pane" "MONITOR_HANDLED_$label" \
        || fail "Pi Calm did not deliver the notification kept across Escape"
      pane=$(cat "$TMP_ROOT/queued-escape-pane")
      assert_not_contains "$pane" "MONITOR_${label}_ONE" "Pi Calm exposed a hidden notification after Escape"
      assert_not_contains "$pane" "FIRSTMATE_OP" "Pi Calm exposed operational text after Escape"
      # Pi before 0.87 drains the retained queue in its own aborted-run loop;
      # only newer Pi needs Calm to start and announce a replacement turn.
      if node -e 'const v=process.argv[1].match(/(\d+)\.(\d+)\.(\d+)/); process.exit(v && (+v[1]>0 || +v[2]>87 || (+v[2]===87 && +v[3]>=1)) ? 0 : 1)' "$version"; then
        grep -Fxq 'Firstmate supervision continues in a new turn.' "$sessions/$label/status.log" \
          || fail "Pi Calm restarted a turn without announcing it after Escape"
      fi
      if [ "$captain_queued" = yes ]; then
        [ "$(tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" | grep -c "^CAPTAIN_QUEUED_$label *\$")" -eq 1 ] \
          || fail "Pi Calm did not return the captain's queued text to the editor on Escape"
      fi
    else
      wait_for_text "$TMP_ROOT/queued-escape-pane" "aborted" \
        || fail "Pi Calm off Escape did not abort the turn"
      sleep 1
      tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$TMP_ROOT/queued-escape-pane"
      pane=$(cat "$TMP_ROOT/queued-escape-pane")
      assert_contains "$pane" "FIRSTMATE_OP: v1 watcher: MONITOR_${label}_ONE" "Pi Calm off changed stock Escape, which restores every queued message to the editor"
      session_file=$(find "$sessions/$label" -type f -name '*.jsonl' | head -1)
    fi

    node - "$session_file" "$label" "$calm_state" <<'JS' || fail "Pi queued-row $label case persisted the wrong delivery"
const fs = require("node:fs");
const [file, label, calm] = process.argv.slice(2);
const entries = fs.readFileSync(file, "utf8").trim().split("\n").map(JSON.parse);
const text = (content) => typeof content === "string"
  ? content
  : (content ?? []).filter((item) => item.type === "text").map((item) => item.text).join("\n");
const users = entries.filter((entry) => entry.type === "message" && entry.message.role === "user").map((entry) => text(entry.message.content));
const handled = entries.filter((entry) => entry.type === "message" && entry.message.role === "assistant" && text(entry.message.content) === `MONITOR_HANDLED_${label}`);
const notification = `⁣FIRSTMATE_OP: v1 watcher: MONITOR_${label}_ONE`;
const expected = calm === "on" ? 1 : 0;
if (users.filter((value) => value === notification).length !== expected) throw new Error(`notification delivered ${users.filter((value) => value === notification).length} times: ${JSON.stringify(users)}`);
if (handled.length !== expected) throw new Error(`notification handled ${handled.length} times`);
if (users.some((value) => value.includes(`CAPTAIN_QUEUED_${label}`))) throw new Error("captain's restored text was sent instead of returned to the editor");
JS
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
  }

  run_queued_escape_case on queued_on no
  run_queued_escape_case on queued_mixed yes
  run_queued_escape_case off queued_off no
  pass "Pi $version with Calm on hides and retains queued Firstmate input through Escape, delivers it once, and leaves Calm off stock"
}

test_hidden_block_geometry_e2e() {
  local project home config sessions session_file snapshot expanded_snapshot calm_off_snapshot restarted_snapshot
  local version skill_line final_line gap i
  if ! command -v pi >/dev/null 2>&1 || ! command -v tmux >/dev/null 2>&1; then
    echo "skip: pi or tmux not found for Pi Calm hidden-block geometry E2E"
    return 0
  fi
  version=$(pi --version 2>/dev/null || true)
  record_pi_version_evidence "$version" "Pi Calm hidden-block geometry E2E"

  project="$TMP_ROOT/geometry-project"
  home="$TMP_ROOT/geometry-home"
  config="$TMP_ROOT/geometry-config"
  sessions="$TMP_ROOT/geometry-sessions"
  snapshot="$TMP_ROOT/geometry-calm-on.txt"
  expanded_snapshot="$TMP_ROOT/geometry-expanded.txt"
  calm_off_snapshot="$TMP_ROOT/geometry-calm-off.txt"
  restarted_snapshot="$TMP_ROOT/geometry-restarted.txt"
  mkdir -p \
    "$project/.agents/skills/ahoy" \
    "$project/.pi/extensions/lib" \
    "$home/config" \
    "$config" \
    "$sessions"
  fm_git_init_commit "$project"
  cp "$EXT" "$project/.pi/extensions/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$project/.pi/extensions/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$project/.pi/extensions/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$project/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$project/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$project/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$project/.pi/extensions/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$project/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$project/.pi/extensions/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$project/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$project/.pi/extensions/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$project/.pi/extensions/lib/fm-operational-input.ts"
  printf '%s\n' on >"$home/config/calm"
  printf '%s\n' '{"hideThinkingBlock":true,"terminal":{"clearOnShrink":false}}' >"$config/settings.json"
  printf '%s\n' 'tool result one' >"$project/probe-one.txt"
  printf '%s\n' 'tool result two' >"$project/probe-two.txt"
  cat >"$project/.agents/skills/ahoy/SKILL.md" <<'MD'
---
name: ahoy
description: Deterministic Calm hidden-block geometry probe.
---

# Ahoy

Read both probe files, then return the final response.
MD
  cat >"$project/geometry-provider.ts" <<'TS'
import {
  createFauxCore,
  fauxAssistantMessage,
  fauxThinking,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI): void {
  const faux = createFauxCore({
    api: "calm-geometry-e2e-api",
    provider: "calm-geometry-e2e",
    models: [{
      id: "deterministic",
      name: "Calm hidden-block geometry E2E",
      reasoning: true,
      input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 4096,
      maxTokens: 128,
    }],
    tokenSize: { min: 1, max: 1 },
  });
  faux.setResponses([
    fauxAssistantMessage([
      fauxThinking("CALM_GEOMETRY_THINKING_ONE"),
      fauxToolCall("read", { path: "probe-one.txt" }, { id: "calm_geometry_read_one" }),
    ], { stopReason: "toolUse" }),
    fauxAssistantMessage([
      fauxThinking("CALM_GEOMETRY_THINKING_TWO"),
      fauxToolCall("read", { path: "probe-two.txt" }, { id: "calm_geometry_read_two" }),
    ], { stopReason: "toolUse" }),
    fauxAssistantMessage([
      fauxThinking("CALM_GEOMETRY_FINAL_THINKING"),
      fauxText("CALM_GEOMETRY_FINAL\n\n- visible row one\n- visible row two"),
    ]),
  ]);
  pi.registerProvider("calm-geometry-e2e", {
    baseUrl: "http://127.0.0.1/unused",
    apiKey: "test-only",
    api: faux.api,
    models: faux.models,
    streamSimple: faux.streamSimple,
  });
  pi.registerCommand("calm-geometry-e2e", {
    description: "Select the deterministic Calm hidden-block geometry model.",
    handler: async (_args, ctx) => {
      const model = ctx.modelRegistry.find("calm-geometry-e2e", "deterministic");
      if (!model || !(await pi.setModel(model))) {
        throw new Error("Calm hidden-block geometry model unavailable");
      }
    },
  });
}
TS

  start_geometry_pi() {
    local session_arg=$1
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
    tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 100 -y 44 \
      "cd '$project' && env FM_HOME='$home' PI_CODING_AGENT_DIR='$config' PI_OFFLINE=1 pi $PI_TUI_MODE_ARGS --approve --no-context-files --no-prompt-templates --no-extensions -e ./.pi/extensions/fm-calm.ts -e ./geometry-provider.ts $session_arg; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 20"
  }

  capture_geometry_viewport() {
    local file=$1
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$file" 2>/dev/null
  }

  wait_for_geometry_text() {
    local file=$1 text=$2 attempt=0
    while [ "$attempt" -lt 120 ]; do
      capture_geometry_viewport "$file" || true
      grep -Fq "$text" "$file" 2>/dev/null && return 0
      sleep 0.05
      attempt=$((attempt + 1))
    done
    return 1
  }

  # Pi's "Reloading..." box is a single intermediate frame, so no polling
  # interval can be guaranteed to sample it on a loaded machine. Wait instead
  # for the durable status row Pi appends to the transcript once the reload has
  # completed and the chat has been rebuilt: it is absent before the reload and
  # never appears when the reload fails.
  wait_for_geometry_reload() {
    local file=$1 reloaded_text=$2 final_text=$3 attempt=0
    while [ "$attempt" -lt 600 ]; do
      capture_geometry_viewport "$file" || true
      if grep -Fq "$reloaded_text" "$file" 2>/dev/null &&
        grep -Fq "$final_text" "$file" 2>/dev/null; then
        return 0
      fi
      sleep 0.01
      attempt=$((attempt + 1))
    done
    return 1
  }

  assert_geometry_gap() {
    local file=$1 label=$2
    skill_line=$(grep -n -m1 '\[skill\] ahoy' "$file" | cut -d: -f1)
    final_line=$(grep -n -m1 'CALM_GEOMETRY_FINAL' "$file" | cut -d: -f1)
    [ -n "$skill_line" ] && [ -n "$final_line" ] \
      || fail "$label did not render the collapsed skill row and final assistant response"
    gap=$((final_line - skill_line - 1))
    [ "$gap" -eq 2 ] \
      || fail "$label left $gap rows between the collapsed skill row and final response instead of the two standard visible-row separators"
  }

  start_geometry_pi "--session-dir '$sessions'"
  wait_for_geometry_text "$snapshot" "geometry-provider.ts" \
    || fail "Pi Calm hidden-block geometry E2E did not reach the ready composer"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/calm-geometry-e2e'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  sleep 0.1
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/skill:ahoy'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  wait_for_geometry_text "$snapshot" "visible row two" \
    || fail "Pi Calm hidden-block geometry E2E did not complete the /skill:ahoy turn"
  i=0
  while [ "$i" -lt 120 ]; do
    capture_geometry_viewport "$snapshot"
    # Pi <=0.84 rendered a "Working..." transcript row; Pi >=0.85 embeds the
    # indicator in the editor border as "Working". Match either spelling.
    tail -12 "$snapshot" | grep -Eq "Working(\\.\\.\\.)?([[:space:]]|─|$)" || break
    sleep 0.05
    i=$((i + 1))
  done
  assert_contains "$(cat "$snapshot")" "[skill] ahoy" "Calm hid the collapsed skill header"
  assert_contains "$(cat "$snapshot")" "CALM_GEOMETRY_FINAL" "Calm hid the final assistant response"
  assert_not_contains "$(cat "$snapshot")" "Thinking..." "Calm left a collapsed thinking label visible"
  assert_not_contains "$(cat "$snapshot")" "probe-one.txt" "Calm left a tool-call row visible"
  assert_not_contains "$(cat "$snapshot")" "tool result one" "Calm left a tool-result row visible"
  assert_geometry_gap "$snapshot" "completed native Calm /skill:ahoy turn"

  session_file=$(find "$sessions" -type f -name '*.jsonl' -exec grep -l 'CALM_GEOMETRY_FINAL' {} + 2>/dev/null | head -1 || true)
  [ -n "$session_file" ] || fail "Pi Calm hidden-block geometry E2E did not persist its session"
  grep -Fq 'CALM_GEOMETRY_THINKING_ONE' "$session_file" \
    || fail "Calm removed hidden thinking from persisted history"
  grep -Fq 'tool result one' "$session_file" \
    || fail "Calm removed hidden tool results from persisted history"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/reload'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  wait_for_geometry_reload \
    "$snapshot" \
    "Reloaded keybindings, extensions, skills, prompts, themes, and context files" \
    "CALM_GEOMETRY_FINAL" \
    || fail "Pi Calm hidden-block geometry E2E did not complete the /reload viewport transition"
  assert_geometry_gap "$snapshot" "reloaded native Calm transcript"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" C-t
  wait_for_geometry_text "$expanded_snapshot" "CALM_GEOMETRY_THINKING_ONE" \
    || fail "thinking expansion did not restore Calm-hidden reasoning"
  assert_not_contains "$(cat "$expanded_snapshot")" "probe-one.txt" "thinking expansion restored Calm-hidden tool rows"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" C-t
  i=0
  while [ "$i" -lt 120 ]; do
    capture_geometry_viewport "$snapshot"
    grep -Fq "CALM_GEOMETRY_THINKING_ONE" "$snapshot" || break
    sleep 0.05
    i=$((i + 1))
  done
  assert_not_contains "$(cat "$snapshot")" "CALM_GEOMETRY_THINKING_ONE" "collapsing thinking restored hidden-row output"
  assert_geometry_gap "$snapshot" "re-collapsed native Calm transcript"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/calm'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  wait_for_geometry_text "$calm_off_snapshot" "probe-one.txt" \
    || fail "turning Calm off did not restore the tool-call row"
  assert_contains "$(cat "$calm_off_snapshot")" "Thinking..." "turning Calm off did not restore collapsed thinking labels"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/calm'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  i=0
  while [ "$i" -lt 120 ]; do
    capture_geometry_viewport "$snapshot"
    if ! grep -Fq "probe-one.txt" "$snapshot" && ! grep -Fq "Thinking..." "$snapshot"; then
      break
    fi
    sleep 0.05
    i=$((i + 1))
  done
  assert_geometry_gap "$snapshot" "Calm redraw of existing transcript"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/quit'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  sleep 0.2
  tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
  start_geometry_pi "--session '$session_file'"
  wait_for_geometry_text "$restarted_snapshot" "visible row two" \
    || fail "Pi did not restore the Calm hidden-block geometry session"
  assert_not_contains "$(cat "$restarted_snapshot")" "Thinking..." "restart restored a collapsed thinking label under Calm"
  assert_not_contains "$(cat "$restarted_snapshot")" "probe-one.txt" "restart restored a tool-call row under Calm"
  assert_geometry_gap "$restarted_snapshot" "restarted native Calm transcript"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/quit'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  sleep 0.2
  tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
  pass "Pi Calm native /skill:ahoy geometry keeps every collapsed thinking and tool block at zero height while preserving expansion, history, restart, and Calm-off rendering"
}

test_working_ship_geometry_and_lifecycle() {
  local fixture out status version standalone_ship
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi Calm working-ship test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi
  version=$(node -p "require('$PI_PACKAGE_DIR/package.json').version")
  record_pi_version_evidence "$version" "Pi Calm working-ship assumptions"

  # The standalone Pi Calm extension is a separate project that installs its own boat
  # in the same Pi working-row slot, so the dual-install check below reads its real
  # module when it is installed: a rename on either side then renders two boats and
  # fails there, instead of passing against a key this test invented. The pinned slot
  # contract inside the program covers a machine without that extension.
  standalone_ship=${FM_STANDALONE_CALM_SHIP:-}
  if [ -z "$standalone_ship" ] && [ -f "${HOME:-}/.pi/agent/extensions/calm/lib/working-ship.ts" ]; then
    standalone_ship=${HOME:-}/.pi/agent/extensions/calm/lib/working-ship.ts
  fi
  [ -f "$standalone_ship" ] || standalone_ship=

  fixture="$TMP_ROOT/working-ship"
  mkdir -p "$fixture/home" "$fixture/lib" "$fixture/node_modules/@earendil-works"
  cp "$EXT" "$fixture/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$fixture/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$fixture/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$fixture/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$fixture/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$fixture/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$fixture/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/lib/fm-operational-input.ts"
  ln -s "$PI_PACKAGE_DIR" "$fixture/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$PI_PACKAGE_DIR/node_modules/@earendil-works/pi-tui" "$fixture/node_modules/@earendil-works/pi-tui"
  ln -s "$PI_PACKAGE_DIR/node_modules/typebox" "$fixture/node_modules/typebox"
  printf '%s\n' '{"type":"module"}' >"$fixture/package.json"

  out=$(cd "$fixture" && EXT="$fixture/fm-calm.ts" FM_HOME="$fixture/home" PI_PACKAGE_DIR="$PI_PACKAGE_DIR" STANDALONE_CALM_SHIP="$standalone_ship" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";

const packageRoot = process.env.PI_PACKAGE_DIR;
const [{ initTheme, theme }, { visibleWidth, setCapabilities }] = await Promise.all([
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/theme/theme.js`).href),
  import(pathToFileURL(`${packageRoot}/node_modules/@earendil-works/pi-tui/dist/index.js`).href),
]);
initTheme("dark");
setCapabilities({ images: null, trueColor: true, hyperlinks: false });

const ship = await import(
  `${pathToFileURL(`${process.cwd()}/lib/fm-calm-working-ship.ts`).href}?ship=${Date.now()}`
);
const {
  CALM_WORKING_SHIP_WIDGET_KEY,
  CALM_WORKING_SHIP_TICK_MS,
  CALM_WORKING_SHIP_TICKS_PER_MOVE,
  createCalmWorkingShipAnimation,
  createCalmWorkingShipWidget,
} = ship;

const ESC = "\u001b";
const BLUE = `${ESC}[34m`;
const YELLOW = `${ESC}[33m`;
const RESET = `${ESC}[39m`;
const SAIL = "◿│◣";
const HULL = "╲▁▁▁╱";
const WAVE_BARS = "▁▂▃▄";
const strip = (text) => text.replace(new RegExp(`${ESC}\\[[0-9;]*m`, "g"), "");
const check = (condition, message) => {
  if (!condition) throw new Error(message);
};
const sailOf = (frame) => strip(frame[0]).includes(SAIL) ? SAIL : "none";

// --- Calm cadence: the boat is materially slower than the water ------------------
{
  // The pre-revision boat moved one column every 140ms. The revised boat must be
  // plainly slower in real use while the water keeps rippling between its steps.
  const msPerColumn = CALM_WORKING_SHIP_TICK_MS * CALM_WORKING_SHIP_TICKS_PER_MOVE;
  check(msPerColumn >= 700, `boat cadence ${msPerColumn}ms per column is not materially slower`);
  check(
    CALM_WORKING_SHIP_TICKS_PER_MOVE >= 2,
    "the water cadence is not independent of and faster than the boat cadence",
  );
  check(
    CALM_WORKING_SHIP_TICK_MS < msPerColumn,
    "the water does not animate faster than the boat moves",
  );
}

// --- Water phases loop independently while the boat stays put --------------------
{
  const width = 40;
  const animation = createCalmWorkingShipAnimation();
  animation.render(width);
  const startPosition = animation.position();
  const waterRows = new Set();
  const phases = new Set();
  for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE - 1; step += 1) {
    animation.tick();
    check(
      animation.position() === startPosition,
      `the boat moved on tick ${step + 1} instead of waiting for its own cadence`,
    );
    waterRows.add(strip(animation.render(width)[1]));
    phases.add(animation.waterPhase());
  }
  check(waterRows.size > 1, "the water did not animate while the boat was stationary");
  check(phases.size > 1, "the water phase did not advance between boat movements");
  // The boat then moves on its own cadence tick.
  animation.tick();
  check(
    animation.position() !== startPosition,
    "the boat never moved on its own cadence tick",
  );
  // Water motion alone must not change the hull column.
  const beforeHull = strip(animation.render(width)[1]).indexOf(HULL);
  animation.tick();
  const afterHull = strip(animation.render(width)[1]).indexOf(HULL);
  check(beforeHull === afterHull, "advancing only the water appeared to move the boat");
}

// --- Water phases are bounded, fixed-cell, and never change geometry -------------
{
  const width = 30;
  const animation = createCalmWorkingShipAnimation();
  const seenPhases = new Set();
  for (let step = 0; step < 64; step += 1) {
    const frame = animation.render(width);
    seenPhases.add(animation.waterPhase());
    check(frame.length === 2, `water phase ${animation.waterPhase()} changed the row count`);
    check(
      visibleWidth(frame[1]) === width,
      `water phase ${animation.waterPhase()} changed the visible width`,
    );
    animation.tick();
  }
  check(seenPhases.size > 1 && seenPhases.size <= 8, `water phase set is not bounded: ${seenPhases.size}`);
}

// --- Long low waves are smooth, deterministic, and non-repeating -----------------
{
  const first = createCalmWorkingShipAnimation();
  const second = createCalmWorkingShipAnimation();
  for (let step = 0; step < 24; step += 1) {
    const firstFrame = first.render(240);
    const secondFrame = second.render(240);
    check(
      JSON.stringify(firstFrame) === JSON.stringify(secondFrame),
      `deterministic animations diverged at step ${step}`,
    );
    const row = strip(firstFrame[1]).replace(HULL, "▁".repeat(5));
    check(/^[▁▂▃▄]+$/.test(row), `wave left its low four-glyph scale: ${row}`);
    const levels = [...row].map((cell) => WAVE_BARS.indexOf(cell));
    for (let index = 1; index < levels.length; index += 1) {
      check(
        Math.abs(levels[index] - levels[index - 1]) <= 1,
        `wave jumped from ${row[index - 1]} to ${row[index]} at column ${index}`,
      );
    }
    const sample = row.slice(24);
    for (let period = 1; period <= 18; period += 1) {
      check(
        sample.slice(0, -period) !== sample.slice(period),
        `wave collapsed into a fixed ${period}-cell cycle`,
      );
    }
    if (step === 0) {
      const crestCenters = [];
      let crestStart = -1;
      for (let index = 0; index <= row.length; index += 1) {
        if (row[index] === "▄" && crestStart < 0) crestStart = index;
        if (row[index] !== "▄" && crestStart >= 0) {
          crestCenters.push((crestStart + index - 1) / 2);
          crestStart = -1;
        }
      }
      const wavelengths = crestCenters.slice(1).map((center, index) => center - crestCenters[index]);
      check(wavelengths.length >= 6, "wide render did not expose enough wave periods");
      check(
        wavelengths.every((length) => length >= 17.5 && length <= 26.5),
        `visible wavelengths left their bounded long range: ${wavelengths.join(",")}`,
      );
      check(new Set(wavelengths).size > 1, "visible wavelengths lost deterministic variation");
    }
    first.tick();
    second.tick();
  }
}

// --- Standard ANSI colors, with resets that prevent bleed ------------------------
{
  const width = 24;
  const animation = createCalmWorkingShipAnimation();
  for (let step = 0; step < 12; step += 1) {
    const [sailRow, waterRow] = animation.render(width);

    // Standard codes only: no bright variants, no 256-color, no RGB.
    for (const row of [sailRow, waterRow]) {
      const codes = row.match(new RegExp(`${ESC}\\[[0-9;]*m`, "g")) ?? [];
      for (const code of codes) {
        check(
          code === BLUE || code === YELLOW || code === RESET,
          `non-standard ANSI escape ${JSON.stringify(code)} in ${JSON.stringify(row)}`,
        );
      }
      check(codes.length > 0, "a rendered row carried no color at all");
      // Every colored run is closed, so nothing bleeds into padding or later frames.
      check(
        codes.filter((c) => c !== RESET).length === codes.filter((c) => c === RESET).length,
        `unbalanced color/reset pairs in ${JSON.stringify(row)}`,
      );
      check(codes[codes.length - 1] === RESET, `row does not end color-reset: ${JSON.stringify(row)}`);
    }

    // Sail-row padding must be plain spaces outside any color run.
    const leading = sailRow.slice(0, sailRow.indexOf(ESC));
    check(/^ *$/.test(leading), `sail row padding was colored: ${JSON.stringify(leading)}`);

    // Both sail halves and the mast are one yellow run, so the sail never splits into
    // mismatched colors, and the hull is one yellow run whose interior is not blue.
    check(
      sailRow.includes(`${YELLOW}◿│◣${RESET}`),
      `sail was not painted as one unified yellow run: ${JSON.stringify(sailRow)}`,
    );
    check(
      visibleWidth("◿") === 1 && visibleWidth(SAIL) === 3,
      "the width-safe smaller sail broke the three-cell sprite",
    );
    check(
      waterRow.includes(`${YELLOW}╲▁▁▁╱${RESET}`),
      `hull was not painted as one unified yellow run: ${JSON.stringify(waterRow)}`,
    );
    // Every water cell outside the hull is blue whatever its height, so the swell
    // reads through glyph height alone rather than a crest-versus-trough color split.
    const waterCells = waterRow.replace(`${YELLOW}╲▁▁▁╱${RESET}`, "").match(/\u001b\[\d+m[▁▂▃▄]\u001b\[39m/g) ?? [];
    check(waterCells.length > 0, "no colored water cells surrounded the hull");
    check(
      waterCells.every((cell) => cell.startsWith(BLUE)),
      `water was not all blue: ${JSON.stringify(waterCells.filter((cell) => !cell.startsWith(BLUE)))}`,
    );
    check(
      waterCells.some((cell) => cell.includes("▃") || cell.includes("▄")),
      "the checked frame carried no crest cell, so the all-blue assertion proved nothing",
    );
    check(
      /^[▁▂▃▄╲╱]+$/.test(strip(waterRow)),
      `water row contained a non-wave glyph: ${JSON.stringify(strip(waterRow))}`,
    );
    animation.tick();
  }
}

// --- ANSI-stripped visible width is exact at every width and phase ---------------
for (let width = 1; width <= 120; width += 1) {
  const animation = createCalmWorkingShipAnimation();
  animation.render(width);
  for (let step = 0; step <= width + 8; step += 1) {
    const frame = animation.render(width);
    const expectedRows = width >= 5 ? 2 : 1;
    check(frame.length === expectedRows, `width ${width} rendered ${frame.length} rows`);
    for (const line of frame) {
      check(
        visibleWidth(line) <= width,
        `width ${width} rendered a ${visibleWidth(line)}-cell line and would wrap`,
      );
      check(
        visibleWidth(line) === strip(line).length,
        `width ${width} let ANSI bytes affect the measured geometry`,
      );
    }
    // The water row always fills the complete usable width.
    const waterRow = frame[frame.length - 1];
    check(
      visibleWidth(waterRow) === width,
      `width ${width} water row was ${visibleWidth(waterRow)} cells instead of full width`,
    );
    animation.tick();
  }
}

// --- Centered sail, broad trough, and exact bounce, including tiny spans ---------
for (const width of [40, 16, 8, 6, 5, 4, 3, 2]) {
  const animation = createCalmWorkingShipAnimation();
  animation.render(width);
  const span = width >= 5 ? width - 5 : width >= 3 ? width - 3 : 0;
  const frames = [];
  for (let step = 0; step < span * CALM_WORKING_SHIP_TICKS_PER_MOVE * 3 + 16; step += 1) {
    const frame = animation.render(width);
    const bare = frame.map(strip);
    frames.push({
      position: animation.position(),
      direction: animation.direction(),
      sail: sailOf(frame),
    });
    if (width >= 5) {
      const sailStart = bare[0].indexOf(SAIL);
      const hullStart = bare[1].indexOf(HULL);
      check(sailStart === hullStart + 1, `width ${width} sail and hull starts drifted`);
      check(sailStart + 1 === hullStart + 2, `width ${width} centers were not aligned`);
      const before = bare[1].slice(Math.max(0, hullStart - 3), hullStart);
      const after = bare[1].slice(hullStart + 5, hullStart + 8);
      check(/^[▁]*$/.test(before) && /^[▁]*$/.test(after), `width ${width} hull left its trough`);
    }
    animation.tick();
  }
  for (const frame of frames) {
    check(
      frame.position >= 0 && frame.position <= span,
      `width ${width} left the track at column ${frame.position}`,
    );
    if (width >= 3) check(frame.sail === SAIL, `width ${width} lost its fixed sail`);
  }
  if (span > 0) {
    const positions = frames.map((frame) => frame.position);
    check(Math.min(...positions) === 0, `width ${width} never reached the left edge`);
    check(Math.max(...positions) === span, `width ${width} never reached the right edge`);
    const directions = new Set(frames.map((frame) => frame.direction));
    check(directions.has(1) && directions.has(-1), `width ${width} did not reverse both ways`);
  }
}

// --- Shrink and grow resize clamping ----------------------------------------------
{
  const animation = createCalmWorkingShipAnimation();
  animation.render(80);
  while (animation.position() < 75) animation.tick();
  check(animation.position() === 75, `boat did not reach the wide right edge: ${animation.position()}`);

  const shrunk = animation.render(20);
  check(animation.position() === 15, `shrink did not clamp the track immediately: ${animation.position()}`);
  check(visibleWidth(shrunk[1]) === 20, `shrunk water row was ${visibleWidth(shrunk[1])} cells instead of 20`);
  check(visibleWidth(shrunk[0]) <= 20, "shrunk sail row would wrap");
  check(animation.direction() === -1, "the boat did not turn around after being clamped to the right edge");

  for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE; step += 1) animation.tick();
  const afterShrink = animation.render(20);
  check(animation.position() < 15, "the boat stalled at the edge after a shrink");
  check(visibleWidth(afterShrink[1]) === 20, "motion after a shrink broke the water row width");

  const grown = animation.render(60);
  check(visibleWidth(grown[1]) === 60, `grown water row was ${visibleWidth(grown[1])} cells`);
  for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE; step += 1) animation.tick();
  const afterGrow = animation.render(60);
  check(
    animation.position() >= 0 && animation.position() <= 55,
    `motion left the grown track: ${animation.position()}`,
  );
  check(visibleWidth(afterGrow[1]) === 60, "motion after a grow broke the water row width");
}

// --- Deterministic narrow fallbacks ------------------------------------------------
{
  const animation = createCalmWorkingShipAnimation();
  check(JSON.stringify(animation.render(0)) === "[]", "zero width rendered a line");
  for (const width of [1, 2, 3, 4]) {
    const fallback = createCalmWorkingShipAnimation();
    for (let step = 0; step < 12; step += 1) {
      const frame = fallback.render(width);
      check(frame.length === 1, `width ${width} fallback was not a single row`);
      check(visibleWidth(frame[0]) === width, `width ${width} fallback was not exactly ${width} cells`);
      const bare = strip(frame[0]);
      if (width < 3) {
        check(new RegExp(`^[${WAVE_BARS}]+$`).test(bare), `width ${width} fallback was not low water: ${bare}`);
      } else {
        check(bare.includes(SAIL), `width ${width} fallback lost the sail: ${bare}`);
      }
      fallback.tick();
    }
  }
}

// --- Freeze/resume continuity on one shared animation instance ---------------------
// Hiding the working presentation must freeze column and direction. The next widget
// bound to the same animation resumes exactly there; hidden wall time must not jump.
{
  const animation = createCalmWorkingShipAnimation();
  const tui = { requestRender() {} };
  animation.render(40);
  for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE * 7; step += 1) animation.tick();
  animation.render(40);
  const frozenColumn = animation.position();
  const frozenDirection = animation.direction();
  const frozenPhase = animation.waterPhase();
  check(frozenColumn > 0, `continuity setup never left the left edge: ${frozenColumn}`);

  const first = createCalmWorkingShipWidget(tui, animation);
  check(first.render(40) && animation.position() === frozenColumn, "binding a widget moved the frozen boat");
  first.dispose();
  // Dispose freezes; further wall time without ticks must not change logical state.
  check(animation.position() === frozenColumn, "dispose changed the frozen column");
  check(animation.direction() === frozenDirection, "dispose changed the frozen direction");
  check(animation.waterPhase() === frozenPhase, "dispose changed the frozen water phase");

  const resumed = createCalmWorkingShipWidget(tui, animation);
  const firstFrame = resumed.render(40);
  check(
    animation.position() === frozenColumn && animation.direction() === frozenDirection,
    `resume first frame left frozen state: col=${animation.position()} dir=${animation.direction()}`,
  );
  check(sailOf(firstFrame) === SAIL, "resume first frame lost its centered sail");
  check(animation.waterPhase() === frozenPhase, "resume advanced water phase without a tick");
  // After resume, motion continues from the frozen state rather than restarting.
  for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE; step += 1) animation.tick();
  check(
    animation.position() === frozenColumn + frozenDirection,
    `post-resume motion did not continue from frozen column: ${animation.position()}`,
  );
  resumed.dispose();

  // Hidden resize clamps without needing a live widget, and preserves a valid heading.
  animation.render(80);
  while (animation.position() < 75) animation.tick();
  animation.render(80);
  check(animation.position() === 75 && animation.direction() === -1, "endpoint setup failed before hidden resize");
  const beforeHiddenResize = { column: animation.position(), direction: animation.direction(), phase: animation.waterPhase() };
  animation.clampToWidth(20);
  check(animation.position() === 15, `hidden shrink did not clamp: ${animation.position()}`);
  check(animation.direction() === -1, "hidden shrink lost the leftward heading at the right edge");
  check(animation.waterPhase() === beforeHiddenResize.phase, "hidden clamp advanced water phase");
  // Growing while hidden must not invent motion either.
  animation.clampToWidth(60);
  check(animation.position() === 15, `hidden grow moved the boat: ${animation.position()}`);
  check(animation.direction() === -1, "hidden grow changed direction without cause");

  // Endpoint and bounce continuity: pause immediately before, at, and after each edge.
  for (const scenario of [
    { label: "before-right", setup(anim) {
      anim.reset(); anim.render(12);
      while (anim.position() < 6) anim.tick();
      check(anim.position() === 6 && anim.direction() === 1, "before-right setup");
    }},
    { label: "at-right", setup(anim) {
      anim.reset(); anim.render(12);
      while (anim.position() < 7) anim.tick();
      check(anim.position() === 7 && anim.direction() === -1, "at-right setup");
    }},
    { label: "after-right", setup(anim) {
      anim.reset(); anim.render(12);
      while (anim.position() < 7) anim.tick();
      for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE; step += 1) anim.tick();
      check(anim.position() === 6 && anim.direction() === -1, "after-right setup");
    }},
    { label: "before-left", setup(anim) {
      anim.reset(); anim.render(12);
      while (anim.position() < 7) anim.tick();
      while (!(anim.position() === 1 && anim.direction() === -1)) anim.tick();
    }},
    { label: "at-left", setup(anim) {
      anim.reset(); anim.render(12);
      while (anim.position() < 7) anim.tick();
      while (!(anim.position() === 0 && anim.direction() === 1)) anim.tick();
    }},
    { label: "after-left", setup(anim) {
      anim.reset(); anim.render(12);
      while (anim.position() < 7) anim.tick();
      while (!(anim.position() === 0 && anim.direction() === 1)) anim.tick();
      for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE; step += 1) anim.tick();
      check(anim.position() === 1 && anim.direction() === 1, "after-left setup");
    }},
  ]) {
    const edge = createCalmWorkingShipAnimation();
    scenario.setup(edge);
    edge.render(12);
    const frozen = { column: edge.position(), direction: edge.direction(), phase: edge.waterPhase() };
    const paused = createCalmWorkingShipWidget(tui, edge);
    paused.dispose();
    const again = createCalmWorkingShipWidget(tui, edge);
    again.render(12);
    check(
      edge.position() === frozen.column && edge.direction() === frozen.direction && edge.waterPhase() === frozen.phase,
      `${scenario.label} resume changed frozen edge state`,
    );
    for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE; step += 1) edge.tick();
    const expectedColumn = Math.min(7, Math.max(0, frozen.column + frozen.direction));
    let expectedDirection = frozen.direction;
    if (expectedColumn >= 7) expectedDirection = -1;
    else if (expectedColumn <= 0) expectedDirection = 1;
    check(
      edge.position() === expectedColumn && edge.direction() === expectedDirection,
      `${scenario.label} post-resume bounce drifted: col=${edge.position()} dir=${edge.direction()}`,
    );
    again.dispose();
  }

  // reset() returns a genuine fresh-session initial state.
  animation.reset();
  check(
    animation.position() === 0 && animation.direction() === 1 && animation.waterPhase() === 0,
    "reset() did not restore the normal initial boat state",
  );
  animation.render(40);
  check(sailOf(animation.render(40)) === SAIL, "reset() first frame lost the centered sail");

  // Two controller instances never share motion state.
  const left = createCalmWorkingShipAnimation();
  const right = createCalmWorkingShipAnimation();
  left.render(40);
  right.render(40);
  for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE * 3; step += 1) left.tick();
  check(left.position() === 3 && right.position() === 0, "separate animations leaked motion state");
}

{
  const realSetInterval = globalThis.setInterval;
  const realClearInterval = globalThis.clearInterval;
  const callbacks = [];
  const handles = new Set();
  globalThis.setInterval = (callback) => {
    callbacks.push(callback);
    const handle = { unref() {} };
    handles.add(handle);
    return handle;
  };
  globalThis.clearInterval = (handle) => {
    handles.delete(handle);
  };

  try {
    const tui = { renderRequests: 0, requestRender() { this.renderRequests += 1; } };
    const animation = createCalmWorkingShipAnimation();
    const first = createCalmWorkingShipWidget(tui, animation);
    first.render(40);
    callbacks[callbacks.length - 1]();
    callbacks[callbacks.length - 1]();
    check(tui.renderRequests === 2, "unpainted timer ticks did not request renders");
    first.dispose();
    check(handles.size === 0, "disposing the unpainted widget left its timer scheduled");
    check(
      animation.position() === 0 && animation.direction() === 1 && animation.waterPhase() === 0,
      "dispose retained state from unpainted timer ticks",
    );

    const resumed = createCalmWorkingShipWidget(tui, animation);
    resumed.render(40);
    for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE; step += 1) {
      callbacks[callbacks.length - 1]();
    }
    resumed.render(40);
    check(animation.position() === 1, "unpainted ticks leaked into the resumed cadence");
    check(animation.waterPhase() === 0, "resumed cadence did not restore the rendered water phase");
    resumed.dispose();

    const committed = createCalmWorkingShipAnimation();
    const progressing = createCalmWorkingShipWidget(tui, committed);
    progressing.render(40);
    callbacks[callbacks.length - 1]();
    progressing.render(40);
    const renderedPhase = committed.waterPhase();
    callbacks[callbacks.length - 1]();
    progressing.dispose();
    check(committed.position() === 0, "dispose changed the committed column after an unpainted tick");
    check(committed.waterPhase() === renderedPhase, "dispose changed the committed phase after an unpainted tick");

    const committedResume = createCalmWorkingShipWidget(tui, committed);
    committedResume.render(40);
    for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE - 2; step += 1) {
      callbacks[callbacks.length - 1]();
    }
    check(committed.position() === 0, "serviced render did not preserve the committed cadence");
    callbacks[callbacks.length - 1]();
    committedResume.render(40);
    check(committed.position() === 1, "serviced render did not commit progress for the next cadence");
    committedResume.dispose();

    const boundaryCases = [
      [6, 1], [7, -1], [6, -1], [1, -1], [0, 1], [1, 1],
    ];
    for (const [targetPosition, targetDirection] of boundaryCases) {
      const edge = createCalmWorkingShipAnimation();
      edge.render(12);
      let reached = false;
      for (let step = 0; step < 160; step += 1) {
        if (edge.position() === targetPosition && edge.direction() === targetDirection) {
          edge.render(12);
          reached = true;
          break;
        }
        edge.tick();
        edge.render(12);
      }
      check(reached, `could not prepare bounce state ${targetPosition}/${targetDirection}`);
      const before = { position: edge.position(), direction: edge.direction(), phase: edge.waterPhase() };
      const paused = createCalmWorkingShipWidget(tui, edge);
      paused.render(12);
      for (let step = 0; step < CALM_WORKING_SHIP_TICKS_PER_MOVE; step += 1) {
        callbacks[callbacks.length - 1]();
      }
      paused.dispose();
      check(
        edge.position() === before.position &&
          edge.direction() === before.direction &&
          edge.waterPhase() === before.phase,
        `unpainted bounce tick escaped ${targetPosition}/${targetDirection}`,
      );
      const resumedEdge = createCalmWorkingShipWidget(tui, edge);
      resumedEdge.render(12);
      check(
        edge.position() === before.position && edge.direction() === before.direction,
        `bounce state ${targetPosition}/${targetDirection} changed on resume`,
      );
      resumedEdge.dispose();
    }
  } finally {
    globalThis.setInterval = realSetInterval;
    globalThis.clearInterval = realClearInterval;
  }
}

// --- Lifecycle through the Calm extension's registered handlers --------------------
let liveTimers = 0;
const realSetInterval = globalThis.setInterval;
const realClearInterval = globalThis.clearInterval;
globalThis.setInterval = (...args) => {
  liveTimers += 1;
  return realSetInterval(...args);
};
globalThis.clearInterval = (timer) => {
  if (timer !== undefined) liveTimers -= 1;
  return realClearInterval(timer);
};

const sessionWrites = [];
const handlers = new Map();
let calmCommand;
const pi = {
  events: { emit() {}, on() {} },
  on(event, handler) {
    const existing = handlers.get(event) ?? [];
    existing.push(handler);
    handlers.set(event, existing);
  },
  registerCommand(name, command) {
    if (name === "calm") calmCommand = command;
  },
  registerEntryRenderer() {},
  registerTool() {},
  getAllTools() {
    return [];
  },
  appendEntry: (...args) => sessionWrites.push(["appendEntry", ...args]),
  sendMessage: (...args) => sessionWrites.push(["sendMessage", ...args]),
  sendUserMessage: (...args) => sessionWrites.push(["sendUserMessage", ...args]),
  setSessionName: (...args) => sessionWrites.push(["setSessionName", ...args]),
};
const extension = await import(`${pathToFileURL(process.env.EXT).href}?ship=${Date.now()}`);
extension.default(pi);
check(!!calmCommand, "Calm command was not registered");
for (const event of ["session_start", "agent_start", "agent_settled", "session_shutdown"]) {
  check(handlers.has(event), `Calm did not register a ${event} handler`);
}

let renderRequests = 0;
const tui = { requestRender: () => { renderRequests += 1; } };
const ui = {
  workingVisible: [],
  visibilityCalls: 0,
  widgetOps: [],
  widgets: new Map(),
  setWorkingVisible(visible) {
    this.visibilityCalls += 1;
    this.workingVisible.push(visible);
  },
  // Mirrors Pi's documented widget contract: the previous component under a key is
  // disposed before a replacement is installed, and clearing disposes it too.
  setWidget(key, content, options) {
    const existing = this.widgets.get(key);
    if (existing?.dispose) existing.dispose();
    this.widgets.delete(key);
    this.widgetOps.push({
      key,
      action: content === undefined ? "clear" : "set",
      placement: options?.placement,
    });
    if (content === undefined) return;
    this.widgets.set(key, typeof content === "function" ? content(tui, theme) : content);
  },
  getEditorText: () => "",
  getToolsExpanded: () => false,
  onTerminalInput: () => () => {},
  setHiddenThinkingLabel() {},
  setStatus() {},
  setToolsExpanded() {},
  notify() {},
  theme,
};
const ctx = { ui };
const fire = async (event, payload = {}) => {
  for (const handler of handlers.get(event) ?? []) await handler(payload, ctx);
};
const reset = () => {
  ui.workingVisible.length = 0;
  ui.widgetOps.length = 0;
  ui.visibilityCalls = 0;
};
const shipWidget = () => ui.widgets.get(CALM_WORKING_SHIP_WIDGET_KEY);

let standaloneDisposed = false;
const standaloneWidget = {
  render: () => ["standalone boat"],
  dispose: () => { standaloneDisposed = true; },
};
const firstmateWidget = {
  render: () => ["firstmate boat"],
  dispose: () => {},
};
// The standalone Pi Calm extension installs its boat in the same Pi working-row
// widget slot. Where that extension is installed, the slot key comes from its own
// module, so a rename on either side registers two widgets and fails here rather
// than passing against a key this test invented; the pinned slot is the shared
// contract both implementations must keep.
const STANDALONE_SLOT = "calm-working-ship";
let standaloneSlot = STANDALONE_SLOT;
if (process.env.STANDALONE_CALM_SHIP) {
  const standaloneShip = await import(
    `${pathToFileURL(process.env.STANDALONE_CALM_SHIP).href}?standalone=${Date.now()}`
  );
  standaloneSlot = standaloneShip.CALM_WORKING_SHIP_WIDGET_KEY;
}
ui.setWidget(standaloneSlot, () => standaloneWidget);
ui.setWidget(CALM_WORKING_SHIP_WIDGET_KEY, () => firstmateWidget);
const renderedDualInstallWidgets = [...ui.widgets.values()].map((widget) => widget.render(80));
check(
  standaloneDisposed &&
    renderedDualInstallWidgets.length === 1 &&
    renderedDualInstallWidgets[0][0] === "firstmate boat",
  `dual Calm install rendered ${renderedDualInstallWidgets.length} working widgets instead of one`,
);
ui.setWidget(standaloneSlot, undefined);

// --- Calm off leaves Pi's stock working behavior completely untouched -------------
await fire("session_start", { reason: "startup" });
reset();
for (const event of ["agent_start", "agent_settled", "session_shutdown"]) {
  await fire(event, { reason: "quit" });
}
check(
  ui.visibilityCalls === 0,
  `Calm off called setWorkingVisible ${ui.visibilityCalls} times from the run lifecycle`,
);
check(ui.widgetOps.length === 0, `Calm off registered a working widget: ${JSON.stringify(ui.widgetOps)}`);
check(liveTimers === 0, `Calm off started ${liveTimers} animation timers`);

// --- Turning Calm on while idle shows no boat until a run starts -------------------
reset();
await calmCommand.handler("", ctx);
check(ui.widgetOps.length === 0, "toggling Calm on while idle installed a working widget");
check(liveTimers === 0, "toggling Calm on while idle started an animation timer");

// --- Calm on plus an active run shows the boat instead of the stock row -----------
reset();
await fire("agent_start");
check(
  ui.widgetOps.length === 1 &&
    ui.widgetOps[0].key === CALM_WORKING_SHIP_WIDGET_KEY &&
    ui.widgetOps[0].action === "set",
  `Calm on did not install exactly one working widget: ${JSON.stringify(ui.widgetOps)}`,
);
check(ui.widgetOps[0].placement === undefined, "Calm working widget asked for a non-default placement");
check(
  ui.workingVisible[ui.workingVisible.length - 1] === false,
  "Calm on did not hide Pi's stock working row",
);
check(liveTimers === 1, `Calm on kept ${liveTimers} animation timers instead of one`);

const widget = shipWidget();
check(!!widget, "Calm on did not install the working-ship widget");
check(typeof widget.render === "function", "working widget has no render(width)");
check(typeof widget.invalidate === "function", "working widget has no invalidate()");
check(typeof widget.dispose === "function", "working widget has no dispose()");
// A focusable widget could steal input or swallow Escape; this one takes no keys.
check(widget.handleInput === undefined, "working widget accepts keyboard input");
check(widget.wantsKeyRelease === undefined, "working widget asked for key release events");
check(widget.render(60).length === 2, "installed working widget did not render the two-row sprite");
check(
  widget.render(60).every((line) => visibleWidth(line) <= 60),
  "installed working widget rendered a line wider than its viewport",
);

// --- Repeated low-level starts inside one logical run never duplicate anything -----
reset();
for (let repeat = 0; repeat < 5; repeat += 1) await fire("agent_start");
check(ui.widgetOps.length === 0, `repeated starts churned the working widget: ${JSON.stringify(ui.widgetOps)}`);
check(liveTimers === 1, `repeated starts left ${liveTimers} animation timers`);
check(ui.widgets.size === 1, `repeated starts left ${ui.widgets.size} widgets`);
check(shipWidget() === widget, "repeated starts replaced the running widget");

// --- The animation drives Pi's renderer -------------------------------------------
{
  const before = renderRequests;
  await new Promise((resolve) => setTimeout(resolve, CALM_WORKING_SHIP_TICK_MS * 3));
  check(renderRequests > before, "the working animation never requested a TUI render");
}

// --- Settling removes the boat, stops the animation, and restores the stock row ----
// Drive the live widget far enough that a left-edge reset would be observable.
{
  const moving = shipWidget();
  check(!!moving, "continuity setup lost the live working widget");
  moving.render(40);
  await new Promise((resolve) => setTimeout(resolve, CALM_WORKING_SHIP_TICK_MS * CALM_WORKING_SHIP_TICKS_PER_MOVE * 5 + 40));
  moving.render(40);
}
const hullColumn = (widget) => strip(widget.render(40)[1]).indexOf(HULL);
const freezeColumn = hullColumn(shipWidget());
const freezeSail = sailOf(shipWidget().render(40));
check(freezeColumn > 0, `lifecycle continuity setup never left the left edge: ${freezeColumn}`);

reset();
await fire("agent_settled");
check(
  ui.widgetOps.length === 1 &&
    ui.widgetOps[0].key === CALM_WORKING_SHIP_WIDGET_KEY &&
    ui.widgetOps[0].action === "clear",
  `settling did not clear the working widget: ${JSON.stringify(ui.widgetOps)}`,
);
check(liveTimers === 0, `settling left ${liveTimers} animation timers`);
check(ui.widgets.size === 0, "settling left a residual widget");
check(
  ui.workingVisible[ui.workingVisible.length - 1] === true,
  "settling did not restore Pi's stock working row",
);
{
  // No stale rows survive the removal: the widget renders nothing once disposed.
  const renderRequestsAfterDispose = renderRequests;
  await new Promise((resolve) => setTimeout(resolve, CALM_WORKING_SHIP_TICK_MS * CALM_WORKING_SHIP_TICKS_PER_MOVE * 3));
  check(
    renderRequests === renderRequestsAfterDispose,
    "the animation kept running after the widget was removed",
  );
}

// --- Later working period resumes the frozen column and direction -----------------
reset();
await fire("agent_start");
check(liveTimers === 1, `resume start left ${liveTimers} animation timers instead of one`);
check(ui.widgets.size === 1, "resume start did not install exactly one working widget");
const resumedWidget = shipWidget();
const resumeColumn = hullColumn(resumedWidget);
const resumeSail = sailOf(resumedWidget.render(40));
check(
  resumeColumn === freezeColumn && resumeSail === freezeSail,
  `resume reset the boat instead of continuing: froze ${freezeColumn}/${freezeSail}, resumed ${resumeColumn}/${resumeSail}`,
);
// Repeated start/settle cycles must not duplicate scheduler or widget ownership.
for (let cycle = 0; cycle < 3; cycle += 1) {
  await fire("agent_settled");
  check(liveTimers === 0, `cycle ${cycle} settle left ${liveTimers} timers`);
  check(ui.widgets.size === 0, `cycle ${cycle} settle left a residual widget`);
  await fire("agent_start");
  check(liveTimers === 1, `cycle ${cycle} start left ${liveTimers} timers`);
  check(ui.widgets.size === 1, `cycle ${cycle} start left ${ui.widgets.size} widgets`);
  check(
    hullColumn(shipWidget()) >= freezeColumn,
    `cycle ${cycle} lost continuity after repeated settle/start`,
  );
}
await fire("agent_settled");
check(liveTimers === 0 && ui.widgets.size === 0, "repeated continuity cycles did not finish clean");

// A genuine fresh session resets to the normal initial position.
reset();
await fire("session_start", { reason: "new" });
check(liveTimers === 0 && ui.widgets.size === 0, "fresh session left a stale boat");
await fire("agent_start");
check(hullColumn(shipWidget()) === 0, "fresh session did not restart at the left edge");
check(sailOf(shipWidget().render(40)) === SAIL, "fresh session lost the centered sail");
await fire("agent_settled");

// --- Abort and failure share Pi's agent_settled path ------------------------------
// Pi emits agent_settled from a finally block, so an aborted or failed run reaches
// exactly this handler; the real-TUI regression covers the Escape abort path.
for (const outcome of ["abort", "failure"]) {
  reset();
  await fire("agent_start");
  check(liveTimers === 1, `${outcome} setup did not start the animation`);
  await fire("agent_settled");
  check(liveTimers === 0, `${outcome} left ${liveTimers} animation timers`);
  check(ui.widgets.size === 0, `${outcome} left a residual widget`);
  check(
    ui.workingVisible[ui.workingVisible.length - 1] === true,
    `${outcome} did not restore Pi's stock working row`,
  );
}

// --- Shutdown, reload, and session replacement all clean up -----------------------
for (const reason of ["quit", "reload", "new", "resume", "fork"]) {
  reset();
  await fire("agent_start");
  check(liveTimers === 1, `${reason} setup did not start the animation`);
  await fire("session_shutdown", { reason });
  check(liveTimers === 0, `session_shutdown(${reason}) left ${liveTimers} animation timers`);
  check(ui.widgets.size === 0, `session_shutdown(${reason}) left a residual widget`);
  check(
    ui.workingVisible[ui.workingVisible.length - 1] === true,
    `session_shutdown(${reason}) did not restore Pi's stock working row`,
  );
  if (reason === "quit") continue;
  reset();
  await fire("session_start", { reason });
  check(ui.widgets.size === 0, `session_start(${reason}) installed a stale widget`);
  check(liveTimers === 0, `session_start(${reason}) left ${liveTimers} animation timers`);
}

// --- Toggling Calm off during an active run restores the stock row immediately -----
await fire("session_start", { reason: "startup" });
reset();
await fire("agent_start");
check(liveTimers === 1, "active-run setup did not start the animation");
await calmCommand.handler("", ctx);
check(liveTimers === 0, "toggling Calm off during a run left the animation running");
check(ui.widgets.size === 0, "toggling Calm off during a run left the boat on screen");
check(
  ui.workingVisible[ui.workingVisible.length - 1] === true,
  "toggling Calm off during a run did not restore Pi's stock working row",
);

// Toggling Calm back on during the same run returns the boat.
reset();
await calmCommand.handler("", ctx);
check(liveTimers === 1, "toggling Calm on during a run did not return the boat");
check(
  ui.workingVisible[ui.workingVisible.length - 1] === false,
  "toggling Calm on during a run did not hide Pi's stock working row",
);
await fire("agent_settled");
check(liveTimers === 0, "the toggled-on run did not clean up");

// A run started after toggling Calm on while idle uses the boat.
reset();
await calmCommand.handler("", ctx);
await calmCommand.handler("", ctx);
await fire("agent_start");
check(liveTimers === 1, "a later run did not use the boat after an idle Calm toggle");
await fire("agent_settled");
check(liveTimers === 0, "the later run did not clean up");

await fire("agent_start");
let survivingStandaloneDisposed = false;
const survivingStandaloneWidget = {
  render: () => ["standalone boat"],
  dispose: () => { survivingStandaloneDisposed = true; },
};
ui.setWidget(standaloneSlot, () => survivingStandaloneWidget);
reset();
await calmCommand.handler("", ctx);
check(
  !survivingStandaloneDisposed &&
    ui.widgets.size === 1 &&
    ui.widgets.get(standaloneSlot) === survivingStandaloneWidget &&
    ui.widgetOps.length === 0 &&
    ui.workingVisible.length === 0,
  "turning Firstmate Calm off cleared or exposed the standalone working ship",
);
ui.setWidget(standaloneSlot, undefined);

// --- The visual-only widget never touches session, transcript, or export data ------
check(
  sessionWrites.length === 0,
  `the working presentation wrote session or transcript data: ${JSON.stringify(sessionWrites)}`,
);

globalThis.setInterval = realSetInterval;
globalThis.clearInterval = realClearInterval;
JS
)
  status=$?
  [ "$status" -eq 0 ] || fail "Pi Calm working-ship checks failed: $out"
  [ -z "$out" ] || fail "Pi Calm working-ship test printed output: $out"
  pass "Pi Calm working ship keeps its centered two-row asymmetric Unicode boat inside a deterministic long-wave trough, paints all water standard blue and the whole boat standard yellow with balanced resets, keeps ANSI-stripped width exact, reverses cleanly at both edges and every width, clamps visible and hidden resizes, falls back deterministically when narrow, freezes and resumes across settle/start without hidden-time jumps or duplicate timers, resets only on a fresh session, and leaves Calm-off visibility untouched"
  if [ -n "$standalone_ship" ]; then
    pass "Pi Calm dual-install coverage read the installed standalone Pi Calm extension's own working-ship slot from $standalone_ship"
  else
    pass "SKIP: no standalone Pi Calm extension is installed, so dual-install coverage used the pinned shared-slot contract; set FM_STANDALONE_CALM_SHIP to check one"
  fi
}

test_working_spaceship_modes_and_selection() {
  local fixture out output_file status version
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi Calm working-spaceship test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi
  version=$(node -p "require('$PI_PACKAGE_DIR/package.json').version")
  record_pi_version_evidence "$version" "Pi Calm working-spaceship assumptions"

  fixture="$TMP_ROOT/working-spaceship"
  mkdir -p "$fixture/home/config" "$fixture/lib" "$fixture/node_modules/@earendil-works"
  cp "$EXT" "$fixture/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$fixture/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$fixture/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$fixture/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$fixture/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$fixture/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$fixture/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$fixture/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$fixture/lib/fm-async-exec.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/lib/fm-operational-input.ts"
  ln -s "$PI_PACKAGE_DIR" "$fixture/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$PI_PACKAGE_DIR/node_modules/@earendil-works/pi-tui" "$fixture/node_modules/@earendil-works/pi-tui"
  ln -s "$PI_PACKAGE_DIR/node_modules/typebox" "$fixture/node_modules/typebox"
  printf '%s\n' '{"type":"module"}' >"$fixture/package.json"
  printf '%s\n' on >"$fixture/home/config/calm"
  printf '%s\n' spaceship >"$fixture/home/config/calm-ship"

  # The harness is attached to a group command instead of being wrapped in
  # $(...): stock macOS Bash 3.2 lexes a heredoc body nested in a command
  # substitution as shell text, so a prose apostrophe there opens shell
  # quoting and an unbalanced parenthesis can end the substitution early.
  # Every other node harness in this file already uses this shape.
  output_file="$fixture/node-output"
  (cd "$fixture" && EXT="$fixture/fm-calm.ts" FM_HOME="$fixture/home" PI_PACKAGE_DIR="$PI_PACKAGE_DIR" node --input-type=module) >"$output_file" 2>&1 <<'JS'
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const packageRoot = process.env.PI_PACKAGE_DIR;
const [{ initTheme, theme }, { setCapabilities }] = await Promise.all([
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/theme/theme.js`).href),
  import(pathToFileURL(`${packageRoot}/node_modules/@earendil-works/pi-tui/dist/index.js`).href),
]);
initTheme("dark");
setCapabilities({ images: null, trueColor: true, hyperlinks: false });

const spaceship = await import(
  `${pathToFileURL(`${process.cwd()}/lib/fm-calm-working-spaceship.ts`).href}?ship=${Date.now()}`
);
const {
  CALM_WORKING_SPACESHIP_TICK_MS,
  CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_PHASE,
  CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE,
  CALM_WORKING_SPACESHIP_WORKING_PHASES_PER_TICK,
  CALM_WORKING_SPACESHIP_TICKS_PER_MOVE,
  CALM_WORKING_SPACESHIP_SETTLE_EASE_MOVES,
  CALM_WORKING_SPACESHIP_PRESENCE_REFRESH_TICKS,
  CALM_WORKING_SPACESHIP_PRESENCE_MARKER_GAP,
  CALM_WORKING_SPACESHIP_PRESENCE_DRIFT_TICKS_PER_MOVE,
  createCalmWorkingSpaceshipAnimation,
  createCalmWorkingSpaceshipWidget,
  readCalmPresenceMarkerCount,
} = spaceship;
const boatModule = await import(
  `${pathToFileURL(`${process.cwd()}/lib/fm-calm-working-ship.ts`).href}?boat=${Date.now()}`
);
// The working-row widget slot the boat module owns because it is shared with the
// standalone Pi Calm extension. The spaceship must install under this same slot.
const boatKey = boatModule.CALM_WORKING_SHIP_WIDGET_KEY;
const BOAT_HULL = "\u2572\u2581\u2581\u2581\u2571";

const ESC = "\u001b";
const strip = (text) => text.replace(new RegExp(`${ESC}\\[[0-9;]*m`, "g"), "");
const check = (condition, message) => {
  if (!condition) throw new Error(message);
};
const SAUCER_IDLE = "(|)";
const HULL = "|^|";
const WARP = "=( * )";
// Idle is a two-row pose (saucer over hull, both three cells wide, so the hull
// centers directly beneath the saucer); the warp is single-row on row 0.
const saucerColumn = (frame) => strip(frame[0]).indexOf(SAUCER_IDLE);
const hullColumn = (frame) => strip(frame[1]).indexOf(HULL);
const warpColumn = (frame) => strip(frame[0]).indexOf(WARP);
// Presence-mark marker columns, read off the rendered row exactly as a viewer sees
// them: every `>` cell index in the plain text of the row, left to right.
const presenceColumns = (row) => {
  const plain = strip(row);
  const columns = [];
  for (let index = 0; index < plain.length; index += 1) {
    if (plain[index] === ">") columns.push(index);
  }
  return columns;
};

// Cadence contract: a 220ms tick, an idle drift of one column per ~1.3-1.8s, a
// two-phase star step per tick while working, one column of cruise every fourth tick
// (880ms per column), and a bounded settle ease back into the drift.
check(CALM_WORKING_SPACESHIP_TICK_MS === 220, `unexpected tick period ${CALM_WORKING_SPACESHIP_TICK_MS}`);
check(
  CALM_WORKING_SPACESHIP_WORKING_PHASES_PER_TICK === 2,
  `working twinkle is not two phases per tick: ${CALM_WORKING_SPACESHIP_WORKING_PHASES_PER_TICK}`,
);
check(
  CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_PHASE === 6,
  `idle twinkle is not one phase per 6 ticks: ${CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_PHASE}`,
);
check(
  CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE >= 6 && CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE <= 8,
  `idle drift is not one column per ~6-8 ticks: ${CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE}`,
);
check(
  CALM_WORKING_SPACESHIP_SETTLE_EASE_MOVES >= 2,
  `settle ease of ${CALM_WORKING_SPACESHIP_SETTLE_EASE_MOVES} moves is not a bounded transition`,
);
check(
  CALM_WORKING_SPACESHIP_TICKS_PER_MOVE === 4,
  `cruise is not one column per four ticks: ${CALM_WORKING_SPACESHIP_TICKS_PER_MOVE}`,
);
check(
  CALM_WORKING_SPACESHIP_TICK_MS * CALM_WORKING_SPACESHIP_TICKS_PER_MOVE === 880,
  "the cruise cadence is not 880ms per column",
);
// The presence read is deliberately slow, and its band drifts on its own cadence
// rather than in lockstep with the saucer.
check(
  CALM_WORKING_SPACESHIP_PRESENCE_REFRESH_TICKS * CALM_WORKING_SPACESHIP_TICK_MS >= 10000,
  `the presence read is not a slow tick: ${CALM_WORKING_SPACESHIP_PRESENCE_REFRESH_TICKS * CALM_WORKING_SPACESHIP_TICK_MS}ms`,
);
check(
  CALM_WORKING_SPACESHIP_PRESENCE_MARKER_GAP >= 1,
  "the presence markers are not spread out",
);
check(
  CALM_WORKING_SPACESHIP_PRESENCE_DRIFT_TICKS_PER_MOVE * CALM_WORKING_SPACESHIP_TICK_MS >= 2000,
  "the presence band drifts faster than about once every 2 seconds",
);
check(
  CALM_WORKING_SPACESHIP_PRESENCE_DRIFT_TICKS_PER_MOVE % CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE !== 0,
  "the presence band drifts in lockstep with the saucer",
);

// --- Idle: continuous left-to-right marquee drift in the preserved pose -----------
{
  const animation = createCalmWorkingSpaceshipAnimation();
  const first = animation.render(44); // idle span 41
  check(first.length === 2, "idle first frame did not render two rows");
  check(saucerColumn(first) === 0, `idle saucer did not start at the left edge: ${saucerColumn(first)}`);
  check(strip(first[0]).includes(SAUCER_IDLE), "idle pose lost the `(|)` saucer");
  check(strip(first[1]).includes(HULL), "idle pose lost the `|^|` hull");
  check(hullColumn(first) - saucerColumn(first) === 0, `hull is not centered under the saucer: saucer ${saucerColumn(first)} hull ${hullColumn(first)}`);
  const saucerField = strip(first[0]).replace(SAUCER_IDLE, "");
  check(!saucerField.includes("*"), "saucer row still rendered star glyphs");
  check(saucerField.includes("."), "saucer row lost its dots-only fill");
  // The starfield is an asymmetric unit, so a phase step SLIDES the stars left
  // instead of just inverting them in place: the stars visibly move past the ship.

  // One column per IDLE_TICKS_PER_MOVE ticks, always left to right, wrapping back to
  // the left edge after the right edge, and never leaving the track.
  const drift = createCalmWorkingSpaceshipAnimation();
  drift.render(44);
  const moves = [];
  let last = drift.position();
  for (let step = 1; step <= CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE * 100; step += 1) {
    drift.tick();
    const column = drift.position();
    if (column !== last) {
      const delta = last === 41 && column === 0 ? 1 : column - last;
      moves.push({ step, column, delta });
      last = column;
    }
  }
  check(moves.length >= 99, `idle drift moved only ${moves.length} columns in 700 ticks`);
  check(
    moves.every((move) => move.step % CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE === 0),
    `idle drift lost its one-column-per-${CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE}-ticks cadence: ${JSON.stringify(moves.slice(0, 5))}`,
  );
  check(
    moves.every((move) => move.delta === 1),
    "idle drift reversed, stalled, or moved more than one column per move",
  );
  check(
    moves.some((move) => move.column === 0 && move.step > 1),
    "idle drift never wrapped from the right edge back to the left edge",
  );
  // The first sweep walks monotonically to the right edge before wrapping.
  const columns = moves.map((move) => move.column);
  const wrapIndex = columns.indexOf(0);
  check(wrapIndex > 0, "idle drift wrapped too early");
  const sweep = columns.slice(0, wrapIndex);
  check(
    sweep.every((column, index) => column === index + 1),
    `idle sweep was not a monotonic left-to-right walk: ${sweep.join(",")}`,
  );
  check(sweep[sweep.length - 1] === 41, `idle sweep did not reach the right edge: ${sweep[sweep.length - 1]}`);
  for (const move of moves) {
    check(move.column >= 0 && move.column <= 41, `idle drift left its track: column ${move.column}`);
  }

  // Idle star cadence: exactly one phase step per 6 ticks, none before that.
  const idle = createCalmWorkingSpaceshipAnimation();
  idle.render(44);
  const startPhase = idle.starPhase();
  for (let step = 1; step <= 5; step += 1) {
    idle.tick();
    check(
      idle.starPhase() === startPhase,
      `idle star phase advanced after ${step} ticks instead of 6`,
    );
  }
  idle.tick();
  check(
    idle.starPhase() === (startPhase + 1) % 4,
    `idle star phase did not advance on the 6th tick: ${idle.starPhase()}`,
  );
  for (let cycle = 0; cycle < 3; cycle += 1) {
    const before = idle.starPhase();
    for (let step = 1; step <= 6; step += 1) idle.tick();
    check(idle.starPhase() === (before + 1) % 4, "idle twinkle lost its one-phase-per-6-ticks cadence");
  }
  // The idle hull row is the star twinkle, not warp streaks.
  const starRow = strip(idle.render(44)[1]).replace(HULL, "");
  check(starRow.includes("*"), "idle hull row rendered no star glyphs");
  check(starRow.includes("."), "idle hull row rendered no dot glyphs");
  check(!starRow.includes("-"), "idle hull row rendered warp streak glyphs");
}

// --- Idle presence markers: one `>` per working worker, right-aligned, drifting -----
{
  const animation = createCalmWorkingSpaceshipAnimation();
  animation.setPresenceMarkers(4);
  const frame = animation.render(44);
  const columns = presenceColumns(frame[0]);
  check(frame.length === 2, "presence markers did not keep the two-row resting pose");
  check(columns.length === 4, `expected one marker per live worker, saw ${columns.length}`);
  check(columns[0] > 20, `the presence band is not on the right side of the row: first at ${columns[0]}`);
  check(
    columns.every((column, index) => index === 0 || column - columns[index - 1] === CALM_WORKING_SPACESHIP_PRESENCE_MARKER_GAP + 1),
    `the presence markers are not spread evenly: ${columns.join(",")}`,
  );
  check(columns[columns.length - 1] === 43, `the band is not anchored to the right edge: last at ${columns[columns.length - 1]}`);
  // The saucer's row keeps its quiet dots-only fill wherever no marker rides it.
  const field = strip(frame[0]).replace(SAUCER_IDLE, "").replace(/>/g, "");
  check(field.includes(".") && !field.includes("*"), "the presence row lost its dots-only fill");
  // A working run renders no presence markers: the band is idle-only.
  animation.setWorking(true);
  const warp = animation.render(44);
  check(warp.length === 1 && presenceColumns(warp[0]).length === 0, "the warp row drew idle presence markers");
  animation.setWorking(false);
}
{
  // The band advances one column every PRESENCE_DRIFT_TICKS_PER_MOVE ticks, always to
  // the right, wrapping across the full width rather than stalling at the edge.
  const band = createCalmWorkingSpaceshipAnimation();
  band.setPresenceMarkers(2);
  const start = presenceColumns(band.render(44)[0]);
  check(JSON.stringify(start) === JSON.stringify([40, 43]), `the band did not start at the right edge: ${start.join(",")}`);
  const shiftRight = (columns) => columns.map((column) => (column + 1) % 44).sort((left, right) => left - right);
  let moves = 0;
  let wrapped = false;
  let previous = start;
  for (let step = 1; step <= CALM_WORKING_SPACESHIP_PRESENCE_DRIFT_TICKS_PER_MOVE * 60; step += 1) {
    band.tick();
    const columns = presenceColumns(band.render(44)[0]);
    if (JSON.stringify(columns) === JSON.stringify(previous)) continue;
    check(
      step % CALM_WORKING_SPACESHIP_PRESENCE_DRIFT_TICKS_PER_MOVE === 0,
      `the band left its ${CALM_WORKING_SPACESHIP_PRESENCE_DRIFT_TICKS_PER_MOVE}-tick cadence at step ${step}`,
    );
    check(
      JSON.stringify(columns) === JSON.stringify(shiftRight(previous)),
      `the band did not advance exactly one column right, wrapping at the edge: ${previous.join(",")} -> ${columns.join(",")}`,
    );
    if (columns[0] === 0) wrapped = true;
    moves += 1;
    previous = columns;
  }
  check(moves >= 50, `the band advanced only ${moves} columns across 600 ticks`);
  check(wrapped, "the band never wrapped from the right edge back to the left");
}
{
  // The saucer always passes in front of a marker it crosses: drawn last, it hides the
  // marker cell rather than being drawn behind it.
  const overlap = createCalmWorkingSpaceshipAnimation();
  overlap.setPresenceMarkers(2);
  const narrowFrame = overlap.render(4);
  check(narrowFrame.length === 2, "a narrow presence row lost the two-row resting pose");
  check(strip(narrowFrame[0])[0] === "(", `the saucer did not draw in front of the marker band: ${strip(narrowFrame[0])}`);
  check(presenceColumns(narrowFrame[0]).length === 1, "the overlapping marker was still drawn over the saucer");
}
{
  // A row too narrow for every marker keeps the rightmost ones and drops the rest.
  const fits = createCalmWorkingSpaceshipAnimation();
  fits.setPresenceMarkers(4);
  const fitsColumns = presenceColumns(fits.render(14)[0]);
  check(
    JSON.stringify(fitsColumns) === JSON.stringify([4, 7, 10, 13]),
    `a row that fits every marker did not keep them all: ${fitsColumns.join(",")}`,
  );
  // Width 8 keeps the rightmost three of four markers. The first frame leaves the
  // saucer over columns 0-2, so it covers the leftmost kept cell at column 1 and the
  // two drawn cells are the last two kept states, in order.
  const narrow = createCalmWorkingSpaceshipAnimation();
  narrow.setPresenceMarkers(4);
  const frame = narrow.render(8);
  const columns = presenceColumns(frame[0]);
  check(
    JSON.stringify(columns) === JSON.stringify([4, 7]),
    `a narrow row dropped the wrong markers: ${columns.join(",")}`,
  );
  // A home with nothing running draws no markers at all.
  const empty = createCalmWorkingSpaceshipAnimation();
  empty.setPresenceMarkers(0);
  check(presenceColumns(empty.render(44)[0]).length === 0, "an empty marker list drew markers");
}

// --- Presence reader: cheap reads of the home's own state records ----------------
{
  const stateDir = `${process.cwd()}/presence-state`;
  mkdirSync(stateDir, { recursive: true });
  writeFileSync(`${stateDir}/alpha.meta`, "id=alpha\n");
  writeFileSync(`${stateDir}/alpha.status`, "working [at=1]: doing the work\n");
  writeFileSync(`${stateDir}/bravo.meta`, "id=bravo\n");
  writeFileSync(`${stateDir}/bravo.status`, "needs-decision [key=shape] [at=2]: which shape\n");
  writeFileSync(`${stateDir}/charlie.meta`, "id=charlie\n");
  writeFileSync(`${stateDir}/charlie.status`, "blocked [at=3]: waiting on a login\n");
  writeFileSync(`${stateDir}/delta.meta`, "id=delta\n");
  writeFileSync(`${stateDir}/delta.status`, "failed [at=4]: the build broke\n");
  writeFileSync(`${stateDir}/echo.meta`, "id=echo\n");
  writeFileSync(`${stateDir}/echo.status`, "done [at=5]: PR checks green\n");
  writeFileSync(`${stateDir}/foxtrot.meta`, "id=foxtrot\n");
  writeFileSync(`${stateDir}/foxtrot.status`, "paused [at=6]: waiting for the upstream PR\n");
  writeFileSync(`${stateDir}/golf.meta`, "id=golf\n");
  writeFileSync(`${stateDir}/hindu.status`, "working [at=7]: a log with no metadata\n");

  check(
    readCalmPresenceMarkerCount(stateDir) === 4,
    `the presence reader misclassified live work: saw ${readCalmPresenceMarkerCount(stateDir)} of four`,
  );
  // The public surface is the reader alone, so each status keyword is pinned through it
  // on an isolated one-worker state directory.
  let solo = 0;
  const classify = (line) => {
    solo += 1;
    const soloDir = `${process.cwd()}/presence-solo-${solo}`;
    mkdirSync(soloDir, { recursive: true });
    writeFileSync(`${soloDir}/solo.meta`, "id=solo\n");
    writeFileSync(`${soloDir}/solo.status`, line);
    return readCalmPresenceMarkerCount(soloDir) === 1 ? "live" : "inactive";
  };
  // The documented vocabulary: working, blocked, needs-decision, and failed are on the
  // go; done, paused, and note are not; an unknown prefix is not.
  check(classify("working [at=1]: going\n") === "live", "a working worker should draw a marker");
  check(
    classify("needs-decision [key=x] [at=1]: waiting\n") === "live",
    "a worker waiting on a decision should draw a marker",
  );
  check(classify("blocked [at=1]: stuck\n") === "live", "a blocked worker should draw a marker");
  check(classify("failed [at=1]: broke\n") === "live", "a failed worker should draw a marker");
  check(classify("done [at=1]: landed\n") === "inactive", "a concluded worker should draw no marker");
  check(classify("paused [at=1]: held\n") === "inactive", "a paused worker should draw no marker");
  check(classify("note [at=1]: just a note\n") === "inactive", "a note should draw no marker");
  check(classify("parked [at=1]: elsewhere\n") === "inactive", "an unknown prefix should draw no marker");
  // Supervisor annotations sit past the crew's newest event, so a live crew keeps its
  // marker after firstmate answers a decision.
  check(
    classify(
      "working [at=1]: implementing\nneeds-decision [key=api] [at=2]: which shape?\nresolved [key=api] [at=3]: answered: use the existing shape\n",
    ) === "live",
    "a resolved annotation dropped a live worker's marker",
  );
  check(
    classify(
      "working [at=1]: implementing\nthe shape is settled now\nresolved [key=api] [at=2]: answered: use the existing shape\n",
    ) === "live",
    "continuation prose hid a live worker's declaration",
  );
  check(
    classify("done [at=1]: landed\ncaptain-held [key=x] [at=2]: held for the captain\n") === "inactive",
    "a captain-held annotation revived a concluded worker's marker",
  );
  // An unbracketed corr token sits in the head the repo's status parser strips, so
  // neither direction falls through to an older declaration.
  check(
    classify("working [at=1]: implementing\ndone corr=0123456789abcdef [key=api]: shipped\n") === "inactive",
    "a concluded worker with an unbracketed corr token kept a mark",
  );
  check(
    classify("done [at=1]: shipped\nworking corr=0123456789abcdef: resumed\n") === "live",
    "a resumed worker with an unbracketed corr token lost its mark",
  );
  // A bare legacy free-text line is the newest crew event too, so a concluded worker
  // does not keep a mark behind it.
  check(
    classify("working [at=1]: implementing\nmerged\n") === "inactive",
    "a legacy free-text line did not close a live worker's mark",
  );
  const previousCaptainRe = process.env.FM_CAPTAIN_RE;
  process.env.FM_CAPTAIN_RE = "handed-off";
  try {
    check(
      classify("working [at=1]: implementing\nhanded-off\n") === "inactive",
      "a configured legacy free-text token did not close a live worker's mark",
    );
  } finally {
    if (previousCaptainRe === undefined) delete process.env.FM_CAPTAIN_RE;
    else process.env.FM_CAPTAIN_RE = previousCaptainRe;
  }
  // The supervisor annotation verbs are configurable, so neither override can become
  // the newest crew event and drop a live worker.
  const previousResolveVerb = process.env.FM_CLASSIFY_RESOLVE_VERB;
  process.env.FM_CLASSIFY_RESOLVE_VERB = "answered";
  try {
    check(
      classify(
        "working [at=1]: implementing\nneeds-decision [key=api] [at=2]: which shape?\nanswered [key=api] [at=3]: use the existing shape\n",
      ) === "live",
      "a configured resolve verb dropped a live worker's marker",
    );
  } finally {
    if (previousResolveVerb === undefined) delete process.env.FM_CLASSIFY_RESOLVE_VERB;
    else process.env.FM_CLASSIFY_RESOLVE_VERB = previousResolveVerb;
  }
  const previousHeldVerb = process.env.FM_CLASSIFY_CAPTAIN_HELD_VERB;
  process.env.FM_CLASSIFY_CAPTAIN_HELD_VERB = "held";
  try {
    check(
      classify("working [at=1]: implementing\nheld [key=api] [at=2]: held for the captain\n") === "live",
      "a configured captain-held verb dropped a live worker's marker",
    );
  } finally {
    if (previousHeldVerb === undefined) delete process.env.FM_CLASSIFY_CAPTAIN_HELD_VERB;
    else process.env.FM_CLASSIFY_CAPTAIN_HELD_VERB = previousHeldVerb;
  }
  // The bounded window falls back to the whole log when its tail holds no event, so an
  // older live declaration still shows through a wall of prose and annotations.
  const buried = `${process.cwd()}/presence-buried-state`;
  mkdirSync(buried, { recursive: true });
  writeFileSync(`${buried}/solo.meta`, "id=solo\n");
  writeFileSync(
    `${buried}/solo.status`,
    `working [at=1]: implementing\n${Array.from({ length: 250 }, (_, index) => `continuation prose ${index}`).join("\n")}\nresolved [key=api] [at=2]: answered\n`,
  );
  check(
    readCalmPresenceMarkerCount(buried) === 1,
    "the reader did not fall back to the whole log when the bounded tail held no event",
  );
  check(
    readCalmPresenceMarkerCount(`${process.cwd()}/no-such-state`) === 0,
    "a missing state directory did not yield an empty marker count",
  );
}

// --- Working: single-row compact warp sprite, faster twinkle, streaks stream left --
{
  const animation = createCalmWorkingSpaceshipAnimation();
  animation.render(44);
  animation.setWorking(true);
  check(animation.isWorking(), "setWorking(true) did not enter the working mode");
  const thinking = animation.render(44);
  check(thinking.length === 1, `warp did not collapse to a single row: ${thinking.length} rows`);
  check(warpColumn(thinking) === 0, `warp sprite did not start at the current column: ${warpColumn(thinking)}`);
  check(strip(thinking[0]).startsWith(WARP), `warp sprite is not the compact =( * ) saucer: ${strip(thinking[0]).slice(0, 8)}`);
  const thinkingRow = strip(thinking[0]).replace(WARP, "");
  check(!thinkingRow.includes("*"), "warp field still rendered idle star glyphs");
  check(thinkingRow.includes("-"), "warp field rendered no warp streak glyphs");

  // Working cadence: the star phase advances exactly two steps per tick.
  const phaseBefore = animation.starPhase();
  animation.tick();
  check(
    animation.starPhase() === (phaseBefore + 2) % 4,
    `working star phase did not advance two steps per tick: ${animation.starPhase()}`,
  );
  for (let step = 0; step < 12; step += 1) animation.tick();
  check(
    animation.starPhase() === (phaseBefore + 2 * 13) % 4,
    "working star cadence drifted from two phases per tick",
  );

  // Warp streaks stream left: with no movement tick in between, the glyph that sat
  // two columns to the right now sits at this column.
  const fresh = createCalmWorkingSpaceshipAnimation();
  fresh.setWorking(true);
  const before = fresh.render(44)[0];
  fresh.tick(); // ticks=1: phase +2, no movement (moves land on every 4th tick)
  const after = fresh.render(44)[0];
  check(warpColumn(after) === warpColumn(before), "a non-movement tick moved the sprite");
  for (let column = 7; column <= 41; column += 1) {
    const bareBefore = strip(before);
    const bareAfter = strip(after);
    check(
      bareAfter[column] === bareBefore[column + 2],
      `streaks did not stream left at column ${column}: ${bareBefore[column + 2]} became ${bareAfter[column]}`,
    );
  }

  // Continuous marquee sweep: the working saucer keeps moving right one column per
  // move across the full track, wraps from the right edge back to the left edge, and
  // never parks.
  const cruiser = createCalmWorkingSpaceshipAnimation();
  cruiser.setWorking(true);
  cruiser.render(44); // warp span 38
  const swept = [];
  let last = cruiser.position();
  for (let step = 1; step <= 4 * 100; step += 1) {
    cruiser.tick();
    cruiser.render(44);
    const column = cruiser.position();
    if (column === last) continue;
    swept.push({ step, column, delta: last === 38 && column === 0 ? 1 : column - last });
    last = column;
  }
  check(swept.length >= 99, `working sweep moved only ${swept.length} columns in 400 ticks`);
  check(
    swept.every((move) => move.step % CALM_WORKING_SPACESHIP_TICKS_PER_MOVE === 0),
    `working sweep lost its one-column-per-${CALM_WORKING_SPACESHIP_TICKS_PER_MOVE}-ticks cadence: ${JSON.stringify(swept.slice(0, 5))}`,
  );
  check(
    swept.every((move) => move.delta === 1),
    "working sweep reversed, stalled, or moved more than one column per move",
  );
  check(
    swept.some((move) => move.column === 0 && move.step > 1),
    "working sweep never wrapped from the right edge back to the left edge",
  );
  // The first sweep walks monotonically to the right edge before wrapping.
  const sweptColumns = swept.map((move) => move.column);
  const workingWrapIndex = sweptColumns.indexOf(0);
  check(workingWrapIndex > 0, "working sweep wrapped too early");
  check(
    sweptColumns.slice(0, workingWrapIndex).every((column, index) => column === index + 1),
    "working sweep was not a monotonic left-to-right walk",
  );
  check(
    sweptColumns[workingWrapIndex - 1] === 38,
    `working sweep did not reach the right edge before wrapping: ${sweptColumns[workingWrapIndex - 1]}`,
  );
  for (const move of swept) {
    check(move.column >= 0 && move.column <= 38, `working sweep left its track: column ${move.column}`);
  }
  // The sweep bound also holds on a narrow track: it wraps within the span.
  const narrow = createCalmWorkingSpaceshipAnimation();
  narrow.setWorking(true);
  narrow.render(8); // warp span 2
  const narrowColumns = [];
  for (let step = 0; step < 40; step += 1) {
    narrow.tick();
    narrow.render(8);
    narrowColumns.push(narrow.position());
    check(narrow.position() >= 0 && narrow.position() <= 2, `narrow cruise exceeded its span: ${narrow.position()}`);
  }
  check(
    narrowColumns.some((column) => column === 0) && narrowColumns.some((column) => column === 2),
    `narrow sweep did not cover the full 0..2 span: ${narrowColumns.join(",")}`,
  );
  // Below the warp sprite's width, warp degrades to the bare streak field.
  const tiny = createCalmWorkingSpaceshipAnimation();
  tiny.setWorking(true);
  const tinyFrame = tiny.render(5);
  check(tinyFrame.length === 1, "width-5 warp fallback did not render a single row");
  check(strip(tinyFrame[0]).length === 5, "width-5 warp fallback was not a bare field row");
}

// --- Settle: eased pace transition back into the idle drift ------------------------
{
  const animation = createCalmWorkingSpaceshipAnimation();
  animation.setWorking(true);
  animation.render(44);
  for (let step = 0; step < 4 * 30; step += 1) {
    animation.tick();
    animation.render(44);
  }
  const cruiseColumn = animation.position();
  check(cruiseColumn === 30, `settle setup did not sweep to the expected column: ${cruiseColumn}`);

  animation.setWorking(false);
  check(!animation.isWorking(), "settle did not leave the working mode");
  check(animation.isGliding(), "settle did not start the pace ease");
  const relaxed = animation.render(44);
  check(relaxed.length === 2, `settled sprite did not relax to the two-row rest pose: ${relaxed.length} rows`);
  check(strip(relaxed[0]).includes(SAUCER_IDLE) && strip(relaxed[1]).includes(HULL), "settled sprite lost the two-row rest pose");
  check(saucerColumn(relaxed) === cruiseColumn, "settle teleported the saucer to a different column");

  // The ease keeps moving one column per move at graduated intervals (the cruise pace,
  // then one tick longer per move) until it reaches the drift pace, never teleporting.
  const gaps = [];
  let last = animation.position();
  let lastStep = 0;
  let driftReached = -1;
  for (let step = 1; step <= 40; step += 1) {
    animation.tick();
    const column = animation.position();
    check(column >= 0 && column <= 41, `settled drift left its track: column ${column}`);
    if (column === last) continue;
    const gap = step - lastStep;
    gaps.push(gap);
    check(
      Math.abs(column - last) === 1 || (last === 41 && column === 0),
      `settle ease teleported: ${last} became ${column}`,
    );
    if (gaps.length > CALM_WORKING_SPACESHIP_SETTLE_EASE_MOVES) {
      check(gap === CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE, "post-ease drift lost its cadence");
      if (driftReached < 0) driftReached = step;
    }
    last = column;
    lastStep = step;
  }
  check(driftReached > 0, "settle never reached the drift pace");
  const easeBound =
    CALM_WORKING_SPACESHIP_SETTLE_EASE_MOVES * (CALM_WORKING_SPACESHIP_TICKS_PER_MOVE + CALM_WORKING_SPACESHIP_SETTLE_EASE_MOVES) + 1;
  check(
    driftReached <= easeBound,
    `settle ease took ${driftReached} ticks, beyond its bounded window of ${easeBound}`,
  );
  check(
    gaps[0] === CALM_WORKING_SPACESHIP_TICKS_PER_MOVE,
    `first eased move did not continue at the cruise pace: gap ${gaps[0]}`,
  );
  check(!animation.isGliding(), "settle ease did not end once the drift pace was reached");

  // Stars are back at the idle cadence from the settle frame onward, not the fast one.
  const glider = createCalmWorkingSpaceshipAnimation();
  glider.setWorking(true);
  glider.render(44);
  for (let step = 0; step < 4 * 30; step += 1) {
    glider.tick();
    glider.render(44);
  }
  glider.setWorking(false);
  let previous = glider.starPhase();
  let phaseSteps = 0;
  for (let step = 0; step < 30; step += 1) {
    glider.tick();
    if (glider.starPhase() !== previous) phaseSteps += 1;
    previous = glider.starPhase();
  }
  check(
    phaseSteps === Math.floor(30 / CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_PHASE),
    `settled stars advanced ${phaseSteps} times in 30 ticks, not the slow idle cadence`,
  );
}

// --- Freeze/resume across hide/show, including mid-drift and mid-warp -------------
{
  const tui = { requestRender() {} };
  // Mid-warp: the cruise resumes from the frozen column.
  const animation = createCalmWorkingSpaceshipAnimation();
  animation.setWorking(true);
  animation.render(44);
  for (let step = 0; step < 4 * 6; step += 1) {
    animation.tick();
    animation.render(44);
  }
  const frozenColumn = animation.position();
  const frozenPhase = animation.starPhase();
  check(frozenColumn > 0 && frozenColumn < 38, `freeze setup did not freeze mid-sweep: ${frozenColumn}`);

  const first = createCalmWorkingSpaceshipWidget(tui, animation);
  check(
    first.render(44).length === 1 && animation.position() === frozenColumn,
    "binding a widget moved the frozen saucer",
  );
  first.dispose();
  check(animation.position() === frozenColumn, "dispose changed the frozen column");
  check(animation.starPhase() === frozenPhase, "dispose changed the frozen star phase");

  const resumed = createCalmWorkingSpaceshipWidget(tui, animation);
  resumed.render(44);
  check(
    animation.position() === frozenColumn && animation.starPhase() === frozenPhase,
    "resume first frame left frozen state",
  );
  for (let step = 0; step < 4; step += 1) animation.tick();
  check(
    animation.position() === frozenColumn + 1,
    `post-resume cruise did not continue from the frozen column: ${animation.position()}`,
  );
  resumed.dispose();

  // Mid-drift: the marquee sweep resumes from its last rendered frame.
  const drifter = createCalmWorkingSpaceshipAnimation();
  drifter.render(44);
  for (let step = 0; step < CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE * 5; step += 1) drifter.tick();
  const midDrift = drifter.position();
  const midDriftPhase = drifter.starPhase();
  check(midDrift === 5, "mid-drift freeze setup failed");
  const paused = createCalmWorkingSpaceshipWidget(tui, drifter);
  check(paused.render(44).length === 2, "mid-drift resume lost the two-row pose");
  paused.dispose();
  check(drifter.position() === midDrift, "hide moved the mid-drift column");
  check(drifter.starPhase() === midDriftPhase, "hide changed the mid-drift phase");
  const again = createCalmWorkingSpaceshipWidget(tui, drifter);
  again.render(44);
  check(drifter.position() === midDrift, "resume advanced the drift without a tick");
  for (let step = 1; step <= CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE; step += 1) {
    drifter.tick();
    check(
      drifter.position() === midDrift || drifter.position() === midDrift + 1,
      "resumed drift jumped columns",
    );
  }
  check(
    drifter.position() === midDrift + 1,
    "resumed drift did not continue within one drift interval",
  );
  again.dispose();

  // Mid-ease: a hide during the settle ease resumes the graduated pace, not a jump.
  const settler = createCalmWorkingSpaceshipAnimation();
  settler.setWorking(true);
  settler.render(44);
  for (let step = 0; step < 4 * 30; step += 1) {
    settler.tick();
    settler.render(44);
  }
  settler.setWorking(false);
  settler.tick();
  settler.render(44);
  check(settler.isGliding(), "mid-ease hide setup failed");
  const midEase = settler.position();
  const pausedEase = createCalmWorkingSpaceshipWidget(tui, settler);
  pausedEase.dispose();
  check(settler.position() === midEase && settler.isGliding(), "hide changed the mid-ease state");
  const resumedEase = createCalmWorkingSpaceshipWidget(tui, settler);
  resumedEase.render(44);
  check(settler.position() === midEase, "resume advanced the ease without a tick");
  // The first eased move was already one tick into its cruise-pace gap; it completes
  // three ticks later, exactly where the eased countdown left off.
  for (let step = 1; step <= CALM_WORKING_SPACESHIP_TICKS_PER_MOVE - 1; step += 1) settler.tick();
  check(settler.position() === midEase + 1, "resumed ease did not continue its graduated pace");
  resumedEase.dispose();

  // Unpainted timer ticks must not leak into logical state.
  const realSetInterval = globalThis.setInterval;
  const realClearInterval = globalThis.clearInterval;
  const callbacks = [];
  const handles = new Set();
  globalThis.setInterval = (callback) => {
    callbacks.push(callback);
    const handle = { unref() {} };
    handles.add(handle);
    return handle;
  };
  globalThis.clearInterval = (handle) => {
    handles.delete(handle);
  };
  try {
    const parked = createCalmWorkingSpaceshipAnimation();
    const widget = createCalmWorkingSpaceshipWidget(tui, parked);
    widget.render(44);
    for (let step = 0; step < 8; step += 1) callbacks[callbacks.length - 1]();
    widget.dispose();
    check(handles.size === 0, "disposing the widget left its timer scheduled");
    check(
      parked.position() === 0 && parked.starPhase() === 0,
      "unpainted ticks leaked into the frozen idle state",
    );
  } finally {
    globalThis.setInterval = realSetInterval;
    globalThis.clearInterval = realClearInterval;
  }
}

// --- Presence source: read at install and on the slow tick, never per frame -------
{
  const realSetInterval = globalThis.setInterval;
  const realClearInterval = globalThis.clearInterval;
  const callbacks = [];
  const handles = new Set();
  globalThis.setInterval = (callback) => {
    callbacks.push(callback);
    const handle = { unref() {} };
    handles.add(handle);
    return handle;
  };
  globalThis.clearInterval = (handle) => {
    handles.delete(handle);
  };
  const tick = () => callbacks[callbacks.length - 1]();
  try {
    let calls = 0;
    const source = () => {
      calls += 1;
      return 1;
    };
    const presenceTui = { requestRender() {} };
    const animation = createCalmWorkingSpaceshipAnimation();
    const widget = createCalmWorkingSpaceshipWidget(presenceTui, animation, source);
    check(calls === 1, `the source was not read once at install: saw ${calls} reads`);
    const installed = widget.render(44);
    widget.render(44);
    widget.render(44);
    check(calls === 1, `drawing a frame read the state again: saw ${calls} reads`);
    check(presenceColumns(installed[0]).length === 1, "the markers read at install were not drawn on the idle banner");
    for (let step = 1; step < CALM_WORKING_SPACESHIP_PRESENCE_REFRESH_TICKS; step += 1) tick();
    check(
      calls === 1,
      `the source was read before ${CALM_WORKING_SPACESHIP_PRESENCE_REFRESH_TICKS} ticks: saw ${calls} reads`,
    );
    tick();
    check(
      calls === 2,
      `the source was not refreshed on tick ${CALM_WORKING_SPACESHIP_PRESENCE_REFRESH_TICKS}: saw ${calls} reads`,
    );
    // A source that fails must not break the banner or lose the markers it already had.
    let failNow = false;
    const flaky = () => {
      if (failNow) throw new Error("state read failed");
      return 1;
    };
    const guarded = createCalmWorkingSpaceshipAnimation();
    const guardedWidget = createCalmWorkingSpaceshipWidget(presenceTui, guarded, flaky);
    failNow = true;
    for (let step = 0; step < CALM_WORKING_SPACESHIP_PRESENCE_REFRESH_TICKS; step += 1) tick();
    check(
      presenceColumns(guardedWidget.render(44)[0]).length === 1,
      "a failed state read dropped the markers the banner already had",
    );
    // A disposed widget stops reading the state altogether.
    widget.dispose();
    guardedWidget.dispose();
    check(handles.size === 0, "disposing a presence-backed widget left its timer scheduled");
    check(calls === 2, `a disposed widget read the state again: saw ${calls} reads`);
  } finally {
    globalThis.setInterval = realSetInterval;
    globalThis.clearInterval = realClearInterval;
  }
}

// --- Resize clamps, visible and hidden --------------------------------------------
{
  const animation = createCalmWorkingSpaceshipAnimation();
  animation.setWorking(true);
  animation.render(44);
  for (let step = 0; step < 4 * 30; step += 1) {
    animation.tick();
    animation.render(44);
  }
  check(animation.position() === 30, `resize setup did not sweep to the expected column: ${animation.position()}`);

  // Shrink while sweeping: clamp immediately, then the sweep continues within the
  // narrowed track and wraps marquee-style at the new right edge.
  const shrunk = animation.render(24); // warp span 18
  check(animation.position() === 18, `shrink did not clamp the track immediately: ${animation.position()}`);
  check(shrunk.length === 1, "shrunk warp frame did not stay a single row");
  check(strip(shrunk[0]).length === 24, `shrunk warp row was ${strip(shrunk[0]).length} cells instead of 24`);
  const shrunkColumns = [];
  for (let step = 0; step < 4 * 10; step += 1) {
    animation.tick();
    animation.render(24);
    check(animation.position() >= 0 && animation.position() <= 18, "shrunk sweep left its track");
    shrunkColumns.push(animation.position());
  }
  check(
    shrunkColumns.some((column) => column === 0) && shrunkColumns.some((column) => column === 18),
    `shrunk sweep did not wrap across the full 0..18 span: ${shrunkColumns.slice(0, 12).join(",")}`,
  );
  const shrunkLanding = animation.position();

  // Grow while hidden must not invent movement either.
  animation.clampToWidth(60);
  check(animation.position() === shrunkLanding, `hidden grow moved the saucer: ${animation.position()}`);
  animation.render(60);
  for (let step = 0; step < 4 * 30; step += 1) {
    animation.tick();
    animation.render(60);
    check(animation.position() >= 0 && animation.position() <= 54, "grown sweep left its track");
  }
  check(animation.position() > shrunkLanding, `grown sweep did not advance: ${animation.position()}`);

  // Shrink while idle clamps the drifting saucer into the new track without a jump,
  // and the marquee sweep then wraps within the narrowed track.
  const idle = createCalmWorkingSpaceshipAnimation();
  idle.render(44);
  for (let step = 0; step < CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE * 10; step += 1) idle.tick();
  check(idle.position() === 10, "idle resize setup did not drift");
  idle.clampToWidth(13); // idle span 10 (the saucer chevron is 3 cells wide)
  check(idle.position() === 10, "hidden idle resize did not clamp into the new track");
  const clampedIdle = idle.render(13);
  check(
    clampedIdle.length === 2 && strip(clampedIdle[0]).includes(SAUCER_IDLE) && strip(clampedIdle[1]).includes(HULL),
    "clamped idle pose lost the two-row saucer over hull",
  );
  const bareNarrow = createCalmWorkingSpaceshipAnimation();
  check(
    JSON.stringify(bareNarrow.render(1)) === JSON.stringify(["\u001b[34m*\u001b[39m"]),
    "width-1 fallback did not render one star cell",
  );
  // At the saucer width and one above it the full two-row pose still fits; only
  // below the three-cell saucer does the row collapse to the bare starfield.
  const fullNarrow = createCalmWorkingSpaceshipAnimation();
  const fullNarrowFrame = fullNarrow.render(4);
  check(
    fullNarrowFrame.length === 2 &&
      strip(fullNarrowFrame[0]).includes(SAUCER_IDLE) &&
      strip(fullNarrowFrame[1]).includes(HULL),
    "width-4 idle did not keep the two-row saucer over hull",
  );
  idle.render(13);
  let wrapped = false;
  for (let step = 0; step < CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE * 12; step += 1) {
    idle.tick();
    idle.render(13);
    check(idle.position() >= 0 && idle.position() <= 10, `clamped drift left its track: ${idle.position()}`);
    if (idle.position() === 0) wrapped = true;
  }
  check(wrapped, "clamped drift did not wrap within the narrowed track");
}

// --- reset() and instance independence --------------------------------------------
{
  const left = createCalmWorkingSpaceshipAnimation();
  const right = createCalmWorkingSpaceshipAnimation();
  left.setWorking(true);
  left.render(44);
  right.render(44);
  for (let step = 0; step < 4 * 3; step += 1) left.tick();
  check(left.position() === 3 && right.position() === 0, "separate animations leaked motion state");
  left.reset();
  check(
    left.position() === 0 && left.starPhase() === 0 && !left.isWorking() && !left.isGliding(),
    "reset() did not restore the left-edge pose and idle mode",
  );
  const afterReset = left.render(44);
  check(afterReset.length === 2, "reset() first frame lost the two-row rest pose");
  check(strip(afterReset[0]).includes(SAUCER_IDLE) && strip(afterReset[1]).includes(HULL), "reset() first frame lost the saucer over hull");
}

// --- Selection and lifecycle wiring through the Calm extension --------------------
const realSetInterval = globalThis.setInterval;
const realClearInterval = globalThis.clearInterval;
let liveTimers = 0;
globalThis.setInterval = (...args) => {
  liveTimers += 1;
  return realSetInterval(...args);
};
globalThis.clearInterval = (timer) => {
  if (timer !== undefined) liveTimers -= 1;
  return realClearInterval(timer);
};

const sessionWrites = [];
const handlers = new Map();
let calmCommand;
const pi = {
  events: { emit() {}, on() {} },
  on(event, handler) {
    const existing = handlers.get(event) ?? [];
    existing.push(handler);
    handlers.set(event, existing);
  },
  registerCommand(name, command) {
    if (name === "calm") calmCommand = command;
  },
  registerEntryRenderer() {},
  registerTool() {},
  getAllTools() {
    return [];
  },
  appendEntry: (...args) => sessionWrites.push(["appendEntry", ...args]),
  sendMessage: (...args) => sessionWrites.push(["sendMessage", ...args]),
  sendUserMessage: (...args) => sessionWrites.push(["sendUserMessage", ...args]),
  setSessionName: (...args) => sessionWrites.push(["setSessionName", ...args]),
};
const extension = await import(`${pathToFileURL(process.env.EXT).href}?spaceship=${Date.now()}`);
extension.default(pi);
check(!!calmCommand, "Calm command was not registered");
for (const event of ["session_start", "agent_start", "agent_settled", "session_shutdown"]) {
  check(handlers.has(event), `Calm did not register a ${event} handler`);
}

let renderRequests = 0;
const tui = { requestRender: () => { renderRequests += 1; } };
const ui = {
  workingVisible: [],
  visibilityCalls: 0,
  widgetOps: [],
  widgets: new Map(),
  setWorkingVisible(visible) {
    this.visibilityCalls += 1;
    this.workingVisible.push(visible);
  },
  // Mirrors Pi's documented widget contract: the previous component under a key is
  // disposed before a replacement is installed, and clearing disposes it too.
  setWidget(key, content, options) {
    const existing = this.widgets.get(key);
    if (existing?.dispose) existing.dispose();
    this.widgets.delete(key);
    this.widgetOps.push({
      key,
      action: content === undefined ? "clear" : "set",
      placement: options?.placement,
    });
    if (content === undefined) return;
    this.widgets.set(key, typeof content === "function" ? content(tui, theme) : content);
  },
  getEditorText: () => "",
  getToolsExpanded: () => false,
  onTerminalInput: () => () => {},
  setHiddenThinkingLabel() {},
  setStatus() {},
  setToolsExpanded() {},
  notify() {},
  theme,
};
const ctx = { ui };
const fire = async (event, payload = {}) => {
  for (const handler of handlers.get(event) ?? []) await handler(payload, ctx);
};
const reset = () => {
  ui.workingVisible.length = 0;
  ui.widgetOps.length = 0;
  ui.visibilityCalls = 0;
};
const widgetOf = (key) => ui.widgets.get(key);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// config/calm-ship=spaceship installs the ambient banner at session_start, while no
// run is under way: the saucer is present for the session and drifts in its two-row
// resting pose, replacing Pi's stock working row for that whole time.
await fire("session_start", { reason: "startup" });
check(
  ui.widgetOps.length === 1 && ui.widgetOps[0].key === boatKey && ui.widgetOps[0].action === "set",
  `session_start did not install exactly one spaceship banner in the shared slot: ${JSON.stringify(ui.widgetOps)}`,
);
check(liveTimers === 1, `the idle banner kept ${liveTimers} animation timers instead of one`);
check(
  ui.workingVisible[ui.workingVisible.length - 1] === false,
  "the idle banner did not hide Pi's stock working row",
);
const idleFrame = widgetOf(boatKey).render(44);
check(idleFrame.length === 2, "the idle banner lost its two-row resting pose");
check(strip(idleFrame[0]).includes(SAUCER_IDLE), "the idle banner lost the `(|)` saucer");
check(strip(idleFrame[1]).includes(HULL), "the idle banner lost the `|^|` hull");
{
  // The banner is genuinely drifting while idle, not parked on the first frame.
  const before = saucerColumn(widgetOf(boatKey).render(44));
  await sleep(CALM_WORKING_SPACESHIP_TICK_MS * CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE * 2 + 60);
  const after = saucerColumn(widgetOf(boatKey).render(44));
  check(after !== before, `the idle banner stopped drifting: ${before} -> ${after}`);
}

// A run start switches the same banner into warp; it does not churn the widget.
reset();
await fire("agent_start");
check(ui.widgetOps.length === 0, `run start churned the spaceship widget: ${JSON.stringify(ui.widgetOps)}`);
check(liveTimers === 1, `the spaceship run kept ${liveTimers} animation timers instead of one`);
check(
  ui.visibilityCalls === 0,
  `the run start churned Pi's stock working row visibility ${ui.visibilityCalls} times`,
);
const workingFrame = widgetOf(boatKey).render(44);
check(workingFrame.length === 1, "the spaceship run did not render the single-row warp sprite");
check(strip(workingFrame[0]).includes(WARP), "the spaceship run lost the compact warp sprite");

// The cruise is driven by the module's own tick clock, and every tick requests a repaint.
const beforeCruise = warpColumn(widgetOf(boatKey).render(44));
await sleep(CALM_WORKING_SPACESHIP_TICK_MS * CALM_WORKING_SPACESHIP_TICKS_PER_MOVE * 4 + 60);
const afterCruise = warpColumn(widgetOf(boatKey).render(44));
check(afterCruise > beforeCruise, `the working sprite did not cruise right: ${beforeCruise} -> ${afterCruise}`);
check(renderRequests > 0, "the spaceship timer never requested a repaint");

// A settle eases the banner back into the idle drift instead of removing it.
reset();
await fire("agent_settled");
check(ui.widgetOps.length === 0, `the settle removed the ambient banner: ${JSON.stringify(ui.widgetOps)}`);
check(liveTimers === 1, `the settle left ${liveTimers} animation timers`);
await sleep(
  CALM_WORKING_SPACESHIP_TICK_MS *
    (CALM_WORKING_SPACESHIP_TICKS_PER_MOVE + CALM_WORKING_SPACESHIP_SETTLE_EASE_MOVES * 8) +
    60,
);
const settled = widgetOf(boatKey).render(44);
check(settled.length === 2, "the settled banner did not relax to the two-row resting pose");
check(strip(settled[0]).includes(SAUCER_IDLE), "the settled banner lost the `(|)` saucer");
{
  const settledColumn = saucerColumn(settled);
  check(settledColumn >= 0 && settledColumn <= 41, `the settled drift left its track: ${settledColumn}`);
  await sleep(CALM_WORKING_SPACESHIP_TICK_MS * CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE + 60);
  const driftingColumn = saucerColumn(widgetOf(boatKey).render(44));
  check(driftingColumn !== settledColumn, `the settled banner stopped drifting: ${settledColumn} -> ${driftingColumn}`);
}

// Dual install: the standalone Pi Calm extension's boat lives in the same slot, so a
// home that loads both Calms renders exactly one animation. A presentation another
// extension installed is left alone rather than fought over.
let standaloneDisposed = false;
const standaloneWidget = {
  render: () => ["standalone boat"],
  dispose: () => { standaloneDisposed = true; },
};
ui.setWidget(boatKey, () => standaloneWidget);
reset();
await fire("agent_start");
check(liveTimers === 0, `the stepped-aside banner kept ${liveTimers} animation timers`);
const renderedDualInstallWidgets = [...ui.widgets.values()].map((widget) => widget.render(44));
check(
  !standaloneDisposed &&
    renderedDualInstallWidgets.length === 1 &&
    renderedDualInstallWidgets[0][0] === "standalone boat",
  `a dual Calm install rendered ${renderedDualInstallWidgets.length} working widgets instead of one, and clearing the other extension's widget was ${standaloneDisposed}`,
);
await fire("agent_settled");
check(ui.widgets.size === 1, "the settle cleared the other extension's working widget");
// The standalone boat's own settle clears the shared slot. The ambient spaceship does
// not reclaim it mid-session, so the banner stays absent for the rest of the session.
ui.setWidget(boatKey, undefined);
check(
  !ui.widgets.has(boatKey) && liveTimers === 0,
  `the spaceship reclaimed the shared slot mid-session after the standalone boat settled: ${liveTimers} timers`,
);
reset();
await fire("agent_start");
check(
  !ui.widgets.has(boatKey) && liveTimers === 0,
  `a later run reinstated the spaceship after the standalone boat settled: ${liveTimers} timers`,
);
await fire("agent_settled");
check(
  !ui.widgets.has(boatKey) && liveTimers === 0,
  `the later settle reinstated the spaceship after the standalone boat settled: ${liveTimers} timers`,
);
// Toggling Calm off and back on while the standalone boat owns the slot reinstates the
// spaceship mid-session: the narrowed dual-install claim is "next session start or when
// Calm is turned back on", not "next session start only".
standaloneDisposed = false;
ui.setWidget(boatKey, () => standaloneWidget);
reset();
await calmCommand.handler("", ctx);
check(
  ui.widgetOps.length === 0 && !standaloneDisposed,
  `toggling Calm off while the standalone boat owned the slot touched the shared widget: ${JSON.stringify(ui.widgetOps)}`,
);
reset();
await calmCommand.handler("", ctx);
check(
  ui.widgetOps.length === 1 && ui.widgetOps[0].key === boatKey && ui.widgetOps[0].action === "set",
  `toggling Calm on while the standalone boat owned the slot did not re-apply the spaceship banner: ${JSON.stringify(ui.widgetOps)}`,
);
check(standaloneDisposed, "toggling Calm on did not dispose the standalone boat");
check(
  ui.widgets.size === 1 && strip(widgetOf(boatKey).render(44)[0]).includes(SAUCER_IDLE),
  "toggling Calm on did not install the spaceship banner in the shared slot",
);
check(liveTimers === 1, `toggling Calm on while the standalone boat owned the slot left ${liveTimers} timers`);
check(
  ui.workingVisible[ui.workingVisible.length - 1] === false,
  "toggling Calm on while the standalone boat owned the slot did not hide Pi's stock working row",
);
// A fresh session reinstates the selected presentation under that one slot.
reset();
await fire("session_start", { reason: "new" });
check(
  ui.widgets.size === 1 && strip(widgetOf(boatKey).render(44)[0]).includes(SAUCER_IDLE),
  "a fresh session did not reinstate the selected spaceship banner",
);

// Toggling Calm off clears the banner and its timer; toggling it back on restores it.
reset();
await calmCommand.handler("", ctx);
check(
  ui.widgetOps.length === 1 && ui.widgetOps[0].key === boatKey && ui.widgetOps[0].action === "clear",
  `toggling Calm off did not clear the spaceship widget: ${JSON.stringify(ui.widgetOps)}`,
);
check(liveTimers === 0, `toggling Calm off left ${liveTimers} timers`);
check(
  ui.workingVisible[ui.workingVisible.length - 1] === true,
  "toggling Calm off did not restore Pi's stock working row",
);
reset();
await calmCommand.handler("", ctx);
check(
  ui.widgetOps.length === 1 && ui.widgetOps[0].key === boatKey && ui.widgetOps[0].action === "set",
  "toggling Calm on did not restore the spaceship widget",
);
check(liveTimers === 1, `toggling Calm on left ${liveTimers} timers`);
check(
  ui.workingVisible[ui.workingVisible.length - 1] === false,
  "toggling Calm on did not hide Pi's stock working row",
);

// The banner is session-scoped: a shutdown clears the installed widget, stops its
// timer, and restores Pi's stock working row so the next session starts clean, whether
// or not a run was under way.
for (const reason of ["quit", "reload", "new", "resume", "fork"]) {
  reset();
  await fire("agent_start");
  check(ui.widgets.has(boatKey), `session_shutdown(${reason}) setup did not show the widget`);
  check(liveTimers === 1, `session_shutdown(${reason}) setup left ${liveTimers} animation timers`);
  reset();
  await fire("session_shutdown", { reason });
  check(liveTimers === 0, `session_shutdown(${reason}) left ${liveTimers} animation timers`);
  check(ui.widgets.size === 0, `session_shutdown(${reason}) left a residual widget`);
  check(
    ui.widgetOps.length === 1 && ui.widgetOps[0].key === boatKey && ui.widgetOps[0].action === "clear",
    `session_shutdown(${reason}) did not clear the widget: ${JSON.stringify(ui.widgetOps)}`,
  );
  check(
    ui.workingVisible[ui.workingVisible.length - 1] === true,
    `session_shutdown(${reason}) did not restore Pi's stock working row`,
  );
}

// Turning Calm off across a session boundary must not strand the widget: shutdown
// still clears it, and the next session leaves Pi's stock working row alone.
reset();
await fire("session_start", { reason: "startup" });
await fire("agent_start");
check(ui.widgets.has(boatKey), "the Calm-off setup did not show the widget");
reset();
writeFileSync(`${process.env.FM_HOME}/config/calm`, "off\n");
await fire("session_shutdown", { reason: "new" });
check(liveTimers === 0 && ui.widgets.size === 0, "shutdown on the way to Calm off left the widget installed");
check(
  ui.workingVisible[ui.workingVisible.length - 1] === true,
  "shutdown on the way to Calm off did not restore Pi's stock working row",
);
reset();
await fire("session_start", { reason: "new" });
check(liveTimers === 0 && !ui.widgets.has(boatKey), "a Calm-off session restored the spaceship widget");
await fire("agent_start");
check(liveTimers === 0 && !ui.widgets.has(boatKey), "a Calm-off run installed the spaceship widget");
await fire("agent_settled");
writeFileSync(`${process.env.FM_HOME}/config/calm`, "on\n");

// Anything other than "spaceship" in config/calm-ship keeps the boat, and a fresh
// session re-reads the selection.
reset();
writeFileSync(`${process.env.FM_HOME}/config/calm-ship`, "yacht\n");
await fire("session_start", { reason: "new" });
check(liveTimers === 0 && ui.widgets.size === 0, "a boat session installed a widget while idle");
await fire("agent_start");
check(liveTimers === 1, "the boat selection did not start the animation");
check(
  strip(widgetOf(boatKey).render(44).join("\n")).includes(BOAT_HULL),
  "a non-spaceship config/calm-ship did not select the boat",
);
await fire("agent_settled");
check(liveTimers === 0 && ui.widgets.size === 0, "the boat cycle after a selection change did not clean up");

// Re-selecting spaceship restores the ambient banner for the next session, and a
// mid-run config/calm-ship edit takes effect at the next session_start, not at a
// /calm toggle.
reset();
writeFileSync(`${process.env.FM_HOME}/config/calm-ship`, "spaceship\n");
await fire("session_start", { reason: "new" });
check(
  liveTimers === 1 && strip(widgetOf(boatKey).render(44)[0]).includes(SAUCER_IDLE),
  "an idle spaceship session did not install the drifting banner",
);
await fire("agent_start");
check(
  strip(widgetOf(boatKey).render(44)[0]).includes(WARP),
  "re-selecting spaceship did not put the banner into warp for the run",
);
writeFileSync(`${process.env.FM_HOME}/config/calm-ship`, "yacht\n");
await calmCommand.handler("", ctx);
await calmCommand.handler("", ctx);
check(
  strip(widgetOf(boatKey).render(44)[0]).includes(WARP),
  "a /calm toggle re-read config/calm-ship instead of leaving it for session_start",
);
await fire("agent_settled");
check(
  liveTimers === 1 && strip(widgetOf(boatKey).render(44)[0]).includes(SAUCER_IDLE),
  "the settled banner did not return to the idle drift",
);
reset();
await fire("session_start", { reason: "new" });
await fire("agent_start");
check(
  strip(widgetOf(boatKey).render(44).join("\n")).includes(BOAT_HULL),
  "the next session_start did not re-read the boat selection",
);
await fire("agent_settled");
check(liveTimers === 0 && ui.widgets.size === 0, "the re-read boat cycle did not clean up");

// An absent config/calm-ship keeps the boat default too.
reset();
rmSync(`${process.env.FM_HOME}/config/calm-ship`, { force: true });
await fire("session_start", { reason: "new" });
check(liveTimers === 0 && ui.widgets.size === 0, "the absent selection left a stale widget");
await fire("agent_start");
check(
  strip(widgetOf(boatKey).render(44).join("\n")).includes(BOAT_HULL),
  "an absent config/calm-ship did not keep the boat default",
);
await fire("agent_settled");
check(liveTimers === 0 && ui.widgets.size === 0, "the default-boat cycle did not clean up");

// The idle banner draws its presence markers from this home's own durable records:
// one `>` per worker whose recorded work is on the go, read once when the banner is
// installed. A concluded worker and a paused worker stay off it.
reset();
writeFileSync(`${process.env.FM_HOME}/config/calm-ship`, "spaceship\n");
mkdirSync(`${process.env.FM_HOME}/state`, { recursive: true });
for (const [id, line] of [
  ["alpha", "working [at=1]: doing the work\n"],
  ["bravo", "needs-decision [key=shape] [at=2]: which shape\n"],
  ["charlie", "done [at=3]: PR checks green\n"],
  ["delta", "paused [at=4]: waiting on the upstream pull request\n"],
  [
    "echo",
    "working [at=5]: implementing\nneeds-decision [key=api] [at=6]: which shape?\nresolved [key=api] [at=7]: answered: use the existing shape\n",
  ],
]) {
  writeFileSync(`${process.env.FM_HOME}/state/${id}.meta`, `id=${id}\n`);
  writeFileSync(`${process.env.FM_HOME}/state/${id}.status`, line);
}
await fire("session_start", { reason: "new" });
const presenceFrame = widgetOf(boatKey).render(44);
const wiredColumns = presenceColumns(presenceFrame[0]);
check(
  wiredColumns.length === 3,
  `the home's state records produced ${wiredColumns.length} presence markers instead of one per live worker`,
);
// FM_STATE_OVERRIDE moves the records: the banner reads the override directory, not
// the home's own state directory.
const previousStateOverride = process.env.FM_STATE_OVERRIDE;
const overrideState = `${process.cwd()}/presence-override-state`;
mkdirSync(overrideState, { recursive: true });
writeFileSync(`${overrideState}/hotel.meta`, "id=hotel\n");
writeFileSync(`${overrideState}/hotel.status`, "blocked [at=8]: stuck on a login\n");
process.env.FM_STATE_OVERRIDE = overrideState;
await fire("session_shutdown", { reason: "new" });
reset();
await fire("session_start", { reason: "new" });
check(
  presenceColumns(widgetOf(boatKey).render(44)[0]).length === 1,
  "the banner did not read its markers from FM_STATE_OVERRIDE",
);
if (previousStateOverride === undefined) delete process.env.FM_STATE_OVERRIDE;
else process.env.FM_STATE_OVERRIDE = previousStateOverride;
rmSync(overrideState, { recursive: true, force: true });
// A home with nothing running shows the bare banner.
await fire("session_shutdown", { reason: "new" });
rmSync(`${process.env.FM_HOME}/state`, { recursive: true, force: true });
reset();
await fire("session_start", { reason: "new" });
check(
  presenceColumns(widgetOf(boatKey).render(44)[0]).length === 0,
  "a home with nothing running did not show the bare banner",
);
check(
  strip(widgetOf(boatKey).render(44)[0]).includes(SAUCER_IDLE),
  "the empty presence case lost the saucer",
);
await fire("session_shutdown", { reason: "new" });
check(liveTimers === 0 && ui.widgets.size === 0, "the presence-marker sessions did not clean up");

globalThis.setInterval = realSetInterval;
globalThis.clearInterval = realClearInterval;
JS
  status=$?
  out=$(cat "$output_file")
  [ "$status" -eq 0 ] || fail "Pi Calm working-spaceship checks failed: $out"
  [ -z "$out" ] || fail "Pi Calm working-spaceship test printed output: $out"
  pass "Pi Calm spaceship variant drifts slowly left to right across the banner in the two-row resting pose, the three-cell (|) saucer directly over the three-cell |^| hull, with a starfield that slides left past it and a marquee wrap at the right edge; warps as the single-row compact =( * ) saucer sweeping continuously across the full track at one column per 880ms with a two-phase-per-tick streak field, never parking while thinking; eases back into the drift within its bounded settle window without teleporting; freezes and resumes across hide/show including mid-drift and mid-warp; clamps visible and hidden resizes; degrades to a bare streak field when narrow; draws one drifting > presence marker per live worker in the home on its idle top row, from the home's own state records read on a slow tick rather than per frame, with a bare banner when nothing is running; installs as an ambient banner under the shared Calm working-row slot while config/calm-ship names spaceship, so a dual Calm install still shows one animation, and is present while idle; drives its mode from the run signal and clears on session shutdown; and keeps the boat, run-scoped, for every other value"
}

# The rendered-DOM assertions below depend on a real browser, so the render step
# itself is the part that fails for reasons that have nothing to do with Calm.
# This pins that guard with real processes and no browser: one clean render, one
# that only succeeds after Chrome's start-up flake, and one that never renders
# and must report enough to tell a Chrome failure apart from a Pi export change.
test_export_dom_render_guard() {
  local dir source_file out_file report

  dir="$TMP_ROOT/render-guard"
  mkdir -p "$dir"
  source_file="$dir/export.html"
  out_file="$dir/dom.html"
  printf '<html><body>export</body></html>\n' >"$source_file"

  cat >"$dir/chrome-ok" <<'SH'
#!/bin/sh
case "${1:-}" in --version) echo "FakeChrome 1.2.3"; exit 0 ;; esac
echo attempt >>"$FM_FAKE_CHROME_ATTEMPTS"
printf '<html><head></head><body>export</body></html>\n'
SH
  cat >"$dir/chrome-flaky" <<'SH'
#!/bin/sh
case "${1:-}" in --version) echo "FakeChrome 1.2.3"; exit 0 ;; esac
echo attempt >>"$FM_FAKE_CHROME_ATTEMPTS"
if [ "$(wc -l <"$FM_FAKE_CHROME_ATTEMPTS")" -lt 3 ]; then
  echo "fake chrome start-up crashed" >&2
  exit 1
fi
printf '<html><head></head><body>export</body></html>\n'
SH
  cat >"$dir/chrome-broken" <<'SH'
#!/bin/sh
case "${1:-}" in --version) echo "FakeChrome 1.2.3"; exit 0 ;; esac
echo attempt >>"$FM_FAKE_CHROME_ATTEMPTS"
echo "FAKE_CHROME_STARTUP_MARKER" >&2
exit 9
SH
  cat >"$dir/chrome-hang" <<'SH'
#!/bin/sh
case "${1:-}" in --version) echo "FakeChrome 1.2.3"; exit 0 ;; esac
echo attempt >>"$FM_FAKE_CHROME_ATTEMPTS"
printf '<html><head></head><body>export'
exec sleep 30
SH
  chmod +x "$dir/chrome-ok" "$dir/chrome-flaky" "$dir/chrome-broken" "$dir/chrome-hang"

  : >"$dir/attempts-ok"
  FM_FAKE_CHROME_ATTEMPTS="$dir/attempts-ok" \
    render_export_dom "$dir/chrome-ok" "$source_file" "$out_file" 9.9.9 >"$dir/report-ok" \
    || fail "render_export_dom rejected a Chrome that dumped a complete DOM"
  grep -Fq '</html>' "$out_file" || fail "render_export_dom did not leave the rendered DOM behind"
  [ "$(wc -l <"$dir/attempts-ok")" -eq 1 ] \
    || fail "render_export_dom retried a Chrome that had already rendered the DOM"
  [ ! -s "$dir/report-ok" ] || fail "render_export_dom reported a diagnostic for a successful render"

  : >"$dir/attempts-flaky"
  : >"$out_file"
  FM_FAKE_CHROME_ATTEMPTS="$dir/attempts-flaky" \
    render_export_dom "$dir/chrome-flaky" "$source_file" "$out_file" 9.9.9 >"$dir/report-flaky" \
    || fail "render_export_dom gave up on a Chrome that renders after a start-up failure"
  grep -Fq '</html>' "$out_file" || fail "a retried render left no DOM behind"
  [ "$(wc -l <"$dir/attempts-flaky")" -eq 3 ] \
    || fail "render_export_dom did not retry the failed Chrome start-ups exactly"

  : >"$dir/attempts-broken"
  : >"$out_file"
  if FM_FAKE_CHROME_ATTEMPTS="$dir/attempts-broken" \
    render_export_dom "$dir/chrome-broken" "$source_file" "$out_file" 9.9.9 >"$dir/report-broken"
  then
    fail "render_export_dom accepted a Chrome that never rendered the DOM"
  fi
  [ "$(wc -l <"$dir/attempts-broken")" -eq 3 ] \
    || fail "render_export_dom did not exhaust its bounded retries before failing"
  report=$(cat "$dir/report-broken")
  assert_contains "$report" "$dir/chrome-broken" "the render failure did not name the Chrome binary it used"
  assert_contains "$report" "FakeChrome 1.2.3" "the render failure did not name the Chrome version it used"
  assert_contains "$report" "pi=9.9.9" "the render failure did not name the installed Pi version"
  assert_contains "$report" "exit=9" "the render failure did not report Chrome's exit status"
  assert_contains "$report" "timed_out=no" "the render failure did not report that Chrome exited on its own"
  assert_contains "$report" "FAKE_CHROME_STARTUP_MARKER" "the render failure discarded Chrome's own diagnostic"

  : >"$dir/attempts-hang"
  : >"$out_file"
  if FM_FAKE_CHROME_ATTEMPTS="$dir/attempts-hang" FM_CHROME_RENDER_WAIT_TICKS=3 \
    render_export_dom "$dir/chrome-hang" "$source_file" "$out_file" 9.9.9 >"$dir/report-hang"
  then
    fail "render_export_dom accepted a Chrome that never finished the DOM"
  fi
  [ "$(wc -l <"$dir/attempts-hang")" -eq 3 ] \
    || fail "render_export_dom did not exhaust its bounded retries on a Chrome that never finished"
  report=$(cat "$dir/report-hang")
  assert_contains "$report" "timed_out=yes" \
    "the render failure reported its own kill signal without saying the attempt was timed out"

  pass "the rendered-export-DOM guard renders in one pass, retries a bounded number of Chrome start-up failures, and reports the Chrome binary, Chrome version, Pi version, exit status, and Chrome diagnostic when every attempt fails"
}

test_interactive_terminal_e2e() {
  local project config home session_file export_file export_dom default_snapshot expanded_snapshot hidden_snapshot active_before_snapshot active_hidden_snapshot export_snapshot export_settled_snapshot restored_snapshot working_snapshot working_response_snapshot restarted_snapshot resumed_restored_snapshot hash_before hash_after now version chrome chrome_report active_wait active_screen_wait boat_frame_one boat_frame_two boat_resized_snapshot boat_focus_snapshot boat_cleared_snapshot boat_hull_line boat_sail_line boat_column_one boat_column_two boat_line boat_color_snapshot boat_color_line boat_water_snapshot boat_water_line boat_water_first boat_water_changed boat_narrow_snapshot boat_freeze_snapshot boat_resume_snapshot boat_freeze_column boat_freeze_sail boat_resume_column boat_resume_sail
  if ! command -v pi >/dev/null 2>&1 || ! command -v tmux >/dev/null 2>&1; then
    echo "skip: pi or tmux not found for Pi calm interactive E2E"
    return 0
  fi
  version=$(pi --version 2>/dev/null || true)
  record_pi_version_evidence "$version" "Pi calm interactive E2E"

  project="$TMP_ROOT/e2e-project"
  config="$TMP_ROOT/e2e-config"
  home="$TMP_ROOT/e2e-home"
  session_file="$TMP_ROOT/calm-session.jsonl"
  export_file="$TMP_ROOT/calm-export.html"
  export_dom="$TMP_ROOT/calm-export-dom.html"
  default_snapshot="$TMP_ROOT/default.txt"
  expanded_snapshot="$TMP_ROOT/expanded.txt"
  hidden_snapshot="$TMP_ROOT/hidden.txt"
  active_before_snapshot="$TMP_ROOT/active-before.txt"
  active_hidden_snapshot="$TMP_ROOT/active-hidden.txt"
  export_snapshot="$TMP_ROOT/export.txt"
  export_settled_snapshot="$TMP_ROOT/export-settled.txt"
  restored_snapshot="$TMP_ROOT/restored.txt"
  working_snapshot="$TMP_ROOT/working.txt"
  working_response_snapshot="$TMP_ROOT/working-response.txt"
  boat_frame_one="$TMP_ROOT/boat-frame-one.txt"
  boat_frame_two="$TMP_ROOT/boat-frame-two.txt"
  boat_resized_snapshot="$TMP_ROOT/boat-resized.txt"
  boat_focus_snapshot="$TMP_ROOT/boat-focus.txt"
  boat_cleared_snapshot="$TMP_ROOT/boat-cleared.txt"
  boat_color_snapshot="$TMP_ROOT/boat-color.txt"
  boat_water_snapshot="$TMP_ROOT/boat-water.txt"
  boat_narrow_snapshot="$TMP_ROOT/boat-narrow.txt"
  boat_freeze_snapshot="$TMP_ROOT/boat-freeze.txt"
  boat_resume_snapshot="$TMP_ROOT/boat-resume.txt"
  restarted_snapshot="$TMP_ROOT/restarted.txt"
  resumed_restored_snapshot="$TMP_ROOT/resumed-restored.txt"
  mkdir -p "$project/.pi/extensions/lib" "$project/bin" "$project/state" "$config" "$home/config"
  fm_git_init_commit "$project"
  : > "$project/AGENTS.md"
  cp "$EXT" "$project/.pi/extensions/fm-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$project/.pi/extensions/lib/fm-calm-assistant-layout.ts"
  cp "$PRESERVATION" "$project/.pi/extensions/lib/fm-calm-preservation.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$project/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
  cp "$PENDING_OPERATIONAL_LAYOUT" "$project/.pi/extensions/lib/fm-calm-pending-operational-layout.ts"
  cp "$VISIBILITY" "$project/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$WORKING_SHIP" "$project/.pi/extensions/lib/fm-calm-working-ship.ts"
  cp "$WORKING_SHIP_SPRITE" "$project/.pi/extensions/lib/fm-calm-working-ship-sprite.ts"
  cp "$WORKING_SPACESHIP" "$project/.pi/extensions/lib/fm-calm-working-spaceship.ts"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$project/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$project/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-native-contract.ts" "$project/.pi/extensions/lib/fm-native-contract.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$project/.pi/extensions/lib/fm-async-exec.ts"
  cp "$WATCH_EXT" "$project/.pi/extensions/fm-primary-pi-watch.ts"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$project/.pi/extensions/fm-primary-turnend-guard.ts"
  cp \
    "$ROOT/bin/fm-sessionstart-run.sh" \
    "$ROOT/bin/fm-sessionstart-nudge.sh" \
    "$ROOT/bin/fm-primary-scope-lib.sh" \
    "$ROOT/bin/fm-gate-refuse-lib.sh" \
    "$ROOT/bin/fm-operational-input.sh" \
    "$project/bin/"
  # The real digest is out of scope here: this lab is about how Calm RENDERS the
  # session-open message and whether it keeps its operational provenance, not
  # about what session start reports. A stub keeps the run tier's real routing
  # and the extension's real encoding in the path without dragging a whole
  # fleet home into a rendering test.
  cat >"$project/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
printf 'CALM_E2E_SESSION_START_DIGEST\n'
exit 0
SH
  chmod +x "$project/bin/"*.sh
  cat >"$project/.pi/extensions/fm-calm-e2e-inject.ts" <<'TS'
import {
  type AssistantMessage,
  createAssistantMessageEventStream,
} from "@earendil-works/pi-ai";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { encodeFirstmateOperationalInput } from "./lib/fm-operational-input.ts";

export default function (pi: ExtensionAPI): void {
  pi.registerProvider("calm-e2e", {
    baseUrl: "http://127.0.0.1/unused",
    apiKey: "test-only",
    api: "calm-e2e-api",
    models: [
      {
        id: "delayed",
        name: "Delayed Calm working-row fixture",
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 4096,
        maxTokens: 128,
      },
      {
        id: "delayed-boat",
        name: "Long-delay Calm working-ship fixture",
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 4096,
        maxTokens: 128,
      },
      {
        id: "operational-error",
        name: "Calm gapless operational-row fixture",
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 4096,
        maxTokens: 128,
      },
    ],
    streamSimple(model, _context, options) {
      const stream = createAssistantMessageEventStream();
      const output: AssistantMessage = {
        role: "assistant",
        content: [],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: {
          input: 0,
          output: 0,
          cacheRead: 0,
          cacheWrite: 0,
          totalTokens: 0,
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
        },
        stopReason: "stop",
        timestamp: Date.now(),
      };
      void (async () => {
        if (model.id === "operational-error") {
          await new Promise((resolve) => setTimeout(resolve, 25));
          output.stopReason = "error";
          output.errorMessage = "CALM_OPERATIONAL_E2E_ERROR";
          stream.push({ type: "error", reason: "error", error: output });
          stream.end();
          return;
        }
        // Wake as soon as the run is aborted so Escape settles the turn promptly.
        await new Promise<void>((resolve) => {
          const timer = setTimeout(resolve, model.id === "delayed-boat" ? 90000 : 1500);
          options?.signal?.addEventListener(
            "abort",
            () => {
              clearTimeout(timer);
              resolve();
            },
            { once: true },
          );
        });
        if (options?.signal?.aborted) {
          output.stopReason = "aborted";
          stream.push({ type: "error", reason: "aborted", error: output });
          stream.end();
          return;
        }
        stream.push({ type: "start", partial: output });
        const block = { type: "text" as const, text: "" };
        output.content.push(block);
        stream.push({ type: "text_start", contentIndex: 0, partial: output });
        block.text = "CALM_WORKING_E2E_RESPONSE";
        stream.push({ type: "text_delta", contentIndex: 0, delta: block.text, partial: output });
        stream.push({ type: "text_end", contentIndex: 0, content: block.text, partial: output });
        stream.push({ type: "done", reason: "stop", message: output });
        stream.end();
      })();
      return stream;
    },
  });

  pi.registerCommand("calm-diagnostic-e2e", {
    description: "Add the Calm transient diagnostic fixture.",
    handler: async (_args, ctx) => {
      ctx.ui.notify("CALM_TRANSIENT_DIAGNOSTIC", "warning");
    },
  });
  pi.registerCommand("calm-inject-e2e", {
    description: "Inject one current Calm operational kind.",
    handler: async (args, ctx) => {
      const fixtures = new Map([
        ["watcher", "CURRENT_WATCHER_E2E /tmp/active-probe.status"],
        ["turn-end-guard", "CURRENT_TURN_END_E2E"],
        ["away-supervisor", "CURRENT_AWAY_E2E"],
        ["from-firstmate", "corr=0123456789abcdef CURRENT_FROM_FIRSTMATE_E2E"],
        ["launch-brief", "CURRENT_LAUNCH_BRIEF_E2E"],
      ] as const);
      const kind = args.trim() as Parameters<typeof encodeFirstmateOperationalInput>[0];
      const body = fixtures.get(kind);
      if (!body) throw new Error(`unknown current operational kind: ${kind}`);
      const model = ctx.modelRegistry.find("calm-e2e", "operational-error");
      if (!model || !(await pi.setModel(model))) {
        throw new Error("could not select the deterministic Calm operational-error model");
      }
      await pi.sendUserMessage(encodeFirstmateOperationalInput(kind, body), {
        deliverAs: "followUp",
      });
    },
  });
  pi.registerCommand("calm-boat-e2e", {
    description: "Start the long-delay working-ship fixture.",
    handler: async (_args, ctx) => {
      const model = ctx.modelRegistry.find("calm-e2e", "delayed-boat");
      if (!model || !(await pi.setModel(model))) {
        throw new Error("could not select the long-delay Calm E2E model");
      }
      await pi.sendUserMessage("CALM_BOAT_E2E_PROMPT");
    },
  });
  pi.registerCommand("calm-working-e2e", {
    description: "Start the delayed native Working-row fixture.",
    handler: async (_args, ctx) => {
      const model = ctx.modelRegistry.find("calm-e2e", "delayed");
      if (!model || !(await pi.setModel(model))) {
        throw new Error("could not select the deterministic Calm E2E model");
      }
      await pi.sendUserMessage("CALM_WORKING_E2E_PROMPT");
    },
  });
}
TS
  printf '%s\n' '{"tui.input.submit":"alt+s"}' >"$config/keybindings.json"
  printf '%s\n' '{"hideThinkingBlock":true}' >"$config/settings.json"
  now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  cat >"$session_file" <<JSON
{"type":"session","version":3,"id":"11111111-1111-4111-8111-111111111111","timestamp":"$now","cwd":"$project"}
{"type":"message","id":"a0000001","parentId":null,"timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"Show a deterministic tool example."}],"timestamp":1}}
{"type":"message","id":"a0000002","parentId":"a0000001","timestamp":"$now","message":{"role":"assistant","content":[{"type":"thinking","thinking":"first internal reasoning block"},{"type":"text","text":"I will run one command."},{"type":"toolCall","id":"call_calm_e2e","name":"bash","arguments":{"command":"printf 'CALM_E2E_OUTPUT\\n'"}}],"api":"anthropic-messages","provider":"anthropic","model":"claude-sonnet-4-5","usage":{"input":1,"output":1,"cacheRead":0,"cacheWrite":0,"totalTokens":2,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"toolUse","timestamp":2}}
{"type":"message","id":"a0000003","parentId":"a0000002","timestamp":"$now","message":{"role":"toolResult","toolCallId":"call_calm_e2e","toolName":"bash","content":[{"type":"text","text":"CALM_E2E_OUTPUT"}],"details":{},"isError":false,"timestamp":3}}
{"type":"message","id":"a0000004","parentId":"a0000003","timestamp":"$now","message":{"role":"assistant","content":[{"type":"thinking","thinking":"second internal reasoning block"},{"type":"toolCall","id":"call_grep_e2e","name":"grep","arguments":{"pattern":"CALM_EXPORT_GREP","path":"."}},{"type":"toolCall","id":"call_find_e2e","name":"find","arguments":{"pattern":"CALM_EXPORT_FIND*","path":"."}}],"api":"anthropic-messages","provider":"anthropic","model":"claude-sonnet-4-5","usage":{"input":2,"output":1,"cacheRead":0,"cacheWrite":0,"totalTokens":3,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"toolUse","timestamp":4}}
{"type":"message","id":"a0000005","parentId":"a0000004","timestamp":"$now","message":{"role":"toolResult","toolCallId":"call_grep_e2e","toolName":"grep","content":[{"type":"text","text":"sample.txt:1:CALM_EXPORT_GREP"}],"details":{},"isError":false,"timestamp":5}}
{"type":"message","id":"a0000006","parentId":"a0000005","timestamp":"$now","message":{"role":"toolResult","toolCallId":"call_find_e2e","toolName":"find","content":[{"type":"text","text":"CALM_EXPORT_FIND.txt"}],"details":{},"isError":false,"timestamp":6}}
{"type":"message","id":"a0000007","parentId":"a0000006","timestamp":"$now","message":{"role":"assistant","content":[{"type":"thinking","thinking":"third internal reasoning block"},{"type":"toolCall","id":"call_watch_e2e","name":"fm_watch_arm_pi","arguments":{}}],"api":"anthropic-messages","provider":"anthropic","model":"claude-sonnet-4-5","usage":{"input":2,"output":1,"cacheRead":0,"cacheWrite":0,"totalTokens":3,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"toolUse","timestamp":7}}
{"type":"message","id":"a0000008","parentId":"a0000007","timestamp":"$now","message":{"role":"toolResult","toolCallId":"call_watch_e2e","toolName":"fm_watch_arm_pi","content":[{"type":"text","text":"watcher: started Pi extension arm child 1"}],"details":{"ok":true,"message":"watcher: started Pi extension arm child 1"},"isError":false,"timestamp":8}}
{"type":"custom","id":"a0000009","parentId":"a0000008","timestamp":"$now","customType":"firstmate-synthetic-input-presentation","data":{"content":"FIRSTMATE WATCHER WAKE: signal: /tmp/probe.status\\n\\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.","kind":"watcher"}}
{"type":"custom_message","id":"a0000010","parentId":"a0000009","timestamp":"$now","customType":"firstmate-synthetic-input","content":"FIRSTMATE WATCHER WAKE: signal: /tmp/probe.status\\n\\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.","display":false,"details":{"kind":"watcher"}}
{"type":"message","id":"a0000011","parentId":"a0000010","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"FIRSTMATE WATCHER WAKE: can you explain this phrase?"}],"timestamp":11}}
{"type":"message","id":"a0000012","parentId":"a0000011","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"Captain quote: \u2063FIRSTMATE_OP: v1 watcher: QUOTED_CURRENT_NEAR_MISS"}],"timestamp":12}}
{"type":"message","id":"a0000013","parentId":"a0000012","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"FIRSTMATE_OP: v1 watcher: ASCII_ONLY_NEAR_MISS"}],"timestamp":13}}
{"type":"message","id":"a0000014","parentId":"a0000013","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"Ordinary captain text before \u2063FIRSTMATE_OP: v1 watcher: EMBEDDED_CURRENT_NEAR_MISS"}],"timestamp":14}}
{"type":"message","id":"a0000015","parentId":"a0000014","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"\u2063ordinary captain text after unrelated separator"}],"timestamp":15}}
{"type":"message","id":"a0000016","parentId":"a0000015","timestamp":"$now","message":{"role":"assistant","content":[{"type":"text","text":"The deterministic tool example is complete."}],"api":"anthropic-messages","provider":"anthropic","model":"claude-sonnet-4-5","usage":{"input":2,"output":1,"cacheRead":0,"cacheWrite":0,"totalTokens":3,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","timestamp":16}}
JSON

  tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 180 -y 44 \
    "cd '$project' && env FM_HOME='$home' PI_CODING_AGENT_DIR='$config' FM_OPERATIONAL_INPUT_SCRIPT='$OPERATIONAL_INPUT' PI_OFFLINE=1 pi $PI_TUI_MODE_ARGS --approve --no-skills --no-prompt-templates --no-context-files --session '$session_file'; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 30"
  wait_for_text "$default_snapshot" "The deterministic tool example is complete." \
    || fail "Pi calm E2E did not reach the restored session transcript"
  assert_contains "$(cat "$default_snapshot")" "CALM_E2E_OUTPUT" "calm mode was not off by default"
  assert_contains "$(cat "$default_snapshot")" "fm_watch_arm_pi" "Calm-off transcript did not show the Firstmate watcher tool"
  assert_contains "$(cat "$default_snapshot")" "FIRSTMATE WATCHER WAKE: signal: /tmp/probe.status" "Calm-off transcript did not show the synthetic Firstmate presentation row"
  assert_contains "$(cat "$default_snapshot")" "Thinking..." "reasoning fixture did not render Pi's collapsed thinking label"
  assert_contains "$(cat "$default_snapshot")" "fm-calm.ts" "project-local Pi calm extension did not auto-load"
  # shellcheck disable=SC2016 # Backticks are literal prompt markup.
  assert_not_contains "$(cat "$default_snapshot")" 'Run `bin/fm-session-start.sh` now' \
    "native session-start context unexpectedly rendered while Calm was off"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" C-o
  wait_for_text "$expanded_snapshot" "escape to interrupt" \
    || fail "Ctrl+O did not retain Pi's ordinary startup and tool expansion behavior"
  # The expansion redraw lands a frame or two after the footer hint, so wait for the
  # tool output this block actually asserts instead of assuming one implies the other.
  wait_for_text "$expanded_snapshot" "CALM_E2E_OUTPUT" \
    || fail "ordinary Ctrl+O expansion hid tool activity while calm mode was off"
  assert_contains "$(cat "$expanded_snapshot")" "CALM_E2E_OUTPUT" "ordinary Ctrl+O expansion hid tool activity while calm mode was off"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 120 ]; do
    # Include scrollback: the built-in tool rows this documented bound keeps visible
    # (see below) lengthen the transcript enough to push earlier genuine content, such
    # as the original user prompt, above the plain viewport.
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S -600 >"$hidden_snapshot"
    # Wait for the redraw this block actually asserts: the collapsed-thinking adapter
    # (unconditional, unaffected by the built-in tool gate below) hides, and the
    # retained genuine rows are back on screen. Built-in tool rows from before this
    # first-ever activation are a separate, documented exception (see fm-calm.ts's
    # file header and docs/calm.md): Pi gives no way to re-point an already-rendered
    # tool row at a definition registered later, so CALM_E2E_OUTPUT and friends stay
    # on screen through this whole redraw rather than disappearing with it.
    if ! grep -Fq "Thinking..." "$hidden_snapshot" &&
      ! grep -Fq "/calm" "$hidden_snapshot" &&
      ! grep -Fq "I will run one command." "$hidden_snapshot" &&
      grep -Fq "FIRSTMATE WATCHER WAKE: can you explain this phrase?" "$hidden_snapshot" &&
      grep -Fq "The deterministic tool example is complete." "$hidden_snapshot"; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  # This session's built-in tool rows (bash/grep/find) were all rendered during the
  # initial session restore, before Calm's first-ever activation in this session had
  # claimed any built-in name; they keep their stock presentation for the rest of the
  # session. This is the captain-accepted, documented bound on the collision fix (see
  # fm-calm.ts's file header and docs/calm.md): the alternative was letting Calm
  # silently disable a differently loaded extension's own bash/read/etc override. A
  # fresh built-in tool call made after this same activation does hide correctly;
  # that path is covered by this file's own test_calm_activation_collision_and
  # _regression_bound against real Pi rendering components, not repeated here.
  assert_contains "$(cat "$hidden_snapshot")" "CALM_E2E_OUTPUT" "a pre-activation built-in tool row unexpectedly hid; the documented bound regressed"
  assert_not_contains "$(cat "$hidden_snapshot")" "calm transcript" "/calm added a persistent Calm status row"
  [ "$(cat "$home/config/calm")" = on ] || fail "/calm did not persist its active choice"
  assert_contains "$(cat "$hidden_snapshot")" "CALM_EXPORT_GREP" "a pre-activation grep row unexpectedly hid; the documented bound regressed"
  assert_contains "$(cat "$hidden_snapshot")" "CALM_EXPORT_FIND" "a pre-activation find row unexpectedly hid; the documented bound regressed"
  assert_not_contains "$(cat "$hidden_snapshot")" "Thinking..." "/calm left collapsed thinking labels in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "fm_watch_arm_pi" "/calm left the Firstmate watcher tool call shell in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "watcher: started Pi extension arm child" "/calm left the Firstmate watcher tool result in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "FIRSTMATE WATCHER WAKE: signal: /tmp/probe.status" "/calm left a synthetic Firstmate user-role presentation in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "Tool activity is hidden where supported" "/calm appended its own command-status row"
  assert_contains "$(cat "$hidden_snapshot")" "Show a deterministic tool example." "/calm removed a genuine user prompt"
  assert_contains "$(cat "$hidden_snapshot")" "FIRSTMATE WATCHER WAKE: can you explain this phrase?" "/calm hid a genuine near-miss user prompt"
  for near_miss in \
    QUOTED_CURRENT_NEAR_MISS \
    ASCII_ONLY_NEAR_MISS \
    EMBEDDED_CURRENT_NEAR_MISS \
    "ordinary captain text after unrelated separator"
  do
    assert_contains "$(cat "$hidden_snapshot")" "$near_miss" "/calm hid the genuine operational near miss $near_miss"
  done
  # Mid-turn narration emitted alongside the tool call is a working note, which Calm
  # hides against the real Pi renderer; the genuine reply that ended the response stays.
  assert_not_contains "$(cat "$hidden_snapshot")" "I will run one command." "/calm left a mid-turn assistant working note in the transcript"
  assert_contains "$(cat "$hidden_snapshot")" "The deterministic tool example is complete." "/calm removed assistant conversation after a tool"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm-diagnostic-e2e"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 120 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$active_before_snapshot"
    if grep -Fq "Warning: CALM_TRANSIENT_DIAGNOSTIC" "$active_before_snapshot" &&
      ! grep -Fq "/calm-diagnostic-e2e" "$active_before_snapshot"; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_contains "$(cat "$active_before_snapshot")" "Warning: CALM_TRANSIENT_DIAGNOSTIC" "transient diagnostic fixture was not shown"
  assert_not_contains "$(cat "$active_before_snapshot")" "/calm-diagnostic-e2e" "transient diagnostic command did not leave the editor"

  for fixture in \
    "watcher|CURRENT_WATCHER_E2E" \
    "turn-end-guard|CURRENT_TURN_END_E2E" \
    "away-supervisor|CURRENT_AWAY_E2E" \
    "from-firstmate|CURRENT_FROM_FIRSTMATE_E2E" \
    "launch-brief|CURRENT_LAUNCH_BRIEF_E2E"
  do
    kind=${fixture%%|*}
    needle=${fixture#*|}
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm-inject-e2e $kind"
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
    active_wait=0
    while ! grep -F '"role":"user"' "$session_file" 2>/dev/null |
      grep -Fq "$needle" && [ "$active_wait" -lt 120 ]; do
      sleep 0.05
      active_wait=$((active_wait + 1))
    done
    grep -F '"role":"user"' "$session_file" |
      grep -Fq "$needle" \
      || fail "current operational kind $kind did not retain user-role delivery while Calm was active"
    sleep 0.1
  done
  node - "$session_file" <<'JS' || fail "native Pi did not preserve every exact current operational kind"
const fs = require("node:fs");
const entries = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map(JSON.parse);
const nativeSessionStart = entries.find((entry) =>
  entry.type === "custom_message" &&
  entry.customType === "firstmate-sessionstart-nudge"
);
if (
  !nativeSessionStart ||
  nativeSessionStart.display !== false ||
  nativeSessionStart.details?.kind !== "session-start" ||
  !nativeSessionStart.content?.startsWith("\u2063FIRSTMATE_OP: v1 session-start: ")
) {
  throw new Error(`native session-start provenance was not retained: ${JSON.stringify(nativeSessionStart)}`);
}
const expected = new Map([
  ["CURRENT_WATCHER_E2E", "watcher"],
  ["CURRENT_TURN_END_E2E", "turn-end-guard"],
  ["CURRENT_AWAY_E2E", "away-supervisor"],
  ["CURRENT_FROM_FIRSTMATE_E2E", "from-firstmate"],
  ["CURRENT_LAUNCH_BRIEF_E2E", "launch-brief"],
]);
const current = entries.filter((entry) =>
  entry.type === "message" &&
  entry.message?.role === "user" &&
  [...expected.keys()].some((needle) => JSON.stringify(entry.message.content).includes(needle))
);
if (current.length !== expected.size) {
  throw new Error(`expected ${expected.size} user-role current entries, found ${current.length}: ${JSON.stringify(current)}`);
}
for (const [needle, kind] of expected) {
  const entry = current.find((candidate) => JSON.stringify(candidate.message.content).includes(needle));
  const text = entry?.message.content?.find((item) => item.type === "text")?.text;
  const exactEnvelope = kind === "from-firstmate"
    ? text?.startsWith("[fm-from-firstmate]\u2063corr=0123456789abcdef ")
    : text?.startsWith(`\u2063FIRSTMATE_OP: v1 ${kind}: `);
  if (!entry || !exactEnvelope) {
    throw new Error(`expected exact user-role ${needle} as ${kind}, found ${JSON.stringify(entry)}`);
  }
}
JS
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 120 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$active_hidden_snapshot"
    if grep -Fq " Error:" "$active_hidden_snapshot" &&
      ! grep -Fq "/calm-inject-e2e" "$active_hidden_snapshot"; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_not_contains "$(cat "$active_hidden_snapshot")" "/calm-inject-e2e" "synthetic lifecycle command did not leave the editor"
  # shellcheck disable=SC2016 # Backticks are literal prompt markup.
  assert_not_contains "$(cat "$active_hidden_snapshot")" 'Run `bin/fm-session-start.sh` now' \
    "Calm showed the native session-start operational input"
  for hidden in \
    CURRENT_WATCHER_E2E \
    CURRENT_TURN_END_E2E \
    CURRENT_AWAY_E2E \
    CURRENT_FROM_FIRSTMATE_E2E \
    CURRENT_LAUNCH_BRIEF_E2E
  do
    assert_not_contains "$(cat "$active_hidden_snapshot")" "$hidden" "Calm rendered operational input $hidden"
  done
  assert_contains "$(cat "$active_hidden_snapshot")" "Warning: CALM_TRANSIENT_DIAGNOSTIC" "operational arrival lost its preceding transient diagnostic"
  assert_contains "$(cat "$active_hidden_snapshot")" " Error:" "operational delivery did not produce a transient provider diagnostic"
  hash_before=$(shasum -a 256 "$session_file" | awk '{print $1}')

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/export $export_file"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  wait_for_text "$export_snapshot" "Session exported to: $export_file" \
    || fail "/export did not complete while calm mode was on"
  node - "$export_file" <<'JS' || fail "calm-mode HTML export lost tool data or persisted synthetic provenance"
const html = require("node:fs").readFileSync(process.argv[2], "utf8");
const match = html.match(/<script id="session-data" type="application\/json">([^<]+)<\/script>/);
if (!match) process.exit(1);
const session = JSON.parse(Buffer.from(match[1], "base64").toString("utf8"));
for (const id of ["call_grep_e2e", "call_find_e2e", "call_watch_e2e"]) {
  const rendered = session.renderedTools?.[id];
  if (!rendered?.callHtml || !rendered?.resultHtmlExpanded) process.exit(1);
}
const entries = session.session?.entries ?? session.entries ?? [];
const serialized = JSON.stringify(entries);
if (!serialized.includes("firstmate-synthetic-input") || !serialized.includes("/tmp/probe.status")) process.exit(1);
const synthetic = entries.find((entry) => entry.type === "custom_message" && entry.customType === "firstmate-synthetic-input");
if (!synthetic || synthetic.display) process.exit(1);
JS
  chrome=$(find_chrome) \
    || fail "Chrome or Chromium is required for rendered export DOM assertions; set FM_CHROME_BIN to one"
  chrome_report=$(render_export_dom "$chrome" "$export_file" "$export_dom" "$version") \
    || fail "could not render calm-mode HTML export DOM: $chrome_report"
  # Pi 0.99 renders display:false custom messages into the conversation
  # column as hook-message-hidden and hides them with CSS until the viewer
  # asks to show hidden messages. Pi 0.87 omitted those rows from the column
  # entirely. The boundary is the visible conversation: a synthetic row may
  # sit in a hidden hook message, and nowhere a reader sees by default.
  node - "$export_dom" <<'JS' || fail "rendered export DOM violated the Calm conversation boundary"
const dom = require("node:fs").readFileSync(process.argv[2], "utf8");
const messages = dom.match(/<div id="messages">([\s\S]*?)<\/main>/)?.[1];
const tree = dom.match(/<div[^>]*id="tree-container"[^>]*>([\s\S]*?)<div[^>]*id="tree-status"/)?.[1];
if (!messages || !tree) throw new Error("export DOM is missing the messages column or the session tree");
if (!/<div class="user-message"[^>]*>[\s\S]*Show a deterministic tool example\./.test(messages)) {
  throw new Error("genuine user prompt is missing from the conversation column");
}
if (!/<div class="assistant-message"[^>]*>[\s\S]*The deterministic tool example is complete\./.test(messages)) {
  throw new Error("genuine assistant reply is missing from the conversation column");
}
if (/<body[^>]*show-hidden-messages/.test(dom)) {
  throw new Error("export opened with hidden messages shown");
}
const rendersHiddenRows = /<div[^>]*class="[^"]*\bhook-message-hidden\b/.test(messages);
if (rendersHiddenRows && !/body:not\(\.show-hidden-messages\)\s+\.hook-message-hidden\s*\{[^}]*display:\s*none/.test(dom)) {
  throw new Error("export no longer hides terminal-hidden custom messages by default");
}
function stripHiddenHookMessages(html) {
  const marker = "<div";
  let out = "";
  let i = 0;
  while (i < html.length) {
    const start = html.indexOf(marker, i);
    if (start < 0) { out += html.slice(i); break; }
    const tagEnd = html.indexOf(">", start);
    if (tagEnd < 0) throw new Error("unclosed tag in the conversation column");
    const tag = html.slice(start, tagEnd + 1);
    const classes = tag.match(/class="([^"]*)"/)?.[1].split(/\s+/) ?? [];
    const hiddenHook = classes.includes("hook-message") && classes.includes("hook-message-hidden");
    if (!hiddenHook) {
      out += html.slice(i, start + marker.length);
      i = start + marker.length;
      continue;
    }
    out += html.slice(i, start);
    let depth = 0;
    let j = start;
    while (j < html.length) {
      const nextOpen = html.indexOf("<div", j);
      const nextClose = html.indexOf("</div>", j);
      if (nextClose < 0) throw new Error("unclosed hidden hook message");
      if (nextOpen >= 0 && nextOpen < nextClose) {
        depth += 1;
        j = nextOpen + 4;
      } else {
        depth -= 1;
        j = nextClose + 6;
        if (depth === 0) break;
      }
    }
    i = j;
  }
  return out;
}
const visible = stripHiddenHookMessages(messages);
if (visible.includes('<div class="hook-message"') || visible.includes("hook-message")) {
  throw new Error("a visible hook message leaked into the conversation column");
}
if (visible.includes("[firstmate-synthetic-input]") || visible.includes("/tmp/probe.status")) {
  throw new Error("a synthetic Firstmate row is visible in the conversation column");
}
for (const current of ["CURRENT_WATCHER_E2E", "CURRENT_TURN_END_E2E", "CURRENT_AWAY_E2E", "CURRENT_FROM_FIRSTMATE_E2E", "CURRENT_LAUNCH_BRIEF_E2E"]) {
  if (!visible.includes(current)) throw new Error(`operational input ${current} is missing from the conversation column`);
}
if (!tree.includes("firstmate-synthetic-input") || !tree.includes("/tmp/probe.status")) {
  throw new Error("the session tree lost the synthetic row");
}
JS
  # Calm returns the transcript to its own presentation once the export has been
  # rendered. That repaint runs on the macrotask right after Pi prints the export
  # confirmation, so it must not overwrite it: the captain has to keep seeing where
  # their export landed. The export-data assertions above take seconds of real time,
  # so this snapshot is taken well after that repaint has settled rather than racing it.
  tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S -600 >"$export_settled_snapshot"
  assert_contains "$(cat "$export_settled_snapshot")" "Session exported to: $export_file" \
    "Calm's post-export repaint overwrote Pi's export confirmation"
  assert_not_contains "$(cat "$export_settled_snapshot")" "fm_watch_arm_pi" \
    "/export left the Firstmate watcher tool call shell in the Calm transcript"
  assert_not_contains "$(cat "$export_settled_snapshot")" "watcher: started Pi extension arm child" \
    "/export left the Firstmate watcher tool result in the Calm transcript"
  assert_not_contains "$(cat "$export_settled_snapshot")" "FIRSTMATE WATCHER WAKE: signal: /tmp/probe.status" \
    "/export left a synthetic Firstmate user-role presentation in the Calm transcript"
  assert_not_contains "$(cat "$export_settled_snapshot")" "Thinking..." \
    "/export left collapsed thinking labels in the Calm transcript"
  assert_not_contains "$(cat "$export_settled_snapshot")" "I will run one command." \
    "/export left a mid-turn assistant working note in the Calm transcript"
  for hidden in \
    CURRENT_WATCHER_E2E \
    CURRENT_TURN_END_E2E \
    CURRENT_AWAY_E2E \
    CURRENT_FROM_FIRSTMATE_E2E \
    CURRENT_LAUNCH_BRIEF_E2E
  do
    assert_not_contains "$(cat "$export_settled_snapshot")" "$hidden" \
      "/export left operational input $hidden in the Calm transcript"
  done
  assert_contains "$(cat "$export_settled_snapshot")" "Show a deterministic tool example." \
    "/export removed a genuine user prompt from the Calm transcript"
  assert_contains "$(cat "$export_settled_snapshot")" "The deterministic tool example is complete." \
    "/export removed genuine assistant conversation from the Calm transcript"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  wait_for_text "$restored_snapshot" "CALM_E2E_OUTPUT" \
    || fail "second /calm did not restore tool result output"
  wait_for_text "$restored_snapshot" "/tmp/active-probe.status" \
    || fail "second /calm did not restore a synthetic row received while Calm was active"
  assert_contains "$(cat "$restored_snapshot")" "fm_watch_arm_pi" "second /calm did not restore the Firstmate watcher tool shell"
  assert_contains "$(cat "$restored_snapshot")" "FIRSTMATE WATCHER WAKE: signal: /tmp/probe.status" "second /calm did not restore the synthetic Firstmate user row"
  for restored in \
    CURRENT_WATCHER_E2E \
    CURRENT_TURN_END_E2E \
    CURRENT_AWAY_E2E \
    CURRENT_FROM_FIRSTMATE_E2E \
    CURRENT_LAUNCH_BRIEF_E2E
  do
    assert_contains "$(cat "$restored_snapshot")" "$restored" "second /calm did not restore current operational kind $restored"
  done
  assert_contains "$(cat "$restored_snapshot")" "Warning: CALM_TRANSIENT_DIAGNOSTIC" "second /calm dropped a transient diagnostic"
  assert_contains "$(cat "$restored_snapshot")" " Error:" "second /calm dropped the synthetic delivery diagnostic"
  assert_not_contains "$(cat "$restored_snapshot")" "Navigated to selected point" "second /calm added a navigation status row"
  assert_contains "$(cat "$restored_snapshot")" "Thinking..." "second /calm did not restore Pi's collapsed thinking labels"
  assert_contains "$(cat "$restored_snapshot")" "I will run one command." "second /calm did not restore the mid-turn assistant working note"
  assert_contains "$(cat "$restored_snapshot")" "escape to interrupt" "/calm changed the active Ctrl+O expansion state"

  hash_after=$(shasum -a 256 "$session_file" | awk '{print $1}')
  [ "$hash_before" = "$hash_after" ] || fail "/calm changed the persisted session or context data"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  # CALM_E2E_OUTPUT is not a useful redraw signal here: it is the pre-activation
  # bash row covered by the documented bound above, so it never leaves the screen
  # again this session regardless of this toggle.
  while [ "$active_screen_wait" -lt 120 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$working_snapshot"
    if ! grep -Fq "/calm" "$working_snapshot" &&
      [ "$(cat "$home/config/calm")" = on ]; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  [ "$(cat "$home/config/calm")" = on ] || fail "third /calm did not persist the active choice"

  # Calm on plus a genuinely active run replaces Pi's stock working row with the boat.
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm-boat-e2e"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$working_snapshot"
    if grep -Fq '╲▁▁▁╱' "$working_snapshot"; then
      break
    fi
    sleep 0.025
    active_screen_wait=$((active_screen_wait + 1))
  done
  cp "$working_snapshot" "$boat_frame_one"
  assert_contains "$(cat "$boat_frame_one")" '╲▁▁▁╱' "Calm did not show the working ship during a real provider wait"
  assert_contains "$(cat "$boat_frame_one")" '◿│◣' "the working ship lost its centered asymmetric sail"
  assert_not_contains "$(cat "$boat_frame_one")" "Working" "Calm left Pi's stock working row visible while the ship was shown"
  assert_not_contains "$(cat "$boat_frame_one")" "calm transcript" "the real provider wait showed a persistent Calm status row"
  assert_not_contains "$(cat "$boat_frame_one")" "FIRSTMATE WATCHER WAKE: signal: /tmp/probe.status" "the real provider wait restored a hidden operational row"
  boat_hull_line=$(grep -F '╲▁▁▁╱' "$boat_frame_one" | head -1)
  boat_hull_column=$(awk 'index($0,"╲▁▁▁╱"){print index($0,"╲▁▁▁╱"); exit}' "$boat_frame_one")
  boat_sail_column=$(awk 'index($0,"◿│◣"){print index($0,"◿│◣"); exit}' "$boat_frame_one")
  [ "$boat_sail_column" -eq $((boat_hull_column + 1)) ] \
    || fail "the working ship sail was not centered over its five-cell hull"
  assert_not_contains "$boat_hull_line" "Working" "the ship row carried extra status copy"
  printf '%s\n' "$boat_hull_line" | grep -Eq '[▁▂▃▄]' \
    || fail "the working ship rendered no low waveform"
  # Standard ANSI colors: all water blue at every height, the whole hull and sail
  # yellow, no cyan crests or red sail half, and no RGB/256 escapes.
  tmux -L "$TMUX_SOCKET" capture-pane -p -e -t "$TMUX_SESSION" >"$boat_color_snapshot"
  boat_color_line=$(grep -F '╲' "$boat_color_snapshot" | head -1)
  boat_sail_line=$(grep -F '◿' "$boat_color_snapshot" | head -1)
  [ -n "$boat_color_line" ] || fail "could not capture a colored working-ship row"
  [ -n "$boat_sail_line" ] || fail "could not capture a colored working-ship sail"
  case "$boat_color_line" in
    *'[34m'*) : ;;
    *) fail "the trough was not rendered with standard ANSI blue" ;;
  esac
  case "$boat_color_line$boat_sail_line" in
    *'[36m'*) fail "the wave crests were still rendered in a second water color (cyan)" ;;
    *'[31m'*) fail "the right sail was still rendered in a second boat color (red)" ;;
  esac
  case "$boat_color_line" in
    *'[33m'*) : ;;
    *) fail "the hull was not rendered with standard ANSI yellow" ;;
  esac
  case "$boat_sail_line" in
    *'[33m'*'◿│◣'*) : ;;
    *) fail "the sail was not rendered as one standard ANSI yellow run" ;;
  esac
  case "$boat_color_line" in
    *'[33m'*'╲▁▁▁╱'*) : ;;
    *) fail "the hull was not rendered as one standard ANSI yellow run" ;;
  esac
  case "$boat_color_line$boat_sail_line" in
    *'[38;2;'*|*'[38;5;'*|*'[9'[0-9]'m'*) fail "the working ship used a non-standard color escape" ;;
    *) : ;;
  esac

  # The water animates on its own faster cadence while the boat holds its column.
  boat_column_one=$(awk 'index($0,"╲▁▁▁╱"){print index($0,"╲▁▁▁╱"); exit}' "$boat_frame_one")
  boat_water_changed=0
  boat_water_first=$(grep -F '╲▁▁▁╱' "$boat_frame_one" | head -1)
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 60 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$boat_water_snapshot"
    boat_water_line=$(grep -F '╲▁▁▁╱' "$boat_water_snapshot" | head -1)
    boat_column_two=$(awk 'index($0,"╲▁▁▁╱"){print index($0,"╲▁▁▁╱"); exit}' "$boat_water_snapshot")
    if [ -n "$boat_water_line" ] && [ "$boat_column_two" = "$boat_column_one" ] &&
      [ "$boat_water_line" != "$boat_water_first" ]; then
      boat_water_changed=1
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  [ "$boat_water_changed" -eq 1 ] \
    || fail "the water never animated while the working ship held its column"

  # Two frames at different hull columns prove genuine horizontal motion.
  boat_column_two=""
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$boat_frame_two"
    boat_column_two=$(awk 'index($0,"╲▁▁▁╱"){print index($0,"╲▁▁▁╱"); exit}' "$boat_frame_two")
    if [ -n "$boat_column_two" ] && [ "$boat_column_two" != "$boat_column_one" ]; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  [ -n "$boat_column_two" ] || fail "the working ship disappeared between animation frames"
  [ "$boat_column_two" != "$boat_column_one" ] \
    || fail "the working ship never moved horizontally (stuck at column $boat_column_one)"

  # The widget owns its own geometry, so resizing the same running TUI must reflow it.
  tmux -L "$TMUX_SOCKET" set-option -t "$TMUX_SESSION" window-size manual
  tmux -L "$TMUX_SOCKET" resize-window -t "$TMUX_SESSION" -x 100 -y 30
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$boat_resized_snapshot"
    boat_hull_line=$(grep -F '╲▁▁▁╱' "$boat_resized_snapshot" | head -1)
    if [ -n "$boat_hull_line" ] && [ "${#boat_hull_line}" -eq 100 ]; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_contains "$(cat "$boat_resized_snapshot")" '╲▁▁▁╱' "the working ship left the screen after a resize"
  boat_hull_line=$(grep -F '╲▁▁▁╱' "$boat_resized_snapshot" | head -1)
  [ "${#boat_hull_line}" -eq 100 ] \
    || fail "after resizing to 100 columns the ship row was ${#boat_hull_line} cells instead of exactly 100"
  # Exactly one wave row means the two-row sprite reflowed rather than wrapping.
  [ "$(grep -c -F '╲▁▁▁╱' "$boat_resized_snapshot")" -eq 1 ] \
    || fail "the working ship wrapped onto more than one water row after the resize"
  while IFS= read -r boat_line; do
    [ "${#boat_line}" -le 100 ] \
      || fail "a rendered line was ${#boat_line} cells after resizing to 100 columns"
  done <"$boat_resized_snapshot"
  boat_column_one=$(awk 'index($0,"╲▁▁▁╱"){print index($0,"╲▁▁▁╱"); exit}' "$boat_resized_snapshot")
  [ "$boat_column_one" -le 96 ] \
    || fail "the working ship hull started at column $boat_column_one and cannot fit in 100 columns"

  # Motion continues on-screen after the resize instead of jumping offscreen.
  boat_column_two=""
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$boat_resized_snapshot"
    boat_column_two=$(awk 'index($0,"╲▁▁▁╱"){print index($0,"╲▁▁▁╱"); exit}' "$boat_resized_snapshot")
    if [ -n "$boat_column_two" ] && [ "$boat_column_two" != "$boat_column_one" ]; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  [ -n "$boat_column_two" ] && [ "$boat_column_two" != "$boat_column_one" ] \
    || fail "the working ship stopped moving after the resize"
  [ "$boat_column_two" -le 96 ] \
    || fail "the working ship moved offscreen after the resize"

  # A narrow terminal shortens the track enough to observe both bounce directions.
  tmux -L "$TMUX_SOCKET" resize-window -t "$TMUX_SESSION" -x 12 -y 20
  boat_narrow_previous=""
  boat_narrow_direction=0
  boat_narrow_reversed=0
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 400 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$boat_narrow_snapshot"
    boat_narrow_column=$(awk 'index($0,"╲▁▁▁╱"){print index($0,"╲▁▁▁╱"); exit}' "$boat_narrow_snapshot")
    if [ -n "$boat_narrow_previous" ] && [ -n "$boat_narrow_column" ] &&
      [ "$boat_narrow_column" -ne "$boat_narrow_previous" ]; then
      boat_narrow_next_direction=1
      [ "$boat_narrow_column" -lt "$boat_narrow_previous" ] && boat_narrow_next_direction=-1
      if [ "$boat_narrow_direction" -ne 0 ] &&
        [ "$boat_narrow_next_direction" -ne "$boat_narrow_direction" ]; then
        boat_narrow_reversed=1
        break
      fi
      boat_narrow_direction=$boat_narrow_next_direction
    fi
    [ -n "$boat_narrow_column" ] && boat_narrow_previous=$boat_narrow_column
    sleep 0.1
    active_screen_wait=$((active_screen_wait + 1))
  done
  [ "$boat_narrow_reversed" -eq 1 ] \
    || fail "the working ship never reversed direction on a narrow track"
  boat_hull_line=$(grep -F '╲▁▁▁╱' "$boat_narrow_snapshot" | head -1)
  [ "${#boat_hull_line}" -eq 12 ] \
    || fail "the narrow working-ship row was ${#boat_hull_line} cells instead of exactly 12"
  tmux -L "$TMUX_SOCKET" resize-window -t "$TMUX_SESSION" -x 100 -y 30

  # Typing still reaches the editor while the animation runs.
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "FOCUSPROBE"
  wait_for_text "$boat_focus_snapshot" "FOCUSPROBE" \
    || fail "keyboard input did not reach the editor while the working ship animated"
  i=0
  while [ "$i" -lt 10 ]; do
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" BSpace
    i=$((i + 1))
  done

  # Capture the last on-screen column and sail before settling so the next working
  # period in this same Pi session can prove freeze/resume continuity.
  tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$boat_freeze_snapshot"
  boat_freeze_column=$(awk 'index($0,"╲▁▁▁╱"){print index($0,"╲▁▁▁╱"); exit}' "$boat_freeze_snapshot")
  boat_freeze_sail=$(grep -F '◿│◣' "$boat_freeze_snapshot" | tail -1 || true)
  case "$boat_freeze_sail" in
    *'◿│◣'*) boat_freeze_sail='◿│◣' ;;
    *) fail "could not read the freeze-frame centered asymmetric sail" ;;
  esac
  [ -n "$boat_freeze_column" ] && [ "$boat_freeze_column" -gt 1 ] \
    || fail "freeze frame never left the left edge (column '${boat_freeze_column:-empty}')"

  # Escape aborts the run, and the abort path removes the ship with no residue.
  # Escape can land while the just-started run is not yet abortable, so retry
  # until pi records the abort instead of assuming one keypress sufficed.
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Escape
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S -600 >"$boat_cleared_snapshot"
    if ! grep -Fq '╲▁▁▁╱' "$boat_cleared_snapshot" &&
      [ "$(grep -Fc 'Operation aborted' "$boat_cleared_snapshot" || true)" -ge 1 ]; then
      break
    fi
    if [ "$((active_screen_wait % 20))" -eq 19 ]; then
      tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Escape
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_not_contains "$(cat "$boat_cleared_snapshot")" '╲▁▁▁╱' "Escape did not remove the working ship"
  assert_not_contains "$(cat "$boat_cleared_snapshot")" "CALM_WORKING_E2E_RESPONSE" "the long-delay fixture settled instead of aborting on Escape"
  assert_not_contains "$(cat "$boat_cleared_snapshot")" "FOCUSPROBE" "the editor kept the focus probe text after Escape"

  # A later working period in the same Pi process must resume the frozen column and
  # sail rather than recreating the boat at the left edge. Capture the first resumed
  # frames quickly so the slow boat cadence cannot advance before the assertion.
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm-boat-e2e"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  boat_resume_column=""
  boat_resume_sail=""
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$boat_resume_snapshot"
    if grep -Fq '╲▁▁▁╱' "$boat_resume_snapshot"; then
      boat_resume_column=$(awk 'index($0,"╲▁▁▁╱"){print index($0,"╲▁▁▁╱"); exit}' "$boat_resume_snapshot")
      boat_resume_sail=$(grep -F '◿│◣' "$boat_resume_snapshot" | tail -1 || true)
      case "$boat_resume_sail" in
        *'◿│◣'*) boat_resume_sail='◿│◣' ;;
      esac
      break
    fi
    sleep 0.025
    active_screen_wait=$((active_screen_wait + 1))
  done
  [ -n "$boat_resume_column" ] \
    || fail "the second working period never showed the working ship"
  [ "$boat_resume_column" -eq "$boat_freeze_column" ] \
    || fail "the second working period reset the boat from column $boat_freeze_column to $boat_resume_column instead of resuming"
  [ "$boat_resume_sail" = "$boat_freeze_sail" ] \
    || fail "the second working period changed sail from $boat_freeze_sail to $boat_resume_sail"
  assert_not_contains "$(cat "$boat_resume_snapshot")" "Working" \
    "the second working period left Pi's stock working row visible"

  # Clear the resumed run before the Calm-off stock-row probe, with the same
  # abort-recorded retry as the first boat so a swallowed Escape cannot leave
  # the long-delay run occupying the agent.
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Escape
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S -600 >"$boat_cleared_snapshot"
    if ! grep -Fq '╲▁▁▁╱' "$boat_cleared_snapshot" &&
      [ "$(grep -Fc 'Operation aborted' "$boat_cleared_snapshot" || true)" -ge 2 ]; then
      break
    fi
    if [ "$((active_screen_wait % 20))" -eq 19 ]; then
      tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Escape
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_not_contains "$(cat "$boat_cleared_snapshot")" '╲▁▁▁╱' "Escape did not remove the resumed working ship"

  # Calm off restores Pi's stock working row and never shows the ship.
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    if [ "$(cat "$home/config/calm")" = off ]; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  [ "$(cat "$home/config/calm")" = off ] || fail "the Calm-off working-row probe did not turn Calm off"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm-working-e2e"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$working_snapshot"
    if grep -Eq "Working(\\.\\.\\.)?([[:space:]]|─|$)" "$working_snapshot"; then
      break
    fi
    sleep 0.025
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_contains "$(cat "$working_snapshot")" "Working" "Calm off did not keep Pi's stock working row"
  assert_not_contains "$(cat "$working_snapshot")" '╲▁▁▁╱' "Calm off showed the working ship"
  wait_for_text "$working_response_snapshot" "CALM_WORKING_E2E_RESPONSE" \
    || fail "the deterministic provider did not settle after proving Pi's stock working row"

  # No blank-row residue: settling returns to the same layout Calm off started from.
  tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$boat_cleared_snapshot"
  assert_not_contains "$(cat "$boat_cleared_snapshot")" '╲▁▁▁╱' "a settled run left the working ship on screen"

  # Restore Calm for the persistence restart below.
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 200 ]; do
    if [ "$(cat "$home/config/calm")" = on ]; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  [ "$(cat "$home/config/calm")" = on ] || fail "Calm was not restored before the persistence restart"
  tmux -L "$TMUX_SOCKET" resize-window -t "$TMUX_SESSION" -x 180 -y 44

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/quit"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  wait_for_text "$working_response_snapshot" "PI_EXIT=0" \
    || fail "Pi did not exit cleanly before the Calm persistence restart"
  tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true

  tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 180 -y 44 \
    "cd '$project' && env FM_HOME='$home' PI_CODING_AGENT_DIR='$config' FM_OPERATIONAL_INPUT_SCRIPT='$OPERATIONAL_INPUT' PI_OFFLINE=1 pi $PI_TUI_MODE_ARGS --approve --no-skills --no-prompt-templates --no-context-files --session '$session_file'; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 30"
  wait_for_text "$restarted_snapshot" "CALM_WORKING_E2E_RESPONSE" \
    || fail "Pi did not restore the persisted session after restart"
  assert_not_contains "$(cat "$restarted_snapshot")" "CALM_E2E_OUTPUT" "restart/resume reset Calm and restored a tool row"
  assert_not_contains "$(cat "$restarted_snapshot")" "fm_watch_arm_pi" "restart/resume reset Calm and restored the Firstmate watcher tool"
  assert_not_contains "$(cat "$restarted_snapshot")" "FIRSTMATE WATCHER WAKE: signal: /tmp/probe.status" "restart/resume reset Calm and restored a legacy presentation row"
  for hidden in \
    CURRENT_WATCHER_E2E \
    CURRENT_TURN_END_E2E \
    CURRENT_AWAY_E2E \
    CURRENT_FROM_FIRSTMATE_E2E \
    CURRENT_LAUNCH_BRIEF_E2E
  do
    assert_not_contains "$(cat "$restarted_snapshot")" "$hidden" "restart/resume rendered operational input $hidden"
  done
  assert_not_contains "$(cat "$restarted_snapshot")" "calm transcript" "restart/resume added a persistent Calm status row"
  assert_contains "$(cat "$restarted_snapshot")" "CALM_WORKING_E2E_PROMPT" "restart/resume removed a genuine user prompt"
  assert_contains "$(cat "$restarted_snapshot")" "CALM_WORKING_E2E_RESPONSE" "restart/resume removed a genuine assistant response"
  [ "$(cat "$home/config/calm")" = on ] || fail "restart/resume changed the persisted active choice"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  wait_for_text "$resumed_restored_snapshot" "CALM_E2E_OUTPUT" \
    || fail "/calm after restart did not restore ordinary transcript rows"
  [ "$(cat "$home/config/calm")" = off ] || fail "/calm after restart did not persist the inactive choice"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/quit"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  pass "Pi calm native E2E replaces the stock working row with a moving, resize-clamped working ship that freezes and resumes across two working periods in one Pi session, clears on abort, keeps captain turns visible, hides exact operational user rows without changing persistence, restores stock rendering Calm-off, survives restart, and preserves export plus Ctrl+O behavior"
}

test_home_resolution
test_pi_compat_no_upper_bound
test_pi_compat_degraded_adapter
test_pi_compat_missing_adapter_exports
test_queued_operational_rows
test_builtin_gate_load_time
test_calm_activation_collision_and_regression_bound
test_rendering_and_session_lifecycle
test_calm_mid_turn_working_notes
test_operational_followup_turn_e2e
test_queued_operational_escape_e2e
test_hidden_block_geometry_e2e
test_working_ship_geometry_and_lifecycle
test_working_spaceship_modes_and_selection
test_export_dom_render_guard
test_interactive_terminal_e2e
