# Factory Droid CLI

Droid is a verified crewmate and scout harness on the tmux and Orca TUI paths, and runs a local secondmate only on the Orca route; it has no Firstmate primary supervision protocol.
The secondmate route admits a launch or relaunch through `../../../bin/fm-droid-supervision.sh` and follows [the Droid secondmate protocol](../../../../../docs/supervision-protocols/droid.md).
`../../../bin/fm-spawn.sh` owns its launch and runtime settings file, while `../../../bin/fm-control-lib.sh` owns interrupt, exit, and relaunch mechanics.

## Operating facts

| Fact | Value |
| --- | --- |
| Start | `droid --settings <task-settings> --auto high "<launch-brief>"` starts an interactive TUI and submits the positional prompt. |
| Model | Firstmate treats the Droid worker tool and model as separate profile axes and selects a validated model ID through per-task settings. |
| Effort | Interactive `droid --help` offers no reasoning flag, so the runtime settings key `reasoningEffort` carries a shared effort only with an explicit `--model` whose Factory catalog entry lists support for it. |
| Autonomy | `--auto high` plus `sessionDefaultSettings.autonomyLevel=high` in the per-task settings file keeps the interactive TUI at Auto (High), with commands allowed. |
| Status line | The per-task settings replace any user `statusLine` with the command `printf firstmate` so the composer parser can prove an empty pane beneath Droid's tmux or Orca footer. |
| Turn state | `UserPromptSubmit` opens a busy record and receipts its prompt digest; `Stop`, `Notification` with `idle_prompt`, and `SessionEnd` close it; `Stop` also touches the task's turn-ended marker. |
| Trust | Spawn confirms that `Trust this folder` is selected in the live viewport before sending Enter, resends that key while the complete selected dialog remains, then waits for the prompt hook to prove brief receipt. |
| Interrupt | One Escape cancels a running turn; Ctrl+U clears a prompt Droid restores from its steering queue. |
| Exit | `/exit` terminates the interactive TUI; [`fm_control_droid_agent_absent` in `bin/fm-control-lib.sh`](../../../../../bin/fm-control-lib.sh) owns the Orca stop proofs and their refusal conditions. |
| Resume | `droid --resume <sessionId>` resumes a native session, while Firstmate's deterministic `relaunch` starts from the brief and progress note. |
| Identity | The live process name is exactly `droid`, with no verified child environment marker; process ancestry identifies it. |
| Skill invocation | Use the TUI's slash command, such as `/no-mistakes`, when that skill is installed. |

For a stale Orca handle, `exit` and replacement admission first apply the [Orca reboot absence proof](../../../../../docs/orca-backend.md#agent-stop-proof), before requiring the shared Droid absence proof or a readable terminal.

The installed CLI's `droid exec --help` lists available model IDs and supported reasoning levels.
Interactive `droid --help` offers no `--model` flag.
Factory-managed or custom/BYOK billing is not inferred from the model family or from unrelated native CLI quotas.
The settings file lives under this task's Firstmate `state/` and is removed on relaunch or teardown.
No project `.factory/` file or user Factory hook configuration is changed.
Folder trust is an interactive Droid decision on the isolated worktree; the spawn does not write Factory's trust store.
Only tmux and Orca can launch Droid because their viewport capture, composer, and lifecycle controls are verified; Herdr and Zellij require live verification before dispatch.
A history capture could replay a stale trust dialog and send Enter to a live composer.
The per-task settings set `enableHooks=true` even when the operator's global `enableHooks` is false, leave the separate `hooksDisabled` policy intact, and spawn refuses when hooks cannot acknowledge the launch brief.
Requested effort stays in task metadata but is omitted from Droid settings when no explicit `--model` is given, since the operator's own default model then runs, or when that model's CLI catalog does not establish support for it.
[`bin/fm-spawn.sh`](../../../../../bin/fm-spawn.sh) owns the model-probe timeout and refusal contract, plus the trust-loop limits and diagnostic controls.

The CLI and hook contracts come from `droid --help`, `droid exec --help`, and Factory's [CLI reference](https://docs.factory.com/droid-cli/cli-reference.md), [settings reference](https://docs.factory.com/droid-cli/settings.md), and [hooks reference](https://docs.factory.com/harness/hooks.md).
[`docs/verification/runtime-backends.md`](../../../../../docs/verification/runtime-backends.md#factory-droid-cli) records the current live evidence.
