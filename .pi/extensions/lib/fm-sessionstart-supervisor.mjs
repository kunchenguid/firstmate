import { spawn } from "node:child_process";
import { constants, promises as fs } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

export async function readInstructionSnapshot(path) {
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
      if (expired || !before.isFile() || before.size > 524288n) return undefined;
      const file = await fs.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
      try {
        const sameSnapshot = (stat) => stat.isFile() &&
          stat.dev === before.dev && stat.ino === before.ino && stat.size === before.size &&
          stat.mtimeNs === before.mtimeNs && stat.ctimeNs === before.ctimeNs;
        if (expired || !sameSnapshot(await file.stat({ bigint: true }))) return undefined;
        const bytes = Buffer.alloc(Number(before.size) + 1);
        const { bytesRead } = await file.read(bytes, 0, bytes.length, 0);
        if (expired || BigInt(bytesRead) !== before.size ||
            !sameSnapshot(await file.stat({ bigint: true })) ||
            !sameSnapshot(await fs.lstat(path, { bigint: true }))) return undefined;
        return bytes.subarray(0, bytesRead);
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



if (process.argv[1] && fileURLToPath(import.meta.url) === resolve(process.argv[1])) {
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
