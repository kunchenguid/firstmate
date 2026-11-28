import { spawn } from "node:child_process";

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
