//! fmd's side of the bash-vs-fmd comparison.
//!
//! Prints one canonical `<id>\t<field>\t<value>` record per answer, so the
//! comparison is a plain field-by-field diff against
//! `bin/fm-fmd-shadow.sh answers`, which owns the field list, the
//! classification of each field, and the bash authority behind it.

use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

use crate::state::{kind_for, read_lines, read_meta, read_status_lines};
use crate::status;

pub const HEADER: &str = "#fmd-answers\tv1";

/// Escape a value so one record stays on one line.
pub fn escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '\t' => out.push_str("\\t"),
            '\r' => out.push_str("\\r"),
            '\n' => out.push_str("\\n"),
            other => out.push(other),
        }
    }
    out
}

fn yes_no(value: bool) -> &'static str {
    if value {
        "yes"
    } else {
        "no"
    }
}

/// What the directory holds under a name, without following a symlink.
fn record_kind(path: &Path) -> &'static str {
    match fs::symlink_metadata(path) {
        Err(_) => "none",
        Ok(m) if m.file_type().is_symlink() => "link",
        Ok(m) if m.is_file() => "file",
        Ok(_) => "other",
    }
}

/// Every task id in a state directory: the union of `*.meta` and `*.status`
/// names that do not start with a dot, sorted by byte.
fn task_ids(state_dir: &Path) -> BTreeSet<String> {
    let mut ids = BTreeSet::new();
    let Ok(entries) = fs::read_dir(state_dir) else {
        return ids;
    };
    for entry in entries.flatten() {
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let id = name
            .strip_suffix(".meta")
            .or_else(|| name.strip_suffix(".status"));
        if let Some(id) = id {
            if !id.is_empty() && !id.starts_with('.') {
                ids.insert(id.to_string());
            }
        }
    }
    ids
}

fn task_answers(state_dir: &Path, id: &str, out: &mut String) {
    let meta_path = state_dir.join(format!("{id}.meta"));
    let status_path = state_dir.join(format!("{id}.status"));
    let mut put = |field: &str, value: &str| {
        out.push_str(&format!("{id}\t{field}\t{}\n", escape(value)));
    };

    put(
        "records",
        &format!(
            "meta={},status={}",
            record_kind(&meta_path),
            record_kind(&status_path)
        ),
    );
    // The bash meta readers follow a symlink and test for a regular file.
    let (owner, generation) = if fs::metadata(&meta_path).is_ok_and(|m| m.is_file()) {
        let meta = read_meta(&meta_path);
        let field = |key: &str| meta.get(key).filter(|v| !v.is_empty()).cloned();
        let owner = match field("remote_host") {
            Some(host) => format!("remote:{host}"),
            None => "local".to_string(),
        };
        let generation = field("spawn_gen").unwrap_or_else(|| "-".to_string());
        (owner, generation)
    } else {
        ("unknown".to_string(), "unknown".to_string())
    };
    put("owner", &owner);
    put("generation", &generation);
    let kind = kind_for(&status_path);
    put("kind", &kind);

    // The decision fold ignores a symlinked status file; the latest-event
    // reader follows it. Both match their bash owners.
    let open = status::open_decisions(&read_status_lines(&status_path), &kind);
    let own: Vec<String> = status::own_open(&open).into_iter().map(|d| d.key).collect();
    put(
        "own_open",
        &if own.is_empty() {
            "-".to_string()
        } else {
            own.join(",")
        },
    );
    for d in &open {
        put(&format!("open.{}", d.key), &format!("{} {}", d.verb, d.note));
    }

    let last = if fs::metadata(&status_path).is_ok_and(|m| m.is_file()) {
        status::last_event(&read_lines(&status_path)).unwrap_or_default()
    } else {
        String::new()
    };
    let verb = status::verb(&last);
    put("last_verb", if verb.is_empty() { "-" } else { &verb });
    put("elig.terminal", yes_no(status::is_terminal(&last)));
    put("elig.captain", yes_no(status::is_captain_relevant(&last)));
    put(
        "elig.decision",
        yes_no(open.iter().any(|d| d.verb == "needs-decision")),
    );
    put(
        "elig.worker_wait",
        status::worker_open_wait(&last, &open)
            .as_deref()
            .unwrap_or("-"),
    );
    put(
        "last_at",
        &status::at_epoch(&last).map_or_else(|| "-".to_string(), |e| e.to_string()),
    );
}

/// Answers for every task in a state directory. A task named in `unread` was
/// over a byte cap, so fmd says only that it did not read it.
pub fn render(state_dir: &Path, unread: &BTreeSet<String>) -> String {
    let mut ids = task_ids(state_dir);
    ids.extend(unread.iter().cloned());
    let mut out = format!("{HEADER}\n");
    for id in &ids {
        if unread.contains(id) {
            out.push_str(&format!("{id}\tread\ttoo-large\n"));
        } else {
            task_answers(state_dir, id, &mut out);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escape_keeps_one_record_per_line() {
        assert_eq!(escape("a\\b\tc\rd\ne"), "a\\\\b\\tc\\rd\\ne");
    }

    #[test]
    fn unread_task_reports_only_that() {
        let dir = std::env::temp_dir().join(format!("fmd-answers-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("a.status"), "blocked [key=x] [at=5]: y\n").unwrap();
        let unread = BTreeSet::from(["big".to_string()]);
        let out = render(&dir, &unread);
        fs::remove_dir_all(&dir).unwrap();
        assert!(out.starts_with("#fmd-answers\tv1\na\trecords\tmeta=none,status=file\n"));
        assert!(out.contains("a\towner\tunknown\n"), "{out}");
        assert!(out.contains("a\topen.x\tblocked y\n"), "{out}");
        assert!(out.contains("a\telig.worker_wait\tblocked\n"), "{out}");
        assert!(out.contains("a\tlast_at\t5\n"), "{out}");
        assert!(out.ends_with("big\tread\ttoo-large\n"), "{out}");
    }
}
