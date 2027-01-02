# Mistral Vibe

Vibe is verified for crewmate and scout work on tmux, Herdr, and Rex only.
The [verification record](../../../../../docs/verification/vibe.md) owns versions, refresh commands, and empirical limits.
`../../../../../bin/fm-spawn.sh` owns launch arguments and version refusal.

## Dispatch and models

Use Vibe's own configured model alias or catalog alias (such as `mistral-5-flash`, which resolves to `mistral-5-0-flash`), discovered through its `/model` picker or installed config loader, rather than a provider-qualified name borrowed from another tool.
`../../../../../bin/fm-vibe-config.py` validates a requested model pin and thinking level against the installed packaged Python config loader and cached account configuration before spawn; an unavailable model or unsupported model-scoped thinking level refuses instead of accepting Vibe's native fallback or an API 400.
The packaged Python entrypoint and its interpreter must remain installed beside the Rust TUI.
A stale or unavailable account catalog can therefore require opening Vibe normally to refresh its configuration before retrying.
Omitting the model or effort uses Vibe's configured default.

Thinking levels ride Vibe 3.2.4's session-only `--thinking <LEVEL>` flag after validation against the resolved model's `thinking_levels` (for example, `mistral-5-0-flash` supports `low`, `high`, and `max`, while `medium` and `xhigh` refuse before launch).
Authentication stays in Vibe's own `$VIBE_HOME/.env` (or OAuth store); both preflight and launch unset ambient `MISTRAL_API_KEY` and any configured provider `api_key_env_var` so validation and execution always share the same credential context, and inspect presence or login status without printing keys or reading credential values.

## Launch and control

Launch uses invocation-only trust (`--trust`), automatic tool approval (`--auto-approve`), `VIBE_ENABLE_UPDATE_CHECKS=false`, and the typed task instructions as the initial positional prompt.
Raw Vibe launch commands are refused; the verified template owns configuration binding and native pin validation.
Firstmate owns the isolated project copy; Vibe's native worktree option is not used.
An exact foreground `vibe-rs` process establishes identity even under inherited foreign harness markers.
If `$VIBE_HOME/cache.toml` holds an undismissed `update_cache.latest_version` newer than the installed Vibe, `fm-vibe-config.py --check-update-modal` refuses before launch because Vibe 3.2.4 renders a blocking startup upgrade modal that `VIBE_ENABLE_UPDATE_CHECKS=false` does not bypass; dismiss it once interactively with `Continue with current version`.

Use the router's lifecycle control path.
One Escape leaves the agent alive; cancellation acknowledgement is unconfirmed, not a semantic cancellation guarantee.
The exit command is `/exit` and completion requires observed process exit.
Replacement launches start a fresh session from instructions on disk and retain old journal directories for recovery.
Final teardown removes every generation's journals and Vibe's read-only plugin cache.
Native `--continue`, `--session-id`, and `--resume` exist but are not verified recovery paths.

## State, instructions, and scope

`../../../../../bin/fm-vibe-state.py` reads the current launch generation's unique work-directory-bound session and replays journal envelope updates after its checkpoint.
Missing, malformed, partial, or ambiguous state is unknown.
`../../../../../bin/fm-composer-lib.sh` owns the ruled `>` composer with Vibe's 3.2.4 `ctx` footers and `Ctrl+X navigate` bottom-rule hints and recognizes Vibe's blocking startup update modal; pending text remains pending.
Rendered generation hints acknowledge delivery only, never semantic completion.

Vibe loads repo `AGENTS.md` files (root and lazy subdirectory reads) and `$VIBE_HOME/AGENTS.md` for user-level rules; it does not read `~/.claude/CLAUDE.md` automatically, so global Claude-only rules must be mirrored into `$VIBE_HOME/AGENTS.md` or placed in the task brief.
Vibe discovers skills from `.agents/skills/`, `.vibe/skills/`, `~/.agents/skills/`, and `~/.vibe/skills/` and supports both `/skill-name` slash invocation and natural-language loading.
Vibe is not a verified primary or secondmate and has no Firstmate primary supervision or turn-ended notification hook.
