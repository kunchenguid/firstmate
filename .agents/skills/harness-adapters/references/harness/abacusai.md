# Abacus AI CLI

Verified on 2026-11-30 with the Abacus AI CLI 2.10.23 (`abacusai`, installed from its npm package) on macOS, on a pseudo-terminal and through the real spawn, steering, control, and teardown scripts on tmux 3.8; Herdr is not verified.
The router owns the crewmate/scout-only boundary; primary and secondmate integration is unsupported.
[Verification evidence](../../../../../docs/verification/abacusai.md) records what was and was not verified, including the standing screen-reading debt.

## Operating facts

| Fact | Value |
|---|---|
| Busy state | Native `UserPromptSubmit` opens; `Stop`, `StopFailure`, and `SessionEnd` close, through the generation-bound writer as source `abacusai-hook`; `../../../../../bin/fm-busy-lib.sh` owns trust. |
| Hook channel | A per-task `--settings <file>` with Claude-format hooks; abacusai never trust-gates that channel, and user and project config stay untouched. |
| Lazy start | `SessionStart` fires only with the first prompt, never at launch, so launch readiness is the positional brief's own `UserPromptSubmit`. |
| Exit command | `/exit`, with the shared slash-command settle before Enter; exit status 0 and `SessionEnd` reason `prompt_input_exit`, then a `abacusai --resume <id>` line. |
| Interrupt | One Escape (Ctrl+C acts the same) cancels a running turn, prints `Interrupted by user`, and fires no hook at all; fm-control then settles the record from the version-pinned screen read. |
| Interrupt hazard | A second Escape on an idle, empty composer opens the `Rewind to an earlier point` picker, where Enter can restore code; one Escape closes it. |
| Resume | `--resume <id>`, `-c`, and `/resume` exist; deterministic relaunch from the brief is the supported recovery path. |
| Model flag | `--model "<display name>"`, the name the status line shows (`<display name> • <cwd>`). An unknown name prints `Model "<name>" not found. Using default: ROUTE_LLM.` and runs on the router, so the spawn confirms the status line. |
| Effort flag | None: no flag, setting, or environment variable exists, so effort is recorded and omitted. |
| Model discovery | `/model` in the composer; there is no listing subcommand. |
| Marker | None; anchored `abacusai` ancestry identifies the adapter, and the launch boundary clears inherited `CLAUDECODE` and `CLAUDE_CODE_*`, which abacusai otherwise passes through. |
| Trust dialogs | A repository whose own abacusai config widens permissions or redirects requests shows `Trust the files in this folder?` with `No, exit` selected, even under `--permission-mode unsupervised`; the spawn fails and closes the pane without answering it. |
| Imported config | Claude Code settings are not read; a start banner offers `/import`, which is never typed. |
| Commit attribution | A worker commit carried no trailer, with the spawn-owned commit-msg strip installed as usual. |

## Worker lifecycle limits

The interrupt read in `../../../../../bin/fm-abacusai-lib.sh` is the one place Firstmate reads the abacusai screen for worker state, pinned to the verified version recorded as `abacusai_version=` at spawn; on any other version an interrupt invalidates the record to `unknown`.
The busy spinner can stay on screen for a few seconds after `Stop`, so the screen is never read for state except after Firstmate's own interrupt.
Server-side tools on Abacus models (web search, fetch, subagent starts) fire no hooks, so that work is invisible to the busy record.
`../../../../../bin/fm-spawn.sh` owns autonomy (`--permission-mode unsupervised`), the task-channel `--add-dir` grants, the positional brief doorbell, the backend and `env -i` refusals, and the launch gate.
`../../../../../bin/fm-abacusai-exec.sh` owns the in-pane environment: the Claude-marker clearing, `ABACUS_ORCHESTRATOR_MODE=false` so the pinned model does all of the work, `ABACUS_AUTO_UPDATE=off` so the binary cannot change under the version pin, and unsetting `ABACUS_TRUST_WORKSPACE`.

## Composer and steering

On tmux's styled capture the shared composer classifier reads the abacusai composer (`❯` between a model-titled rule and a plain rule) as `empty` at idle, `pending` with a typed draft, and `unknown` while a turn runs; `fm-send` delivered a doorbell that started a turn, and `fm-control exit` typed `/exit` into the proven-empty composer.
`../../../../../bin/fm-composer-lib.sh` registers the delivery busy signals `(esc/ctrl+c to interrupt)` and `enter to queue · ctrl+x ctrl+s to steer`.
A typed message is text then a carriage return, and multi-line text needs bracketed paste.

## Primary integration

No primary Stop guard, watcher protocol, pre-tool protection, or session-start contract was verified for abacusai.
Do not launch a primary or secondmate with this adapter.
