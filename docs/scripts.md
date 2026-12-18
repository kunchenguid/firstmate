# The bin/ toolbelt

The first mate drives these; interactive entrypoints work by hand too, while `*-lib.sh` files are sourced helpers.
Each row is one purpose clause only: the script's own header comment is the authoritative description of its behavior, flags, and contracts, so read the header before first use.
If you have changed away from the firstmate home in an interactive shell, invoke these scripts by absolute path through the repo's `bin/` directory; the scripts self-locate internally after they start.
The shared no-mistakes gate lifecycle boundary is summarized in [architecture.md](architecture.md#no-mistakes-gate-authority-boundary), while `docs/sessionstart-nudge.md` covers the silent session-open hook use; `fm-gate-refuse-lib.sh`'s header owns its exact contract.

| Script                   | Purpose                                                                              |
| ------------------------ | ------------------------------------------------------------------------------------ |
| `fm-session-start.sh`    | Compose lock, bootstrap, and wake drain into the single ordered session-start digest |
| `fm-sessionstart-nudge.sh` | Print the native session-start hook nudge when the primary has not already run the digest |
| `fm-sessionstart-run.sh` | Route a native session-open hook to the full digest, a context re-emit, or the nudge |
| `fm-operational-input.sh` | Construct and parse the canonical cross-language operational-input protocol |
| `fm-bootstrap.sh`        | Detect toolchain and fleet problems, run the locked session-start sweeps, and install approved tools |
| `fm-startup-network.sh`  | Run session start's network checks and inactive-outcome scan off its blocking path, retaining reports and durable findings |
| `fm-unpushed-reconcile.sh` | Flag unpublished task branches with ledger, PR and blocker evidence during deferred startup recovery, skipping heads proven landed |
| `fm-fleet-sync.sh`       | Refresh project clones with safe fast-forwards, self-heals, `STUCK:` reports, branch pruning, and bounded recovery from an orphaned `.git/packed-refs.lock` |
| `fm-fleet-snapshot.sh`   | Print structured fleet snapshot JSON and refresh only its parent-side remote-ledger cache (schema `fm-fleet-snapshot.v1`) |
| [`fm-goal-digest.sh`](../bin/fm-goal-digest.sh) | Collect recurring read-only goal digests from configured pull requests, status sources and review records ([setup](configuration.md#goal-digest-configgoal-digest)) |
| `fm-heartbeat.sh`        | Atomically publish the bounded self-watching ledger `state/heartbeat.json` (schema `fm-heartbeat.v1`); unread fields report unknown, including weekly model allowance when quota-axi cannot be read |
| [`fm-delegated.sh`](../bin/fm-delegated.sh) | Manage the [delegated-agent progress contract](watchdog.md#delegated-agent-progress-contract) |
| `fm-delegated-lib.sh`    | Pure helpers for delegated artifact verification and state derivation |
| `fm-health-verdict.sh`   | Print one read-only health verdict for a home (`ok`, `stale`, `dead`, `unconfirmed` or `unknown`) from the heartbeat ledger, the captain record's lock verdict and the watcher beat, and with `--write` record it in `state/health-verdict`. The watchdog is the periodic `--write` caller when `config/watchdog` `health-verdict=on`. The mid-turn exemption uses the caller's own supervision model, so a caller on a different harness than the home's primary must set `FM_SUPERVISION_MODEL` |
| `fm-health-lib.sh`       | Shared health predicates, starting with the open-work test that the heartbeat floor and the health verdict both read |
| `fm-ready-pr-discovery.sh` | List read-only the no-mistakes runs parked with a PR ready or at a gate in every registered repo, owned or orphan |
| `fm-context-burn.sh`     | Record each turn's external until-auto-compact percent, from the pane footer or else the transcript formula, and name a long report by path and sha256 |
| `fm-context-footer-lib.sh` | Parse the external auto-compact footer percent shared by the heartbeat ledger, the context-burn recorder and the shared context reading |
| `fm-context-reading-lib.sh` | Read a Claude session's context from outside it: the footer, the derived token percentage from the published auto-compact point, the owning reading, and their disagreement |
| `fm-captain-inbox-lib.sh` | Compute the unread captain inbox note age shared by the heartbeat ledger and `fm-inbox.sh ready` |
| `fm-home-summary-refresh.sh` | Atomically publish this home's structured summary ledger                         |
| `fm-fleet-ledger.sh`     | Append the opt-in fleet activity ledger's records ([contract](fleet-ledger.md))      |
| `fm-producer-identity-lib.sh` | Name who produced a supervision record: the machine, the home, and the actor and session ([contract](supervision-events.md)) |
| `fm-task-snapshot.sh`    | Print one read-only JSON snapshot of a task's binding, ownership, queue, state, waits, and capabilities ([contract](supervision-events.md)) |
| `fm-unblock.sh`          | Decide, in dry run only, which stalled steering message or ready backlog item one owner may resume or dispatch ([contract](supervision-events.md)) |
| `fm-fleet-view.sh`       | Render the fleet snapshot, plus discovered ready PRs, as a human Markdown view       |
| `fm-fleet-learnings.sh`  | Print the labeled tracked fleet learnings section for AFK preflight                   |
| `fm-bearings-snapshot.sh` | Project the bounded remote-ledger fleet snapshot to compact TOON; `--include-prs` adds live GitHub enrichment |
| `fm-bearings-board.sh`   | Build and arm the stable interactive `/bearings lavish` fleet board                  |
| `fm-secondmate-reconcile.sh` | Queue Bearings reconcile requests for later supervision delivery and ask each mismatched home through its durable inbox with a per-home cooldown |
| `fm-update.sh`           | Guarded self-update of firstmate and local or remote secondmate homes, reconciling redundant divergence and classifying every live mate left on the target commit for restart or fallback nudge |
| `fm-secondmate-restart.sh` | Persist open conversational work, then restart eligible second mates or report the fallback outcome |
| `fm-secondmate-restart-lib.sh` | Shared second-mate restart capability and persistence-request contract |
| `fm-on.sh`               | Execute one tracked Firstmate command in a configured remote secondmate home, using its job worker except for the doctor bootstrap. A read-only probe sets FM_BLIP_READ=1 and retries a pre-session SSH blip for up to 15 seconds. Any other call runs once. |
| `fm-blip-retry-lib.sh`   | Retry one read-only Orca CLI or SSH probe across a transient blip, with capped exponential backoff for up to 5 minutes (15 seconds for a supervision probe), before the failure is reported. A mutation is not retried. |
| `fm-remote-job-lib.sh`   | Shared bounded remote job queue, worker readiness, LaunchAgent contract, and filesystem-composed PATH |
| `fm-remote-job-worker.sh` | Long-lived remote queue worker for tracked `fm-*.sh` commands in the account runtime |
| `fm-remote-job-reap-orphans.sh` | Stop remote job workers left running by a pruned code root, never one whose checkout still exists |
| `fm-remote-doctor.sh`    | Check, and with `--fix` repair, one remote account's second-mate readiness (remote job worker, Herdr, Aqua launch agents, PATH, and required tools) |
| [`fm-backlog-handoff.sh`](../bin/fm-backlog-handoff.sh) | Move queued backlog items into a secondmate home; its header owns route-specific wake outcomes and retries |
| `fm-backlog-receive.sh`  | Idempotently ingest one confined remote handoff outbox through tasks-axi             |
| [`fm-bug-bot-handoff.py`](../bin/fm-bug-bot-handoff.py) | Validate disabled bug-bot outbox records against a private config, prepare a sanitized brief, acknowledge dispatch or refusal, and steer claimed follow-ups; its header owns the operator contract |
| `fm-captain-hold.sh`     | Hold tasks for the captain, record the captain's answers, gate investigation completion, and report record divergence between the status log and the backlog |
| [`fm-park.sh`](../bin/fm-park.sh) | Record a firstmate-written declared wait for a worker that cannot declare its own; its header and help own usage and limits |
| `fm-brief.sh`            | Scaffold ship (explicit `--mode`, plus the project's registered `--forge` and `--pr`), scout, secondmate-charter, and Herdr-lab briefs, with Captain's intent and Firstmate spec subsections on ship/scout |
| [`fm-dod-lib.sh`](../bin/fm-dod-lib.sh) | Own ship/scout worker role scope, ship definitions of done, the named-head reachability gate on ship `done:` acceptance, and the no-mistakes `--intent` contract |
| `fm-brief-heading-lib.sh` | Single owner of reading a brief's sections, shared by the `--intent` contract, spawn and promotion validation, and `fm-dispatch-resolve.sh` |
| `fm-herdr-lab.sh`        | Provision and guardedly operate an isolated, never-default Herdr lab session         |
| `fm-herdr-lab-viewer.py` | The pty engine behind `fm-herdr-lab.sh viewer`: one real foreground Herdr client on a non-zero window grid |
| `fm-lab-home.sh`         | Mint disposable lab homes, manage their isolated tmux socket directories, and run tmux against only their private server |
| `fm-live-lab.sh`         | Build and operate a disposable live supervision lab; see its header for usage and readiness contract |
| `fm-install-herdr.sh`    | Install CI's exact-version Herdr pin with official asset URL, SHA-256, and protocol checks |
| `fm-install-treehouse.sh`| Install CI's exact-version Treehouse pin for real-Herdr E2E that needs spawn worktrees |
| `fm-herdr-ci-cleanup.sh` | Snapshot and tear down only job-owned `fm-lab-*` sessions in the Herdr CI lane       |
| `fm-rex-marks.sh`        | Opt-in: turn each Rex task's latest status into one badge and notification on its pane, plus validation progress and an optional tint (`plan`, `sync`, `clear`); the watcher runs `sync` each poll while the option or a cached record exists, and cleanup runs `clear` |
| `fm-test-run.sh`         | Behavior-test runner: selection, portable lanes, bounded concurrency, budgets, coverage guard, timing/JSON; refuses to execute in the repository primary checkout when `FM_TASK_ID` marks a task worker |
| [`fm-test-queue.sh`](../bin/fm-test-queue.sh) | Machine-wide FIFO admission for heavy test runs, with opt-in SSH offload above a load threshold through the sourced `fm-test-queue-remote.sh`, an append-only record of each run's admission, returned status, and load readings, and open long-run alarms whose contract the script header owns |
| [`fm-gate-fixture-lib.sh`](../bin/fm-gate-fixture-lib.sh) | Sourced gate-shard helper for memory admission and shard-owned Docker fixture cleanup |
| `fm-test-isolation-proof.sh` | Concurrent isolation harness and portable candidate set owner |
| `fm-ensure-agents-md.sh` | Manually initialize project agent-memory files (see the helper's header and help) |
| `fm-capacity.sh`         | Report of open lanes against the optional `config/lane-capacity` target and host headroom for queued-work dispatch; `--publish` writes this home's `state/lane-capacity.json`; `--admit` is the full advisory verdict; `--spawn-gate` supplies the capacity verdict to [`fm-spawn.sh`](../bin/fm-spawn.sh), which owns admission and its priority exception |
| [`fm-memory-gate.sh`](../bin/fm-memory-gate.sh) | Shared memory start check for gate shards and opt-in spawn admission |
| `fm-load-relief.sh`      | Automatic host-load relief: after a sustained load at or over the ceiling, interrupt the lowest-priority live worker in place and steer it to resume when load falls |
| `fm-lane-preflight-lib.sh` | The lane preflight `fm-spawn.sh` runs for a project declared in `config/lane-preflight`: reserve the lane's copy, check its supervisor-issued agent-kit grant and declared repo and tool access, and hold the backlog item naming what is missing |
| `fm-disk-alarm.sh`       | Read free space on `/System/Volumes/Data` (off macOS, `FM_HOME` or `HOME` when that volume is missing) and gate a fresh crewmate launch or a new lane |
| `fm-host-reclaim.sh`     | Report what Treehouse pools, no-mistakes validation copies and Docker hold on this host; `apply` keeps two idle Treehouse copies per pool and hands the rest to Treehouse's own safe removal, then prunes Docker's stopped containers and build cache, never volumes or images |
| `fm-disk-retry.sh`       | Record a launch the disk alarm refused, dispatch it again by itself when the alarm admits a launch again, and notify once with the result |
| [`fm-agent-chrome.sh`](../bin/fm-agent-chrome.sh) | Start an isolated agent Chrome, reset its profile, or print the optional daily reset LaunchAgent; its header owns usage and safety limits |
| `fm-terminal-reap.sh`   | List Orca terminals and headless browsers this home left orphaned, closing with `--apply` only re-proven idle shells in this home's own roots whose title words (path and branch parts dropped) name a firstmate main or handoff session, also closing an external lane registered with this home through `fm-lane-register.sh`, when Orca roots its pane in the lane's repository or worktree, once that pane has exited or holds only an idle shell, and stopping browsers only with `--apply --browsers` when the script header's owner-gone rule matches and `lsof` proves no outside peer has an in-flight connection on the browser's Unix or local TCP sockets (failing closed when the socket read fails; CLI clients that connect per command or use pipes hold no socket between commands; an automation browser must also be at least `--browser-min-age` old, default one hour, and its parent must have exited), never a terminal in a task worktree (recorded or not), a session-lock holder, the protected `term_f25f1bc6`, a live helper whose whole title matches `sup-writer-*`, a live agent, or the captain's own tabs; `--schedule-plist` prints an hourly terminals-only LaunchAgent |
| [`fm-mcp-reap.sh`](../bin/fm-mcp-reap.sh) | Stop orphaned node and uv MCP servers after the script's identity and age checks |
| `fm-lane-register.sh`    | Register one lane an external launcher started outside Firstmate (id, repository, terminal handle, and a worktree no other lane names), so `fm-terminal-reap.sh` and `fm-worktree-cleanup.sh` judge it like any other lane |
| `fm-guard.sh`            | Warn on primary-checkout tangles, main-session pending wakes, and unhealthy supervision |
| `fm-primary-scope-lib.sh` | Shared marker-or-plain-checkout primary-home predicate for tracked hooks             |
| `fm-session-lock-lib.sh` | Shared session-lock ownership and owner-lifetime boundary; its header owns ancestry and trusted-session rules, including Codex daemon sessions and Windows/Git Bash published harness pids, behind `fm-lock.sh` and `fm-inbox.sh ready` |
| `fm-claude-stop-autoarm.sh` | Claude Stop `asyncRewake` hook owning tokenless watcher continuity with single-flight exit-2 rewake (docs/watcher-continuity.md) |
| `fm-turnend-guard.sh`    | Shared primary turn-end guard predicate so no turn ends blind (docs/turnend-guard.md) |
| `fm-turnend-guard-grok.sh` | Grok Stop-hook adapter for the primary turn-end guard                              |
| `fm-kimi-turnend-hook.sh` | Surgically install or remove Kimi's guarded global crew turn-end hook                |
| `fm-arm-pretool-check.sh` | Stable PreToolUse transport for the watcher-arm command policy (docs/arm-pretool-check.md) |
| `fm-arm-command-policy.mjs` | Semantic owner of the watcher-arm PreToolUse policy (docs/arm-pretool-check.md)   |
| `fm-subagent-pretool-check.sh` | Primary-home delegation-shape PreToolUse guard (docs/subagent-guard.md) |
| `fm-kill-pretool-check.sh` | PreToolUse guard that refuses `pkill -f` and an option after a pkill or killall pattern; the script header owns the contract |
| `fm-supervision-instructions.sh` | Render the session-start primary-harness supervision block or the one-line repair instruction |
| `fm-home-seed.sh`        | Transactionally provision a local secondmate home and maintain `data/secondmates.md` |
| `fm-remote-home-seed.sh` | Register and provision a whole secondmate home on an SSH-reachable host              |
| `fm-remote-readiness-lib.sh` | Shared remote second-mate readiness gate: check and, when needed, repair then re-check through `fm-remote-doctor.sh` |
| [`fm-project-origin-lib.sh`](../bin/fm-project-origin-lib.sh) | Accepted origin-form owner shared by both remote provisioning boundaries |
| `fm-spawn.sh`            | Spawn crewmates, scouts, `id=repo` batches, and secondmates on the resolved harness and runtime backend |
| `fm-agent-pgrp.sh`       | Run a templated worker agent in its own process group that owns the pane terminal, so a stray group signal from the launching shell's side cannot reach it |
| `fm-codex-launch.sh`     | Launch Codex with the pane's endpoint, inbox, and agent-kit lifecycle variables forced into its tool shells |
| [`fm-approval-failover.sh`](../bin/fm-approval-failover.sh) | Save a captain-approved managed-approval fallback and recover a worker after observed defeated bypass |
| `fm-git-strip-ai-trailers.sh` | Strip known AI commit trailers at commit-msg time and install that hook, plus any forge=external push guard, for a fleet launch |
| `fm-git-push-guard.sh`  | Refuse a forge=external task's pushes to the shared origin and of task-prefixed branches, and write its per-task guard record ([design](external-review-forge.md)) |
| `fm-backend.sh`          | Runtime-backend selection, meta helpers, selector resolution, and operation dispatch |
| `fm-backend-hometag-lib.sh` | Shared per-installation home-tag derivation for zellij tab, cmux workspace, and tern session titles |
| `fm-composer-lib.sh`     | Single fleet-wide owner of composer shapes, capability-aware screen classification, and verdicts |
| `fm-agent-process-lib.sh` | Backend-neutral harness-process name classifier shared by recovery-grade adapters |
| `backends/tmux.sh`       | Verified tmux session-provider adapter                                               |
| `backends/herdr.sh`      | Herdr session-provider adapter with its own required CI lane                         |
| `backends/zellij.sh`     | Experimental zellij session-provider adapter                                         |
| `backends/orca.sh`       | Experimental Orca backend adapter owning both worktree and terminal                  |
| `fm-orca-cli-cache.sh`   | Share read-only Orca CLI results across supervision sweeps for a few seconds         |
| `backends/cmux.sh`       | Experimental cmux session-provider adapter                                           |
| `backends/paseo.sh`      | Experimental Paseo session-provider adapter                                          |
| `backends/rex.sh`        | Experimental Rex session-provider adapter                                            |
| `backends/t3code.sh`     | Experimental T3 Code adapter driving the agent session through `fm-t3-mcp.mjs`       |
| `backends/tern.sh`       | Experimental tern session-provider adapter                                           |
| `fm-config-push.sh`      | Push declared inherited local material to live local or remote secondmates and send the placement-specific config reread when changed |
| `fm-project-mode.sh`     | Resolve a project's registered delivery posture, forge binding, PR-text binding, or ship-branch prefix from `data/projects.md` for fleet sync, home seeding, and the forge and PR-text agreements a ship spawn or scout promotion applies |
| `fm-forge-detect.sh`     | Propose a clone's forge binding from its origin remote for project-add intake, never recording it |
| [`fm-merge-local.sh`](../bin/fm-merge-local.sh) | Fast-forward a `local-only` project's local default branch to the approved recorded commit |
| `fm-review-diff.sh`      | Review a crewmate branch or resolved PR head against the authoritative base, or with `--since` only the change after an already reviewed head |
| `fm-task-inbox-lib.sh`   | Single owner of durable steering-inbox records, acknowledgement, doorbells, and the delivery-attempt ladder |
| `fm-pending-reply-lib.sh` | Parent-owned secondmate pending-reply expectations, recovery, and keyed escalation lifecycle |
| `fm-secondmate-report.sh` | Optional helper that resolves the parent channel itself and appends a correlated status or document-pointer report |
| `fm-extension.mjs`       | Bind, inspect, verify, and strictly invoke trusted external process-event adapter packages |
| `fm-extension-launch-barrier.mjs` | Publish one exact static core-owned invocation group before package code runs |
| `fm-t3-mcp.mjs`          | T3 Code `/mcp` client: captain-run sign-in, capability gate, and the thread verbs the t3code adapter calls (docs/t3code-backend.md) |
| `fm-t3-answer.sh`        | Read or answer a recorded T3 worker's pending questions                              |
| `fm-t3code-codex-env.sh` | Manage the T3 environment overlay on tracked Codex project configuration              |
| `fm-extension.sh`        | Expose extension binding commands through the tracked shell and remote-home command boundary |
| `fm-procevent.sh`        | Register, supervise, capture, classify, acknowledge, and safely retire built-in or explicitly bound process-event sources |
| `fm-procevent-remote-reply.sh` | Relay the remote-secondmate status stream through non-destructive process-event deltas |
| `fm-procevent-quota.sh`  | Wake Firstmate when tracked quota drops below a threshold, is exhausted, or cannot be polled |
| `fm-procevent-factory.sh` | Optional Mastra Factory (`@mastra/factory`) adapter: wake Firstmate once per new automation-failed item, and preflight whether a project's run sessions would get a usable model |
| `fm-procevent-when.sh`   | Fire a trust-bound deterministic action at most once when its registered condition holds, then wake with the outcome |
| `fm-board.sh`            | Direct Vercel Board adapter: preflight, channels, read, wait, and attributed post/reply/edit/label over a stub-able board CLI |
| `fm-dispatch-record.sh`  | One shared-board thread per worker spawn or captain-order send, with idempotent resend, worker-relaunch supersede, stale completion, and an hourly stuck check |
| `fm-board-lib.sh`        | Shared config/board validation, board CLI resolution, and safe invocation helpers for the board adapters |
| `fm-orca-board.sh`       | Read-only preview of Orca items as proposed Board threads under a required disclosure policy; writes nothing |
| `fm-procevent-board.sh`  | Optional Vercel Board process-event adapter: capture matching events on a watched channel or thread ([setup](configuration.md#process-to-event-sources-stateprocevent)) |
| `fm-gate-refuse-lib.sh`  | Shared gate-context lifecycle boundary for real and lab homes                      |
| `fm-watch-arm.sh`        | Verified home-scoped watcher arm wrapper with loud cycle endings and bounded lifecycle ledger |
| `fm-watch-checkpoint.sh` | Run one bounded foreground watcher checkpoint for Codex-style supervision            |
| `fm-watch.sh`            | Singleton-safe watcher: absorb benign wakes, detect stalled local-secondmate wake queues, and exit on actionable ones (a local Codex secondmate hold watcher rings its inbox instead) |
| `fm-inactive-reconcile.sh` | Reconcile long-inactive direct crewmate terminal outcomes without forge access |
| `fm-afk-contract.sh`     | Own the away-or-quiet record's posture, schema, entry, read-back, archive, and cross-subsystem authority lock |
| `fm-afk-start.sh`        | Run the common sourceable away-mode daemon entry in the foreground                      |
| `fm-afk-preflight.sh`    | Print the AFK preflight section, with tracked fleet learnings, during away/quiet entry |
| `fm-afk-launch.sh`       | Own away/quiet entry (same-turn record write, then read-back and AFK preflight), exit, rollback, and any backend terminal lifecycle |
| `fm-afk-return.sh`       | Own receipted quiet exit and deterministic away return shutdown, brief, catch-up evidence, and blocker gate |
| `fm-afk-preallow.sh`     | Own the away-mode pre-allow list: derive candidate Bash entries from recorded permission dialogs, write the owner's review page, record the approval bound to that exact list, and print approved entries |
| `fm-supervisor-target-lib.sh` | Resolve the shared supervisor target and backend for the daemon and launcher       |
| `fm-supervise-daemon.sh` | Presence-gated away-mode sub-supervisor: self-handle routine wakes, guard injection by the detected primary harness, escalate batched digests, alert on failed delivery |
| `fm-agent-kit-pin.sh`    | Prove the vendored Cursor agent-kit bin files match the sha256 pin and proof-gate version floor (`0.1.155+`) in `.cursor/agent-kit.md`, and optionally fail on divergence from a configured proof-gate `ak-gate.mjs` |
| `fm-crew-state.sh`       | Print one deterministic current-state line for a crew                                |
| `fm-nm-run-lib.sh`       | Single owner of shared no-mistakes run-attribution primitives and rules             |
| `fm-nm-snapshot.py`      | Read-only SQLite status snapshot helper invoked by `fm-nm-run-lib.sh` and `fm-ready-pr-discovery.sh` |
| `fm-cpu-helper.py`       | Local Python batch helper for git refs, backlog parsing, snapshot assembly, and atomic heartbeat ledger publication invoked by `fm-fleet-snapshot.sh` and `fm-heartbeat.sh` |
| `fm-pipeline-spend.sh`   | Attribute a task's no-mistakes pipeline spend to the task and keep it in the private spend ledger |
| `fm-tangle-lib.sh`       | Shared default-branch resolution and primary-checkout tangle classification          |
| `fm-timeout-lib.sh`      | Single owner of hard-bounded command execution and its fallback watchdog |
| `fm-timing-lib.sh`       | Single owner of the deferred network stage's per-step elapsed-time records, inert unless a run asks for them |
| `fm-supervision-lib.sh`  | Shared in-flight-work-without-fresh-watcher-beacon predicate                         |
| `fm-ff-lib.sh`           | Shared guarded fast-forward/reconcile helper for origin pulls and secondmate syncs, with durable divergence markers |
| `fm-lock-lib.sh`         | Shared "is this git lock provably abandoned?" proof used by teardown and fleet-sync   |
| `fm-config-inherit-lib.sh` | Shared primary-to-secondmate inherited local-material propagation and config-reread delivery |
| `fm-tasks-axi.sh`        | Run `tasks-axi` against this home's backlog from any working directory               |
| `fm-tasks-axi-lib.sh`    | Shared backlog-backend selector and `tasks-axi` compatibility probe                  |
| `fm-backlog-transition-lib.sh` | Pair task-record changes with their backlog transitions and replay interrupted closes |
| `fm-quota-axi-lib.sh`    | Shared `quota-axi` compatibility floor and quota snapshot schema validation           |
| `fm-quota-gate-lib.sh`   | Pre-dispatch quota check that refuses a merge-review seat or `ak council run` roster seat proven not set up or exhausted ([contract](configuration.md#merge-review-configmerge-review)) |
| `fm-quota-choose.sh`     | Choose the first candidate with known positive quota from an ordered harness:model list |
| `fm-quota-reroute.sh`    | Name a quota-reroute pick for a usage-limited worker and check Claude-specific tooling |
| `fm-quota-guard.sh`      | Check supervisor pools from one TOON snapshot with bounded history, or run the watchdog's account-aware night-window checks |
| `fm-quota-alloc.sh`      | Recommend-only quota setup lines per seat from one snapshot, silent when config/quota-alloc.json is absent |
| `fm-vendor-auth-probe.sh`| Run one hard-bounded, non-destructive authentication probe of a named vendor CLI and report the fact |
| `fm-wake-drain.sh`       | Present and acknowledge the current actor's claimed wake rows alongside status, outcome-backstop, decision, divergence, supervision-host outcome, recovery, and supervision checks |
| `fm-wake-grant.sh`       | Serialize Pi supervision-branch wake-row claim activation, publication, release, and deactivation |
| `fm-wake-lib.sh`         | Shared durable wake queue, recovery generations, portable locks, and watcher identity/health helpers |
| `fm-wake-ledger-lib.sh`  | Append-only wake ledger: one row for every wake-queue removal, naming the sequence numbers it took out |
| `fm-wake-ledger.sh`      | Count or list wake-ledger rows over a time window, so wakes still count after a drain removed their queue rows |
| `fm-clock-lib.sh`        | Shared fixed-clock seam (`fm_now`) for supervision ledgers and tests |
| `fm-soak-record.sh`      | Record a baseline or post-change soak run: harness inventory, load samples, and the window's transcripts, handoffs, watchdog and wake-ledger rows, without writing inside the soak home |
| `fm-incident-ledger-lib.sh` | Append-only incident ledger: one row per incident transition keyed by home, subject, signal and state, written under the ledger lock |
| `fm-incident-ledger.sh`  | Print the latest incident-ledger row of a key, or the ledger rows since an epoch |
| `fm-escalate.sh`         | The escalation gate: append incident transitions to the ledger, send one escalation, delta or closure record per rules, and enqueue one incident wake per transition |
| `fm-escalation-class-map.tsv` | The one table that gives each signal state its exception class, or routine |
| `fm-notify-lib.sh`       | Configurable active-alert channels and the bounded sender `wedge_alarm_notify`, shared by the supervise daemon and the escalation gate |
| `fm-stall-ledger-lib.sh` | Append-only stall ledger: one row per heartbeat sample, stall open, stall close, verified handoff, or human intervention, written under the ledger lock |
| `fm-stall-ledger.sh`     | Record stall-ledger rows from supervision state, and score a window PASS or FAIL |
| `fm-quiet-hours-lib.sh`  | Quiet-hours clock: whether a moment is inside the nightly or weekend quiet-hours window and when that window ends, in the config/escalation zone |
| `fm-quiet-hours.sh`      | Print the quiet-hours reading for an epoch or for now |
| `fm-path-lib.sh`         | Fork-free `dirname`/`basename` equivalents with no source-time side effects             |
| `fm-classify-lib.sh`     | Shared wake classification, durable keyed-decision folds and scans, unread status selection, home-owned status-append ranges, and bounded latest-event snapshots |
| `fm-send.sh`             | Steer a task via a durable inbox record plus doorbell, or send a supported key or typed harness invocation through the recorded backend |
| `fm-branch-prompt.sh`    | Emit the shared supervision branch's byte-stable system prompt ([pi-supervision-branch.md](pi-supervision-branch.md), [supervision-host.md](supervision-host.md)) |
| `fm-branch-outcome.sh`   | Own the supervision branch's append-only outcome store, cursors, bounded status-coverage indexes, and session-start replay |
| `fm-lease.sh`            | Claim, release, inspect, and sweep per-task supervision leases                       |
| `fm-lease-lib.sh`        | One owner of the supervision lease contract and the main-only role-partition guards  |
| `fm-control.sh`          | Agent lifecycle control plane: allowlisted `interrupt`, `exit`, and transactional `relaunch` verbs for an exact task id ([agent-control.md](agent-control.md)) |
| `fm-control-lib.sh`      | One executable owner of the control-plane verb allowlist, per-harness interrupt/exit mechanics, per-backend capability, and the endpoint-absence proof both `exit` and `relaunch` read |
| `fm-busy-lib.sh`         | Single owner of the semantic busy-state contract: verdicts, source attribution, and per-harness sources |
| `fm-busy-event.sh`       | The only writer of a task's semantic busy-state record and native-harness progress marker; arms an incarnation and applies lifecycle events |
| `fm-tmux-lib.sh`         | Shared tmux pane primitives for composer capture, verified submit, and the submit-time busy check |
| `fm-peek.sh`             | Print a bounded tail of a crewmate endpoint                                          |
| `fm-check-register.sh`   | Bind an intentional custom watcher check to its current bytes                       |
| `fm-check-unregister.sh` | Retire a custom watcher check and its trust binding by validated task id            |
| `fm-check-lib.sh`        | Validate custom-check registrations and prepare private execution snapshots          |
| `fm-tool-update-check.sh` | Report watched tooling with an update available, and updates installed but left inert by PATH order |
| `fm-startup-growth-check.sh` | Daily metadata-only growth check for startup memory and tracked startup/instruction surfaces |
| `fm-usage-warner.sh`     | Opt-in macOS threshold warner that notifies once when a configured Claude usage window crosses its percentage |
| `fm-watchdog.sh`         | Opt-in per-machine assistant outside every session that detects stalled firstmates and second mates and nudges, settles, or restarts them within hard boundaries ([behavior](watchdog.md)) |
| `fm-watchdog-lib.sh`     | Pure watchdog detectors for dialogs, timer loops, stall proof, guarded text, and the action ledger |
| `fm-permission-prompt.sh` | Classify a worker permission prompt as held, hard stop, trust relaunch, or a declinable tool approval for the watchdog ([behavior](watchdog.md#worker-permission-prompts)) |
| `fm-permission-route.sh` | Claude worker permission hook that refuses one proven prompt class, holds every other request for a person, and never grants one ([behavior](watchdog.md#the-workers-own-permission-hook)) |
| `fm-orca-watchdog.sh`    | Opt-in launchd watchdog outside Orca for scheduled supervision rounds; its header owns health, alerts, restarts, and snapshots |
| `fm-leash-fallback-needed.sh` | Precheck for a fallback supervision automation; its header owns the quota and failed-launch answer |
| `fm-captain-nudge.sh`    | No-AI host-local typer that sends one fixed prompt when a configured captain is idle with open work ([behavior](captain-nudge.md), [formats](captain-nudge-spec.md)) |
| `fm-captain-nudge-lib.sh` | Decision procedure, JSONL, `NUDGE v1` beacon line, and read-only open-work probes for the captain self-nudge |
| `fm-relay-guard.sh`      | Single owner of a host's network-daemon-bound relays: restart relays that predate a daemon restart, are missing, or keep failing their required probe, with backoff and a cap; renders its launchd or systemd unit ([example config](examples/relay-guard)) |
| `fm-host-health.sh`      | Read-only host probes (identity, directory service, GitHub auth/TLS, optional SSH, uptime/load) that append one `HOSTHEALTH v1` beacon line for an external watchdog; renders its LaunchAgent plist |
| `fm-host-ledger.sh`      | Append a per-minute host load ledger row (launch rate, load, swap, disk, live workers and RSS per agent CLI, account-wide quota-axi percent remaining and pace), summarize it with local worker-hours per CLI, render its 60-second LaunchAgent, run the disk-floor prune after each sample, and run the exec-cost microbench and process/file limits read |
| `fm-host-cleanup.sh`     | Report free disk and worktree sizes, delete only whole old allowlisted cache and old log entries, run that same guarded delete early when free space is under `FM_CLEANUP_FLOOR_GIB` (default 40), and render the 6-hour LaunchAgent that runs this periodic host disk hygiene with its log |
| `fm-host-audit.sh`       | Read-only host audit: report disk, growth, load, memory, processes, working copies, and stale owner claims, append a heartbeat, and wake or order on crossed levels |
| `fm-compact-point-lib.sh` | Compute a Claude session's percent left before auto-compact, shared by the handoff trigger and the context-burn recorder |
| `fm-warm-compact.sh` | Check or dry-run idle Claude warm-cache compaction; today no production caller runs it as lock owner; `--host engine` is check-only ([configuration](configuration.md#warm-cache-compaction-configwarm-compact)) |
| `fm-warm-compact-lib.sh` | Idle due/not-due/blocked decision and Claude `/compact` submit for warm-cache compaction |
| `fm-pstack-verify-hook.sh` | Inject four pstack verification principles; the script header owns the triggers and host emit schema |
| `fm-handoff-trigger.sh` | Claude hook that tells a primary session once per context cycle, when context left before auto-compact reaches the threshold, to capture its open work before auto-compaction or, at the drift cap, to hand off to a fresh session, and enforces the captain-order and successor restart gates when that session stops |
| `fm-handoff-launch.sh` | Launch a handing-off primary's successor in a fresh terminal on the home's Orca, tmux, or Herdr backend after checking the successor's quota; wait for its verified acknowledgement and lock transfer, and record the completed successor for the restart gate |
| `fm-supervisor-failover.sh` | Replace a primary or secondmate supervisor whose pool ran out with another signed-in Claude account, or a declared comparable model on another verified runtime, that still has quota headroom, and report the replacement and reason |
| `fm-supervisor-failover-lib.sh` | Successor quota preflight, supported failover runtimes, agy trust check, and the `SUPERVISOR v1` failover log shared by the handoff launcher and supervisor failover |
| `fm-handoff-relaunch.sh` | A second mate's planned-fresh-start relaunch request: publish it once on the parent channel as an open keyed blocker, answer the mate's restart gate from the local request record, and close it in the parent home when a relaunch completes |
| `fm-failover.sh` | Preflight configured provider runtimes and move a refused worker, second mate, or primary to an eligible successor ([configuration](configuration.md#provider-failover-configfailover-order)) |
| `fm-failover-lib.sh` | Shared provider failover order parsing and refusal records |
| `fm-stall-watch.sh` | Opt-in built-in stall check: read and redact a worker's or the captain's screen, judge it by rule first and by Jev only when ambiguous, and fail over, nudge, or notify ([configuration](configuration.md#stall-watch-configstall-watch)) |
| `fm-typesafe-lib.sh` | Shared TypeSafe base setting and validation and the bounded `/v1/systemone` POST used by `fm-dispatch-resolve.sh` and `fm-stall-watch.sh` |
| `fm-handoff-ack.sh` | Successor-side acknowledgement of a handoff document that requests the nonce-bound lock transfer; it never closes or signals the predecessor |
| `fm-handoff-close.sh` | The predecessor's self-exit: its own launcher runs it after a committed verified handoff to close its recorded tmux pane or Orca terminal, only when that terminal is proven to host the predecessor, and it records one event row naming the handoff, terminal, and result |
| [`fm-handoff-reconcile.sh`](../bin/fm-handoff-reconcile.sh) | End the terminal of a late successor that a timed-out handoff attempt left open after its acknowledgement was refused, only when a saved screen read shows the attempt's nonce and the recorded successor pid runs in that terminal's session with the start time and command recorded at its refusal; a dry run by default, run before every handoff launch and by the reset audit's watcher check |
| `fm-handoff-lib.sh` | Shared verified-handoff contract: pending claim, acknowledgement, completion record, and the `HANDOFF v1` watchdog event lines |
| `fm-captain-locate.sh` | Read-only: print the verified session-lock holder's pid, terminal handle, and tmux server socket as one `CAPTAIN v1` line for supervisor discovery |
| `fm-pr-lib.sh`           | Own canonical task and PR validation, the branch-to-PR lookup shared by teardown and the PR health monitor, plus private atomic PR-poll publication, merge-notification identity, and retirement |
| `fm-pr-resync.sh`        | Resync a task copy with a published pull-request head, keeping a clean strict-ahead commit and archiving stale local history without force-pushing |
| `fm-pr-behind.sh`        | Watcher sweep trigger: request one relaunch, which resyncs through `fm-pr-resync.sh`, for a live ship whose clean local branch fell behind its own still-open PR head, and report a dirty copy or an active run instead |
| `fm-pr-poll.sh`          | Provide the byte-static watcher program for validated pull-request, merge-request, and Gerrit-change poll sidecars |
| `fm-contributions.sh`    | Observe owned publications, retain exact-head judgments, measure required actors, and wake on maintainer or configured review-bot signals |
| `fm-pr-health.sh`        | Enroll and monitor this home's owned PRs; see [configuration.md](configuration.md#pr-health-monitor-configpr-health-monitor) for opt-in and notifications |
| `fm-pr-check.sh`         | Record validated task `pr=` and `pr_head=` values, then atomically arm a static merge poll; refuses GitHub drafts and persistent secondmate records (see [architecture.md](architecture.md)) |
| `fm-review-check.sh`    | Record a forge=external task's validated `review=` and `review_head=` without arming a merge watch ([design](external-review-forge.md)) |
| `fm-external-review-lib.sh` | Shared readers for the forge=external review tool adapter, ready-URL pattern, backup remote, and remote URLs |
| `fm-pr-merge.sh`         | Record PR metadata, merge a task's canonical full GitHub, GitLab, or Forgejo URL, refuse a Gerrit change because firstmate never submits one, then refuse an outcome it cannot prove landed or queued |
| `fm-merge-gate.sh`       | Dormant, fail-closed bug-bot merge entrypoint: validates private `config/merge-gate.json`, kill switch, PR diff/size/SQL policy, no-mistakes pipeline readiness, optional AgentKit `verification_proof` (runner attestation and/or `ak-gate.mjs check --evidence`), and two-model merge review before delegating to `fm-pr-merge.sh` |
| `fm-merge-gate-preconditions.sh` | Shared mutable-evidence and verification-proof pre-submission checks sourced by both `fm-merge-gate.sh` and `fm-pr-merge.sh` |
| `fm-merge-review.sh`     | Run the two-model merge review at one exact head in a background worker (by default as a converging review that agent-kit's `ak review` scopes and decides), carry findings across review rounds, print the one verdict line a supervisor and `fm-pr-merge.sh` read, or verify a reviewer's reproduction (`verify-finding`); `metrics` reads per-PR review rounds, seat calls, and token counts without deciding a merge; the [script header](../bin/fm-merge-review.sh) owns the command and result contracts |
| [`fm-review-file-lib.sh`](../bin/fm-review-file-lib.sh) | Single owner of the exact-head non-author review rule and the review file, its only proof, that `fm-pr-merge.sh`, `fm-merge-local.sh`, and `fm-self-land.sh` check before any merge |
| `fm-self-land.sh`        | Opt-in: let a lane owner land its own approved pull request through `fm-pr-merge.sh`, only for a repository `config/self-land` names, with no waiver option (see [configuration.md](configuration.md#self-landing-configself-land)) |
| `fm-pr-state.sh`         | Read-only: print one line per GitHub pull-request blocker it can see, reporting on checks that have reported rather than verdicting merge-readiness |
| `fm-rsi-conflicts.sh`    | Read-only: per pull-request head, the paths that conflict with a base commit, and how many conflicted heads each path blocks, from a trial combine in a scratch object directory; the script header owns the output |
| `fm-rsi-instrument.sh`   | Read-only: fill the review-round and intervention-free fields of an `fm-rsi-measure.sh` input from task status, steering, dispatch, and no-mistakes run records; the script header owns the sources |
| `fm-rsi-measure.sh`      | Read-only: median open-to-land hours, aged-open class, review-round median, and intervention-free completion from one caller-supplied JSON file; the script header owns the calculation |
| `fm-task-records.sh`     | Keep a copy of a cleaned-up task's metadata, status, and steering records under `state/task-records/` for `fm-rsi-instrument.sh`, with age-based retention; the script header owns the format |
| `fm-pr-reviewers.sh`     | Read-only: suggest reviewers from GitHub's own author mapping of recent commits on a pull request's changed files, never requesting one |
| `fm-self-heal-issue.sh`  | Label and file a failure-class root-cause issue on an approved repository, or comment with new evidence on the open issue for that class |
| `fm-secret-lib.sh`       | Shared credential-pattern detection for self-heal issue input and watchdog judge evidence |
| `fm-merge-outcome-lib.sh` | Publish a confirmed merge's durable, role-routed supervision outcome                 |
| `fm-merge-authority-lib.sh` | Resolve merge authority at the gate, persist it against the accepted canonical PR, identity-check its later poll consumption, and load the self-landing grant and pending record |
| `fm-parent-channel-lib.sh` | Resolve a secondmate home's parent channel and append a captain-facing outcome line to it at most once |
| `fm-promote.sh`          | Promote a scout task in place to a protected ship task with an explicit delivery mode, write the ship instructions carrying that mode's definition of done, deliver them to the worker once through its steering inbox, and supersede the task's brief so a later relaunch cannot revive stale scout delivery text |
| `fm-teardown.sh`         | Fail-closed teardown: return landed ship worktrees, close Orca terminals in the task worktree once their session is proved dead or missing, close the task's recorded terminal when another host is running it, count path-only remote matches for that host's own cleanup, require completed scout deliverables, retire secondmate homes, release an exited Orca worker without force while keeping its branch and a backup tag |
| `fm-closeout.sh`         | Close a finished ship or scout task through teardown, then check that no terminal, stamped process, temp folder, owner record or validation run survived and write `data/<id>/closeout.receipt`; also queues and runs the automatic closeout of merged tasks |
| `fm-task-reap.sh`        | Stop the processes a closed task left behind, matched by the task's launch stamp and never by name or path |
| `fm-salvage.sh`          | Snapshot a task copy's unlanded commits, edits and new files on a `salvage/<id>` branch, export it as a bundle, copy it to the configured second host and verify both copies before the copy may be removed |
| `fm-worktree-cleanup.sh` | Remove a linked worktree, of a project clone or of a registered external lane, whose pull request is merged, or closed while the worktree HEAD is already on the default branch, after pruning known caches and browser profiles that are its only untracked files (never in a registered lane, whose untracked files always keep it), and leave main checkouts, worktrees a task record or Treehouse pool owns, worktrees that contain another worktree, live Orca terminals, a registered lane whose terminal is still open, live processes, tracked changes, any other non-ignored untracked file, and commits that are not on that pull request head in place; each pass logs a warn, pause, stop, or unreadable disk alarm and does not block on it, and forgets a registered lane's record after its worktree is removed |
| `fm-harness.sh`          | Detect the running harness, resolve crew or secondmate harness, model, and effort, and validate the native-only `ultra` effort |
| `fm-lock.sh`             | Per-home firstmate session lock                                                      |
| `fm-x-lib.sh`            | Shared Relay config, relay, and reply-threading helpers                              |
| `fm-x-poll.sh`           | One bounded Relay poll: stash newly offered mentions, emit their once-only wake, and raise queued public-followup rejection wakes at least once |
| `fm-x-reply.sh`          | Post or dry-run preview a composed Relay reply or follow-up                          |
| `fm-x-dismiss.sh`        | Dismiss a skipped Relay mention at the relay without replying                        |
| `fm-x-link.sh`           | Link a spawned task to its originating Relay mention in task meta                    |
| `fm-x-followup.sh`       | Detect, post, and cap completion follow-ups for a Relay-linked task                  |
| `fm-public-followup-lib.sh` | Shared Relay gate, mirrored deliverable validation, open-loop state, locking, and private transport paths |
| `fm-public-followup.sh`  | Brief, reconcile, and deliver typed public commitments, surface refusals, then rechain or retire retained loops |
| `fm-public-followup-emit.sh` | Validate and report one typed terminal work result into its owning home, or stage it when that home is remote |
| `fm-public-followup-collect.sh` | Read and retire the typed terminal results a remote work home staged for the home that owes the public reply |
| `fm-order.sh`            | Durable captain orders and holds: send, status, verify, ack, finish, the handoff restart gate, and bounded re-delivery with escalation |
| `fm-inbox.sh`            | The captain's out-of-band capture surface: queue a note (optionally idempotent by request id), announce or repair its wake, record a durable primary reply, and emit bounded receipts and primary-readiness JSON |
| `fm-dispatch-log.sh`     | Append-only captain-goal intake and provider-switch ledger; mark late resolutions and list open goals and goals past the 15-minute dispatch SLA |
| `fm-ledger.sh`           | The mission ledger over the backlog: file approved work, print the plan and next ready item, claim items for opt-in self-service dispatch, safely release abandoned claims, write handoffs, and check ready depth at 17:00 and 23:00 |
| [`fm-reset-audit.sh`](../bin/fm-reset-audit.sh) | Snapshot local durable open work and compare continuity across compaction or handoff, accounting for recorded completions and logging bounded PASS or FAIL results; its lifecycle commands run that audit once for each written handoff and each compaction on a harness with a tracked session-open source, from the handoff writer, the handoff launcher, session start, and an armed watcher check |
| `fm-state-verify.sh`     | Read-only boundary invariant verifier across session locks, orders, dispatch log, task metadata, wake queue/ledger disjointness, and merge-gate config |
| [`fm-claims.sh`](../bin/fm-claims.sh) | Check the claims in a task's status log against git, the forge, no-mistakes, AgentKit, and the terminal, record each verdict in its claim ledger, and reopen a task whose claim is refuted ([contract](claim-ledger.md)) |
| `fm-claims-lib.sh`       | Shared words of the refuted-claim blocker, used by the claim verifier and `fm-send --resolve-key` |
| `fm-mail.sh`             | General-purpose mail plane: read unseen IMAP mail, send one SMTP message, or surface new mail as a `check` wake via `poll` (configuration in the home's gitignored `.env`) |
| `fm-mail.py`             | The IMAP/SMTP engine behind `fm-mail.sh` |
| `fm-mail-check.sh`       | Standing received-mail poll: `arm` registers a watcher check that runs `fm-mail.sh poll` on the watcher cadence (new mail still wakes via the poll; the check's own line also wakes unless the poll is a proven no-op), `disarm` removes it |
| `fm-voice-relay.py`      | Hold the spoken conversation on this host, answer from the records, and hand real work to `fm-inbox.sh` ([voice-relay.md](voice-relay.md)) |
| `fm-voice-client.py`     | The laptop end of the spoken interface: capture, playback, and turn timing over SSH; audio devices unverified |
| `fm_voice_frame.py`      | The wire format both machines share, copied to the laptop beside the client          |
| `fm_voice_records.py`    | What a spoken answer may read, and the handover that queues real work                |
