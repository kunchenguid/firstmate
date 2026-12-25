# Verification: the agy (Antigravity CLI) full harness adapter

Active empirical facts for firstmate's agy adapter.
The skill tree rooted at [`.agents/skills/harness-adapters/SKILL.md`](../../.agents/skills/harness-adapters/SKILL.md) owns the operating facts through [`references/harness/agy.md`](../../.agents/skills/harness-adapters/references/harness/agy.md); this record owns how they were established and what is still unproven.

## Subject

| Field | Value |
|---|---|
| Version | `agy 1.2.0`; the send-confirmation timing below was re-measured on `agy 1.2.1` (2026-09-12) |
| Verified | 2026-09-10 |
| Binary | `/home/andpod/.local/bin/agy`, an ELF 64-bit Go-compiled single executable |
| Platform | Linux x64 (Arch, kernel 7.2.3) |
| macOS process name | `agy 1.5.20` on macOS arm64 (2026-12-02): `/opt/homebrew/bin/agy` launches a process that `ps -axo pid,comm` reports as `antigravity`; any other macOS result is named as such in its own section |
| Backend | Herdr, in an isolated non-`default` lab session (`fm-lab-firstmate-agy-ad-*` via `bin/fm-herdr-lab.sh`); the live `default` session was unchanged throughout |

Every command below ran inside the disposable firstmate task worktree or the named Herdr lab session.
No captain fleet state was touched.

## Detection: ancestry only, no marker

```
$ agy --version
1.2.0
```

A live TUI's `/proc/<pid>/environ` carries no `AGY_*` or `ANTIGRAVITY_*` variable.
It does carry `AGENT=1` and `CLAUDECODE=1`, both inherited from the launching environment, so neither is an agy identity and neither is promoted to a marker.
Herdr's `pane process-info` for the same pane reports the foreground process as `name=agy` with `argv=["agy", ...]`, and `ps -o comm=` reports `agy`.
On macOS, agy 1.5.20 installed through Homebrew runs as a process that `ps -axo pid,comm` reports as `antigravity`.
`bin/fm-harness.sh` matches the anchored process names `agy` and `antigravity`, and the spawn clears `CLAUDECODE`, `PI_CODING_AGENT`, `GROK_AGENT`, and `FM_PI_HARNESS` at the launch boundary.
`tests/fm-agy-harness.test.sh` pins the anchored match, the rejection of unrelated names containing the fragment, and that an inherited `CLAUDECODE` never outranks a real `agy` ancestor once the spawn clears it.

### The antigravity binary name and the sandbox init (2026-11-12, agy 1.5.6 via mise, Linux x64)

A mise install ships the executable as `antigravity-cli/<ver>/antigravity`, with `agy` a symlink to it.
Linux names a process after the file name it was executed by, so the same binary reports a different process name depending on how it was started: `agy` through the symlink, `antigravity` through the real file name.

```
$ ls -l ~/.local/share/mise/installs/antigravity-cli/1.5.6/
agy -> antigravity
antigravity
$ ps -o comm=,args= -p <pid>    # started as .../antigravity-cli/latest/agy
agy             /home/<user>/.local/share/mise/installs/antigravity-cli/latest/agy
$ ps -o comm=,args= -p <pid>    # started as .../antigravity-cli/1.5.6/antigravity
antigravity     /home/<user>/.local/share/mise/installs/antigravity-cli/1.5.6/antigravity
```

The binary's Linux command sandbox re-executes its jail init through `/proc/self/exe` (the binary carries the `exec /proc/self/exe: %v` error string beside its `jail.Linux` configuration), and the kernel names such a process `exe` while argv[0] keeps the antigravity binary path.
`exe` is generic, so that name alone does not identify agy.
One rule, owned by `bin/fm-agy-process-lib.sh` and used by `bin/fm-harness.sh`, `bin/fm-session-lock-lib.sh`, `bin/fm-agent-process-lib.sh`, and `bin/backends/tmux.sh`: process name `agy` or `antigravity` is agy; process name `exe` is agy only when argv[0] has the basename `agy` or sits under a path component named exactly `antigravity-cli`.
A bare `exe` with no argv[0] is never agy.
The session lock does not anchor on an `exe` init while an `agy` or `antigravity` process is its direct parent; it anchors on that parent, the pid it used before `exe` was recognized, and falls back to the init only when no agy parent is visible.
`tests/fm-agy-harness.test.sh` pins these shapes and the rejection of unrelated `exe` and `antigravityd` processes.

### The sandbox init observed live (2026-12-08, agy 1.5.25, Linux x64)

Real agy run with `--sandbox --print`, from a mise-shaped install path containing a space and again through a symlink to `/usr/bin/agy`, executing a tool command that printed its own process chain:

```
45 comm=bash argv0=bash
1  comm=exe  argv0=<tmp>/home/John Doe/.local/share/mise/installs/antigravity-cli/1.5.25/antigravity.<n>.old
```

With `--sandbox`, the tool command runs in a PID namespace whose pid 1 is the jail init: process name `exe`, argv[0] the resolved binary path (`/usr/bin/agy` when started through that symlink), and no `agy` or `antigravity` parent visible from inside.
`bin/fm-harness.sh` run from that command prints `agy`.
Without `--sandbox`, the tool command's ancestor is the `antigravity` process itself and no `exe` init appears.
Whether one init serves a whole session or a single command was not measured.

Known limitation: the session-lock walk from inside a sandboxed command has only the init to anchor on, so it prints the namespace-local pid `1`.
That pid names a different process outside the namespace, so a lock written from inside a sandboxed command would record a pid that host-side readers resolve to the host's init.
The walk-past-`exe` rule above applies only where an agy parent is visible, which this sandbox shape never offers.
The `.<n>.old` suffix is agy's self-update renaming the running binary; the argv[0] still sits under `antigravity-cli`.
This limitation predates the argv[0] rule: in the `/usr/bin/agy` run the walk anchored on pid `1` before the rule existed, and the rule extends the same anchor to an install under a path containing a space, where the walk previously found no harness at all.
Handling a namespace-local anchor differently is not implemented.

## Launch: positional prompt-interactive with auto-submit

```
$ agy --prompt-interactive "Reply with exactly AGY_LIVE_PROBE_OK and nothing else" --model gemini-3.8-flash-low --effort low --dangerously-skip-permissions
```

The brief submitted itself with no extra Enter, the turn ran, and the reply rendered in the pane.
A second launch into the same directory answered a fresh prompt the same way, so the shape is repeatable, not a first-run accident.
The footer rendered `Gemini 3.8 Flash · low`, proving both flags were accepted together.

## Trust dialog: pre-registered before launch, gated on a busy turn as the backstop

A first launch in a fresh worktree shows this dialog:

```
Accessing workspace:

/home/andpod/.treehouse/firstmate-7bab20/1/firstmate/agy-probe-tmp

Do you trust the contents of this project?

Antigravity CLI requires permission to read, edit, and execute files here.

> Yes, I trust this folder
  No, exit
```
`agy --help` (1.2.0) lists no trust flag or pre-registration command, but agy honours a `trustedWorkspaces` entry written to `~/.gemini/antigravity-cli/settings.json` ahead of launch.
Verified under a throwaway `HOME` holding a copy of `~/.gemini` (the real settings file was never written): a folder appended to that array by hand launched `--prompt-interactive` straight into its turn and rendered the reply with no dialog, while an unregistered sibling folder launched the same way parked on the dialog.
agy compares the pane's logical working directory, not its resolved path: a symlinked cwd whose real path alone was registered still parked on the dialog, so `bin/fm-agy-trust.sh` records both the logical path and its resolved form when they differ.
`bin/fm-spawn.sh` runs that helper before launch at the same point it pre-registers claude trust; the helper applies the same structural scope test (a linked worktree of the spawning project, never a primary checkout, a subdirectory, a plain directory, or the home directory), preserves every other key in the store, and writes atomically with a fingerprint check.
A failed registration is a stderr warning rather than a refusal, because agy's dialog preselects the safe answer and the gate below can answer it.
Two supervised Herdr runs in treehouse worktrees completed file-writing turns while the dialog was still unanswered at observation time (worker file and `done:` status line both verified on disk before Enter was ever sent to those panes).
Isolated runs in untrusted `/tmp` directories never reached the workspace until Enter: the turn spun through exploratory tool calls in agy's own scratch directory instead, and only the queued prompt ran after the answer.
One run left unanswered for several minutes wrote its file to agy's scratch directory instead of the workspace once finally answered.
The mechanism behind the difference was not established; path, backend, and latency were all varied across runs without isolating a single cause.
The spawn therefore does not depend on it: after pre-registration, `bin/fm-spawn.sh` runs a post-launch readiness gate (`agy_wait_for_working`) in the rovo/kimi launch-then-confirm shape as the backstop.
It polls the pane capture, answers the dialog with a single Enter the first time the `Do you trust the contents of this project?` text renders, and reports success only once `fm_busy_classify` returns a busy verdict for the pane (Herdr's native `working` status or the pinned `esc to cancel` status row).
Because Herdr's native `working` verdict is known to coexist with an unanswered dialog, the gate is strict about order: a busy verdict counts as ready only when the worktree was pre-registered before launch or the dialog has already been seen and answered; on an unregistered path it keeps polling for the dialog instead of accepting the early busy verdict.
When the brief cannot be confirmed to run within the window (an answered dialog never turns busy, a pre-trusted pane never turns busy, or an unregistered pane never shows the dialog), the spawn fails, records `failed:` in the task status, and closes the endpoint so no orphan worker survives outside task control.
`tests/fm-agy-harness.test.sh` covers the helper's registration and scope refusals against a throwaway store, and drives a fake pane whose dialog decision reads the store the spawn just wrote: the pre-trusted launch with no dialog, a dialog that renders anyway answered exactly once, the premature busy verdict on an unregistered path waiting for the dialog, and both fail-and-close paths.

## Model and effort

```
$ agy models
Fetching available models...
gemini-3.8-flash-high	Gemini 3.8 Flash (High)
gemini-3.8-flash-medium	Gemini 3.8 Flash (Medium)
gemini-3.8-flash-low	Gemini 3.8 Flash (Low)
...
```

`agy --help` documents `--effort` as `low|medium|high` and `--model` as the model for the session.
The bare `gemini-3.8-flash` id from this home's previous config is not listed; only the suffixed `-high`, `-medium`, and `-low` variants are.
`bin/fm-spawn.sh`'s `agy_model_validate` refuses a requested id a reachable `agy models` listing omits, and launches unvalidated with a stderr notice when the listing is unreachable.
The listing is a remote fetch (`Fetching available models...`), so the probe runs with stdin detached under the shared hard bound from `bin/fm-timeout-lib.sh` (15 seconds by default, `FM_AGY_MODELS_TIMEOUT`; a non-positive or non-numeric value clamps back to that default); a stalled fetch or a sign-in prompt is cut off and falls through to the unvalidated launch instead of blocking the spawn before any pane exists.
Print mode (`agy -p "Reply with exactly: AGY_PRINT_PROBE_OK" --model gemini-3.8-flash-low`) returned the exact reply with exit 0 in about 8 seconds, proving the credential path without a pane.

## Busy state: the pinned status row, unknown on absence

Mid-turn the pane rendered the status row and a spinner line at once:

```
⣯  Generating...
└ Tip: When reviewing a file edit, press f to see the full diff.
...
esc to cancel                                                           Gemini 3.8 Flash · low
```

The completed turn showed the reply, then the idle composer:

```
>
──────────────────────────────────────────────────────────────────────────────
? for shortcuts                                                         Gemini 3.8 Flash · low
```

`fm_busy_agy_tail_busy` and the delivery guard in `bin/fm-composer-lib.sh` match the `esc to cancel` token alone: the TUI pins that status row to the bottom of the pane for the whole turn, and the idle row replaces it with `? for shortcuts`.
The `Generating...` spinner word is deliberately not a signal: it is a free-floating output line, so ordinary worker output such as `Generating report...` would otherwise classify an idle worker as busy or acknowledge a submit that did not land.
No busy phase without the status row was observed live; every captured mid-turn frame carried it.
`fm_busy_classify` reports `unknown agy-regex` when the token is absent, because a long turn can scroll the marker out of the captured tail.
The signature is hardcoded with no environment override, so a stray variable can never change worker-state classification.
Herdr's own registry agreed throughout: `agent get` reported `agent_status=working` mid-turn and `idle` after, so on Herdr the native verdict carries busy with no new code.

## Orca startup and busy reads

For agy on Orca, the readiness gate and the busy classifier read the rendered frame.
Orca's accumulated output stream can omit the pinned footer, and a screen request with `source=screen-unavailable` cannot establish readiness or busy state.
On 2026-12-02, a live capture comparison on macOS with Orca 1.4.286 and agy 1.5.22 showed `esc to cancel` on the rendered screen during a busy turn and `? for shortcuts` when idle.
Neither footer was present in the corresponding accumulated output.

```sh
orca terminal read --terminal "$terminal" --screen --json
orca terminal read --terminal "$terminal" --limit 2000 --json
```

The first command returned `result.terminal.source=screen` with the footer in `result.terminal.tail`.
The second returned `result.terminal.source=stream` with no footer and `truncated=false`.
The portable regression runs the real `bin/fm-spawn.sh` with a fake Orca CLI and passes the stream to `fm_busy_classify` as the supervisor does.
It verifies that a footer present only in the rendered frame confirms startup and classifies busy, and that a fallback stream carrying a busy footer is refused by both paths.

```text
$ bash tests/fm-spawn-orca-worktree.test.sh
ok - agy on Orca: spawn and busy classification require a rendered screen
```

## Interrupt and exit

A single `Escape` sent mid-turn through `herdr pane send-keys` cancelled it and printed this row, with the composer back at idle and no repolluted text:

```
  ⎿  Interrupted · What should Antigravity CLI do instead?
```

Sending `/quit` plus Enter exited the process; the pane closed under the `exec` launch, and Herdr reported the pane gone.
`bin/fm-control-lib.sh` records `Escape` once, no clear key, no ack source, and `/quit` for agy.

## Backend liveness: Herdr recognizes agy, tmux names it

```
$ herdr agent get w2:p1 --session fm-lab-firstmate-agy-ad-1599574-8823
{"result":{"agent":{"agent":"agy","agent_status":"idle",...,"agent_session":{"agent":"agy","kind":"id","source":"herdr:antigravity_cli",...}}}}
```

Herdr tracks agy natively (`antigravity-cli` integration, detected as `agent=agy`), so `fm_backend_herdr_pane_agent_state` returns `live` for every registered agy status and no exit-detection hardening was needed.
The tmux adapter classifies the anchored process names `agy` and `antigravity` as `agent` through the shared name vocabulary in `bin/fm-agent-process-lib.sh`, the muse/omp precedent for short bare-word names; `exe` reads as `agent` only with the argv[0] evidence above.
agy is included in the session-lock name vocabulary in `bin/fm-session-lock-lib.sh` (`FM_HARNESS_RE` and `FM_HARNESS_NAMES`), recognizing an agy ancestor process as a verified session-lock holder.

## Composer: unknown by design

Byte-level capture of the idle pane shows a bare unstyled `>` between two full-width `─` rules, with an unstyled `? for shortcuts` cell and a dim (`SGR 2`) model cell in the status row below.
The shared classifier reads that bare `>` as `unknown` under the dead-shell rule, never `empty`.
Steering still confirms delivery: the Herdr submit core leads with the native `idle`-to-`working` transition, which agy performs, and the delivery footer regex covers the tmux path.
agy renders the busy footer late for that confirm loop - about 1.5 s after Enter for a short steer and 4-5 s for a realistic longer brief, measured live on `agy 1.2.1` (2026-09-12) against the shared budget's 3 x 0.4 s - so `bin/fm-send.sh` gives agy typed targets a longer default submit-confirm budget (20 retries, about 8 s at the default cadence); an explicit `FM_SEND_RETRIES` still wins and every other harness keeps the shared 3-retry default.
`tests/fm-send-agy-confirm.test.sh` pins the raised default and `tests/fm-agy-harness.test.sh` pins the Herdr transition path.
This is the cursor precedent, not a gap to patch in shared code.

## Supervised task: spawn, steer, relaunch, and exit through the new path

A trivial scout ran end to end through `bin/fm-spawn.sh --harness agy` against the same isolated lab session: `spawned agy-e2e1 harness=agy kind=scout` with a treehouse-provisioned worktree, `--model gemini-3.8-flash-low`, and `--effort low` all recorded in task metadata.
The worker wrote its worktree file and appended `done: agy e2e turn complete` to its status file, which lives outside the worktree, proving prompt processing, tool execution, outside-workspace file access, and a new completion event.
Durable steering held: a `bin/fm-send.sh` message landed in the task inbox, the worker appended the steered lines to both files, and its inbox record moved to `handled/`.
Same-copy relaunch held: `bin/fm-control.sh relaunch --note` replaced the worker in place on the identical worktree, model, and effort, the replacement verified both prior lines intact and appended `relaunched: done`.
Exit held: `bin/fm-control.sh exit` stopped the worker, the registry returned `agent_not_found`, and the pane remained a lone shell in the worktree with all work intact.
No automatic quota failover was exercised or claimed; every handoff above was an explicit supervised relaunch.

## Primary and secondmate integration

Primary and persistent secondmate execution is verified through native `.agents/hooks.json` integration.
Session-open digest injection is implemented by `bin/fm-sessionstart-agy.sh` on the `SessionStart` event.
PreToolUse seatbelts enforce execution safety through `bin/fm-arm-pretool-check.sh --agy`, `bin/fm-cd-pretool-check.sh --agy`, and `bin/fm-subagent-pretool-check.sh --agy`.
In primary and secondmate homes, watcher commands are classified by the shared arm-command policy, `cd` commands are denied in favor of absolute paths or `cwd`, and subagent invocations (`invoke_subagent`, `define_subagent`) are denied while inspection tools (`manage_subagents`, `manage_task`) remain permitted.
See the [Antigravity supervision protocol](../supervision-protocols/agy.md) for the Stop-hook handoff.
Session lock verification recognizes `agy` process ancestry via `bin/fm-session-lock-lib.sh`.

## Interactive background supervision

On 2026-11-30, `agy --version` printed `1.5.20` on macOS.
In tmux, `agy --dangerously-skip-permissions` ran against a throwaway home opted in with `config/agy-async`, one registered custom check, and an empty fleet.
Running `bin/fm-agy-rewake.sh register` in the registration turn enabled the wake channel, and the CLI returned to the `? for shortcuts` idle footer with the watcher still running.
A new message received a reply in 4 seconds.
A custom-check event woke the conversation, which ran `bin/fm-wake-drain.sh` and its generated acknowledgement before the next background cycle started.
Closing agy stopped the rewaker and its watcher arm.
A separate direct `agy agentapi send-message` probe without the tool-provided credential returned `rpc error: code = Unauthenticated desc = unauthenticated: missing CSRF token`.

Refresh both the default synchronous park and the opt-in interactive background path with this prompt-submitting guard:

```sh
FM_AGY_PRIMARY_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-agy-primary-live-e2e.test.sh
```

When agy requires its signed-in user home, also set `FM_AGY_LIVE_USE_LOGIN_HOME=1`.
The guard supplies workspace trust through session-only settings and runs the Firstmate hooks in temporary project homes.
On macOS with agy 1.5.20, running the guard with that option printed `ok - agy 1.5.20 live: background supervision leaves the composer idle, accepts typing, and delivers a watcher wake`.

## Launch text limit (2026-12-25, agy 1.6.4, macOS arm64)

Live measurements against `agy 1.6.4` on macOS arm64 established a hard 192,000 UTF-8 byte ceiling on the formatted user message stored in the conversation transcript.
In print mode (`agy --print "<prompt>" --model gemini-4-carbon-low --effort low`), agy wraps the prompt in `<USER_REQUEST>`, `<ADDITIONAL_METADATA>`, and an optional `<USER_SETTINGS_CHANGE>` envelope totaling 417 UTF-8 bytes for `Gemini Carbon (Low)` and up to 424 bytes for the longest model display name listed by `agy models`.
An ASCII prompt of 191,583 bytes (192,000 formatted bytes) stayed intact with no truncation, while 191,584 ASCII bytes truncated 1 byte from `</USER_SETTINGS_CHANGE>` and 191,986 ASCII bytes truncated the prompt tail itself (`<truncated 403 bytes>`).
A multi-byte UTF-8 prompt of 70,094 three-byte `中` characters (210,094 UTF-8 bytes) truncated at 191,998 UTF-8 bytes (64,062 characters, `<truncated 18513 bytes>`), proving that agy counts UTF-8 bytes rather than characters and backs up to a code-point boundary.
In interactive launch mode (`agy --prompt-interactive "$(bin/fm-operational-input.sh encode launch-brief < <file>)"`), a 228,640-byte encoded brief with a trailing marker at byte 228,609 rendered full in the terminal while the transcript silently cut at byte 192,000 (`<truncated 37053 bytes>`) and the model reported the marker absent with exit 0.

`bin/fm-launch-text-lib.sh` is the single owner of the enforced 191,000 UTF-8 byte limit (`FM_AGY_LAUNCH_TEXT_LIMIT_BYTES=191000`), reserving 1,000 bytes for agy's internal wrapper so neither the prompt nor its closing tags are ever cut.
`bin/fm-spawn.sh` refuses an encoded agy launch brief over 191,000 UTF-8 bytes before pane creation, and `bin/fm-control.sh relaunch` runs the same check before stopping the running agent and restores the prior brief on refusal.
Because `bin/fm-brief-notes-lib.sh` places each relaunch's newest progress note first and archives earlier notes under `data/<id>/brief-notes/`, ordinary relaunched briefs stay well under the limit and no disk-pointer fallback is carried.

```sh
bin/fm-test-run.sh tests/fm-agy-harness.test.sh tests/fm-control-relaunch.test.sh
```

## What is still unproven

The unauthenticated failure mode was never observed; this host's agy runs signed in, so any auth prompt is a fail-loud credential blocker, not a handled dialog.
No slash-skill invocation form was verified, so skill invocation stays natural language.
`--continue` and `--conversation` resume were never exercised; recovery uses deterministic relaunch from the brief on disk.

## Refreshing this record

Run the portable suite and the live guard after any agy upgrade, because the process name, marker set, trust dialog text, and rendered busy/interrupt text are all vendor-controlled surfaces that the spawn gate and the busy fallback match verbatim:

```
bin/fm-test-run.sh tests/fm-agy-harness.test.sh
FM_AGY_SIGNALS_LIVE=1 bin/fm-test-run.sh tests/fm-agy-signals-live-e2e.test.sh
```
