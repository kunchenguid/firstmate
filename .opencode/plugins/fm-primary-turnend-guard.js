import { spawn } from "node:child_process";
import { existsSync, realpathSync } from "node:fs";
import { join, resolve } from "node:path";
import { encodeFirstmateOperationalInput } from "./lib/fm-operational-input.js";
import { contextDirectory, createTurnEndLatch, promptSession, setupEventSubscription } from "./lib/fm-opencode2.js";

const COORDINATOR_KEY = "__firstmateOpenCodeWatchArm";

function runProcess(command, args, input = "") {
  return new Promise((resolve) => {
    const child = spawn(command, args, {
      stdio: ["pipe", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString();
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolve({ code: 0, stdout: "", stderr: "" }));
    child.on("close", (code) => resolve({ code: code ?? 0, stdout, stderr }));
    // A child that exits before reading stdin makes this write fail with
    // EPIPE; an unhandled stdin error would crash the host process.
    child.stdin.on("error", () => {});
    child.stdin.end(input);
  });
}

async function resolveRoot(anchor) {
  if (!anchor) return "";
  const result = await runProcess("git", ["-C", anchor, "rev-parse", "--show-toplevel"]);
  const root = result.stdout.trim();
  if (result.code === 0 && root) return root;
  return resolvePath(anchor);
}

function resolvePath(anchor) {
  try {
    return realpathSync(anchor);
  } catch {
    return resolve(anchor);
  }
}

// bin/fm-turnend-guard.sh refuses a turn end for one of two reasons. Its
// TURN WOULD END IDLE banner (supervision healthy, but orphaned items) is
// self-describing and must not be framed as a supervision outage; every other
// refusal is the BLIND repair case.
function guardFollowupText(stderr) {
  if (stderr.includes("TURN WOULD END IDLE")) return stderr;
  return "TURN WOULD END BLIND - supervision is off. " +
    "The watcher cycle is missing, failed, or unhealthy. Follow the harness recovery instruction below before ending the turn.\n\n" +
    stderr;
}

function runGuard(root) {
  if (!root) return Promise.resolve({ code: 0, stderr: "" });
  return runProcess(`${root}/bin/fm-turnend-guard.sh`, [], '{"stop_hook_active":false}');
}

// True when the watch-arm coordinator already owns this turn end's follow-up:
// a delivered wake, or a failure it surfaces through its own retry path. A
// successful arm ("armed") settles supervision only, so the guard still runs
// and its TURN WOULD END IDLE refusal can fire for orphaned items.
// The idle refusal is opt-in (config/progress-turnend-guard, which also needs
// config/progress-sweep; docs/configuration.md): without both presence flags a
// successful arm still ends the turn's guard work, exactly as before.
function idleGuardEnabled(root) {
  const config = process.env.FM_CONFIG_OVERRIDE || join(process.env.FM_HOME || root, "config");
  return existsSync(join(config, "progress-turnend-guard")) && existsSync(join(config, "progress-sweep"));
}

async function letWatchArmRun(sessionID, client, root) {
  const coordinator = globalThis[COORDINATOR_KEY];
  if (!coordinator?.ensureArmed) return false;
  const status = await coordinator.ensureArmed(sessionID, client);
  if (status === "armed") return !idleGuardEnabled(root);
  return status === "wake" || status === "failed";
}

export const FmPrimaryTurnendGuard = async ({ client, directory, worktree }) => {
  if (process.env.FM_TASK_ID) return {};
  const root = worktree ? resolvePath(worktree) : await resolveRoot(directory);
  const latch = createTurnEndLatch();

  return {
    event: async ({ event }) => {
      if (event.type !== "session.idle") return;

      const sessionID = event.properties?.sessionID;
      if (!sessionID) return;

      if (latch.consume(sessionID)) return;

      if (await letWatchArmRun(sessionID, client, root)) return;

      const result = await runGuard(root);
      if (result.code !== 2) return;

      try {
        const text = await encodeFirstmateOperationalInput(
          root,
          "turn-end-guard",
          guardFollowupText(result.stderr),
        );
        await client.session.promptAsync({
          path: { id: sessionID },
          body: {
            parts: [{ type: "text", text }],
          },
        });
        latch.exempt(sessionID);
      } catch {
        // Delivery failed: no follow-up was queued, so leave the session
        // unexempted and let its next terminal event run the guard again.
      }
    },
  };
};

function installTurnendGuard(ctx) {
  const anchor = contextDirectory(ctx);
  let rootPromise = null;
  const getRoot = () => (rootPromise ??= resolveRoot(anchor));
  const latch = createTurnEndLatch();
  setupEventSubscription(ctx, async (event) => {
    const sessionID = latch(event);
    if (!sessionID) return;

    if (latch.consume(sessionID)) return;

    const root = await getRoot();
    if (await letWatchArmRun(sessionID, null, root)) return;

    const result = await runGuard(root);
    if (result.code !== 2) return;

    try {
      const text = await encodeFirstmateOperationalInput(
        root,
        "turn-end-guard",
        guardFollowupText(result.stderr),
      );
      await promptSession(ctx, null, sessionID, text);
      latch.exempt(sessionID);
    } catch {
      // Delivery failed: no follow-up was queued, so leave the session
      // unexempted and let its next terminal event run the guard again.
    }
  });
}

export default {
  id: "fm.primary.turnend-guard",
  server: FmPrimaryTurnendGuard,
  setup(ctx) {
    if (process.env.FM_TASK_ID) return;
    installTurnendGuard(ctx);
  },
};
