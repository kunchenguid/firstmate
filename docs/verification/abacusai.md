# Abacus AI CLI worker adapter verification

This record backs the crewmate and scout adapter for the Abacus AI CLI (`abacusai`).
The adapter reference is [`abacusai.md`](../../.agents/skills/harness-adapters/references/harness/abacusai.md), the owned pieces are [`fm-abacusai-lib.sh`](../../bin/fm-abacusai-lib.sh) and [`fm-abacusai-exec.sh`](../../bin/fm-abacusai-exec.sh), and the portable regression is [`fm-abacusai-harness.test.sh`](../../tests/fm-abacusai-harness.test.sh).
[`fm-abacusai-signals-live-e2e.test.sh`](../../tests/fm-abacusai-signals-live-e2e.test.sh) is the opt-in credentialed guard (`FM_ABACUSAI_SIGNALS_LIVE=1`, model display name in `FM_ABACUSAI_MODEL`) that refreshes the vendor facts below through the real spawn and control plane on tmux.

## Environment

- Date: 2026-11-30.
- `ABACUS_AUTO_UPDATE=off abacusai --version` printed `Abacus.AI CLI version 2.10.23`, installed from the vendor's npm package; a newer release was announced on the footer and not installed.
- macOS on arm64, with a logged-in Abacus account and the caller's ordinary environment; no run used `env -i` or any scrubbed environment.
- Runs 1 to 5 drove the real interactive CLI on a Python pseudo-terminal (140 by 45) with a small terminal renderer, the way the earlier trials did.
- The tmux runs used tmux 3.8 on a private socket per run (never the default socket) and a scratch `FM_HOME`, and went through the real `fm-spawn`, `fm-send`, `fm-control`, and `fm-teardown`; Herdr lifecycle was out of scope.
- Each pseudo-terminal run used a fresh `mktemp -d` directory, deleted afterwards, holding a new git repository as the working directory, a busy record armed with `bin/fm-busy-event.sh arm`, the adapter's own settings file written by `fm_abacusai_write_settings`, and a second probe settings file that logged each hook's event name, payload keys, and the names of any `CLAUDECODE` or `CLAUDE_CODE_*` variables.
- Every run launched through the adapter boundary with a leaked `CLAUDECODE=1` and an extra `CLAUDE_CODE_*` variable in the environment:

```text
bin/fm-abacusai-exec.sh "$(command -v abacusai)" --permission-mode unsupervised \
  --settings <scratch>/state/w1.abacusai-settings.json --settings <scratch>/probe-settings.json \
  --add-dir <scratch>/out --model "<display name>" "<prompt>"
```

`<display name>` was a model listed by the `/model` picker, and `<prompt>` was a one-line instruction per run.

## Verified

### Hooks, launch readiness, and the busy record

Run 1 asked for one shell command and the reply `done`, through the positional prompt.
The probe log recorded, in order:

```text
{"event":"SessionStart","claude_names":[],"orchestrator":"false","auto_update":"off","ppid_comm":".../.abacusai/versions/2.10.23/abacusai"}
{"event":"UserPromptSubmit","claude_names":[],"orchestrator":"false","auto_update":"off",...}
{"event":"Stop","claude_names":[],...}
{"event":"SessionEnd","reason":"prompt_input_exit","claude_names":[],...}
```

The adapter's busy record moved from the spawn seed through each hook and ended:

```text
v1 gen=<gen> seq=4 state=idle source=abacusai-hook event=session-end ts=<ts>
```

`state/w1.turn-ended` was present after `Stop`.
The positional prompt was submitted about 4 seconds after launch, and `SessionStart` fired with it, not before, so launch readiness is the brief's own `UserPromptSubmit`.
The status line named the pinned model from about 4 seconds on; before that it showed only the working directory (`──── <cwd>`).
After `Stop`, the spinner row stayed on screen for about 3 more seconds before the idle composer drew.

### Process identity and the leaked Claude marker

Run 1's shell command ran `bin/fm-harness.sh` and `bin/fm-harness.sh ancestry` from the agent's own tool process, and listed the tool's `CLAUDE*` variable names:

```text
abacusai
comm abacusai
CLAUDE_EFFORT
CLAUDE_PID
```

No hook and no tool process saw `CLAUDECODE` or any `CLAUDE_CODE_*` variable, although both were set in the launching environment.
`CLAUDE_EFFORT` and `CLAUDE_PID` pass through untouched; neither is a harness marker.
Every hook's parent process was `~/.abacusai/versions/2.10.23/abacusai`, and the hook environment carried `ABACUS_ORCHESTRATOR_MODE=false` and `ABACUS_AUTO_UPDATE=off`.

### Model confirmation and the silent fallback

Run 2 passed `--model no-such-model-name`.
At 2.3 seconds, before any turn, the screen printed:

```text
● Model "no-such-model-name" not found. Using default: ROUTE_LLM.
──────── RouteLLM • <cwd>
```

The session continued on the router and answered the prompt; nothing failed.
`fm_abacusai_launch_verdict` read that screen as `model-fallback` for the pinned name, and run 1's working screen as `ready <display name>` for its pinned name and `model-mismatch <display name>` for any other.
With orchestrator mode off, no `Orchestrator:` banner rendered in any run.
The `SessionStart` payload carried a `model` field in runs 1 and 2 (an internal id such as `ROUTE_LLM`), while an earlier trial saw it absent, so the adapter does not rely on it.

### Interrupt and the version-pinned screen read

Run 3 had the agent run a foreground `until [ -f <scratch>/out/flag ]; do sleep 1; done` and sent one Escape while it ran.
The probe log held `SessionStart` and `UserPromptSubmit`, then nothing until `SessionEnd` at the later `/exit`: the interrupt fired no `Stop`, `StopFailure`, `PostToolUse`, or `PostToolUseFailure`.
`fm_abacusai_interrupt_screen_verdict` read the captured screens as:

```text
working: working
after-0.5: idle
after-2: idle
after-6: idle
after-16: idle
rewind: prompt
rewind-closed: idle
```

The screen 0.5 seconds after the Escape showed `◌ 1 abandoned`, `● Interrupted by user`, the model status line, and an empty `❯` composer.
Two more Escapes on the idle composer opened ` Rewind to an earlier point` with the footer ` ↑/↓ select · Enter choose · Esc cancel`, and one Escape closed it.

### Workspace trust

Run 4 started in a repository whose `.abacusai/config.json` held one `SessionStart` hook, with `--permission-mode unsupervised`.
At 1.8 seconds the dialog rendered:

```text
│  Only trust folders whose files you wrote or reviewed.
◆  Trust the files in this folder?
│  ○ Yes, trust this folder
│  ● No, exit
│  ↑/↓ to navigate • Enter: confirm
```

No key was sent and the process was terminated.
Neither the project's hook nor any `--settings` hook ran, the busy record stayed at the spawn seed (`state=busy source=fm-spawn`), `fm_abacusai_launch_verdict` read `trust-dialog`, and `~/.abacusai/trusted-workspaces.json` gained no entry for the folder.

### A task in a sample app

Run 5 used a throwaway sample app, a two-file `app/` holding a README and a `greet.py` that printed `Helo, <name>`, committed in the scratch repository.
The positional prompt was `Read <scratch>/brief.md and follow it exactly.`, the same file-pointer shape the spawn's doorbell uses, and the brief asked the agent to fix the script, run it, write the output to `app/result.txt`, and not commit.
The status line named the pinned model 2 seconds after launch, where `fm_abacusai_launch_verdict` read `ready <display name>` and the interrupt read `working`.
The probe log held `SessionStart`, `UserPromptSubmit`, nine `PostToolUse`, `Stop`, and `SessionEnd`, and the adapter's record ended `state=idle source=abacusai-hook event=session-end`.
`app/result.txt` held `Hello, World!`, `git diff --stat` showed only `app/greet.py | 2 +-`, and the idle screen read `idle`.

### Real spawn and control plane on tmux

`FM_ABACUSAI_SIGNALS_LIVE=1 FM_ABACUSAI_MODEL='<display name>' bash tests/fm-abacusai-signals-live-e2e.test.sh` passed all five checks:

```text
ok - abacusai Abacus.AI CLI version 2.10.23: gated launch, pinned model, positional brief readiness, identity, and busy hooks
ok - abacusai Abacus.AI CLI version 2.10.23: one Escape cancels the turn and the pinned screen read closes the record
ok - abacusai Abacus.AI CLI version 2.10.23: fm-control exit stops the agent and retires its busy record
ok - abacusai Abacus.AI CLI version 2.10.23: an unknown model name refuses the spawn
ok - abacusai Abacus.AI CLI version 2.10.23: the workspace-trust dialog fails the launch and is never answered
```

The guard's spawn reads the real pane through its launch gate, so the trust step needs the project's `.abacusai/config.json` on the base branch: the spawn resets the task copy to that base, which is also how a real project would carry it.
With the config there, the dialog rendered in the linked task worktree, the gate failed with the trust detail, the project's hook did not run, and `~/.abacusai/trusted-workspaces.json` kept the same entries.
A direct check launched bare abacusai in a main checkout and in a linked worktree of one repository, each with that committed config, and with `--permission-mode unsupervised`, `--add-dir`, or both: every launch showed the dialog.

A sample-app scenario then ran a scout and a local-only ship task on a throwaway repository holding `app/greet.py` (printing `Helo, <name>`) and its README:

```text
scout: spawn ok after 7s; record right after spawn: busy abacusai-hook
scout: meta: model=<display name> effort=low abacusai_version=2.10.23
scout: status line: <display name> • <cwd>
scout: busy then idle: idle abacusai-hook; result.txt: Hello, World!; diff: 1 file changed; turn-ended marker: present
scout: idle composer: empty
scout: fm-send rc=0; while running: record=busy abacusai-hook screen-working=yes
scout: fm-control interrupt: verified=agent-alive cancel=unconfirmed screen=idle; record: idle abacusai-screen; screen: ● Interrupted by user
scout: fm-control exit: stopped; agent: dead
scout: fm-teardown: complete; settings file removed; task record removed; windows left: none
ship: spawn ok; record right after spawn: busy abacusai-hook; busy then idle: idle abacusai-hook
ship: commit: docs: add usage line | trailers: (none)
ship: fm-control exit: stopped
ship: fm-teardown refused: the commit is not merged into local main
cleanup: private server stopped; abacusai processes still running: 0
```

On tmux's styled capture the shared composer classifier read the idle composer `empty`, a typed draft `pending`, and the composer during a running turn `unknown`.
`fm-send` delivered its doorbell and the steer started a turn; the worker had not yet moved the inbox message when the interrupt landed.
The ship's teardown refusal is Firstmate's unlanded-work rule, not an adapter fault, and the scout teardown used the spawn fixture's no-op `treehouse`, because these scratch worktrees are not Treehouse pool slots.

### Portable regression

`bash tests/fm-abacusai-harness.test.sh` passed every case on macOS with bash 3.2, using sanitized copies of the screens above: identity, the launch boundary, lifecycle capabilities, launch verdicts, the interrupt read with its two working signals driven apart, the settings hooks, Herdr self-registration, the scout launch shape, readiness from the positional brief, model refusal, trust refusal, and the backend, secondmate, and `env -i` refusals.
`tests/fm-control.test.sh` covers the control plane's screen settle: one Escape, `screen=idle` closing the record as `abacusai-screen`, and `unknown` for a still-running screen or an unverified version.

## Not verified

- Anything on Herdr: self-registration through `herdr pane report-agent`, Herdr's liveness reading of an `abacusai` pane, and its composer read.
- The worker acknowledging a steering message by moving it to `handled/`; the scenario interrupted it first.
- A Treehouse pool return in teardown, and a ship teardown after its branch lands.
- `StopFailure`: no error turn occurred.
- Whether the `--add-dir` grants are needed or sufficient for unsupervised writes to the task's status file and data directory; run 1 wrote only inside its granted directory.
- A turn that the agent resumes on its own when a background task exits, which may run without `UserPromptSubmit`.
- Commit attribution without the spawn's commit-msg strip: the one worker commit carried no trailer, with the strip installed as usual.
- Whether abacusai keeps an invisible operational-input marker in a positional prompt; the launch sends the printable doorbell instead.
- Any version other than 2.10.23.

## Standing debt

The interrupt read is a rendered-screen reading, because abacusai fires no hook when a turn is interrupted.
It lives in one named function, `fm_abacusai_interrupt_screen_verdict` in [`fm-abacusai-lib.sh`](../../bin/fm-abacusai-lib.sh), pinned to `FM_ABACUSAI_SCREEN_VERSION=2.10.23` against the `abacusai_version=` the spawn records.
It reads two independent working signals, the spinner row's `(esc/ctrl+c to interrupt)` and the working composer's `enter to queue · ctrl+x ctrl+s to steer`, and calls a turn idle only when neither is on screen and the model status line is.
Only `bin/fm-control.sh` calls it, only after its own Escape, and only on the pinned version; on any other version, or when the read is not idle within the settle window, the record becomes `unknown`.
The spawn's model confirmation also reads the status line, but it only refuses, so a changed status line stops spawns rather than misreading a worker.
Retire the debt when abacusai emits a hook for an interrupted turn, and refresh the pin only after rerunning the interrupt checks above, or the live guard, on the new version.
