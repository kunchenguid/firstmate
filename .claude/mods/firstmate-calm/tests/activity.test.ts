// firstmate-calm under `claude plugin test`: the one-to-three-word activity label that
// sits beneath the working ship while Calm hides the tool rows, how each main-agent
// model step moves it, and how it repaints on the ship's own tick only when it changes.
import { describe, expect, test, type Engine } from "claude-code/testing";
// @ts-ignore TS5097: Node loads this module by its .ts path; see docs/calm-mode-feasibility.md
import { ACTIVITY_KEY, boxOf, calmCommand, decodeCells, isStock, rasterOf, SHIP_KEY, spinner, world } from "./support.ts";

const TICK = 220;
const BOAT = 0xd77757;

type Chunk =
  | { kind: "text"; index: number; text: string }
  | { kind: "tool"; index: number; id: string; name: string }
  | { kind: "stop"; stopReason: string | null; usage: null };

type Scenario = {
  chunks: Chunk[];
  result: { answer: string; toolUses: { name: string; input: unknown }[]; stopReason: string | null };
};

// The hooks beneath the plugin must exist before the test first calls `$`, so one
// bottom step serves every scenario a test sets before each run.
function stepper(on: Parameters<typeof world>[0]) {
  const scenario: Scenario = { chunks: [], result: { answer: "", toolUses: [], stopReason: null } };
  on("turn.step", async function* (_$, e) {
    for (const chunk of scenario.chunks) yield chunk as never;
    return { turnId: e.turnId, index: e.index, usage: null, ...scenario.result } as never;
  });
  return (next: Scenario) => {
    scenario.chunks = next.chunks;
    scenario.result = next.result;
  };
}

async function runStep($: Engine, agentId?: string): Promise<void> {
  const stream = $.turn.step({ turnId: "turn-1", index: 0, model: "haiku", messageCount: 1, ...(agentId === undefined ? {} : { agentId }) });
  let step = await stream.next();
  while (!step.done) step = await stream.next();
}

/** A step that stops to call one tool, with the settled input the result carries. */
function toolStep(name: string, input: unknown = {}): Scenario {
  return {
    chunks: [
      { kind: "tool", index: 0, id: "t1", name },
      { kind: "stop", stopReason: "tool_use", usage: null },
    ],
    result: { answer: "", toolUses: [{ name, input }], stopReason: "tool_use" },
  };
}

/** The label row's text with its trailing padding trimmed. */
function labelText(cells: string, columns: number): string {
  return decodeCells(cells, columns, 1).glyphs[0]!.trimEnd();
}

describe("the activity label", () => {
  test("sits on its own row beneath the boat, inside the same padded wrapper, reading Thinking before any tool", async ($, on) => {
    world(on, { preference: "on\n" });
    const drawing = await $.ui.render(spinner("agent-main", { columns: 40, rows: 24 }));
    const ship = rasterOf(drawing, SHIP_KEY);
    const label = rasterOf(drawing, ACTIVITY_KEY);
    expect(ship).toBeDefined();
    expect(label).toBeDefined();
    expect(label!.columns).toBe(38);
    expect(label!.rows).toBe(1);
    expect(labelText(label!.cells, 38)).toBe("Thinking…");
    expect(decodeCells(label!.cells, 38, 1).foregrounds[0]![0]).toBe(BOAT);
    expect(boxOf(drawing)?.props?.paddingTop).toBe(1);
  });

  test("names the tool a main-agent step calls, refined by the shell command once the step settles", async ($, on) => {
    world(on, { preference: "on\n" });
    const set = stepper(on);
    set(toolStep("WebSearch"));
    await runStep($);
    expect(labelText(rasterOf(await $.ui.render(spinner()), ACTIVITY_KEY)!.cells, 38)).toBe("Searching web…");
    set(toolStep("Bash", { command: "bin/fm-test-run.sh tests/a.test.sh" }));
    await runStep($);
    expect(labelText(rasterOf(await $.ui.render(spinner()), ACTIVITY_KEY)!.cells, 38)).toBe("Running tests…");
  });

  test("returns to Thinking when the next step starts, and ignores subagent steps", async ($, on) => {
    world(on, { preference: "on\n" });
    const set = stepper(on);
    set(toolStep("Edit"));
    await runStep($);
    expect(labelText(rasterOf(await $.ui.render(spinner()), ACTIVITY_KEY)!.cells, 38)).toBe("Editing code…");
    set(toolStep("Grep"));
    await runStep($, "subagent-1");
    expect(labelText(rasterOf(await $.ui.render(spinner()), ACTIVITY_KEY)!.cells, 38)).toBe("Editing code…");
    set({
      chunks: [{ kind: "text", index: 0, text: "Done." }, { kind: "stop", stopReason: "end_turn", usage: null }],
      result: { answer: "Done.", toolUses: [], stopReason: "end_turn" },
    });
    await runStep($);
    expect(labelText(rasterOf(await $.ui.render(spinner()), ACTIVITY_KEY)!.cells, 38)).toBe("Thinking…");
  });

  test("repaints in place on the ship's next tick only when the label changed", async ($, on) => {
    const { clock, journal } = world(on, { preference: "on\n" });
    const set = stepper(on);
    await $.session.start({ cwd: "/work", surface: "terminal", isInteractive: true });
    await $.ui.render(spinner("agent-main", { columns: 40, rows: 24 }));
    await clock.advance(TICK * 3);
    expect(journal.blits.filter((blit) => blit.key === ACTIVITY_KEY)).toHaveLength(0);
    set(toolStep("Read"));
    await runStep($);
    await clock.advance(TICK);
    const labels = journal.blits.filter((blit) => blit.key === ACTIVITY_KEY);
    expect(labels).toHaveLength(1);
    expect(labels[0]).toMatchObject({ requestId: "agent-main", columns: 38, rows: 1 });
    expect(labelText(labels[0]!.cells, 38)).toBe("Reading code…");
    await clock.advance(TICK * 4);
    expect(journal.blits.filter((blit) => blit.key === ACTIVITY_KEY)).toHaveLength(1);
    // The ship keeps its own blits on every tick beside the label's.
    expect(journal.blits.filter((blit) => blit.key === SHIP_KEY).length).toBe(8);
  });

  test("leaves the stock working row, label and all, to the engine while Calm is off", async ($, on) => {
    world(on);
    const set = stepper(on);
    set(toolStep("WebFetch"));
    await runStep($);
    const drawing = await $.ui.render(spinner());
    expect(isStock(drawing)).toBe(true);
    expect(rasterOf(drawing, ACTIVITY_KEY)).toBeUndefined();
    await $.command.run(calmCommand());
    expect(labelText(rasterOf(await $.ui.render(spinner()), ACTIVITY_KEY)!.cells, 38)).toBe("Reading web…");
  });
});
