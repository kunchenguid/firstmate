# QuarScope Harness worker adapter verification

This record backs the crewmate and scout adapter for QuarScope Harness (`quarscope`).
The adapter reference is [`quarscope.md`](../../.agents/skills/harness-adapters/references/harness/quarscope.md), the owned pieces are [`fm-quarscope-hook.sh`](../../bin/fm-quarscope-hook.sh) and [`fm-quarscope-process-lib.sh`](../../bin/fm-quarscope-process-lib.sh), and the portable regression is [`fm-quarscope-harness.test.sh`](../../tests/fm-quarscope-harness.test.sh).
[`fm-quarscope-signals-live-e2e.test.sh`](../../tests/fm-quarscope-signals-live-e2e.test.sh) is the opt-in guard (`FM_QUARSCOPE_SIGNALS_LIVE=1`) that refreshes the facts below through the real spawn, steering, control, relaunch, and teardown scripts.

## Environment

- Date: 2026-12-18.
- QuarScope Harness `1.1.0-beta.23` (released 2026-12-18 as tag `v1.1.0-beta.23`), which adds the TUI positional prompt, repeatable `--add-dir`, `--allow-shell`, `--no-auto-skills`, `QUARSCOPE_LIFECYCLE_HOOK`, and the POSIX `quarscope` process title.
- `1.1.0-beta.23` is the first QuarScope Harness release containing those integration flags.
- Linux x86_64 under WSL2 (Debian), Node v22.24.0, bash 5.2.37, and tmux 3.5a installed in a private prefix.
- The live guard starts its own deterministic OpenAI-compatible test backend on loopback (`127.0.0.1`, an ephemeral port) that emits `run_command` tool calls and never contacts a vendor service; no model credentials or network access were used.
- Runs used a fresh `mktemp -d` lab, a private tmux socket, a scratch `FM_HOME`, a throwaway origin-backed git worktree, and Firstmate's fake launch/treehouse fixtures for the non-live portable regression.
- The live guard used `FM_QUARSCOPE_SIGNALS_LIVE=1 bash tests/fm-quarscope-signals-live-e2e.test.sh` with `quarscope-harness` on `PATH`.

## Verified

### Launch, data isolation, identity, and busy state

The real `fm-spawn.sh` accepted `--harness quarscope --model mock-model --effort high` for a scout task after its launch gate observed the first `quarscope-hook` lifecycle event.
The recorded task metadata held `harness=quarscope`, `model=mock-model`, `effort=high`, and a fresh `busy_gen=`.
The launch printed `notice: quarscope has no effort setting; effort=high is recorded but not passed`, and the staged command contained no `--effort` flag.
The launched TUI received the task-channel `--add-dir` grants for `state/operational-inbox`, `state/<id>.inbox`, `data/<id>`, and the code root's `.agents/skills`, plus `--allow-shell` and `--no-auto-skills`.
The TUI used a firstmate-owned `QUARSCOPE_DATA_DIR=state/<id>.quarscope-data`; that directory existed while the worker ran and the task worktree contained no `data/` directory.
A tool subprocess inside the worker ran `bin/fm-harness.sh` and wrote `quarscope` into `harness.txt`, proving both ancestry and the inherited `QUARSCOPE_HARNESS=1` marker.
The busy record moved from the `fm-spawn` seed to `turn_start` event `user-prompt-submit` with source `quarscope-hook`, then to `idle quarscope-hook` with event `stop` when the mock turn completed.
The completed turn touched `state/<id>.turn-ended`.
The tmux liveness probe read the live worker `alive` while QuarScope's `process.title` was `quarscope`, and `fm_backend_composer_state` read `empty` at idle.

Bounded output from the live guard:

```text
ok - quarscope 1.1.0-beta.23 on tmux: gated launch, model/effort metadata, harness identity, busy hooks, liveness, and clean worktree
ok - quarscope 1.1.0-beta.23 on tmux: real steering inbox read and acknowledgement through the TUI composer
ok - quarscope 1.1.0-beta.23 on tmux: one Escape cancels a running turn promptly, preserves the worker, and settles idle
ok - quarscope 1.1.0-beta.23 on tmux: /exit and deterministic relaunch restart from the brief and settle idle
ok - quarscope 1.1.0-beta.23 on tmux: teardown removes the task record, window, and isolated QuarScope data root
```

### Composer and steering

With the idle worker's terminal cursor on the TUI `❯ ` input row, the shared composer classifier read the idle pane `empty`.
Typing `draft words` into the pane read `pending`, and eleven BSpace keys returned the same composer to `empty`.
A real `fm-send.sh` steering message was written to the durable inbox and its operational doorbell was typed into the TUI composer.
The mock backend read the inbox record, moved `001.msg` into `handled/`, and wrote `steer.txt`; the turn settled `idle quarscope-hook` and the composer returned to `empty`.

### Interrupt, exit, relaunch, and teardown

An idle `fm-control.sh interrupt` sent one Escape, left the worker `alive`, and left the busy record `idle quarscope-hook`.
A steering message asking for `sleep 30` started a busy turn (`busy quarscope-hook`); one `fm-control.sh interrupt` sent Escape, the active `run_command` child was killed, no `after-sleep.txt` appeared, the worker stayed `alive`, and the hook closed the record `idle quarscope-hook`.
`fm-control.sh exit` typed `/exit` into the proven-empty composer, returned the pane to its shell (`dead` liveness), and retired the busy record.
`fm-control.sh relaunch --note ...` reused the same window endpoint, armed a fresh `busy_gen`, re-ran the brief pointer, produced the files again with `harness.txt` equal to `quarscope`, touched `turn-ended`, and left the replacement `alive` with an `empty` composer before a second `/exit`.
`fm-teardown.sh <id> --force` removed the task record, closed the window, and deleted `state/<id>.quarscope-data`.

### Portable regression

The portable guard ran without installing QuarScope:

```sh
bash tests/fm-quarscope-harness.test.sh
```

Observed output:

```text
ok - identity: native ancestry and marker beat leaked markers; anchored liveness
ok - worker-only resolution and lifecycle capabilities
ok - lifecycle hook: turn_start opens; complete and cancelled close; stale generation rejected
ok - canonical launch: isolated data root, task grants, shell/auto-skill flags, brief pointer, hook busy state
ok - launch gate requires the lifecycle turn_start event and rolls back on failure
ok - secondmate, non-tmux backend, env -i allowlist, and missing executable are refused before launch
ok - control relaunch preflight: backend, env -i allowlist, and missing executable refuse before stopping the old worker
ok - teardown removes the firstmate-owned QuarScope data root
```

The portable regression also proves the `fm-quarscope-hook.sh` receiver directly: `turn_start` opens `busy quarscope-hook`, `turn_end complete` closes `idle quarscope-hook` and touches `turn-ended`, `turn_end cancelled` closes idle without touching `turn-ended`, and a stale-generation event is rejected by the busy writer.

## Not verified

- A real local or remote model's instruction-following quality through QuarScope; the live guard used a deterministic loopback backend, and model quality belongs to the selected backend.
- Herdr or any backend other than tmux; `fm-spawn.sh` refuses QuarScope on every other backend.
- Primary or secondmate supervision, a Stop guard, watcher protocol, pre-tool protection, or session-start hook contract; QuarScope is crewmate/scout only.
- `config/launch-env-allowlist` scrubbed launches; `fm-spawn.sh` refuses QuarScope under that file until verified.
- Native slash-command skill invocation inside QuarScope; the launch uses natural language and disables automatic bundled-skill matching with `--no-auto-skills`, while the `skill` tool can load project `.agents/skills`.
- A raw launch command carrying QuarScope wiring; the launch gate is scoped to the canonical `--harness quarscope` template and a raw command carries none of the generated hook environment.
- An `exit` submitted while a turn is still busy; the guard interrupted the active turn first, and its exit command ran from an idle composer.
- A pane that cannot be closed after a failed launch gate; the portable test covers the closed and rolled-back path, and the kept-record warning path follows the shared endpoint-cleanup code but was not separately exercised here.
- Commit attribution without the spawn-owned `state/<id>.git-hooks` commit-msg strip; the worker did not commit in this run.
