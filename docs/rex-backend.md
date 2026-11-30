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
The tab is labeled `fm-<id>` for you, and the block carries the home-scoped label `fm-<home-tag>-<id>`, used only for duplicate refusal and recovery listing.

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

Literal input is written in chunks, because one large `send` loses the head of its payload in a block's terminal: a brief pointer written that way reached a model endpoint as its last five characters while the send reported success, and a launch line lost the first two characters of `env` in a plain shell block.
The defaults are tmux's measured ones, 8 characters per write with a 50 ms gap; `FM_BACKEND_REX_TYPE_CHUNK` and `FM_BACKEND_REX_TYPE_INTERVAL` override them, and a chunk of `0` restores one write per burst.
That covers every literal write, including the pane launch line spawn types.

Verified submit then reads the composer back before pressing Enter, and treats only content equal to the whole payload added to the baseline as delivered, where the baseline is the composer text read before the first key: it is empty only when the composer verdict itself was empty, and a draft already typed in the composer is that draft, so the read expects it to still be there beside our payload.
Content that is neither that baseline nor the baseline plus the whole payload is a fragment, so it is never submitted on a guess.
A truncated write lands as a suffix of the payload, so a suffix is never read as a wrapped or scrolled tail: it is reported `send-failed` with no Enter sent, leaving the fragment visible instead of submitting it.
That fragment is deliberately not typed over, because clearing a composer means guessing a harness's own key semantics: inspect the pane with `bin/fm-peek.sh` and clear it before re-sending.
The read has one known limitation, on this backend and on tmux: a payload wider than the visible composer row scrolls, so the visible row holds only its tail and no read can tell that from a head-truncated write.
This backend refuses it rather than confirm it; the tmux read accepts a tail that fills the row as proof, which is a known gap there rather than a covered case.
A composer the classifier calls a draft whose extractor read is empty is `unknown`, never proof that nothing landed, so that shape is never replayed.
A burst is replayed only when the composer provably holds nothing of it, up to `FM_BACKEND_REX_TYPE_ATTEMPTS` bursts (default 3), so a replay can never duplicate text.
A composer the read-back cannot resolve at all reads `unknown` rather than empty, so it is neither replayed nor refused: the chunked write is its only protection there, because guessing a failure from an unreadable pane would refuse deliveries that did land.
The submit then retries only Enter through the shared composer classifier, and converts still-pending text to success only when the shared queued-Enter policy accepts the trusted native busy state or rendered busy footer.

`capture --trim` returns the scrollback plus the screen as plain text, and the adapter trims the tail locally.
Rex has no viewport-only capture, so the visible viewport is derived from one styled read through the `format` block method (`vt` with `extra_cursor`), which returns the scrollback plus the full screen grid, blank rows included, and then the cursor position as a trailing `ESC[<row>;<col>H`.
The vt grid joins rows with CRLF, so an empty bottom row leaves the content ending in CRLF with that row implicit; the adapter restores it and takes the last `size.rows` rows as the viewport.
A full-screen program's grid is the screen alone, so the derivation holds on both screens; a resize landing between the size read and the grid read can skew it by the size difference.
The composer classifier reads that styled viewport with styling, row count, process identity, and the cursor row available, the same evidence tmux gives it: the shape holding the cursor is the composer, so furniture a harness draws below its composer cannot decide the verdict.
Where that cursor-anchored read is `unknown`, as for a harness that parks its cursor outside its composer, the cursorless read that takes the bottom-most shape decides instead.
Wintermolt is the one verified harness that takes a composer scope on this backend: its TUI draws its own reverse-video cursor cell and parks the terminal cursor on its keybind row, so a block whose foreground process is exactly `wintermolt` is read cursorlessly under the wintermolt scope in [`fm-composer-lib.sh`](../bin/fm-composer-lib.sh), which is what lets its idle placeholder read `empty`.
That scope is gated on that anchored foreground process and never on a verdict, so no other harness's read moves.
Its busy footer is the block's last non-empty capture row, read through the same rendered-tail contract the tmux adapter uses, and its delivery read is scoped to that footer rather than the harness-less union.
A wintermolt submit that still reads `pending-unproven` is confirmed through the idle-to-busy transition on that footer, with the adapter's own budget (`FM_WINTERMOLT_DELIVERY_POLLS`, `FM_WINTERMOLT_POLL_INTERVAL`), and only for a block that provably stood idle before the write.
[`verification/wintermolt.md`](verification/wintermolt.md) owns the live evidence for both backends.

The `process` block method reports the foreground process with its cwd, its ancestors, and the last exit.
Spawn's worktree discovery reads the foreground cwd, which follows the nested subshell `treehouse get` opens.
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
The watcher skips secondmate endpoints, declared waits, and captain-held work exactly as it does for Herdr's push path.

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

Each record's title is the task's tab label, `fm-<id>`, so Rex labels it with the name Firstmate gave the tab rather than a branch or the agent's terminal title.
Each new record that needs the captain also carries an OSC 777 desktop notification titled with the tab label, because Rex sounds and notifications follow each pane's root program status, not a child record.
The attention-mark writer never writes the root record: the harness or the [worker-side status bridge](configuration.md#osc-7501-worker-status-reporting) owns it, and a second root report for the same turn makes Rex notify twice.
Firstmate's own records - attention marks and the bridge's `app=firstmate-<harness>` root record - never count as the worker's state, for busy detection or for push escalation.
The notification fires once per change, never on a repeated sync.
Rex has no API to set a record, so the mark is one small write to the pane's terminal device; a `working` or `blocked` record is dropped when the agent's shell prints its next prompt or exits, and the next sync writes it again.
The watcher runs `fm-rex-marks.sh sync` once per poll only while `config/rex-status-marks` or `config/rex-tint` exists or a cached record remains, and cleanup clears a cached mark before closing the pane.
Every write addresses the task's recorded block id, so a mark never lands on another pane.

`config/rex-status-marks` turns the marks `on` or `off` (the default when the file is absent, so a home that never creates it sees no change); turning them off clears every mark and progress record already shown.
`state/.rex-mark-<id>` caches the last mark so a sync writes only on change.

### Validation progress

While marks are on and a ship validates through no-mistakes with no mark, its pane carries a second record, `id=fm/validate` in state `working`, whose progress is the share of pipeline steps done and whose message names the active step, for example `Validating: review 3/9, auto-fix 1/3`.
Rex shows it in the tab and pane hover cards, so the captain can see how far each validation is without opening the worker.
The sync reads the run on the task's branch with one bounded `no-mistakes axi status` at most every 30 seconds per task (`FM_REX_PROGRESS_INTERVAL`), and removes the record when the run ends or the task gets a mark; clearing the mark also removes the record beneath it.
`state/.rex-progress-<id>` caches the last plan.

### State tint

`config/rex-tint` opts in to a subtle background tint on a worker that waits on the captain or on help (a `blocked` mark) or has failed (an `error` mark): `off` (the default when the file is absent), `subtle` for a dark theme, or `subtle-light` for a light theme.
A running or finished worker is never tinted, and the tint is reset when the mark leaves that state, at cleanup, and when the tint is turned off.
Rex applies a theme set through its API only to a pane no client owns, and the app owns every pane it shows, so the tint is an in-band OSC 11 written to the pane's terminal and the reset is OSC 111.
It changes only cells the program leaves at the default background, a harness that picked its colors from the background at startup keeps them, and a tint left by a stopped watcher stays until the next sync.
Firstmate never sends an OSC 11 query, because the answer would arrive in the worker as typed text.
`state/.rex-tint-<id>` records the tint written, since a tint cannot be read back.

## Away mode

Away and quiet supervision use the Rex block ID and its resolved session as the supervisor target.
The away daemon runs in a dedicated Rex session, and `/afk` exit closes it by its exact recorded ID.
Naming `rex` in `config/wedge-alarm` adds an opt-in wedge alarm on Firstmate's own pane: a blocked `id=fm-wedge` record plus a desktop notification, removed after the next delivered digest; `auto` never adds it.

## Active limits

- Rex is experimental and in beta, and the adapter refuses a CLI or server below API revision 5.
- A Rex server stop kills every task's agent process.
  A restarted server restores the sessions themselves on the same endpoint and state directory, with each block returning as a fresh login shell preserving its working directory.
  Liveness relaunches the dead agent into the restored session; when a session genuinely does not come back, recovery proves the task gone and reclaims it into a fresh tab.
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
```

[`tests/rex-test-safety.sh`](../tests/rex-test-safety.sh) owns private-server isolation, cleanup, capability skips, and startup-failure handling for the real-Rex suites.
The smoke test also stops and restarts its private server to verify passive reads and session-loss reclaim behavior.
[`verification/runtime-backends.md`](verification/runtime-backends.md#rex) records the live evidence.
