//! Watch-only shadow of one home.
//!
//! Reads the home's state directory on a fixed interval and writes what it
//! saw and what it would answer under `--out`, and nowhere else. It runs no
//! command, sends no signal, and nothing reads its output while it runs.
//! It ends itself when its duration ends or when it breaks its CPU budget.
//!
//! Each change is frozen into a frame: the exact bytes fmd answered from.
//! `bin/fm-fmd-shadow.sh compare` later runs the bash functions on those
//! same bytes, so a difference is a logic difference, never a race.

use std::collections::BTreeSet;
use std::ffi::OsString;
use std::fs;
use std::io::{self, Read, Write};
use std::os::raw::c_long;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant};

use crate::answers;
use crate::events::{Core, Event, Limits};
use crate::state;

pub struct Config {
    pub home: PathBuf,
    pub state: PathBuf,
    pub out: PathBuf,
    pub duration: Duration,
    pub interval: Duration,
    /// Share of one core, in percent.
    pub cpu_pct: u64,
    pub max_frames: u64,
    pub limits: Limits,
}

/// CPU allowance on top of the percentage, for the first full read.
const CPU_GRACE: Duration = Duration::from_secs(2);

extern "C" {
    /// C library process CPU time. The standard library has no equivalent.
    fn clock() -> c_long;
}

/// CPU time this process has used. POSIX fixes `CLOCKS_PER_SEC` at one
/// million, so `clock()` counts microseconds on Linux and macOS alike.
fn cpu_time() -> Duration {
    // SAFETY: `clock` takes no arguments and touches no caller memory.
    let ticks = unsafe { clock() };
    Duration::from_micros(u64::try_from(ticks).unwrap_or(0))
}

/// The real path `path` has or would have once created, without creating it.
fn resolve(path: &Path) -> io::Result<PathBuf> {
    let mut base = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()?.join(path)
    };
    if base.components().any(|c| c == Component::ParentDir) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "path must not contain ..",
        ));
    }
    let mut rest: Vec<OsString> = Vec::new();
    while fs::symlink_metadata(&base).is_err() {
        let Some(name) = base.file_name().map(|n| n.to_os_string()) else {
            break;
        };
        rest.push(name);
        base.pop();
    }
    let mut real = fs::canonicalize(&base)?;
    real.extend(rest.iter().rev());
    Ok(real)
}

/// Refuse an output directory that overlaps the home or its state, or that
/// already holds a shadow run. Returns the resolved directory.
fn check_out(cfg: &Config) -> Result<PathBuf, String> {
    let show = |p: &Path, e: io::Error| format!("cannot resolve {}: {e}", p.display());
    let out = resolve(&cfg.out).map_err(|e| show(&cfg.out, e))?;
    for watched in [&cfg.home, &cfg.state] {
        let real = fs::canonicalize(watched).map_err(|e| show(watched, e))?;
        if out.starts_with(&real) || real.starts_with(&out) {
            return Err(format!(
                "--out {} overlaps the watched {}",
                out.display(),
                real.display()
            ));
        }
    }
    for name in ["shadow.log", "events.tsv", "frames"] {
        if fs::symlink_metadata(out.join(name)).is_ok() {
            return Err(format!(
                "--out {} already holds a shadow run",
                out.display()
            ));
        }
    }
    Ok(out)
}

/// One `events.tsv` record.
pub fn event_row(ms: u128, e: &Event) -> String {
    let yes_no = |v: bool| if v { "yes" } else { "no" };
    format!(
        "{ms}\t{}\t{}\t{}\t{}\t{}\n",
        e.id,
        e.kind,
        yes_no(e.wake),
        e.relevant.map_or("-", yes_no),
        answers::escape(&e.text)
    )
}

enum Frozen {
    Bytes(u64),
    TooLarge,
}

fn read_capped(path: &Path, cap: u64) -> io::Result<Option<Vec<u8>>> {
    let mut bytes = Vec::new();
    fs::File::open(path)?.take(cap + 1).read_to_end(&mut bytes)?;
    Ok((bytes.len() as u64 <= cap).then_some(bytes))
}

/// Copy one state file into a frame so that the bash readers see the same
/// file type, readability, and bytes fmd saw. A symlink stays a symlink, but
/// to a frozen copy of its target.
fn freeze(state_dir: &Path, frame: &Path, name: &str, cap: u64) -> io::Result<Frozen> {
    let src = state_dir.join(name);
    let dst = frame.join("state").join(name);
    let Ok(meta) = fs::symlink_metadata(&src) else {
        return Ok(Frozen::Bytes(0));
    };
    let target = if meta.file_type().is_symlink() {
        symlink(Path::new("../targets").join(name), &dst)?;
        fs::create_dir_all(frame.join("targets"))?;
        frame.join("targets").join(name)
    } else {
        dst
    };
    match fs::metadata(&src) {
        // A dangling link stays dangling; a file that just left stays gone.
        Err(_) => return Ok(Frozen::Bytes(0)),
        Ok(m) if !m.is_file() => {
            fs::create_dir(&target)?;
            return Ok(Frozen::Bytes(0));
        }
        Ok(_) => {}
    }
    match read_capped(&src, cap) {
        Ok(Some(bytes)) => {
            fs::write(&target, &bytes)?;
            Ok(Frozen::Bytes(bytes.len() as u64))
        }
        Ok(None) => Ok(Frozen::TooLarge),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Frozen::Bytes(0)),
        Err(_) => {
            fs::write(&target, b"")?;
            fs::set_permissions(&target, fs::Permissions::from_mode(0o000))?;
            Ok(Frozen::Bytes(0))
        }
    }
}

struct Run<'a> {
    cfg: &'a Config,
    out: PathBuf,
    log: fs::File,
    events: fs::File,
    frames: u64,
    event_count: u64,
    wake_count: u64,
    /// Changed tasks not yet frozen, oldest scan first by id order.
    dirty: BTreeSet<String>,
}

impl<'a> Run<'a> {
    fn new(cfg: &'a Config, out: PathBuf) -> io::Result<Run<'a>> {
        fs::create_dir_all(out.join("frames"))?;
        Ok(Run {
            cfg,
            log: fs::File::create(out.join("shadow.log"))?,
            events: fs::File::create(out.join("events.tsv"))?,
            out,
            frames: 0,
            event_count: 0,
            wake_count: 0,
            dirty: BTreeSet::new(),
        })
    }

    /// Whether the process has used more CPU than its share of the run so far.
    fn over_budget(&mut self, start: Instant) -> io::Result<bool> {
        let cpu = cpu_time();
        let allowed = start.elapsed().mul_f64(self.cfg.cpu_pct as f64 / 100.0) + CPU_GRACE;
        if cpu <= allowed {
            return Ok(false);
        }
        writeln!(
            self.log,
            "budget-exceeded cpu cpu_ms={} allowed_ms={}",
            cpu.as_millis(),
            allowed.as_millis()
        )?;
        Ok(true)
    }

    /// Freeze the tasks the per-cycle bound left over when the run ends on
    /// time. Returns whether the run stayed inside its CPU budget.
    fn drain(&mut self, start: Instant) -> io::Result<bool> {
        while !self.dirty.is_empty() && self.frames < self.cfg.max_frames {
            self.write_frame()?;
            if self.over_budget(start)? {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// Freeze changed tasks into one frame and answer from it. After the
    /// first frame, stops once the per-cycle byte bound is reached and
    /// leaves the rest for the next cycle. Returns the tasks frozen.
    fn write_frame(&mut self) -> io::Result<usize> {
        let first = self.frames == 0;
        let frame = self.out.join("frames").join(format!("{:06}", self.frames));
        fs::create_dir_all(frame.join("state"))?;
        self.frames += 1;
        let mut unread = BTreeSet::new();
        let mut used = 0;
        let mut frozen = 0;
        while let Some(id) = self.dirty.pop_first() {
            let limits = &self.cfg.limits;
            for (name, cap) in [
                (format!("{id}.meta"), limits.max_meta),
                (format!("{id}.status"), limits.max_status),
            ] {
                match freeze(&self.cfg.state, &frame, &name, cap)? {
                    Frozen::Bytes(n) => used += n,
                    Frozen::TooLarge => {
                        unread.insert(id.clone());
                    }
                }
            }
            if unread.contains(&id) {
                for name in [format!("{id}.meta"), format!("{id}.status")] {
                    let _ = fs::remove_file(frame.join("state").join(name));
                }
            }
            frozen += 1;
            if !first && used >= limits.max_read {
                break;
            }
        }
        let text = answers::render(&frame.join("state"), &unread);
        fs::write(frame.join("fmd.tsv"), text)?;
        Ok(frozen)
    }
}

/// Run the shadow. `Ok(true)` means it ended on time inside its budget,
/// `Ok(false)` that it stopped itself for breaking the CPU budget.
pub fn run(cfg: &Config) -> Result<bool, String> {
    if state::supervision_mode(&cfg.home) != "shadow" {
        return Err(format!(
            "{} is not opted in: config/supervision must say shadow",
            cfg.home.display()
        ));
    }
    let out = check_out(cfg)?;
    run_loop(cfg, out).map_err(|e| format!("shadow stopped: {e}"))
}

fn run_loop(cfg: &Config, out: PathBuf) -> io::Result<bool> {
    let mut run = Run::new(cfg, out)?;
    let mut core = Core::new(&cfg.state, cfg.limits.clone());
    let start = Instant::now();
    let mut cycles = 0u64;
    let mut max_cycle = Duration::ZERO;
    let mut read_errors = 0u64;
    let mut frames_capped = 0usize;
    let mut untracked = 0usize;
    let within_budget = loop {
        let cpu_before = cpu_time();
        cycles += 1;
        match core.scan() {
            Ok(tick) => {
                let ms = start.elapsed().as_millis();
                let mut rows = String::new();
                for e in &tick.events {
                    rows.push_str(&event_row(ms, e));
                    run.event_count += 1;
                    run.wake_count += u64::from(e.wake);
                }
                run.events.write_all(rows.as_bytes())?;
                let changed = tick.changed.len();
                run.dirty.extend(tick.changed);
                untracked = untracked.max(tick.untracked);
                if !run.dirty.is_empty() && run.frames >= cfg.max_frames {
                    if frames_capped == 0 {
                        writeln!(run.log, "frames-capped ms={ms} frames={}", run.frames)?;
                    }
                    frames_capped += run.dirty.len();
                    run.dirty.clear();
                } else if !run.dirty.is_empty() {
                    let frozen = run.write_frame()?;
                    let beat = state::beat_age_seconds(&cfg.state)
                        .map_or_else(|| "unknown".to_string(), |s| s.to_string());
                    writeln!(
                        run.log,
                        "cycle={cycles} ms={ms} changed={changed} frozen={frozen} \
                         frame={:06} events={} tracked={} untracked={} \
                         watcher_beat_age={beat}",
                        run.frames - 1,
                        tick.events.len(),
                        core.tracked(),
                        tick.untracked
                    )?;
                }
            }
            Err(e) => {
                read_errors += 1;
                if read_errors == 1 {
                    writeln!(run.log, "state-unreadable cycle={cycles} error={e}")?;
                }
            }
        }
        max_cycle = max_cycle.max(cpu_time().saturating_sub(cpu_before));
        if run.over_budget(start)? {
            break false;
        }
        let left = cfg.duration.saturating_sub(start.elapsed());
        if left.is_zero() {
            break run.drain(start)?;
        }
        thread::sleep(cfg.interval.min(left));
    };
    writeln!(
        run.log,
        "summary cycles={cycles} wall_ms={} cpu_ms={} max_cycle_cpu_us={} frames={} \
         tasks={} events={} wakes={} untracked={untracked} \
         frames_capped={frames_capped} read_errors={read_errors} unfrozen={}",
        start.elapsed().as_millis(),
        cpu_time().as_millis(),
        max_cycle.as_micros(),
        run.frames,
        core.tracked(),
        run.event_count,
        run.wake_count,
        run.dirty.len()
    )?;
    Ok(within_budget)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fmd-shadow-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("home/state")).unwrap();
        fs::create_dir_all(dir.join("home/config")).unwrap();
        fs::write(dir.join("home/config/supervision"), "shadow\n").unwrap();
        fs::canonicalize(dir).unwrap()
    }

    fn config(dir: &Path, out: &str) -> Config {
        Config {
            home: dir.join("home"),
            state: dir.join("home/state"),
            out: dir.join(out),
            duration: Duration::from_millis(30),
            interval: Duration::from_millis(10),
            cpu_pct: 100,
            max_frames: 10,
            limits: Limits {
                max_tasks: 8,
                max_read: 4096,
                max_status: 64,
                max_meta: 64,
            },
        }
    }

    #[test]
    fn writes_frames_only_under_out() {
        let dir = scratch("frames");
        let st = dir.join("home/state");
        fs::write(st.join("a.status"), "blocked [key=k]: x\n").unwrap();
        fs::write(st.join("a.meta"), "spawn_gen=7\n").unwrap();
        fs::write(st.join("big.status"), "x".repeat(65)).unwrap();
        symlink("a.status", st.join("link.status")).unwrap();
        let before = fs::read_dir(&st).unwrap().count();
        assert!(run(&config(&dir, "out")).unwrap());
        assert_eq!(fs::read_dir(&st).unwrap().count(), before);
        let frame = dir.join("out/frames/000000");
        let tsv = fs::read_to_string(frame.join("fmd.tsv")).unwrap();
        assert!(tsv.contains("a\tgeneration\t7\n"), "{tsv}");
        assert!(tsv.contains("a\topen.k\tblocked x\n"), "{tsv}");
        assert!(tsv.contains("big\tread\ttoo-large\n"), "{tsv}");
        assert!(
            tsv.contains("link\trecords\tmeta=none,status=link\n"),
            "{tsv}"
        );
        assert!(tsv.contains("link\tlast_verb\tblocked\n"), "{tsv}");
        assert!(!frame.join("state/big.status").exists());
        assert!(!dir.join("out/frames/000001").exists());
        let again = run(&config(&dir, "out")).unwrap_err();
        assert!(again.contains("already holds"), "{again}");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn summary_counts_what_the_run_did_not_cover() {
        let dir = scratch("coverage");
        for id in ["a", "b", "c"] {
            fs::write(dir.join(format!("home/state/{id}.status")), "done: x\n").unwrap();
        }
        let summary = |out: &str| {
            let log = fs::read_to_string(dir.join(out).join("shadow.log")).unwrap();
            log.lines().last().unwrap().to_string()
        };
        assert!(run(&config(&dir, "full")).unwrap());
        let line = summary("full");
        assert!(
            line.ends_with(" untracked=0 frames_capped=0 read_errors=0 unfrozen=0"),
            "{line}"
        );
        let mut cfg = config(&dir, "part");
        cfg.limits.max_tasks = 1;
        cfg.max_frames = 0;
        assert!(run(&cfg).unwrap());
        let line = summary("part");
        assert!(
            line.ends_with(" untracked=2 frames_capped=1 read_errors=0 unfrozen=0"),
            "{line}"
        );
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn drain_freezes_leftovers_up_to_the_frame_cap() {
        let dir = scratch("drain");
        for id in ["a", "b", "c"] {
            fs::write(dir.join(format!("home/state/{id}.status")), "done: x\n").unwrap();
        }
        let mut cfg = config(&dir, "out");
        cfg.limits.max_read = 1;
        cfg.max_frames = 3;
        let mut run = Run::new(&cfg, dir.join("out")).unwrap();
        run.frames = 1;
        run.dirty = ["a", "b", "c"].map(String::from).into();
        run.drain(Instant::now()).unwrap();
        assert_eq!(run.dirty, BTreeSet::from(["c".to_string()]));
        for (frame, id) in [("000001", "a"), ("000002", "b")] {
            let tsv = fs::read_to_string(dir.join("out/frames").join(frame).join("fmd.tsv"));
            assert!(tsv.unwrap().contains(&format!("{id}\tlast_verb\tdone\n")));
        }
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn refuses_overlap_and_homes_not_opted_in() {
        let dir = scratch("refuse");
        for out in ["home", "home/out", "home/state/deep/out", "."] {
            let err = run(&config(&dir, out)).unwrap_err();
            assert!(err.contains("overlaps"), "{out}: {err}");
        }
        assert!(!dir.join("home/state/deep").exists());
        let err = run(&config(&dir, "home/../out")).unwrap_err();
        assert!(err.contains("must not contain"), "{err}");
        fs::write(dir.join("home/config/supervision"), "fmd\n").unwrap();
        let err = run(&config(&dir, "out")).unwrap_err();
        assert!(err.contains("not opted in"), "{err}");
        assert!(!dir.join("out").exists());
        fs::remove_dir_all(&dir).unwrap();
    }
}
