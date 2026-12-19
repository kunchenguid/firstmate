# PRD: Heartbeat health

## Purpose

This PRD defines how Firstmate proves that a home is alive.
It covers heartbeat freshness, session-lock freshness, dead lock owners, watcher freshness, and self-heal of the outer guard.
It changes no merge, release, or deploy gate.

## Scope

- In scope: the signals that prove a supervisor session, its watcher, and its lock are alive or dead.
- In scope: the single owner of each signal and the action that owner may take.
- Out of scope: stall recovery inside a live session.
- Out of scope: quota routing, PR checks, and implementation.
- Stall and context recovery live in [stall-context-recovery.md](stall-context-recovery.md).
- Escalation and quiet hours live in [escalation-quiet-hours.md](escalation-quiet-hours.md).

## Current capability

| Capability | Evidence in this repo | State |
| --- | --- | --- |
| The watcher publishes a fleet heartbeat ledger under the [monitoring scheduling policy](../../configuration.md#environment-variables) | `bin/fm-heartbeat.sh --write` writes `state/heartbeat.json` with schema `fm-heartbeat.v1` | Present |
| Each heartbeat read that can block has its own time bound | `FM_HEARTBEAT_READ_TIMEOUT` defaults to 3 seconds and `FM_HEARTBEAT_NM_TIMEOUT` defaults to 2 seconds; a read of local files alone runs without one, as the `fm-heartbeat.sh` header states | Present |
| The snapshot read is bounded at fleet scale | `FM_HEARTBEAT_SNAPSHOT_TIMEOUT` defaults to 120 seconds and `FM_HEARTBEAT_DEADLINE` defaults to 240 seconds | Present |
| Unread fields report unknown instead of guessing | The `fm-heartbeat.sh` header states that unread fields carry `{unknown:true,reason}` | Present |
| Backend endpoint probes are bounded | Firstmate PR #140 bounds backend endpoint probes so the fleet snapshot stops timing out | Merged |
| The session lock records an anchor pid and a trusted session id | `bin/fm-lock.sh` and `bin/fm-session-lock-lib.sh` own the anchor and the `state/.lock-session` sidecar | Present |
| The watchdog publishes a durable captain record | Firstmate PR #147 publishes `state/watchdog/captain` with `live`, `dead`, `unconfirmed`, and `none` verdicts | Merged |
| The watchdog detects a dead lock owner | The agent-gone row in `docs/watchdog.md` restarts only after its activity source stays quiet for `restart-quiet-secs`, or, with no activity source, after the holder has been seen dead that long | Present |
| A watcher heartbeat older than a bound is a gap | `watcher-stale-secs` uses the per-home default in `docs/watchdog.md` | Present |
| An outer process manager keeps one watcher arm alive | `bin/fm-monitor-watchdog.sh` runs under launchd or systemd and owns `run`, `status`, and `manager-status` | Present |
| Outer guard restart budget | The `bin/fm-monitor-watchdog.sh` header owns the opt-in budget whose default is the uncapped one-second loop | Present (opt-in, default off) |
| A home watchdog restores lost watchers | Firstmate PR #61 adds the home watchdog that restores lost watchers | Merged |
| A second mate whose endpoint vanished on restart respawns on its recorded backend | `respawn_gone_mate` in `bin/fm-secondmate-restart.sh` takes the mate through the secondmate respawn path, and `bin/fm-spawn.sh --secondmate` keeps the backend its record names; Firstmate PR #158 added it | Merged |
| The assistant watchdog recovers stalled supervisors | Firstmate PR #121 adds `bin/fm-watchdog.sh` as an opt-in per-machine watchdog | Merged |

## Gaps

| Gap | Consequence |
| --- | --- |
| No single health verdict combines heartbeat age, lock verdict, and watcher age | A reader checks three records and can still miss a dead home |
| A stale heartbeat and a dead lock owner surface through different paths | The same failure can raise two escalations or none |
| Three freshness records move at different rates and the PRD names none of them | Each reader picks a different record and a different stale verdict |
| A long supervisor turn stops the between-turn watcher without any failure | The watcher reads stale during healthy long turns |
| The outer guard restart budget is off by default | A failing watcher arm can restart about once a second until `restart-budget=on` |
| Self-heal of the outer guard itself has no stated owner | A dead outer guard has no defined recovery path inside this repo |
| Restarting a dead primary has no single owner | With no restarter nothing restarts it, and with two both can launch |
| The captain record has no verdict when no lock holder is recorded | A failed successor leaves a state no reader maps to a verdict |

## External dependency

An external Orca watchdog runs outside this repo.
It polls for missing AI activity on a five-minute loop and uses beacons from the m4, abaco, and gw hosts.
This PRD depends on that loop as an outer guard and does not own it.
Any requirement on that loop is a dependency to confirm with its owner, not a claim about this repo.

## Requirements

- HB-1: One health verdict per home reports `ok`, `stale`, `dead`, `unconfirmed`, or `unknown`.
- HB-2: The verdict reads the inputs owned by the [`bin/fm-health-verdict.sh` header](../../../bin/fm-health-verdict.sh), including heartbeat age from the publication stamp rather than the collection start.
- HB-3: The heartbeat publisher computes `stale_after_secs` under the cadence bound and default-grace contract in `bin/fm-heartbeat.sh` and publishes it in `state/heartbeat.json`.
- HB-4: Heartbeat freshness follows the [`bin/fm-health-verdict.sh` rules](../../../bin/fm-health-verdict.sh), including the supervisor-turn and idle-home exemptions.
- HB-5: The stale judgment uses the watcher supervision verdict, so a watcher that runs only between turns never reads stale during a long turn.
- HB-6: A dead lock owner reports `dead` even when the last heartbeat still reads fresh.
- HB-7: An unconfirmed lock owner reports `unconfirmed` and receives no typed signal and no restart.
- HB-8: A captain record of `none` with open work or an away record maps to `dead`.
- `none` with no open work and no away record reports `ok` (idle).
- Open work means the `fm_health_open_work` test (`bin/fm-health-lib.sh`).
  No arm applies a secondmate-home exclusion.
- HB-9: An unread heartbeat field reports `unknown` for that field and never upgrades the verdict.
- HB-10: The named record `.last-heartbeat` never feeds the verdict.
- HB-11: Watcher polling progress comes from `state/.last-watcher-beat`, with the mid-turn and idle-home exemptions preserved.
- HB-12: Loss of polling progress for two poll cycles raises one gap record and no duplicate.
- HB-13: The monitor's `watchdog_alert` in `bin/fm-monitor-watchdog.sh` is the one sender for watcher freshness, routed through the escalation gate under class `watcher-recovery-failed`, and no second path pages for the same signal.
- The watchdog's heartbeat-age watcher gap is always status-only and never pages.
- HB-14: The outer guard's opt-in restart budget follows the persistence, backoff, exhaustion, and recovery contract in the [`bin/fm-monitor-watchdog.sh` header](../../../bin/fm-monitor-watchdog.sh).
- HB-15: Each layer is checked by exactly one layer above it, in the chain monitor unit, then watcher arm, then heartbeat, then watchdog.
- `bin/fm-watchdog.sh` runs `fm-monitor-watchdog.sh manager-status` on each pass and folds a missing or disabled unit into `unknown` with the layer named.
- When the watchdog is absent, session start runs the same check once.
- HB-16: Exactly one restarter owns a dead primary per home, and every restarter checks the shared restart ledger before acting.
- HB-17: Self-heal restarts only the failed layer and never restarts a healthy session above it.
- HB-18: Every health transition is reported to the escalation gate, which writes one row to the shared incident ledger that a later pass can dedupe against.
- HB-19: A heartbeat updates the captain record only when its writer runs inside the lock owner.
- The writer test is the writer anchor pid equals the lock pid, or the writer trusted session id equals the lock session, per `bin/fm-watchdog.sh:426-430` and `docs/watchdog.md:174-176`.
- A heartbeat written outside the lock owner, such as by a watcher or daemon in its own terminal, updates no terminal in the captain record.
- Daemon-written heartbeats are supported only when the heartbeat carries the owner's terminal separately from the writer's terminal, and the writer's own terminal is still refused.
- HB-20: Second-mate endpoint comparison runs only when the child heartbeat names the child's lock session (`hb_sid` equals the lock session), `hb_at` is at or after `lock_at`, and its writer runs inside the lock owner (writer anchor pid equals the lock pid, or writer trusted session id equals the lock session), per `bin/fm-watchdog.sh:421-430`.
- During a mismatch the parent record wins, per `docs/watchdog.md:177`.

## Incident keys

| Signal | Key fields | Exception states | Routine states |
| --- | --- | --- | --- |
| Health verdict | home, verdict | `dead`, `unconfirmed` past one pass | `ok`, `stale` first pass |
| Watcher freshness | home | progress lost past two cycles | progress advancing |
| Outer guard restarts | home | budget exhausted | restart inside budget |
| Captain record | home, session | `none` with open work | `live` |

## Owner absence

The health verdict owner is `bin/fm-watchdog.sh`, which is opt-in per home.
When it does not run on a home, session start reports each uncovered signal once.
The verdict for that home reads `unknown` with the reason `watchdog absent`.
The escalation gate escalates that absence once per home, reading the shared incident ledger.
Rollout per host requires the watchdog in `act` mode with its status reader enabled.

## Ownership

| Signal | Single owner | Permitted action |
| --- | --- | --- |
| Heartbeat publication and `stale_after_secs` | `bin/fm-heartbeat.sh --write`, started by the watcher's independent ticker | Publish `state/heartbeat.json` |
| Lock liveness verdict | The shared lock contract in `bin/fm-session-lock-lib.sh`, surfaced by `state/watchdog/captain` | Report `live`, `dead`, `unconfirmed`, or `none` |
| Watcher polling liveness | `bin/fm-supervise-daemon.sh` and the process manager unit from `bin/fm-monitor-watchdog.sh` | Restart the watcher arm only |
| Watcher freshness escalation | The monitor's `watchdog_alert` in `bin/fm-monitor-watchdog.sh`, through the escalation gate under class `watcher-recovery-failed` | Report one gap per home |
| Health verdict | `bin/fm-watchdog.sh` | Record the verdict and at most one escalation |
| Dead primary restart | The watchdog agent-gone restart in `bin/fm-watchdog.sh`, which launches the successor through `restart-command`, when `restart` is on; otherwise an external restarter under the `docs/watchdog.md` captain-record contract for a supervisor that restarts captains itself; when neither is configured, one escalation and no restart. The two restarters are never enabled together for one home, and the acting one is named in the restart ledger owner field | Restart a dead primary every time, escalated or not, spaced by `dead-restart-backoff`, and page the owner on each restart |
| External poll loop | The external Orca watchdog owner | Poll and beacon only |

No second component restarts, types into, or re-arms a layer another row owns.

## Acceptance tests

- AT-HB-1: A fresh heartbeat, a live lock, and a fresh watcher produce `ok`.
- AT-HB-2: A heartbeat older than its published `stale_after_secs` produces `stale` with the measured age in the record.
- AT-HB-3: A dead lock pid with a fresh heartbeat produces `dead`.
- AT-HB-4: A live pid that does not match its recorded instance produces `unconfirmed` and no action.
- AT-HB-5: A missing heartbeat file produces `unknown`, not `dead`.
- AT-HB-6: Two passes over the same stale state produce one gap record.
- AT-HB-7: A watcher process that stops advancing its poll marker produces one gap after two cycles.
- AT-HB-8: Recovery of each layer returns the verdict to `ok` without a manual record edit.
- AT-HB-9: A supervisor turn longer than the stale bound produces no stale verdict and no gap.
- AT-HB-10: A captain record of `none` with open work produces `dead`, and `none` with no open work and no away record produces `ok` (idle).
- AT-HB-11: `tests/fm-monitor-watchdog.test.sh` verifies exhaustion, relaunch, and recovery against the HB-14 owner contract.
- AT-HB-12: Two restarter paths armed on one dead primary produce exactly one restart.
- AT-HB-13: Existing suites `tests/fm-heartbeat.test.sh` and `tests/fm-watchdog.test.sh` still pass.
- AT-HB-14: A disabled monitor unit yields `unknown` naming the outer guard within one watchdog pass.
- AT-HB-15: A child heartbeat from a prior session yields no endpoint mismatch.
- AT-HB-16: A current-session child heartbeat that names a new pane updates the captain record.
- AT-HB-17: A daemon-written heartbeat that names the lock session does not change the captain record's terminal.

## Failure-injection and recovery drills

Every drill runs in a fixture home with a private terminal socket or a named non-default lab, never on a live home.

- DR-HB-1: Kill the lock owner process and confirm the verdict becomes `dead` and no text is typed into its endpoint.
- DR-HB-2: Freeze heartbeat publication and confirm `stale` fires once at the bound and clears on the next publish.
- DR-HB-3: Stop the watcher process and confirm the process manager restarts only the watcher arm.
- DR-HB-4: Keep the watcher process alive and block its poll step and confirm the polling-progress gap fires.
- DR-HB-5: Kill the outer guard and record which external path notices, with its measured detection time.
- DR-HB-6: Restore each layer in turn and confirm the verdict returns to `ok` with no leftover gap.

## Escalation and quiet hours

This PRD escalates only on a health-verdict transition.
A repeated pass over an unchanged verdict sends nothing.
Quiet hours and dedupe follow [escalation-quiet-hours.md](escalation-quiet-hours.md).

## Token economics

Baseline method: count supervisor session tokens from transcript usage, split into fresh input, cache reads, and output, by turn type.
The context-burn record carries the turn type for each supervisor turn.
Wake counts come from the durable wake ledger that the shared escalation design adds, never from the drained queue.
Judge spend comes from `state/watchdog/model-calls.tsv` where the watchdog runs, and reads as absent where it does not.
Counts normalize per active task-hour.
The window is 14 consecutive days before the change and 14 consecutive days after it, on the same homes.
Wake-based before-windows start only after the wake ledger exists.
No savings figure is stated until both windows exist.

## Resolution of Stage 2 findings

| Finding | Reviewer | Resolution | Section changed |
| --- | --- | --- | --- |
| A-HB-1 | A opus-5-5 | Named the three freshness records and excluded `.last-heartbeat` | HB-2, HB-10 |
| A-HB-2 | A opus-5-5 | Stale judgment uses the watcher supervision verdict with a long-turn test | HB-5, AT-HB-9 |
| A-HB-3 | A opus-5-5 | One watcher-freshness escalation owner reads the monitor alert record | HB-13, Ownership |
| A-HB-4 | A opus-5-5 | Outer guard restart budget with backoff and an escalated marker | HB-14, AT-HB-11 |
| A-HB-5 | A opus-5-5 | Each layer checked by one layer above with a named status reader | HB-15 |
| A-HB-6 | A opus-5-5 | One dead-primary restarter per home under the shared restart ledger | HB-16, Ownership |
| A-HB-7 | A opus-5-5 | Captain record `none` with open work maps to `dead` | HB-8, AT-HB-10 |
| A-HB-8 | A opus-5-5 | Token baseline rebuilt on transcript usage and the wake ledger | Token economics |
| HB-F1 | B gemini-argon | `stale_after_secs` published from the active interval and polling progress grounded in `.last-watcher-beat` | HB-3, HB-11 |
| HB-F2 | B gemini-argon | Ownership partitioned by exact signal across watchdog, daemon, and monitor | Ownership |
| HB-F3 | B gemini-argon | Token baseline measures session transcript tokens by turn type | Token economics |
| HB-F4 | B gemini-argon | Endpoint comparison runs whenever both records exist with fresh child heartbeat (superseded by F-HB-5) | HB-20 |
| HB-F5 | B gemini-argon | Heartbeat naming the lock session updates the captain record only when its writer runs inside the lock owner, and a writer outside the owner updates no terminal | HB-19, HB-20 |
| F-HB-1 | FINAL opus-5-5 | Monitor `watchdog_alert` named as the one sender through the gate under class `watcher-recovery-failed`; watchdog gap always status-only and never pages | HB-13, Ownership |
| F-HB-2 | FINAL opus-5-5 | Watchdog runs `manager-status` each pass and folds a missing unit into `unknown`; session start does the same when the watchdog is absent | HB-15, AT-HB-14 |
| F-HB-3 | FINAL opus-5-5 | Persistence and recovery follow the script-header contract linked from HB-14 | HB-14, AT-HB-11 |
| F-HB-4 | FINAL opus-5-5 | `none` with no open work and no away record reports `ok` (idle); open work defined as `fm_health_open_work` with no secondmate exclusion | HB-8, AT-HB-10 |
| F-HB-5 | FINAL opus-5-5 | Same-session provenance required for endpoint comparison and parent-record precedence during a mismatch | HB-20, AT-HB-15, AT-HB-16 |

Status: FINAL.
HB-14 is present in `bin/fm-monitor-watchdog.sh` when `config/monitor-watchdog` has `restart-budget=on` (default off).
The script header owns the delays, window, files, and escalation path.
Every BLOCKING finding from both Stage 2 reviews and the FINAL opus-5-5 review is closed above.
