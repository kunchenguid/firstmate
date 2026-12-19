//! Event core: turns state-file changes into an ordered event stream
//! without forking, by polling `lstat` results.
//!
//! It only reads. A later slice may add inotify or kqueue as a hint that
//! triggers the same scan earlier; the scan stays the correctness backstop.
//!
//! Rules:
//! - The first scan is the baseline: every cursor starts at the current end
//!   and no event is emitted. A task first seen later is new, so every line
//!   it holds is an event.
//! - A task that was present but left out by `max_tasks` is not new when it
//!   gets a slot: its cursor starts at the current end.
//! - Growth of the same file reads only the new bytes, bounded per scan, and
//!   emits one `line` event per completed line.
//! - A file whose consumed bytes are unchanged after a replacement continues
//!   from its offset. Any other replacement or truncation emits one `reset`
//!   and starts again at the new end, so a rewrite never replays its lines.
//! - A symlinked or otherwise irregular status file is never tailed. It gets
//!   one `skipped` event and no wake.
//! - A `line` wakes exactly when bash's event scan counts it as an event.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use crate::state::{line_text, read_meta};
use crate::status::{is_captain_relevant, is_event};

const FNV_BASIS: u64 = 0xcbf2_9ce4_8422_2325;
const FNV_PRIME: u64 = 0x0000_0100_0000_01b3;
/// Bytes kept before the offset to recognize an in-place rewrite cheaply.
const TAIL_BYTES: usize = 64;

fn fnv(mut hash: u64, bytes: &[u8]) -> u64 {
    for b in bytes {
        hash = (hash ^ u64::from(*b)).wrapping_mul(FNV_PRIME);
    }
    hash
}

#[derive(Debug, Clone)]
pub struct Limits {
    /// Tasks tracked at once. Later ones are counted, not tracked.
    pub max_tasks: usize,
    /// New status bytes read per task and scan.
    pub max_read: u64,
    /// Largest status file whose history is verified after a replacement.
    pub max_status: u64,
    /// Largest meta file read.
    pub max_meta: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FileType {
    Regular,
    Link,
    Other,
}

/// What `lstat` says about a file; for a symlink, its target's identity, so
/// a change behind the link is still a change.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Sig {
    kind: FileType,
    dev: u64,
    ino: u64,
    len: u64,
    mtime: i64,
    mtime_nsec: i64,
}

fn sig_of(path: &Path) -> Option<Sig> {
    let own = fs::symlink_metadata(path).ok()?;
    let link = own.file_type().is_symlink();
    let meta = if link {
        fs::metadata(path).unwrap_or(own)
    } else {
        own
    };
    let kind = if link {
        FileType::Link
    } else if meta.is_file() {
        FileType::Regular
    } else {
        FileType::Other
    };
    Some(Sig {
        kind,
        dev: meta.dev(),
        ino: meta.ino(),
        len: meta.len(),
        mtime: meta.mtime(),
        mtime_nsec: meta.mtime_nsec(),
    })
}

/// Read position in one status file.
#[derive(Debug)]
struct Cursor {
    dev: u64,
    ino: u64,
    /// Bytes consumed, including the pending partial line.
    offset: u64,
    /// Hash of the consumed bytes; `None` when the file was too large to
    /// hash at baseline, so a replacement can never be verified.
    hash: Option<u64>,
    tail: Vec<u8>,
    partial: Vec<u8>,
}

impl Cursor {
    fn start(sig: &Sig) -> Cursor {
        Cursor {
            dev: sig.dev,
            ino: sig.ino,
            offset: 0,
            hash: Some(FNV_BASIS),
            tail: Vec::new(),
            partial: Vec::new(),
        }
    }

    /// Take bytes that follow the offset; returns the lines they complete.
    fn take(&mut self, bytes: &[u8]) -> Vec<String> {
        self.offset += bytes.len() as u64;
        self.hash = self.hash.map(|h| fnv(h, bytes));
        self.tail.extend_from_slice(bytes);
        let extra = self.tail.len().saturating_sub(TAIL_BYTES);
        self.tail.drain(..extra);
        let mut lines = Vec::new();
        for piece in bytes.split_inclusive(|b| *b == b'\n') {
            self.partial.extend_from_slice(piece);
            if self.partial.last() == Some(&b'\n') {
                self.partial.pop();
                lines.push(line_text(&self.partial));
                self.partial.clear();
            }
        }
        lines
    }
}

#[derive(Debug, Default)]
struct Task {
    /// Its status log predates tracking and no read has settled it yet, so
    /// the cursor starts at the current end.
    history: bool,
    status_sig: Option<Sig>,
    cursor: Option<Cursor>,
    /// The last read failed with a permission or I/O error, so the file is
    /// retried even when its signature does not change.
    unreadable: bool,
    meta_sig: Option<Sig>,
    generation: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Event {
    pub id: String,
    /// `line`, `reset`, `skipped`, `generation`, `meta`, or `gone`.
    pub kind: &'static str,
    pub wake: bool,
    /// Bash's captain relevance for a `line`; `None` for every other kind.
    pub relevant: Option<bool>,
    pub text: String,
}

impl Event {
    fn note(id: &str, kind: &'static str, text: &str) -> Event {
        Event {
            id: id.to_string(),
            kind,
            wake: kind == "reset",
            relevant: None,
            text: text.to_string(),
        }
    }

    fn line(id: &str, text: String) -> Event {
        Event {
            id: id.to_string(),
            kind: "line",
            wake: is_event(&text),
            relevant: Some(is_captain_relevant(&text)),
            text,
        }
    }
}

/// One scan's result.
#[derive(Debug, Default)]
pub struct Tick {
    pub events: Vec<Event>,
    /// Tasks whose meta or status differs from the previous scan.
    pub changed: Vec<String>,
    /// Tasks left out because of `max_tasks`.
    pub untracked: usize,
}

#[derive(Debug)]
pub struct Core {
    state_dir: PathBuf,
    limits: Limits,
    tasks: BTreeMap<String, Task>,
    /// Tasks the previous scan left out because of `max_tasks`.
    untracked: BTreeSet<String>,
    primed: bool,
}

/// Result of one attempt to advance a cursor.
enum Advance {
    Done,
    /// The file changed between `lstat` and `open`; look again next scan.
    Retry,
    Failed,
}

fn open_same(path: &Path, sig: &Sig) -> io::Result<Option<fs::File>> {
    let file = fs::File::open(path)?;
    let meta = file.metadata()?;
    Ok((meta.dev() == sig.dev && meta.ino() == sig.ino).then_some(file))
}

fn read_span(file: &mut fs::File, start: u64, len: u64) -> io::Result<Vec<u8>> {
    file.seek(SeekFrom::Start(start))?;
    let mut bytes = Vec::new();
    file.by_ref().take(len).read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// A cursor at the file's current end.
fn cursor_at_end(file: &mut fs::File, sig: &Sig, limits: &Limits) -> io::Result<Cursor> {
    let mut cursor = Cursor::start(sig);
    if sig.len <= limits.max_status {
        let bytes = read_span(file, 0, sig.len)?;
        cursor.take(&bytes);
    } else {
        let window = sig.len.min(64 * 1024);
        let bytes = read_span(file, sig.len - window, window)?;
        cursor.take(&bytes);
        cursor.offset = sig.len;
        cursor.hash = None;
    }
    Ok(cursor)
}

/// Whether the file still starts with every byte this cursor consumed.
fn history_kept(
    file: &mut fs::File,
    sig: &Sig,
    cursor: &Cursor,
    limits: &Limits,
) -> io::Result<bool> {
    if sig.len < cursor.offset || cursor.offset > limits.max_status {
        return Ok(false);
    }
    let Some(hash) = cursor.hash else {
        return Ok(false);
    };
    let bytes = read_span(file, 0, cursor.offset)?;
    Ok(bytes.len() as u64 == cursor.offset && fnv(FNV_BASIS, &bytes) == hash)
}

impl Task {
    fn advance(
        &mut self,
        id: &str,
        path: &Path,
        sig: &Sig,
        limits: &Limits,
        events: &mut Vec<Event>,
    ) -> io::Result<Advance> {
        let Some(mut file) = open_same(path, sig)? else {
            return Ok(Advance::Retry);
        };
        let mut cursor = match self.cursor.take() {
            Some(cursor) => cursor,
            None if self.history => {
                self.cursor = Some(cursor_at_end(&mut file, sig, limits)?);
                return Ok(Advance::Done);
            }
            None if self.status_sig.is_some() => {
                // It was a symlink, irregular, or unreadable until now.
                self.cursor = Some(cursor_at_end(&mut file, sig, limits)?);
                events.push(Event::note(id, "reset", "now readable"));
                return Ok(Advance::Done);
            }
            None => Cursor::start(sig),
        };

        let same_file = cursor.dev == sig.dev && cursor.ino == sig.ino;
        let mut intact = false;
        if same_file && sig.len >= cursor.offset {
            let tail_len = cursor.tail.len() as u64;
            let tail = read_span(&mut file, cursor.offset - tail_len, tail_len)?;
            // A same-length change is verified in full when it can be.
            let verifiable = cursor.hash.is_some() && cursor.offset <= limits.max_status;
            intact = tail == cursor.tail && (sig.len > cursor.offset || !verifiable);
        }
        if !intact && !history_kept(&mut file, sig, &cursor, limits)? {
            self.cursor = Some(cursor_at_end(&mut file, sig, limits)?);
            events.push(Event::note(id, "reset", "history replaced"));
            return Ok(Advance::Done);
        }
        cursor.dev = sig.dev;
        cursor.ino = sig.ino;

        // Never past the length `lstat` reported, so the next scan compares
        // like with like.
        let span = (sig.len - cursor.offset).min(limits.max_read);
        let bytes = read_span(&mut file, cursor.offset, span)?;
        for text in cursor.take(&bytes) {
            events.push(Event::line(id, text));
        }
        if cursor.partial.len() as u64 > limits.max_status {
            self.cursor = Some(cursor_at_end(&mut file, sig, limits)?);
            events.push(Event::note(id, "reset", "line too long"));
            return Ok(Advance::Done);
        }
        self.cursor = Some(cursor);
        Ok(Advance::Done)
    }

    /// Returns whether the status file differs from the previous scan.
    fn scan_status(
        &mut self,
        id: &str,
        path: &Path,
        seen: Option<Sig>,
        limits: &Limits,
        events: &mut Vec<Event>,
    ) -> bool {
        let Some(sig) = seen else {
            let had = self.status_sig.take().is_some();
            self.cursor = None;
            self.unreadable = false;
            self.history = false;
            return had;
        };
        let changed = self.status_sig != Some(sig);
        if sig.kind != FileType::Regular {
            let was = self.status_sig.map(|s| s.kind);
            if was != Some(sig.kind) && !self.history {
                events.push(Event::note(id, "skipped", "not a regular file"));
            }
            self.cursor = None;
            self.unreadable = false;
            self.history = false;
            self.status_sig = Some(sig);
            return changed;
        }
        let behind = self.cursor.as_ref().is_some_and(|c| c.offset < sig.len);
        if !changed && !behind && !self.unreadable {
            return false;
        }
        // An unreadable file seen at baseline has no cursor yet, so its first
        // successful read takes the `reset` path, never a replay.
        let outcome = self
            .advance(id, path, &sig, limits, events)
            .unwrap_or_else(|e| match e.kind() {
                io::ErrorKind::NotFound => Advance::Retry,
                _ => Advance::Failed,
            });
        match outcome {
            Advance::Done => {
                self.unreadable = false;
                self.history = false;
                self.status_sig = Some(sig);
            }
            Advance::Retry => {}
            Advance::Failed => {
                if !self.unreadable && !self.history {
                    events.push(Event::note(id, "skipped", "unreadable"));
                }
                self.unreadable = true;
                self.history = false;
                self.status_sig = Some(sig);
            }
        }
        changed
    }

    fn scan_meta(
        &mut self,
        id: &str,
        path: &Path,
        seen: Option<Sig>,
        baseline: bool,
        limits: &Limits,
        events: &mut Vec<Event>,
    ) -> bool {
        if self.meta_sig == seen {
            return false;
        }
        self.meta_sig = seen;
        let generation = match seen {
            Some(sig) if sig.len <= limits.max_meta => {
                read_meta(path).remove("spawn_gen").unwrap_or_default()
            }
            _ => String::new(),
        };
        if !baseline {
            if generation != self.generation {
                events.push(Event::note(id, "generation", &generation));
            } else {
                events.push(Event::note(id, "meta", ""));
            }
        }
        self.generation = generation;
        true
    }
}

impl Core {
    pub fn new(state_dir: &Path, limits: Limits) -> Core {
        Core {
            state_dir: state_dir.to_path_buf(),
            limits,
            tasks: BTreeMap::new(),
            untracked: BTreeSet::new(),
            primed: false,
        }
    }

    pub fn tracked(&self) -> usize {
        self.tasks.len()
    }

    /// One pass over the state directory. An unreadable directory is an
    /// error, never a fleet of `gone` events.
    pub fn scan(&mut self) -> io::Result<Tick> {
        let mut seen: BTreeSet<String> = BTreeSet::new();
        for entry in fs::read_dir(&self.state_dir)? {
            let Ok(name) = entry?.file_name().into_string() else {
                continue;
            };
            let id = name
                .strip_suffix(".status")
                .or_else(|| name.strip_suffix(".meta"));
            if let Some(id) = id {
                if !id.is_empty() && !id.starts_with('.') {
                    seen.insert(id.to_string());
                }
            }
        }

        let mut tick = Tick::default();
        let baseline = !self.primed;
        self.primed = true;

        let gone: Vec<String> = self
            .tasks
            .keys()
            .filter(|id| !seen.contains(*id))
            .cloned()
            .collect();
        for id in gone {
            self.tasks.remove(&id);
            tick.events.push(Event::note(&id, "gone", ""));
        }
        let mut untracked = BTreeSet::new();
        for id in &seen {
            if !self.tasks.contains_key(id) {
                if self.tasks.len() >= self.limits.max_tasks {
                    untracked.insert(id.clone());
                    continue;
                }
                let task = Task {
                    history: baseline || self.untracked.contains(id),
                    ..Task::default()
                };
                self.tasks.insert(id.clone(), task);
            }
        }
        tick.untracked = untracked.len();
        self.untracked = untracked;

        for (id, task) in &mut self.tasks {
            let status_path = self.state_dir.join(format!("{id}.status"));
            let meta_path = self.state_dir.join(format!("{id}.meta"));
            let meta_changed = task.scan_meta(
                id,
                &meta_path,
                sig_of(&meta_path),
                baseline,
                &self.limits,
                &mut tick.events,
            );
            let status_changed = task.scan_status(
                id,
                &status_path,
                sig_of(&status_path),
                &self.limits,
                &mut tick.events,
            );
            if meta_changed || status_changed {
                tick.changed.push(id.clone());
            }
        }
        Ok(tick)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    struct Home {
        dir: PathBuf,
        core: Core,
    }

    impl Home {
        fn new(name: &str, limits: Limits) -> Home {
            let dir = std::env::temp_dir().join(format!("fmd-events-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            let core = Core::new(&dir, limits);
            Home { dir, core }
        }

        fn append(&self, name: &str, text: &str) {
            fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(self.dir.join(name))
                .unwrap()
                .write_all(text.as_bytes())
                .unwrap();
        }

        /// Replace a file the way an atomic writer does.
        fn swap(&self, name: &str, text: &str) {
            let tmp = self.dir.join(".swap");
            fs::write(&tmp, text).unwrap();
            fs::rename(&tmp, self.dir.join(name)).unwrap();
        }

        /// `kind:text` per event, with `!` after the kind for a wake.
        fn scan(&mut self) -> Vec<String> {
            let tick = self.core.scan().unwrap();
            tick.events
                .iter()
                .map(|e| format!("{}{}:{}", e.kind, if e.wake { "!" } else { "" }, e.text))
                .collect()
        }
    }

    impl Drop for Home {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    fn limits() -> Limits {
        Limits {
            max_tasks: 16,
            max_read: 4096,
            max_status: 4096,
            max_meta: 4096,
        }
    }

    const NONE: [&str; 0] = [];

    #[test]
    fn baseline_is_silent_and_growth_emits_completed_lines() {
        let mut h = Home::new("growth", limits());
        h.append("a.status", "working: old\nblocked: par");
        assert_eq!(h.scan(), NONE);
        h.append("a.status", "tial\nprose\n\ndone: x");
        assert_eq!(h.scan(), ["line!:blocked: partial", "line:prose", "line:"]);
        h.append("a.status", "\n");
        assert_eq!(h.scan(), ["line!:done: x"]);
        assert_eq!(h.scan(), NONE);
    }

    #[test]
    fn new_task_after_baseline_emits_every_line() {
        let mut h = Home::new("new", limits());
        assert_eq!(h.scan(), NONE);
        h.append("a.status", "working: a\nparked: b\n");
        assert_eq!(h.scan(), ["line!:working: a", "line!:parked: b"]);
    }

    #[test]
    fn history_keeping_rewrite_has_no_duplicates() {
        let mut h = Home::new("keep", limits());
        h.append("a.status", "working: a\n");
        h.scan();
        h.swap("a.status", "working: a\ndone: b\n");
        assert_eq!(h.scan(), ["line!:done: b"]);
        h.swap("a.status", "working: a\ndone: b\n");
        assert_eq!(h.scan(), NONE);
    }

    #[test]
    fn other_replacements_reset_once_without_replay() {
        let mut h = Home::new("reset", limits());
        h.append("a.status", "working: aaaa\n");
        h.scan();
        h.swap("a.status", "blocked: other history\ndone: z\n");
        assert_eq!(h.scan(), ["reset!:history replaced"]);
        assert_eq!(h.scan(), NONE);
        // In-place truncation, then an in-place rewrite that ends longer.
        fs::write(h.dir.join("a.status"), "note: n\n").unwrap();
        assert_eq!(h.scan(), ["reset!:history replaced"]);
        fs::write(h.dir.join("a.status"), "note: something longer\n").unwrap();
        assert_eq!(h.scan(), ["reset!:history replaced"]);
        h.append("a.status", "done: end\n");
        assert_eq!(h.scan(), ["line!:done: end"]);
    }

    #[test]
    fn bounded_read_catches_up_over_scans() {
        let mut h = Home::new(
            "bounded",
            Limits {
                max_read: 12,
                ..limits()
            },
        );
        h.append("a.status", "note: 0\n");
        h.scan();
        h.append("a.status", "note: 1\nnote: 2\nnote: 3\n");
        assert_eq!(h.scan(), ["line!:note: 1"]);
        assert_eq!(h.scan(), ["line!:note: 2", "line!:note: 3"]);
        assert_eq!(h.scan(), NONE);
    }

    #[test]
    fn symlink_is_skipped_once_and_never_wakes() {
        let mut h = Home::new("link", limits());
        assert_eq!(h.scan(), NONE);
        h.append("target", "blocked: x\n");
        std::os::unix::fs::symlink("target", h.dir.join("a.status")).unwrap();
        assert_eq!(h.scan(), ["skipped:not a regular file"]);
        h.append("target", "done: y\n");
        assert_eq!(h.scan(), NONE);
    }

    #[test]
    fn meta_generation_and_gone_never_wake() {
        let mut h = Home::new("meta", limits());
        h.append("a.meta", "kind=ship\nspawn_gen=1\n");
        assert_eq!(h.scan(), NONE);
        h.swap("a.meta", "kind=ship\nspawn_gen=2\n");
        assert_eq!(h.scan(), ["generation:2"]);
        h.swap("a.meta", "kind=scout\nspawn_gen=2\n");
        assert_eq!(h.scan(), ["meta:"]);
        fs::remove_file(h.dir.join("a.meta")).unwrap();
        assert_eq!(h.scan(), ["gone:"]);
    }

    #[test]
    fn task_cap_counts_the_rest() {
        let mut h = Home::new(
            "cap",
            Limits {
                max_tasks: 1,
                ..limits()
            },
        );
        h.append("a.status", "note: 1\n");
        h.append("b.status", "note: 1\n");
        let tick = h.core.scan().unwrap();
        assert_eq!((tick.untracked, h.core.tracked()), (1, 1));
        assert_eq!(tick.changed, ["a"]);
    }

    #[test]
    fn untracked_task_starts_at_the_end_when_a_slot_frees_up() {
        let mut h = Home::new(
            "adopt",
            Limits {
                max_tasks: 1,
                ..limits()
            },
        );
        h.append("a.status", "note: 1\n");
        h.append("b.status", "blocked: at baseline\n");
        assert_eq!(h.scan(), NONE);
        h.append("b.status", "blocked: while untracked\n");
        h.append("c.status", "blocked: first seen while full\n");
        assert_eq!(h.scan(), NONE);
        fs::remove_file(h.dir.join("a.status")).unwrap();
        assert_eq!(h.scan(), ["gone:"]);
        h.append("b.status", "done: b\n");
        assert_eq!(h.scan(), ["line!:done: b"]);
        fs::remove_file(h.dir.join("b.status")).unwrap();
        assert_eq!(h.scan(), ["gone:"]);
        h.append("c.status", "done: c\n");
        assert_eq!(h.scan(), ["line!:done: c"]);
    }

    #[test]
    fn untracked_task_that_left_is_new_when_it_returns() {
        let mut h = Home::new(
            "return",
            Limits {
                max_tasks: 1,
                ..limits()
            },
        );
        h.append("a.status", "note: 1\n");
        h.append("b.status", "blocked: old\n");
        assert_eq!(h.scan(), NONE);
        fs::remove_file(h.dir.join("b.status")).unwrap();
        assert_eq!(h.scan(), NONE);
        fs::remove_file(h.dir.join("a.status")).unwrap();
        h.append("b.status", "blocked: new\n");
        assert_eq!(h.scan(), ["gone:", "line!:blocked: new"]);
    }

    #[test]
    fn baseline_read_that_lost_a_race_does_not_replay() {
        let h = Home::new("race", limits());
        h.append("a.status", "blocked: old\n");
        let path = h.dir.join("a.status");
        let stale = sig_of(&path);
        h.swap("a.status", "blocked: old\nblocked: swapped in\n");
        let mut task = Task {
            history: true,
            ..Task::default()
        };
        let mut events = Vec::new();
        assert!(task.scan_status("a", &path, stale, &limits(), &mut events));
        assert!(task.cursor.is_none());
        assert!(task.scan_status("a", &path, sig_of(&path), &limits(), &mut events));
        assert!(events.is_empty());
        h.append("a.status", "done: x\n");
        task.scan_status("a", &path, sig_of(&path), &limits(), &mut events);
        assert_eq!(events, [Event::line("a", "done: x".to_string())]);
    }

    #[test]
    fn oversized_baseline_still_tails_but_cannot_verify_a_rewrite() {
        let mut h = Home::new(
            "big",
            Limits {
                max_status: 8,
                ..limits()
            },
        );
        h.append("a.status", "working: long enough\n");
        assert_eq!(h.scan(), NONE);
        h.append("a.status", "done: b\n");
        assert_eq!(h.scan(), ["line!:done: b"]);
        h.swap("a.status", "working: long enough\ndone: b\n");
        assert_eq!(h.scan(), ["reset!:history replaced"]);
    }
}
