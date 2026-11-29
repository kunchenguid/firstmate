# Native session-start adapters

This doc is for operators who need to know which harnesses run `bin/fm-session-start.sh` when a session opens, which only nudge the agent to run it, and how clear, compaction, and resume are handled.
AGENTS.md section 3 is the authoritative behavioral contract for session start.
This file owns how the tracked native session-open adapters deliver it, and the compatibility limits that force two tiers rather than one.

One term recurs throughout:

- The digest is the ordered startup report that `bin/fm-session-start.sh` prints.

## Find a topic

| Question | Section |
| --- | --- |
| Which harness runs the digest and which only nudges it | [Tier by harness](#tier-by-harness) |
| What each session-open source triggers | [Source routing](#source-routing) |
| How long the digest may block and what happens when it runs out of time | [Runtime bound](#runtime-bound) |
| When the wrappers stay silent and which exit codes they use | [Shared wrapper and safety](#shared-wrapper-and-safety) |
| How one harness wires its session-open hook | [Harness transports](#harness-transports) |
| Which tests prove each guarantee | [Regression coverage](#regression-coverage) |

## Session-open tiers

Firstmate ships two session-open tiers.
The tier is a property of the harness surface, not of the home.

| Tier | What the adapter does | Used by |
| --- | --- | --- |
| Run | Executes `bin/fm-session-start.sh` through the native session-open adapter and gates its ordered digest into model context before the first turn. | Claude, `codex exec`, [Codex interactive TUI](#codex-interactive-tui), Pi / pi-signed, omp, Cursor, Antigravity (agy) |
| Nudge | Asks the agent to run the digest through the native adapter or the tracked session-start instruction. | Grok, OpenCode, and run-tier sources routed to the nudge |

### Tier by harness

| Harness surface | Tier | Details |
| --- | --- | --- |
| Claude | Run | [Claude](#claude) |
| Codex exec | Run | [Codex exec](#codex-exec) |
| Codex interactive TUI | Run with native project SessionStart hooks; otherwise uncovered | [Codex interactive TUI](#codex-interactive-tui) |
| Pi / pi-signed | Run | [Pi and pi-signed](#pi-and-pi-signed) |
| OpenCode | Nudge | [OpenCode](#opencode) |
| Grok | Nudge | [Grok](#grok) |
| Cursor | Run | [Cursor](#cursor) |
| omp | Run | [omp](#omp) |
| Antigravity (agy) | Run | [Antigravity (agy)](#antigravity-agy) |
| Cursor compaction | Uncovered | [Cursor compaction](#cursor-compaction) |

### Why the run tier exists

The run tier exists because the nudge can only ask.
An agent can defer an instruction, including when a first-command skill has its own read-only path.
Running the digest through the native adapter removes that discretion, so even a session whose first command is a skill has already taken the helm.

The nudge tier remains the floor for harnesses that cannot carry hook stdout into model context.
It is never a second contract: both tiers end in the same `bin/fm-session-start.sh`.

## Source routing

`bin/fm-sessionstart-run.sh` is the single owner of what a session-open source means.
Because of that, no harness matcher string has to encode that policy.
The run wrapper learns the source in one of two ways:

- It takes `--source <name>` when the adapter knows the source natively.
- Otherwise it reads the `source` field from a Claude/Codex-shaped JSON hook payload on stdin.

A re-emit (`--reemit`) reprints the digest for a process that already has the helm and lost only its context.

| Source | Action | Why |
| --- | --- | --- |
| `startup`, `new` | Full digest | This is a true session start that has not taken the helm; Pi CLI continuations are refined to `resume` by the adapter before reaching this boundary. |
| `clear`, `compact` | `--reemit` after a proven complete startup, otherwise full digest | This process normally has the helm and lost only its context, but an earlier hook may have been truncated after acquiring the lock. |
| `resume`, `reload`, `fork` | Delegate to the nudge wrapper | Prior context is restored, so re-running is redundant when the lock is still ours and an instruction is enough when a new process resumed an old session. |
| unreadable or unrecognized | Full digest | Taking the helm redundantly is cheap and idempotent; not taking it is the bug this tier exists to fix. |

### Change from the previous nudge matcher

This routing deliberately inverts the previous nudge matcher, which fired on `startup|resume|clear` and excluded `compact`.

- Compaction is covered where a tracked adapter delivers that source, because a compacted session has lost exactly the digest it needs.
- Resume is excluded from the run because it restores that digest instead of losing it.

### Lock and completion interlock

Two records together are the idempotency interlock for the whole scheme:

- Current harness ownership of the lock.
- Its matching `state/.session-start-complete` record.

The full digest updates the completion record in this order:

1. It acquires the lock.
2. It clears the completion record.
3. It republishes the lock owner's pid only after every stage completes.

So `clear` or `compact` cannot use the re-emit path after a truncated run.
The [Pi compaction prerequisite](#pi-compaction-delivery) has its own exclusions even on the full-digest path.

`bin/fm-lock.sh` treats a lock as this session's own when it is owned through either of these:

- The shared ancestry verdict.
- A trusted same-session Claude id.

So a proven `clear` or `compact` re-emit re-verifies ownership and proceeds.
A lock another live session took meanwhile still produces the ordinary read-only digest.

The [`bin/fm-lock.sh` header](../bin/fm-lock.sh) owns claim-lock recovery and refusal behavior.
If startup names an unreclaimable lock directory, inspect the reported path's contents and permissions before retrying.

### Nudge wrapper on a run-tier harness

On a run-tier harness, only `resume`, `reload`, and `fork` are routed to the nudge wrapper.
The nudge wrapper has its own separate ancestry-only check, which normally stays silent when this process already holds the lock.
A background Claude helper-chain recycle can break that ancestry.
The wrapper may then emit a redundant nudge even though the shared same-session verdict still owns the lock.
The requested session start remains idempotent.

### Re-emit mechanics

`bin/fm-session-start.sh --reemit` owns these re-emit details:

- Which work a re-emit skips.
- Its true-start AGENTS.md baseline.
- Its supported stale-instruction refresh pairs.

The `bin/fm-session-start.sh` header is the single owner of those mechanics.

## Runtime bound

While the digest runs, the run tier blocks one of two things:

- Hook-driven session initialization.
- Pi's first provider preflight.

So `bin/fm-session-start.sh` bounds itself rather than betting on an unbounded prerequisite.

### Network work stays off the blocking path

The digest makes no external-network call at all.
Every network call it owes runs off the blocking path, in the separately bounded deferred stage owned by `bin/fm-startup-network.sh`.
So an unreachable host can no longer consume this budget.

### Digest timeout

Some digest work remains local but unbounded:

- Tool version probes.
- The backlog listing.

So the whole digest still runs as one bounded child, default 120s via `FM_SESSION_START_TIMEOUT`.

Each per-task endpoint liveness read runs serially in its own crash-isolated child, bounded by `FM_SESSION_START_ENDPOINT_TIMEOUT` (default 10s; a non-numeric or zero value falls back to the default).
So a read that hangs or dies becomes that task's own `endpoint: error` line and the digest continues.
With a wedged backend the stage's ceiling is tasks times that per-read bound and can itself reach the digest bound.

The per-item backlog row reads inside bootstrap's reconcile and close-replay sweeps are the exception.
Each of those reads is bounded by `FM_BACKLOG_ROW_TIMEOUT_SECS` (default 10s) through `bin/fm-backlog-transition-lib.sh`.
The first bound hit latches the sweep.
Later reads in that sweep then return immediately while still naming their own item.

When timeout, gtimeout, and perl are unavailable, the shared timeout owner falls back to a pure-Bash process-group watchdog.
So no supported host runs the digest unbounded.

### When the child stops early

The child streams into the native transport as it runs.
So everything emitted before the child stopped is retained for delivery.
The parent then prints a `STARTUP TRUNCATED` banner on any nonzero child exit, not only the bound, that names:

- The stage that did not finish.
- The stages that were therefore never emitted.
- Whether the child hit its bound or died unexpectedly with its exit status.

The parent still exits 0.
The regression evidence for both shapes is in [`docs/verification/supervision.md`](verification/supervision.md#per-task-endpoint-reads-cannot-truncate-the-digest).
The registered hook timeouts sit above that budget, so the harness never preempts the banner.

The deferred startup stage deliberately runs in its own process group under its own deadline.
So a truncated digest does neither of these:

- Kill the network checks and inactive-outcome scan it was not waiting for.
- Orphan unbounded network work.

## Shared wrapper and safety

`bin/fm-sessionstart-run.sh` and `bin/fm-sessionstart-nudge.sh` share the same two eligibility owners.

- They source `bin/fm-gate-refuse-lib.sh` and stay silent for a no-mistakes gate agent identified by `NO_MISTAKES_GATE` or a `.no-mistakes/repos/*.git` git-common-dir.
- They share `bin/fm-primary-scope-lib.sh` with `bin/fm-turnend-guard.sh`, so every hook uses one primary-detection owner.

A fresh clone has no gitignored state directory yet.
When the root otherwise qualifies as primary, the run wrapper creates the state directory before the unchanged scope check, so the first session takes the helm without a manual `mkdir state`.
If that creation fails, the run wrapper prints one stderr line naming the state directory and the reason, then stands down as it would for any ineligible root.
The nudge wrapper and every other hook still stand down while the state directory is missing.

The Guard Predicates section of [`turnend-guard.md`](turnend-guard.md#guard-predicates) owns marker validation, plain-checkout detection, and required Firstmate-shaped paths.

### Nudge payload

The nudge payload has three parts:

- It starts with U+2063 and the stable `FIRSTMATE_OP: ` label.
- It carries the current `session-start` protocol kind.
- It retains exactly ``Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions.`` as its body.

The Ahoy skill owns the rule that this marked operational input is never a captain-authored session boundary, including its narrow legacy compatibility cases.
The Ahoy skill's own step 0 helm check is the fallback that protects a nudge-tier harness whose first command is a skill.

### Nudge wrapper lock check

Before printing, the nudge wrapper reads `state/.lock` and walks at most eight parents from its own pid.
It does this in its own separate, hard-coded loop, independent of two other ownership checks:

- The shared sixteen-hop ancestry walk in `bin/fm-session-lock-lib.sh` that `bin/fm-lock.sh` uses for anchor selection and ownership.
- Pi's `lockOwnership()`.

If the lock names a live pid in that ancestry, session start already ran in this harness session and the wrapper stays silent.
That loop reads each parent link through the `ps` binary, so a host that refuses `ps` cannot confirm a numeric lock's ancestry and the wrapper prints the nudge even for a session that already holds the lock.
On Windows/Git Bash, a lock holding a tagged `win:<pid>` identity is outside this process table, so the wrapper instead asks the library's `fm_session_lock_owned_by_self`, whose Windows process-boundary bridge owns that identity.

### Exit codes

Every ordinary transport path in both wrappers exits 0, including malformed state and adapter errors.
The reason is that a Claude SessionStart exit 2 blocks session initialization.

The run wrapper's internal `--pi-prerequisite` mode uses silent exit 3 only for an intentional gate or scope stand-down.
That exit lets Pi distinguish ineligibility from an eligible empty native result.
It does not change any harness hook's exit contract.

These conditions therefore surface as follows:

- A lock another session holds surfaces as digest text.
- A truncated digest surfaces as digest text.
- Broken GitHub auth surfaces through the deferred network result, inline or as a wake.

None of these becomes a refusal to open the session.

## Harness transports

Each subsection below gives one harness surface's tier, its tracked transport, and its current compatibility.

### Claude

Claude is a run-tier harness.
`.claude/settings.json` registers one unmatched `SessionStart` hook, invoked through `CLAUDE_PROJECT_DIR` with a 180s timeout.
The wrapper reads `source` from the hook payload.
Native stdout context injection is supported.
Claude caps one hook output string at 10,000 characters.
Above the cap the model receives a preview of the first 2,000 characters plus the path of a saved file, and is not asked to read that file.
A context re-emit therefore prints a short `RE-EMIT CUE` first, which tells the model to read the saved file.

### Codex exec

Codex exec is a run-tier harness.
The `.codex/hooks.json` transport does three things:

1. It anchors to the hook process working directory.
2. It verifies a Firstmate-shaped hook-bearing root.
3. It pipes the hook payload into the wrapper with a 180s timeout.

Native stdout context injection is supported under `codex exec`.

### Codex interactive TUI

For an eligible Firstmate primary, the tracked project `SessionStart` hook delivers the ordered startup digest before the first model call regardless of whether the [native Stop park](configuration.md#codex-native-stop-park-configcodex-stop-park) is enabled.
The digest uses the native Codex process in its ancestry to identify the harness and render its supervision instructions.
See the [native TUI verification](verification/runtime-backends.md#native-codex-supervision-park) and the [SessionStart ancestry regression](verification/runtime-backends.md#ancestry-reach-across-the-codex-sessionstart-hook) for measured coverage.
Run the digest manually when the project hook does not fire.
Firstmate ships no global hook and does not claim compaction, re-emit, or instruction-refresh delivery for this surface.

### Pi and pi-signed

Pi and pi-signed are run-tier harnesses.
The tracked transport is `.pi/extensions/fm-primary-turnend-guard.ts`.
The extension maps Pi events onto wrapper sources:

- It maps `session_start` reasons `startup`, `new`, `resume`, and `fork` onto wrapper sources.
- It refines a Pi-reported `startup` to `resume` only when a continuation, resume-selection, or explicit-session flag accompanies a session header older than the current process.
- It maps a fork flag to `fork`.
- It handles `session_compact` as the compaction equivalent.
- Pi's `reload` reason is deliberately unmapped, as it always was.

Setup-created entries such as `--name` are not restoration evidence.

Each mapped `session_start` generation starts one native prerequisite.
`before_agent_start` awaits its matching result and returns one persistent context message before the first provider call.
Compaction uses the separate [Pi compaction delivery](#pi-compaction-delivery) path.

#### Pi message delivery

Pi is the only adapter that injects a message or ephemeral context rather than hook stdout.
So whatever it injects must carry operational provenance, or the Ahoy skill would have to guess whether it was captain-authored.

For `session_start`, the extension does the following:

1. It activates a session-id and monotonic-generation owner synchronously.
2. It starts the wrapper once.
3. It makes `before_agent_start` await that same promise before returning Pi's persistent `message` result.

Replacement or shutdown stops the matching process group.
Stale generations cannot deliver into the active session.

An eligible native failure or empty result settles before the extension returns the existing exact manual instruction.
So native and manual startup never run concurrently.

An intentional gate or non-primary stand-down returns no message.
Context-preserving sources retain their existing silent result when the current process already holds the lock.

The extension encodes an unencoded digest or fallback as `session-start` operational input and leaves an already-encoded nudge alone.

#### Pi delivery size limit

The extension streams the hook to completion and retains at most 512 KiB for message delivery.
Whenever the digest is incomplete, this approved containment keeps the prefix and appends a loud `PI SESSION-START DELIVERY TRUNCATED` marker with direct-inspection guidance.

#### Pi compaction delivery

Compaction shares that same generation ownership and cancellation - a stale or superseded compaction cannot deliver - but is deliberately different from startup delivery: a persistent full custom message would refill the context Pi just reduced and would itself enter a later summarization span, and an automatic retry may have no new `before_agent_start` to await.
The extension captures the active compaction reserve from `session_before_compact`, runs the ordinary `compact` source through the same generation machinery, and stores its bounded output as a custom entry that does not participate in model context, never through an optionless `sendMessage`.
An intentionally ineligible or cancelled result clears the refresh and writes no refresh entry; an eligible failed or empty digest retains a fallback pointer and emits a warning.
Every Pi compaction prerequisite, including a full digest, skips wake draining and presentation, startup network checks, and publishing the startup completion record.
Queued wakes, unread status, open decisions, and branch-outcome replay remain pending for ordinary startup or a drain.
Branch-outcome tail seeding, Pi lease sweeping, and watcher-health checks still run.
Pi compaction preflight propagates the timed digest child’s failure so partial output uses the fallback.
Only Pi compaction preflight opens a separate channel for the fleet lock verdict. The refresh saves whether ownership was verified, refused, or unavailable. Truncated and pointer-only delivery preserve a refusal or require ownership verification before any fleet mutation when the verdict is unavailable.
The digest renderer fingerprints the same AGENTS.md bytes it uses for the refresh and reports that SHA-256 fingerprint separately from the digest text. Each delivery checks that fingerprint against the current file, including in the session that generated it. A missing or changed fingerprint limits delivery to the bounded pointer. The compact renderer keeps ownership prose out of the saved digest. Live and restored delivery use one bounded subprocess to snapshot the instruction file and apply the canonical harness ownership rule. Entries saved before ownership prose was removed use the bounded pointer. Queued work and tangle presence are saved as structured facts. Full and pointer refreshes use the current verdict to generate wake and repair guidance, even when multiple requests encounter stale instructions. The subprocess completes the canonical ownership probe, then checks the lock identity and the AGENTS.md identity and fingerprint synchronously. Immediately before returning, it checks the same lock identity again. That second lock check defines the snapshot return boundary. A mismatch, unreadable or non-regular state, or a timeout at that boundary makes ownership unavailable and rules out raw digest delivery. The provider hook awaits the IPC hand-back and assembles the request from the returned snapshot. State can change during the hand-back or before the provider sends the request.
Incomplete backlog cleanup outcomes are saved with their task labels and included in every delivery form. If the verdict, pointer, and cleanup diagnostics exceed the budget, the extension suppresses the refresh and warns the operator.
If saving the refresh entry fails, the extension suppresses the refresh and warns the operator.
The extension generates the refresh once per compaction and reuses it ephemerally for later prompts, tool continuations, and overflow retries.
Delivery neither queues a continuation nor accumulates in session history.
The selected model's context window sets the outer budget.
The extension reserves the larger of Pi's effective compaction reserve and the request's output allowance, using the selected model's maximum output when the request allowance is unavailable.
Provider requests that reference server-held history omit the refresh because that history is unavailable to the budget.
Anthropic requests with declared fallbacks use the smallest verified destination window.
Pi's cache-warming decision hook stops replays while a refresh is active because it cannot identify the exact bounded refresh from the original request.
For supported payload formats, the extension replaces a request-local slot at `before_provider_request` using the prompt, messages, and tool declarations visible to that handler.
Provider handlers that run afterward can still change the payload beyond that measurement.
Earlier third-party handlers can relocate or copy the staged marker outside the supported adapter transforms.
The extension strips displaced markers, preserves other provider-visible payload in those messages, and inserts the refresh only at user priority.
Adapters without a measurable finalized payload suppress the refresh and report that the budget is unavailable.
The base budget recursively sums the raw UTF-8 bytes of keys and values in the rebuilt provider-visible messages, the effective system prompt, and active tool definitions after marker removal.
This includes system sections, structured tool arguments and results, and every occurrence of a tool declaration, including inline `tools`, Pi `toolsAdded`, and Anthropic `tool_addition` blocks.
Unknown message fields count toward the budget.
Wrapped and Pi Messages payloads exclude the [explicit list of Pi message metadata fields](../.pi/extensions/fm-primary-turnend-guard.ts), such as local details, usage, timestamps, routing bookkeeping, and diagnostics.
Output-only metadata, response schemas, JSON wire serialization, adapter or SDK key renaming after the hook (such as Mistral mapping `toolCallId` to `tool_call_id`), and provider-side chat templates are outside the measurement.
The refresh uses the same byte measure.
After accounting for the base and the separate reserve, Pi sends a full refresh, a truncated refresh, or the pointer according to the remaining space, with no fixed slack.
Pi suppresses delivery and warns the operator when mandatory content cannot fit.
The extension suppresses refreshes when the routed model window cannot be established.
On Pi versions without a settings API, the extension uses the larger of the saved reserve and Pi's default.
The extension sizes each delivered refresh against a UTF-8 byte count, a valid upper bound on its token count since every token encodes at least one byte.
Pi rebuilds the request messages from session entries each time.
The saved refresh entry stays outside that transcript, so the budget does not subtract prior deliveries from provider usage.
Netting one back out would need a lower bound on that delivery's token count, and no fixed bytes-per-token divisor is safe across tokenizers, since a single token can encode arbitrarily many bytes.

This bound is a deliberate conservative over-reservation, not an authoritative measurement, because Pi does not expose the measurement it would need.
Verified against Pi 0.84.3 and again against Pi 1.4.0: there is no per-entry or per-content token count in the extension surface, the session format, or the documented API.
The exported `estimateTokens` is a `chars / 4` heuristic rather than a tokenizer, and `ctx.getContextUsage()` is itself partly estimated, using the last assistant usage plus that same heuristic for trailing messages.
Authoritative token figures exist only as per-request provider `Usage` totals, which cannot be attributed to one injected entry.
Because base context is counted in bytes while the model's limit is counted in tokens, the reservation typically overshoots real token usage by several times, so the refresh is smaller than strictly necessary and can shrink as a session fills.
That trade is accepted deliberately: over-reserving is safe, and under-reserving would put the session back over the model limit.

Because that shrinkage is the accepted cost, it is never silent: every truncation or suppression of the refresh reports what was withheld and why, naming the delivered and available byte counts, the reserved base context, and where the omitted instructions remain readable.
Reports go to the Pi UI when available and to stderr otherwise.
The report is keyed on those measured figures rather than on the kind of degradation, so a budget that keeps shrinking keeps reporting instead of falling silent after the first notice.
If the digest does not fit, the retained prefix ends with model-readable omission accounting and directs the model to the current `AGENTS.md` plus the named durable sources instead of silently dropping current instructions.
Tree navigation, reload, resume, and fork restore only an explicit valid non-context refresh entry after the branch's latest compaction, without making the digest summarizable user content.
If no such entry exists, they inject no compaction refresh rather than synthesizing a fallback that could bypass an intentional stand-down.

### OpenCode

OpenCode is a nudge-tier harness.
The `.opencode/plugins/fm-primary-sessionstart-nudge.js` plugin does three things:

- It listens for `session.created`.
- It runs once per session id.
- It calls `ctx.session.prompt` only when the wrapper prints a nudge.

Interactive TUI delivery is supported.
Headless `opencode run` is intentionally fail-open, because the process can exit before the queued turn.
That early exit is also why OpenCode cannot use the run tier.

The OpenCode nudge runs only on `session.created`.
The watcher-arm and turn-end plugins run later, on the terminal `session.execution.succeeded`, `session.execution.failed`, and `session.execution.interrupted` events in OpenCode 2, or `session.idle` in OpenCode 1.
The guard lets the watcher coordinator act first, so the plugins do not race for one lifecycle event.

### Grok

Grok is a nudge-tier harness.
`.grok/hooks/fm-primary-sessionstart-nudge.json` registers a project `SessionStart` hook and invokes the wrapper through inline-defaulted `${GROK_WORKSPACE_ROOT:-}`.
The project hook runs when the checkout is trusted.
Grok currently discards hook stdout from model context.
So this path is intentionally fail-open and cannot use the run tier.

Grok's guaranteed-loading alternative is a global token-guarded hook like the pattern used by `bin/fm-spawn.sh`.
That alternative expands trust and writes outside this repository.
So Firstmate never installs it or grants folder trust automatically.

### Cursor

Cursor is a run-tier harness for session open.
`.cursor/hooks.json` registers `sessionStart`, anchored through `$CURSOR_PROJECT_DIR` with a 180s timeout, invoking `bin/fm-sessionstart-cursor.sh`.
Cursor's payload has no `source` field, so the registration supplies `--source` itself.
The adapter returns the digest as `additional_context`.
Project hooks load only when the workspace is launched with `--trust`.

Cursor's `sessionStart` fires at every session open with no source distinction, including a resumed session.
So a resume re-runs the full digest.
That is redundant and idempotent rather than a lost helm.

### omp

omp is a run-tier harness.
The tracked transport is `.omp/extensions/fm-primary-turnend-guard.ts`, which is auto-discovered from the home with no trust gate.
The extension starts the wrapper at `session_start`.
It has `before_agent_start` await the wrapper and return one persistent context message before the first provider call, exactly as Pi's does.
`session_compact` is the compaction equivalent.

omp's `session_start` carries no reason field (verified 18.1.11).
So the source is derived following the Cursor precedent:

| omp session start | Source |
| --- | --- |
| The first start of the process | `startup` |
| The first start of the process, when the launch line carried `--continue`/`-c` or `--resume`/`-r` | `resume` |
| A later in-process start (`/new`, `/resume`, `/fork`) | `clear` |

A later in-process `clear` re-emits only when this lock owner completed a full startup.
`before_agent_start` message delivery was verified to reach model context on 18.1.11.

### Antigravity (agy)

Antigravity CLI is a run-tier harness.
`.agents/hooks.json` registers `SessionStart`, anchored to the project root with a 30s timeout, invoking `bin/fm-sessionstart-agy.sh`.
The wrapper drains stdin for the payload's `source` and delegates to `bin/fm-sessionstart-run.sh`, which owns primary or persistent secondmate home scope, source routing, and the digest.
In linked crewmate worktrees or foreign checkouts, `bin/fm-sessionstart-run.sh` stands down silently and the wrapper emits `{}`.
In primary or secondmate homes, the wrapper emits the captured digest as `{injectSteps:[{systemMessage:{systemMessage:$digest}}]}` on stdout with exit 0.
Native stdout context injection gates the ordered digest into model context before the first agent turn.

### Cursor compaction

Cursor compaction is uncovered and has no tracked transport.
Cursor's `preCompact` response can return only `user_message` and is absent from Cursor's `additional_context` step set.
So it cannot inject a re-emit digest.
Delivering one needs its own design and is deliberately deferred to a follow-up.
A Cursor primary does not re-emit its digest after a compaction.

Cursor's compaction surface is uncovered in the same sense as compaction in [Codex's interactive TUI](#codex-interactive-tui).
Firstmate registers nothing for `preCompact`.
So a compacted Cursor session keeps whatever context survived rather than receiving a fresh digest.

## Regression coverage

### Wrapper and Pi extension suite

`tests/fm-sessionstart-nudge.test.sh` is a portable suite.
It proves the nudge wrapper's silence for these cases:

- Both gate signals.
- An unmarked linked worktree.
- A missing state directory.
- An already-owned lock.

It also proves the nudge wrapper's exact U+2063 `FIRSTMATE_OP:`-prefixed, `session-start`-typed one-line output.

It separately proves the run wrapper's silence for the gate environment and an unmarked linked worktree, including the internal Pi prerequisite's explicit silent stand-down.
It proves the run wrapper creates a missing state directory on a fresh primary and delivers the full digest, while an unmarked linked worktree gets none.
It proves a fresh primary whose state directory cannot be created reports that on one stderr line and stands down without a digest.

It proves the run wrapper's source routing end to end against a real `fm-session-start.sh`, including:

- Completion-gated `--reemit` selection.
- Resume delegation.
- Pi CLI continuation classification.
- An unrecognized source falling through to the full digest.
- Bounded loud delivery of an oversized Pi digest.

Through the extension's public event surface, the same portable suite proves:

- Provider exclusion until settlement.
- Exactly-one execution and context delivery.
- Interruption.
- Process-tree retirement.
- Two rapid replacements.
- Stale completion.
- Eligible empty output.
- Spawn error.
- Wrapper timeout output.
- Truncation.
- Ineligible stand-down.
- Compaction cancellation.

### Runtime bound test

`tests/fm-session-start.test.sh` proves the runtime bound through the forced pure-Bash fallback.
It uses a TERM-resistant digest that exceeds its budget and proves that the digest:

- Is force-killed with its grandchild.
- Still emits its completed stages.
- Names the incomplete stage and every stage it never reached.
- Leaves no completion proof.
- Exits 0.

### Native startup and Ahoy tests

`tests/fm-pi-primary-live-e2e.test.sh` and `tests/fm-opencode-primary-live-e2e.test.sh` exercise native startup paths with first-message and later-message Ahoy regressions.

### Cursor tests

`tests/fm-cursor-primary.test.sh` proves the Cursor adapter over real processes:

- `sessionStart` emits the whole digest as `additional_context` with a caller-supplied `--source`.
- It stays silent in a child worktree.
- It lets the run wrapper stand down on the Cursor-delivered duplicate.
- It keeps `preCompact` unregistered, so the deferred surface cannot be reintroduced unnoticed.

`FM_CURSOR_PRIMARY_LIVE_E2E=1 tests/fm-cursor-primary-live-e2e.test.sh` proves the injected digest actually reaches model context in a real cursor-agent session.

### Live run-tier guards

`tests/fm-sessionstart-hook-live-e2e.test.sh` is the opt-in live guard for the Claude, Codex exec, and Pi run-tier adapters.
It confirms each installed adapter in that suite invokes the run wrapper and delivers its output into context.
It verifies context-preserving reopen sources for those adapters, and context-reset delivery wherever their tracked TUI surface is reachable.

Its separate `FM_PI_SESSIONSTART_RACE_LIVE_E2E=1` mode uses real Pi with an offline deterministic provider and a barrier-controlled `/new` digest.
That mode proves both an immediate prompt and a completed-before-prompt control make their first provider call with exactly one native startup context and no manual execution.

Cursor uses the separate primary live guard named in [Cursor tests](#cursor-tests) because its source-free `sessionStart` and stop-hook park are validated together.

`tests/fm-sessionstart-instruction-refresh-live-e2e.test.sh` is the separate opt-in authenticated real-Pi guard for a post-start AGENTS.md update followed by compaction.

`tests/fm-pi-compaction-context.test.sh` is the credential-free real-Pi/local-provider guard for near-limit automatic and manual compaction, bounded large-digest delivery, hard-limit controls, current-instruction refresh, and independence from guard or watcher activity.

### Guard, monitoring, and away-mode tests

`tests/fm-turnend-guard.test.sh`, `tests/fm-pi-watch-extension.test.sh`, and `tests/fm-daemon.test.sh` cover marked guard, monitoring, and away-mode delivery.

### Transport evidence

[`verification/supervision.md`](verification/supervision.md#native-session-start-delivery) records the active version-scoped transport evidence.
