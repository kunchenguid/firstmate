# Rex runtime backend

Rex is an experimental terminal multiplexer backend from [Superlogical](https://www.superlogical.com/rex).
It provides task tabs and their terminal blocks while Treehouse continues to provide git worktrees.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared selection and metadata semantics.

## Setup

Pick Rex when you already run Firstmate inside Rex and want each task as its own tab next to your session.
The Rex server must run on the same machine as Firstmate because spawn and liveness checks compare Rex-reported process and filesystem data with local machine state.
For a new spawn, only a `unix://` endpoint reported by `rex whoami --json` is accepted as proof of locality; other transports, including local TCP endpoints, or an unreadable endpoint are refused before a tab is created or a worktree is leased.
Use [remote second mates](remote-secondmates.md) to run workers on another host; that page owns remote backend selection and server-readiness requirements.
See [Active limits](#active-limits) for server-stop behavior.

Prerequisites:

- Rex with API revision 5 or newer, for both the `rex` CLI and the running server.
- `jq` for JSON responses.
- The universal harness and toolchain requirements in [`configuration.md`](configuration.md#toolchain).

Rex ships its CLI inside the server bundle and exports `REX_BIN_DIR` into every block, but shell startup files commonly reset `PATH`.
The adapter therefore prefers `$REX_BIN_DIR/rex`, then `rex` on `PATH`, then the server bundle path under `~/Library/Application Support/com.superlogical.rex/`.

Select Rex by running Firstmate directly inside a Rex block (see "Auto-detection"), with local `config/backend` containing `rex`, with `FM_BACKEND=rex` for one launch, or with an explicit request to Firstmate.
A spawn stops with an actionable setup message when the CLI, `jq`, the API revision, or the server is unavailable.

Routine supervision uses `bin/fm-peek.sh <id>` and `FM_HOME=<home> bin/fm-send.sh <id> '<text>'` without bringing any tab forward.

Verify setup by spawning a small task and confirming its metadata contains `backend=rex`, `rex_server=`, `rex_session_id=`, `rex_window_id=`, and `rex_block_id=`.

## Auto-detection

Rex exports `TERM_PROGRAM=rex` with `REX_BLOCK`, `REX_SERVER`, and `REX_BIN_DIR` into every block; some builds also export `REX_SESSION` (Rex 0.1.0 build 1758, commit `d018d2d`, does, and build 2181, `0.1.0-preview.25`, commit `b070aae`, does not).
`TERM_PROGRAM=rex` together with `REX_BLOCK` selects Rex, checked after `$TMUX` and `HERDR_ENV=1` and before cmux.
A tmux or Herdr started inside a Rex block rewrites `TERM_PROGRAM` but inherits the `REX_*` variables, so a nested multiplexer is detected as itself and `REX_BLOCK` alone never selects Rex.
Auto-detected Rex stays silent, and explicit `--backend`, `FM_BACKEND`, or `config/backend` always win.
Spawned workers keep the `REX_*` variables and `TERM_PROGRAM`, so a secondmate launched from a Rex-hosted home stays on Rex too.

## Task shape and metadata

Rex's hierarchy is server > session > window (a tab) > block (a pane), and each task is one window holding one block.
When Firstmate runs directly inside Rex, it opens task tabs in the session that holds `REX_BLOCK`, and only after the server's view of that session shows the block exactly once.
When `REX_SESSION` is set, that session alone is checked, and a session that does not hold the block refuses the launch without searching further.
Otherwise Firstmate walks the session list and uses the single session holding the block; no match or several matches refuse.
Only when the session list cannot be read does it fall back to asking the server to resolve the block ID as a session target, which Rex build 1758 (commit `d018d2d`) rejects and earlier 0.1.0 previews and build 2181 (`0.1.0-preview.25`, commit `b070aae`) accept.
A refusal names its reason and the next step; unsetting `TERM_PROGRAM` in that terminal runs Firstmate on the default backend instead, which is the expected fallback rather than a bug.
When Firstmate is not running directly inside Rex, and always for a secondmate's own home, the tab opens in one session per home labeled with the home tag (`firstmate-<hash>` or `2ndmate-<id>-<hash>`), adopted when exactly one session carries that label, created once when none does, and refused when several do.
Firstmate places a new local secondmate session immediately after the resolved launcher session.
It moves a respawned secondmate tab in an adopted session to the first position ahead of its crews.
Both ordering steps are best-effort: a failure warns without failing the launch.
The secondmate session label's hash is based on the secondmate home, not the launching home's code root.

Tabs in an existing session are created with `window new --focus=false`; when a per-home session must be created, its initial window becomes the first task's tab.
An unviewed block starts at 80x24, so the adapter attempts to resize each new task block to 200x50 and warns if resizing fails; a client that later views it takes ownership and applies its own size.
The tab is labeled with the task's owner-aware title for you: `<id>` for a task of your main home, and `<mate-id> › <id>` for a task of a second mate's home, where a task id that already starts with `<mate-id>-` drops that repeat (`mate1-demo-task` reads `mate1 › demo-task`).
The second-mate id comes from that home's own `.fm-secondmate-home` marker.
The title is display only and never a selector: commands such as `fm-send.sh` take the task id.
The block carries the home-scoped label `fm-<home-tag>-<id>`, used only for duplicate refusal and recovery listing.
Every other lookup uses the task id and the recorded block id, so workers created under the older `fm-<id>` tab label stay reachable.
A fresh ship or scout copy is leased durably under the task id (`treehouse get --lease --lease-holder <id>`), and the block's own shell enters it with `cd`.
The lease then outlives a server stop, and the agent runs directly below the shell, which [Rex's own program restart](#automatic-restart) requires.

The recorded target is `<session-uuid>:<block-uuid>`, because Rex ids carry their own colon (`session:<uuid>`, `block:<uuid>`):

```text
backend=rex
window=<session-uuid>:<block-uuid>
rex_server=<server endpoint>
rex_session_id=session:<uuid>
rex_window_id=window:<uuid>
rex_block_id=block:<uuid>
```

The immutable block id is the routing authority.
Rex never reuses an id, so the recorded block names exactly one block for its whole life.
Every CLI call passes the recorded session with `-s`, because the CLI otherwise defaults to the caller's own session.

## Current operation and safety

`send -- <text>` sends literal, unsubmitted input, and the caller sends Enter separately.
Keys map to Rex names (`enter`, `escape`, `tab`, `ctrl+c`, `ctrl+u`); any other key is refused rather than guessed.
Verified submit types the payload once, retries only Enter through the shared composer classifier, and converts still-pending text to success only when the shared queued-Enter policy accepts the trusted native busy state or rendered busy footer.

`capture --trim` returns the scrollback plus the screen as plain text, and the adapter trims the tail locally.
Rex has no viewport-only capture, so the visible viewport is derived from one styled read through the `format` block method (`vt` with `extra_cursor`), which returns the scrollback plus the full screen grid, blank rows included, and then the cursor position as a trailing `ESC[<row>;<col>H`.
The vt grid joins rows with CRLF, so an empty bottom row leaves the content ending in CRLF with that row implicit; the adapter restores it and takes the last `size.rows` rows as the viewport.
A full-screen program's grid is the screen alone, so the derivation holds on both screens; a resize landing between the size read and the grid read can skew it by the size difference.
The composer classifier reads that styled viewport with styling, row count, process identity, and the cursor row available, the same evidence tmux gives it: the shape holding the cursor is the composer, so furniture a harness draws below its composer cannot decide the verdict.
Where that cursor-anchored read is `unknown`, as for a harness that parks its cursor outside its composer, the cursorless read that takes the bottom-most shape decides instead.

The `process` block method reports the foreground process with its cwd, its ancestors, and the last exit.
Spawn's worktree discovery reads the foreground cwd, which follows the block shell's `cd` into the leased copy.
Agent state is recovery-grade: a verified harness anywhere in the foreground process or its ancestors, or among a shell foreground's live descendants, reads `alive`, a shell foreground with no harness above or below it reads `dead`, an exited terminal child reads `dead`, anything else reads `ambiguous`, a structured not-found reads `missing`, and an unreachable server reads `unreadable`.
The descendant check exists because a login shell that starts the harness through a wrapper in its own process group, such as a fish function or a shell shim, stays the reported foreground process while the harness runs below it.
Passive reads never start a server.

Rex records Program Status Protocol (OSC 7501) reports per block; [worker-tool verification](verification/runtime-backends.md#worker-tools-on-rex) owns the versioned reporting coverage.
A record counts only while the process that reported it is the foreground process, one of its ancestors, or a harness running below a shell foreground, because without shell integration a `working` record outlives the command that reported it.
That native state is positive busy evidence only, exactly like Herdr's, so the harness's own lifecycle stays the busy authority.

## Push events

While the watcher waits between polls, a Rex home runs one bounded `rex do` reader ([`bin/backends/rex-eventwait.lua`](../bin/backends/rex-eventwait.lua)) on the session holding its task tabs, listening only to those tasks' blocks.
The reader subscribes first and the current program status of each block is reconciled after, so a block that went `blocked` between waits is reported once and an edge during the reconcile is not lost.
A trusted `blocked` program status takes the immediate escalation path instead of waiting for the stale-pane timer; [push verification](verification/runtime-backends.md#push-events) records measured latency.
It counts only when the process that reported it passes the same foreground-chain rule as native busy state, and its wake reason carries Rex's blocked kind (`permission`, `question`, or `auth`) and the program's message, cut at 160 characters.
[`bin/fm-transition-lib.sh`](../bin/fm-transition-lib.sh) owns the shared policy and per-block escalation dedupe contract.
The watcher applies the same skips as [Herdr's push path](herdr-backend.md#push-events-and-polling-fallback).

When a watched block's program exits or the block closes, the wait ends at once so the watcher's next poll reconciles that task immediately.
That never wakes the supervisor by itself, because a routine cleanup closes blocks too.

The push path only shortens latency, and polling stays the fallback.
Supervision polls when the CLI or server is below API revision 5 or unreachable (the reader never starts a server), when the reader cannot start or ends before its deadline, and after the watcher's consecutive-reader-failure threshold is reached (three by default).
Task tabs in a second Rex session stay on polling, because one reader covers one session.

## Cleanup and the absence proof

Cleanup closes only the task's block, which closes its tab, and then proves it gone: only an exact not-found after the close counts, so a close that failed or left the block alive keeps the task's records.
An already-gone block counts as closed.
A per-home session left with no tabs is then killed, but only the exact recorded session carrying this home's label, never the launcher session, and never when its view cannot be read.
A Firstmate running inside Rex that cannot resolve its launcher session skips that retirement and prints the same refusal as a launch.
An omitted `windows` field is treated as an empty session for both retirement and adoption, so a crewless secondmate can relaunch into its emptied session.
When main retires a local secondmate, it checks and retires that secondmate's session using the secondmate home's identity; sessions with tabs or renamed labels are preserved.
Spawning, reclaiming, and that retirement share one home-wide lock (`state/.rex-session.lock`), so a new tab can never land in a session between its empty check and its kill.

`bin/fm-control.sh` `exit` and `relaunch` work on Rex; [`agent-control.md`](agent-control.md#reclaiming-a-task-whose-endpoint-is-gone) owns the recorded-server absence proof, stopped-server recovery, reclaim placement, and reclaim-only shell-husk cleanup.
An ordinary spawn refuses any block carrying the task's scoped label.

## Attention marks

Opt-in: with `config/rex-status-marks` set to `on`, the captain sees which worker needs them from Rex itself.
`bin/fm-rex-marks.sh` turns each Rex task's latest status into one program-status record (OSC 7501, `app=firstmate`, `id=fm`) on that worker's pane, so Rex badges its tab, session, and Activity entry without replacing the pane's root status.

| Worker status | Record | Message |
| --- | --- | --- |
| `needs-decision`, or a captain hold | `blocked`, kind `question` | `Needs your decision: <note>` |
| `blocked` naming a credential or login | `blocked`, kind `auth` | `Blocked: <note>` |
| other `blocked` | `blocked`, kind `permission` | `Blocked: <note>` |
| `failed` | `error` | `Failed: <note>` |
| `done` with a PR URL | `done` | `PR ready: <note>` |
| other `done` | `done` | `Done: <note>` |
| anything else | removed | |

Each record's title is the task's owner-aware tab title, so Rex labels it with the name Firstmate gave the tab rather than a branch or the agent's terminal title; the [worker-side status bridge](configuration.md#osc-7501-worker-status-reporting) titles its root record the same way.
Each new record that needs the captain also carries an OSC 777 desktop notification titled with the tab label, because Rex sounds and notifications follow each pane's root program status, not a child record.
The attention-mark writer never writes the root record: the harness or the [worker-side status bridge](configuration.md#osc-7501-worker-status-reporting) owns it, and a second root report for the same turn makes Rex notify twice.
For a natively reporting harness the bridge writes only the waiting-on-the-captain record, through `fm-osc7501.sh held`, and retires it to `idle` when that wait ends and the worker is not busy.
On omp 19.4.6 with rex 0.1.0-preview.19, a tool call can drop the pane's root `working` record while the worker is still busy, and the busy authority stays the omp extension.
Firstmate's own records - attention marks and the bridge's `app=firstmate-<harness>` root record - never count as the worker's state, for busy detection or for push escalation.
The notification fires once per change, never on a repeated sync.
Rex has no API to set a record, so the mark is one small write to the pane's terminal device; a `working` or `blocked` record is dropped when the agent's shell prints its next prompt or exits, and the next sync writes it again.
The watcher runs `fm-rex-marks.sh sync` once per poll only while `config/rex-status-marks` or `config/rex-tint` exists or a cached record remains, and cleanup clears a cached mark before closing the pane.
Every write addresses the task's recorded block id, so a mark never lands on another pane.

`config/rex-status-marks` turns the marks `on` or `off` (the default when the file is absent, so a home that never creates it sees no change); turning them off clears every mark and progress record already shown.
`state/.rex-mark-<id>` caches the last mark so a sync writes only on change.

### Progress

While marks are on and a task has no mark, its pane carries a second record, `id=fm/validate` in state `working`.
A regular file `state/<task-id>.task-progress` wins when it is newer than `FM_REX_TASK_PROGRESS_STALE` seconds (default 900).
Only the first line is read.
It is `<done>/<total>` or `<percent>%`, then an optional space and text, for example `12/40 cases at step 3` or `45% meshing`.
A done count above the total reads as 100 percent.
The shown message is the line, with control characters replaced by spaces and clipped to 100 characters.
A missing, symlink, stale, or unparsable file is ignored.
A worker, the operator, or another tool writes it with one atomic replace and removes it when the run ends; Firstmate itself never writes it.
Writing it does not wake Firstmate.
Otherwise a no-mistakes ship uses the share of pipeline steps done, for example `Validating: review 3/9, auto-fix 1/3`.
Rex shows the record in the tab and pane hover cards.
The sync reads the source at most every 30 seconds per task (`FM_REX_PROGRESS_INTERVAL`).
It removes the record when the source ends or the task gets a mark.
`state/.rex-progress-<id>` caches the last plan.

### State tint

`config/rex-tint` opts in to a subtle background tint on a worker that waits on the captain or on help (a `blocked` mark) or has failed (an `error` mark): `off` (the default when the file is absent), `subtle` for a dark theme, or `subtle-light` for a light theme.
A running or finished worker is never tinted, and the tint is reset when the mark leaves that state, at cleanup, and when the tint is turned off.
Rex applies a theme set through its API only to a pane no client owns, and the app owns every pane it shows, so the tint is an in-band OSC 11 written to the pane's terminal and the reset is OSC 111.
It changes only cells the program leaves at the default background, a harness that picked its colors from the background at startup keeps them, and a tint left by a stopped watcher stays until the next sync.
Firstmate never sends an OSC 11 query, because the answer would arrive in the worker as typed text.
`state/.rex-tint-<id>` records the tint written, since a tint cannot be read back.

### Tab label

While marks are on, each task tab reads `<title>: <state>`, where `<title>` is the owner-aware title above.
The state is `needs you`, `blocked`, `failed`, or `done` from the task's mark, else `working` or `idle` from the worker's busy record, and the tab reads the plain title when neither applies.
The busy record is a local file, and a label is written only when it changes (`state/.rex-title-<id>`), so once a tab's label is recorded a task with no mark costs no Rex call.
A tab with no recorded label gets one write, retried each cycle until it lands, which also replaces an `fm-<id>` label an older release gave a running worker.
The label is display only: recovery and duplicate refusal use the block's home-scoped label.
Turning the marks off puts the plain title back.
A worker that a server stop ends in the middle of a turn keeps `working` on its tab until its next turn ends or it is relaunched, because its busy record still says busy, and a restart by Rex does not change that record.

## Away mode

Away and quiet supervision use the Rex block ID and its resolved session as the supervisor target.
The away daemon runs in a dedicated Rex session, and `/afk` exit closes it by its exact recorded ID.
Naming `rex` in `config/wedge-alarm` adds an opt-in wedge alarm on Firstmate's own pane: a blocked `id=fm-wedge` record plus a desktop notification, removed after the next delivered digest; `auto` never adds it.

## Automatic restart

A Rex server stop ends every agent process.
Two layers bring an omp worker back with its conversation.
The session relaunch is off until `config/rex-omp-resume` holds `on`, and the program restart depends only on the Rex version and its trust rule.

### Session relaunch

This layer works on every supported Rex version.
Spawn launches omp with `--session-id <uuid>` and records the id as `omp_session_id`.
A relaunch whose previous agent was already gone opens the same id, so the worker keeps its conversation.
A relaunch that had to stop a live agent starts a new id, because that worker is replaced on purpose; a move from herdr keeps the id, so the moved worker keeps its conversation.
A task with no recorded id uses the newest session that omp's own `terminal-sessions` records name for the task's copy since the task was launched.
An omp without `--session-id` (before 19.4.2) gets the plain launch line.

### Program restart by Rex

A Rex server with Program Resume starts a trusted program again by itself, in the same block, with no Firstmate action.
This was verified on rex 1.0.2-preview.2 (API revision 37) with omp 19.4.6; rex 0.1.0-preview.19 has no Program Resume.
omp reports its own restart command to the terminal, and Rex runs it only under a trust rule in the account's `init.lua`:

```lua
rex.set("resume.trust.omp", {
  command = {
    "<bun>",
    rex.match.under("<omp install directory>"),
    "--restore", rex.match.under("~/.omp"),
  },
  flags = {
    ["--config"] = { "keep", values = 1 },
    ["--auto-approve"] = "keep",
    ["--cwd"] = { "keep", values = 1 },
    ["--model"] = { "keep", values = 1 },
    ["--thinking"] = { "keep", values = 1 },
    ["-e"] = { "keep", values = 1 },
    ["--profile"] = { "keep", values = 1 },
    ["--session-id"] = { "drop", values = 1 },
  },
  env = {
    FM_OMP_HARNESS = "keep", OMP_SKIP_SETUP = "keep", FM_HOME = "keep", FM_TASK_ID = "keep", FM_TASK_INBOX = "keep",
    COMPACT_ADVISER_DISABLE = "keep", LAVISH_AXI_HOST = "keep", DISABLE_AUTOUPDATER = "keep", TRACEPARENT = "keep",
    FM_PUBLIC_FOLLOWUP_PRIMARY_HOME = "keep", FM_TRACE_CONTEXT = "keep", FM_SUPERVISION_MODEL = "keep", GOTMPDIR = "keep",
    GIT_CONFIG_COUNT = "keep", GIT_CONFIG_KEY_0 = "keep", GIT_CONFIG_VALUE_0 = "keep",
  },
})
```

- The bun package of omp reports `<bun> <package>/dist/cli.js --restore <session file>` plus its launch flags, so the rule names the absolute path of that bun file and a directory that holds the package.
  A rule that names `bun` or `omp` by name did not match in the verified install.
  Both are the resolved paths, `readlink -f "$(command -v bun)"` and the directory above the `node_modules` that holds `readlink -f "$(command -v omp)"`, and the `command` of a running worker's record shows them.
- The rule must be in force before a worker starts.
  A rule loaded later with `rex config reload` made Rex trust and restart a running worker, but without the kept variables.
- The rule lists every flag of the launch line, because Rex does not trust a launch with an unlisted flag.
- `env` keeps every variable a Firstmate launch sets, including the ones only a second mate or an opted-in feature sets; a restarted program otherwise gets a new terminal's environment.
- The `GIT_CONFIG_*` entries carry the task's Git hooks; when the launch environment already holds Git config entries, the hooks entry takes a later index, so keep each further `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>` pair too.
- Rex restarts only a program that runs directly below the block's shell, which is why spawn leases the copy and never types `treehouse get` into the block.
- omp reports `--restore` only after its session file exists, so a worker that has not finished its first turn reads `no_rule`.
- The restarted process is `bun <package>/dist/cli.js`, which [`bin/fm-omp-process-lib.sh`](../bin/fm-omp-process-lib.sh) identifies as omp.

This command shows whether Rex trusts a worker's restart command, and the reason when it does not:

```sh
rex block call -b <block-id> program_resume_records
```

A worker that Rex does not restart comes back as a bare shell, and the session relaunch above takes over.
For `FM_BACKEND_REX_RESUME_GRACE` seconds (default 120) after the start of a server with Program Resume, `fm-spawn.sh --relaunch` refuses a Rex endpoint that reads as a bare shell, because Rex may still be starting its saved program there.
The block's own records cannot tell: they stay empty until the restarted program reports again.
An `fm-control.sh relaunch` that stopped the agent itself is not refused, because Rex restarts a program only when its server starts.

## Agent integration

An omp worker gets on Rex what Rex gives Claude Code:

| Rex integration | Claude Code | omp worker |
| --- | --- | --- |
| `rex` skill | `rex skill setup` installs it in `~/.claude/skills` | the same command installs it in `~/.agents/skills`, which omp reads |
| Session context (its `REX_BLOCK` and how to use Rex) | a `SessionStart` hook that runs `rex __internal session-start` | the Firstmate omp extension adds the same text to each prompt's system prompt, read once from the installed `rex` |
| Program status: working, done, waiting | Claude Code reports it | omp reports it (`app=omp`), and `fm-osc7501.sh held` adds the waiting-on-the-captain record with `<task>: <decision>` |
| Notification text | the program's own `msg` | the same, plus Firstmate's mark notification |
| Tab label and session-picker state | the program's title and status | [Tab label](#tab-label) and the status records |
| Activity entries | from program status | from omp's records and Firstmate's marks |
| Restart after a server stop | a built-in Rex trust rule | the omp rule in [Automatic restart](#automatic-restart) |

Firstmate itself can run in a Rex tab under omp.
omp then reports its own status there, and the same trust rule restarts it after a server stop, unless the rule's optional `dir` list leaves out Firstmate's working directory.
Away and quiet supervision use that tab as their target ([Away mode](#away-mode)).

## Moving a home to Rex

These steps move a home from Herdr to Rex; each is a local setting that the operator chooses.

1. Put the omp trust rule of [Automatic restart](#program-restart-by-rex) in the Rex account's `init.lua`, check it with `rex config check`, and reload it.
2. Put `on` in `config/rex-omp-resume`.
3. Put `rex` in `config/backend`, so new workers start on Rex.
4. Move each parked or finished worker with `fm-control.sh <id> relaunch --backend rex --note "<text>"`, one at a time, or put `rex` in `config/relaunch-backend` so each herdr worker moves at its next relaunch, after the ordinary stop interrupts a busy worker.

An explicit move refuses a worker that is not stopped or idle, and neither path should move a worker that waits on its own background job.
[Moving a task to another backend](agent-control.md#moving-a-task-to-another-backend) owns the move itself.

## Active limits

- Rex is experimental and in beta, and the adapter refuses a CLI or server below API revision 5.
- A Rex server stop kills every task's agent process.
  A restarted server restores the sessions themselves on the same endpoint and state directory, with each block returning as a fresh login shell preserving its working directory.
  Liveness relaunches the dead agent into the restored session.
  [Automatic restart](#automatic-restart) owns how an omp worker keeps its conversation across the stop.
  When `config/rex-claude-resume` holds `on`, a Claude worker relaunched as Claude resumes with `claude --resume <session-id>` plus its normal launch line, so it keeps its conversation.
  A relaunch from another harness never resumes, and every relaunch drops the old id from the record.
  Spawn and relaunch record the live worker's id as `claude_session_id` in the task record, read from Claude's own `sessions/<pid>.json`.
  When no id is recorded or Claude no longer holds the session transcript, the relaunch starts a fresh session as before.
  When a session genuinely does not come back, recovery proves the task gone and reclaims it into a fresh tab.
- The viewport is derived, not read directly, as described above.
- Only harnesses that report OSC 7501 contribute native busy evidence; the others are classified from their own lifecycle and rendered footer.
- Command Code is refused on Rex until it is live-verified there, and Cursor Agent is not yet live-verified on Rex.
- There is no Rex CI lane; see "Regression entry points" below for real-Rex validation.

## Deferred upstream asks

These asks to Superlogical are deliberately unfiled, pending a later decision; each line names the Firstmate impact that would go away.

- **Viewport-only capture**: the viewport would be read directly instead of derived from the last `size.rows` rows of a full capture, removing the resize skew.
- **Cursor position as a JSON field**: the adapter would stop parsing the cursor out of the trailing escape sequence of the `format` read.
- **Dropping `working` and `blocked` program-status records when their owner exits**: native busy state could be trusted without cross-checking every record against the live process view.
- **A documented compatibility floor and machine-readable version output with the API revision**: the version gate would stop parsing `rex version` text.
- **A per-session or per-block opt-out for the agent hook's automatic session rename**: a harness running in a task tab could not rename the session that holds the captain's or other tasks' tabs.
- **A configurable default size for unviewed blocks**: spawn would no longer need to resize every new 80x24 task block to 200x50.
- **`rex` on `PATH` inside blocks even when shell startup files reset it**: the adapter could drop its `REX_BIN_DIR` and server-bundle fallbacks.

## Regression entry points

```sh
tests/fm-backend-rex.test.sh
tests/fm-backend-rex-smoke.test.sh
tests/fm-backend-rex-eventwait-smoke.test.sh
FM_REX_COMPOSER_LIVE=1 tests/fm-backend-rex-composer-live-e2e.test.sh
FM_REX_OMP_RESUME_LIVE=1 tests/fm-rex-omp-resume-live-e2e.test.sh
```

[`tests/rex-test-safety.sh`](../tests/rex-test-safety.sh) owns private-server isolation, cleanup, capability skips, and startup-failure handling for the real-Rex suites.
The smoke test also stops and restarts its private server to verify passive reads and session-loss reclaim behavior.
[`verification/runtime-backends.md`](verification/runtime-backends.md#rex) records the live evidence.
