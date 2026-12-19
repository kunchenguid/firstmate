//! Soak: drives the event core over a throwaway home it creates itself.
//!
//! One thread injects a scenario, another observes with the event core, and
//! both log against one clock. `bin/fm-fmd-soak.sh` generates the scenario,
//! owns its row format, and scores the two logs.

use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use crate::events::{Core, Limits};
use crate::shadow::event_row;

/// Scans a `settle` waits for, and that follow the last injection. The first
/// may have started before the previous write, the second has seen it, and
/// the third proves nothing more follows.
const SETTLE_SCANS: u64 = 3;

#[derive(Debug, PartialEq, Eq)]
struct Step {
    step: String,
    delay: Duration,
    op: String,
    id: String,
    payload: Vec<u8>,
}

fn unescape(text: &str) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity(text.len());
    let mut bytes = text.bytes();
    while let Some(b) = bytes.next() {
        if b != b'\\' {
            out.push(b);
            continue;
        }
        out.push(match bytes.next() {
            Some(b'\\') => b'\\',
            Some(b't') => b'\t',
            Some(b'r') => b'\r',
            Some(b'n') => b'\n',
            _ => return Err(format!("bad escape in {text}")),
        });
    }
    Ok(out)
}

fn parse(text: &str) -> Result<Vec<Step>, String> {
    let mut steps = Vec::new();
    for row in text.lines().filter(|r| !r.is_empty() && !r.starts_with('#')) {
        let cells: Vec<&str> = row.split('\t').collect();
        let [step, delay, op, id, payload] = cells[..] else {
            return Err(format!("scenario row needs 5 cells: {row}"));
        };
        let known = [
            "seed", "append", "rewrite", "replace", "meta", "link", "target", "remove", "settle",
        ];
        if !known.contains(&op) {
            return Err(format!("unknown scenario op {op}"));
        }
        if id.is_empty() || id.starts_with('.') || id.contains('/') {
            return Err(format!("bad scenario task id {id}"));
        }
        steps.push(Step {
            step: step.to_string(),
            delay: Duration::from_millis(delay.parse().map_err(|_| format!("bad delay {delay}"))?),
            op: op.to_string(),
            id: id.to_string(),
            payload: unescape(payload)?,
        });
    }
    Ok(steps)
}

fn append(path: &Path, bytes: &[u8]) -> io::Result<()> {
    fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)?
        .write_all(bytes)
}

/// Replace a file the way an atomic writer does.
fn swap(state: &Path, path: &Path, bytes: &[u8]) -> io::Result<()> {
    let tmp = state.join(".soak-swap");
    fs::write(&tmp, bytes)?;
    fs::rename(&tmp, path)
}

fn inject(home: &Path, s: &Step) -> io::Result<()> {
    let state = home.join("state");
    let status = state.join(format!("{}.status", s.id));
    let meta = state.join(format!("{}.meta", s.id));
    let target = home.join("targets").join(&s.id);
    match s.op.as_str() {
        "seed" | "append" => append(&status, &s.payload),
        "rewrite" => {
            let mut bytes = fs::read(&status)?;
            bytes.extend_from_slice(&s.payload);
            swap(&state, &status, &bytes)
        }
        "replace" => swap(&state, &status, &s.payload),
        "meta" => swap(&state, &meta, &s.payload),
        "link" => {
            append(&target, &s.payload)?;
            symlink(&target, &status)
        }
        "target" => append(&target, &s.payload),
        "remove" => {
            for path in [&status, &meta] {
                match fs::remove_file(path) {
                    Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
                    _ => {}
                }
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

/// Wait until the observer has finished `SETTLE_SCANS` more scans, so the
/// next change can never merge with the previous one, however slow the host.
/// Returns at once when the observer has ended for any reason.
fn settle(scans: &AtomicU64, observer: &thread::ScopedJoinHandle<'_, io::Result<()>>) {
    let target = scans.load(Ordering::SeqCst) + SETTLE_SCANS;
    while scans.load(Ordering::SeqCst) < target && !observer.is_finished() {
        thread::sleep(Duration::from_millis(5));
    }
}

fn observe(
    mut core: Core,
    mut log: fs::File,
    start: Instant,
    interval: Duration,
    scans: &AtomicU64,
    stop: &AtomicBool,
) -> io::Result<()> {
    while !stop.load(Ordering::SeqCst) {
        thread::sleep(interval);
        let tick = core.scan()?;
        let ms = start.elapsed().as_millis();
        for e in &tick.events {
            log.write_all(event_row(ms, e).as_bytes())?;
        }
        scans.fetch_add(1, Ordering::SeqCst);
    }
    Ok(())
}

/// Run a scenario; writes `home/`, `inject.tsv`, and `events.tsv` under a new
/// output directory and returns the number of injected steps.
pub fn run(scenario: &Path, out: &Path, interval: Duration) -> Result<usize, String> {
    let text = fs::read_to_string(scenario)
        .map_err(|e| format!("cannot read {}: {e}", scenario.display()))?;
    let steps = parse(&text)?;
    let home: PathBuf = out.join("home");
    if fs::symlink_metadata(&home).is_ok() {
        return Err(format!("{} already holds a soak run", out.display()));
    }
    drive(&steps, out, &home, interval).map_err(|e| format!("soak stopped: {e}"))?;
    Ok(steps.len())
}

fn drive(steps: &[Step], out: &Path, home: &Path, interval: Duration) -> io::Result<()> {
    let state = home.join("state");
    fs::create_dir_all(&state)?;
    fs::create_dir_all(home.join("targets"))?;
    let mut inject_log = fs::File::create(out.join("inject.tsv"))?;
    let event_log = fs::File::create(out.join("events.tsv"))?;
    let seeds = steps.iter().take_while(|s| s.op == "seed").count();
    for s in &steps[..seeds] {
        inject(home, s)?;
    }
    let mut core = Core::new(
        &state,
        Limits {
            max_tasks: 4096,
            max_read: 256 * 1024,
            max_status: 1024 * 1024,
            max_meta: 64 * 1024,
        },
    );
    core.scan()?;

    let start = Instant::now();
    let scans = AtomicU64::new(0);
    let stop = AtomicBool::new(false);
    thread::scope(|scope| {
        let observer = scope.spawn(|| observe(core, event_log, start, interval, &scans, &stop));
        let injected = steps[seeds..].iter().try_for_each(|s| {
            if s.op == "settle" {
                settle(&scans, &observer);
                return Ok(());
            }
            thread::sleep(s.delay);
            let ms = start.elapsed().as_millis();
            inject(home, s)?;
            writeln!(inject_log, "{}\t{ms}\t{}\t{}", s.step, s.op, s.id)
        });
        settle(&scans, &observer);
        stop.store(true, Ordering::SeqCst);
        let observed = observer
            .join()
            .unwrap_or_else(|_| Err(io::Error::other("observer panicked")));
        injected.and(observed)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scenario_rows_parse_and_reject_bad_input() {
        let steps = parse("#fm-soak\tv1\n3\t40\tappend\ta\tdone: x\\ty\\n\n").unwrap();
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].payload, b"done: x\ty\n");
        assert_eq!(steps[0].delay, Duration::from_millis(40));
        assert!(parse("1\t0\tappend\ta\n").is_err());
        assert!(parse("1\t0\texplode\ta\t\n").is_err());
        assert!(parse("1\t0\tappend\t../a\t\n").is_err());
        assert!(parse("1\t0\tappend\ta\tx\\q\n").is_err());
    }

    #[test]
    fn settle_returns_when_the_observer_panicked() {
        thread::scope(|scope| {
            let observer = scope.spawn(|| -> io::Result<()> { panic!("core fault") });
            settle(&AtomicU64::new(0), &observer);
            assert!(observer.join().is_err());
        });
    }

    #[test]
    fn small_soak_sees_every_injected_wake() {
        let dir = std::env::temp_dir().join(format!("fmd-soak-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let scenario = dir.join("scenario.tsv");
        fs::write(
            &scenario,
            "0\t0\tseed\ta\tworking: s\\n\n\
             1\t1\tappend\ta\tblocked: one\\nprose\\n\n\
             2\t0\tsettle\t-\t\n\
             3\t1\treplace\ta\tnote: other\\n\n\
             4\t0\tsettle\t-\t\n\
             5\t1\trewrite\ta\tdone: two\\n\n",
        )
        .unwrap();
        let count = run(&scenario, &dir, Duration::from_millis(5)).unwrap();
        assert_eq!(count, 6);
        let events = fs::read_to_string(dir.join("events.tsv")).unwrap();
        let wakes: Vec<String> = events
            .lines()
            .map(|l| l.split('\t').collect::<Vec<_>>())
            .filter(|c| c[3] == "yes")
            .map(|c| c[5].to_string())
            .collect();
        assert_eq!(wakes, ["blocked: one", "history replaced", "done: two"]);
        assert!(run(&scenario, &dir, Duration::from_millis(5)).is_err());
        fs::remove_dir_all(&dir).unwrap();
    }
}
