import { spawn, spawnSync } from "node:child_process";
import { constants, promises as fs } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

function sameSnapshot(before, current) {
  return current.isFile() && current.dev === before.dev && current.ino === before.ino &&
    current.size === before.size && current.mtimeNs === before.mtimeNs &&
    current.ctimeNs === before.ctimeNs;
}

async function probeLock(path, lockLibrary) {
  const snapshot = await readRegularSnapshot(path, 32n);
  if (!snapshot) return "unavailable";
  const holder = snapshot.bytes.toString("utf8").replace(/\r?\n$/, "");
  if (!/^(?:win:)?[1-9][0-9]*$/.test(holder)) return "unavailable";
  const result = spawnSync("bash", ["-c", `
    . "$1" || exit 2
    fm_session_pid_valid "$3" || exit 2
    if fm_session_lock_owned_by_self "$2" "$3"; then exit 0; fi
    fm_harness_ancestry_pids >/dev/null && fm_harness_pid_alive "$3" || exit 2
    exit 1
  `, "fm-probe-lock", lockLibrary, dirname(path), holder], { stdio: "ignore", timeout: 2000 });
  try {
    if (!sameSnapshot(snapshot.stat, await fs.lstat(path, { bigint: true }))) return "unavailable";
    return result.status === 0 ? "owned" : result.status === 1 ? "read-only" : "unavailable";
  } catch {
    return "unavailable";
  }
}

export async function readInstructionSnapshot(path) {
  return (await readRegularSnapshot(path, 524288n))?.bytes;
}

async function readRegularSnapshot(path, maxBytes) {
  const { O_RDONLY, O_NOFOLLOW, O_NONBLOCK } = constants;
  if (O_NOFOLLOW === undefined || O_NONBLOCK === undefined) return undefined;
  let timer;
  let expired = false;
  const timeout = new Promise((resolveTimeout) => {
    timer = setTimeout(() => {
      expired = true;
      resolveTimeout(undefined);
    }, 1000);
  });
  const snapshot = async () => {
    try {
      const before = await fs.lstat(path, { bigint: true });
      if (expired || !before.isFile() || before.size > maxBytes) return undefined;
      const file = await fs.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
      try {
        if (expired || !sameSnapshot(before, await file.stat({ bigint: true }))) return undefined;
        const bytes = Buffer.alloc(Number(before.size) + 1);
        const { bytesRead } = await file.read(bytes, 0, bytes.length, 0);
        if (expired || BigInt(bytesRead) !== before.size ||
            !sameSnapshot(before, await file.stat({ bigint: true })) ||
            !sameSnapshot(before, await fs.lstat(path, { bigint: true }))) return undefined;
        return { bytes: bytes.subarray(0, bytesRead), stat: before };
      } finally {
        await file.close();
      }
    } catch {
      return undefined;
    }
  };
  try {
    return await Promise.race([snapshot(), timeout]);
  } finally {
    clearTimeout(timer);
  }
}



const isMain = process.argv[1] && fileURLToPath(import.meta.url) === resolve(process.argv[1]);
if (isMain && process.argv[2] === "--probe-lock") {
  const [, , , path, lockLibrary] = process.argv;
  process.stdout.write(await probeLock(path, lockLibrary) + "\n");
} else if (isMain) {
  const [runner, ...args] = process.argv.slice(2);
  const collectLockVerdict = args[0] === "--source" && args[1] === "compact" && args[2] === "--pi-prerequisite";
  let runnerCode;
  let outputBytes = 0;
  let lockStatus = "";
  let pendingWrites = 0;
  let resultSent = false;

  const sendResult = () => {
    if (resultSent || runnerCode === undefined || pendingWrites !== 0) return;
    resultSent = true;
    process.send?.({ type: "result", code: runnerCode, bytes: outputBytes, lockStatus });
  };

  process.on("SIGTERM", () => {});
  process.on("disconnect", () => {
    try {
      process.kill(-process.pid, "SIGKILL");
    } catch {
      process.exit(1);
    }
  });

  const child = spawn(runner, args, {
    env: { ...process.env, FM_SESSIONSTART_SUPERVISOR_PID: String(process.pid) },
    stdio: collectLockVerdict
      ? ["ignore", "pipe", "ignore", "ignore", "pipe"]
      : ["ignore", "pipe", "ignore"],
  });
  child.stdio[4]?.on("data", (chunk) => {
    lockStatus = (lockStatus + chunk.toString()).slice(0, 128);
  });
  child.stdout.on("data", (chunk) => {
    outputBytes += chunk.length;
    pendingWrites += 1;
    process.stdout.write(chunk, () => {
      pendingWrites -= 1;
      sendResult();
    });
  });
  child.on("error", () => {
    runnerCode = null;
    sendResult();
  });
  child.on("close", (code) => {
    runnerCode = code;
    sendResult();
  });
}
