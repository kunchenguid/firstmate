# fmd: the opt-in Firstmate supervision sidecar

fmd is a separate Rust program that reads the same state files the bash scripts write.
Bash stays the default and the fallback.
Nothing in this directory is needed to run Firstmate.
The crate uses only the Rust standard library, so a build needs cargo and no network.

## Build

Run `cargo build --release --manifest-path fmd/Cargo.toml` on each host that will run fmd.
The binary lands at `fmd/target/release/fmd`.
Binaries built on the host need no distribution step.
Do not commit `fmd/target/`.

## Modes

The home-local file `config/supervision` holds one line: `legacy`, `shadow`, or `fmd`.
A missing file or any other value means `legacy`.
`bin/fm-fmd-seam.sh` is the single reader of that file for bash callers.
`fmd mode --home <FM_HOME>` prints the same verdict from the Rust side.
Both readers take the raw first line with no trimming and honor `$FM_CONFIG_OVERRIDE`.

In `legacy`, the bash watcher is the only supervision path.
In `shadow`, bash stays authoritative and fmd output may be compared against it.
In `fmd`, a caller may defer to fmd only when `fm_fmd_defer` also finds a usable binary.
When the binary is absent, callers stay on bash.

## What this provides

`fmd open-decisions`, `fmd last-event`, `fmd meta`, `fmd snapshot`, `fmd beat`, `fmd check`, and `fmd answers` read `state/<id>.status`, `state/<id>.meta`, and `state/.last-watcher-beat`.
No command writes to a home it reads.
The binary counts for the seam only through `$FM_FMD_BIN` or this repo's `fmd/target/` builds, never through `PATH`.
Parity fixtures live under `fmd/fixtures/`.
They cover each rule where a looser reader would disagree with bash: exact correlation tokens, complete key tokens, empty `kind=`, symlinked status and meta files, CR bytes, unrecognized prefixes, legacy captain lines, and the `FM_CLASSIFY_*` verb and prefix overrides.
`fmd/fixtures/answers.tsv` holds bash's answers for those fixtures, and both the bash tests and `cargo test` are held to it.
A custom `FM_CAPTAIN_RE` is a regular expression fmd cannot evaluate, so the commands whose answers depend on it refuse to run while it is set.

## Watch-only shadow

`bin/fm-fmd-shadow.sh run` starts one `fmd shadow` process on a home whose `config/supervision` says `shadow`.
It only reads the home, writes only under its output directory, and ends itself.
Nothing acts on its answers, and no supervision script starts it or reads it.
Its CPU and memory budget is fixed and does not grow with the number of tasks.
Only Linux enforces the memory part; on macOS, measure the peak and pass it to `compare`, or the report does not check it.
Each change is frozen into a frame holding the exact bytes fmd answered from.
`bin/fm-fmd-shadow.sh compare` later answers the same frames with the bash functions supervision uses, so a difference is a logic difference and never a read race.
That script's header owns the answer fields, the class of every difference, the budget defaults, and the exit codes.

1. Build fmd on the host and run `bin/fm-fmd-check.sh --build`.
2. Write `shadow` to the canary home's `config/supervision`.
3. Run `bin/fm-fmd-shadow.sh run --home <FM_HOME> --out <dir>`, with `<dir>` outside the home.
4. Run `bin/fm-fmd-shadow.sh compare --out <dir>` and read `<dir>/report.md`.
5. Remove `config/supervision` to return the home to `legacy`.

A clean report on a quiet home proves little, so read its coverage section before relying on the verdict.
fmd replaces invalid UTF-8 with U+FFFD and treats only ASCII whitespace as space, so unusual bytes can show up as differences.

## Event core and soak

`src/events.rs` turns state-file changes into ordered events by polling `lstat`, with no fork and no write; its header owns the cursor and wake rules.
Only the shadow and the soak use it.
`bin/fm-fmd-soak.sh run --out <dir>` scores its wake precision, recall, order, relevance, and latency against injected events on a throwaway home.
The expected wakes are labelled by the bash event rules, and any missed, duplicate, spurious, out-of-order, or wrongly classified wake fails the run; latency is only reported.

## Verification status

The crate has not been compiled or parity-checked on every host, and a host without cargo checks only the bash side.
Before any home sets `config/supervision` to `shadow` or `fmd`, run `bin/fm-fmd-check.sh --build` on that host with cargo installed and require it to pass.
Until then, keep the default `legacy` mode.

## Contract check

Run `bin/fm-fmd-check.sh` after every change to the supervision scripts or to `fmd/`.
`--build` rebuilds the release binary, the one the seam prefers, before checking.
The check bounds each shared supervision script to at most one seam line.
The check compares fmd's open decisions and every `fmd answers` field with bash on the same fixtures.
The check runs `fmd check` on a fixture home, never on live fleet state.
Do not rewrite `fm-watch.sh`, `fm-crew-state.sh`, or `fm-spawn.sh` in place.

## Possible later work

A later change could let the event core replace per-home polling loops, once a shadow report is clean and a soak passes.
Another could move dispatch admission checks into fmd.
Only paths that run per tick, per worker, or per tool call are worth compiling.
Fixes that need only bash stay plain bash.
