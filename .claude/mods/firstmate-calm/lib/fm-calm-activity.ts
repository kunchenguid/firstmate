// Firstmate Calm activity label: the one-to-three-word summary of what the agent is
// doing, shown beneath the working ship while Calm hides the tool rows themselves.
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

// Shell commands are read by the program each `&&`, `||`, `;`, or `|` segment runs, never
// by text in its arguments; the first segment of a known kind wins.
const SHELL_PROGRAM_LABELS: Readonly<Record<string, string>> = {
  "fm-test-run.sh": "Running tests",
  pytest: "Running tests",
  jest: "Running tests",
  vitest: "Running tests",
  mocha: "Running tests",
  bats: "Running tests",
  rspec: "Running tests",
  phpunit: "Running tests",
  "fm-lint.sh": "Linting",
  shellcheck: "Linting",
  eslint: "Linting",
  ruff: "Linting",
  flake8: "Linting",
  pylint: "Linting",
  actionlint: "Linting",
  make: "Building",
  tsc: "Building",
  webpack: "Building",
  vite: "Building",
  esbuild: "Building",
  gradle: "Building",
  mvn: "Building",
  gh: "Using GitHub",
  git: "Using git",
  curl: "Reading web",
  wget: "Reading web",
  rg: "Searching code",
  grep: "Searching code",
  find: "Searching code",
  fd: "Searching code",
  ls: "Searching code",
  tree: "Searching code",
  cat: "Reading code",
  head: "Reading code",
  tail: "Reading code",
  less: "Reading code",
  wc: "Reading code",
};

const SHELL_WRAPPERS = new Set(["npx", "bunx", "sudo", "time", "command", "exec", "timeout", "nice", "xargs", "env"]);
const SHELL_INTERPRETERS = new Set(["bash", "sh", "zsh"]);
const SHELL_MODULE_RUNNERS = new Set(["python", "python3"]);
const SHELL_PROGRAM_RUNNERS = new Set(["uv", "poetry", "pipenv"]);
const SHELL_PACKAGE_MANAGERS = new Set(["npm", "pnpm", "yarn", "bun", "deno", "cargo", "go", "mix", "dotnet"]);
const SHELL_INSTALLERS = new Set(["npm", "pnpm", "yarn", "bun", "pip", "pip3", "brew", "apt", "apt-get"]);

/** The words of a segment from the program it actually runs, past grouping, env, and launchers. */
function shellProgramWords(segment: string): string[] {
  const words = segment.replace(/^[\s({]+/, "").replace(/[\s)}]+$/, "").split(/\s+/).filter((word) => word !== "");
  for (;;) {
    if (words.length > 0 && /^[A-Za-z_][A-Za-z0-9_]*=/.test(words[0])) {
      words.shift();
    } else if (words[0] === "command" && /^-[vV]$/.test(words[1] ?? "")) {
      return [];
    } else if (words.length > 0 && SHELL_WRAPPERS.has(words[0])) {
      words.shift();
      while (words.length > 0 && /^(-|\d)/.test(words[0])) {
        const option = words.shift();
        if (option === "-u" || option === "-g") words.shift();
      }
    } else if (SHELL_INTERPRETERS.has(words[0] ?? "") && words.slice(1).some((word) => !word.startsWith("-"))) {
      words.shift();
      while (words[0].startsWith("-")) words.shift();
    } else if (words.length > 2 && SHELL_MODULE_RUNNERS.has(words[0]) && words[1] === "-m") {
      words.splice(0, 2);
    } else if (words.length > 2 && SHELL_PROGRAM_RUNNERS.has(words[0]) && words[1] === "run") {
      words.splice(0, 2);
    } else {
      return words;
    }
  }
}

/** The label for one shell segment, from the program it runs, or undefined when unknown. */
function shellSegmentLabel(segment: string): string | undefined {
  const words = shellProgramWords(segment);
  if (words.length === 0) return undefined;
  const program = words[0].slice(words[0].lastIndexOf("/") + 1);
  const args = words.slice(1).join(" ");
  if (/\.test\.(sh|ts|js)$/.test(program) || /^plugin\s+test\b/.test(args)) return "Running tests";
  if (SHELL_PACKAGE_MANAGERS.has(program) && /^(run\s+)?test\b/.test(args)) return "Running tests";
  if ((program === "tsc" && /(^|\s)--noEmit\b/.test(args)) || (program === "prettier" && /(^|\s)--check\b/.test(args))) return "Linting";
  if (SHELL_PACKAGE_MANAGERS.has(program) && /^(run\s+)?build\b/.test(args)) return "Building";
  if (SHELL_INSTALLERS.has(program) && /^(install|add|i)\b/.test(args)) return "Installing";
  if (program === "sed") return /^-n\b/.test(args) ? "Reading code" : undefined;
  return SHELL_PROGRAM_LABELS[program];
}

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
    for (const segment of command.split(/&&|\|\||[;|\n]/)) {
      const label = shellSegmentLabel(segment);
      if (label !== undefined) return label;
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
