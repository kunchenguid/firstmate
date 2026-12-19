//! fmd - opt-in Firstmate supervision sidecar (Rust, std only).
//!
//! State readers, comparable answers, an event core, and a watch-only
//! shadow, with parity tests against bin/fm-classify-lib.sh.
//! Bash remains the default and the fallback (`supervision=legacy`), and no
//! command writes to a home it reads; see fmd/README.md.

mod answers;
mod events;
mod shadow;
mod soak;
mod state;
mod status;

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

fn usage() -> &'static str {
    "fmd - opt-in Firstmate supervision sidecar\n\
     \n\
     Usage:\n\
     \x20 fmd mode --home <FM_HOME>\n\
     \x20 fmd open-decisions <state/<id>.status> [ship|scout|secondmate|unknown]\n\
     \x20 fmd last-event <state/<id>.status>\n\
     \x20 fmd meta <state/<id>.meta>\n\
     \x20 fmd snapshot --home <FM_HOME> [--state <dir>]\n\
     \x20 fmd check --home <FM_HOME> [--state <dir>]\n\
     \x20 fmd beat --home <FM_HOME> [--state <dir>]\n\
     \x20 fmd answers --home <FM_HOME> [--state <dir>]\n\
     \x20 fmd shadow --home <FM_HOME> [--state <dir>] --out <dir>\n\
     \x20     [--duration <s>] [--interval <s>] [--cpu-pct <n>] [--max-frames <n>]\n\
     \x20 fmd soak --scenario <file> --out <dir> [--interval-ms <n>]\n\
     \n\
     shadow only watches a home whose config/supervision says shadow, writes\n\
     only under --out, and exits 3 when it breaks its CPU budget. Start it with\n\
     bin/fm-fmd-shadow.sh run, which adds nice and the memory limit.\n\
     soak works on a throwaway home it creates under --out.\n\
     \n\
     Home resolves from --home, then $FM_HOME, then the current directory.\n\
     State resolves from --state, then $FM_STATE_OVERRIDE, then <home>/state.\n\
     Config resolves from $FM_CONFIG_OVERRIDE, then <home>/config.\n"
}

struct Args {
    rest: Vec<String>,
    home: PathBuf,
    state: PathBuf,
}

fn parse_args(argv: &[String]) -> Result<Args, String> {
    let mut home: Option<PathBuf> = None;
    let mut state: Option<PathBuf> = None;
    let mut rest: Vec<String> = Vec::new();
    let mut i = 0;
    while i < argv.len() {
        match argv[i].as_str() {
            "--home" => {
                i += 1;
                home = Some(PathBuf::from(argv.get(i).ok_or("--home needs a value")?));
            }
            "--state" => {
                i += 1;
                state = Some(PathBuf::from(argv.get(i).ok_or("--state needs a value")?));
            }
            other => rest.push(other.to_string()),
        }
        i += 1;
    }
    let home = home
        .or_else(|| std::env::var_os("FM_HOME").map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from("."));
    let state = state
        .or_else(|| std::env::var_os("FM_STATE_OVERRIDE").map(PathBuf::from))
        .unwrap_or_else(|| home.join("state"));
    Ok(Args { rest, home, state })
}

/// Options of one command as `--name value` pairs, all of them known.
struct Opts<'a> {
    pairs: Vec<(&'a str, &'a str)>,
}

impl<'a> Opts<'a> {
    fn parse(rest: &'a [String], known: &[&str]) -> Result<Opts<'a>, String> {
        let mut pairs = Vec::new();
        for pair in rest.chunks(2) {
            let name = pair[0].as_str();
            if !known.contains(&name) {
                return Err(format!("unknown argument {name}"));
            }
            let value = pair.get(1).ok_or(format!("{name} needs a value"))?;
            pairs.push((name, value.as_str()));
        }
        Ok(Opts { pairs })
    }

    fn get(&self, name: &str) -> Option<&'a str> {
        self.pairs
            .iter()
            .rev()
            .find(|(n, _)| *n == name)
            .map(|(_, v)| *v)
    }

    fn path(&self, name: &str) -> Result<PathBuf, String> {
        match self.get(name) {
            Some(v) if !v.is_empty() => Ok(PathBuf::from(v)),
            _ => Err(format!("{name} is required")),
        }
    }

    fn number(&self, name: &str, default: u64, max: u64) -> Result<u64, String> {
        let Some(text) = self.get(name) else {
            return Ok(default);
        };
        match text.parse() {
            Ok(n) if (1..=max).contains(&n) => Ok(n),
            _ => Err(format!("{name} must be a whole number from 1 to {max}")),
        }
    }
}

fn cmd_shadow(args: &Args) -> Result<ExitCode, String> {
    let opts = Opts::parse(
        &args.rest,
        &[
            "--out",
            "--duration",
            "--interval",
            "--cpu-pct",
            "--max-frames",
        ],
    )?;
    let mib = 1024 * 1024;
    let cfg = shadow::Config {
        home: args.home.clone(),
        state: args.state.clone(),
        out: opts.path("--out")?,
        duration: Duration::from_secs(opts.number("--duration", 3600, 86_400)?),
        interval: Duration::from_secs(opts.number("--interval", 5, 3600)?),
        cpu_pct: opts.number("--cpu-pct", 1, 100)?,
        max_frames: opts.number("--max-frames", 5000, 100_000)?,
        limits: events::Limits {
            max_tasks: 256,
            max_read: mib / 4,
            max_status: mib,
            max_meta: mib / 16,
        },
    };
    Ok(if shadow::run(&cfg)? {
        ExitCode::SUCCESS
    } else {
        ExitCode::from(3)
    })
}

fn cmd_soak(args: &Args) -> Result<ExitCode, String> {
    let opts = Opts::parse(&args.rest, &["--scenario", "--out", "--interval-ms"])?;
    let interval = Duration::from_millis(opts.number("--interval-ms", 200, 60_000)?);
    let steps = soak::run(&opts.path("--scenario")?, &opts.path("--out")?, interval)?;
    println!("fmd-soak: steps={steps}");
    Ok(ExitCode::SUCCESS)
}

/// The event and relevance rules depend on `FM_CAPTAIN_RE`.
fn refuse_custom_captain_re(command: &str) -> Result<(), String> {
    if status::captain_re_is_custom() {
        return Err(format!(
            "{command} cannot evaluate a custom FM_CAPTAIN_RE; unset it or stay on bash"
        ));
    }
    Ok(())
}

fn report(result: Result<ExitCode, String>) -> ExitCode {
    result.unwrap_or_else(|e| {
        eprintln!("fmd: {e}");
        ExitCode::FAILURE
    })
}

fn print_snapshot(state_dir: &Path) {
    for row in state::snapshot(state_dir) {
        let last_at = status::at_epoch(&row.last_event)
            .map(|e| e.to_string())
            .unwrap_or_else(|| "-".to_string());
        let branch = row.meta.get("branch").map(String::as_str).unwrap_or("-");
        println!(
            "{}\tkind={}\tlast_verb={}\tlast_at={}\tbranch={}\topen={}",
            row.id,
            row.kind,
            if row.last_verb.is_empty() {
                "-"
            } else {
                &row.last_verb
            },
            last_at,
            branch,
            row.open.len()
        );
        for d in &row.open {
            println!("{}\topen\t{}\t{}\t{}", row.id, d.key, d.verb, d.note);
        }
    }
}

fn cmd_check(args: &Args) -> ExitCode {
    let mode = state::supervision_mode(&args.home);
    let rows = state::snapshot(&args.state);
    let open: usize = rows.iter().map(|r| r.open.len()).sum();
    let beat = match state::beat_age_seconds(&args.state) {
        Some(s) => s.to_string(),
        None => "unknown".to_string(),
    };
    println!(
        "fmd-check: mode={mode} tasks={} open_decisions={open} beat_age_seconds={beat}",
        rows.len()
    );
    if !args.state.is_dir() {
        eprintln!("fmd-check: state dir missing: {}", args.state.display());
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

fn main() -> ExitCode {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    if argv.is_empty() || matches!(argv[0].as_str(), "--help" | "-h" | "help") {
        print!("{}", usage());
        return ExitCode::SUCCESS;
    }
    let command = argv[0].clone();
    let args = match parse_args(&argv[1..]) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("fmd: {e}\n{}", usage());
            return ExitCode::FAILURE;
        }
    };
    if matches!(
        command.as_str(),
        "last-event" | "snapshot" | "answers" | "shadow" | "soak"
    ) {
        if let Err(e) = refuse_custom_captain_re(&command) {
            return report(Err(e));
        }
    }
    match command.as_str() {
        "answers" => {
            if !args.state.is_dir() {
                return report(Err(format!("no state dir {}", args.state.display())));
            }
            print!("{}", answers::render(&args.state, &BTreeSet::new()));
            ExitCode::SUCCESS
        }
        "shadow" => report(cmd_shadow(&args)),
        "soak" => report(cmd_soak(&args)),
        "mode" => {
            println!("{}", state::supervision_mode(&args.home));
            ExitCode::SUCCESS
        }
        "open-decisions" => {
            let Some(file) = args.rest.first() else {
                eprintln!("fmd: open-decisions needs a status file");
                return ExitCode::FAILURE;
            };
            let path = Path::new(file);
            let kind = match args.rest.get(1).map(String::as_str) {
                Some("ship" | "scout" | "secondmate") => args.rest[1].clone(),
                Some(k) if !k.is_empty() => "unknown".to_string(),
                _ => state::kind_for(path),
            };
            for d in status::open_decisions(&state::read_status_lines(path), &kind) {
                println!("{}\t{}\t{}", d.key, d.verb, d.note);
            }
            ExitCode::SUCCESS
        }
        "last-event" => {
            let Some(file) = args.rest.first() else {
                eprintln!("fmd: last-event needs a status file");
                return ExitCode::FAILURE;
            };
            let lines = state::read_lines(Path::new(file));
            if let Some(line) = status::last_event(&lines) {
                println!("{line}");
            }
            ExitCode::SUCCESS
        }
        "meta" => {
            let Some(file) = args.rest.first() else {
                eprintln!("fmd: meta needs a meta file");
                return ExitCode::FAILURE;
            };
            for (k, v) in state::read_meta(Path::new(file)) {
                println!("{k}\t{v}");
            }
            ExitCode::SUCCESS
        }
        "snapshot" => {
            print_snapshot(&args.state);
            ExitCode::SUCCESS
        }
        "check" => cmd_check(&args),
        "beat" => {
            match state::beat_age_seconds(&args.state) {
                Some(s) => println!("beat_age_seconds={s}"),
                None => println!("beat_age_seconds=unknown"),
            }
            ExitCode::SUCCESS
        }
        other => {
            eprintln!("fmd: unknown command {other}\n{}", usage());
            ExitCode::FAILURE
        }
    }
}
