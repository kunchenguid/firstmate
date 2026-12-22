# Abacus AI CLI worker adapter verification

This record backs the crewmate and scout adapter for the Abacus AI CLI (`abacusai`).
The adapter reference is [`abacusai.md`](../../.agents/skills/harness-adapters/references/harness/abacusai.md), the owned pieces are [`fm-abacusai-lib.sh`](../../bin/fm-abacusai-lib.sh) and [`fm-abacusai-exec.sh`](../../bin/fm-abacusai-exec.sh), and the portable regression is [`fm-abacusai-harness.test.sh`](../../tests/fm-abacusai-harness.test.sh).
[`fm-abacusai-signals-live-e2e.test.sh`](../../tests/fm-abacusai-signals-live-e2e.test.sh) is the opt-in credentialed guard (`FM_ABACUSAI_SIGNALS_LIVE=1`, model display name in `FM_ABACUSAI_MODEL`) that refreshes the vendor facts below through the real spawn and control plane, on tmux by default and on Herdr with `FM_ABACUSAI_BACKEND=herdr`.

## Environment

- Date: 2026-11-30.
- `ABACUS_AUTO_UPDATE=off abacusai --version` printed `Abacus.AI CLI version 2.10.23`, installed from the vendor's npm package; a newer release (2.10.25) was announced on the footer and not installed.
- macOS on arm64, with a logged-in Abacus account and the caller's ordinary environment; no run used `env -i` or any scrubbed environment.
- Runs 1 to 5 drove the real interactive CLI on a Python pseudo-terminal (140 by 45) with a small terminal renderer, the way the earlier trials did.
- The tmux runs used tmux 3.8 on a private socket per run (never the default socket) and a scratch `FM_HOME`, and went through the real `fm-spawn`, `fm-send`, `fm-control`, and `fm-teardown`.
- The Herdr runs used Herdr 0.9.5 (protocol 22) in a named `fm-lab-` session provisioned and torn down by [`fm-herdr-lab.sh`](../../bin/fm-herdr-lab.sh), never the fleet's session; every Herdr call, the spawn's own included, went through that helper's `run`, the scratch home selected Herdr with `config/backend` and the lab session with `HERDR_SESSION`, and a stub `treehouse` handed out scratch worktrees so no real pool was touched.
- Each pseudo-terminal run used a fresh `mktemp -d` directory, deleted afterwards, holding a new git repository as the working directory, a busy record armed with `bin/fm-busy-event.sh arm`, the adapter's own settings file written by `fm_abacusai_write_settings`, and a second probe settings file that logged each hook's event name, payload keys, and the names of any `CLAUDECODE` or `CLAUDE_CODE_*` variables.
- Every pseudo-terminal run launched through the adapter boundary with a leaked `CLAUDECODE=1` and an extra `CLAUDE_CODE_*` variable in the environment, and the tmux guard ran from a shell holding `CLAUDECODE=1` and `CLAUDE_CODE_ENTRYPOINT`:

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
The live guard's first check repeats the identity read on each backend (`harness.txt` held `abacusai`).
From a plain Herdr lab shell with no agent, `bin/fm-harness.sh` printed `unknown` both as launched and under `env -u CLAUDECODE`; `CLAUDECODE` was set when the lab server started, but the lab pane's environment did not hold it.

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
`fm_abacusai_interrupt_screen_verdict`, which reads idle only from the bare `❯` composer directly under the status line, read the captured screens as:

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
On Herdr, one Ctrl+C on a running turn printed `● Interrupted by user` with the bare composer under the status line, the agent stayed alive, and the busy record stayed `busy abacusai-hook`: Ctrl+C cancels like Escape and fires no hook either.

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
The probe log held `SessionStart`, `UserPromptSubmit`, nine `PostToolUse`, `Stop`, and `SessionEnd`, in that order, and the adapter's record ended `state=idle source=abacusai-hook event=session-end`.
`app/result.txt` held `Hello, World!`, `git diff --stat` showed only `app/greet.py | 2 +-`, and the idle screen read `idle`.

### Real spawn and control plane on tmux and Herdr

`FM_ABACUSAI_SIGNALS_LIVE=1 FM_ABACUSAI_MODEL='<display name>' bash tests/fm-abacusai-signals-live-e2e.test.sh` passed all six checks on tmux:

```text
ok - abacusai 2.10.23 on tmux: gated launch, pinned model, positional brief readiness, identity, and busy hooks
ok - abacusai 2.10.23 on tmux: one Escape cancels the turn and the pinned screen read closes the record
ok - abacusai 2.10.23 on tmux: fm-control exit stops the agent and retires its busy record
ok - abacusai 2.10.23 on tmux: fm-control relaunch restarts from the brief, and an unobserved finish settles idle
ok - abacusai 2.10.23 on tmux: an unknown model name refuses the spawn
ok - abacusai 2.10.23 on tmux: the workspace-trust dialog fails the launch and is never answered
```

`FM_ABACUSAI_BACKEND=herdr FM_ABACUSAI_SIGNALS_LIVE=1 FM_ABACUSAI_MODEL='<display name>' bash tests/fm-abacusai-signals-live-e2e.test.sh` passed the same six checks in a Herdr lab session:

```text
ok - abacusai 2.10.23 on herdr herdr 0.9.5: gated launch, pinned model, positional brief readiness, identity, and busy hooks
ok - abacusai 2.10.23 on herdr herdr 0.9.5: one Escape cancels the turn and the pinned screen read closes the record
ok - abacusai 2.10.23 on herdr herdr 0.9.5: fm-control exit stops the agent and retires its busy record
ok - abacusai 2.10.23 on herdr herdr 0.9.5: fm-control relaunch restarts from the brief, and an unobserved finish settles idle
ok - abacusai 2.10.23 on herdr herdr 0.9.5: an unknown model name refuses the spawn
ok - abacusai 2.10.23 on herdr herdr 0.9.5: the workspace-trust dialog fails the launch and is never answered
```

On Herdr the guard also proves the self-registration: when the spawn returned, `herdr agent get` named the pane `abacusai` and `fm_backend_agent_state herdr` read `alive`; after `fm-control exit` it read `dead`; and a refused spawn (unknown model, trust dialog) left no pane in the lab session.
The relaunch check runs `fm-control relaunch --note <text>` on the stopped task: the endpoint stays the same, a fresh busy generation is armed, `abacusai_version=` is carried over, the replacement starts from the brief, and when it finishes with nobody watching, its own `Stop` settles the record `idle abacusai-hook` and raises the turn-ended notification.
The trust step needs the project's `.abacusai/config.json` on the base branch, because the spawn resets the task copy to that base, which is also how a real project would carry it.
A direct check launched bare abacusai in a main checkout and in a linked worktree of one repository, each with that committed config, and with `--permission-mode unsupervised`, `--add-dir`, or both: every launch showed the dialog.

### Composer reads on Herdr

Herdr has no cursor row, so the shared classifier finds the composer by its shape.
The first Herdr guard run stopped at the exit check with the idle composer read `unknown`: the status line, which is the composer's top rule, carries ` • ` and a `…`-shortened path, and the titled-rule check accepted only ASCII titles.
That check now maps exactly one ` • ` title (and its `…`) to single columns, only when the pane's harness is recorded as abacusai.
Herdr's styled viewport, captured live and classified, read:

```text
idle (bare ❯):                     empty
typed draft (❯ draft text):        pending
after ctrl+u:                      empty
running (dim placeholder):         empty
```

The working placeholder on Herdr reads `❯ enter to queue · ctrl+enter to steer`, where tmux shows `ctrl+x ctrl+s to steer`; both are registered, each anchored to its row, as is the spinner's `(esc/ctrl+c to interrupt)` at the end of its row.
On tmux's styled capture the classifier read the idle composer `empty`, a typed draft `pending`, and the composer during a running turn `unknown`.

### Sample-app scenarios

Scripted scenarios on throwaway repositories from `mktemp -d` ran a scout and a local-only ship task on tmux, then on Herdr, through the real `fm-spawn`, `fm-send`, `fm-control`, `fm-captain-hold`, and `fm-teardown`.
On Herdr:

```text
scout: spawn ok after 7s; record right after spawn: busy abacusai-hook; registered agent: abacusai; liveness: alive
scout: meta: model=<display name> effort=low abacusai_version=2.10.23 backend=herdr herdr_session=<lab>
scout: busy then idle: idle abacusai-hook; result.txt: Hello, World!; 1 file changed; turn-ended marker: present
scout: idle composer: empty; draft: pending; after ctrl+u: empty
scout: fm-send rc=0; while running: record=busy abacusai-hook screen-working=yes composer=empty liveness=alive
scout: inbox handled: 001.msg
scout: forced stale busy record, then one fm-send turn: idle abacusai-hook
scout: fm-control exit: stopped; liveness: dead
scout: fm-teardown: complete; settings file removed; task record removed; workspaces=[] panes=[]
two workers: both spawned, separate panes and generations, both registered and alive; each released and settled on its own; tearing down one left the other alive
ship: commit: docs: add usage line | trailers: [] | body lines: 0; commit-msg strip hook installed
ship: fm-control exit: stopped; abacusai-exit-status=0
ship: fm-teardown before landing refused (merge into local main first); after an ff merge into the scratch project's main: complete, settings file removed
end: workspaces=[] panes=[]; abacusai processes still running: 0
```

The worker moved the steering message to `handled/` itself.
Two spawns started at the same moment for one home are serialized by Firstmate: the second refused with `this home's task set is locked by another spawn`, so the two workers were spawned one after the other and then ran together.
The tmux scenario recorded the same scout and ship facts before this one, apart from the inbox acknowledgement (the interrupt landed first) and a teardown after landing.

### A project that ships Claude Code hooks

A scratch project committed a `.claude/settings.json` with `SessionStart` and `UserPromptSubmit` command hooks that each touched a file.
An abacusai scout spawned there on Herdr, answered its prompt, and settled `idle abacusai-hook`; neither hook's file appeared.

### Long turns and background tasks

abacusai's shell tool refused a long foreground `sleep` (`Refused: sleep 25 would block this turn for 25s. Run it with run_in_background`), and in three runs a foreground wait loop moved to a background task (`◆ 1 task`) after 22 to 39 seconds, which ends the turn with `Stop`.
When that task finished, abacusai resumed on its own (`Background task "Wait for release marker" finished (exit 0)`), did the rest of the work, and replied, with no `UserPromptSubmit`.
Before the adapter's `PostToolUse` hook, that resumed turn left the record idle throughout (`stop 7` straight to `stop 8`).
With it, the record read (sequence numbers in the last field):

```text
long turn of short foreground loops: busy user-prompt-submit 5, then post-tool-use 6 to 16, then idle stop 17 at 209s
background wait, released at t=0: idle stop 23 -> t+10s busy post-tool-use 24 -> t+13s idle stop 25; resume.txt: resumed
```

A 209-second turn stayed busy throughout, with no idle reading until its `Stop`.
A resumed turn reads idle until its first tool finishes (10 seconds here), then busy until its `Stop`.

### Unreachable service

A Herdr lab session whose environment routed the CLI's HTTP(S) through a closed local port (`HTTPS_PROXY`, `HTTP_PROXY`, and `ALL_PROXY` set to `http://127.0.0.1:9`, in upper and lower case) spawned a scout with the pinned model.
The status line never named the model, so the launch gate refused after its full wait: `error: abacusai's status line never named the pinned model '<display name>'`, 79 seconds after the spawn started; the pane was closed and no task record was left.
The saved keystore's modification time and size were the same before and after.

### Saved login

The CLI keeps its login in an encrypted keystore, `~/.abacusai/keystore.enc`.
An earlier scrubbed-environment run was reported to lose the saved login, and the test host kept a `keystore.enc.unreadable` beside a newer `keystore.enc` from a later login, consistent with that report.
The cause was not reproduced, so the adapter treats `env -i` and any scrubbed environment as unsafe for the login, as a precaution.

### Portable regression

`bash tests/fm-abacusai-harness.test.sh` passed every case on macOS with bash 3.2, using sanitized copies of the screens above: identity, the launch boundary, lifecycle capabilities, launch verdicts, the interrupt read (two anchored working signals driven apart, quoted signal text, a narrow pane, truncated rows, and a typed draft, none of which read idle), the Herdr placeholder and cursorless composer, the tmux submit check (a submit to a pane recorded as abacusai reads both working signals, while the idle screen, quoted signal text, and a read with no harness named read none), the titled-rule bullet read only for a pane recorded as abacusai, the settings hooks (including a resumed turn through `PostToolUse`), Herdr self-registration, the scout launch shape with all four `--add-dir` grants, readiness from the positional brief, model refusal, the unpinned launch shape, a gate failure whose pane cannot be closed (record kept), the unverified-version warning (and none for 2.10.23), a missing executable refused before anything is typed, relaunch (fresh generation, doorbell, version, its own readiness hook), teardown removing the settings file, trust refusal, and the backend, secondmate, and `env -i` refusals.
`tests/fm-control.test.sh` covers the control plane's screen settle: one Escape, `screen=idle` closing the record as `abacusai-screen`, `unknown` for a still-running screen or an unverified version, `screen=superseded` when a `Stop` lands with the Escape, a newer busy record landing after the Escape (a late `PostToolUse`) closed idle only when a fresh screen read against the fresh sequence still reads idle, while a `UserPromptSubmit` or a non-interrupted `PostToolUse` landing between that read and the write is left busy as `screen=superseded`, `record=kept` for a record its own `Stop` already closed, and the Rewind picker closed by one more Escape.
`tests/fm-busy-state.test.sh` covers `fm-busy-event.sh apply --if-seq`, which applies the screen reading only over the sequence it read, under the writer lock.
On 2026-12-01 those four scripts also passed under bash 5.3 (control 51, abacusai 17, busy state 41, composer 56 cases).

The full suite ran on 2026-12-01 on macOS arm64 under bash 3.2, `bash bin/fm-test-run.sh --all --per-script-timeout-secs 1500 --json <file>`: 350 scripts, 56 failed, 63 skipped by their opt-in gate.
Every failing script was rerun, one at a time with `/bin/bash` and a 1500s bound, from a clean export of the branch's base, main `d03dcbc1`.
45 fail there at the same first failing case, from this host's environment (no `shellcheck` on the suite's `PATH`, local trust and process probes, bash 3.2 parsing).
10 pass on main and passed on this branch when rerun while the machine stayed awake; they had failed while it slept, which stretched several scripts past their bound.
`tests/fm-test-run.test.sh` is the one script that differs: its shard coverage guard (`bash bin/fm-test-run.sh --check-coverage`) fails under bash 3.2 in the branch's git worktree with `portable serial shards share scripts: tests/fm-pr-check-security.test.sh`, while 21 runs from fresh exports of this branch passed and the same guard passes under bash 5.3.
A `bash -x` trace shows the shared shard listing, which this branch does not change, dropping a script: `tests/fm-watch-beacon-progress.test.sh` appeared in only 17 of the 19 per-shard computations of one guard run, so one shard's packing shifted and `tests/fm-pr-check-security.test.sh` landed in two shards.
This branch adds only the two abacusai tests and their timing hints to the runner.
`tests/fm-control-relaunch.test.sh` under bash 5.3 fails its Herdr Pi relaunch case on this branch and on main alike.
`bin/fm-lint.sh` with ShellCheck 0.11.0 and actionlint 1.7.12 reports only three info findings in `tests/fm-daemon.test.sh`, identical on main; `bin/fm-doc-audience-check.sh` passes.

## Not verified

- `StopFailure`: it is wired, but no run saw abacusai emit it; the unreachable-service run never reached a turn.
- An expired or revoked login: pointing the CLI at another credential store risks the real login, so only the unreachable-service case ran.
- Whether server-side tools on Abacus models (web search, fetch, subagent starts) fire `PostToolUse` or any other hook.
- The window at the start of a resumed turn, before its first tool finishes, during which the record reads idle.
- Whether the `--add-dir` grants are needed or sufficient for unsupervised writes to the task's status file and data directory; run 1 wrote only inside its granted directory, and the Herdr scout wrote its report and moved its inbox message inside them.
- A Treehouse pool return in teardown: every live teardown called a stub `treehouse return --force`.
- Commit attribution without the spawn's commit-msg strip: every worker commit carried no trailer, with the strip installed as usual.
- Whether abacusai keeps an invisible operational-input marker in a positional prompt; the launch sends the printable doorbell instead.
- A pane narrower than the 140-column pseudo-terminal and the default tmux and Herdr sizes; the interrupt read reads such rows `unknown`, by the portable test only.
- Any abacusai version other than 2.10.23, any account other than this one, any Herdr version other than 0.9.5, any tmux version other than 3.8, and any platform other than macOS arm64.

## Standing debt

The interrupt read is a rendered-screen reading, because abacusai fires no hook when a turn is interrupted.
It lives in one named function, `fm_abacusai_interrupt_screen_verdict` in [`fm-abacusai-lib.sh`](../../bin/fm-abacusai-lib.sh), pinned to `FM_ABACUSAI_SCREEN_VERSION=2.10.23` against the `abacusai_version=` the spawn records.
It reads two independent working signals, each anchored to its row: a spinner row ending `(esc/ctrl+c to interrupt)`, and the working composer row `❯ enter to queue · <chord> to steer`.
It calls a turn idle only when neither is on screen and the row directly under the status line is the bare `❯` of an empty composer, so a layout that hides both signals reads `unknown`, not idle.
Only `bin/fm-control.sh` calls it, only after its own Escape, and only on the pinned version; on any other version, or when the read is not idle within the settle window, the record becomes `unknown`, unless the agent's own `Stop` already closed it.
The write carries `--if-seq`, so a non-busy hook event that lands after the Escape keeps its place; a newer busy event over an idle screen is checked once more: the fresh sequence is read, the screen is read again against it, and idle is written against that sequence only when the second read is still idle and no later event has landed; otherwise the newer event wins and prints `screen=superseded`.
The spawn's model confirmation also reads the status line, but it only refuses, so a changed status line stops spawns rather than misreading a worker.
Retire the debt when abacusai emits a hook for an interrupted turn, and refresh the pin only after rerunning the interrupt checks above, or the live guard, on the new version.
