#!/usr/bin/env bash
# Behavior tests for the tracked cheap-model compaction summarizer
# (.pi/extensions/fm-compaction-summarizer.ts).
#
# The extension is imported as the real Pi SDK consumer it is: the installed
# @earendil-works/pi-coding-agent package supplies convertToLlm,
# serializeConversation, and getAgentDir, a real local HTTP server stands in for
# the summarizer's inference server, and every assertion runs through the
# registered `session_before_compact` handler rather than through source bytes.
# The cases pin the four guarantees docs/configuration.md states: the hook fires
# before compaction, every failure falls back to Pi's built-in summarizer, the
# reviewer inference host is refused, and the settings are read from the home.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-compaction-summarizer)
EXT="$ROOT/.pi/extensions/fm-compaction-summarizer.ts"
PI_PACKAGE_DIR=${FM_PI_PACKAGE_DIR:-"$(npm root -g 2>/dev/null)/@earendil-works/pi-coding-agent"}
FIXTURE="$TMP_ROOT/fixture"
PROJECT="$FIXTURE/project"
HOME_DIR="$FIXTURE/home"
AGENT_DIR="$FIXTURE/agent"
HARNESS="$PROJECT/run-case.mjs"

cleanup() {
  fm_test_cleanup
}
trap cleanup EXIT

command -v node >/dev/null 2>&1 || fail "the Pi SDK prerequisite is missing: node"
[ -d "$PI_PACKAGE_DIR" ] ||
  fail "the Pi SDK prerequisite is missing: $PI_PACKAGE_DIR (set FM_PI_PACKAGE_DIR to an installed @earendil-works/pi-coding-agent)"
# jiti is the loader Pi itself uses for .ts extensions; it is either a sibling
# of the package (managed install) or nested in its own node_modules (npm).
JITI_DIR=
for candidate in "$PI_PACKAGE_DIR/node_modules/jiti" "$(dirname "$(dirname "$PI_PACKAGE_DIR")")/jiti"; do
  [ -d "$candidate" ] || continue
  JITI_DIR=$candidate
  break
done
[ -n "$JITI_DIR" ] || fail "the Pi loader prerequisite is missing: jiti beside or inside $PI_PACKAGE_DIR"

install_fixture() {
  mkdir -p \
    "$PROJECT/.pi/extensions" \
    "$PROJECT/node_modules/@earendil-works" \
    "$HOME_DIR/config" \
    "$AGENT_DIR"
  cp "$EXT" "$PROJECT/.pi/extensions/fm-compaction-summarizer.ts"
  ln -s "$PI_PACKAGE_DIR" "$PROJECT/node_modules/@earendil-works/pi-coding-agent"
  ln -s "$JITI_DIR" "$PROJECT/node_modules/jiti"
  printf '%s\n' '{"type":"module"}' >"$PROJECT/package.json"
}

# One node process per case: it registers the extension, starts the stand-in
# inference server, writes the home config for that case, invokes the handler,
# and prints the evidence the bash assertions read. Keeping this in a file (not
# a command substitution) keeps stock macOS Bash 3.2 from reparsing the
# JavaScript template literals.
write_harness() {
  cat >"$HARNESS" <<'JS'
import http from "node:http";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";

const configDir = process.env.CONFIG_DIR;
const caseName = process.env.CASE;
mkdirSync(configDir, { recursive: true });
// Every case starts from a clean home: a config, reviewer-host, or Pi settings
// file left behind by an earlier case would otherwise decide this one's outcome.
for (const name of ["compaction-summarizer.json", "reviewer-inference-host"]) {
  rmSync(resolve(configDir, name), { force: true });
}
for (const name of ["settings.json", "models.json"]) {
  rmSync(resolve(process.env.AGENT_DIR, name), { force: true });
}

const requests = [];
let respond = () => {};

const server = http.createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => {
    body += chunk;
  });
  req.on("end", () => {
    let parsed = {};
    try {
      parsed = JSON.parse(body);
    } catch {
      parsed = {};
    }
    requests.push({
      url: req.url,
      model: parsed.model,
      prompt: typeof parsed.messages?.[0]?.content === "string" ? parsed.messages[0].content : "",
      authorization: req.headers.authorization || "",
      maxTokens: parsed.max_tokens,
    });
    respond(res);
  });
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const port = server.address().port;
const origin = `http://127.0.0.1:${port}`;

const mode = process.env.RESPONSE || "ok";
if (mode === "ok") {
  respond = (res) => {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ choices: [{ message: { content: process.env.SUMMARY_TEXT || "SUMMARY-FROM-CHEAP-MODEL" } }] }));
  };
} else if (mode === "empty") {
  respond = (res) => {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ choices: [{ message: { content: "   " } }] }));
  };
} else if (mode === "500") {
  respond = (res) => {
    res.writeHead(500, { "content-type": "text/plain" });
    res.end("boom");
  };
} else if (mode === "malformed") {
  respond = (res) => {
    res.writeHead(200, { "content-type": "application/json" });
    res.end("this is not json");
  };
} else if (mode === "slow") {
  respond = (res) => {
    // Unref the timer so a deliberate timeout case does not hold this process
    // open for the full stand-in delay after the assertions have run.
    setTimeout(() => {
      if (!res.writableEnded) res.end(JSON.stringify({ choices: [{ message: { content: "LATE" } }] }));
    }, 10_000).unref();
  };
}

const writeConfig = (model) => {
  if (process.env.CONFIG_MODE === "absent") return;
  if (process.env.CONFIG_MODE === "malformed") {
    writeFileSync(resolve(configDir, "compaction-summarizer.json"), "{not json");
    return;
  }
  const config = { model };
  if (process.env.PROVIDER) config.provider = process.env.PROVIDER;
  if (process.env.NO_BASE_URL !== "1") config.baseUrl = process.env.BASE_URL || `${origin}/v1`;
  if (process.env.API_KEY_ENV) config.apiKeyEnv = process.env.API_KEY_ENV;
  if (process.env.TIMEOUT_MS) config.timeoutMs = Number(process.env.TIMEOUT_MS);
  if (process.env.TINY === "true") config.tinyContext = true;
  if (process.env.TINY_MAX) config.tinyContextMaxChars = Number(process.env.TINY_MAX);
  if (process.env.ALLOW_REVIEWER_HOST === "true") config.allowReviewerHost = true;
  writeFileSync(resolve(configDir, "compaction-summarizer.json"), `${JSON.stringify(config, null, 2)}\n`);
};

const writeReviewerHost = () => {
  if (!process.env.REVIEWER_HOST) return;
  // "@server" names this case's own stand-in server, whose port is only known
  // once it is listening.
  const host = process.env.REVIEWER_HOST === "@server" ? `127.0.0.1:${port}` : process.env.REVIEWER_HOST;
  writeFileSync(resolve(configDir, "reviewer-inference-host"), `${host}\n`);
};

const writeAgentSettings = () => {
  if (!process.env.AGENT_DEFAULT_PROVIDER) return;
  writeFileSync(
    resolve(process.env.AGENT_DIR, "settings.json"),
    `${JSON.stringify({ defaultProvider: process.env.AGENT_DEFAULT_PROVIDER }, null, 2)}\n`,
  );
  const providers = {};
  providers[process.env.AGENT_DEFAULT_PROVIDER] = {
    baseUrl: process.env.AGENT_PROVIDER_BASE_URL || `${origin}/v1`,
    apiKey: process.env.AGENT_PROVIDER_KEY || "agent-provider-key",
    models: [{ id: "tiny-1" }],
  };
  writeFileSync(resolve(process.env.AGENT_DIR, "models.json"), `${JSON.stringify({ providers }, null, 2)}\n`);
};

const handlers = new Map();
const notices = [];
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
};
// Load the extension the way Pi loads it: through jiti, which transpiles the
// TypeScript source on hosts whose Node build has no TypeScript support.
const { createJiti } = await import("jiti/static");
const jiti = createJiti(import.meta.url, { moduleCache: false });
const extension = await jiti.import(process.env.EXT, { default: true });
extension(pi);
const handler = handlers.get("session_before_compact");

const makeEvent = (signal) => ({
  type: "session_before_compact",
  preparation: {
    firstKeptEntryId: "entry-0042",
    messagesToSummarize: [
      { role: "user", content: [{ type: "text", text: "Ship the summarizer hook" }] },
      { role: "assistant", content: [{ type: "text", text: "Reading Pi's compaction docs" }] },
    ],
    turnPrefixMessages: [],
    isSplitTurn: false,
    tokensBefore: 123456,
    previousSummary: "Earlier summary text",
    fileOps: { read: new Set(["docs/compaction.md"]), written: new Set(), edited: new Set(["bin/x.sh"]) },
    settings: { enabled: true, reserveTokens: 16384, keepRecentTokens: 20000 },
  },
  branchEntries: [],
  reason: "threshold",
  willRetry: false,
  signal,
});
const ctx = { ui: { notify: (message, level) => notices.push({ message, level }) } };

writeAgentSettings();
writeReviewerHost();
writeConfig(process.env.MODEL || "tiny-1");

const results = [];
const controller = new AbortController();
try {
  results.push(await handler(makeEvent(controller.signal), ctx));
  if (caseName === "config-reread") {
    writeConfig("tiny-2");
    results.push(await handler(makeEvent(controller.signal), ctx));
  }
} catch (error) {
  console.log(`threw=${error instanceof Error ? error.message : String(error)}`);
}

console.log(`handler=${handler ? "registered" : "missing"}`);
results.forEach((result, index) => {
  const suffix = results.length > 1 ? `-${index + 1}` : "";
  const compaction = result?.compaction;
  console.log(`compaction${suffix}=${compaction ? "yes" : "no"}`);
  if (compaction) {
    console.log(`summary${suffix}=${String(compaction.summary).slice(0, 200)}`);
    console.log(`firstKeptEntryId${suffix}=${compaction.firstKeptEntryId}`);
    console.log(`tokensBefore${suffix}=${compaction.tokensBefore}`);
    console.log(`details${suffix}=${JSON.stringify(compaction.details)}`);
  }
});
console.log(`request-count=${requests.length}`);
requests.forEach((request, index) => {
  console.log(`request-model-${index + 1}=${request.model}`);
  console.log(`request-url-${index + 1}=${request.url}`);
  console.log(`request-auth-${index + 1}=${request.authorization}`);
  console.log(`request-max-tokens-${index + 1}=${request.maxTokens}`);
  console.log(`request-prompt-user-${index + 1}=${request.prompt.includes("[User]: Ship the summarizer hook") ? "yes" : "no"}`);
  console.log(`request-prompt-previous-${index + 1}=${request.prompt.includes("Earlier summary text") ? "yes" : "no"}`);
});
console.log(`notice-count=${notices.length}`);
notices.forEach((notice) => console.log(`notice=${notice.level}: ${notice.message}`));

server.closeAllConnections();
server.close();
JS
}

# run_case <case> [VAR=value...]: run one harness case and print its evidence.
run_case() {
  local case_name=$1
  shift
  env \
    CASE="$case_name" \
    EXT="$PROJECT/.pi/extensions/fm-compaction-summarizer.ts" \
    FM_HOME="$HOME_DIR" \
    CONFIG_DIR="$HOME_DIR/config" \
    AGENT_DIR="$AGENT_DIR" \
    PI_CODING_AGENT_DIR="$AGENT_DIR" \
    "$@" \
    node "$HARNESS" 2>&1
}

hook_fires_before_compaction() {
  local out
  out=$(run_case summarize MODEL="tiny-1" API_KEY_ENV=FM_TEST_SUMMARY_KEY FM_TEST_SUMMARY_KEY=test-key)
  assert_contains "$out" "handler=registered" "the summarizer does not register the pre-compaction hook"
  assert_contains "$out" "compaction=yes" "the pre-compaction hook did not supply a summary"$'\n'"$out"
  assert_contains "$out" "summary=SUMMARY-FROM-CHEAP-MODEL" "the supplied summary was not the summarizer's answer"$'\n'"$out"
  assert_contains "$out" "firstKeptEntryId=entry-0042" "the supplied compaction dropped Pi's kept-entry boundary"$'\n'"$out"
  assert_contains "$out" "tokensBefore=123456" "the supplied compaction dropped Pi's pre-compaction token count"$'\n'"$out"
  assert_contains "$out" "request-model-1=tiny-1" "the summarizer did not send the configured model"$'\n'"$out"
  assert_contains "$out" "request-url-1=/v1/chat/completions" "the summarizer did not call the chat-completions endpoint"$'\n'"$out"
  assert_contains "$out" "request-auth-1=Bearer test-key" "the summarizer did not send the configured credential"$'\n'"$out"
  assert_contains "$out" "request-prompt-user-1=yes" "the summarizer prompt did not carry the serialized conversation"$'\n'"$out"
  assert_contains "$out" "request-prompt-previous-1=yes" "the summarizer prompt dropped the previous summary"$'\n'"$out"
  assert_contains "$out" "notice-count=0" "a successful summarization still notified the session"$'\n'"$out"
  pass "the pre-compaction hook supplies a summary from the configured cheap model"
}

failing_server_falls_back() {
  local out
  out=$(run_case http-error RESPONSE=500)
  assert_contains "$out" "compaction=no" "a failing summarizer server still replaced Pi's summarizer"$'\n'"$out"
  assert_not_contains "$out" "threw=" "a failing summarizer server raised into the session"$'\n'"$out"
  assert_contains "$out" "HTTP 500" "the fallback did not report the server failure"$'\n'"$out"
  assert_contains "$out" "built-in summarizer" "the fallback did not name Pi's built-in summarizer"$'\n'"$out"
  pass "an unreachable-or-failing summarizer server falls back to Pi's built-in summarizer"
}

empty_summary_falls_back() {
  local out
  out=$(run_case empty-summary RESPONSE=empty)
  assert_contains "$out" "compaction=no" "an empty summary still replaced Pi's summarizer"$'\n'"$out"
  assert_not_contains "$out" "threw=" "an empty summary raised into the session"$'\n'"$out"
  assert_contains "$out" "empty summary" "the fallback did not report the empty summary"$'\n'"$out"
  pass "an empty summary falls back to Pi's built-in summarizer"
}

malformed_response_falls_back() {
  local out
  out=$(run_case malformed-response RESPONSE=malformed)
  assert_contains "$out" "compaction=no" "a malformed summarizer response still replaced Pi's summarizer"$'\n'"$out"
  assert_contains "$out" "malformed JSON" "the fallback did not report the malformed response"$'\n'"$out"
  pass "a malformed summarizer response falls back to Pi's built-in summarizer"
}

timeout_falls_back() {
  local out
  out=$(run_case timeout RESPONSE=slow TIMEOUT_MS=250)
  assert_contains "$out" "compaction=no" "a timed-out summarizer still replaced Pi's summarizer"$'\n'"$out"
  assert_not_contains "$out" "threw=" "a timed-out summarizer raised into the session"$'\n'"$out"
  assert_contains "$out" "built-in summarizer" "the fallback did not name Pi's built-in summarizer"$'\n'"$out"
  pass "a summarizer timeout falls back to Pi's built-in summarizer"
}

malformed_config_falls_back() {
  local out
  out=$(run_case malformed-config CONFIG_MODE=malformed)
  assert_contains "$out" "compaction=no" "a malformed home config still replaced Pi's summarizer"$'\n'"$out"
  assert_contains "$out" "not valid JSON" "the fallback did not report the malformed home config"$'\n'"$out"
  assert_contains "$out" "request-count=0" "a malformed home config still reached the network"$'\n'"$out"
  pass "a malformed home config falls back to Pi's built-in summarizer"
}

absent_config_leaves_pi_alone() {
  local out
  out=$(run_case unconfigured CONFIG_MODE=absent)
  assert_contains "$out" "handler=registered" "the summarizer does not register the pre-compaction hook"$'\n'"$out"
  assert_contains "$out" "compaction=no" "an unconfigured home still replaced Pi's summarizer"$'\n'"$out"
  assert_contains "$out" "request-count=0" "an unconfigured home still reached the network"$'\n'"$out"
  assert_contains "$out" "notice-count=0" "an unconfigured home still notified the session"$'\n'"$out"
  pass "an unconfigured home leaves Pi's own summarizer in place silently"
}

refuses_the_reviewer_host() {
  local out
  out=$(run_case reviewer-host REVIEWER_HOST=@server)
  assert_contains "$out" "compaction=no" "the summarizer accepted the reviewer inference host"$'\n'"$out"
  assert_contains "$out" "request-count=0" "the summarizer still called the reviewer inference host"$'\n'"$out"
  assert_contains "$out" "reviewers run on" "the refusal did not say why the host was refused"$'\n'"$out"
  pass "the summarizer refuses the inference host the fleet's reviewers run on"
}

refuses_the_default_provider_host() {
  local out
  out=$(run_case default-provider-host \
    NO_BASE_URL=1 PROVIDER=local AGENT_DEFAULT_PROVIDER=local AGENT_PROVIDER_BASE_URL="http://127.0.0.1:1/v1")
  assert_contains "$out" "compaction=no" "the summarizer accepted the Pi default provider host"$'\n'"$out"
  assert_contains "$out" "request-count=0" "the summarizer still called the Pi default provider host"$'\n'"$out"
  assert_contains "$out" "reviewers run on" "the refusal did not say why the host was refused"$'\n'"$out"
  pass "the summarizer treats Pi's default provider server as the reviewer host"
}

tiny_context_may_share_the_host() {
  local out
  out=$(run_case tiny-context REVIEWER_HOST=@server TINY=true TINY_MAX=100000)
  assert_contains "$out" "compaction=yes" "a declared tiny context was refused its own host"$'\n'"$out"
  pass "a declared and measured tiny context may summarize on the reviewer host"
}

oversized_context_is_still_refused() {
  local out
  out=$(run_case tiny-context-over-bound REVIEWER_HOST=@server TINY=true TINY_MAX=10)
  assert_contains "$out" "compaction=no" "a request far larger than the declared tiny bound was accepted"$'\n'"$out"
  assert_contains "$out" "over the 10-character tiny bound" "the refusal did not name the measured size"$'\n'"$out"
  pass "a tiny-context declaration is refused when the measured request is not tiny"
}

config_comes_from_the_home() {
  local out
  out=$(run_case config-reread MODEL="tiny-1")
  assert_contains "$out" "request-model-1=tiny-1" "the summarizer ignored the home's first model"$'\n'"$out"
  assert_contains "$out" "request-model-2=tiny-2" "the summarizer cached a model instead of reading the home"$'\n'"$out"
  pass "the summarizer model is read from the home on every compaction"
}

install_fixture
write_harness
fm_test_run \
  hook_fires_before_compaction \
  failing_server_falls_back \
  empty_summary_falls_back \
  malformed_response_falls_back \
  timeout_falls_back \
  malformed_config_falls_back \
  absent_config_leaves_pi_alone \
  refuses_the_reviewer_host \
  refuses_the_default_provider_host \
  tiny_context_may_share_the_host \
  oversized_context_is_still_refused \
  config_comes_from_the_home
