// Firstmate's cheap-model compaction summarizer.
//
// Pi fires `session_before_compact` immediately before each compaction (manual
// `/compact`, the context threshold, and overflow recovery) and lets an
// extension supply the summary; returning nothing keeps Pi's own summarizer.
// Verified against Pi 1.6.1's installed docs (docs/compaction.md,
// examples/extensions/custom-compaction.ts) and dist/core/extensions/types.d.ts.
//
// The compaction trigger itself is untouched: Pi still decides when to compact.
// This file only replaces who writes the summary, and it replaces that only when
// the home configures a summarizer at all. Every failure path - absent or
// malformed config, unreachable server, non-2xx status, malformed response,
// empty summary, timeout, or abort - returns nothing so Pi's built-in
// summarizer runs and the session continues.
//
// Two home files, both under the effective home's config directory (FM_HOME,
// then FM_ROOT_OVERRIDE, then this tracked root; FM_CONFIG_OVERRIDE selects the
// directory directly for tests and specialized setup):
//   config/compaction-summarizer.json  the summarizer settings (owner: the
//                                      "Compaction summarizer" section of
//                                      docs/configuration.md)
//   config/reviewer-inference-host     optional one-line override naming the
//                                      inference host the fleet's reviewers run
//                                      on; absent means Pi's default provider
//
// The reviewer-host refusal exists because the summarization prompt is large:
// old messages are serialized with each tool result capped at 2000 characters,
// so a summarizer on the reviewer host competes with the reviewers for the same
// server. A same-host summarizer is refused unless the home explicitly names a
// different server, explicitly accepts the shared host, or declares a tiny
// context and the measured prompt is actually tiny.
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { convertToLlm, getAgentDir, serializeConversation } from "@earendil-works/pi-coding-agent";

const extensionFile = fileURLToPath(import.meta.url);
const trackedRoot = resolve(dirname(extensionFile), "..", "..");

const DEFAULT_TIMEOUT_MS = 120_000;
const DEFAULT_MAX_TOKENS = 4096;
const DEFAULT_TINY_CONTEXT_MAX_CHARS = 8000;

// Minimal prompt: enough to stop the model continuing the conversation instead
// of summarizing it. Everything else in the request is the serialized messages.
const SUMMARY_INSTRUCTION =
  "Summarize the conversation below so the work can continue after it is dropped from context. " +
  "Keep the goal, constraints, decisions and their reasons, files and commands touched, current state, open questions, and next steps. " +
  "Reply with the summary only; do not continue the conversation.";

type SummarizerConfig = {
  provider?: string;
  model: string;
  baseUrl?: string;
  apiKey?: string;
  apiKeyEnv?: string;
  apiKeyFile?: string;
  timeoutMs: number;
  maxTokens: number;
  tinyContext: boolean;
  tinyContextMaxChars: number;
  allowReviewerHost: boolean;
};

type ConfigRead =
  | { kind: "absent" }
  | { kind: "invalid"; reason: string }
  | { kind: "configured"; config: SummarizerConfig };

type Prepared = {
  prompt: string;
  config: SummarizerConfig;
  modelId: string;
  baseUrl: string;
  apiKey?: string;
};

type Ready = { ok: true; value: Prepared };
type Refused = { ok: false; reason: string };
type Resolution = Ready | Refused;

const effectiveHome = (): string =>
  process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || trackedRoot;

const configDirectory = (): string =>
  process.env.FM_CONFIG_OVERRIDE || resolve(effectiveHome(), "config");

const readTextFile = (path: string): string | undefined => {
  try {
    return readFileSync(path, "utf8");
  } catch {
    return undefined;
  }
};

const readJsonFile = (path: string): unknown => {
  const text = readTextFile(path);
  if (text === undefined) return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
};

const nonNegativeInt = (value: unknown, fallback: number): number => {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0) return fallback;
  return value;
};

// `provider/modelId` splits at the first slash so a provider-qualified id with
// its own slashes survives, matching config/supervision-branch-model's rule.
const splitModel = (raw: string): { provider?: string; modelId: string } => {
  const slash = raw.indexOf("/");
  if (slash <= 0) return { modelId: raw };
  return { provider: raw.slice(0, slash), modelId: raw.slice(slash + 1) };
};

const readSummarizerConfig = (directory: string): ConfigRead => {
  const path = resolve(directory, "compaction-summarizer.json");
  const text = readTextFile(path);
  if (text === undefined) return { kind: "absent" };
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch (error) {
    const reason = error instanceof Error ? error.message : String(error);
    return { kind: "invalid", reason: `${path} is not valid JSON: ${reason}` };
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return { kind: "invalid", reason: `${path} must hold one JSON object` };
  }
  const record = parsed as Record<string, unknown>;
  if (typeof record.model !== "string" || !record.model.trim()) {
    return { kind: "invalid", reason: `${path} must name a "model"` };
  }
  const split = splitModel(record.model.trim());
  const provider =
    typeof record.provider === "string" && record.provider.trim()
      ? record.provider.trim()
      : split.provider;
  const stringField = (key: string): string | undefined => {
    const value = record[key];
    return typeof value === "string" && value.trim() ? value.trim() : undefined;
  };
  return {
    kind: "configured",
    config: {
      provider,
      model: split.modelId,
      baseUrl: stringField("baseUrl"),
      apiKey: stringField("apiKey"),
      apiKeyEnv: stringField("apiKeyEnv"),
      apiKeyFile: stringField("apiKeyFile"),
      timeoutMs: nonNegativeInt(record.timeoutMs, DEFAULT_TIMEOUT_MS) || DEFAULT_TIMEOUT_MS,
      maxTokens: nonNegativeInt(record.maxTokens, DEFAULT_MAX_TOKENS) || DEFAULT_MAX_TOKENS,
      tinyContext: record.tinyContext === true,
      tinyContextMaxChars:
        nonNegativeInt(record.tinyContextMaxChars, DEFAULT_TINY_CONTEXT_MAX_CHARS) ||
        DEFAULT_TINY_CONTEXT_MAX_CHARS,
      allowReviewerHost: record.allowReviewerHost === true,
    },
  };
};

// Host identity is compared as normalized `host:port`, with loopback spellings
// collapsed, so two spellings of one server cannot slip past the refusal.
const normalizeHost = (raw: string): string | undefined => {
  const value = raw.trim();
  if (!value) return undefined;
  let url: URL;
  try {
    url = new URL(value.includes("://") ? value : `http://${value}`);
  } catch {
    return undefined;
  }
  if (!url.hostname) return undefined;
  const bare = url.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  const host = bare === "127.0.0.1" || bare === "::1" || bare === "0.0.0.0" ? "localhost" : bare;
  const port = url.port || (url.protocol === "https:" ? "443" : "80");
  return `${host}:${port}`;
};

type ProviderEntry = { baseUrl?: string; apiKey?: string };

const providerEntry = (agentDir: string, provider: string | undefined): ProviderEntry | undefined => {
  if (!provider) return undefined;
  const models = readJsonFile(resolve(agentDir, "models.json"));
  if (!models || typeof models !== "object") return undefined;
  const providers = (models as Record<string, unknown>).providers;
  if (!providers || typeof providers !== "object") return undefined;
  const entry = (providers as Record<string, unknown>)[provider];
  if (!entry || typeof entry !== "object") return undefined;
  const record = entry as Record<string, unknown>;
  return {
    baseUrl: typeof record.baseUrl === "string" ? record.baseUrl : undefined,
    apiKey: typeof record.apiKey === "string" ? record.apiKey : undefined,
  };
};

const defaultProvider = (agentDir: string): string | undefined => {
  const settings = readJsonFile(resolve(agentDir, "settings.json"));
  if (!settings || typeof settings !== "object") return undefined;
  const value = (settings as Record<string, unknown>).defaultProvider;
  return typeof value === "string" && value.trim() ? value.trim() : undefined;
};

// The reviewers run Pi sessions on this home's default provider, so that
// provider's server is the reviewer host unless the home names one explicitly.
const reviewerHost = (directory: string, agentDir: string): string | undefined => {
  const override = readTextFile(resolve(directory, "reviewer-inference-host"));
  if (override !== undefined && override.trim()) return normalizeHost(override);
  const entry = providerEntry(agentDir, defaultProvider(agentDir));
  return entry?.baseUrl ? normalizeHost(entry.baseUrl) : undefined;
};

const resolveApiKey = (
  config: SummarizerConfig,
  provider: ProviderEntry | undefined,
  home: string,
): string | undefined => {
  if (config.apiKeyEnv) {
    const value = process.env[config.apiKeyEnv];
    if (value && value.trim()) return value.trim();
  }
  if (config.apiKeyFile) {
    const value = readTextFile(resolve(home, config.apiKeyFile));
    if (value && value.trim()) return value.trim();
  }
  if (config.apiKey) return config.apiKey;
  return provider?.apiKey;
};

const chatCompletionsEndpoint = (baseUrl: string): string => {
  const trimmed = baseUrl.trim().replace(/\/+$/, "");
  if (/\/chat\/completions$/.test(trimmed)) return trimmed;
  return `${trimmed}/chat/completions`;
};

const buildPrompt = (event: any): string => {
  const preparation = event.preparation ?? {};
  const messages = [
    ...(Array.isArray(preparation.messagesToSummarize) ? preparation.messagesToSummarize : []),
    ...(Array.isArray(preparation.turnPrefixMessages) ? preparation.turnPrefixMessages : []),
  ];
  const conversation = serializeConversation(convertToLlm(messages));
  const sections = [SUMMARY_INSTRUCTION];
  if (typeof preparation.previousSummary === "string" && preparation.previousSummary.trim()) {
    sections.push(`Previous summary:\n${preparation.previousSummary.trim()}`);
  }
  if (typeof event.customInstructions === "string" && event.customInstructions.trim()) {
    sections.push(`Additional focus:\n${event.customInstructions.trim()}`);
  }
  sections.push(`<conversation>\n${conversation}\n</conversation>`);
  return sections.join("\n\n");
};

const resolvePrepared = (directory: string, home: string, event: any, agentDir: string): Resolution => {
  const read = readSummarizerConfig(directory);
  if (read.kind === "absent") return { ok: false, reason: "no summarizer configured" };
  if (read.kind === "invalid") return { ok: false, reason: read.reason };
  const config = read.config;
  const prompt = buildPrompt(event);
  const provider = providerEntry(agentDir, config.provider);
  const baseUrl = config.baseUrl ?? provider?.baseUrl;
  if (!baseUrl) {
    return {
      ok: false,
      reason: `cannot resolve a server for model "${config.model}": set "baseUrl" in config/compaction-summarizer.json`,
    };
  }
  const summarizerHost = normalizeHost(baseUrl);
  if (!summarizerHost) {
    return { ok: false, reason: `"${baseUrl}" is not a usable server address` };
  }
  if (!config.allowReviewerHost) {
    const reviewers = reviewerHost(directory, agentDir);
    if (reviewers && reviewers === summarizerHost) {
      if (!config.tinyContext) {
        return {
          ok: false,
          reason:
            `refusing to summarize through ${summarizerHost} because that is the inference host this fleet's reviewers run on; ` +
            `set "baseUrl" in config/compaction-summarizer.json to a different server, or declare "tinyContext": true for a genuinely tiny context`,
        };
      }
      if (prompt.length > config.tinyContextMaxChars) {
        return {
          ok: false,
          reason:
            `refusing to summarize through ${summarizerHost}, the reviewer inference host: "tinyContext" is declared but the request is ${prompt.length} characters, over the ${config.tinyContextMaxChars}-character tiny bound`,
        };
      }
    }
  }
  return {
    ok: true,
    value: {
      prompt,
      config,
      modelId: config.model,
      baseUrl,
      apiKey: resolveApiKey(config, provider, home),
    },
  };
};

const summaryText = (payload: unknown): string | undefined => {
  if (!payload || typeof payload !== "object") return undefined;
  const choices = (payload as Record<string, unknown>).choices;
  if (!Array.isArray(choices) || choices.length === 0) return undefined;
  const message = (choices[0] as Record<string, unknown> | undefined)?.message;
  if (!message || typeof message !== "object") return undefined;
  const content = (message as Record<string, unknown>).content;
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    const text = content
      .map((part) =>
        part && typeof part === "object" && typeof (part as Record<string, unknown>).text === "string"
          ? ((part as Record<string, unknown>).text as string)
          : "",
      )
      .join("\n");
    return text;
  }
  return undefined;
};

const requestSummary = async (
  prepared: Prepared,
  signal: AbortSignal | undefined,
  timeoutMs: number,
): Promise<string> => {
  const timeout = AbortSignal.timeout(timeoutMs);
  const combined = signal ? AbortSignal.any([signal, timeout]) : timeout;
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (prepared.apiKey) headers.authorization = `Bearer ${prepared.apiKey}`;
  const response = await fetch(chatCompletionsEndpoint(prepared.baseUrl), {
    method: "POST",
    headers,
    body: JSON.stringify({
      model: prepared.modelId,
      messages: [{ role: "user", content: prepared.prompt }],
      max_tokens: prepared.config.maxTokens,
      stream: false,
    }),
    signal: combined,
  });
  if (!response.ok) {
    throw new Error(`summarizer server answered HTTP ${response.status}`);
  }
  let payload: unknown;
  try {
    payload = await response.json();
  } catch {
    throw new Error("summarizer server answered with malformed JSON");
  }
  const text = summaryText(payload);
  if (text === undefined) throw new Error("summarizer response carried no message content");
  if (!text.trim()) throw new Error("summarizer returned an empty summary");
  return text.trim();
};

export default function (pi: ExtensionAPI) {
  let lastNotice = "";
  const notify = (ctx: ExtensionContext, message: string, level: "info" | "warning") => {
    if (message === lastNotice) return;
    lastNotice = message;
    try {
      ctx?.ui?.notify?.(message, level);
    } catch {
      // A notification surface that is unavailable must never fail the fallback.
    }
  };

  pi.on("session_before_compact", async (event, ctx) => {
    const directory = configDirectory();
    const home = effectiveHome();
    const agentDir = (() => {
      try {
        return getAgentDir();
      } catch {
        return resolve(homedir(), ".pi", "agent");
      }
    })();
    let resolution: Resolution;
    try {
      resolution = resolvePrepared(directory, home, event, agentDir);
    } catch (error) {
      const reason = error instanceof Error ? error.message : String(error);
      notify(ctx, `Firstmate compaction summarizer unavailable (${reason}); using Pi's built-in summarizer.`, "warning");
      return;
    }
    if (!resolution.ok) {
      if (resolution.reason !== "no summarizer configured") {
        notify(ctx, `Firstmate compaction summarizer: ${resolution.reason}. Using Pi's built-in summarizer.`, "warning");
      }
      return;
    }
    try {
      const summary = await requestSummary(resolution.value, event.signal, resolution.value.config.timeoutMs);
      const preparation = event.preparation ?? {};
      const fileOps = preparation.fileOps ?? { read: new Set(), written: new Set(), edited: new Set() };
      return {
        compaction: {
          summary,
          firstKeptEntryId: preparation.firstKeptEntryId,
          tokensBefore: preparation.tokensBefore,
          details: {
            readFiles: [...(fileOps.read ?? [])],
            modifiedFiles: [...(fileOps.written ?? []), ...(fileOps.edited ?? [])],
          },
        },
      };
    } catch (error) {
      if (event.signal?.aborted) return;
      const reason = error instanceof Error ? error.message : String(error);
      notify(ctx, `Firstmate compaction summarizer failed (${reason}); using Pi's built-in summarizer.`, "warning");
      return;
    }
  });
}
