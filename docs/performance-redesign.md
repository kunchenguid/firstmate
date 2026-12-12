# Performance and readability redesign

Status: Phase 1 landed on branch `fm/perf-readability-redesign` (December 2026).
Scope so far is deliberately narrow: prove the two structural fixes on the
hottest paths, measure them, and set the rules the rest of the tree migrates
to. God-file splits are Phase 2 candidates, not this change.

## Audit (what the numbers said)

`bin/` holds 261 scripts, about 148k lines. The largest files mix parsing,
classification, rendering, and process control in one process-wide namespace:

| file | lines | functions |
| --- | ---: | ---: |
| `bin/fm-spawn.sh` | 8318 | 92 |
| `bin/fm-watch.sh` | 4930 | 97 |
| `bin/fm-teardown.sh` | 4310 | - |
| `bin/fm-wake-lib.sh` | 3504 | 140 |
| `bin/fm-classify-lib.sh` | 2988 | 108 |
| `bin/fm-fleet-snapshot.sh` | 2110 | - |
| `bin/fm-bootstrap.sh` | 1838 | - |
| `bin/fm-session-start.sh` | 1125 | - |

Idiom counts across `bin/`: 10,190 command substitutions in 243 files, 1,079
`jq` calls in 89 files, 532 lib sources in 157 files, 477 `while read` loops,
187 `date +%s` calls. Three structural costs stood out:

1. **Per-field file rescans.** `fm_meta_get` (in `bin/fm-backend.sh`) answers
   one field per call by re-reading the whole `state/<id>.meta` file inside a
   subshell. The fleet snapshot asked ~20 fields per task - roughly 20 file
   scans and 20 forks per task, multiplied by fleet size.
2. **Serial independent probes.** `bin/fm-session-start.sh` ran each task's
   endpoint-liveness read one at a time, so the digest stage's ceiling was
   `tasks x per-read bound` (10s default each). Two other callers
   (`bin/fm-bootstrap.sh`, `bin/fm-fleet-snapshot.sh`) had already proven the
   bounded-parallel shape with ordered replay; session-start was the outlier
   still paying the serial copy.
3. **God-files.** The big scripts above own several layers at once, which is
   why the same patterns (meta reading, parallel probing) were re-rolled per
   caller instead of shared.

Hard constraint discovered during the audit: the tree must run under bash
3.2 (`/bin/bash` on macOS) as well as modern bash, so no associative arrays,
no `mapfile`, and empty-array expansion under `set -u` is a trap. All new
code is written and tested against that ceiling.

## Target architecture

Four layers, each with one owner:

- **State-read layer** - one load per record per process. `bin/fm-meta-lib.sh`
  parses a meta file once into `FM_META_VALUE_<KEY>` variables; fields are
  then memory reads. Semantics are contractually identical to `fm_meta_get`
  (last value wins, missing file/key = empty, never errors), pinned by
  `tests/fm-meta-lib.test.sh` including an injection-shaped value that must
  stay literal.
- **Pure classifiers** - status/verb folding and friends stay in
  `bin/fm-classify-lib.sh`; they consume loaded records and strings, never
  files.
- **Bounded-parallel probes** - `bin/fm-parallel-lib.sh` codifies the shape
  bootstrap and snapshot had each grown separately: submit independent jobs
  up to a cap, land per-job exit statuses in files, and let the caller render
  in its own (record/glob) order so concurrency can never interleave or
  mis-attribute output. Batch-wait semantics: a batch pays its slowest job
  once, never a rolling tail. A failed batch setup returns 1 so callers fall
  back to their existing serial path.
- **Renderers** - digestion and snapshot rows consume loaded records. They
  never re-read a file per field.

## Phase 1 (this branch)

- `bin/fm-meta-lib.sh` and `bin/fm-parallel-lib.sh` added (commit `176e376c`),
  each with a behavior suite (`tests/fm-meta-lib.test.sh`,
  `tests/fm-parallel-lib.test.sh`) registered in `bin/fm-test-run.sh`.
- `bin/fm-session-start.sh`: fleet-state endpoint reads now prefetch in
  bounded parallel batches (`FM_SESSION_START_ENDPOINT_CONCURRENCY`, default
  8, clamped 32; cap 1 reproduces the old serial behavior). Render replays
  verdicts in glob order; a job that died before recording a status maps to
  the same 124 failure class as a fired bound. Bench on a synthetic
  8-task fleet with a 0.5s fake probe: endpoint lines byte-identical between
  modes, digest wall 20.91s serial-equivalent vs 16.94s parallel - the 3.97s
  delta matching the predicted 8x0.5s -> ~0.5s probe-stage gain.
- `bin/fm-fleet-snapshot.sh`: `task_json_row` and `prefetch_task_observations`
  load each captured record once (16 scans per task -> 1), and
  `contribution_tasks_json` does the same per record. The legacy per-field
  `meta_value` remains only for the two-call generation check. Snapshot
  suites (`fm-fleet-snapshot-view`, `fm-fleet-snapshot-contribution-input`)
  pass unchanged.

Measured micro-benchmark for the reader (21-field record, 200 records):
per-field `fm_meta_get` 7.0-7.3s vs one `fm_meta_load` + in-memory fields
0.29-0.30s, about 24x. Lesson recorded in the lib: the first implementation
forked per line (`$(printf %q ...)`) and erased the entire gain; fork-free
quoting fixed it - and `printf %q` itself was later replaced with
single-quoted assignment words after an independent review showed bash
3.2's `%q` leaves leading/post-colon tildes unescaped for eval to expand.

Hardening pass (commit `878fa412`, from an independent read-only review of
the transport code): job names carry a hash suffix over the full original
name so sanitization collisions and overlong names cannot share a status
file; session-start records each submitted (backend, target, window)
tuple and trusts a prefetched verdict only when the reloaded record still
matches - unsubmitted or retargeted records probe inline, never printing
a borrowed or fabricated verdict; status validation is digits-only;
command-less submits are refused; cleanup settles outstanding jobs;
`fm_par_begin` refuses re-entry and owns cap normalization; no-argument
entry points are guarded under `set -u`.

## Rules going forward

1. Load a record once per process; never fork per field on a hot path.
   `fm_meta_get` still has 183 call sites in 26 files - one- and two-field
   callers may stay, but any loop over tasks must migrate to
   `fm_meta_load` + `fm_meta_field`.
2. New independent probes join `fm-parallel-lib.sh` instead of hand-rolled
   background batches; rendering always replays in record order.
3. Printed order is a contract: concurrency changes timing, never output.
4. Everything must run under bash 3.2 and modern bash; test both where the
   harness allows.

## Phase 2 candidates (not in this change)

- Split the god-files along the layer seams above, starting with whichever
  of `fm-spawn.sh` / `fm-watch.sh` / `fm-teardown.sh` changes next force
  touching them anyway - extraction follows live work, not a big-bang
  rewrite.
- Profile session-start's remaining serial stages: the synthetic bench
  baseline (~16.5s with zero probe cost converging) sits outside the fleet
  digest - bootstrap detection and wake draining are the next measurement
  targets.
- Migrate remaining multi-field `fm_meta_get` loops opportunistically as
  their files are touched.
