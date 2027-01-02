# hc runtime backend

hc is an experimental session-provider backend for herdr-core, the terminal core under Herdr.app.
It provides task terminals while Treehouse continues to provide git worktrees, the same split tmux uses.
herdr-core is not Herdr 1: the `herdr` backend ([`herdr-backend.md`](herdr-backend.md)) talks to the `herdr` multiplexer, and the two share no socket, id space, or CLI.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared selection and metadata semantics.
This page owns operator setup and supported limits; the adapter header in `bin/backends/hc.sh` explains implementation decisions.
[`verification/runtime-backends.md`](verification/runtime-backends.md#hc) records what was exercised against a real core.

## Setup

Prerequisites:

- Herdr Core at version 0.1.14 or later, self-identifying as `hc x.y.z`, and a core speaking protocol generation 1.
  Binary resolution uses an executable `FM_HC_BIN` override first, then `herdr-core` on `PATH`, then the `hc` alias.
  `hc` starts its own core on first use.
  [`bin/fm-install-hc.sh`](../bin/fm-install-hc.sh) owns installation usage and the checksum-verified release pin; updates remain operator-run.
- `jq` for JSON responses.
- The universal harness and toolchain requirements in [`configuration.md`](configuration.md#toolchain).

Select hc explicitly with local `config/backend` containing `hc`, `FM_BACKEND=hc` for one launch, or an explicit request to Firstmate.
An explicit setting always wins; see "Runtime auto-detection" below for when hc is also selected automatically.

The core a task lands on is the one `HC_SESSION` names when the task is spawned, or hc's `default` session when it is unset.
The Herdr app shows the terminals of the session it bound at launch, `default` unless the app was started with a different `HC_SESSION`.

### Opt-in primary startup after boot

Follow the [shared Linux primary boot service setup](herdr-backend.md#opt-in-primary-startup-after-boot).
For hc, the session argument selects the core and overrides any inherited `HC_SESSION`.
The launcher checks the core protocol before starting the private launcher as the program in a new terminal.
It records the terminal address as `terminal` in the boot attempt file.

### Keep task terminals across a restart

Set `FM_HC_KEEP_TASKS=1` in the environment that runs `bin/fm-spawn.sh` to keep new hc ship and scout terminals.
This setting is off by default and requires Herdr Core 0.1.15 or later.
If the installer pin is older, set `FM_HC_BIN` to a compatible executable.
Firstmate leases the Treehouse worktree before creating the terminal, and the lease survives when the terminal processes exit.
When Herdr Core restarts, it restores a fresh shell in that worktree with the same terminal address and task labels.
The fresh shell does not resume the agent process or its conversation.
With the default setting, the terminal finishes when Herdr Core restarts.

If a spawn fails after Firstmate sends the worker launch command, Firstmate keeps the lease even if it removes the task record.
A clean worktree can still contain unpublished commits that returning the lease would discard.
After a pre-launch failure with no task record, Firstmate tries to return the lease only if it can confirm the terminal is gone and the worktree is clean.
If a failed spawn reports a retained lease, inspect the worktree for uncommitted changes and unpublished commits.
Save any work you need and close any kept terminal for the task before returning the lease.
The [failed-dispatch regression](../tests/fm-backlog-atomicity.test.sh) covers both cases.

During teardown, Firstmate confirms the kept terminal is gone before stopping other worktree processes, recording a pending backlog close, or returning the lease.
If it cannot confirm that, teardown stops and leaves the task record and lease in place for that run, even with `--force`.
If a backlog close was already pending, reconcile the terminal before session start can replay the close and remove the task record.

## Runtime auto-detection

hc is auto-detected only on the Herdr app's terminal-level signal, never on bare `HC_TERMINAL_*` markers: hc stamps them into every process an hc terminal starts, and an app-created terminal's env is deliberately identical to any other hc terminal's - the app sends `TERM_PROGRAM=herdr` in its `terminal.run` call, but the core's `child_env` normalizes that to `ghostty` for every child, app-created or not.
What marks a terminal as the app's is its core-side record: the app stamps `herdr.space`/`herdr.tab` labels on every terminal it creates, and a non-empty `herdr.space` is the exact condition under which the app projects a terminal into its window.
[Backend selection order](configuration.md#backend-selection-order) owns precedence; this section owns the app-terminal signal.

Exactly one signal selects hc, after every other surface marker has had its say:

- `app-terminal`: this process's own `HC_TERMINAL_ID` terminal carries a non-empty `herdr.space` label in its core's record.
  The check is read-only and gated: a unix connect must first prove `HC_TERMINAL_SOCKET` live, because `hc` starts a core on contact with a missing socket and a bare `hc get` could create state; then one `hc get` reads the label through the resolved binary.
  Missing markers, a dead socket, a missing or unusable `hc`/`jq` toolchain, a `get` failure, or an empty label are all a miss, never a detection.

A live `herdr-app.sock` or an open window is deliberately not a signal: every process on the host can see it, so it cannot tell a Firstmate inside an app terminal from one on a bare shell while the window happens to be open elsewhere.
Live testing against the real app confirmed the ambiguity - marker-less processes selected hc solely because a window existed - so only the terminal-level claim above can auto-select hc.
A captain who wants a shell outside the app to spawn hc workers sets `config/backend`, `FM_BACKEND`, or `--backend` explicitly.

The signal binds the core a spawn would actually reach, the `HC_SESSION` (else `default`) session, and requires it to be running already, because the adapter's container ensure starts a missing core and detection must never start one.
`app-terminal` requires `HC_TERMINAL_SOCKET` to match the [resolved core socket](#core-socket-and-passive-reads), so a labeled terminal on some other core never steers a spawn.
The app shows the session it bound at launch, so a captain whose app runs a session other than `default` sets the same `HC_SESSION` for Firstmate or selects hc explicitly.

An explicit `--backend`, `FM_BACKEND`, or `config/backend` always wins over detection.
Inside the classic Herdr TUI, `HERDR_ENV=1` wins before the app signal is consulted, so the `herdr` backend keeps its behavior; inside tmux, `$TMUX` wins the same way, so a marker-less or contradictory process on either surface never sees the app check at all.
A contradictory marker set (for example another surface's marker alongside the app's) keeps the earlier surface's verdict rather than switching - ambiguous input means no automatic switch.
Auto-detection checks the core binary against the base version in [Setup](#setup) and requires `jq`.
If those checks fail for a live hc candidate, Firstmate describes the required tools and uses the default backend.
Spawn checks the higher version requirement when [terminal retention](#keep-task-terminals-across-a-restart) is enabled.
An auto-detected hc prints a stderr notice naming the winning signal and how to opt out; [Task shape and metadata](#task-shape-and-metadata) owns its task record.

Auto-detected hc spawns carry the same `herdr.space`/`herdr.tab` labels an explicit hc spawn does, so workers appear in the captain's window without the app ever being started by Firstmate.
The app is local GUI presentation only; detection reads the terminal's core-side label without requiring a live app window, so a surviving labeled terminal can still select hc after the GUI closes.
Nothing here changes the remote `herdr` path.

For the daemon's independent target discovery, core identity check, and launch requirements, see [Away-mode supervisor backend](configuration.md#away-mode-supervisor-backend-fm_supervisor_backend--fm_supervisor_target).

## Task shape and metadata

Each task runs in an independent hc terminal with the user's login shell.
The shell starts in the project directory by default.
See [terminal retention](#keep-task-terminals-across-a-restart) for the opted-in case.
On a native-Windows bash host, where `uname -s` matches `MINGW*`, `MSYS*`, or `CYGWIN*`, that shell is the host's bash started as a login shell (`cygpath -w /usr/bin/bash` with `-l`), because `bin/fm-spawn.sh` types bash commands into the terminal and hc's own default shell there is not bash.
Under Git for Windows that shell is Git Bash.
See the Windows row in [`verification/runtime-backends.md`](verification/runtime-backends.md#hc) and the MSYS2 and Cygwin limit below.
If `cygpath` cannot resolve that path, task creation refuses before calling hc.
The terminal carries these labels:

| Label | Value | Purpose |
| --- | --- | --- |
| `firstmate.task` | `fm-<id>` | Task identity checked before input or close. |
| `firstmate.home` | `<hometag>` from `bin/fm-backend-hometag-lib.sh` | Keeps two homes with the same task id apart. |
| `herdr.space` | `FM_HC_SPACE`, else from [`config/hc-spaces`](#herdrapp-spaces); a [second mate](#second-mates) uses its own `fm-<mate hometag>` | Groups tasks into Herdr.app spaces. |
| `herdr.tab` | `<hometag>-fm-<id>` | One Herdr.app tab per task. |

```text
backend=hc
backend_detect=app-terminal
window=<session>:<address>
hc_session=<session>
hc_terminal=<address>
```

`backend_detect=` is `app-terminal` only when that signal automatically selected hc; an explicitly selected hc writes no `backend_detect=` line.
`hc_keep=1` marks tasks created with [terminal retention](#keep-task-terminals-across-a-restart), so teardown can identify them from the record.

`<address>` is hc's terminal address such as `t7`.
Every adapter call sets exactly the recorded `HC_SESSION` and drops any inherited `HC_SOCKET`, which hc would otherwise prefer, so a task keeps reaching its own core even when the caller's environment names another one.
`FM_HC_SOCKET` is the deliberate socket pin tests and labs use instead of an inherited `HC_SOCKET`.
An input, capture, or close that carries the task label refuses a terminal whose `firstmate.task` or `firstmate.home` label does not match, and a close without a label still refuses a terminal that lacks this home's labels.

### Herdr.app spaces

The local gitignored `config/hc-spaces` file chooses how task terminals group into Herdr.app spaces.
It is not inherited into secondmate homes.

| File content | Space id |
| --- | --- |
| Absent, empty, or `home` | `fm-<hometag>`: one space for every task of the home. |
| `project` | `fm-<hometag>-<project>-<hash>`: one space per project. `<project>` is the project directory's name with characters outside `A-Za-z0-9._-` replaced by `-`, and `<hash>` is 8 hex digits hashing the exact directory name the same way the home tag hashes its path, so `My Proj` and `My-Proj` get different spaces. |

`#` comments, blank lines, and surrounding whitespace are ignored.
Any other value, or more than one value line, refuses the spawn before a terminal starts.
The home tag stays in a per-project id, so two homes on one core never share a space even when both run workers for the same project.
`FM_HC_SPACE` in the spawn environment pins one space id for every task and wins over the file.
The setting applies to new spawns only; a running task stays in the space it started in.
Grouping is presentation only: recovery, reconciliation, teardown, and steering do not read `herdr.space` back.
[Runtime auto-detection](#runtime-auto-detection) checks whether the label is non-empty, independently of the grouping choice.
Firstmate never names a space, and the app calls an unnamed space after its first terminal's current repository, so a per-project space shows its project's name while a shared space shows whichever task's repository is first.

## Operations

| Operation | hc command |
| --- | --- |
| Container ensure | `hc server status` plus the `hello` generation handshake over `hc connect` |
| Create task | `hc run --bg --no-parent --outlive-parent --no-notify --cwd <directory> --label ...`, with `--keep` for [opted-in tasks](#keep-task-terminals-across-a-restart) and `<host-bash> -l` on Windows |
| Capture | `hc read --lines <n>` |
| Visible capture | `hc read --lines 0` |
| Send a line and submit | `hc send` |
| Submit with confirmation | `hc send --wait`; see submit safety under Limits |
| Named key | `hc keys` |
| Current path | `hc get`, the foreground process's `cwd` |
| Busy state | `hc get`, native `status.state` (`working` is busy) |
| Agent state | `hc get`, the foreground process and its process group, through the shared classifier |
| Close | `hc kill`, then `hc rm`, then `hc get` must answer not found |

### Core socket and passive reads

`bin/fm-backend.sh` resolves the socket without calling `hc`: an `FM_HC_SOCKET` pin, else `$XDG_RUNTIME_DIR/herdr-core/<session>.sock` when `XDG_RUNTIME_DIR` is set, else `${XDG_STATE_HOME:-~/.local/state}/herdr-core/<session>/<session>.sock`, the layout measured on hc 0.1.14.
Passive task reads require a live socket for the task's recorded session, since an hc call with a missing socket can start an empty core.
If that socket cannot be resolved or reached, endpoint and agent state read `unreadable`, busy state reads `unknown`, and the current-path probe returns no path.

## Second mates

`bin/fm-spawn.sh <id> [<home>] --secondmate --backend hc`, or the same launch under a `config/backend` of `hc`, runs a persistent second mate in one hc terminal started like any task terminal, with the user's login shell in the mate's home.
The record it publishes is the ordinary hc shape above plus `kind=secondmate` and `home=`.
The terminal's `firstmate.task` and `firstmate.home` labels identify the launching home's task record, so task-scoped input and cleanup can verify ownership.
Its presentation labels are the mate's own: `herdr.space` is `fm-<mate hometag>`, the tag the mate home derives for itself (`bin/fm-backend-hometag-lib.sh` resolves `2ndmate-<id>` plus a short hash of that home), and `herdr.tab` is the launching home's scoped label for the mate.
Crew the mate launches on hc use that same space by default, so Herdr.app can group the crew tabs beside the mate, apart from the primary's space.
Neither `FM_HC_SPACE` nor `config/hc-spaces` is consulted for a `--secondmate` launch, because either would move the mate out of the space its crew uses.
Second mates launch in their existing homes without a Treehouse lease or a retained terminal, even when `FM_HC_KEEP_TASKS=1`.
Known limitation: when the mate's home is a linked git worktree, the app has been seen to show the mate's terminal in a space named after that folder and nested under the launching home's space rather than as its own top-level entry; the labels above are still applied, and this page records the behavior rather than working around it.
The mate's own spawns follow [backend selection order](configuration.md#backend-selection-order), which gives inherited `config/backend` precedence over the app-terminal signal from its labeled terminal.

Liveness and recovery follow the shared second-mate contract ([`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md) "Recovery"; [`bin/fm-secondmate-liveness-lib.sh`](../bin/fm-secondmate-liveness-lib.sh) owns the mechanics).
The session-start sweep and the watcher's liveness tick classify the mate's terminal through the agent-state read above.
A terminal whose agent ended reads `dead`, and a terminal whose program finished reads `missing` even while the core still lists its labels and tab under `hc ls --all`.
Recovery verifies the task and home labels on any terminal still present and requires a confirmed close before spawning a replacement.
A failed close preserves the record, an already absent terminal satisfies the close, and an alive mate is left alone.
An `unreadable` core cannot authorize recovery.
For a deliberate backend change, see [moving a local second mate](agent-control.md#moving-a-local-second-mate).
The [control plane capability matrix](agent-control.md#capability-matrix) governs lifecycle verbs.

See [remote second-mate placement](remote-secondmates.md#where-the-remote-agent-runs) for remote hc readiness and limits.
On the remote host the launching home is that host's code root, so the terminal's identity labels are the code root's and its presentation labels are the mate home's, exactly as above.

## Limits

- `hc send` always presses Enter, so hc cannot type without submitting.
  `bin/fm-spawn.sh` pastes and submits the spawn launch line with `hc send` and consumes the Enter that follows it.
- Submitting a message uses one bounded `hc send --wait`.
  A started turn or a still-working wait confirms it natively; otherwise the adapter falls back to the composer screen, with Enter retries only for a proven pending composer.
  When the terminal already read `working` before the send, only the composer screen confirms it, because hc reports a started turn there even when none starts.
  A blocked terminal (exit 9) returns `unknown` without typing or retrying and is never forced.
- hc reports one foreground process per terminal.
  When that process is a launcher, the adapter also reads the rest of its process group from `ps`, which works only for terminals on the local machine.
- Right after a terminal starts, `hc get` can report no foreground process yet, and agent state reads `unreadable` until the shell is up.
- On a native-Windows host, only Git for Windows is measured starting the worker shell in the project directory.
  A standalone MSYS2 or Cygwin bash is unmeasured: their stock login profile changes to the home directory unless `CHERE_INVOKING` is set, and Firstmate does not set it.
- A worker inherits `HC_SESSION`, `HC_TERMINAL_ID`, `HC_TERMINAL_SOCKET`, and `HC_SCOPE` from its terminal, and the `config/launch-env-allowlist` floor keeps them; whether a real harness then reports native status under Firstmate's launch is not verified.
- Naming a Herdr.app space needs the running app and is not done; see [Herdr.app spaces](#herdrapp-spaces) for the name the app chooses.
  The `herdr.space`/`herdr.tab` label contract above is the app's documented bridge (its window projects labeled terminals as spaces/tabs and keeps unlabeled ones hidden), verified against a real window: [`verification/runtime-backends.md`](verification/runtime-backends.md#hc) records the live exercise.
- hc has no event stream this adapter consumes; supervision polls like tmux.
- The away-mode daemon judges a Claude primary on hc busy from its rendered busy line, not from `status.state`, which stays `working` while a finished Claude turn still has a background shell.
- On an hc primary, away-mode and quiet-mode messages wait while the harness shows placeholder or suggestion text in its input line, because hc returns unstyled text.
  No message is lost, because it stays buffered and the existing delay alarm still applies.
  For Claude, starting the primary with `CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false` turns off prompt suggestions.

## Tests

`tests/fm-backend-hc.test.sh` pins the adapter against a fake `hc`.
`tests/fm-hc-lab.test.sh` verifies the fleet-state tripwire, including live holders whose lock-table device differs from `stat` and foreign holders with colliding inode numbers.
`tests/fm-backend-hc-liveness-live-e2e.test.sh` is the default-on live guard: it launches every installed harness bare in a private core and requires `alive`.
`tests/fm-backend-hc-smoke.test.sh` drives the real binary in an isolated lab; [`bin/fm-hc-lab.sh`](../bin/fm-hc-lab.sh) owns the isolation and metadata-tripwire contract, and [`tests/hc-test-safety.sh`](../tests/hc-test-safety.sh) owns guarded test teardown.
`tests/fm-backend-hc-appdetect-smoke.test.sh` runs a real `bin/fm-spawn.sh` spawn in the same kind of lab for the app-terminal and explicit cases, and checks that a live app window never selects hc for a marker-less process and starts nothing for a session with no running core.
`tests/fm-backend-hc-secondmate-smoke.test.sh` runs a real `--secondmate --backend hc` launch in the same kind of lab with a token-free stand-in agent, then drives the shared recovery library through a dead agent, a finished terminal, and an alive mate.
See [remote second-mate recovery](remote-secondmates.md#liveness-recovery) for the host-local hc smoke test.
The fake-core cases for second mates live in `tests/fm-backend-hc.test.sh` (the launch and its labels), `tests/fm-secondmate-liveness.test.sh` (the sweep's hc recovery and `bin/fm-secondmate-move.sh`), `tests/fm-remote-secondmate-hc.test.sh` (a remote mate's host-local control plane), and `tests/fm-remote-doctor.test.sh` (remote hc readiness).
See [away-mode delivery verification](verification/runtime-backends.md#away-mode-supervisor) for the daemon's portable cases and live smoke test.
For the restart smoke case and the version exercised, see [Adapter lifecycle](verification/runtime-backends.md#adapter-lifecycle).
The smokes skip when no resolved Core binary or `jq` is available.
The restart case also skips if the binary falls below the [retention version requirement](#keep-task-terminals-across-a-restart), including when the CI pin is too old.
Provisioning and teardown failures fail the test.
The [pinned hc CI lane](../.github/workflows/ci.yml) requires `jq` and rejects the `hc not found` skip.
[`bin/fm-hc-ci-cleanup.sh`](../bin/fm-hc-ci-cleanup.sh) owns job-end cleanup mechanics.
