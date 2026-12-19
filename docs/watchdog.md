# Assistant watchdog

`bin/fm-watchdog.sh` is a per-machine assistant that keeps firstmate captains and second mates moving when nobody is watching.
It catches the stalls an external supervisor otherwise has to clear by hand: frozen panes, timer loops after compaction, human-only steps, blocking dialogs, unsent input, unread input, unanswered decisions, quota floors, low context, and dead away daemons.
It acts with the cheapest step that can work, and it calls a cheap model only for a judgment a script cannot make.
It writes a short status file an outside reader can check every 40 minutes or so.

The script header owns the commands and files.
This page owns the behavior, the boundaries, and the `config/watchdog` keys.
A separate no-AI host-local typer that only sends one fixed idle prompt is [`captain-nudge.md`](captain-nudge.md); it does not replace this watchdog.

## Where it runs

The watchdog runs outside every agent session, as a launchd agent on macOS or a systemd user service on Linux.
It is never hosted in a terminal pane, so a frozen captain cannot freeze it.

```sh
FM_HOME=<home> bin/fm-watchdog.sh render-launchd > ~/Library/LaunchAgents/$(FM_HOME=<home> bin/fm-watchdog.sh manager-name).plist
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/$(FM_HOME=<home> bin/fm-watchdog.sh manager-name).plist
FM_HOME=<home> bin/fm-watchdog.sh manager-status
```

`render-launchd` also creates `state/watchdog`, because launchd does not create the parent directory of its log file.
The rendered unit captures the current `PATH`, so render it from a shell that can run `claude`, `agy`, `tmux`, `orca`, `herdr`, and `jq`.
When `~/.local/bin` (where `herdr update` installs) exists, every command places it ahead of `/opt/homebrew/bin` and `/usr/local/bin`, or appends it when neither is on `PATH`, so a boot-time `PATH` resolves the same `herdr` as an interactive Firstmate shell.
That applies to every tool there, not only `herdr`, as it does in an interactive shell.
A directory already ahead of those two keeps its place, so an explicit override still wins.
`run` holds a single-instance lock per owner home, so a second copy exits at once.
`once` runs one pass, and `scan` prints what the watchdog sees without acting.

## What it watches

The owner home's `config/watchdog` lists the homes to watch in `homes`; an absent key means the owner home alone.
Each listed home also brings the second mates registered in its `data/secondmates.md`.
The watchdog acts only on recorded endpoints.
A proving heartbeat in `state/heartbeat.json` names the primary terminal.
When that heartbeat does not prove one, the endpoint recorded in `state/.lock-session` names it.
A second mate without its own proving heartbeat uses the parent's `state/<id>.meta`.
The token `unknown` is not an address.
Each home's recorded ship and scout workers are also read for a blocking dialog and a human-only step, from that home's `state/<id>.meta` when `kind` is `ship` or `scout`.
That read uses the same dialog detector and the same away-session page as the home pane, and a human-only step uses the same handling as the home pane.
The watchdog dismisses a known feedback or bug-report dialog on a worker pane, but it does not otherwise answer, nudge, or restart a worker pane.
A worker endpoint that is no longer present is not read as a dialog.
It never lists or sweeps a shared terminal namespace.

Each pass reads only existing records and the recorded pane:

- the pane capture, its composer state, and the backend's busy verdict;
- the session lock holder, its liveness, its instance identity, and its CPU time between passes;
- the activity source's age, and the session transcript's last assistant texts and tool calls;
- the wake queue, captain inbox notes, and open decision records;
- the heartbeat age, the away record, and the away daemon's pid;
- the context left, from the shared context reading (`bin/fm-context-reading-lib.sh`): the derived token percentage when the session's transcript and auto-compact point exist, else the auto-compact footer from the heartbeat, else from the pane.

Pane signatures ignore digits and spinner glyphs, so a ticking clock does not hide a frozen pane.
Permission prompts are read from scrollback.
Other dialogs are read from the visible screen only where the backend gives a viewport capture (tmux, herdr, zellij, rex, tern, and a recorded Orca Droid task), so a dismissed dialog left in scrollback is not read as showing.
A viewport that cannot be read is unknown: no dialog key and no quota pick, and it does not pre-empt a restart, low-context, or timer-loop check.
Other backends, including Orca without a recorded Droid frame, fall back to the last 60 captured rows.

Once per pass, not once per home, the watchdog also samples host memory and swap through [`bin/fm-memory-guard.sh`](../bin/fm-memory-guard.sh), with no daemon of its own.
That script's header owns the readers, the `config/memory-guard` keys, the sample log, the alarm lines, and the reap-scratch classification rules.
An alarm in force is an open gap on every pass, and a new alarm line is an open gap on the pass that prints it.
A sample that fails or times out after 30 seconds is a gap and never stops the pass.
The guard never signals a process; the watchdog also passes `--observe` unless its own `mode` is `act`, so a dry run does not even classify scratch.
The memory guard restarts a process's sustained window after a 600 second gap, so an `interval-secs` above 600 means no process alarm fires.

## Layer check chain

Four layers keep a home supervised: the monitor unit, the watcher arm, the heartbeat and the watchdog.
Each layer is checked by exactly one layer above it, meaning one that supervises it, and session start is the layer above the watchdog.

| Layer | What it is | Checked by |
| --- | --- | --- |
| Monitor unit | `bin/fm-monitor-watchdog.sh` under launchd or systemd, which keeps the home's watcher armed ([watcher continuity](watcher-continuity.md#independent-home-watchdog)) | The watchdog, through the monitor read below |
| Watcher arm | The armed `bin/fm-watch.sh`, which writes the heartbeat | The monitor unit, which arms again after each completed arm |
| Heartbeat | `state/heartbeat.json` | The watchdog, which reports a heartbeat older than `watcher-stale-secs` as a gap |
| Watchdog | `bin/fm-watchdog.sh` under launchd or systemd | Session start, through `manager-status` |

Each `once` pass runs `FM_HOME=<home> bin/fm-monitor-watchdog.sh manager-status` for every watched home and its registered second mates.
It rewrites `<home>/state/monitor-status` atomically as `status=<enabled|disabled|uncovered|unreadable> at=<epoch>`.
`unreadable` means the read printed no `manager:` line, for example because it failed or timed out.
The record hands the monitor unit's status on; the pass takes no action on it.
When `FM_HOME=<home> bin/fm-watchdog.sh manager-status` does not print `manager: enabled`, a full locked session start runs the same read once, through `monitor-read`, and writes the same record.
A lock-refused session start and a context re-emit write nothing.

The monitor unit owns the watcher's re-arm loop.
The opt-in [monitor restart budget](configuration.md#monitor-watchdog-restart-budget-configmonitor-watchdog) delays retries and stops re-arming after repeated failed starts.
A restart-budget page identifies exhausted retries, a corrupt budget file, or a persistence failure.
To clear an exhausted budget by hand, remove `state/.monitor-watchdog-escalated` and `state/.monitor-watchdog-budget`.
A later restart-budget page can fire after that hand-clear.
The script header in [`bin/fm-monitor-watchdog.sh`](../bin/fm-monitor-watchdog.sh) owns the delays, window, files, and escalation path.

When `config/watchdog` has `health-verdict=on`, each `once` pass also runs `bin/fm-health-verdict.sh --write` for every watched home, after the monitor read and the captain record publish.
A transition is compared against the last reported health-verdict state in the incident ledger, so a failed append retries on the next pass.
When `mode` is `act`, it reports a transition to `bin/fm-escalate.sh` without `--wake`, through the owner home's `config/wedge-alarm`, the same way the memory and quota guards use the owner config.
The report call is bounded at 30s, three times the default 10s per-channel notifier timeout.
When `send` is `failed` or `pending`, or the call times out, the status file names that state.
The gate does not re-send an already-appended row, so that gap repeats until the mapped state changes; there is still only one page per transition.
When `mode` is `dry-run`, it still writes the verdict file and does not send a page.
A dry-run hold gap is recorded every pass while an exception state (`dead` or `unconfirmed-past-one-pass`) persists, the same way a failed send stays visible.
Routine states emit nothing.
A pass that sees the same mapped state as the last reported ledger row reports nothing unless a previous send of that state failed or is still pending.
A second consecutive `unconfirmed` is reported as `unconfirmed-past-one-pass`.
A missing verdict file seeds that consecutive count from the last reported health-verdict state.
A missing monitor unit still reads `unknown`.
After an act-mode page, flipping `mode` to `dry-run` or `health-verdict` off can let the home recover and then die again.
The next act-mode pass is then silent, because mapped state still equals the last ledger row of the open episode.
There is no separate close command.
The operator closes that episode with `FM_HOME=<home> bin/fm-escalate.sh report --subject health --signal health-verdict --state cleared`.
That report is the closer [`escalation-gate.md`](escalation-gate.md) names for every signal.
The other remedy is to flip `mode` or `health-verdict` only while the home is healthy.
[`escalation-gate.md`](escalation-gate.md) owns the incident keys.

## Symptoms and the action ladder

Each home gets at most one symptom from the action ladder below per pass, plus independent stall paging.
A home whose restart awaits pickup still runs the stall check and its rate-limited pages until that restart closes, and its health line reads `RESTART-AWAITING-PICKUP`.

| Symptom | Proof | Action |
| --- | --- | --- |
| Agent gone | Lock owner dead: the lock pid has exited, or now runs another process as the lock's own `anchor_pid` and `anchor_start` prove, and the shared lock contract does not prove the recorded session live | Restart once the activity source has been quiet for `restart-quiet-secs`, or with no activity source once the holder has been seen dead that long, even while the home is escalated or past `max-restarts`; the restart backs off by `dead-restart-backoff` and pages the owner each time it starts (see [Restart](#restart)). Nothing is typed into the endpoint of a dead holder, and the other checks in this ladder wait until it is live again. |
| Human-only step | A sign-in, verification-code, OTP, approval, or captcha prompt on the pane, such as `Select login method`, `Paste code here if prompted`, `Enter verification code`, or `Waiting for approval`. The shared detector excludes tool permission dialogs, composer drafts, ordinary conversation, and footer or status text; anchored sign-in errors above the composer still count. The [`fm_wd_human_step` header](../bin/fm-watchdog-lib.sh) owns the screen boundaries | Only a person can complete it, so it is not normal work and nothing is typed into that pane: no key, nudge, Enter, or restart, and the away-daemon, decision, council, and quota-floor checks skip it on that pass. Once the step has shown on every pass for `human-step-secs`, it is escalated once per episode. By day the owner is paged through the home's alert channels, and the page carries no pane text; away or quiet mode by day still pages. Overnight, while the home's [quiet hours](configuration.md#escalation-quiet-hours-configescalation) are in force, including the weekend window, it is not paged; the watchdog writes a `morning-handoff` row to the home's `state/watchdog/human-steps.tsv`, which the away return brief lists under what is waiting on the owner until a later `cleared` row, however long that takes, and marks with a `briefed` row once it has published a brief that shows it. A handed-off step still showing by day that no away return brief has shown is paged once. A page that no channel delivers is not an escalation: the watchdog attempts to save that same handoff row, and the page stays pending and is retried once per `nudge-secs` while the step still shows. A failed handoff write is reported as a gap, never as a saved record, and is retried after `nudge-secs`. A recorded ship or scout worker pane of that home gets this same handling as its own episode, and the other workers and the home keep being handled. The watchdog writes no task status line, decision, or hold for the step, so no PR or deploy waits on it. A worker that meets a step reports it with a `human-step-<slug>` keyed `blocked` line; the away return brief lists that key as a human-only step and never holds its catch-up on it. When the step leaves the pane, its worker endpoint is gone, or its worker is no longer recorded in the home, the watchdog closes the episode and any handoff row. If writing `cleared` fails, it reports a gap and retains the episode for a retry on the next pass. It never counts toward a self-heal issue. |
| Usage-limit auto-wait | A primary pane whose composer zone holds Claude's usage-limit auto-wait footer (`Continuing automatically at <reset>`). The phrase counts on a row below the last prompt row, or above it only on a row that opens by stating the usage limit, so conversation that quotes the phrase does not match. That session takes no turn until the reset, so no in-pane remedy exists | The captain record for that home carries `usage_limit_autowait=1` for that pass. The owner is paged through the home's alert channels at most once per `nudge-secs`, and the page carries no pane text. The page and the status gap name the manual successor path: run `bin/fm-quota-reroute.sh suggest`, then launch a successor on the named pick. The watchdog never kills, relaunches, or types into that primary. On that pass it also skips the away-daemon, decision, council, and quota-floor checks below, because each of them would type into the same pane. The auto-wait is a provider quota condition, so its pages never count toward a self-heal issue. An ordinary idle primary is not paged. |
| Blocking dialog | Dialog structure on the visible screen | Feedback or bug-report dialog: only an exact known Claude, Antigravity, or Codex dialog at the bottom of the screen counts, and when the pane's harness is recorded only that harness's dialog counts, and the watchdog presses that dialog's skip key (`0` or `Escape`), never a send choice, `Enter`, or text. It presses at most one skip key while that dialog, through its input box, stays the same; a digit in the footer or in the rows under it does not count as a change, so a ticking status line does not authorize another key. The press goes through the claim shared with the watcher and the away daemon (`fm_control_dismiss_feedback_dialog` in `bin/fm-control-lib.sh`). A dialog still showing after that key is reported as a gap. A dialog whose skip key the pane's terminal cannot deliver for its harness, such as `Escape` on an Orca terminal outside Droid or a Droid terminal without a recorded task identity, gets no key and is reported as a gap. This gap is recorded in dry-run as well as act, so a dry run never claims it would press a key the terminal cannot deliver. Model picker: the judge picks an option that keeps work going without spending, signing in, or buying; a picker that names an owner-reserved category or whose text looks like a secret is held as a gap and no model sees it. Words count from the rows below a rule above the options, or from all the last rows when no rule proves the boundary, so a picker under conversation with such a word also holds. Permission classification uses the current picker's rows, as described in [Worker permission prompts](#worker-permission-prompts), so a permission phrase in an earlier conversation paragraph does not count. Model and limit words count from the ruled rows above the options, or else from the paragraph above the options. An option label never counts. Only a row that opens by stating the limit or the switch proves a limit picker, such as `You have hit your weekly limit`, `Usage limit reached`, or `Switch to another model`. A bare model name, the word credits, or a bare `rate limit`, `usage limit`, `limit reached`, or `limit resets` does not. A usage-limit picker is not judged and gets no key: the watchdog writes a ledger row and a gap that names the eligible candidate from `reroute-candidates` when `quota-axi` and `bin/fm-quota-reroute.sh` find one. A recorded ship or scout worker pane of that home gets this same usage-limit handling, once per home or worker per `nudge-secs`, and the watchdog sends it no key. Any other picker is an unproven question: it gets no key and is reported as a gap. Permission: never answered with a yes; a recorded worker prompt is routed as described in [Worker permission prompts](#worker-permission-prompts), and any prompt it does not decline or relaunch is reported as a gap. While the home's away record is in away mode, not quiet mode, the owner is also paged through the home's alert channels, because nobody else will answer the dialog. The page carries no dialog text. A recorded ship or scout worker pane of that home gets this same permission page, with its own `nudge-secs` window, and the watchdog sends it no key. The ledger row records which dialog fired, with its text withheld for a credential or sign-in stop, and otherwise when it looks like a secret. With alerts off or no channel, the page is recorded as refused and reported as a gap. The judge is asked about a picker at most once per `nudge-secs`, including in dry-run, and each answer comes from the pane of that pass. After two keys in an hour on one pane that leave the dialog showing, no more keys are pressed on that pane, no judge is asked, and the gap is reported. |
| Restart requested | `state/.watchdog-restart-request`, or context left at or below `restart-at-percent`. The owning reading decides: the derived percentage when it exists, else the footer. With neither, the context is unknown and never asks for a restart by itself. Low context never asks while the session's published auto-compact point says its cycle ends in auto-compaction ([early handoff trigger](configuration.md#early-handoff-trigger-confighandoff-trigger)), because that session's routine reset is the compaction. A cycle that planned a fresh start whose launch then failed while the session kept the lock reads as auto-compaction too, so the watchdog never restarts the surviving session. The watchdog holds the launcher's launch lock from its last read of the reset through a low-context restart, and it holds the restart as a gap while a launch is under way. A heartbeat footer counts only for the current session and under `watcher-stale-secs`. The low-context nudge, and so its ledger row, names both readings. | This applies only while a restart can run. Restart off, an escalated home, `do-not-touch`, no activity source, no `restart-command`, a backend with no launcher, a missing lock holder or mismatched anchor, or a time inside `restart-secs` is a gap, and the symptoms below still act. So is low context when the composer cannot take the nudge. A stable draft is handled as unsent input first, so the nudge can be delivered. Low context first nudges the session to write a full `data/handoff-*.md` and then `state/.watchdog-restart-request`. A handoff newer than the nudge plus the request file allows the restart after `restart-quiet-secs` of quiet. After `handoff-wait-secs` without both, the restart uses the lean handoff and the status file records the gap. A request with no earlier nudge restarts after the quiet time. The wait starts only when the nudge is delivered, and a nudge older than twice `handoff-wait-secs` no longer counts, so a later low asks again. |
| Timer loop | Three of the last five assistant texts repeat with only timer tools between them. A rapid burst is recovered without waiting input when the transcript has moved within `rapid-loop-secs`; older repeats need input that has waited `owed-input-secs`. An old burst with no waiting input is no loop. | Nudge, then restart, without claiming input is waiting. Near repeats go to the judge first, and only once input has waited `owed-input-secs`, with the recent assistant texts and tool calls. Events that look like a secret or name an owner-reserved category go to no model and leave the near repeat unconfirmed, with a reported gap. Only a `LOOP` answer takes this row. Any other answer, or no answer, leaves the rows below to run. An answer stands for `owed-input-secs`, and after that for as long as those events stay the same. |
| Frozen | Pane and activity source unchanged for `frozen-secs` while input has waited as long | Nudge, then restart. When the nudges are spent and the restart does not start (restart off, escalated, held, refused, or dry-run), the nudge repeats at `nudge-secs` so queued input is never left without a doorbell. A running turn holds instead. |
| Unsent input | The composer holds the same pending text on two passes with no running turn | Press Enter once per two hours, unless a row from the first prompt row to the end of the window names a merge, deploy, release, publish, or force push; that refusal is reported as a gap. Rule and footer rows hide nothing from this check, and conversation rows above the first prompt row do not count. Enter also needs the whole draft proven. A bordered last prompt row needs a closed box with both borders inside the window. A plain last prompt row needs two equal rules of 40 or more characters at column 0 around it. Draft rows sit indented under the prompt glyph, so such a rule is the harness's. Any other draft gets no Enter and a reported gap: a plain or bare composer, an indented composer such as Grok or Cursor, a left-bar composer, a Claude composer on a named session whose top rule carries a title, a paste placeholder, or a draft taller than the read window or the capture. These are reported gaps and not supported coverage. |
| Unread input | Input has waited `owed-input-secs` with no running turn | Nudge. |
| Heartbeat frozen | A live lock owner has a heartbeat older than `heartbeat-frozen-secs`, after the existing ladder checks | Record the stale heartbeat and nudge an empty idle composer; wait `heartbeat-restart-secs` before using the configured restart path when no verified session activity follows, repeat the rate-limited nudge after a response if the heartbeat stays stale, and hold during a pending handoff, active work, draft, or known quota condition without changing account pins. |

Heartbeat recovery requires a delivery receipt for the current lock owner and process instance, so dry runs, interrupted delivery, empty submit verdicts, the verdicts `send-failed`, `pending`, and `pending-unproven`, and receipts from previous sessions cannot authorize its restart.
A successful submit with verdict `unknown` still counts for the same live owner, because an unreadable pane after submit does not prove a failed delivery.
It uses the existing activity sources and holds the existing handoff launch lock through its final checks and restart.

The frozen and restart paths need an activity source, and the agent-gone path uses one when it exists, the newest of these stamps that is not later than the watchdog clock:

- `transcript`: the modification time of the session's Claude transcript, the only transcript layout read;
- `wake-ack`: the newest `ack` row among the last 2000 rows of the home's own `state/wake-ledger.tsv` (`bin/fm-wake-ledger-lib.sh` owns the rows), except a row the away daemon named as its own in `state/.supervise-daemon.acks`, so only the session's own acknowledgement of a handled wake counts;
- `busy-state`: for a second mate, the `ts` of the parent's `state/<id>.busy-state` record when the record is valid for the current incarnation and its source is trusted for the harness in the parent's `state/<id>.meta` (`bin/fm-busy-lib.sh` owns the record);
- `turn-ended`: for a second mate, the modification time of the parent's `state/<id>.turn-ended` marker;
- `session-lock`: for a second mate, the newest modification time of its home's `state/.lock` and `state/.lock-session`, which its session writes when it takes the lock, so a mate that has not yet acknowledged a wake is still measured.

The timer-loop row still reads only the transcript, so a home with no transcript gets no loop check.
A subject with none of these sources has no activity source, so those restarts are unavailable for it; its health line reads `NO-ACTIVITY-SOURCE` instead of `ok`, and the status file lists the gap.
A healthy line names the source of its last turn.
A subject with no recorded terminal endpoint has no pane view.
That includes a primary whose lock sidecar names no concrete endpoint, and a heartbeat whose terminal is unknown or whose session is not the one holding the lock when that sidecar also names none.
Its health line reads `NO-ENDPOINT` instead of `ok`, and the status file lists the gap.

These checks run on every pass as well:

- An away record with a dead away daemon gets a nudge to re-arm it.
- A watcher heartbeat older than `watcher-stale-secs` is reported as a gap.
- A herdr pane read, of the home pane or of a worker pane, that fails because the session's running server refuses every `herdr` client on `PATH` as a protocol mismatch is reported as a gap naming both versions and protocols, and whether the server is stale or the client is behind; the watchdog never starts, stops, or restarts that server.
- A stall page tells the owner that a home has stopped moving, whatever its process or heartbeat shows.
  It reads only the home's own records, so a live session-lock holder, a fresh heartbeat, a running turn, or a busy pane cannot hide a stall, and a dead holder does not stop the page.
  It pages on two triggers, as ledger symptoms `stall-input` and `stall-pr`.
  `stall-input` fires when a wake-queue row or a captain inbox note has waited at least `stall-secs` while at least one ship or scout task is in flight.
  A task whose latest status is `done` or `failed` is not in flight, read past `resolved` and `captain-held` lines because those close a decision and do not report the work.
  A ship in `no-mistakes` mode, including an empty mode, stays in flight after its pre-validation `done`, the pipeline handoff; `fm_dod_should_gate_ship_done` in `bin/fm-dod-lib.sh` owns which reports count as finished.
  `stall-pr` fires when a ship task with `yolo=on` has a finished latest `done` status that reports its PR after the leading `PR`, at least `stall-secs` old, and the task has no merge-notification record for that PR (`bin/fm-dod-lib.sh` owns the done-note read, and `bin/fm-pr-lib.sh` owns the URL and the record).
  Declared waits stay quiet: a task the declared-wait read still holds (`status_declared_wait_line` in `bin/fm-classify-lib.sh`) is not in flight, and a wake row about that task or its recorded endpoint does not count.
  For `stall-pr`, the owner's waits stay quiet too: a PR that waits on the owner's merge word (`yolo=off`), a task the captain holds (`bin/fm-captain-hold.sh open`), and a Gerrit change, which firstmate never lands.
  A hold that cannot be read does not hide the PR.
  Each trigger is a gap on every pass, including the pass that starts a restart and passes awaiting its pickup, and pages the home's [alert channels](wedge-alarm.md#channels) at most once per `stall-page-secs` per home.
  The page carries counts, ages, and PR URLs, never input or pane text; it types nothing, restarts nothing, lands nothing, and never touches the session lock.
- Decisions open longer than `decision-secs` get one rolled-up nudge per home.
  A window later, the oldest unsettled decision goes to a council of blind seats, at most `council-per-pass` per home per pass.
  [The decision council](#the-decision-council) owns what a council needs, what it records, and when it acts.
- A task whose latest status is a quota pause or block, or a pane showing a usage-limit picker, gets a ledger row and a gap that names the eligible candidate from `reroute-candidates` when `quota-axi` and `bin/fm-quota-reroute.sh` find one.
  The Signals paragraph in [`bin/fm-quota-reroute.sh`](../bin/fm-quota-reroute.sh) owns Claude-tooling.
  [`bin/fm-watchdog.sh`](../bin/fm-watchdog.sh) owns that picker observation.
  The verb header in [`bin/fm-control.sh`](../bin/fm-control.sh) owns close policy.
  The watchdog never changes the runtime.
  The live runbook is [`verification/quota-reroute.md`](verification/quota-reroute.md).
- Unless `quota-guard=off`, a primary home's quota guard runs at kickoff, every `quota-guard-every-secs`, and on each limit warning.
  Kickoff is the first check of a home, or the first pass after a supervisor's session lock changed holder.
  A check records the lock holders it started with, so a holder change that lands during a check still makes the next pass a kickoff, and the new session inherits no primary harness or account.
  A home whose restart awaits pickup gets no check on that pass, nor does the pass that starts its restart, and a worker's or second mate's limit warning that would check it is only recorded.
  A limit warning is a usage-limit picker or auto-wait footer on a supervisor pane or on a recorded worker pane.
  A second mate on the auto-wait is handled like an auto-wait primary, except that its footer is a limit warning instead of a page: nothing is typed into its pane on that pass, and the side checks are skipped.
  The guard reads `quota-axi` for every pool a supervisor runs on, and stale or unmeasured quota counts as unknown, never as headroom.
  `quota-axi` has no read scoped to one Pi root, so a Pi member or Pi reroute candidate pinned to a root other than `~/.pi/agent` is its own pool and reads as unknown.
  The primary is judged on the Claude account that holds its transcript, a provider-prefixed model such as OMP's `openai-codex/gpt-5.4` is judged on its bare model's scope, and a supervisor with no recorded model is unknown while any model scope of its pool is short, exhausted, or has no projected runway.
  A check that a second mate's or worker's warning runs keeps the primary harness and account the last check recorded, while the same session-lock holder is live.
  The primary is a supervisor only while its session-lock owner is live, even when a caller names its harness; a Codex owner whose lock pid exited stays live while the shared lock contract still proves its recorded session live.
  A check that names a move writes a ledger row, and a live primary gets one nudge with the report path for each such check, whether a pass or a limit warning ran it.
  The nudge asks the primary to move each steered worker with `bin/fm-control.sh relaunch` on its pick, and to fail each supervisor over with `bin/fm-supervisor-failover.sh`, which makes its own choice ([supervisor failover](configuration.md#supervisor-failover)).
  Before that nudge the watchdog reads the lock again, so a primary whose lock holder died or changed while the check ran is not nudged.
  A nudge whose record or submit failed does not count, so a later pass sends it again once `nudge-secs` has passed.
  While the last check is not ok, its result line stays a gap.
  The guard names a move for each worker on a short or exhausted supervisor pool first, so that pool is kept for its supervisors.
  A supervisor whose pool is short or exhausted gets a failover pick, so it can hand off before its pool runs out: another signed-in Claude account with headroom first, then a reroute candidate on another pool.
  A pick needs a fresh ok read of its own on a pool no other member finds short, exhausted, or unknown, counting live workers on pools no supervisor uses, and a second mate, which relaunches on its own pin, gets only a reroute candidate.
  A Claude candidate is judged on the account the relaunching home's pin names, a second mate's own pin first; in a home that declares `config/claude-accounts`, a worker's Claude candidate names the first declared account with headroom, so its relaunch passes `--account`, and the reroute choice judges that candidate on the declared account's own read.
  It never changes an account pin, opens a sign-in, relaunches anything, or spends.
  Every limit warning is recorded with its subject, account, and model, whether the guard is on or off, at most once per `nudge-secs` per pane; a record that failed is tried again on the next pass, a check that fails after the record is a gap that never records the dialog again, and a second mate's warning is recorded in its parent home.
  [`bin/fm-quota-guard.sh`](../bin/fm-quota-guard.sh) owns the pools, verdicts, moves, and files.

A nudge is written as a record-backed operational input in the subject's own home and typed into its pane as the record's doorbell.
It is never a captain inbox note, so a session cannot mistake it for the owner.
The text says it comes from the automated watchdog.

## Worker permission prompts

On each pass the watchdog reads the screen of every recorded ship or scout worker pane through `bin/fm-permission-prompt.sh`, which names one verdict for a prompt there.
The watchdog never selects a yes option, never presses Enter or a digit on a permission prompt, and never types text into one.
The classifier recognizes only exact known dialogs: the recorded Claude tool-approval prompt, the Claude and Antigravity workspace-trust dialogs, the external-imports, bypass-confirmation, and hook-review dialogs, the recorded Codex CLI 0.151.0 command-approval and hook-review dialogs (whose whole lowercase footer `Press enter to confirm or esc to cancel` must be the last row), the two recorded Codex CLI 0.172.0 startup pickers, a terminal yes/no confirmation on the last row, and the pickers the watchdog's own dialog detector reads (`fm_wd_pane_dialog` in `bin/fm-watchdog-lib.sh`).
The fixed text of the external-imports, bypass-confirmation, and trust dialogs, such as their security-docs lines, is never read for a hard stop.
Only the rows those dialogs do not fix are read: an imports dialog's listed paths and a trust dialog's workspace rows, so a hard-stop word there turns the hold or the relaunch into a keyed stop.
That check reads the whole hard-stop vocabulary, so a workspace path such as `.../fm-release-notes` is a keyed stop rather than a relaunch; it presses no key either way.
A trust dialog whose `Accessing workspace:` row cannot be found is held as `trust-unproven` rather than relaunched.
An imports dialog's list is the run of rows below its `External imports:` row up to the next blank row, so a wrapped path is read whole, and the dialog is found anywhere in the capture.
A Codex dialog is read only when its heading sits within the 40 rows above its footer, and every row from that heading through the footer is checked for a hard stop.
An imports or bypass dialog counts only when its footer is the last row right below its answer rows, so one left in scrollback above a current prompt is not read.
The Codex first-run sign-in picker is proven by its `1. Sign in with ChatGPT` option, a second numbered option, one cursor row, and a `Press enter to continue` last row.
The Codex background-server settings picker is proven by its heading, its three option rows in order, one cursor row, and `3. Cancel` as the last row; only the settings rows it lists are read for a hard stop.
A picker that lists no settings rows under its `Restart will use these shared feature settings:` row is a `reserved` hard stop, because rows that cannot be found cannot be read.
A terminal yes/no confirmation is the last non-blank row ending in a bracketed or parenthesized yes/no choice, such as `[y/N]`, `(yes/no)`, or `(yes/no/[fingerprint])`, or in `Press y|Y for Yes, any other key for No`, with an optional `?` or `:` after it; `fm_composer_yes_no_prompt` in `bin/fm-composer-lib.sh` owns that row.
Its last 20 non-blank rows are read for a hard stop, across blank rows, because the warning such a prompt confirms usually sits a paragraph above it.
A screen with none of those gets no verdict, so a password input or another terminal prompt that is not a yes/no confirmation gets no gap, page, or key from this path.
The submit guard (`fm_composer_blocking_dialog` in `bin/fm-composer-lib.sh`) names the two Codex startup pickers and the yes/no confirmation too, so no instruction, doorbell, or Enter is typed into one, and the watchdog sends its own instruction only after Escape when the composer reads as proven empty.
Hard-stop words are also read with shell quotes and backslashes removed, so `git reset "--hard"` reads as `--hard`.
Escape is the only key it sends, and only to a proven tool-approval prompt.
A worker whose terminal cannot take Escape for its harness (`fm_control_backend_supports_key` in `bin/fm-control-lib.sh`), such as a Claude worker on Orca, is held before any decline is recorded.
One pass at a time may press a key on, relaunch, or write the open marker of one worker, so overlapping passes never both send an Escape or both write a blocked line; it is the shared pid lock (`fm_lock_try_acquire` in `bin/fm-wake-lib.sh`), so a lock whose holder process is gone is reclaimed under that lock's steal mutex, and two passes reclaiming it never both hold it.
Only a proven screen structure leads to an action: words inside a command, or conversation above the prompt, never turn a prompt into a trust dialog, a hold, or a route.
A question picker's hard stops and word-based holds, and a model-switch picker's hard stops, read only its own rows, from the top of the paragraph that holds its first option row (its last `1.` or `1)` row at or above the cursor row, or the cursor row itself when the options are unnumbered) through the end of the screen, plus the paragraph above when the options open their own paragraph (the picker's title), so conversation above a blank row never makes it a hard stop or a hold; conversation drawn directly against the picker can, and neither presses a key.
A usage-limit picker belongs to the usage-limit path, so offering paid usage among its answers is not a spend prompt.
The numbered rows of its other answers are not read for a hard stop: its title, its footer, the answer under the cursor (the one Enter would take), and every wrapped row are.
A row is an answer row only when its number is the next one in the picker's count from 1, so a wrapped row that starts with a number is still read.
A usage-limit picker with no numbered cursor row is checked whole.
A screen labelled a permission prompt is labelled again from that paragraph, so a quoted `Do you want to proceed?` in the conversation never turns an ordinary question picker into a permission prompt; a paragraph that still reads as a permission prompt keeps every row, so the command above its question is still checked, and a Codex dialog is read whole, from its heading through its footer.
A trust relaunch whose pending ledger row cannot be written is never started, so the relaunch window always has its record; the dialog is held instead.
Under the worker's lock the pane is read again, and only that fresh verdict is acted on: a pass whose own read came before a newer prompt never resolves, replaces, declines, or relaunches on its older screen, and a failed read, including a dialog read that returns `unknown`, writes nothing and keeps any reported prompt open.
A credential or sign-in reason from either read is kept for the page, so a pane text that named a credential is never recorded even when the fresh read finds another hard stop.
The prompt rows are the rows below the nearest full-width rule above the last row.
A rule with an odd number of dashed command-box rows below it sits inside the command preview, such as a heredoc, so the search goes on to the rule above it.
The chosen rule may have at most the box's two dashed rows below it, and any dashed row above it within the search window makes the boundary unproven.
A tool-approval prompt whose boundary cannot be proven this way is held, so the whole command is always read.
Before that hold, the last 60 rows are checked for a hard stop, because a rule inside the command can end the prompt rows below a visible destructive command.
Those rows can include conversation above the box, so its blocked line can name a category from that conversation; it presses no key either way.
The rows are read both joined with spaces and joined with nothing, so a soft-wrapped command still reads as one word.

| Verdict | What the screen shows | What the watchdog does |
| --- | --- | --- |
| `hold` | An external-imports, bypass-confirmation, or hook-review dialog, whose cursor rests on a declining or reviewing choice; the Codex background-server settings picker (`daemon-settings`); a terminal yes/no confirmation (`generic-confirm`); a prompt whose structure is not proven; or a proven tool-approval prompt on a worker whose recorded harness is not `claude` or whose terminal cannot take Escape (a worker whose pane cannot be captured is never classified) | No key. One `blocked [key=permission-prompt-held]` line in the worker's status file, plus the gap and away page that dialog already gets, also when the screen is a Codex or hook-review dialog that the dialog detector does not label. |
| `hardstop` | A credential, keychain, password-store (`pass`, `gopass`, `bw`, `lpass`), password, token, authorization-header, kubeconfig, credentialed URL (any text `fm_secret_like` in `bin/fm-secret-lib.sh` matches), environment-dump (bare, wrapped, or with options), sign-in, one-time or authentication code, verification-code, add-funds or paid-usage, destructive (such as any `rm`, `git restore`, `git clean`, `git reset --hard`, a truncating `: >` redirect, a forced `mv`, any `git checkout` that does not create a branch, a branch-deleting push, or a tmux kill, with or without git's global options), release (such as a merge, deploy, tag, or push to a default branch), or owner-reserved prompt or picker, including a model-switch picker, a usage-limit picker whose title or cursor answer names one, the Codex first-run sign-in picker, and a terminal yes/no confirmation with such a word in its last 20 rows, or one that is OpenSSH's unknown-host-key question (its `/[fingerprint]` answer); a screen with no recognized dialog gets no verdict, so conversation text that mentions a password does not | No key. One `blocked [key=permission-prompt-hardstop]` line that names only the category, never the prompt text, plus the waiting gap and away page, also when the screen is a picker rather than a permission dialog. The key is owner-reserved whatever the line says, so no council or judge ever sees it. When another writer closes the key, such as an `fm-send --resolve-key` answer, the next hard stop on that worker is reported again. A decline that only waits for a later pass, with no blocked line, is not paged. |
| `trust` | The Claude workspace-trust dialog, proven by its heading and answer rows and read before any other dialog check; its answer rows end the screen with no composer, separator, or later picker below, so a trust dialog left in scrollback is never read as the current one | No key. On an Orca worker, one controlled relaunch through `bin/fm-control.sh <id> relaunch`, which closes the recorded terminal without a key, and whose spawn pre-registers trust (`bin/fm-claude-trust.sh`) and refuses to launch when it cannot, so it does not raise the dialog again. A refused relaunch, or a dialog still showing inside `permission-relaunch-secs`, is held. The Antigravity trust dialog is held as `trust-relaunch-answers` and never relaunched, because an Antigravity spawn whose pre-registration fails answers the dialog with Enter. A trust dialog on another harness is held. A hard-stop word in its workspace rows makes it a hard stop instead. On any other backend the dialog is held and never relaunched, because fm-control's stop there presses the harness's interrupt key into a worker still recorded as busy, which a worker that never got past the dialog usually is. |
| `route` | A Claude tool-approval prompt with a proven structure on a worker whose recorded harness is `claude` and whose terminal can take Escape: a `Do you want to ...?` question under a rule, the cursor on `1. Yes` as the only cursor row, a `No` option, and an `Esc to cancel` footer | Re-capture and re-classify the same prompt, press Escape once, which cancels the tool call without running it, and check that the prompt is gone. Then send the worker a durable inbox instruction through `bin/fm-send.sh` to rewrite the command into a form that needs no approval, or to append a `blocked:` status line when it cannot. The instruction's doorbell types a line and Enter, so it goes only when the screen after Escape shows no dialog and no prompt and the composer reads as proven empty; otherwise the new prompt is reported as held or as a hard stop and nothing is sent. |

Each prompt is identified by a checksum of its rows.
The same prompt declined once is held the second time, and at most `permission-decline-cap` declines go to one worker in an hour; past either guard the prompt is held.
A prompt still showing after Escape on three looks, a second apart after `key-settle-secs`, is recorded as failed and held.
The checksum is kept before the key and every attempt counts toward the cap, so one prompt never gets a second Escape, even after a failed or unconfirmed one.
A checksum or attempt that cannot be saved presses nothing, and the prompt is held.
A decline whose instruction could not be sent is held, and the instruction is not retried when that line resolves.
A worker on the `do-not-touch` list is held, never declined or relaunched.
Each blocked line is written once per key while it stays open, and a `resolved` line with the same key closes it once a fresh capture under the worker lock proves that permission prompt is gone.
A replacement human-only step follows the handling in the symptom table; it clears the obsolete permission marker under that lock and receives no key.
`state/watchdog/permission/` keeps the open prompt and the declined checksums for each worker.
Those files are not pruned when a worker is cleaned up, so the same prompt rows on that task are held for the life of the home.
Dry-run records what would happen in the ledger and writes no status line and sends no key.
`permission-route=off` runs no classifier, so only the dialogs `fm_wd_pane_dialog` reads get the report-only gap and page, as before this route; a Codex or Antigravity dialog that detector does not read gets neither.
A sign-in picker that names a one-time code is a human-only step first, so the handling in the symptom table owns it and it gets no second line here; the sign-in verdict covers the picker that reader does not see, such as one whose cursor rests on another option.

No Antigravity approval dialog is classified, because none is recorded: this route holds only the Antigravity trust dialog, and any other Antigravity prompt gets a verdict only when it is one of the shapes above.
No prompt is approved under an unattended policy, because agent-kit publishes none for permission prompts; `bin/fm-permission-route.sh`'s header names where such a policy would be read.

### The worker's own permission hook

A Claude ship or scout worker also runs `bin/fm-permission-route.sh` as its `PermissionRequest` hook, wired by `bin/fm-spawn.sh`; that script's header owns its checks, records, and commands.
The hook acts only when the session carries `AK_LIFECYCLE_POLICY=unattended`, runs before the prompt is drawn, works on every backend, and needs no watchdog.
It never grants a request.
It refuses one proven prompt class with a fix instruction: a Bash command that Claude Code cannot check under bypass because an unquoted heredoc body carries a backtick.
It holds every other request by printing nothing, so the prompt stays for a person, and it writes one `blocked` line under the same two keys as the table above.
A request that names a credential, sign-in, spend, security, destructive, production, or release category, or whose text cannot be read whole, is written under `permission-prompt-hardstop`; every other hold is written under `permission-prompt-held`.
Every distinct request under `permission-prompt-hardstop` gets its own line, and requests that cannot be read share one; `permission-prompt-held` takes at most 20 waiting requests per worker, and a request past that limit joins the decision that is already open, which then stays open until the pane is proven clear, the session ends, or the supervisor answers.

The hook and the watchdog report one prompt as one open decision:

- The watchdog writes no second `blocked` line for a key the hook already holds open.
- While the hook holds a request under `permission-prompt-hardstop`, the watchdog never declines a prompt on that worker, starts no trust relaunch there, and reports a held or declinable prompt or a workspace-trust dialog there as a hard stop; a hold that exists but cannot be read counts as such a hold.
- A hard stop on the pane closes an open `permission-prompt-held` line for the same worker.
- The hook closes its own line when the held request finishes or the session ends.
  Under `permission-prompt-hardstop` a finished tool call closes a request only when its whole input is the same; under `permission-prompt-held` a Bash call with another description, timeout, or background flag is still the same request.
- The watchdog closes the hook's `permission-prompt-held` line when the pane shows an empty composer, no dialog, no prompt, and no human-only step, and the newest hold is at least 15 seconds old (`FM_PERMISSION_ROUTE_PANE_CLEAR_SECS`).
- The watchdog never closes the hook's `permission-prompt-hardstop` line, whatever the pane shows; it closes when the held request finishes, the session ends, or the supervisor answers it.
  A request a person answers "no" reports no end, so that line, and the hard stop it puts on the worker's other prompts, stays until the supervisor closes the key.

## Restart

A restart of a live session needs every one of these:

- `restart=on` and `mode=act`;
- a running-turn verdict of no and a measured CPU rate below `cpu-busy-pct`, where an unknown reading of either one holds;
- at least two independent kinds of signal, from rendered, filesystem, kernel, and records;
- a live lock holder that matches its recorded instance, with the lock recording that process's `anchor_pid` and `anchor_start`; a lock without a start time proves nothing about the running pid, so it is never signaled;
- an endpoint that is not on `do-not-touch`;
- fewer than `max-restarts` restarts for that home in the last day;
- at least `restart-secs` since the last restart of that home, for any symptom; a sooner restart holds and is reported as a gap.

A dead lock holder has its own, shorter list: `restart=on`, `mode=act`, an endpoint that is not on `do-not-touch`, and `restart-quiet-secs` of activity quiet.
The running-turn, CPU, signal-count, `max-restarts`, and `restart-secs` brakes and escalation brake only the stopping of a live session, so a dead holder is restarted escalated or not, and a dead-holder restart never writes an escalation.
A lock pid that now runs another process, which the lock's own `anchor_pid` and `anchor_start` prove, counts as a dead holder; that process is never signaled.
Its own brake is `dead-restart-backoff`: with N restarts of the home in the last day, the next waits the Nth listed seconds after the latest one, the last entry repeating (default `60,300,900`: 60 seconds after one restart, 300 after two, 900 after three or more).
Every restart that reached its launch counts, including a launch that failed; a dry-run record and an attempt stopped before the launch do not.
The lock is read again right before the launch, after the handoff is written, and a lock taken or a holder seen live since the pass read it dead launches nothing.
Before a live holder is stopped, its owner is proven again, and a changed owner is never signaled.
Each dead-holder restart pages the owner through the home's alert channels.

A primary restart writes a lean handoff under `data/watchdog/handoffs/`, stops the old session process, and opens a new terminal on the same backend with `restart-command` and a prompt naming the handoff.
The prompt names the handoff by path and does not include its text.
A document over the launch line cap warns, and the launch still passes only the path ([early handoff trigger](configuration.md#early-handoff-trigger-confighandoff-trigger)).
A muse `restart-command` with no approval-off flag is launched with `--yolo` added, as the key table states, and the restart's ledger row says `--yolo added by default`.
A proven draft goes into the handoff as an unsubmitted note, from the prompt row down to the last long rule below it. A rule with draft text below it stays in the note. A draft in a closed box runs from the box's first prompt row to its last body row, keeping inner rules and quoted rows. A non-empty Orca draft field also goes in, marked as an unsent draft or a harness suggestion. A draft proven present whose boundary is not proven, such as a plain composer or a paste placeholder on a composer that is not unknown, becomes a gap line in the handoff and the status file; Enter is still never pressed on it. An unknown composer, an empty capture, or a failed read with no draft text is no lost draft: the handoff says the composer state was unknown and no draft was seen.
On tmux the new window joins the old session; when that session closed with the old session process, a new session takes its place.
The new session proves it took over by running the `pickup <token>` command from that prompt after it holds the session lock; pickup also moves the [captain record](#captain-record).
The next pass marks the restart done only when that pickup record exists, a new live process holds the lock, and the away daemon runs again when the home is away.
A second mate restart goes through its parent with `bin/fm-control.sh <id> relaunch --note-file <handoff>`, which owns checkpoint and rollback.
A zero exit from that relaunch is not a pickup, because the handoff never reaches the second mate's session.
The restart stays pending until a pass finds a new live process in the second mate's `state/.lock` whose pid `state/.session-start-complete` also names, written by its session start within `pickup-secs` of the restart's start.
With no such proof within `pickup-secs`, the restart is marked failed and a self-heal issue is filed, the same as an unproven primary pickup.
A captain quit on purpose leaves the same dead lock as a crash, so the watchdog restarts it. To stop a home from being restarted, list it in `do-not-touch`.
Restarting `max-restarts` times in a day stops further restarts of a live session for that home, writes `state/watchdog/escalated/<home-basename>-<path-cksum>`, and files a self-heal issue; remove that file after review to re-enable restarts.
The escalation also lifts itself, with an `escalation cleared` ledger row, once every pass for `escalation-clear-secs` has read the home ok: a live proven owner with an endpoint and no symptom, where an owner proven only by its lock anchor counts only when the lock records its pid's start time, and a daemon, session-scan, or Windows owner proof counts as it stands. A pass that is not ok, a pass with an unhandled-input or ready-PR stall, a pass awaiting a restart pickup, or a stretch of more than three `interval-secs` with no pass restarts that streak.

## The decision council

The decision path is the decision nudge, the council, and the ruling nudge.
It acts when `decisions=act`, and an unset `decisions` follows `mode`, so a home can let the decision path act while key presses, Enter, and restarts stay a dry run.
Any other `decisions` value is a dry run, which records `would convene council`, calls no seat, and returns no actionable answer even when a prior ruling exists.

A council is a set of blind seats that each answer `PROCEED <label>` or `HOLD` to one decision record.
For a known unreachable timing flake, a `PROCEED` answer must also identify approval now or deferral, and the seats must agree on both the option and that meaning.
The complete record is checked for reserved conditions; a record beyond the council context limit is refused rather than shortened.
For a native gate escalation, the watchdog verifies the current parked run, step and finding IDs, then combines the visible gate evidence with the task's findings snapshot before applying these checks.
Live finding descriptions remain unless they exactly match a snapshot description, so a stale snapshot cannot hide a changed failure.
An unverifiable pointer stays held.
The seats must span at least two model families, read from each seat's model name and then its harness.
A seat whose family is unknown does not count, and seats of one family are refused with no model call and a gap.
A council seat uses `council-call-max-usd` and `council-timeout-secs`, which default to the judge's own limits, and it counts against `daily-max-usd` like every other call.

Each decision gets one council, for its task and key.

- A unanimous `PROCEED` writes a ruling file under `data/watchdog/rulings/` and nudges the session to apply it.
  The supervisor applies a ruling; the watchdog never sends one to a worker.
  A ruling whose decision is still open stays in the status file as an unapplied ruling.
- Any other outcome in which a seat answered writes a record under `data/watchdog/no-rulings/` with every seat's answer, and the decision is held for the owner as a gap on every pass.
  The dissent is in that record and in the ledger row.
- A council in which no seat answered records nothing final, so a later pass may convene it again after `council-secs`.

A valid ruling or no-ruling record is final: no later pass and no repeated command convenes that task and key again.
Apart from the revisit below, removing the record file is the only way to allow a new council, and that is the owner's or the supervisor's act.
The one documented exception is that revisit: `fm-watchdog.sh council --revisit` with a `--record-file` carrying a later standing order or supervisor nudge that contradicts the recorded outcome convenes once more on the new record, and archives that outcome under `data/watchdog/revisits/` only when the new council publishes a ruling or no-ruling record; a failed, refused, or busy revisit leaves the prior outcome in place.
A revisit whose record matches the stored evidence after whitespace normalization and exclusion of native parked age replays the prior outcome without calling any seat.
Re-asking on contradicting evidence is a revisit, never a silent re-roll, and an automatic pass never revisits on its own.
A council records agreement as evidence for the supervisor; it is never the owner's approval.
A record that establishes a known unreachable timing flake as the sole remaining failure after the once-rerun is put to the seats with a default: approve the park, labeled approved, not clean, on whichever option approves it.
When all seats choose the same option and explicitly identify it as approving the park now, the ruling retains that qualification in the persisted ruling, command output, ledger, status and ruling nudge, including replay and revisits.
A rerun or hold option carries no approval qualification.
[`ask-user-authority`](../.agents/skills/ask-user-authority/SKILL.md) owns when that default applies to a parked test step.

`fm-watchdog.sh council` convenes the same council on demand, for a supervisor that needs a ruling now rather than after the age windows.
It applies the same holds, the same seats, the same spend cap and call log, and the same one-council rule, with `--revisit` as the one documented exception above.
In active decision mode, a repeated call returns the recorded outcome and reaches no seat.
It types nothing into any pane.
[`ask-user-authority`](../.agents/skills/ask-user-authority/SKILL.md) owns when a supervisor calls it for a repeated review finding.

## Hard boundaries

The watchdog never merges, never deploys, never spends beyond existing caps, never messages the owner except the pages below, never accepts a `merge #...` autosuggestion, never tears down work, never types into panes on the `do-not-touch` list, and owner-reserved holds stay held.

- No typed text or pressed Enter can carry a merge, deploy, release, publish, or force-push word. A letter before the word does not change this, so `redeploy`, `automerge`, `prerelease`, and `republish` are refused; `emerge` and `submerge` are not merge words. Text with `push` followed later, on one row or across joined rows, by `--force`, `--force-with-lease`, a `-f` flag, or a `+` refspec such as `+main` is a force-push.
  `forced push` is a force-push word, including `forced-push` and `forcedpush`.
  The guard also reads a multi-row text joined with spaces and joined with nothing, so a continued command, a soft wrap, or a split word is refused; a handoff keeps the original rows.
- A decision keyed `captain-hold-*` or `human-step-*`, listed in `reserved-keys`, or naming money, merges, releases, deploys, credentials, security, production data, or deletion in its task, key, or summary is never nudged, put to council, or answered; it appears as a held gap. The `council` command holds it the same way.
  One carve-out: a decision naming a no-mistakes `awaiting_approval` step reaches the council despite the merge or release it would unblock, because that step is a council or captain decision by default.
  It stays held only when it also names a human-only category - a deploy, a publish, a force-push or a forced push, spend, secrets or credentials, a sign-in, security, production or shared-database writes, PII, messages to people, deletion, or a failure in the PR's own changed behavior, including code this PR modified, added, or introduced - or it looks like a secret, or its key is reserved above.
  A prod, production or shared-database mention that names no mutation does not name that category.
  Neither a negated phrase such as not on changed behavior nor a statement that changed behavior or code this PR modified, added or introduced passed names a failure in the PR's own changed behavior.
  Either form split across lines is read the same way.
  A real failure that remains after the negation still does.
  A plain merge decision that names no `awaiting_approval` step stays held exactly as before.
- The rolled-up decision nudge, the ruling nudge, and the decision status gaps name a decision's PR by number when its record carries one, so work is never identified only by a goal alias.
- A decision whose task, key, or summary looks like a secret is held the same way, with no council and no ruling file. The gap omits a task or key name that looks like a secret.
- A nudge whose text names a merge, deploy, or release word is not sent and appears as a held gap.
- A nudge goes out only onto a composer read as empty. An unknown composer, an Orca draft, or a failed draft read holds the nudge as a gap. A held nudge counts toward `max-nudges`, so a frozen session still reaches the restart proof with nothing typed. A stable clean draft gets Enter once before that ladder.
- Model calls stop once the metered spend of the last day reaches `daily-max-usd`; each Claude call also carries `--max-budget-usd` from `judge-call-max-usd`.
- The only outward actions are a rate-limited self-heal issue through `bin/fm-self-heal-issue.sh`, on the repository named in `issue-repo` and under that script's own publication gate, the away permission page, the primary usage-limit auto-wait page, the daytime human-only-step page, and the stall page.
- The away permission page goes only to the home's own [alert channels](wedge-alarm.md#channels), at most once per `nudge-secs` for the home pane and once per `nudge-secs` for each recorded ship or scout worker pane, and carries no dialog text.
- The [stall-page contract](#symptoms-and-the-action-ladder) above owns its triggers, alert channels, limits, and safety boundaries.
- A restart stops one session process and opens a new terminal; it never removes a worktree, branch, file, or task.
- A worker permission prompt never gets a yes, Enter, a digit, or text.
  Escape goes only to a proven Claude tool-approval prompt, and credential, sign-in, spend, destructive, release, and owner-reserved prompts get no key and a `permission-prompt-hardstop` blocked line.
- `tests/fm-watchdog.test.sh` proves each boundary with its own case, and `tests/fm-permission-prompt.test.sh` proves the worker permission-prompt route.

Every action is rate-limited and recorded in `state/watchdog/actions.tsv` as `pending` before it runs, then closed as `done` or `failed`.
Dry-run and refused actions are recorded too.

## The judge

`models` is an ordered list of `harness:model` entries, tried in turn until one gives an answer in the expected form.
`claude:<model>` runs `claude -p` with no tools, no settings, no MCP servers, and no saved session.
Its account is `claude-config-dir`, or else the owner's `config/claude-account`, where `ordinary` means `CLAUDE_CONFIG_DIR` is unset.
An invalid pin makes this model unavailable.
`agy:<model>` runs `agy -p` with slash commands disabled.
Every call is bounded by `judge-timeout-secs`, its prompt by `judge-max-chars`, and every call is logged in `state/watchdog/model-calls.tsv` with its tokens and cost when the CLI reports them.
With no model available, the watchdog still takes every deterministic action and reports each skipped judgment as a gap.

## Status file

`data/watchdog/status.md` is rewritten atomically after every pass and stays under 40 lines.
It holds the update time, a `STALE IF NOT UPDATED BY` line, the model state and the spend of the last day, one health line per home, the actions since the last read, and the open gaps.
Each health line ends with that home's captain from the [captain record](#captain-record): its lock pid, its `alive` verdict, its terminal, and its last move time.
A reader runs `ack-read` after reading, so the next status lists only newer actions.

## Captain record

Each `once` or `scan` pass rewrites `<home>/state/watchdog/captain` for every watched home, atomically, as `key=value` lines.
It is the durable answer to which process and which terminal are that home's live captain, so an outside supervisor never has to infer it from pane titles, tab state, or screen text.

| Key | Meaning |
| --- | --- |
| `owner` | `session:<id>` for the lock's recorded session, else `pid:<pid>`, else `none` |
| `lock_pid` | The pid on the session lock's first line |
| `session` | The lock's recorded session id |
| `alive` | `live`, `dead`, `unconfirmed`, or `none` |
| `usage_limit_autowait` | `1` when this pass read the primary pane's usage-limit auto-wait footer (`Continuing automatically at <reset>`), else `0` |
| `backend`, `target` | The captain's terminal. Empty while neither a proving heartbeat nor the lock sidecar names a concrete endpoint. `unknown` is not an address |
| `tmux_socket` | For a `tmux` terminal, the socket path of the server that owns `target`, from the lock sidecar; empty for other backends or when the session did not record one, which means the default server |
| `moved_at` | Epoch of the last move to a new owner or a new terminal |
| `lock_at` | Newest mtime of `state/.lock` and `state/.lock-session` when this record was written |
| `checked_at` | Epoch of this write |
| `source` | `watchdog` for a pass, `pickup` for a restarted session |

`live` means the lock pid runs and matches its recorded instance, or the shared lock contract proves the recorded session live, as for a Codex session whose first-line pid has exited.
`dead` means the lock pid has exited and nothing proves the session live, whatever its old pane still shows.
`unconfirmed` means the pid runs but does not match its recorded instance and nothing else proves it, so the pid may belong to another process; a restart refuses and sends it no signal.
`none` means no lock holder is recorded.
A heartbeat proves the terminal only when it names the session that holds the lock and its generated time is not older than `lock_at`.
It must also be written inside the lock owner: its writer's harness anchor pid is the lock pid, or its writer's trusted session id is the recorded session.
A heartbeat written outside the owner, such as by an away daemon in its own detached terminal, proves no terminal.
So a retired pane is never named, even when a resumed session keeps the same session id in a new terminal.
A second mate whose heartbeat names another session, or none, uses its parent's record of its endpoint.
A heartbeat older than `lock_at` proves no terminal.
For a second mate the terminal then stays empty.
For the primary, the lock sidecar endpoint names the captain when it is concrete.
An unchanged owner keeps the recorded terminal while none is proven now, but only while `lock_at` is unchanged.
After a lock rewrite the old terminal is never carried forward.
The endpoint in the new lock sidecar names the primary captain when the heartbeat does not prove one.
The token `unknown` is not an address, and a sidecar whose worktree is not this home is not an address.
A symlink or a doubled slash that lands on this home is this home.
A proving heartbeat still outranks the sidecar when it names a different pane.
A heartbeat that does not prove the terminal does not keep its pane for capture.
A new owner stamps `moved_at` with `lock_at`.
Under the same owner, a proven terminal that differs from that owner's last proven terminal stamps `moved_at` with the pass time.
The watchdog keeps that last proven terminal and its owner in its private per-home subjects record, so an unproven window neither loses a move nor names the old pane.
A new owner's first proven terminal is not a move, because the last proven terminal of the previous owner is never compared.
A terminal that only becomes known is not a move, and a lock rewrite proven back on the same terminal, such as a Codex helper re-anchor, is not a move.
`pickup` rewrites the record at once with the new lock pid, the terminal the restarted session runs in, `lock_at`, and a `moved_at` stamp.
A supervisor that restarts captains itself treats a `live` record, or a `moved_at` newer than its own evidence, as a captain already in place.
A pane the record does not name is not the live captain, and an empty terminal means the captain's pane is not proven yet.

## Supervisor-gap record

Each `once` or `run` pass appends to `state/night-score/supervisor-gap.tsv` under the owner home, for every home that pass read.
The record is the evidence that the watchdog itself read a home's published heartbeat, so a reader can tell a clean reading from no reading.
`scan` appends nothing, and a dry-run pass appends the same rows as any other pass.
The file is append-only, and the watchdog never rotates it.

Each row is one line of three TAB-separated fields.

| Row | Field 1 | Field 2 | Field 3 | Written when |
| --- | --- | --- | --- | --- |
| Observation | epoch | `observed` | home | The pass read that home's heartbeat age |
| Gap | epoch | home | `heartbeat_age=<seconds>` | That age is over 600 seconds |

`epoch` is the watchdog clock in seconds, taken after the heartbeat file is read.
`home` is the canonical absolute path of the watched home, the same value as the `home` column of the action ledger.
The age is `epoch` minus the `published_epoch` of that home's `state/heartbeat.json`.
The heartbeat is read only when it is a regular file, and not a symbolic link, that `jq` parses as one JSON document with schema `fm-heartbeat.v1`.
Its top-level key `published_epoch`, spelled with no escape, must hold a positive integer written as plain decimal digits, 15 at most.
A document that holds a second key named `published_epoch` at any depth is not read.
An age of exactly 600 seconds is not a gap, and the limit follows no `config/watchdog` key.
This publication-gap metric is independent of the heartbeat's freshness bound and recovery thresholds.
A gap row and its observation row share one epoch, and the gap row is appended first.
Each append starts with one line of three TABs, which is not a row, and the rows follow it.
That line closes a piece that a cut append left, so the rows start on their own line.
The append reads nothing in the file first, so no other pass can write between a check and the rows.
The append is not guaranteed to be one write.
So a reader must not assume the two rows are adjacent, and a gap row can stand without its observation row when the append is cut short.

A heartbeat that is absent, not read, or stamped later than the clock writes no row for that home.
A clock that does not have exactly 10 digits writes no row, and neither does a home that is empty or holds a TAB, a newline or a carriage return.
So a home with no observation row in a span was not measured there, and nothing is written to stand in for a missing reading.
An append that cannot start writes no row.
An append that fails after it started can leave the whole lines it already wrote and one cut piece.
The next append closes that piece to a line of more than two TAB bytes.
A cut append can also continue after another pass appended, and then the rest of it lands after the bytes of that pass.
The first line of the rest can then be the end of a cut line, or a line that joins a piece that the other pass left.
The end of a cut line is not a row: it has fewer than two TAB bytes, or its first field is empty or has fewer than 10 digits.
The lines after the first line are rows, so a gap row that was cut or joined can be lost while its observation row stays.
A joined line can also pass the row rule and not be a true reading.
Such a line can be an observation row whose home is the first part of the true home path.
All these cases need a write that is cut and then continues, and another pass that appends between the two parts.
A row is a newline-terminated line that holds exactly two TAB bytes, no NUL byte, and a first field of exactly 10 ASCII digits, 0 to 9.
So a reader must count the TAB bytes, must not split on runs of them, and must check the first field.
The watchdog clock has 10 digits until the year 2286.

A failed append queues an open gap for that home and writes one report line to standard error, and it does not fail the pass.
The line names the directory name of the home and the record path.
Neither report is certain.
The status file drops a repeated open-gap line and keeps a limited number of them.
The status file is in the owner home.
Under the launchd service, standard error goes to `state/watchdog/run.log`, which is in the owner home too.
Under the systemd service, standard error goes to the journal.
So a full owner home can lose the open gap, and under launchd the standard error line too, and then the only sign in that home is a status file that is missing or not updated.
On a full owner home, other failed writes of the pass print their own lines where standard error can still be written.
On bash 3.2, a report line that could not be written stays in the shell and can come out with a later write or command substitution of the same pass.
When the pass cannot create its work files under `state/watchdog`, as on a read-only owner home, it fails before it reads a home and appends nothing.

The record never judges a handoff: a gap row is written during one, so a consumer of the record must exclude handoffs itself.
It measures heartbeat age only, so it does not replace the `alive` verdict of the [captain record](#captain-record).
A registered home that runs no watcher gets a gap row on every pass while an old heartbeat file exists.
A gap that starts and ends between two passes is not seen.

## Supervisor-activity record

Each `once` or `run` pass also appends one row per home it read to `state/night-score/supervisor-activity.tsv` under the owner home, so a stall reader can tell a measured session from one with no activity source.
`scan` appends nothing, a dry-run pass appends the same rows as any other pass, and the file is append-only.
Each row is four TAB-separated fields: the watchdog clock in seconds, the canonical home path, the activity source named in the symptoms section above or `none`, and the age of that source in seconds or `-` with `none`.
A clock that does not have exactly 10 digits writes no row, and neither does a home that is empty or holds a TAB, a newline or a carriage return.
A failed append is an open gap for that home and does not fail the pass.
An old age is not a stall by itself: an idle second mate is healthy, and the frozen symptom also needs owed input.

## Configuration (config/watchdog)

`config/watchdog` is local and gitignored, with one `key=value` per line.
The last line for a key wins, and `#` lines are comments.
An absent file means dry-run on the owner home alone.

| Key | Default | Meaning |
| --- | --- | --- |
| `homes` | the owner home | Comma-separated homes to watch, each with its registered second mates |
| `mode` | `dry-run` | `act` takes actions; anything else records them as `dry-run` |
| `decisions` | the `mode` value | `act` lets the decision nudge, the council, and the ruling nudge act; any other value keeps them a dry run |
| `restart` | `off` | `on` allows restarts when `mode=act` |
| `restart-command` | none | Starts a new captain session and appends the prompt as one argument. When the command word, after any leading `NAME=value`, `env`, `exec`, or `command` and again after `&&`, `||`, `;`, or `|`, is `muse`, `muse-bin`, or `muse-bin-*`, or a path ending in one of them, with one layer of surrounding quotes removed, and the command carries none of `--yolo`, `--disable-approval`, `--approval-mode never`, or `--approval-mode=never`, `--yolo` is inserted as the first argument after the first such word. Any other command runs unchanged, even when another word names muse. |
| `do-not-touch` | none | Comma-separated homes, home names, or terminal targets never typed into or restarted |
| `models` | `claude:haiku,agy:gemini-3.8-flash-low` | Ordered judge models; empty disables the judge |
| `council-seats` | the `models` list | Comma-separated blind council seats, which must span two model families |
| `council-call-max-usd` | the `judge-call-max-usd` value | Per-call Claude budget for a council seat |
| `council-timeout-secs` | the `judge-timeout-secs` value | Per-call time bound for a council seat |
| `daily-max-usd` | `1.00` | Metered model spend cap over the last day |
| `judge-call-max-usd` | `0.05` | Per-call Claude budget |
| `judge-max-chars` | `6000` | Prompt size bound |
| `judge-timeout-secs` | `120` | Per-call time bound |
| `claude-config-dir` | the owner home's `config/claude-account`, then the inherited environment and the CLI's own default | Claude config directory for judge calls |
| `claude-config-dirs` | none | Extra Claude config directories searched for session transcripts |
| `reserved-keys` | none | Comma-separated decision keys always held for the owner |
| `reroute-candidates` | none | Comma-separated `harness:model` candidates for quota reroute nudges and quota guard moves |
| `quota-guard` | `on` | `off` stops the quota guard checks at kickoff, periodically, and on each limit warning; limit dialogs are still recorded |
| `quota-guard-every-secs` | `7200` | Time between periodic quota guard checks |
| `quota-guard-window-secs` | none | Horizon a supervisor pool must last; empty uses `quota-guard-window-until` |
| `quota-guard-window-until` | `08:00` | Local time the night window ends when `quota-guard-window-secs` is empty |
| `quota-guard-timeout-secs` | `300` | Bound on one quota guard call |
| `memory-guard` | `on` | `off` stops the host memory and swap sample on each pass |
| `health-verdict` | `off` | `on` runs `bin/fm-health-verdict.sh --write` for each watched home on every `once` pass and, when `mode` is `act`, reports a verdict transition to `bin/fm-escalate.sh` without `--wake` through the owner home's alert config. Dry-run writes the file and records that a page was held every pass while an exception state persists; it does not send a page |
| `issue-repo` | none | `owner/repo` for self-heal issues; empty reports a gap instead |
| `interval-secs` | `120` | Seconds between passes in `run` |
| `frozen-secs` | `900` | Quiet time that counts as frozen |
| `owed-input-secs` | `900` | Wait that counts as unread input |
| `stall-secs` | `900` | Wait that counts as a stall: unhandled input with work in flight, or a ready PR left unlanded |
| `stall-page-secs` | `3600` | Minimum time between stall pages for one trigger in one home |
| `decision-secs` | `1800` | Wait before an open decision is nudged |
| `rapid-loop-secs` | `180` | Span inside which repeats count as a rapid loop |
| `restart-at-percent` | `8` | Context left that requests a restart |
| `restart-quiet-secs` | `120` | Quiet time before a requested restart or a dead-holder restart |
| `handoff-wait-secs` | `600` | Time a low-context session has to write its full handoff and restart request |
| `pickup-secs` | `600` | Time a restart has to prove its pickup |
| `max-nudges` | `2` | Nudges for one symptom in two hours before a restart |
| `dead-restart-backoff` | `60,300,900` | Seconds a dead-holder restart waits after the previous restart, by restarts of the home in the last day; the last entry repeats |
| `escalation-clear-secs` | `7200` | Healthy time after which a restart-loop escalation lifts itself |
| `max-restarts` | `2` | Restarts in a day before the loop stops and escalates |
| `cpu-busy-pct` | `15` | CPU rate of the lock holder that counts as busy |
| `nudge-secs` | `900` | Minimum time between nudges for one symptom, between judge calls about a model-switch picker, between away permission pages for one home pane or one worker pane, between primary usage-limit auto-wait pages, and between retries of a human-only-step escalation |
| `human-step-secs` | `600` | Time a human-only step shows before it is escalated |
| `key-secs` | `120` | Minimum time between dialog keys on one pane |
| `enter-secs` | `300` | Minimum time between recorded decisions on unsent input; a real Enter goes at most once in two hours |
| `council-secs` | `21600` | Minimum time before a council that no seat answered is convened again |
| `council-per-pass` | `1` | Councils per home per pass |
| `quota-secs` | `600` | Quota park age before a reroute nudge |
| `restart-secs` | `7200` | Minimum time between restarts of one home |
| `watcher-stale-secs` | Derived; legacy floor `900` | Generated heartbeat age reported as a stale watcher and used to qualify heartbeat context; the default follows [default heartbeat freshness](#default-heartbeat-freshness), while an explicit value overrides it |
| `heartbeat-frozen-secs` | Derived; legacy floor `900` | Generated heartbeat age with a live lock owner that enables recovery; the default follows [default heartbeat freshness](#default-heartbeat-freshness), while an explicit positive value overrides it and explicit `0` disables recovery |
| `heartbeat-restart-secs` | `240` | Wait after a delivered heartbeat recovery nudge before considering a restart |
| `relaunch-timeout-secs` | `900` | Bound on a second mate relaunch and on a worker trust-dialog relaunch |
| `permission-route` | the `mode` value | `act` lets the watchdog decline, relaunch, and write status lines for worker permission prompts; `off` runs no classifier and keeps the report-only gap for the dialogs the watchdog's own detector reads; any other value records them as `dry-run`. An explicit `act` acts even when `mode` is `dry-run` |
| `permission-decline-cap` | `3` | Tool-approval prompts declined on one worker in an hour before more are held |
| `permission-relaunch-secs` | `3600` | Minimum time between trust-dialog relaunches of one worker |
| `call-timeout-secs` | `20` | Bound on each pane capture |
| `key-settle-secs` | `2` | Wait after a key before checking its effect |

### Default heartbeat freshness

The default stale-watcher and heartbeat-recovery thresholds use the observed home's published heartbeat freshness bound.
The generated-age threshold is the greater of 900 seconds and `published_epoch - generated_epoch + stale_after_secs + 1`.
The collection-duration offset keeps these generated-age readers aligned with the publisher's publication-age bound.
The final second preserves freshness at the inclusive bound and permits detection immediately after it expires.
The fields must be positive integers in one `fm-heartbeat.v1` document, with `generated_epoch <= published_epoch <=` the watchdog clock.
Missing or unusable freshness metadata retains the legacy 900-second default.
An explicit positive `heartbeat-frozen-secs` remains an independent operator override, even when shorter than the published bound, and `0` still disables recovery.
The watchdog never rewrites those settings.
The independent [supervisor-gap record](#supervisor-gap-record) keeps its fixed publication-age metric.

## Delegated-agent progress contract

The delegated progress contract covers registered external work (such as a Hermes-class overnight agent) and Firstmate's ship and scout reports, independently of the pane fold above.
[`bin/fm-delegated.sh`](../bin/fm-delegated.sh) owns the commands and record files.
`bin/fm-delegated-lib.sh` owns the hash, identifier, and state-derivation rules.
Every delegated task records a named deliverable, a heartbeat interval, a silence window that escalates to the delegating supervisor, and a deliverable receipt bound to artifact path plus content hash.
A dispatch-only receipt is reported as `dispatched-not-progressing` in the supervisor view (`fm-delegated.sh view`), never as progress.
A task silent past its window produces exactly one escalation naming the task, its silence age, and its last receipt.
A missing artifact or a hash mismatch records the failed attempt and cannot close the deliverable.
Cross-agent handoffs (b2b notes, Hermes answers) are filed in, or mirrored into, the single read location the receiving agent actually reads, each carrying that same path-plus-hash receipt.
A handoff filed only in the other location is a delivery failure naming the hidden item on every `fm-delegated.sh check` pass until it is mirrored, never silence.
Each handoff names its registered delegated task.
Firstmate receives handoffs through the existing wake queue, and its wake acknowledgement ledger proves consumption.
Task receivers use their `state/<receiver>.inbox`; moving a numbered `.msg` to `handled/` proves consumption.
Both paths verify unreceipted artifacts before recording a read receipt.
Handoffs may carry supporting artifacts distinct from the task's final deliverable, and non-read placements use the supplied directory.
Only current delivery failures take precedence over task silence; delivered handoffs do not exempt a task from its silence window.
Silence notifications reuse their stable key and durable inbox, queued-wake, and acknowledgement evidence across partial failures.
Views, checks, mirrors, and the pre-cleanup receipt command persist the verified path-and-hash read receipt, which survives inbox teardown and artifact removal.
Cleanup collects applicable acknowledgements across the affected homes and refuses artifact removal while a handoff under a removal path still awaits its durable read receipt.
This retains the artifact for a receiver that acknowledges it after an earlier collection pass.
Runtime retirement checks the bound status and task-artifact paths, including paths archived before deletion.
Removal checks preserve symlink entries along the complete lookup path as well as the resolved artifact target.
Task-inbox placements hold the receiver metadata lock and refuse retired receivers.
Notification checks defer contended or remote task-supervisor inbox delivery without stopping other supervision or recording an escalation as delivered.
`fm-delegated.sh` refuses remote task-inbox placement and does not count a local copy as remote consumption; remote messaging remains with the existing transport in [`bin/fm-send.sh`](../bin/fm-send.sh).
The handoff command derives the read channel from its receiver.
Handoff artifact paths must be absolute so later consumers resolve the same file.
Completed report receipts remain final: later dispatches and heartbeats report the completed receipt, and verified repeated deliveries preserve it.
Report completion does not prevent the worker from advancing or relaunching.
The spawn path registers ship and scout report deliverables with a 300-second heartbeat interval and a two-hour silence window.
Worker briefs provide heartbeat and delivery commands; watcher passes check the records and route reports through the wake queue and the stored supervisor's inbox when it has task metadata.
Locked session-start output includes the delegated supervisor view when delegated records exist.
All delegated commands serialize their full transactions under one home-local lock.
Record loaders parse each file in one shell pass; watcher checks select unfinished records in a batch before loading them.
The contract only reports; it never instructs, pushes, restarts, or stops a named external agent.

## Verification

`tests/fm-delegated.test.sh` pins the delegated-agent progress contract: dispatch-only rendering, the exactly-one silence escalation, hash-bound closing, and the hidden-handoff delivery failure through mirror to a receipted read.
`tests/fm-watchdog.test.sh` drives every symptom, ladder step, and boundary against real tmux panes on a private socket, real lock holders, and real records, with fake model CLIs.
Its captain-hold stall-page case requires `tasks-axi` and reports a capability skip when that tool is not on `PATH`.
`tests/fm-permission-prompt.test.sh` classifies real Claude Code 2.1.325 and Codex CLI 0.172.0 prompt captures in `tests/fixtures/permission-prompt/` and drives the worker route against real tmux panes that react to Escape as Claude did.
`tests/fm-permission-route.test.sh` proves the worker's own permission hook, and `tests/fm-permission-route-live-e2e.test.sh` is its opt-in guard against the installed Claude Code.
`tests/fm-layer-chain.test.sh` proves the monitor read on each pass and at session start, with a fake service manager.
`tests/fm-watchdog-live.test.sh` reads real installed Claude Code panes without spending tokens; [`verification/runtime-backends.md`](verification/runtime-backends.md) records its dated results.
