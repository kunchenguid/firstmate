#!/usr/bin/env bash
# Native-Windows Pi extension regression for invoking tracked Bash owners through bash.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/tests/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pi-windows-shell-invocation)

if [ "$(node -p 'process.platform')" != win32 ]; then
  echo "skip: native Windows Node required"
  exit 0
fi

project="$TMP_ROOT/project"
mkdir -p "$project/.pi/extensions/lib" "$project/bin" "$project/state"
cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$project/.pi/extensions/"
cp "$ROOT"/bin/{fm-session-lock-lib,fm-cursor-lib,fm-omp-process-lib}.sh "$project/bin/"
cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" \
  "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$project/.pi/extensions/lib/"

cat >"$project/bin/fm-sessionstart-run.sh" <<'SH'
#!/usr/bin/env bash
printf 'sessionstart:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
SH
cat >"$project/bin/fm-cd-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
printf 'cd:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
SH
cat >"$project/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
SH
cat >"$project/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'turnend:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
SH
cat >"$project/bin/fm-operational-input.sh" <<'SH'
#!/usr/bin/env bash
printf 'operational:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
input=$(cat)
if [ "$1" = encode ]; then
  printf 'encoded:%s:%s\n' "$2" "$input"
else
  printf 'not-operational\n'
fi
SH
chmod +x "$project/bin/"*.sh

log="$project/state/calls"
out=$(EXT="$project/.pi/extensions/fm-primary-turnend-guard.ts" \
  FM_HOME="$project" FM_ROOT_OVERRIDE="$project" FM_WINDOWS_SHELL_LOG="$log" \
  FM_OPERATIONAL_INPUT_SCRIPT="$project/bin/fm-operational-input.sh" \
  node --input-type=module 2>&1 <<'JS'
import { spawn } from "node:child_process";
import { readFileSync, promises as fs } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const home = process.env.FM_HOME;
const instructions = join(home, "AGENTS.md");
const replacement = join(home, "replacement.md");
await fs.writeFile(instructions, "current instructions\n");
await fs.writeFile(replacement, "changed instructions\n");
const { readInstructionSnapshot } = await import(new URL("./lib/fm-sessionstart-supervisor.mjs", pathToFileURL(process.env.EXT)));
if ((await readInstructionSnapshot(instructions))?.toString() !== "current instructions\n" ||
    await readInstructionSnapshot(home) !== undefined) {
  throw new Error("Windows instruction snapshot did not distinguish a regular file from a directory");
}
const open = fs.open;
fs.open = async (path, ...args) => {
  await fs.rename(path, path + ".old");
  await fs.rename(replacement, path);
  return open(path, ...args);
};
try {
  if (await readInstructionSnapshot(instructions) !== undefined) {
    throw new Error("Windows instruction snapshot accepted a replaced file");
  }
} finally {
  fs.open = open;
}

const handlers = new Map();
const pi = {
  on(event, handler) { handlers.set(event, handler); },
  sendMessage() {},
};
const extension = await import(`${pathToFileURL(process.env.EXT).href}?windows=${Date.now()}`);
extension.default(pi);
const ctx = { sessionManager: { getSessionId: () => "windows-test" } };
handlers.get("session_start")({ reason: "startup" }, ctx);
await handlers.get("before_agent_start")({}, ctx);
await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "printf test" } });
await handlers.get("agent_settled")({}, ctx);
const operational = await import(`${new URL("./lib/fm-operational-input.ts", pathToFileURL(process.env.EXT)).href}?windows=${Date.now()}`);
operational.classifyFirstmateOperationalText("probe");
let asyncInvocation;
const encoded = await operational.encodeFirstmateOperationalInputWith(
  (command, args, { input }) => {
    asyncInvocation = { command, args: [...args], input };
    return new Promise((resolve, reject) => {
      const child = spawn(command, args, { stdio: ["pipe", "pipe", "ignore"] });
      let stdout = "";
      child.stdout.on("data", (chunk) => { stdout += chunk; });
      child.on("error", reject);
      child.on("close", (status) => resolve({ status, stdout }));
      child.stdin.end(input);
    });
  },
  "branch-outcome",
  "branch result",
);
if (encoded !== "encoded:branch-outcome:branch result\n") {
  throw new Error(`unexpected encoded branch outcome: ${encoded}`);
}
if (
  asyncInvocation.command !== "bash" ||
  asyncInvocation.args.join("\0") !== [
    process.env.FM_OPERATIONAL_INPUT_SCRIPT,
    "encode",
    "branch-outcome",
  ].join("\0") ||
  asyncInvocation.input !== "branch result"
) {
  throw new Error(`unexpected async invocation: ${JSON.stringify(asyncInvocation)}`);
}
const calls = readFileSync(process.env.FM_WINDOWS_SHELL_LOG, "utf8");
for (const expected of [
  "sessionstart:--source startup --pi-prerequisite",
  "cd:--command printf test",
  "arm:--command printf test",
  "turnend:",
  "operational:classify",
  "operational:encode branch-outcome",
]) {
  if (!calls.includes(expected)) throw new Error(`missing ${expected} in:\n${calls}`);
}
JS
)
status=$?
expect_code 0 "$status" "native-Windows Pi shell seams"
[ -z "$out" ] || fail "native-Windows Pi shell seam test printed output: $out"
pass "Pi session-start, pre-tool, turn-end, and operational-input seams invoke Bash owners on native Windows"

printf 'win:7204\n' > "$project/state/.lock"
. "$project/bin/fm-session-lock-lib.sh"
[ "$(fm_session_lock_read_regular "$project/state/.lock")" = win:7204 ] \
  || fail "native Windows lock snapshot rejected a valid tagged lock"
if fm_session_lock_read_regular "$project/state" >/dev/null; then
  fail "native Windows lock snapshot accepted a directory"
fi
pass "Pi instruction and lock snapshots accept regular files on native Windows"
