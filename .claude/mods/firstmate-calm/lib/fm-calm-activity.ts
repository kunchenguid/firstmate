// Firstmate Calm activity label: the one-to-three-word summary of what the agent is
// doing, shown beside the working ship while Calm hides the tool rows themselves.
//
// Calm hides every tool row, so without this label the captain sees only that the agent
// is busy, not what it is busy with. This module turns the tool calls of the current
// model step into one short label ("Searching web", "Editing code", "Running tests"),
// and the label stays deliberately coarse: it names the kind of work, never a file,
// command, query, or URL, so it adds no transcript detail back. docs/calm.md owns the
// captain-facing contract. Everything here is pure and engine-free so tests run it
// under Node and a Pi presentation can share it through a tracked symlink, as
// fm-calm-preservation.ts is shared.

/** Shown while the model itself is working between tool calls. */
export const CALM_ACTIVITY_THINKING = "Thinking";

/** Shown for a tool this policy does not recognize. */
export const CALM_ACTIVITY_FALLBACK = "Working";

/** The most words any label may carry. */
export const CALM_ACTIVITY_MAX_WORDS = 3;

/** One tool call as a model step reports it: a name and, once settled, its input. */
export type CalmActivityToolUse = {
  readonly name: string;
  readonly input?: unknown;
};

// Tool names compare lowercased, so Claude Code's `Read` and Pi's `read` agree.
const TOOL_LABELS: Readonly<Record<string, string>> = {
  read: "Reading code",
  notebookread: "Reading code",
  grep: "Searching code",
  glob: "Searching code",
  find: "Searching code",
  ls: "Searching code",
  edit: "Editing code",
  multiedit: "Editing code",
  write: "Writing code",
  notebookedit: "Editing code",
  websearch: "Searching web",
  webfetch: "Reading web",
  task: "Delegating",
  agent: "Delegating",
  todowrite: "Planning",
  exitplanmode: "Planning",
  enterplanmode: "Planning",
  askuserquestion: "Asking you",
};

// Shell commands, matched in order against the command text; the first match wins.
const SHELL_LABELS: readonly (readonly [RegExp, string])[] = [
  [/(^|[\s/;&|(])(fm-test-run\.sh|pytest|jest|vitest|mocha|bats|rspec|phpunit)\b|\b(go|cargo|npm|pnpm|yarn|bun|deno|mix|dotnet)\s+(run\s+)?test\b|\.test\.(sh|ts|js)\b|\bplugin\s+test\b/, "Running tests"],
  [/(^|[\s/;&|(])(fm-lint\.sh|shellcheck|eslint|ruff|flake8|pylint|actionlint|tsc\s+--noEmit|prettier\s+--check)\b/, "Linting"],
  [/(^|[\s/;&|(])(make|tsc|webpack|vite|esbuild|gradle|mvn)\b|\b(cargo|go|npm|pnpm|yarn|bun)\s+(run\s+)?build\b/, "Building"],
  [/(^|[\s/;&|(])(npm|pnpm|yarn|bun|pip3?|brew|apt(-get)?)\s+(install|add|i)\b/, "Installing"],
  [/(^|[\s/;&|(])gh\s+/, "Using GitHub"],
  [/(^|[\s/;&|(])git\s+/, "Using git"],
  [/(^|[\s/;&|(])(curl|wget)\b/, "Reading web"],
  [/^\s*(rg|grep|find|fd|ls|tree)\b/, "Searching code"],
  [/^\s*(cat|head|tail|sed\s+-n|less|wc)\b/, "Reading code"],
];

/** The command text of a shell tool's input, when it carries one. */
function shellCommand(input: unknown): string | undefined {
  if (typeof input !== "object" || input === null) return undefined;
  const command = (input as { command?: unknown }).command;
  return typeof command === "string" ? command : undefined;
}

/** The label for one tool call; a shell call is read from its command when it has one. */
export function calmActivityLabelForTool(use: CalmActivityToolUse): string {
  const name = use.name.trim().toLowerCase();
  if (name === "bash" || name === "shell") {
    const command = shellCommand(use.input);
    if (command === undefined) return "Running commands";
    for (const [pattern, label] of SHELL_LABELS) {
      if (pattern.test(command)) return label;
    }
    return "Running commands";
  }
  if (name.startsWith("mcp__")) return "Using tools";
  return TOOL_LABELS[name] ?? CALM_ACTIVITY_FALLBACK;
}

/**
 * The label for one model step's tool calls: the most common label among them, the
 * earliest on a tie, or Thinking when the step called no tools.
 */
export function calmActivityLabel(uses: readonly CalmActivityToolUse[]): string {
  const counts = new Map<string, number>();
  let best = CALM_ACTIVITY_THINKING;
  let bestCount = 0;
  for (const use of uses) {
    const label = calmActivityLabelForTool(use);
    const count = (counts.get(label) ?? 0) + 1;
    counts.set(label, count);
    if (count > bestCount) {
      best = label;
      bestCount = count;
    }
  }
  return best;
}
