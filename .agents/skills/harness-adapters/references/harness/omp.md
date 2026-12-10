# omp (Oh My Pi)

Verified for crew, scout, secondmate, and primary work on Herdr on 2026-09-05 with omp 18.1.11, building on the 2026-09-02 adapter investigation against 18.1.2.
Also verified on Rex on 2026-12-09 with omp 19.4.6 and rex 0.1.0-preview.19 (API revision 14).
The readings are in [Worker tools on Rex](../../../../../docs/verification/runtime-backends.md#worker-tools-on-rex).
omp is a Pi fork, so `references/harness/pi.md` is the nearest relative; every difference from Pi is stated here.
Cross-harness provider and credential identity is owned by `references/common/model-and-effort.md`.

## Operating facts

| Fact | Value |
|---|---|
| Binary | `omp`, a single Bun-compiled executable resolved from `PATH` by `../../../bin/fm-spawn.sh`; a missing binary refuses the spawn. |
| Launch | Foreign markers cleared (`CLAUDECODE`, `PI_CODING_AGENT`, `GROK_AGENT`, `FM_PI_HARNESS`, `GEMINI_CLI`, Cursor's), `FM_OMP_HARNESS=omp OMP_SKIP_SETUP=1`, then `omp [--profile <name>] --config <.omp/fm-worker-overlay.yml> --auto-approve --cwd <worktree> [--model] [--thinking] -e state/<id>.omp-ext.ts <one positional brief>`; a secondmate passes that same `-e` for the busy extension and still relies on auto-discovery for its primary extensions. `--profile` appears only for a local secondmate pinned by the [per-secondmate omp profile](../../../../../docs/configuration.md#per-secondmate-omp-profile). |
| Busy state | `../../../bin/fm-busy-lib.sh` source `omp-ext`: the per-task extension marks busy at `agent_start` and idle at `agent_end` only when `willContinue` is not true; `ctx.isIdle()` is deliberately not consulted because it reads false at a natural TUI `agent_end` (`session_stop` is awaited before settle). |
| Program status | omp 19.4.6 writes the OSC 7501 root record itself (`working`, `done`, `idle`, `error`, and dialog `blocked`, `app=omp`). A tool call can drop that record while the worker is still busy, so busy state stays `omp-ext`. `fm-osc7501.sh held` is the only bridge write: one `blocked` root record with `app=firstmate-omp` while the worker waits on the captain, retired to `idle` when that wait ends and the worker is not busy. |
| Rex context | In a Rex pane the per-task extension adds the text of Rex's own session-start hook (`rex __internal session-start`) to each prompt's system prompt, since `rex skill setup` installs no omp hook; [`rex-backend.md`](../../../../../docs/rex-backend.md#agent-integration) owns the parity with Claude Code. |
| Exit command | `/quit` (`/exit` and `/q` are aliases). |
| Interrupt | Single Escape; the composer is left empty, no clear key. |
| Skill invocation | No separate verified form beyond normal command behavior; use natural language when the exact command is uncertain. |
| Model flag | `--model <provider>/<id>` (fuzzy patterns are accepted by omp but bypass Firstmate's pre-launch check). |
| Effort flag | `--thinking <off\|minimal\|low\|medium\|high\|xhigh\|max\|auto>`, a superset of the shared vocabulary, so every level including `max` maps straight across. |
| Model discovery | `omp models [--json]` lists built-in and auto-discovered providers only; extension-registered providers such as `claude-bridge` never appear, so those models pass through the spawn unvalidated with a stderr notice. `omp usage` shows provider windows; `quota-axi` covers the `claude` provider when the bridge is in use. |
| Marker | None of omp's own (verified: `PI_CODING_AGENT` absent from the binary, no `PI_CODING_AGENT_DIR` or `OMP_PROFILE` in the default profile). `FM_OMP_HARNESS=omp` is Firstmate's launch marker; ancestry matches the exact process name `omp`, bun running the package's `omp` launcher, or bun running the package's `dist/cli.js`, which is the shape a Rex program restart runs. |
| Composer | Pinned to `composer.shape: borderless` and `composer.predictions: false` by the overlay: a bare `❯` (U+276F) row the shared classifier already reads, with no predicted-next-message ghost text to misread as a typed draft (the overlay owns the full rationale); busy text is `Working…` (U+2026), the only spelling the omp busy regex accepts (the three-dot form its headless `-p` mode writes never reaches a supervised pane), with the status row's braille spinner plus elapsed cell as the second signal. omp 19.4.6 right-aligns a hint on the composer row; for omp alone the classifier reads a row that holds only `<key> to change thinking effort` as `empty` (`FM_COMPOSER_OMP_HINT_RE_DEFAULT`), and `<key> to see <n> running agents` stays `pending`, so no exit command stops background agents. |
| Autonomy | `--auto-approve` owns approval (omp forces `tools.approvalMode: yolo` for the session under it); the overlay pins `plan.defaultOnStartup: false`, `prewalk.enabled: false`, `retry.usageReservePolicy: auto`. |
| Trust | No project-trust gate at all; a fresh profile shows a provider-login wizard instead, suppressed by `OMP_SKIP_SETUP=1`. |
| Resume | `--session-id <uuid>` opens or starts that session (floor 19.4.2). On Rex, `config/rex-omp-resume` holding `on` puts that flag on the launch and records `omp_session_id`. A relaunch keeps it when the previous agent was already gone, or when the task moves from herdr to rex. A relaunch that stops a live agent starts a new id. A task with no recorded id uses the newest session omp's `terminal-sessions` records name for its copy since its launch. omp also reports its own restart command (`--restore <session file>`), which a Rex server with Program Resume runs by itself under a trust rule; [`rex-backend.md`](../../../../../docs/rex-backend.md#automatic-restart) owns both. |

Keep the instructions as one positional argument; a second positional never surfaced as a submitted message.
The openai-codex models reach an extension-registered tool through omp's `xd://` virtual-file bridge: the model reads `xd://fm_watch_arm_omp` for the description and writes `xd://fm_watch_arm_omp` to invoke it, so a transcript or rpc stream shows a `write` to that path rather than a direct `fm_watch_arm_omp` call; both are the same invocation (verified 18.1.11).
omp cold start is roughly twenty seconds to the first agent turn, paid once per worker.

## Detection

`../../../bin/fm-harness.sh` tests `FM_OMP_HARNESS=omp` before `CLAUDECODE`, like Cursor's markers, and its ancestry walk matches the anchored identity from `../../../bin/fm-omp-process-lib.sh` (the exact process name `omp`, or `bun` whose next argument is a script named exactly `omp`) above the interpreter fallback.
The omp template in `../../../bin/fm-spawn.sh` clears every foreign marker at its own launch boundary, and `FM_OMP_HARNESS=omp` counts only under a real `omp` ancestor, so the marker inherited by any other launch is inert: an omp secondmate's workers keep their own identity and an inherited `CLAUDECODE` cannot outrank a worker that omp launched.
`../../../bin/fm-session-lock-lib.sh` uses the same `fm_omp_process_matches` identity for session-lock ownership, while `../../../bin/backends/tmux.sh` classifies only the exact name `omp` as `agent` for liveness.
omp's daemon workers (`omp __omp_worker_daemon_broker`, `omp __omp_worker_mnemopi_embed`, ...) carry the same name but are never a session: the lock library rejects them and stops its ancestry walk at one (verified 18.8.0-18.8.4).
The broker hosts the bash tool's `name`d calls and is shared by every omp in one project directory, so its parent is whichever omp started it; run `../../../bin/fm-session-start.sh` and other lock-taking scripts as ordinary bash calls without `name`.
The optional claude-bridge extension runs a nested executable literally named `claude` as a sibling of tool execution, never an ancestor of it, so omp's own tool calls detect as omp; that subtree is never walked by a Firstmate script.

## Worker posture overlay

The captain's own `~/.omp/agent/config.yml` is never written; the tracked `.omp/fm-worker-overlay.yml` is passed with `--config` for the one session and pins only the settings whose captain-level values would park an unattended worker on a prompt, change its pinned model, or make its composer unreadable.
`../../../bin/fm-spawn.sh`'s header owns the exact list and the reason for each pin.

## Extension loading

omp auto-discovers `<cwd>/.omp/extensions/*.ts` (top level only, cwd only, no ancestor walk, no trust dialog) and the active profile's `agent/extensions/`; `.pi/extensions/` is not a discovery root.
A file that is both auto-discovered and named with `-e` loads twice, so the per-task busy extension lives in `state/` and is the only `-e` a secondmate launch names.
The primary extensions stay auto-discovered and are not named again.
There is no `agent_settled` event; `agent_end` plus `willContinue` replaces it.

## Primary integration

The omp primary follows the Pi extension-owned watcher model through `../../../docs/supervision-protocols/omp.md`: `.omp/extensions/fm-primary-omp-watch.ts` arms `bin/fm-watch-arm.sh --restart` through the `fm_watch_arm_omp` tool and owns every successor, and `.omp/extensions/fm-primary-turnend-guard.ts` answers omp's blocking `session_stop` hook by forcing one continuation when `../../../bin/fm-turnend-guard.sh` returns 2, bounded per turn by omp's `stop_hook_active` flag.
The same file ports the `tool_call` seatbelts and delivers the session-start digest through `before_agent_start` on the Run tier; omp's `session_start` carries no reason, so the source is derived (first start `startup` or `resume` from the launch line, later in-process starts `clear`, `session_compact` as `compact`).
omp has no asynchronous Stop-hook equivalent, so the Claude auto-arm model does not apply; `fm_supervision_model` classifies omp as `extension`, and `fm_omp_extension_owns_supervision` in `../../../bin/fm-wake-lib.sh` is the ownership proof that tolerates the extension's own watcher hand-off.
The Pi supervision branch does not run on omp; without the supervision host every actionable wake is delivered to main, and in a home with `config/supervision-host` and no `config/supervision-host-off` the watch extension spawns the host instead of the arm, with Claude's print mode as its headless engine ([`supervision-host.md`](../../../../../docs/supervision-host.md)).
Launch a primary with plain `omp` inside the home (`FM_OMP_HARNESS=omp omp` when starting from a Claude pane); `../../../bin/fm-session-start.sh` prints `OMP_WATCH_EXTENSION: not loaded` when the running session has not loaded both tracked extensions.
`FM_OMP_LIVE_E2E=1 ../../../tests/fm-omp-primary-live-e2e.test.sh` is the opt-in live guard; `../../../tests/fm-omp-harness.test.sh` is the portable regression.
