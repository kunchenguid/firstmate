# Abacus AI CLI

Verified on 2026-11-30 with the Abacus AI CLI 2.10.23 (`abacusai`, installed from its npm package) on macOS arm64, on a pseudo-terminal and through the real spawn, steering, control, and teardown scripts on tmux 3.8 and in a Herdr 0.9.5 lab session.
The primary seat was verified on 2026-12-10 with the same 2.10.23 (see [Primary integration](#primary-integration)); a secondmate is unsupported.
[Verification evidence](../../../../../docs/verification/abacusai.md) records what was and was not verified for workers, including the standing screen-reading debt.

## Operating facts

| Fact | Value |
|---|---|
| Busy state | Native `UserPromptSubmit` and `PostToolUse` open; `Stop`, `StopFailure`, and `SessionEnd` close, through the generation-bound writer as source `abacusai-hook`; `../../../../../bin/fm-busy-lib.sh` owns trust. `StopFailure` is wired but was never seen emitted. |
| Resumed turns | A long foreground command can move to a background task, which ends the turn; when the task finishes abacusai resumes on its own with no `UserPromptSubmit`, so only its tools' `PostToolUse` and its `Stop` mark that turn. |
| Hook channel | A per-task `--settings <file>` with Claude-format hooks; abacusai never trust-gates that channel, and user and project config stay untouched. |
| Lazy start | `SessionStart` fires only with the first prompt, never at launch, so launch readiness is the positional brief's own `UserPromptSubmit`. |
| Exit command | `/exit`, with the shared slash-command settle before Enter; exit status 0 and `SessionEnd` reason `prompt_input_exit`, then a `abacusai --resume <id>` line. |
| Interrupt | One Escape cancels a running turn, prints `Interrupted by user`, and fires no hook at all; one Ctrl+C did the same on Herdr. fm-control then settles the record from the version-pinned screen read. |
| Interrupt hazard | A second Escape on an idle, empty composer opens the `Rewind to an earlier point` picker, where Enter can restore code; one Escape closes it. |
| Resume | `--resume <id>`, `-c`, and `/resume` exist; for a worker, deterministic relaunch from the brief is the supported recovery path, verified through `fm-control relaunch` on tmux and Herdr; the primary seat resumes with `-c` or `--resume <id>` through its launcher. |
| Model flag | `--model "<display name>"`, the name the status line shows (`<display name> • <cwd>`). An unknown name prints `Model "<name>" not found. Using default: ROUTE_LLM.` and runs on the router, so the spawn confirms the status line. |
| Effort flag | None: no flag, setting, or environment variable exists, so effort is recorded and omitted. |
| Model discovery | `/model` in the composer; there is no listing subcommand. |
| Marker | None; anchored `abacusai` ancestry identifies the adapter, and the launch boundary clears inherited `CLAUDECODE` and `CLAUDE_CODE_*`, which abacusai otherwise passes through. |
| Trust dialogs | A folder whose own abacusai config widens permissions or redirects requests shows `Trust the files in this folder?` with `No, exit` selected, even under `--permission-mode unsupervised`; the spawn fails and closes the pane without answering it. A folder carrying project skills shows the same dialog with `Yes, trust this folder` selected (seen on a firstmate checkout's `.agents/skills`). |
| Imported config | A project's `.claude/settings.json` hooks did not run in a worker; a start banner offers `/import`, which is never typed. |
| Commit attribution | Worker commits carried no trailer, with the spawn-owned commit-msg strip installed as usual. |
| Login | Kept in an encrypted keystore under `~/.abacusai`; a scrubbed environment is not verified safe for it, so the launch never runs under `env -i`. |

## Worker lifecycle limits

The interrupt read in `../../../../../bin/fm-abacusai-lib.sh` is the one place Firstmate reads the abacusai screen for the busy record, pinned to the verified version recorded as `abacusai_version=` at spawn; on any other version an interrupt invalidates the record to `unknown`.
It reads idle only from the bare `❯` composer directly under the status line, so a narrow pane that cuts the working signals short reads `unknown`.
The busy spinner can stay on screen for a few seconds after `Stop`, so the screen is never read for state except after Firstmate's own interrupt.
Whether server-side tools on Abacus models (web search, fetch, subagent starts) fire hooks is not verified; if they do not, that work is invisible to the busy record.
`../../../../../bin/fm-spawn.sh` owns autonomy (`--permission-mode unsupervised`), the task-channel `--add-dir` grants, the positional brief doorbell, the backend and `env -i` refusals, and the launch gate.
`../../../../../bin/fm-abacusai-exec.sh` owns the in-pane environment: the Claude-marker clearing, `ABACUS_ORCHESTRATOR_MODE=false` so the pinned model does all of the work, `ABACUS_AUTO_UPDATE=off` so the binary cannot change under the version pin, and unsetting `ABACUS_TRUST_WORKSPACE`.

## Herdr

abacusai is not in Herdr's detection manifest, so the per-task hooks report the pane as an `abacusai` agent from source `firstmate:abacusai` (working on a prompt or tool, idle on `SessionStart`, `Stop`, and `StopFailure`, released on exit).
Until the first hook Herdr sees no agent, but the launch gate waits for the brief's own `UserPromptSubmit`, so the pane is registered and reads `alive` by the time the spawn returns, and reads `dead` after `/exit`.

## Composer and steering

On tmux's styled capture, for a pane recorded as abacusai, the shared composer classifier reads the abacusai composer (`❯` between the model-titled status rule and a plain rule) as `empty` at idle, `pending` with a typed draft, and `unknown` while a turn runs.
Herdr has no cursor row, so the classifier finds the same composer by shape, accepting the status line's ` • ` title as its top rule; it reads `empty` at idle, `pending` with a typed draft, and `empty` while a turn runs, because the working placeholder is dim.
`fm-send` delivered doorbells that started turns on both backends, and `fm-control exit` typed `/exit` into the proven-empty composer.
`../../../../../bin/fm-composer-lib.sh` registers the delivery busy signals, each anchored to its row: a spinner row ending `(esc/ctrl+c to interrupt)`, and the working composer row `❯ enter to queue · <chord> to steer`, where the chord is `ctrl+x ctrl+s` on tmux and `ctrl+enter` on Herdr. They stay out of the harness-less union: a tmux submit to a pane recorded as abacusai names that harness (`fm_tmux_submit_busy_harness` in `../../../../../bin/fm-tmux-lib.sh`), because an abacusai composer reads `unknown` mid-turn and a delivered steer could not otherwise be acknowledged.
A typed message is text then a carriage return, and multi-line text needs bracketed paste.

## Primary integration

Verified on 2026-12-10 with 2.10.23 in a scratch home; [`abacusai-primary.md`](../../../../../docs/verification/abacusai-primary.md) holds the evidence.
The seat is off by default: the captain starts it with `../../../../../bin/fm-abacusai-primary.sh`, adding `-c` or `--resume <id>` to resume, and that script's header owns the launch.
Its hooks travel in a per-run `--settings` file, because a project `.abacusai/` config would raise the folder-trust dialog and the captain's own abacusai config is never edited.
A firstmate checkout carries project skills, so abacusai shows its folder-trust dialog the first time a home is opened; the captain answers it once, and Firstmate never answers it, never sets `ABACUS_TRUST_WORKSPACE`, and never writes the trust store.
Session start is nudge tier: `SessionStart` hook context never reaches an Abacus-hosted model, so the launch prompt plus `AGENTS.md` section 3 runs the digest ([`sessionstart-nudge.md`](../../../../../docs/sessionstart-nudge.md#abacus-ai-cli)).
The digest prints `ABACUSAI_PRIMARY_HOOKS: not loaded` for a session the launcher did not start and `ABACUSAI_PRIMARY_VERSION` for an unverified version.
Supervision is background notification: the model arms `bin/fm-watch-arm.sh` with the Bash tool's `run_in_background: true`, and abacusai resumes the agent when that task exits ([protocol](../../../../../docs/supervision-protocols/abacusai.md)).
`Stop` runs `../../../../../bin/fm-turnend-guard.sh` in default mode as the backstop, so it blocks at most once per turn through `stop_hook_active`.
abacusai caps both self-driven paths between typed messages: 8 consecutive Stop-hook continuations, and 20 automatic resumes or the background-wake credit budget; the next wake or typed message resumes work, as for omp.
A message typed while a Stop hook runs waits for the hook to return, which is why the seat does not park in `Stop` the way Cursor and agy do.
`PreToolUse` runs the arm and cd seatbelts on `Bash` and `../../../../../bin/fm-project-write-pretool-check.sh` on `Write|Edit|MultiEdit|NotebookEdit`; a shell redirect into a project is not caught, the same gap a Claude Code file-tool guard has.
Not verified on the seat: a compaction re-emit, away and quiet mode, the supervision host, the subagent guard, and a secondmate, which `../../../../../bin/fm-spawn.sh` refuses.
