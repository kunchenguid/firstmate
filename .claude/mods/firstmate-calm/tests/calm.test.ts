// firstmate-calm under `claude plugin test`: the Calm toggle, its persisted per-home
// preference, and the transcript rows Calm hides and restores.
import { describe, expect, test, type Engine } from "claude-code/testing";
import {
  assistantMessage,
  calmCommand,
  doorbell,
  fromFirstmate,
  HOME,
  isHidden,
  isStock,
  operational,
  PREFERENCE,
  spinner,
  toolGroup,
  toolResult,
  toolUse,
  userMessage,
  world,
// @ts-ignore TS5097: Node loads this module by its .ts path; see docs/calm-mode-feasibility.md
} from "./support.ts";

const sessionStart = { cwd: "/work", surface: "terminal" as const, isInteractive: true };

describe("activation", () => {
  async function expectInactive($: Engine, on: Parameters<typeof world>[0], functionHooks: string | undefined) {
    const { clock, files, journal } = world(on, {
      functionHooks,
      preference: "on\n",
      messages: [{ role: "assistant", text: "Working", toolUses: [{ name: "Bash" }] }],
    });
    files.set(
      `${HOME}/state/.branch-outcomes-tail.jsonl`,
      '{"seq":1,"epoch":0,"task":"fm-x","wake":"","verdict":"captain","summary":"PR ready","silent":false}\n',
    );
    await $.session.start(sessionStart);
    const drawings = await Promise.all([
      $.ui.render(spinner()),
      $.ui.render(toolUse()),
      $.ui.render(toolResult()),
      $.ui.render(toolGroup()),
      $.ui.render(userMessage(operational("watcher", "signal: x"))),
      $.ui.render(assistantMessage("Working")),
    ]);
    expect(drawings.every(isStock)).toBe(true);
    await clock.advance(220 * 16);
    expect(journal.commands).toHaveLength(0);
    expect(journal.blits).toHaveLength(0);
    expect(journal.invalidations).toHaveLength(0);
    expect(journal.toasts).toHaveLength(0);
    expect(journal.fsReads).toHaveLength(0);
    expect(journal.logs).toHaveLength(0);
    expect(journal.sessionMessageReads).toBe(0);
    expect(journal.configLists).toBe(0);
  }

  test("keeps drawings stock and starts no services when the function-hooks opt-in is absent", async ($, on) => {
    await expectInactive($, on, undefined);
  });

  test("keeps drawings stock and starts no services when the function-hooks opt-in is not exactly one", async ($, on) => {
    await expectInactive($, on, "true");
  });

  test("registers /calm at session start and stays a pass-through while off", async ($, on) => {
    const { clock, journal } = world(on);
    await $.session.start(sessionStart);
    expect(journal.commands).toEqual(["calm"]);
    expect(isStock(await $.ui.render(spinner()))).toBe(true);
    expect(isStock(await $.ui.render(toolUse()))).toBe(true);
    expect(isStock(await $.ui.render(toolResult()))).toBe(true);
    expect(isStock(await $.ui.render(toolGroup()))).toBe(true);
    expect(isStock(await $.ui.render(userMessage(operational("watcher", "signal: x"))))).toBe(true);
    expect(isStock(await $.ui.render(assistantMessage("hello")))).toBe(true);
    await clock.advance(220 * 8);
    expect(journal.blits).toHaveLength(0);
    expect(journal.toasts).toHaveLength(0);
  });

  test("reads a persisted on before session start, so restored rows never draw with a stale off", async ($, on) => {
    world(on, { preference: "on\n" });
    expect(isHidden(await $.ui.render(toolUse()))).toBe(true);
    expect(isHidden(await $.ui.render(toolGroup()))).toBe(true);
  });

  test("reads the legacy max value as on", async ($, on) => {
    world(on, { preference: "max\n" });
    expect(isHidden(await $.ui.render(toolResult()))).toBe(true);
  });

  test("reads an unrecognized value as off", async ($, on) => {
    world(on, { preference: "maybe\n" });
    expect(isStock(await $.ui.render(toolUse()))).toBe(true);
  });
});

describe("/calm", () => {
  test("toggles on: persists on, toasts, redraws every hooked drawing, and leaves no output row", async ($, on) => {
    const { files, journal } = world(on);
    await $.session.start(sessionStart);
    expect(isStock(await $.ui.render(toolUse()))).toBe(true);
    const answer = await $.command.run(calmCommand());
    expect(answer.text).toBeUndefined();
    expect(files.get(PREFERENCE)).toBe("on\n");
    expect(journal.toasts).toEqual(["Calm on"]);
    expect(journal.invalidations).toContain("ui.render");
    expect(isHidden(await $.ui.render(toolUse()))).toBe(true);
    expect(isHidden(await $.ui.render(toolResult()))).toBe(true);
    expect(isHidden(await $.ui.render(toolGroup("g", true)))).toBe(true);
  });

  test("toggles off: persists off and restores the engine's drawings", async ($, on) => {
    const { files, journal } = world(on, { preference: "on\n" });
    await $.session.start(sessionStart);
    expect(isHidden(await $.ui.render(toolUse()))).toBe(true);
    await $.command.run(calmCommand());
    expect(files.get(PREFERENCE)).toBe("off\n");
    expect(journal.toasts).toEqual(["Calm off"]);
    expect(isStock(await $.ui.render(toolUse()))).toBe(true);
    expect(isStock(await $.ui.render(spinner()))).toBe(true);
  });

  test("keeps the current choice when the preference cannot be written", async ($, on) => {
    const { files, journal, failWrites } = world(on, { preference: "on\n" });
    await $.session.start(sessionStart);
    const redrawsBefore = journal.invalidations.length;
    failWrites("EACCES: read-only");
    await $.command.run(calmCommand());
    expect(files.get(PREFERENCE)).toBe("on\n");
    expect(isHidden(await $.ui.render(toolUse()))).toBe(true);
    expect(journal.toasts).toHaveLength(1);
    expect(journal.toasts[0]).toContain("Calm unchanged");
    expect(journal.toasts[0]).toContain(PREFERENCE);
    expect(journal.invalidations).toHaveLength(redrawsBefore);
  });

  test("writes under FM_CONFIG_OVERRIDE when that override names the config directory", async ($, on) => {
    const { files } = world(on, { env: { FM_CONFIG_OVERRIDE: "/elsewhere/cfg" } });
    await $.command.run(calmCommand());
    expect(files.get("/elsewhere/cfg/calm")).toBe("on\n");
    expect(files.has(PREFERENCE)).toBe(false);
  });

  test("falls back to FM_ROOT_OVERRIDE, then the tracked code root above the plugin, when FM_HOME is unset", async ($, on) => {
    const { files } = world(on, { home: undefined, env: { FM_ROOT_OVERRIDE: "/root/override" } });
    await $.command.run(calmCommand());
    expect(files.get("/root/override/config/calm")).toBe("on\n");
  });

  test("derives the home from the plugin folder when nothing names it", async ($, on) => {
    const { files } = world(on, { home: undefined });
    await $.command.run(calmCommand());
    const [path] = [...files.keys()];
    expect(path).toBeDefined();
    expect(path!).toEndWith("/config/calm");
    expect(path!.startsWith(HOME)).toBe(false);
    // Three levels above the plugin folder: the tracked code root, above `.claude/`.
    expect(path!).not.toContain("firstmate-calm/");
    expect(path!).not.toContain("/.claude/");
    expect(path!).not.toContain("/mods/");
  });
});

describe("operational user rows", () => {
  const hiddenTexts = [
    operational("session-start", "Run bin/fm-session-start.sh"),
    operational("watcher", "signal: /tmp/x.status changed"),
    operational("turn-end-guard", "supervision is off"),
    operational("away-supervisor", "escalate"),
    operational("launch-brief", "# Task"),
    operational("branch-outcome", "note"),
    operational("watcher", "multi\nline\n\nbody"),
    fromFirstmate("please look at the report"),
    // An unknown kind under the current prefix is the untyped legacy envelope.
    "\u2063FIRSTMATE_OP: unknown shape",
    "Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions.",
    "FIRSTMATE WATCHER WAKE: signal: x\n\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.",
    "\u2063Supervisor escalate (needs you)",
    // A current prefix with no readable kind or body is the untyped legacy envelope.
    operational("watcher", "").replace(/ $/, ""),
  ];
  const visibleTexts = [
    "hello there",
    "'\u2063FIRSTMATE_OP: v1 watcher: quoted'",
    "FIRSTMATE_OP: v1 watcher: ascii only",
    "look: \u2063FIRSTMATE_OP: v1 watcher: text before the marker",
    "[fm-from-firstmate]\u2063",
    "\u2063FIRSTMATE_OP: ",
    "FIRSTMATE WATCHER WAKE: \n\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.",
  ];

  test("hides every canonically classified operational input while on", async ($, on) => {
    world(on, { preference: "on\n" });
    for (const text of hiddenTexts) {
      expect(isHidden(await $.ui.render(userMessage(text))), JSON.stringify(text)).toBe(true);
    }
  });

  test("keeps every near miss and genuine prompt visible while on", async ($, on) => {
    world(on, { preference: "on\n" });
    for (const text of visibleTexts) {
      expect(isStock(await $.ui.render(userMessage(text))), JSON.stringify(text)).toBe(true);
    }
  });

  test("leaves every user row to the engine while off", async ($, on) => {
    world(on);
    for (const text of [...hiddenTexts, ...visibleTexts]) {
      expect(isStock(await $.ui.render(userMessage(text))), JSON.stringify(text)).toBe(true);
    }
  });

  // A harness that strips U+2063 from submitted prompts receives a plain doorbell naming
  // a record that holds the envelope; only the record makes the row Firstmate's.
  const inbox = `${HOME}/state/operational-inbox`;
  const backed = `${inbox}/1790000000-0123456789abcdef.msg`;
  const unbacked = `${inbox}/1790000000-fedcba9876543210.msg`;
  const asciiRecord = `${inbox}/1790000000-aaaaaaaaaaaaaaaa.msg`;

  test("hides a doorbell only when the record it names holds a current envelope", async ($, on) => {
    const { files, journal } = world(on, { preference: "on\n" });
    files.set(backed, operational("away-supervisor", "Supervisor escalate: done: PR 1"));
    files.set(asciiRecord, "FIRSTMATE_OP: v1 away-supervisor: ascii only");
    expect(isHidden(await $.ui.render(userMessage(doorbell(backed))))).toBe(true);
    expect(isStock(await $.ui.render(userMessage(doorbell(unbacked))))).toBe(true);
    expect(isStock(await $.ui.render(userMessage(doorbell(asciiRecord))))).toBe(true);
    expect(isStock(await $.ui.render(userMessage(`${doorbell(backed)} and more`)))).toBe(true);
    expect(isStock(await $.ui.render(userMessage(doorbell("relative/operational-inbox/1-a.msg"))))).toBe(true);
    // Records are immutable once published, so one read serves every redraw of the row.
    const readsBefore = journal.fsReads.filter((path) => path === backed).length;
    expect(isHidden(await $.ui.render(userMessage(doorbell(backed))))).toBe(true);
    expect(journal.fsReads.filter((path) => path === backed).length).toBe(readsBefore);
  });

  test("shows a hidden doorbell again once a toggle redraws it after its record is pruned", async ($, on) => {
    const { files } = world(on, { preference: "on\n" });
    files.set(backed, operational("away-supervisor", "escalate"));
    expect(isHidden(await $.ui.render(userMessage(doorbell(backed))))).toBe(true);
    files.delete(backed);
    await $.command.run(calmCommand());
    await $.command.run(calmCommand());
    expect(isStock(await $.ui.render(userMessage(doorbell(backed))))).toBe(true);
  });

  test("leaves a backed doorbell to the engine while off, without reading its record", async ($, on) => {
    const { files, journal } = world(on);
    files.set(backed, operational("away-supervisor", "escalate"));
    expect(isStock(await $.ui.render(userMessage(doorbell(backed))))).toBe(true);
    expect(journal.fsReads).not.toContain(backed);
  });
});

describe("assistant text", () => {
  test("keeps short restored notes and final replies visible through Calm toggles", async ($, on) => {
    const { journal } = world(on, {
      preference: "on\n",
      messages: [
        { role: "assistant", text: "Checking.", toolUses: [{ name: "Bash" }] },
        { role: "assistant", text: "Done.", toolUses: [] },
      ],
    });
    await $.session.start(sessionStart);
    for (const text of ["Checking.", "Done.", "Substantive.\nMore context."]) {
      expect(isStock(await $.ui.render(assistantMessage(text)))).toBe(true);
    }
    await $.command.run(calmCommand());
    await $.command.run(calmCommand());
    expect(isStock(await $.ui.render(assistantMessage("Checking.")))).toBe(true);
    expect(journal.sessionMessageReads).toBe(0);
    expect(isHidden(await $.ui.render(toolUse()))).toBe(true);
  });
});
