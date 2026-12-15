# Firstmate portable test shards

`bin/fm-test-run.sh` owns portable lane composition and execution.
`bin/fm-test-isolation-proof.sh` owns the proven-isolated candidate set.

## Verification inputs

Serial runs of the real lanes on `ubuntu-24.04` provide the CI timing baseline for balance hints.
The provisional local hints below stay in use until successful Ubuntu CI timing artifacts supply replacements.
The concurrent isolation proof in [fm-test-isolation-proof.md](fm-test-isolation-proof.md) establishes concurrency safety, not serial CI duration.
Local timings are not interchangeable with CI timings: platform and machine load can affect each script differently and change their relative weights.

The parallel hint table was refreshed on 2026-09-30 from five Ubuntu CI runs: [36583881812](https://github.com/kunchenguid/firstmate/actions/runs/36583881812), [36658498535](https://github.com/kunchenguid/firstmate/actions/runs/36658498535), [36663947738](https://github.com/kunchenguid/firstmate/actions/runs/36663947738), [36664663190](https://github.com/kunchenguid/firstmate/actions/runs/36664663190), and [36669175457](https://github.com/kunchenguid/firstmate/actions/runs/36669175457).
Use the slowest successful `duration_ms` per script across their uploaded portable timing artifacts and completed `FM_TEST_END` log markers.
All artifact records were cross-checked against the corresponding job's markers.
That covered all 24 parallel members at that refresh; an existing live-capability skip is a portable-runner measurement, not a timing claim for the unavailable live integration.

The serial hint table was refreshed on 2026-11-03 from the uploaded portable serial timing artifacts of four Ubuntu CI runs: [41583791860](https://github.com/Pibomeister/firstmate/actions/runs/41583791860) (all fifteen serial shards, coverage-guard red), [41572453952](https://github.com/Pibomeister/firstmate/actions/runs/41572453952), [41319546728](https://github.com/Pibomeister/firstmate/actions/runs/41319546728), and [41409020680](https://github.com/Pibomeister/firstmate/actions/runs/41409020680) (fourteen of fifteen serial shards).
It uses the slowest successful `duration_ms` per script for all 303 serial members, with the native-Windows exception below.
Observed maxima provide conservative packing weights, not an upper bound on future durations.

In the September baseline, two serial-5 jobs were cancelled at their 30-minute cap and uploaded no artifact.
Their completed log markers supplement the complete runs, but a cancelled job's wall time is only a lower bound and its unfinished or never-started scripts have no completed sample.
A failed script's duration is excluded even when its lane uploaded an artifact.
In particular, run 36664663190's serial 5 finished in 22m15s with an assertion failure, not a timeout; treating that as a healthy whole-lane sample would hide the failure.
Collect successful per-script measurements for every member before calculating a split.

The supervision-host suite is five serial members so no one file occupies a whole CI shard: `tests/fm-supervision-host-drain.test.sh` (report, dispatch, BRANCH OUTCOMES; hint 37062 ms), `tests/fm-supervision-host-hook.test.sh` (Claude Stop-hook re-arm and hand-back; hint 276183 ms), `tests/fm-supervision-host.test.sh` (host loop wakes, closes, return; hint 550000 ms), `tests/fm-supervision-host-mirror.test.sh` (dialog mirror and missing-mirror fallbacks; hint 500000 ms), and `tests/fm-supervision-host-park.test.sh` (latch, park boundary, compaction, lock ownership; hint 351454 ms).
The host and mirror hints are derived split estimates from the November 4 balance refresh below; before that split, the combined host file carried an 889727 ms hint from the 2026-11-03 refresh.
The drain, hook, and park packing weights are the slowest successful Ubuntu samples from runs [41583791860](https://github.com/Pibomeister/firstmate/actions/runs/41583791860), [41572453952](https://github.com/Pibomeister/firstmate/actions/runs/41572453952), [41319546728](https://github.com/Pibomeister/firstmate/actions/runs/41319546728), and [41409020680](https://github.com/Pibomeister/firstmate/actions/runs/41409020680).
`tests/fm-supervision-host-fork.test.sh` carries this fork's cases that upstream's split does not (cleanup ordering, lease-lock startup, Orca stale rows, attended pass-through successors, stalled-arm retirement, park readiness); its hint is the 144424 ms Ubuntu maximum from those same four runs.
The native-Windows-only `tests/fm-pi-windows-shell-invocation.test.sh` retains its separate 5121 ms measurement from 2026-09-06T21:02Z instead of a portable capability skip.
The ten serial scripts that upstream sync part 2 brought over (the hc backend, liveness and smoke suites, Claude account quota, Codex stop park, Herdr projected cd, Herdr install, live-lab isolation, OSC 7501, and the Linux runner test) carry the donor repository's serial hints unchanged; they are provisional until this fork's own Ubuntu timing artifacts replace them.
The 29 serial hints added on 2026-11-11 to close the `serial_unhinted` gap (the live-guard skips at 60 ms, `tests/fm-spawn-ak-lifecycle-policy.test.sh`, and the other previously unhinted scripts) are local weights, not Ubuntu timing-artifact maxima; they are provisional until CI timing artifacts replace them.
The watcher-readiness suite's 41841 ms hint is a successful local measurement on 2026-11-13; it is provisional until Ubuntu CI timing artifacts replace it.
The five serial hints added on 2026-11-13 (`fm-auto-away`, `fm-blip-read-budget`, `fm-blip-retry`, `fm-ledger`, and `fm-successor-endpoint`) are successful macOS arm64 measurements, also provisional until Ubuntu timing artifacts replace them.
The provisional `tests/fm-orca-cli-cache.test.sh` hint is 32339 ms from a successful macOS arm64 run on 2026-11-14 UTC with Bash 5.3.9, using `bash bin/fm-test-run.sh --json <timing-json> tests/fm-orca-cli-cache.test.sh` against the identical code committed as `b9b83a724dbf7836cefb73abaf343edd88869f57`; all 30 cases passed without a capability skip.
The provisional `tests/fm-memory-guard.test.sh` hint is 12464 ms from a successful macOS arm64 run on 2026-11-17 UTC with Bash 3.2.57, using `bash bin/fm-test-run.sh --json <timing-json> tests/fm-memory-guard.test.sh` against the test as committed in `a550c1a5c9163ae9fd40d05ae53c3978fb0f1357`; all 13 cases in that revision passed.
The provisional `tests/fm-handoff-launch-runtime.test.sh` and `tests/fm-supervisor-failover.test.sh` hints are 82167 ms and 39563 ms from one successful macOS arm64 run on 2026-11-15 UTC with Bash 3.2.57, using `bash bin/fm-test-run.sh --json <timing-json>` on both scripts; every case passed without a capability skip.
The provisional `tests/fm-tmux-relaunch-input.test.sh` hint is 8356 ms from its successful 2026-11-20 macOS arm64 run under Bash 3.2.57 at a one-minute load average between about 70 and 180.
All cases passed without a capability skip at `c72af946bc693dd13b5ca690a43791d5835ee7f0` using `bash bin/fm-test-run.sh --json <timing-json> tests/fm-tmux-relaunch-input.test.sh`.
The provisional `tests/fm-afk-preallow.test.sh` and `tests/fm-unpushed-reconcile.test.sh` hints are 20000 ms and 150000 ms.
On 2026-12-03, Ubuntu 26.04.1 WSL2 x86_64 with Bash 5.3.9 ran both suites at `a5c6b8a085ddd30df3d0f93807c38ab3a89ac500` with `bash bin/fm-test-run.sh --jobs 1 --json <timing-json> tests/fm-afk-preallow.test.sh tests/fm-unpushed-reconcile.test.sh`.
Three sequential runs passed without a capability skip, with AFK pre-allow at 14365-16028 ms and unpushed reconcile at 113272-115321 ms.
The hints round up from those maxima to leave room for local variation.
The old 2487700 ms and 1043032 ms local hints came from a macOS host at a one-minute load average between about 70 and 180 and each reserved one whole shard.
The same checkout and WSL host, with GNU sleep on PATH, supplied provisional hints for 18 previously unhinted serial scripts.
Run those scripts as explicit paths with `bash bin/fm-test-run.sh --jobs 1 --per-script-timeout-secs 600 --json <timing-json> <scripts...>`.
All 18 suites exited successfully in 289-291424 ms per script, with zero suite-level gate skips.
`tests/fm-goal-digest.test.sh` skipped its optional Bash 3.2 case because the binary was unavailable.
Each recorded hint rounds its sample up to the next 5000 ms.
Replace these provisional Linux weights with successful Ubuntu CI timing-artifact maxima when available.
The two serial hints added on 2026-11-13 for the permission prompt route (`tests/fm-permission-route.test.sh` at 23332 ms and its live-guard skip at 60 ms) are local weights of the same provisional kind.
Former provisional local hints for polytoken, approval-failover, Kimi live-guard skip, tap-verify, read-repetition, Antigravity primary, worktree-cleanup, order, and watchdog-live now use Ubuntu timing-artifact maxima from the 2026-11-03 refresh.
`tests/fm-watchdog.test.sh` is 527813 ms from that refresh.
The provisional `tests/fm-host-audit.test.sh` hint is 204035 ms from a successful macOS arm64 run on 2026-11-29 UTC at a one-minute load average near 60, using `bash bin/fm-test-run.sh --jobs 1 --json <timing-json> tests/fm-host-audit.test.sh`; all 13 cases passed, and the hint is provisional until Ubuntu timing artifacts replace it.
The `tests/fm-merge-review.test.sh` hint is a provisional 8500 ms: on 2026-11-12 it ran locally in the same time as `tests/fm-merge-local.test.sh` (58 s against 61 s and 78 s on a loaded host), so it takes that script's Ubuntu weight class until a CI timing artifact replaces it.
The `tests/fm-merge-review-live.test.sh` hint is the provisional 60 ms live-guard skip.
The provisional `tests/fm-permission-prompt.test.sh` hint is 160717 ms from a successful macOS arm64 run on 2026-11-17 UTC, using `bash bin/fm-test-run.sh --json <timing-json> tests/fm-permission-prompt.test.sh`; all 15 cases passed without a capability skip, and the hint is provisional until Ubuntu timing artifacts replace it.
The `tests/fm-self-land.test.sh` hint is a provisional 20000 ms: on 2026-11-17 it ran locally in 137 s on a host loaded above 70, about 2.4 times the loaded local time behind the `tests/fm-merge-review.test.sh` weight, so it takes that multiple of the merge-review weight until a CI timing artifact replaces it.
The provisional `tests/fm-rsi-conflicts.test.sh` hint is 4223 ms from a successful macOS arm64 run on 2026-11-28 UTC with Bash 5.3.20, using `bash bin/fm-test-run.sh --json <timing-json> tests/fm-rsi-conflicts.test.sh` at a one-minute load average near 13; all 6 cases passed, the same 6 cases also passed under Bash 3.2.57, and the hint is provisional until Ubuntu timing artifacts replace it.
The provisional `tests/fm-rsi-instrument.test.sh` hint is 27571 ms from a successful macOS arm64 run on 2026-11-27 UTC with Bash 3.2.57, using `bash tests/fm-rsi-instrument.test.sh` under heavy host load; all 3 cases passed, and the hint is provisional until Ubuntu timing artifacts replace it.
The provisional `tests/fm-task-records.test.sh` hint is 599 ms from a successful Linux x86_64 run on 2026-11-30 UTC with Bash 5.3.9, using `bash tests/fm-task-records.test.sh`; all 5 cases passed.
The provisional `tests/fm-lane-preflight.test.sh` hint is 121903 ms from a successful Linux x86_64 measurement on 2026-12-01 with Bash 5.2.21 at `6d69e47dfa8d99fbfb3290636ee61c3d239006ac`, using `bash bin/fm-test-run.sh --jobs 1 --json <timing-json> tests/fm-lane-preflight.test.sh` with an unset `TMPDIR` so its secondmate fixture stays outside the repository; repeatability was not measured, failed samples never supply a hint, and Ubuntu CI timing-artifact maxima must replace this local weight.
The `tests/fm-monitor-watchdog.test.sh` hint 302047 ms is a provisional local measurement from 2026-12-02 on a cloud agent VM, using `nice env -u CURSOR_AGENT -u CURSOR_INVOKED_AS CI=true GITHUB_ACTIONS=true timeout 2400 bash tests/fm-monitor-watchdog.test.sh`.
It is not a green-run CI artifact.
At the time of that measurement, `--check-coverage` was already red on main, with the largest shard at 821272 ms against the 780000 ms target.
That measured checkout packed at 831079 ms, and serial shard 20 was about 786 s.
The provisional `tests/fm-rsi-measure.test.sh` hint is 1693 ms from a successful macOS arm64 run on 2026-11-27 UTC with Bash 3.2.57, using `bash bin/fm-test-run.sh --json <timing-json> tests/fm-rsi-measure.test.sh` at a one-minute load average near 100; all 4 cases passed, and the hint is provisional until Ubuntu timing artifacts replace it.
The `tests/fm-host-cleanup.test.sh` and `tests/fm-host-ledger.test.sh` hints are provisional 2500 ms local weights from successful macOS arm64 runs on 2026-11-19 on a loaded host, where wall time measured host contention rather than the suites; they are provisional until Ubuntu timing artifacts replace them.
The provisional `tests/fm-host-reclaim.test.sh` hint is 20000 ms, added on 2026-11-29 as a local weight from one macOS arm64 run of that file, about 17 seconds wall time at a one-minute load average near 300, rounded up; it is provisional until CI timing artifacts replace it.
The provisional `tests/fm-quota-alloc.test.sh` hint is 9597 ms from a successful Linux x86_64 run on 2026-12-06 UTC with GNU bash 5.2.21(1)-release, using `TIMEFORMAT=%R` around `nice env -u CURSOR_AGENT -u CURSOR_INVOKED_AS CI=true GITHUB_ACTIONS=true timeout 2400 bash tests/fm-quota-alloc.test.sh`; the recorded 9.597 s is multiplied by 1000, and the hint is provisional until Ubuntu timing artifacts replace it.
The provisional `tests/fm-bug-bot-handoff.test.sh` hint is 15000 ms (rounded up from a 12560 ms successful WSL2 Linux x86_64 run on 2026-12-07 UTC where all 31 cases passed without skips); it is provisional until Ubuntu CI timing artifacts replace it.
The provisional `tests/fm-delegated.test.sh` hint is 160000 ms (rounded up from a successful WSL2 Linux x86_64 run on 2026-12-07 UTC where all cases passed without skips); it is provisional until Ubuntu CI timing artifacts replace it.
The wedge-cap suite is 424173 ms for `tests/fm-watch-wedge-cap.test.sh`, 214 ms for the live-guard skip, and 60531 ms for the unconfigured-parity suite, from the November 4 balance refresh.
`test_portable_serial_packing_budget_boundary` pins every other fixture script to 0 ms, so packing exactly at the 780000 ms budget is accepted and one millisecond above it is refused even when real serial members have no hint.
The coverage-guard test owns modeled real-hint headroom under that budget.
Do not discount a local speedup from CI packing weights.
The T3 Code backend suites carry the slowest successful Ubuntu samples from CI runs [39463576576](https://github.com/kunchenguid/firstmate/actions/runs/39463576576), [39814995718](https://github.com/kunchenguid/firstmate/actions/runs/39814995718), and [39883948163](https://github.com/kunchenguid/firstmate/actions/runs/39883948163) - 239245 ms for `tests/fm-backend-t3code.test.sh`, 57613 ms for `tests/fm-t3-mcp.test.sh`, 283 ms for `tests/fm-watch-inbox-meta.test.sh`, and the 51 ms and 52 ms live-guard skips for `tests/fm-backend-t3code-live-e2e.test.sh` and `tests/fm-backend-t3code-pr-tools-live-e2e.test.sh`.
`tests/fm-backend-t3code.test.sh` and `tests/fm-t3-mcp.test.sh` run in the portable parallel lanes, so those two values sit in `portable_parallel_weight_hints`: every case id the backend suite spawns carries a per-run suffix and its cleanup removes only the `/tmp/fm-<id>` directories that run created, and both suites passed running concurrently with each other and beside another parallel suite (see [`fm-test-isolation-proof.md`](fm-test-isolation-proof.md)).

## November 4 balance refresh

The 2026-11-04 refresh supplements the older hints with successful, non-skipped script maxima from runs [41699536822](https://github.com/Pibomeister/firstmate/actions/runs/41699536822), [41730727306](https://github.com/Pibomeister/firstmate/actions/runs/41730727306), and [41747763452](https://github.com/Pibomeister/firstmate/actions/runs/41747763452).
Failed script durations never become healthy packing measurements.
The native-Windows hint and unavailable live-capability measurements keep their previous provenance.
The last run was completely green at `cd6c5dee432476974ac00edd97b94cc13d8a2388`.
Its fifteen serial jobs took 16m56s to 19m50s, its parallel jobs took 16m58s and 20m55s, and lint took 16m28s to 23m34s (job start through completion, including setup).
Herdr took 12m02s and stock macOS Bash took 9m21s.
These are observed job durations, not queue delay or a percentile estimate.

The serial layout packs separate runners against a thirteen-minute script budget, leaving two minutes below the fifteen-minute healthy-job target for setup and variance.
`bin/fm-test-run.sh --list-lanes` reports the current shard count from the lane-composition owner.
The former 29-case host suite took 896663 ms in that green run.
Its five dialog-mirror cases now live in `tests/fm-supervision-host-mirror.test.sh`; every case and assertion is retained.
The per-case log timestamps attribute about 414 seconds to those cases and 483 seconds to the remainder, including final cleanup.
Their initial packing hints are conservatively rounded to 500000 ms and 550000 ms respectively; these are derived split estimates and must be replaced with completed script measurements.
Both portable parallel checks use three workers from the existing proven-isolated set, while their memberships remain disjoint.
Six canonical lint partitions retain every full-analysis root and the existing per-root limits.
No timeout is shortened to manufacture a faster result.

The executable coverage guard and CI matrix regression verify the new partition without dropping tests or lint roots.
The healthy-job target is not a claim about post-change hosted performance: include completed before/after run links and job durations in delivery evidence before claiming an improvement.
More jobs can increase queue delay at the account's shared runner limit.

## Recorded CI failures

[`tests/ci-flake-baseline.json`](../tests/ci-flake-baseline.json) is the tracked failure baseline for review rule rp-017.
It is a reviewer record, not a runner input: the suite runner does not read it, and a recorded failure stays a failed run and a red check.
Each entry names the test script, its lane, the failing assertion line, the failed and unchanged-base passing run links, an owner, an expiry date, and the SHA-256 digests of the sources it ran against.
An entry stays valid only while those sources are unchanged and before its expiry; renew or remove it after investigation.
Both entries' `tests/lib.sh` digests were refreshed after the rebase onto upstream #135, whose only change to that file is one comment line; the other recorded sources are unchanged.
An unchanged-source failure followed by a pass establishes intermittency, not a proven root cause or a waiver.
The focus sampler and host TERM wait still need investigation by the named owner before expiry.
The historical stock macOS cancellation was a runner-acquisition failure, with no test log; it is not a flaky-test baseline entry.
The workflow already uses Intel macOS runners for that check.

## Parallel lanes

The two parallel lanes use longest-processing-time assignment over those hints.
[`tests/fm-pi-primary-types.test.sh`](../tests/fm-pi-primary-types.test.sh) owns its typecheck dependencies independently of the lane's installed Pi runtime.
[`bin/fm-test-run.sh`](../bin/fm-test-run.sh) holds the duration values in `portable_parallel_weight_hints` and the ordered memberships and lane-specific prerequisite constraints beside `list_portable_parallel_1` and `list_portable_parallel_2`.
Read the derived packing estimates with that runner's `--check-coverage`; its header and `--help` own the output fields and the selection-specific `--list-scheduled` weight rules.
The largest individual hint sets a lower bound on the estimated duration of any split, regardless of how evenly the remaining work is assigned.
The CI cap follows the three-tier timeout policy in [Timeouts](#timeouts) below.

[`tests/fm-test-run.test.sh`](../tests/fm-test-run.test.sh), in `test_portable_parallel_lanes_stay_duration_balanced`, requires every parallel member to have a hint and the lane sums to differ by no more than five percent of the larger sum.
Its scheduling regressions also check stored parallel lane order and preserve serial-weight scheduling for other selections.
These checks do not detect a script outgrowing an existing hint or establish measured job headroom.
Refresh `portable_parallel_weight_hints` with the slowest completed `duration_ms` per script from several green CI runs' `fm-test-timing-portable-parallel-*` artifacts whenever the parallel set gains scripts or a member grows materially.

## Portable serial remainder

`portable-serial` includes every `tests/*.test.sh` that is neither proven-isolated nor `real-herdr-gated`.
It keeps watcher, lock, AFK, real tmux, daemon, secondmate lifecycle, bootstrap, the `live-harness-optin` family, GUI-backend, and other unproven work serial.
Membership is derived rather than enumerated, so a newly added test lands here by default.

## Portable serial CI shards

On green CI run [30725985757](https://github.com/kunchenguid/firstmate/actions/runs/30725985757), that remainder accumulated 19m04s of script time against a 20-minute job timeout.
On [PR 1495](https://github.com/kunchenguid/firstmate/pull/1495), its main step ran about 19m51s before the job was cancelled at that boundary.
`portable-serial-<k>of<n>` splits it across `n` separate CI runners.
Each shard is still strictly serial in itself, and separate runners mean no two of these stateful scripts ever share a machine, so the split needs no concurrency isolation proof.

`bin/fm-test-run.sh` owns `n` and refuses any lane whose `of<n>` disagrees with it.
`.github/workflows/ci.yml` derives the same `n` from `strategy.job-total` rather than a literal, so changing the shard count in either file without the other fails the lane loudly instead of leaving part of the required suite unrun.

Assignment is longest-processing-time bin packing over per-script duration hints embedded in `bin/fm-test-run.sh`.
[Verification inputs](#verification-inputs) owns the measurement provenance and exceptions.
A script with no hint gets the `PORTABLE_SERIAL_DEFAULT_WEIGHT_MS` default.
Hints only affect balance: the coverage guard keeps the partition complete and disjoint whatever they say, so a stale hint costs a slower shard rather than lost coverage.
Balance is still worth keeping current, because enough unmeasured scripts let one shard carry more than twice another shard's real work and reach the job cap while another runner sits idle.
`bin/fm-test-run.sh --check-coverage` reports the unmeasured share as `serial_unhinted=` and refuses past `PORTABLE_SERIAL_MAX_UNHINTED_PERCENT`.
That catches missing hints, not stale existing hints: the host suite still had a 41512 ms hint after growing to over 1000 seconds in CI, so the old split placed it beside another 12 minutes of work while passing the guard.
Refresh the hints whenever a serial member grows materially or the lane gains scripts, rather than waiting for missing-hint coverage to trip.

`bin/fm-test-run.sh` owns the per-shard packing, so its `--check-coverage` output is the current account of lane size and coverage rather than a copied inventory.
Its header and `--help` own the modeled-budget check and output fields; read the current estimates from `--check-coverage` instead of retaining copied lane sums here.
[`tests/fm-test-run.test.sh`](../tests/fm-test-run.test.sh), in `test_portable_serial_packing_budget_boundary`, verifies acceptance exactly at the budget and refusal one millisecond above it through the executable runner.
The watch-triage suite is three serial members so no one file occupies a whole CI shard: `tests/fm-watch-triage.test.sh` (classifier, signal/turn-end absorb, wedge ladder, gone endpoints, TERM, busy-pane age, timer repair, procevent, heartbeat/afk hand-off, exit picker; hint 736368 ms), `tests/fm-watch-triage-pause.test.sh` (declared waits, captain-call holds, pause transitions, away/quiet holds, paused-until and background-job waits; hint 543517 ms), and `tests/fm-watch-triage-wedge-defer.test.sh` (wedge-threshold deferrals; hint 661765 ms).
Those packing weights are Ubuntu timing-artifact maxima from the 2026-11-03 refresh.
The estimates use per-file maxima from different runs, not measured rebalanced jobs or an end-to-end latency guarantee.
Even so, maxima from four runs do not establish a P95 or guarantee future headroom.
Job timeouts remain hang tripwires under the policy in [Timeouts](#timeouts) below; they are not the desired healthy duration.
`tests/fm-ci-workflow.test.sh` compares the parsed CI matrix to the executable runner lanes, and the runner rejects parallel `--jobs` on a serial lane even when that shard has only one member.

Refresh the CI-derived hints by downloading the per-shard timing artifacts from several green CI runs and replacing the `portable_serial_weight_hints` table in `bin/fm-test-run.sh` with the slowest measured `duration_ms` per `path`:

```sh
for run in <run-id> <run-id> <run-id>; do
  gh-axi run download "$run" -R kunchenguid/firstmate --dir "/tmp/fm-serial/$run"
done
jq -r '.scripts[] | select(.exit == 0) | [.path, .duration_ms] | @tsv' /tmp/fm-serial/*/fm-test-timing-portable-serial-*/*.json \
  | awk -F'\t' '$2 > m[$1] { m[$1] = $2 } END { for (p in m) print p, m[p] }' \
  | LC_ALL=C sort
bin/fm-test-run.sh --check-coverage
```

A timed-out shard may upload no artifact, so include a complete green run or the slowest scripts go unmeasured in exactly the shard that needs them most.
Completed shards from a partial run can supplement that complete baseline, but never treat missing tail scripts or the timeout duration as successful samples.
Measure native-Windows-only scripts through the focused Git Bash runner and retain that `duration_ms` separately, because the portable CI shards skip them.

## Coverage guard

`bin/fm-test-run.sh --check-coverage` verifies that both parallel lanes partition the proven-isolated set.
It also verifies that the parallel lanes, portable serial lane, and real-Herdr family are disjoint and cover every `tests/*.test.sh` script.
It separately verifies that the portable serial CI shards are non-empty, disjoint, and together equal the portable serial lane.
Its hint-coverage and modeled-budget checks are described in [Portable serial CI shards](#portable-serial-ci-shards); neither replaces inspection of actual CI timing artifacts.

## Timing artifacts

Portable shards, each portable serial shard, and the Herdr lane upload runner-generated timing JSON.
`bin/fm-test-run.sh --aggregate-json` creates the combined summary artifact.
`.github/workflows/ci.yml` owns the exact artifact names and aggregation wiring.

## Lint partitions and end-to-end latency

`bin/fm-lint.sh` owns the canonical CI partitions (CI runs six), each attempting full source-aware ShellCheck analysis and running workflow validation, backend-purity, and tmux-socket checks.
CI requires its per-root bounds, so an unenforceable deadline or address-space limit refuses lint rather than running uncapped; the script header owns the envelope, per-root execution contract, and memory fallback.
Its `--list-files` interface exposes partition membership; `tests/fm-lint.test.sh` verifies complete/disjoint executed roots, initial analysis flags, and fallback reporting.
The workflow uploads each partition's quiet telemetry plus its per-root lifecycle sidecar to distinguish analysis cost, memory use, and host contention.
No fast mode, path skips, or paid runner provisioning is part of this layout.

The longer-term performance objective remains a complete green run under fifteen minutes including start delay, but the three watch-triage members still sum to about 32 minutes of CI test time.
The immediate packing target is the runner's modeled script budget, not a claim that more shards alone can make an indivisible script faster.
The layout uses thirty-eight long-lived Linux jobs (twenty-nine serial, two parallel, Herdr, six lint), plus short checks and macOS; insufficient shared account capacity can erase the packing gain.
Compare complete before/after runs, preserve cancelled and partial-run evidence, and measure a representative normal-run sample before claiming a P95 improvement.
The workflow retains per-PR supersession and keeps only the newest of close main pushes' runs, without changing the compliance workflow's event semantics.

## Local entry points

[CONTRIBUTING.md](../CONTRIBUTING.md) owns the local test policy and common entry points.
`bin/fm-test-run.sh --help` owns exact lane names, selection flags, and bounded `--jobs` mechanics.

## Timeouts

CI job timeouts follow one three-tier policy, so the workflow reads as a policy rather than as a collection of per-job numbers.
Every tier is a hang tripwire with headroom above the healthy duration, never a packing estimate or a runtime target.
A lane that reaches its tier bound needs investigation and a distribution or runtime fix, not a larger timeout to fit the same work.

| Tier | Jobs | Bound | Rationale |
|---|---|---|---|
| Fast | coverage guard, repo invariants, timing aggregate, Full suite verdict | 5 minutes | Seconds-long local work, so the tripwire only catches a hung runner. |
| Normal | lint partitions, portable parallel shards, portable serial shards, macOS stock Bash | 30 minutes, one value shared by every job in the tier | One shared hang tripwire keeps every ordinary test and lint lane on the same policy instead of allowing per-lane packing estimates or one-off caps to set the bound. |
| Heavy | Herdr | family-run step 20 minutes under a 75-minute job-level last-resort backstop | Healthy runs finish in about 7-10 minutes, so the step tripwire fails a wedged suite while the `always()` cleanup and timing upload still run, and the job cap only catches a hang outside that step. |

[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) holds the executable values and names each job's tier beside its `timeout-minutes`.
[`tests/fm-ci-workflow.test.sh`](../tests/fm-ci-workflow.test.sh) holds the policy against the parsed workflow: every job belongs to exactly one tier, the workflow carries exactly three distinct job-level values, the fast tier stays within 5-10 minutes, the normal jobs share one 30-minute budget, and the Herdr family-run step is the 20-minute tripwire below its job backstop with an `always()` teardown after it.
A passing coverage guard does not establish a healthy job duration; refresh the healthy figures above from the lanes' uploaded timing artifacts.
