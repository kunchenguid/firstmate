import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { closeSync, constants, existsSync, fstatSync, lstatSync, openSync, readFileSync, readSync, realpathSync, writeFileSync } from "node:fs";
import { findPackageJSON } from "node:module";
import { dirname, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import {
  classifyFirstmateCurrentOperationalText,
  encodeFirstmateOperationalInput,
  firstmateShellInvocation,
} from "./lib/fm-operational-input.ts";

let guardFollowupActive = false;

type LockOwnership = "owned" | "missing" | "other";
type CleanupDiagnostic = { task: string; outcome: "closed_incomplete" | "retained_incomplete" };
type CompactDigestFacts = { tanglePresent: boolean; queuedWork: boolean; cleanup: CleanupDiagnostic[] };

function cleanupDiagnostics(value: unknown): CleanupDiagnostic[] {
  return Array.isArray(value) ? value.filter((item): item is CleanupDiagnostic =>
    item && typeof item.task === "string" && /^[A-Za-z0-9_-][A-Za-z0-9._-]*$/.test(item.task) &&
    (item.outcome === "closed_incomplete" || item.outcome === "retained_incomplete")) : [];
}

function compactMetadataFacts(status: string): CompactDigestFacts {
  const metadata = status.split("\n").slice(1, -1);
  const factLine = metadata.find((line) => line.startsWith("facts "));
  const flags = /^facts tangle=([01]) queued=([01])$/.exec(factLine ?? "");
  const cleanup = cleanupDiagnostics(metadata.flatMap((line) => {
    const match = /^cleanup (closed_incomplete|retained_incomplete) (\S+)$/.exec(line);
    return match ? [{ outcome: match[1], task: match[2] }] : [];
  }));
  return { cleanup, tanglePresent: flags?.[1] === "1", queuedWork: flags?.[2] === "1" };
}

function cleanupLine({ task, outcome }: CleanupDiagnostic): string {
  return `Backlog cleanup for ${task} reported ${outcome}. Its endpoint or local copy may remain.`;
}
type CompactRefreshState = CompactDigestFacts & {
  version: 7;
  raw: string;
  agentsFingerprint?: string;
  agentsBlock?: boolean;
  observedBytes: number;
  lockVerdict: CompactLockVerdict;
  hardTruncated: boolean;
  reserveTokens: number;
  keepRecentTokens: number;
};
type CompactRefreshBudget = {
  contextWindow: number;
  reserveTokens: number;
  baseTokens: number;
  availableTokens: number;
  deliveredTokens: number;
  omitted: boolean;
};

const compactRefreshStateType = "firstmate-post-compact-refresh";
let compactSettings: { reserveTokens: number; keepRecentTokens: number } | undefined;
let compactRefresh: CompactRefreshState | undefined;
let compactRefreshNotice = "";

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const marker = `${state}/.pi-turnend-extension-loaded`;
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;

function parentPid(pid: string): string {
  const result = spawnSync("ps", ["-o", "ppid=", "-p", pid], { encoding: "utf8" });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

// The session lock names a local pid or, on Windows, a tagged `win:<pid>`
// (fm_session_pid_valid in bin/fm-session-lock-lib.sh owns that shape). Native
// Node on Windows sees Windows pids directly, so a tagged holder is compared
// and probed by its digits. Any other value is no usable identity, "".
function lockHolderPid(lockPid: string): string {
  const tagged = process.platform === "win32" ? /^win:([0-9]+)$/.exec(lockPid) : null;
  const pid = tagged ? tagged[1] : lockPid;
  return /^[1-9][0-9]*$/.test(pid) && pid !== "1" && Number.isSafeInteger(Number(pid)) ? pid : "";
}

function lockOwnership(): LockOwnership {
  const path = `${state}/.lock`;
  let lockPid: string;
  try {
    const file = lstatSync(path);
    if (!file.isFile()) return "other";
    const fd = openSync(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
    try {
      const opened = fstatSync(fd);
      if (!opened.isFile() || opened.dev !== file.dev || opened.ino !== file.ino || opened.size > 32) return "other";
      const bytes = Buffer.alloc(33);
      const bytesRead = readSync(fd, bytes, 0, bytes.length, 0);
      const current = lstatSync(path);
      if (bytesRead !== opened.size || !current.isFile() || current.dev !== opened.dev ||
          current.ino !== opened.ino || current.size !== opened.size ||
          current.mtimeMs !== opened.mtimeMs || current.ctimeMs !== opened.ctimeMs) return "other";
      lockPid = bytes.toString("utf8", 0, bytesRead).replace(/\r?\n$/, "");
    } finally {
      closeSync(fd);
    }
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "ENOENT" ? "missing" : "other";
  }
  const holderPid = lockHolderPid(lockPid);
  if (!holderPid) return "other";
  let pid = String(process.pid);
  for (let i = 0; i < 8; i += 1) {
    if (pid === holderPid) return "owned";
    pid = parentPid(pid);
    if (!pid || pid === "1") break;
  }
  return pidAlive(holderPid) ? "other" : "missing";
}

// A Pi command started from inside the live session, such as the `pi --help`
// capability probe in bin/fm-spawn.sh, auto-loads this extension too and passes
// lockOwnership() through the same ancestor walk. Its pid dies at once, so the
// marker must keep naming the live session above it (#5202). Pid equality with
// the lock is not required because a wrapper such as pi-signed may hold the lock
// while the extension host runs as its child.
function markerNamesLiveAncestor(): boolean {
  let markerPid = "";
  try {
    markerPid = readFileSync(marker, "utf8").split(/\r?\n/)[1] ?? "";
  } catch {
    return false;
  }
  if (!/^[0-9]+$/.test(markerPid) || markerPid === String(process.pid) || !pidAlive(markerPid)) {
    return false;
  }
  let pid = String(process.pid);
  for (let i = 0; i < 8; i += 1) {
    pid = parentPid(pid);
    if (!pid || pid === "1") return false;
    if (pid === markerPid) return true;
  }
  return false;
}

function markLoaded(): void {
  if (!existsSync(state) || lockOwnership() === "other" || markerNamesLiveAncestor()) return;
  writeFileSync(marker, `${extensionVersion}\n${process.pid}\n`);
}

// Pi's session_start reasons are startup | reload | new | resume | fork, and a
// separate session_compact event fires after a compaction. "new" is Pi's /clear
// while reload, resume, and fork all keep prior context.
const sessionstartDeliveryBytes = 512 * 1024;
const defaultCompactReserveTokens = 16384;

type SessionStartContext = {
  sessionManager?: {
    getHeader?: () => { timestamp?: unknown } | null | undefined;
    getSessionId?: () => unknown;
    getBranch?: () => unknown[];
  };
};

function restoredSessionEvidence(ctx: SessionStartContext): boolean {
  try {
    const timestamp = ctx.sessionManager?.getHeader?.()?.timestamp;
    const createdAt = typeof timestamp === "string" ? Date.parse(timestamp) : Number.NaN;
    return Number.isFinite(createdAt) && createdAt < performance.timeOrigin;
  } catch {
    return false;
  }
}

function startupRebuildSource(ctx: SessionStartContext): "resume" | "fork" | undefined {
  const args = process.argv.slice(2);
  const restored = restoredSessionEvidence(ctx);
  for (const arg of args) {
    if (arg === "--fork" || arg.startsWith("--fork=")) return "fork";
    if (
      restored && (
        arg === "-c" || arg === "--continue" ||
        arg === "-r" || arg === "--resume" ||
        arg === "--session" || arg.startsWith("--session=") ||
        arg === "--session-id" || arg.startsWith("--session-id=")
      )
    ) return "resume";
  }
  return undefined;
}
const sessionstartTruncatedMarker =
  "\n\nPI SESSION-START DELIVERY TRUNCATED - the digest exceeded 512 KiB. " +
  "Treat omitted context as unread and inspect the named files directly before acting on it.";
const sessionstartManualFallback =
  "Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions.";
const sessionstartIneligibleExit = 3;
const sessionstartRetireTimeoutMs = 1000;

// One active generation owns native startup from child launch through context
// claim. Replacement activates first, serially retires every predecessor, and
// lets only the matching session id claim one persistent provider prerequisite.
type SessionstartSource = "startup" | "clear" | "resume" | "fork" | "compact";
type SessionstartResult =
  | { kind: "ready"; raw: string; agentsFingerprint?: string; agentsBlock?: boolean; observedBytes: number; hardTruncated: boolean; lockVerdict?: CompactLockVerdict; facts?: CompactDigestFacts }
  | { kind: "empty" | "failed"; observedBytes: number; lockVerdict?: CompactLockVerdict; facts?: CompactDigestFacts }
  | { kind: "ineligible" | "cancelled" };
type SessionstartMessage = {
  customType: "firstmate-sessionstart-nudge";
  content: string;
  display: false;
  details: { kind: "session-start" };
};
type SessionstartGeneration = {
  id: number;
  sessionId: string;
  source: SessionstartSource;
  stopping: boolean;
  delivered: boolean;
  child: ChildProcess | null;
  processGroupId: number | null;
  childClosed: boolean;
  childClose: Promise<void> | null;
  stopPromise: Promise<void> | null;
  result: Promise<SessionstartResult>;
};

let nextSessionstartGenerationId = 0;
let activeSessionstartGeneration: SessionstartGeneration | null = null;

function sessionIdFromContext(ctx: SessionStartContext): string {
  try {
    return String(ctx.sessionManager?.getSessionId?.() ?? "");
  } catch {
    return "";
  }
}

function sessionstartGenerationIsLive(generation: SessionstartGeneration): boolean {
  return activeSessionstartGeneration === generation && !generation.stopping;
}

function signalSessionstartChild(child: ChildProcess, signal: NodeJS.Signals): void {
  const pid = child.pid;
  if (!pid) return;
  if (process.platform === "win32") {
    const args = ["/pid", String(pid), "/t"];
    if (signal === "SIGKILL") args.push("/f");
    spawnSync("taskkill", args, { stdio: "ignore" });
    return;
  }
  try {
    process.kill(-pid, signal);
  } catch {
    try {
      child.kill(signal);
    } catch {
    }
  }
}

function sessionstartProcessGroupAlive(processGroupId: number): boolean {
  try {
    process.kill(-processGroupId, 0);
    return true;
  } catch {
    return false;
  }
}

function waitForSessionstartProcessGroupExit(
  processGroupId: number,
  timeoutMs: number,
): Promise<void> {
  return new Promise((resolveWait) => {
    const startedAt = Date.now();
    const poll = (): void => {
      if (!sessionstartProcessGroupAlive(processGroupId) || Date.now() - startedAt >= timeoutMs) {
        resolveWait();
        return;
      }
      setTimeout(poll, 10);
    };
    poll();
  });
}

function waitForSessionstartClose(generation: SessionstartGeneration, timeoutMs: number): Promise<void> {
  if (generation.childClosed || !generation.childClose) return Promise.resolve();
  return new Promise((resolveWait) => {
    const timer = setTimeout(resolveWait, timeoutMs);
    void generation.childClose?.then(() => {
      clearTimeout(timer);
      resolveWait();
    });
  });
}

function stopSessionstartGeneration(generation: SessionstartGeneration): Promise<void> {
  if (generation.stopPromise) return generation.stopPromise;
  generation.stopping = true;
  generation.stopPromise = (async () => {
    const child = generation.child;
    if (process.platform === "win32") {
      if (!child || generation.childClosed) {
        await generation.result;
        return;
      }
      signalSessionstartChild(child, "SIGTERM");
      await waitForSessionstartClose(generation, sessionstartRetireTimeoutMs);
      if (!generation.childClosed) {
        signalSessionstartChild(child, "SIGKILL");
        await waitForSessionstartClose(generation, sessionstartRetireTimeoutMs);
      }
      return;
    }
    const processGroupId = generation.processGroupId;
    if (!child || !processGroupId) {
      await generation.result;
      return;
    }
    try {
      process.kill(-processGroupId, "SIGTERM");
    } catch {
    }
    await waitForSessionstartProcessGroupExit(processGroupId, sessionstartRetireTimeoutMs);
    if (sessionstartProcessGroupAlive(processGroupId)) {
      try {
        process.kill(-processGroupId, "SIGKILL");
      } catch {
      }
      await waitForSessionstartProcessGroupExit(processGroupId, sessionstartRetireTimeoutMs);
    }
  })();
  return generation.stopPromise;
}

const readOnlySessionHeading = "●  READ-ONLY SESSION - FLEET LOCK OWNERSHIP WAS NOT VERIFIED";
const readOnlySessionVerdict = `${readOnlySessionHeading}\n` +
  "●  Operate read-only until this resolves - do not spawn, steer, merge, or\n" +
  "●  otherwise mutate fleet state from this session.";

type CompactLockVerdict = "owned" | "read-only" | "unavailable";

function compactLockVerdict(status: string): CompactLockVerdict {
  if (status === "owned\n" || compactLockOwnerPid(status)) return "owned";
  if (status === "read-only\n") return "read-only";
  return "unavailable";
}

function compactLockOwnerPid(status: string): string | undefined {
  return /^owned ((?:win:)?[1-9][0-9]*)\r?\n$/.exec(status)?.[1];
}

function compactLockInstruction(verdict: CompactLockVerdict): string {
  if (verdict === "owned") return "Fleet lock ownership verified for this session.\n\n";
  if (verdict === "read-only") return readOnlySessionVerdict + "\n\n";
  return "Fleet lock ownership could not be verified. Verify this session owns the fleet lock before mutating fleet state.\n\n";
}

type CompactDeliverySnapshot = { verdict: CompactLockVerdict; bytes?: Buffer; fingerprint?: string };

function snapshotCompactDelivery(): Promise<CompactDeliverySnapshot> {
  return new Promise((done) => {
    const unavailable: CompactDeliverySnapshot = { verdict: "unavailable" };
    const detached = process.platform !== "win32";
    const child = spawn(process.execPath, [
      resolve(extensionDir, "lib/fm-sessionstart-supervisor.mjs"),
      "--delivery-snapshot", `${root}/AGENTS.md`, `${state}/.lock`, `${root}/bin/fm-session-lock-lib.sh`,
    ], { detached, stdio: ["ignore", "pipe", "ignore"] });
    const chunks: Buffer[] = [];
    let bytes = 0;
    const abort = () => {
      clearTimeout(timer);
      try {
        if (detached && child.pid) process.kill(-child.pid, "SIGKILL");
        else child.kill("SIGKILL");
      } catch {}
      child.stdout.destroy();
      child.unref();
      done(unavailable);
    };
    const timer = setTimeout(abort, 3500);
    child.stdout.on("data", (chunk: Buffer) => {
      bytes += chunk.length;
      if (bytes > 700000) abort();
      else chunks.push(chunk);
    });
    child.once("error", abort);
    child.once("close", (code) => {
      clearTimeout(timer);
      if (code === 0 && bytes <= 700000) {
        try {
          const { verdict, fingerprint, instructions } = JSON.parse(Buffer.concat(chunks).toString("utf8"));
          if ((verdict === "owned" || verdict === "read-only") && typeof instructions === "string" &&
              typeof fingerprint === "string" && /^sha256:[a-f0-9]{64}$/.test(fingerprint)) {
            done({ verdict, fingerprint, bytes: Buffer.from(instructions, "base64") });
            return;
          }
        } catch {}
      }
      done(unavailable);
    });
  });
}

function runSessionstartHook(generation: SessionstartGeneration): Promise<SessionstartResult> {
  return new Promise((resolveResult) => {
    let settled = false;
    let closeChild: () => void = () => {};
    const settle = (result: SessionstartResult): void => {
      if (settled) return;
      settled = true;
      resolveResult(result);
    };
    const supervised = process.platform !== "win32";
    const runner = `${root}/bin/fm-sessionstart-run.sh`;
    const invocation = supervised
      ? {
          command: "node",
          args: [
            `${extensionDir}/lib/fm-sessionstart-supervisor.mjs`,
            runner,
            "--source",
            generation.source,
            "--pi-prerequisite",
          ],
        }
      : firstmateShellInvocation(
          runner,
          ["--source", generation.source, "--pi-prerequisite"],
        );
    let observedBytes = 0;
    let child: ChildProcess;
    try {
      child = spawn(
        invocation.command,
        invocation.args,
        {
          detached: supervised,
          stdio: supervised
            ? ["ignore", "pipe", "ignore", "ipc"]
            : generation.source === "compact"
              ? ["ignore", "pipe", "ignore", "ignore", "pipe"]
              : ["ignore", "pipe", "ignore"],
        },
      );
    } catch {
      settle(generation.stopping ? { kind: "cancelled" } : { kind: "failed", observedBytes });
      return;
    }
    generation.child = child;
    generation.processGroupId = child.pid ?? null;
    generation.childClose = new Promise<void>((resolveClose) => {
      closeChild = resolveClose;
    });
    const chunks: Buffer[] = [];
    let retainedBytes = 0;
    let truncated = false;
    let lockStatus = "";
    let pendingCompletion: { code: number | null; bytes: number } | null = null;
    const unrefSupervisor = (): void => {
      if (!supervised) return;
      child.unref();
      child.channel?.unref?.();
      const stdout = child.stdout as (NodeJS.ReadableStream & { unref?: () => void }) | null;
      stdout?.unref?.();
    };
    const markClosed = (): void => {
      if (generation.childClosed) return;
      generation.childClosed = true;
      if (generation.child === child) generation.child = null;
      generation.processGroupId = null;
      closeChild();
    };
    const retainedDigest = () => {
      const digest = Buffer.concat(chunks).toString("utf8");
      return generation.source === "compact" ? digest.trimStart() : digest.trim();
    };
    const complete = (code: number | null): void => {
      unrefSupervisor();
      if (generation.stopping) {
        settle({ kind: "cancelled" });
        return;
      }
      if (code === sessionstartIneligibleExit) {
        settle({ kind: "ineligible" });
        return;
      }
      const raw = retainedDigest();
      const [verdictLine, ...metadata] = lockStatus.split("\n");
      const facts = compactMetadataFacts(lockStatus);
      const fingerprintLine = metadata.find((line) => line.startsWith("agents ")) ?? "";
      const verdict = verdictLine + "\n";
      const lockVerdict = compactLockVerdict(verdict);
      const agentsMetadata = /^agents (sha256:[0-9a-f]{64})( block)?$/.exec(fingerprintLine);
      const agentsFingerprint = agentsMetadata?.[1];
      if (code !== 0) {
        settle({ kind: "failed", observedBytes, lockVerdict, facts });
        return;
      }
      if (!raw) {
        settle({ kind: "empty", observedBytes, lockVerdict, facts });
        return;
      }
      settle({
        kind: "ready",
        raw: truncated ? `${raw}${sessionstartTruncatedMarker}` : raw,
        observedBytes,
        lockVerdict,
        facts,
        agentsFingerprint,
        agentsBlock: Boolean(agentsMetadata?.[2]),
        hardTruncated: truncated,
      });
    };
    const completePending = (): void => {
      if (!pendingCompletion || observedBytes < pendingCompletion.bytes) return;
      complete(pendingCompletion.code);
      pendingCompletion = null;
    };
    child.stdout?.on("data", (chunk: Buffer) => {
      observedBytes += chunk.length;
      if (retainedBytes >= sessionstartDeliveryBytes) {
        truncated = true;
        completePending();
        return;
      }
      const remaining = sessionstartDeliveryBytes - retainedBytes;
      const retained = chunk.length <= remaining ? chunk : chunk.subarray(0, remaining);
      chunks.push(retained);
      retainedBytes += retained.length;
      if (retained.length !== chunk.length) truncated = true;
      completePending();
    });
    if (!supervised) {
      child.stdio[4]?.on("data", (chunk: Buffer) => {
        lockStatus = (lockStatus + chunk.toString()).slice(0, 524288);
      });
    }
    if (supervised) {
      child.on("message", (message: unknown) => {
        const result = message as { type?: unknown; code?: unknown; bytes?: unknown; lockStatus?: unknown };
        if (result.type !== "result" ||
            (typeof result.code !== "number" && result.code !== null) ||
            typeof result.bytes !== "number") return;
        lockStatus = typeof result.lockStatus === "string" ? result.lockStatus : "";
        pendingCompletion = { code: result.code, bytes: result.bytes };
        completePending();
      });
    }
    child.on("error", () => {
      markClosed();
      settle(generation.stopping ? { kind: "cancelled" } : { kind: "failed", observedBytes, lockVerdict: compactLockVerdict(lockStatus.split("\n")[0] + "\n"), facts: compactMetadataFacts(lockStatus) });
    });
    child.on("close", (code) => {
      markClosed();
      if (supervised) {
        settle(generation.stopping ? { kind: "cancelled" } : { kind: "failed", observedBytes, lockVerdict: compactLockVerdict(lockStatus.split("\n")[0] + "\n"), facts: compactMetadataFacts(lockStatus) });
        return;
      }
      complete(code);
    });
  });
}

function createSessionstartGeneration(
  source: SessionstartSource,
  sessionId: string,
): SessionstartGeneration {
  const previous = activeSessionstartGeneration;
  const generation: SessionstartGeneration = {
    id: ++nextSessionstartGenerationId,
    sessionId,
    source,
    stopping: false,
    delivered: false,
    child: null,
    processGroupId: null,
    childClosed: false,
    childClose: null,
    stopPromise: null,
    result: Promise.resolve({ kind: "cancelled" }),
  };
  activeSessionstartGeneration = generation;
  generation.result = (async (): Promise<SessionstartResult> => {
    if (previous) await stopSessionstartGeneration(previous);
    if (!sessionstartGenerationIsLive(generation)) return { kind: "cancelled" };
    return runSessionstartHook(generation);
  })();
  return generation;
}

function sessionstartMessage(
  generation: SessionstartGeneration,
  result: SessionstartResult,
): SessionstartMessage | undefined {
  let raw = result.kind === "ready" ? result.raw : "";
  if (!raw && result.kind === "failed") {
    raw = sessionstartManualFallback;
  } else if (!raw && ["startup", "clear", "compact"].includes(generation.source) &&
      result.kind === "empty") {
    raw = sessionstartManualFallback;
  }
  if (!raw) return undefined;
  try {
    // The wrapper already returns an encoded nudge on a context-preserving
    // open, so only an unencoded digest or fallback needs the marker added.
    const content = classifyFirstmateCurrentOperationalText(raw)
      ? raw
      : encodeFirstmateOperationalInput("session-start", raw);
    return {
      customType: "firstmate-sessionstart-nudge",
      content,
      display: false,
      details: { kind: "session-start" },
    };
  } catch {
    return undefined;
  }
}

async function claimSessionstartResult(
  generation: SessionstartGeneration,
  ctx?: SessionStartContext,
): Promise<SessionstartResult | undefined> {
  const result = await generation.result;
  if (!sessionstartGenerationIsLive(generation) || generation.delivered) return undefined;
  const currentSessionId = ctx ? sessionIdFromContext(ctx) : "";
  if (generation.sessionId && currentSessionId && generation.sessionId !== currentSessionId) {
    return undefined;
  }
  generation.delivered = true;
  return result;
}

async function claimSessionstartMessage(
  generation: SessionstartGeneration,
  ctx?: SessionStartContext,
): Promise<SessionstartMessage | undefined> {
  const result = await claimSessionstartResult(generation, ctx);
  if (!result) return undefined;
  return sessionstartMessage(generation, result);
}

function utf8Bytes(value: string): number {
  return Buffer.byteLength(value, "utf8");
}

function serializedBytes(value: unknown): number {
  try {
    return utf8Bytes(JSON.stringify(value));
  } catch {
    return 0;
  }
}

const contextMetadataKeys = new Set([
  "role", "type", "cache_control", "cachePoint", "timestamp", "id", "status", "thoughtSignature",
  "encrypted_content", "tool_call_id", "call_id", "signature", "customType", "display",
]);
const contextDataKeys = new Set(["arguments", "args", "input", "response", "json"]);

function contextBytes(value: unknown, definition = false, depth = 0): number {
  if (typeof value === "string") return utf8Bytes(value);
  if (value == null) return 0;
  if (depth >= 64) return Infinity;
  if (Array.isArray(value)) return value.reduce((sum, item) => sum + contextBytes(item, definition, depth + 1), 0);
  if (typeof value !== "object") return utf8Bytes(String(value));
  return Object.entries(value).reduce((sum, [key, item]) => {
    if (!definition && contextMetadataKeys.has(key)) return sum;
    return sum + (definition ? utf8Bytes(key) : 0) + contextBytes(item, definition || contextDataKeys.has(key), depth + 1);
  }, 0);
}

const unmeasurableContentTypes = new Set([
  "item_reference", "image", "image_url", "input_image", "document", "file", "input_file",
  "input_audio", "audio", "audio_url", "input_video", "video", "video_url",
]);

function hasUnmeasurableContext(item: unknown, depth = 0): boolean {
  if (!item || typeof item !== "object") return false;
  if (depth >= 64) return true;
  if (Array.isArray(item)) return item.some((value) => hasUnmeasurableContext(value, depth + 1));
  const part = item as Record<string, unknown>;
  if (unmeasurableContentTypes.has(String(part.type)) || part.inlineData || part.fileData || part.image || part.document || part.video || part.audio) return true;
  const functionResponse = part.functionResponse as { parts?: unknown } | undefined;
  return [part.content, part.parts, part.output, part.toolResult, functionResponse?.parts]
    .some((value) => hasUnmeasurableContext(value, depth + 1));
}

type ProviderTextBlock = { type?: string; text?: string; cache_control?: unknown; cachePoint?: unknown; tool?: unknown };
type ProviderMessage = { role?: string; content?: string | ProviderTextBlock[]; parts?: ProviderTextBlock[]; toolsAdded?: unknown };
const refreshProviderApis = new Set(["openai-completions", "openai-responses", "azure-openai-responses", "openai-codex-responses", "anthropic-messages", "google-generative-ai", "google-vertex", "mistral-conversations", "bedrock-converse-stream", "pi-messages"]);

async function refreshDestination(model: ExtensionContext["model"]): Promise<string | undefined> {
  if (!model || model.api === "pi-virtual") return;
  if (model.api !== "azure-openai-responses") {
    return model.id;
  }
  try {
    const resolver = await import("@earendil-works/pi-ai/api/azure-openai-config").catch(async () => {
      const manifest = findPackageJSON("@earendil-works/pi-ai", pathToFileURL(realpathSync(process.argv[1])));
      if (!manifest) return undefined;
      const entry = JSON.parse(readFileSync(manifest, "utf8")).exports?.["./api/*"]?.import;
      if (typeof entry !== "string") return undefined;
      return import(pathToFileURL(resolve(dirname(manifest), entry.replace("*", "azure-openai-config"))).href);
    });
    return resolver?.resolveDeploymentName(model);
  } catch {
    return undefined;
  }
}


function warnCompactRefresh(ctx: { hasUI: boolean; ui: { notify(message: string, level: "warning"): void } }, notice: string): void {
  if (ctx.hasUI) ctx.ui.notify(notice, "warning");
  else console.error(notice);
}

function restoreCompactRefresh(ctx: SessionStartContext): void {
  compactRefresh = undefined;
  compactRefreshNotice = "";
  const branch = ctx.sessionManager?.getBranch?.();
  if (!Array.isArray(branch)) return;
  let latestCompactionIndex = -1;
  for (let i = branch.length - 1; i >= 0; i -= 1) {
    const entry = branch[i] as { type?: unknown };
    if (entry?.type === "compaction") {
      latestCompactionIndex = i;
      break;
    }
  }
  if (latestCompactionIndex < 0) return;
  for (let i = branch.length - 1; i > latestCompactionIndex; i -= 1) {
    const entry = branch[i] as { type?: unknown; customType?: unknown; data?: unknown };
    if (entry?.type !== "custom" || entry.customType !== compactRefreshStateType) continue;
    const data = entry.data as (Partial<Omit<CompactRefreshState, "version">> & { version?: unknown }) | undefined;
    if (
      (data?.version === 1 || data?.version === 2 || data?.version === 3 || data?.version === 4 || data?.version === 5 || data?.version === 6 || data?.version === 7) && typeof data.raw === "string" &&
      Number.isFinite(data.observedBytes) && typeof data.hardTruncated === "boolean" &&
      Number.isFinite(data.reserveTokens) && Number.isFinite(data.keepRecentTokens)
    ) {
      const verdict: unknown = data.lockVerdict;
      compactRefresh = {
        ...data as CompactRefreshState,
        version: 7,
        cleanup: cleanupDiagnostics(data.cleanup),
        tanglePresent: data.version === 4
          ? /^TANGLE: At digest render time the primary checkout was on feature branch .+ \(expected .+\)\. Its current state requires rechecking\.$/m.test(data.raw)
          : (data.version === 5 || data.version === 6 || data.version === 7) && data.tanglePresent === true,
        queuedWork: (data.version === 5 || data.version === 6 || data.version === 7) && data.queuedWork === true,
        raw: data.version === 7 && data.agentsBlock === true ? data.raw : "",
        lockVerdict: verdict === "owned" ? "owned" : verdict === "read-only" || verdict === readOnlySessionVerdict ? "read-only" : "unavailable",
      };
    }
    return;
  }
}

function compactRefreshSourceIndex(): string {
  return (
    `Read ${root}/AGENTS.md completely before acting on omitted instructions. The current on-disk AGENTS.md supersedes every retained instruction copy and must be read before fleet action. ` +
    `If omitted, read captain.md, captain-shared.md, and learnings.md under ${fmHome}/data.`
  );
}

const compactRefreshPointerBody = `POST-COMPACTION REFRESH OMITTED FOR CONTEXT SAFETY. ${compactRefreshSourceIndex()}`;
let compactRefreshPrefix: string | undefined;

function fullCompactRefresh(refresh: CompactRefreshState, header: string): string | undefined {
  return refresh.raw && !refresh.hardTruncated ? header + refresh.raw : undefined;
}

function compactRefreshContent(
  refresh: CompactRefreshState,
  fits: (content: string) => boolean,
  header: string,
  pointer: string,
  instructionEnd: number,
): { content: string; deliveredTokens: number; omitted: boolean } | undefined {
  if (!refresh.raw) {
    return fits(pointer) ? { content: pointer, deliveredTokens: utf8Bytes(pointer), omitted: true } : undefined;
  }
  const marker =
    `\n\nPI POST-COMPACTION REFRESH TRUNCATED FOR CONTEXT SAFETY - the refresh contained ` +
    `${refresh.raw.length} available characters from ${refresh.observedBytes} observed output bytes. ` +
    `${compactRefreshSourceIndex()}`;
  let content = header + refresh.raw.slice(0, instructionEnd) + marker;
  if (!fits(content)) {
    return fits(pointer) ? { content: pointer, deliveredTokens: utf8Bytes(pointer), omitted: true } : undefined;
  }
  let low = instructionEnd + 1;
  let high = refresh.raw.length;
  while (low <= high) {
    const middle = Math.floor((low + high) / 2);
    const next = refresh.raw.charCodeAt(middle);
    const prior = refresh.raw.charCodeAt(middle - 1);
    const splitsPair = prior >= 0xd800 && prior <= 0xdbff && next >= 0xdc00 && next <= 0xdfff;
    const candidate = header + refresh.raw.slice(0, splitsPair ? middle - 1 : middle) + marker;
    if (fits(candidate)) {
      content = candidate;
      low = middle + 1;
    } else {
      high = middle - 1;
    }
  }
  return { content, deliveredTokens: utf8Bytes(content), omitted: true };
}

function compactRefreshBudget(
  pi: ExtensionAPI,
  refresh: CompactRefreshState,
  baseTokens: number,
  ctx: ExtensionContext,
  outputTokens: number,
  windowCeiling = Infinity,
): Omit<CompactRefreshBudget, "deliveredTokens" | "omitted"> | undefined {
  const validWindow = (window: unknown): window is number =>
    typeof window === "number" && Number.isFinite(window) && window > 0;
  const selectedWindow = ctx.model?.contextWindow;
  const window = validWindow(selectedWindow) ? selectedWindow : ctx.getContextUsage?.()?.contextWindow;
  if (!validWindow(window)) return undefined;
  const contextWindow = Math.min(window, windowCeiling);
  const settings = pi.getSettings?.();
  const model = ctx.model;
  const compaction = settings?.compaction;
  const modelReserve = model?.provider && model.id
    ? compaction?.modelOverrides?.[`${model.provider}/${model.id}`]?.reserveTokens
    : undefined;
  const configuredReserve = modelReserve ?? compaction?.reserveTokens ?? defaultCompactReserveTokens;
  const selectedReserve = settings && Number.isSafeInteger(configuredReserve) && configuredReserve >= 0
    ? configuredReserve
    : Math.max(refresh.reserveTokens, defaultCompactReserveTokens);
  const reserveTokens = Math.min(contextWindow, Math.max(selectedReserve, outputTokens));
  const availableTokens = Math.max(0, Math.floor(contextWindow - reserveTokens - baseTokens));
  return { contextWindow, reserveTokens, baseTokens, availableTokens };
}

function runGuard(): Promise<{ code: number; stderr: string }> {
  return new Promise((resolveResult) => {
    const invocation = firstmateShellInvocation(`${root}/bin/fm-turnend-guard.sh`, []);
    let child: ChildProcess;
    try {
      child = spawn(invocation.command, invocation.args, {
        stdio: ["pipe", "ignore", "pipe"],
      });
    } catch {
      resolveResult({ code: 0, stderr: "" });
      return;
    }
    let stderr = "";
    child.stderr?.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolveResult({ code: 0, stderr: "" }));
    child.on("close", (code) => resolveResult({ code: code ?? 0, stderr }));
    child.stdin?.on("error", () => {});
    child.stdin?.end('{"stop_hook_active":false}');
  });
}

// PreToolUse seatbelts (bin/fm-arm-pretool-check.sh, docs/arm-pretool-check.md;
// bin/fm-cd-pretool-check.sh, docs/cd-guard.md). Both piggyback on this same
// extension file rather than separate ones so no extra Pi -e flag is needed at
// launch - the primary already loads this file for the turn-end guard, and
// pi.on("tool_call", ...) can block (verified 2026-07-09 against pi 0.80.5:
// returning {block: true} prevents the bash command from running). Each owner
// script owns its own decision and is inert outside the real primary checkout.
function runChecker(script: string, command: string): Promise<{ code: number; stderr: string }> {
  return new Promise((resolveResult) => {
    const invocation = firstmateShellInvocation(
      `${root}/bin/${script}`,
      ["--command", command],
    );
    let child: ChildProcess;
    try {
      child = spawn(invocation.command, invocation.args, {
        stdio: ["ignore", "ignore", "pipe"],
      });
    } catch {
      resolveResult({ code: 0, stderr: "" });
      return;
    }
    let stderr = "";
    child.stderr?.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolveResult({ code: 0, stderr: "" }));
    child.on("close", (code) => resolveResult({ code: code ?? 0, stderr }));
  });
}

function runPretoolCheck(command: string): Promise<{ code: number; stderr: string }> {
  return runChecker("fm-arm-pretool-check.sh", command);
}

function runCdCheck(command: string): Promise<{ code: number; stderr: string }> {
  return runChecker("fm-cd-pretool-check.sh", command);
}

export default function (pi: ExtensionAPI) {
  let sessionstartGeneration: SessionstartGeneration | null = null;
  let sessionstartExitListenerRegistered = false;
  const cleanupSessionstartOnProcessExit = (): void => {
    const generation = sessionstartGeneration;
    if (!generation) return;
    if (process.platform === "win32") {
      if (generation.child) signalSessionstartChild(generation.child, "SIGKILL");
      return;
    }
    const processGroupId = generation.processGroupId;
    if (!processGroupId) {
      if (generation.child) signalSessionstartChild(generation.child, "SIGKILL");
      return;
    }
    try {
      process.kill(-processGroupId, "SIGKILL");
    } catch {
    }
  };
  const registerSessionstartExitListener = (): void => {
    if (sessionstartExitListenerRegistered) return;
    process.once("exit", cleanupSessionstartOnProcessExit);
    sessionstartExitListenerRegistered = true;
  };
  const removeSessionstartExitListener = (): void => {
    if (!sessionstartExitListenerRegistered) return;
    process.removeListener("exit", cleanupSessionstartOnProcessExit);
    sessionstartExitListenerRegistered = false;
  };
  registerSessionstartExitListener();

  pi.on?.("session_start", (event, ctx) => {
    restoreCompactRefresh(ctx);
    const reason = String((event as { reason?: unknown }).reason ?? "");
    const source = reason === "startup"
      ? startupRebuildSource(ctx) ?? "startup"
      : { new: "clear", resume: "resume", fork: "fork" }[reason];
    markLoaded();
    if (!source) return;
    registerSessionstartExitListener();
    sessionstartGeneration = createSessionstartGeneration(
      source as SessionstartSource,
      sessionIdFromContext(ctx),
    );
  });

  pi.on?.("session_tree", (_event, ctx) => {
    restoreCompactRefresh(ctx);
  });

  pi.on?.("before_agent_start", async (_event, ctx) => {
    const generation = sessionstartGeneration;
    if (!generation || generation.source === "compact") return;
    const message = await claimSessionstartMessage(generation, ctx);
    return message ? { message } : undefined;
  });

  pi.on?.("session_before_compact", (event) => {
    // keepRecentTokens is captured and persisted (see CompactRefreshState) but
    // deliberately not folded into compactRefreshBudget: retained messages
    // already appear in the rebuilt event.messages that the single base-context
    // estimate sums, so adding it would double-count retained context and
    // shrink the refresh with no safety benefit.
    compactSettings = {
      reserveTokens: event.preparation.settings.reserveTokens,
      keepRecentTokens: event.preparation.settings.keepRecentTokens,
    };
  });

  // Pi's compaction equivalent shares startup's generation ownership and
  // cancellation - a stale or superseded compaction cannot deliver - but never
  // delivers through before_agent_start or an optionless sendMessage. A
  // persistent full custom message would refill the context Pi just reduced
  // and would itself enter a later summarization span, so the bounded result
  // becomes durable extension state instead; the context hook below injects it
  // ephemerally within the selected model's live budget on every later
  // provider request.
  pi.on?.("session_compact", async (_event, ctx) => {
    const reserveTokens = compactSettings?.reserveTokens ?? defaultCompactReserveTokens;
    const keepRecentTokens = compactSettings?.keepRecentTokens ?? 20000;
    compactSettings = undefined;
    registerSessionstartExitListener();
    const generation = createSessionstartGeneration("compact", sessionIdFromContext(ctx));
    sessionstartGeneration = generation;
    const result = await claimSessionstartResult(generation, ctx);
    if (!result) return;
    if (result.kind === "ineligible" || result.kind === "cancelled") {
      compactRefresh = undefined;
      compactRefreshNotice = "";
      return;
    }
    const agentsFingerprint = result.kind === "ready" ? result.agentsFingerprint : undefined;
    const raw = result.kind === "ready" && agentsFingerprint ? result.raw : "";
    const refresh: CompactRefreshState = {
      version: 7,
      tanglePresent: result.facts?.tanglePresent ?? false,
      queuedWork: result.facts?.queuedWork ?? false,
      cleanup: result.facts?.cleanup ?? [],
      raw,
      agentsFingerprint: raw ? agentsFingerprint : undefined,
      agentsBlock: result.kind === "ready" && result.agentsBlock,
      observedBytes: "observedBytes" in result ? result.observedBytes : 0,
      lockVerdict: result.lockVerdict ?? "unavailable",
      hardTruncated: result.kind === "ready" ? result.hardTruncated : false,
      reserveTokens,
      keepRecentTokens,
    };
    compactRefreshNotice = "";
    if (refresh.cleanup.length) warnCompactRefresh(ctx, refresh.cleanup.map(cleanupLine).join("\n"));
    try {
      pi.appendEntry(compactRefreshStateType, refresh);
    } catch {
      compactRefresh = undefined;
      warnCompactRefresh(ctx, `Firstmate SUPPRESSED its post-compaction refresh because it could not save the refresh entry ` +
        `(observed ${refresh.observedBytes} refresh bytes, delivered 0 bytes, headroom unavailable, available bytes unavailable). Read ${root}/AGENTS.md before continuing.`);
      return;
    }
    compactRefresh = refresh;
    if (!raw) {
      warnCompactRefresh(ctx, `Firstmate could not rebuild its post-compaction digest ` +
        `(observed ${refresh.observedBytes} refresh bytes, delivered 0 bytes, headroom unavailable). Read ${root}/AGENTS.md before continuing.`);
    }
  });

  pi.on?.("session_shutdown", async () => {
    const generation = sessionstartGeneration;
    try {
      if (generation) await stopSessionstartGeneration(generation);
    } finally {
      if (sessionstartGeneration === generation) sessionstartGeneration = null;
      removeSessionstartExitListener();
      compactSettings = undefined;
      compactRefresh = undefined;
      compactRefreshNotice = "";
    }
  });

  const refreshMarker = `Firstmate refresh slot ${randomUUID()}`;
  const readInstructions = `Read ${root}/AGENTS.md before continuing.`;
  const warn = (ctx: ExtensionContext, notice: string): void => {
    const sizes = notice.includes("observed ") ? "" :
      ` Observed ${compactRefresh?.observedBytes ?? 0} refresh bytes, delivered 0 bytes.`;
    const diagnostic = notice + sizes + (/available [0-9]+ bytes/.test(notice) ? "" : " Available bytes unavailable.");
    if (compactRefreshNotice !== diagnostic) {
      compactRefreshNotice = diagnostic;
      warnCompactRefresh(ctx, diagnostic);
    }
  };

  const measureRefresh = (delivery: CompactDeliverySnapshot, baseTokens: number, ctx: ExtensionContext, outputTokens: number, windowCeiling: number) => {
    if (!compactRefresh) return;
    if (compactRefreshPrefix === undefined) {
      try {
        const pointer = encodeFirstmateOperationalInput("session-start", compactRefreshPointerBody);
        compactRefreshPrefix = pointer.slice(0, pointer.length - compactRefreshPointerBody.length);
      } catch {
        warn(ctx, `Firstmate SUPPRESSED its post-compaction refresh because it could not encode the instruction pointer ` +
          `(measured base ${baseTokens} bytes, window ${ctx.model?.contextWindow ?? "unavailable"}, headroom unavailable). ${readInstructions}`);
        return undefined;
      }
    }
    const rendered = compactRefresh;
    const { verdict } = delivery;
    let instructionEnd = 0;
    let refresh = rendered;
    if (refresh.raw) {
      const bytes = refresh.version === 7 && refresh.agentsBlock === true && refresh.agentsFingerprint ? delivery.bytes : undefined;
      const fingerprint = bytes && delivery.fingerprint;
      const marker = "Apply it as the current Firstmate instruction contract.\n\n";
      const start = refresh.raw.indexOf(marker);
      const instructions = bytes?.toString("utf8");
      if (start >= 0 && instructions && bytes?.equals(Buffer.from(instructions, "utf8")) &&
          refresh.raw.startsWith(instructions, start + marker.length)) {
        instructionEnd = start + marker.length + instructions.length;
      }
      if (!fingerprint || refresh.agentsFingerprint !== fingerprint ||
          instructionEnd === 0) {
        refresh = { ...refresh, raw: "" };
        instructionEnd = 0;
      }
    }
    const cleanup = rendered.cleanup.map(cleanupLine);
    if (cleanup.length && refresh.raw) {
      refresh = { ...refresh, raw: refresh.raw.slice(0, instructionEnd) + refresh.raw.slice(instructionEnd).split("\n").filter(line => !cleanup.includes(line)).join("\n") };
    }
    const cleanupGuidance = cleanup.length ? cleanup.join("\n") + "\n\n" : "";
    const tangleGuidance = !rendered.tanglePresent ? "" : verdict === "owned"
      ? "Recheck the primary checkout and obtain current guarded repair guidance if the tangle persists.\n\n"
      : "Do not mutate the primary checkout. Leave worktree repair to a verified fleet-lock holder.\n\n";
    const queueGuidance = !rendered.queuedWork ? "" : verdict === "owned"
      ? "Recheck pending main-session wakes and present current rows with bin/fm-wake-drain.sh.\n\n"
      : "Do not drain or acknowledge wakes. Leave pending wake work to a verified fleet-lock holder.\n\n";
    const header = compactRefreshPrefix + compactLockInstruction(verdict) + cleanupGuidance + tangleGuidance + queueGuidance;
    const pointer = header + compactRefreshPointerBody;
    const full = fullCompactRefresh(refresh, header);
    const budget = compactRefreshBudget(pi, compactRefresh, baseTokens, ctx, outputTokens, windowCeiling);
    if (!budget) {
      warn(ctx,
        `Firstmate SUPPRESSED its post-compaction refresh because Pi supplied no usable model context window ` +
        `(base context conservatively over-reserved at ${baseTokens} bytes, window unavailable, headroom unavailable). ${readInstructions}`,
      );
      return undefined;
    }
    const figures = `base context conservatively over-reserved at ${budget.baseTokens} bytes, reserve ${budget.reserveTokens}, requested output ${outputTokens}, ` +
      `window ${budget.contextWindow}`;
    const availableTokens = budget.availableTokens;
    const fits = (content: string) => Number.isFinite(baseTokens) && utf8Bytes(content) <= availableTokens;
    const bounded = cleanup.length && !fits(pointer) ? undefined
      : full !== undefined && fits(full)
        ? { content: full, deliveredTokens: utf8Bytes(full), omitted: false }
        : compactRefreshContent(refresh, fits, header, pointer, instructionEnd);
    if (!bounded) {
      warn(ctx,
        `Firstmate SUPPRESSED its entire post-compaction refresh: only ${budget.availableTokens} safe bytes remained ` +
        `(observed ${compactRefresh.observedBytes} refresh bytes, delivered 0 bytes, available ${budget.availableTokens} bytes, ${figures}). Current Firstmate operating instructions are absent from model context. ${readInstructions} ${cleanup.join(" ")}`,
      );
      return undefined;
    }
    if (bounded.omitted) {
      warn(ctx,
        `Firstmate TRUNCATED its post-compaction refresh to ${bounded.deliveredTokens} of ${budget.availableTokens} safe bytes ` +
        `(observed ${compactRefresh.observedBytes} refresh bytes, delivered ${bounded.deliveredTokens} bytes, available ${budget.availableTokens} bytes, ${figures}). ${compactRefreshSourceIndex()}`,
      );
    } else {
      compactRefreshNotice = "";
    }
    return bounded.content;
  };

  const refreshMessage = (content: string) => ({
    role: "custom" as const,
    customType: "firstmate-sessionstart-nudge",
    content,
    display: false,
    timestamp: Date.now(),
  });
  let staged = false;
  pi.on("context", (event, ctx) => {
    if (!compactRefresh) return;
    const api = ctx.model?.api;
    if (api === "pi-virtual") {
      warn(ctx, `Firstmate SUPPRESSED its post-compaction refresh because Pi does not expose the routed model window ` +
        `(catalog window ${ctx.model?.contextWindow ?? "unavailable"}, rebuilt transcript ${serializedBytes(event.messages)} bytes). ${readInstructions}`);
      return;
    }
    if (api && refreshProviderApis.has(api)) {
      staged = true;
      return { messages: [...event.messages, refreshMessage(refreshMarker)] };
    }
    warn(ctx, `Firstmate SUPPRESSED its post-compaction refresh because a finalized provider hook is unavailable ` +
      `(rebuilt transcript ${serializedBytes(event.messages)} bytes, headroom unavailable). ${readInstructions}`);
  });

  pi.on("cache_warming_decision", () => {
    if (compactRefresh || staged) return { action: "stop" } as const;
  });

  pi.on("before_provider_request", async (event, ctx) => {
    const expected = staged;
    staged = false;
    const payload = event.payload as {
      model?: string; modelId?: string; maxTokens?: number;
      inferenceConfig?: { maxTokens?: number };
      options?: { maxTokens?: number };
      context?: { messages?: ProviderMessage[]; systemPrompt?: unknown; tools?: unknown };
      messages?: ProviderMessage[]; input?: ProviderMessage[] | string; contents?: ProviderMessage[];
      config?: { systemInstruction?: unknown; tools?: unknown; maxOutputTokens?: number; cachedContent?: unknown; responseSchema?: unknown; responseJsonSchema?: unknown };
      fallbacks?: { model?: string }[];
      system?: unknown; systemPrompt?: unknown; toolConfig?: { tools?: unknown }; instructions?: unknown; tools?: unknown; previous_response_id?: unknown; conversation?: unknown;
      max_tokens?: number; max_completion_tokens?: number; max_output_tokens?: number;
      prompt?: unknown; functions?: unknown; response_format?: unknown; prediction?: unknown;
      text?: { format?: unknown };
    } | undefined;
    const google = ctx.model?.api === "google-generative-ai" || ctx.model?.api === "google-vertex";
    const field = google ? "contents" : Array.isArray(payload?.messages) ? "messages" : "input";
    const blockField = google ? "parts" : "content";
    const wrapped = Array.isArray(payload?.context?.messages);
    const messages = wrapped ? payload?.context?.messages : payload?.[field];
    const withMessages = (body: NonNullable<typeof payload>, items: ProviderMessage[] | string) =>
      wrapped ? { ...body, context: { ...body.context, messages: items } } : { ...body, [field]: items };
    // Earlier third-party handlers can relocate the slot. Replacement stays at user priority.
    const rewrite = (items: ProviderMessage[] | string, replacement: string) => {
      let found = false;
      let removedCacheControl: unknown;
      let removedCachePoints: ProviderTextBlock[] | undefined;
      const rewriteText = (value: string, userSlot = true): string => {
        const [prefix, ...parts] = value.split(refreshMarker);
        if (!parts.length) return value;
        const suffix = parts.join("");
        if (!userSlot || found) return prefix + suffix;
        found = true;
        return prefix + replacement + suffix;
      };
      if (typeof items === "string") {
        const rewritten = rewriteText(items);
        return { found, rewritten };
      }
      const rewritten = items.flatMap((message) => {
        const original = message[blockField];
        if (typeof original === "string" && original.includes(refreshMarker)) {
          const content = rewriteText(original, message.role === "user" || (wrapped && message.role === "custom"));
          return content ? [{ ...message, [blockField]: content }] : [];
        }
        if (!Array.isArray(original) || !original.some((block) => block?.text?.includes(refreshMarker))) return [message];
        const content = original.flatMap((block) => {
          if (!block?.text?.includes(refreshMarker)) return [block];
          const text = rewriteText(block.text, message.role === "user" || (wrapped && message.role === "custom"));
          if (text) return [{ ...block, text }];
          if (ctx.model?.api === "anthropic-messages" && message.role === "user") {
            removedCacheControl = block.cache_control ?? removedCacheControl;
          }
          return [];
        });
        if (!replacement && ctx.model?.api === "bedrock-converse-stream" && message.role === "user" &&
            content.length && content.every((block) => block?.cachePoint != null)) {
          removedCachePoints = content;
          return [];
        }
        return content.length ? [{ ...message, [blockField]: content }] : [];
      });
      const lastMessage = rewritten.at(-1);
      if (removedCacheControl !== undefined && (lastMessage?.role === "user" || lastMessage?.role === "system")) {
        const blocks: ProviderTextBlock[] | undefined = typeof lastMessage.content === "string"
          ? [{ type: "text", text: lastMessage.content }]
          : lastMessage.content;
        const lastBlock = blocks?.at(-1);
        if (blocks && lastBlock && !lastBlock.cache_control &&
            ["text", "image", "tool_result", "tool_addition", "tool_removal"].includes(lastBlock.type ?? "")) {
          rewritten[rewritten.length - 1] = { ...lastMessage, content: [
            ...blocks.slice(0, -1), { ...lastBlock, cache_control: removedCacheControl },
          ] };
        }
      }
      if (removedCachePoints && lastMessage?.role === "user" &&
          Array.isArray(lastMessage.content) && lastMessage.content.length &&
          !lastMessage.content.some((block) => block?.cachePoint != null)) {
        rewritten[rewritten.length - 1] = { ...lastMessage, content: [...lastMessage.content, ...removedCachePoints] };
      }
      return { found, rewritten };
    };
    const input = typeof messages === "string" || Array.isArray(messages) ? messages : [];
    const { found, rewritten } = rewrite(input, "");
    const displaced = typeof input !== "string" && input.some((message) => {
      const blocks = message[blockField];
      return typeof blocks === "string" ? blocks.includes(refreshMarker) :
        Array.isArray(blocks) && blocks.some((block) => block?.text?.includes(refreshMarker));
    });
    if (!found && !displaced && !expected) return;
    const scrub = (value: unknown): unknown => {
      if (typeof value === "string") return value.replaceAll(refreshMarker, "");
      if (Array.isArray(value)) return value.map(scrub);
      if (value && typeof value === "object" && Object.getPrototypeOf(value) === Object.prototype) {
        return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, scrub(item)]));
      }
      return value;
    };
    const cleaned = payload ? scrub(found || displaced ? withMessages(payload, rewritten) : payload) as typeof payload : undefined;
    if (!compactRefresh) return cleaned;
    const piMessages = ctx.model?.api === "pi-messages";
    const anthropic = ctx.model?.api === "anthropic-messages";
    const messageBytes = typeof rewritten === "string" ? contextBytes(scrub(rewritten)) : rewritten.reduce((sum, message) => {
      if (piMessages || wrapped) {
        return sum + contextBytes(scrub(message.content)) +
          (piMessages && message.role === "system" ? contextBytes(scrub(message.toolsAdded), true) : 0);
      }
      if (anthropic && Array.isArray(message.content)) {
        const { content, ...envelope } = message;
        return sum + contextBytes(scrub(envelope)) + content.reduce((bytes, block) =>
          bytes + (block?.type === "tool_addition" ? contextBytes(scrub(block.tool), true) : contextBytes(scrub(block))), 0);
      }
      return sum + contextBytes(scrub(message));
    }, 0);
    const baseTokens = messageBytes +
      contextBytes([cleaned?.system, cleaned?.systemPrompt, cleaned?.instructions, cleaned?.context?.systemPrompt, cleaned?.config?.systemInstruction]) +
      contextBytes([cleaned?.tools, cleaned?.functions, cleaned?.context?.tools, cleaned?.config?.tools, cleaned?.toolConfig?.tools], true);
    if (!found || !payload) {
      warn(ctx, `Firstmate SUPPRESSED its post-compaction refresh because its staged content was unavailable ` +
        `(measured base ${baseTokens} bytes, window ${ctx.model?.contextWindow ?? "unavailable"}, headroom unavailable). ${readInstructions}`);
      return cleaned;
    }
    const refresh = compactRefresh;
    const destination = await refreshDestination(ctx.model);
    if (compactRefresh !== refresh) return cleaned;
    let windowCeiling = Infinity;
    if (payload.fallbacks != null) {
      const model = ctx.model;
      if (model?.api !== "anthropic-messages" || !Array.isArray(payload.fallbacks)) {
        windowCeiling = 0;
      } else {
        for (const entry of payload.fallbacks) {
          const fallback = typeof entry?.model === "string" ? ctx.modelRegistry?.find(model.provider, entry.model) : undefined;
          if (!fallback || fallback.api !== model.api || !Number.isFinite(fallback.contextWindow) || fallback.contextWindow <= 0) {
            windowCeiling = 0;
            break;
          }
          windowCeiling = Math.min(windowCeiling, fallback.contextWindow);
        }
      }
    }
    if (!destination || (payload.model ?? payload.modelId) !== destination || payload.previous_response_id || payload.conversation ||
        payload.prompt || payload.config?.cachedContent || windowCeiling === 0 ||
        hasUnmeasurableContext([payload.messages, payload.input, payload.system,
          payload.contents, payload.context?.messages, payload.config?.systemInstruction])) {
      warn(ctx, `Firstmate SUPPRESSED its post-compaction refresh because the provider context could not be resolved ` +
        `(measured base ${baseTokens} bytes, observed ${refresh.observedBytes} refresh bytes, delivered 0 bytes, window unavailable, headroom unavailable). ${readInstructions}`);
      return cleaned;
    }
    const requested = [payload.max_tokens, payload.max_completion_tokens, payload.max_output_tokens,
      payload.config?.maxOutputTokens, payload.maxTokens, payload.inferenceConfig?.maxTokens, payload.options?.maxTokens]
      .filter((limit): limit is number => typeof limit === "number" && Number.isSafeInteger(limit) && limit > 0);
    const outputTokens = requested.length ? Math.max(...requested) : (ctx.model?.maxTokens ?? 0);
    const render = (content: string) =>
      withMessages(cleaned ?? payload, scrub(rewrite(input, content).rewritten) as typeof rewritten);
    // The subprocess's final synchronous lock identity and AGENTS.md identity and fingerprint checks
    // define the snapshot boundary. State can change during the IPC hand-back or before the provider send.
    const delivery = await snapshotCompactDelivery();
    if (refresh !== compactRefresh) return cleaned;
    const content = measureRefresh(delivery, baseTokens, ctx, outputTokens, windowCeiling);
    return content ? render(content) : cleaned;
  });
  pi.on("model_select", () => {
    compactRefreshNotice = "";
  });

  pi.on("tool_call", async (event) => {
    if (event.type !== "tool_call" || event.toolName !== "bash") return {};
    const timeoutSetting = process.env.FM_PI_BASH_TIMEOUT_MAX_MS;
    if (timeoutSetting !== undefined && /^[1-9][0-9]*$/.test(timeoutSetting)) {
      const maximumMs = Number(timeoutSetting);
      if (maximumMs <= 2_147_483_647) {
        const maximumSeconds = maximumMs / 1000;
        const input = event.input as { command?: unknown; timeout?: unknown };
        if (input.timeout === undefined) input.timeout = maximumSeconds;
        else if (typeof input.timeout === "number" && input.timeout > maximumSeconds) input.timeout = maximumSeconds;
      }
    }
    const command = String((event.input as { command?: unknown })?.command ?? "");
    if (!command) return {};
    const cdResult = await runCdCheck(command);
    if (cdResult.code === 2) {
      return { block: true, reason: cdResult.stderr.trim() || "denied by the cd-guard PreToolUse seatbelt" };
    }
    const result = await runPretoolCheck(command);
    if (result.code !== 2) return {};
    return { block: true, reason: result.stderr.trim() || "denied by the watcher-arm PreToolUse seatbelt" };
  });

  pi.on("agent_settled", async () => {
    if (guardFollowupActive) {
      guardFollowupActive = false;
      return;
    }

    const result = await runGuard();
    if (result.code !== 2) return;

    guardFollowupActive = true;
    try {
      const content = encodeFirstmateOperationalInput(
        "turn-end-guard",
        "TURN WOULD END BLIND - supervision is off. " +
          "The watcher cycle is missing, failed, or unhealthy. Follow the harness recovery instruction below before ending the turn.\n\n" +
          result.stderr,
      );
      await pi.sendUserMessage(content, { deliverAs: "followUp" });
    } catch {
      guardFollowupActive = false;
    }
  });

  markLoaded();
}
