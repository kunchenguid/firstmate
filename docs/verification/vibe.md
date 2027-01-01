# Mistral Vibe worker verification

Verified 2026-12-26 on Linux x86_64 with `vibe 3.2.4`, its bundled `vibe-rs` TUI, `rex 1.0.1` (API revision 31), and Mistral-hosted `mistral-5-flash` (`mistral-5-0-flash`, `thinking=low`).
Prior 2026-10-26 verification covered `vibe 3.0.2` on macOS arm64 with tmux and a guarded non-default Herdr lab.
The [adapter reference](../../.agents/skills/harness-adapters/references/harness/vibe.md) owns operating guidance and supported limits.

## Refresh

Commands run from the repository root:

```sh
vibe --version
vibe --help
bash tests/fm-vibe-harness.test.sh
python3 tests/fm-vibe-state.test.py
FM_VIBE_SIGNALS_LIVE=1 FM_VIBE_BACKEND=rex FM_VIBE_MODEL=mistral-5-flash FM_VIBE_EFFORT=low bash tests/fm-vibe-signals-live-e2e.test.sh
FM_VIBE_SIGNALS_LIVE=1 FM_VIBE_BACKEND=tmux FM_VIBE_MODEL=mistral-5-flash FM_VIBE_EFFORT=low bash tests/fm-vibe-signals-live-e2e.test.sh
```

Exact live results on 2026-12-26:

```text
ok - vibe 3.2.4 (rex): real spawn, ancestry, busy/idle, draft, steer, interrupt, exit and replacement reply (model mistral-5-flash; effort low)
ok - vibe 3.2.4 (tmux): real spawn, ancestry, busy/idle, draft, steer, interrupt, exit and replacement reply (model mistral-5-flash; effort low)
```

The guard spends model tokens and uses `fm_live_gate` opt-in policy.
On Rex it starts an isolated private Rex server (`--exit-empty`), uses an isolated temporary `TREEHOUSE_ROOT`, and exercises `fm-spawn.sh`, `fm-busy-lib.sh`, `fm-composer-lib.sh`, `fm-send.sh`, and `fm-control.sh interrupt|exit|relaunch`.
On tmux it captures the real spawn command with fixture allocation into an independent fixture repository and runs the actual command and Firstmate steering/control paths on a private tmux server.
Both paths verify a new journal generation after replacement and preserve a pending composer draft until explicitly cleared by the test.

## Native facts

`vibe 3.2.4 --help` exposes `--trust` (invocation only), `--auto-approve` (alias `--yolo`), `--model <ALIAS>` (session only), `--thinking <LEVEL>` (session only), `--session-id <UUID>`, `--continue`, `--resume`, `--add-dir`, and `--workdir`.
`fm-vibe-config.py` invokes Vibe's own Python config orchestrator with `OrgConfigService()` and `ModelCatalogService()` via `apply_cached_layers(orchestrator, org_svc, model_catalog=cat_svc)`, resolving catalog aliases (`mistral-5-flash` -> `mistral-5-0-flash`) and validating requested `--effort` against the model's curated `thinking_levels`.
For `mistral-5-0-flash`, `thinking_levels` is `['low', 'high', 'max']`; passing `medium` or `xhigh` produces an HTTP 400 from the API, so `fm-vibe-config.py` refuses unsupported levels before the agent launches.
Passing an unknown `--model` alias is also refused upfront without accepting Vibe's native fallback.
The [validator's header](../../bin/fm-vibe-config.py) owns the shared home, trusted worker-directory, and omitted-model invariants.
For a fresh spawn, explicit pin validation follows worktree allocation; the [spawn abort contract](../../bin/fm-spawn.sh) owns cleanup when validation refuses before launch.
Replacement preflight validates against the recorded worker directory before stopping the old agent.
The portable guard covers project-default versus user-default models, explicit overrides, model-scoped `off`, incompatible loaders, native agent/policy pin overrides, launch allowlist filtering and configuration binding, and retry after a refused fresh spawn.
When Vibe 3.2.4 is installed, it also checks native dotenv loading, provider credential discovery across configuration layers, BOM decoding, approval-policy resolution (including ignored project overrides of built-in policies), and model and thinking overrides without submitting model requests.

Vibe 3.2.4 checks `$VIBE_HOME/cache.toml`'s `[update_cache]` on interactive startup and renders a blocking modal (`A new Vibe release is available`) whenever `latest_version > installed` and `dismissed_version != latest_version`, even when `VIBE_ENABLE_UPDATE_CHECKS=false` is set.
`VIBE_ENABLE_UPDATE_CHECKS=false` suppresses background update fetches, and `fm-vibe-config.py --check-update-modal 3.2.4` refuses launch before opening a pane when an undismissed newer cached version would park startup.

## Signals

The exact foreground process name is `vibe-rs`; an unrelated `vibe-rs-helper` is not an agent.
On Rex, `vibe-rs` also emits OSC 7501 `program_status` records (`state=working` while a turn runs and `state=done` on completion) with owner `vibe-rs`.
Herdr's [backend process classifier](../../bin/backends/herdr.sh) owns fallback liveness verdicts for recorded Vibe endpoints when its native agent catalog has no Vibe registration.
The [shared classifier](../../bin/fm-composer-lib.sh) owns Vibe's composer geometry and ambiguous-region refusal.
Its screen verdict requires Vibe identity from the foreground process on tmux or Rex, or from the exact recorded endpoint on Herdr; a Vibe-shaped screen in another runtime falls through to the ordinary classifier.
The portable guard checks 3.2.4 composer shapes, ratio and percentage footers, trailing viewport padding, bottom-rule hints, nested draft headers and footer text, blocking update modal detection, Rex identity/OSC-7501 classification, and non-Vibe lookalike fallthrough.
The busy hint `Generating… (Ns Esc/Ctrl+C to interrupt)` is delivery evidence only, matched only for endpoints recorded as Vibe.

Semantic state comes from the task's launch-generation journal directory (`VIBE_SESSION_LOGGING__SAVE_DIR`) and a unique session whose `origin_directory` matches the worker worktree.
The checkpoint alone can remain at `latestTurn: null` while a turn runs.
Committed journal `set_envelope` deltas supply `latestTurn.status=in_progress` while busy and `completed` after the reply.
The [state reader's header](../../bin/fm-vibe-state.py) owns checkpoint consistency and journal commitment rules; [portable state regressions](../../tests/fm-vibe-state.test.py) cover checkpoint publication during replay, covered-segment skipping, and torn tails.

## Workflow compatibility

The [adapter reference](../../.agents/skills/harness-adapters/references/harness/vibe.md#state-instructions-and-scope) owns instruction-file compatibility and skill discovery.
Both `/demo-skill` slash invocation and discovery of `~/.agents/skills/no-mistakes` were verified live in headless runs against `vibe 3.2.4`.

## Unverified boundaries

One Escape was delivered and the agent remained alive; the adapter reports cancellation unconfirmed.
Native session resume (`--session-id` / `--resume` / `--continue`), primary supervision, secondmate operation, and terminal backends outside tmux, Herdr, and Rex are not verified.
No Firstmate turn-ended hook is installed.
The adapter refuses versions other than 3.2.4 until live evidence is refreshed.
