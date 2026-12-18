# QuarScope Harness

Verified on 2026-12-18 with QuarScope Harness on Linux and tmux 3.5a through the real spawn, steering, control, and teardown scripts plus a deterministic local OpenAI-compatible test backend.
QuarScope is verified as a spawned crewmate and scout TUI adapter on tmux only.
Primary and secondmate supervision, other runtime backends, and desktop/web surfaces are unsupported and refused; a raw launch command receives none of the generated hook, data-isolation, or launch-gate wiring.
[Verification evidence](../../../../../docs/verification/quarscope.md) owns the dated version, exact commands, and unverified items.

## Operating facts

| Fact | Value |
|---|---|
| Launch | `quarscope-harness` (or `quarscope`) from PATH, launched `--tui --allow-shell --no-auto-skills --model <id> --add-dir <path>... "Read the brief at <absolute-brief-path> and follow it exactly."`; [`fm-spawn.sh`](../../../../../bin/fm-spawn.sh) owns the exact template. |
| Data root | A firstmate-owned per-task `QUARSCOPE_DATA_DIR` at `state/<id>.quarscope-data`, removed by teardown, keeps QuarScope's SQLite, logs, and settings out of the worktree. |
| Busy and turn end | `QUARSCOPE_LIFECYCLE_HOOK=bin/fm-quarscope-hook.sh`; QuarScope emits `turn_start` before each interactive turn and `turn_end` with `complete`, `cancelled`, or `error` after it, through the generation-bound writer as source `quarscope-hook`; a completed turn also raises `state/<id>.turn-ended`. |
| Hook channel | The hook is an inherited environment command (`QUARSCOPE_LIFECYCLE_HOOK`) with `FM_QUARSCOPE_STATE`, `FM_QUARSCOPE_ID`, and `FM_QUARSCOPE_GEN`; no QuarScope project or user config is edited. |
| Interrupt | One Escape aborts the active TUI turn, including a running `run_command` child, and its `cancelled` turn end closes the busy record idle; a lone Escape on an idle worker is ignored, so no draft-clear key, repeat, hazard, or screen-read fallback is needed. |
| Exit and relaunch | `/exit` stops the TUI process and returns the pane to its shell; `fm-control relaunch` deterministically restarts from the stored brief with a fresh busy generation and reuses the per-task data directory. |
| Model | `--model <name>` passes the model id to the active OpenAI-compatible backend; discovery is that backend's `GET /v1/models` listing (or the web UI's `/api/models`). The spawn does not validate the name. |
| Effort | None: QuarScope has no effort flag or setting, so `--effort` is recorded in task metadata and omitted from the launch. |
| Autonomy and shell | The TUI auto-approves tool calls; `--allow-shell` opts `run_command` into POSIX shell syntax for worker status and inbox commands while still blocking dangerous command patterns. |
| Task paths | Repeatable `--add-dir` grants the operational inbox, the task steering inbox, `data/<id>`, and the code root's `.agents/skills`; `--allow-shell` runs commands with the worktree as cwd. |
| Skill invocation | Natural language or direct file reads; the QuarScope `skill` tool also discovers project `.agents/skills/<id>/SKILL.md`. `--no-auto-skills` disables automatic bundled-skill matching so the `launch-brief.md` pointer does not inject unrelated skills; native slash skill invocation is unverified. |
| Marker and identity | QuarScope sets `process.title` to `quarscope` on POSIX and exports `QUARSCOPE_HARNESS=1` to tool subprocesses; [`fm-quarscope-process-lib.sh`](../../../../../bin/fm-quarscope-process-lib.sh) anchors the Node entry and bin-shim paths, and `fm-harness.sh` tests the marker before `CLAUDECODE`. |
| Trust dialogs | None at launch; a fresh worktree starts in `--tui` without a folder-trust prompt. |
| Composer | The TUI keeps its terminal cursor on the bottom `❯ ` input row, an agent glyph already in the shared composer vocabulary; idle reads `empty`, a typed draft reads `pending`, and the full-screen status bar shows `working` or `queued` during runs. |
| Commit attribution | The spawn-owned `state/<id>.git-hooks` commit-msg strip is installed as for every worker; QuarScope itself adds no trailer. |

## Limits

`--tui` redraws only a short chat window, so long worker transcripts are not maintained as terminal scrollback; the brief, project files, and status file remain the durable record.
A home with `config/launch-env-allowlist` is refused because QuarScope's model endpoint and lifecycle environment have not been verified under `env -i`.
No Herdr backend, secondmate lifecycle, primary Stop guard, watcher protocol, pre-tool protection, or session-start hook contract was verified for QuarScope Harness.
The verified run used a deterministic local OpenAI-compatible backend rather than a vendor-hosted model service; model quality is a backend concern outside this adapter.
