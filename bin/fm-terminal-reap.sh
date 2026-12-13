#!/usr/bin/env bash
# fm-terminal-reap.sh - list this host's Orca terminals and headless browsers,
# classify each by owner, and close only the orphans.
#
# Usage:
#   fm-terminal-reap.sh [--apply] [--browsers] [--min-age <seconds>]
#     [--browser-min-age <seconds>] [--no-browsers]
#   fm-terminal-reap.sh --schedule-plist
#     Print an hourly macOS LaunchAgent (no immediate run). Save as
#     ~/Library/LaunchAgents/dev.firstmate.terminal-reap.plist, then bootstrap
#     it with launchctl bootstrap gui/$(id -u) <plist>. Install from the stable
#     checkout with FM_HOME set to the main home, never a disposable worktree.
#     The schedule applies terminals only; browsers require separate review.
#
#   (default)        dry run: print every verdict and change nothing
#   --apply          close every terminal whose verdict is reap, re-proving
#                    each one just before acting on it; browsers are only
#                    listed unless --browsers is also given
#   --browsers       with --apply, also stop every browser whose verdict is
#                    reap, after re-proving that no outside peer is connected
#                    to its Unix or listening TCP sockets (and keeping the root
#                    if the socket read fails). Because the probe inspects
#                    in-flight connections only (not CLI clients that connect
#                    per command and disconnect between commands, nor stdio or
#                    pipe clients), --apply stops browsers only when --browsers
#                    is explicitly given.
#   --min-age <s>    never reap a terminal session younger than this many
#                    seconds (default 1800), so a session that is still
#                    launching its agent is never mistaken for an idle one
#   --browser-min-age <s>
#                    never reap a browser younger than this many seconds
#                    (default 3600, one hour)
#   --no-browsers    classify terminals only
#   Live helpers whose whole title matches sup-writer-* are always kept.
#
# Output: one tab-separated line per terminal or browser root,
#   <action> <kind> <class> <id> <path> <detail>
# where action is reap or keep on a dry run, and closed, stopped, skipped, or
# failed on --apply; kind is terminal or browser; id is the Orca terminal handle
# or the browser's root pid; detail is the owning task, the terminal title, or
# the browser's command. A final `summary:` line counts each action.
#
# Exit status: 0 when the inventory was read (and, with --apply, every reap
# succeeded or was safely skipped, a truncated title recheck skipping that
# terminal as now-unreadable); 1 when an inventory read failed, including an
# unreadable home, task record, or secondmate registry, or an initial Orca
# terminal inventory that is truncated or lists fewer terminals than its
# totalCount, in which case
# nothing is closed; 2 on a usage error; 3 when --apply hit a failure.
#
# Owners. The script reads this home's state/*.meta records and, through each
# home's data/secondmates.md, every local secondmate home's records, read-only.
# A record's terminal= handle and worktree= path mark a recorded task. This
# home's own state/external-lanes/*.lane records (bin/fm-lane-register.sh)
# name lanes an external launcher started; a terminal is a registered lane
# only when its handle is a record's terminal= and Orca roots it in that
# record's repo= or worktree= path. Other homes' lane records are not read,
# so a lane is reaped only by the home whose cleanup also forgets it. Remote
# secondmate homes are not read; their terminals run on another host.
#
# Terminal verdicts, first match wins (every keep is final):
#   keep remote        the terminal runs on another execution host
#   keep protected     the unconditional term_f25f1bc6 exclusion
#   keep task          its handle is a recorded task or secondmate endpoint
#   keep task-worktree it runs in a recorded task's worktree; that task's own
#                      cleanup owns it, whether or not its work has landed
#   (registered lane)  its handle is a registered external lane's and it is
#                      rooted in that lane's repository or worktree: the
#                      unowned-task and foreign rules below do not apply, and
#                      the registration replaces the title proof. With a
#                      session it is judged by the rules from no-session
#                      through busy and unreadable, and an idle shell is
#                      reap external-lane. With no session in Orca's sweep it
#                      is reap external-lane-exited only when Orca's own
#                      record shows the pane exited (fm_backend_orca_agent_state
#                      reads missing), and keep no-session otherwise
#   keep unowned-task  it runs in a firstmate task worktree (a directory whose
#                      name starts with fm-, the spawn's own naming), present or
#                      gone, that no task record of this home or its local
#                      secondmates names; another home on this host may own it,
#                      so this home never closes it
#   keep foreign       it runs outside every home root and outside every
#                      firstmate task worktree, so it belongs to the captain or
#                      another tool and is never firstmate's to close
#   keep no-session    Orca's process sweep names no session for it
#   keep young         its session is younger than --min-age
#   keep helper        a home-root candidate whose whole title matches the
#                      built-in live-helper seed sup-writer-*
#   keep self          this script runs inside it
#   keep live-agent    a verified agent harness runs in its session
#   keep busy          its session runs a program this classifier cannot rule
#                      out as an agent
#   keep unreadable    its session's process tree could not be read
#   keep captain       an idle shell in a home root whose title does not name
#                      a firstmate main or handoff session (see idle-session),
#                      including an empty or Orca default "Terminal <n>" title,
#                      so this is the captain's own tab
#   reap idle-session  an idle shell in a home root whose title names a
#                      finished primary or secondmate session left at its
#                      prompt: after dropping path and branch parts (any word
#                      holding /, ~ or @, any word ending in :, and any word
#                      a parenthesized or bracketed segment touches, nested
#                      segments included), some remaining word, split on
#                      non-alphanumerics and in any case, is main, successor,
#                      handoff, firstmate, or fm; a title whose brackets do
#                      not balance is always the captain's
# "Idle" means the session's process tree holds shells and nothing else
# (fm_backend_orca_tree_state's dead verdict). This home reaps only idle
# firstmate sessions in its own roots and idle or exited registered lanes;
# every other terminal in a task worktree, recorded or not, is kept.
#
# Browser roots are agent-browser daemons and chrome-devtools-axi bridges, each
# named by the script node runs (the command line's first word, or the second
# after node), and
# automation browsers whose parent has exited: a browser executable (Chrome,
# Chromium, Edge, Firefox, a headless shell, or any file inside a browser's .app
# bundle, such as its crash handler, or in the GoogleUpdater.app that Chrome
# starts), started with --headless or
# --remote-debugging-pipe or from a Playwright or Puppeteer build. A browser
# with any live parent is never listed. The
# executable is the command line's first word, or, for a path with spaces, its
# shortest prefix that is an existing file. Another program is never listed, even when a
# browser, daemon, or bridge path or --headless is among its arguments. Each root is
# judged by its working directory, together with every process under it:
#   keep task          it works in a recorded task's worktree
#   keep home          it works in a home root
#   keep young         it is younger than --browser-min-age
#   keep unknown       its working directory could not be read or looked up
#   keep owner-live    some other process still works in that directory,
#                      including a browser whose own parent is still alive
#   keep client-live   a process outside its own process tree is connected
#                      to one of its Unix sockets or local TCP sockets
#   keep socket-unknown  its sockets or their peers could not be read or
#                      proven internal to its process tree
#   reap owner-gone    its directory is gone, or nothing but browsers
#                      reparented to pid 1 (and terminals this run reaps)
#                      still works there, and lsof proved no outside peer is
#                      connected to its Unix sockets or local TCP sockets
# Note: the lsof socket proof checks in-flight Unix and TCP connections at
# classification and again immediately before SIGTERM (there is an inherent
# residual window between the last read and SIGTERM, and CLI clients that
# connect per command or communicate over stdio/pipes may hold no socket
# between commands); for that reason --apply stops browsers only with
# --browsers.
# --apply --browsers stops a browser with SIGTERM to its root and descendants,
# only after re-verifying recorded process identities, re-proving its sockets
# have no outside peer against only the verified processes, and re-reading that
# every signalled process still has the start time and command recorded when it
# was classified. A process is recorded only when it provably started before
# the process-table snapshot it was classified from, so a pid reused after that
# snapshot is never signalled. It never sends SIGKILL.
#
# --apply re-proves each terminal immediately before closing it. The records
# are re-read (an unreadable record skips the close),
# fm_backend_orca_agent_state must still report dead or missing, and the fresh
# title must still name a firstmate session and must not match the helper
# seed; a registered lane needs no such title, but must still be registered.
# A terminal Orca still reports
# connected must still be rooted at the session pid it was classified with,
# whichever of those two states was read (a replaced session is skipped), and
# the last read before the close requires
# that session, if it still runs, to hold shells and nothing else. A lane
# classified with no session must still be disconnected and still read missing
# at that last read. Any change or unreadable fact skips the close.
# Environment: FM_HOME selects the home; FM_ROOT_OVERRIDE as elsewhere.
# Home roots visible in Orca's local terminal inventory are also read for task
# records. A concrete lock-sidecar terminal is always kept, including a stale record.
# The token unknown is recorded absence, not a terminal this run keeps or closes.
# So is a token that contains a character a handle cannot.
# A lock pid inside a terminal's process tree also keeps that terminal.
set -u

SCRIPT_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd -P)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/backends/orca.sh
. "$SCRIPT_DIR/backends/orca.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"

# usage: the header from its first line through the exit-status paragraph.
usage() { sed -n '2,/^# .*2 on a usage error/p' "$0" | sed 's/^# \{0,1\}//'; }

APPLY=0
MIN_AGE=1800
BROWSER_MIN_AGE=3600
BROWSERS=1
STOP_BROWSERS=0
SCHEDULE=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --min-age)
      [ "$#" -ge 2 ] || { echo "error: --min-age needs a value" >&2; exit 2; }
      MIN_AGE=$2; shift
      ;;
    --browser-min-age)
      [ "$#" -ge 2 ] || { echo "error: --browser-min-age needs a value" >&2; exit 2; }
      BROWSER_MIN_AGE=$2; shift
      ;;
    --no-browsers) BROWSERS=0 ;;
    --browsers) STOP_BROWSERS=1 ;;
    --schedule-plist) SCHEDULE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
case "$MIN_AGE" in ''|*[!0-9]*) echo "error: --min-age must be whole seconds" >&2; exit 2 ;; esac
case "$BROWSER_MIN_AGE" in ''|*[!0-9]*) echo "error: --browser-min-age must be whole seconds" >&2; exit 2 ;; esac

command -v node >/dev/null 2>&1 || { echo "error: node is required" >&2; exit 1; }
if [ "$SCHEDULE" = 1 ]; then
  node - "$SCRIPT_DIR/fm-terminal-reap.sh" "$FM_HOME" "$PATH" <<'JS'
const [script, home, path] = process.argv.slice(2);
const xml = s => String(s).replace(/[<>&"']/g, c => ({'<':'&lt;','>':'&gt;','&':'&amp;','"':'&quot;',"'":'&apos;'}[c]));
const str = s => `<string>${xml(s)}</string>`;
console.log(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key>${str('dev.firstmate.terminal-reap')}
<key>ProgramArguments</key><array>${['/bin/bash',script,'--apply','--no-browsers'].map(str).join('')}</array>
<key>EnvironmentVariables</key><dict><key>FM_HOME</key>${str(home)}<key>PATH</key>${str(path)}<key>HOME</key>${str(process.env.HOME)}</dict>
<key>StartInterval</key><integer>3600</integer>
<key>RunAtLoad</key><false/>
<key>StandardOutPath</key>${str(home + '/state/terminal-reap.log')}
<key>StandardErrorPath</key>${str(home + '/state/terminal-reap.err')}
</dict></plist>`);
JS
  exit $?
fi
fm_backend_orca_tool_check || exit 1

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-terminal-reap.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT

phys() {  # <path> -> the physical path when it exists, else the path itself
  local p=$1 r
  if [ -d "$p" ] && r=$(cd -P -- "$p" 2>/dev/null && pwd -P); then
    printf '%s' "$r"
  else
    printf '%s' "$p"
  fi
}

# absent <path>: 0 only when <path> provably does not exist: the nearest
# existing ancestor is a searchable directory, so a failed lookup is never
# read as a missing entry.
absent() {
  local p=$1 parent
  case "$p" in /*) ;; *) return 1 ;; esac
  while :; do
    parent=${p%/*}; [ -n "$parent" ] || parent=/
    if [ -d "$parent" ]; then
      [ -x "$parent" ] && [ ! -e "$p" ] && [ ! -L "$p" ]
      return
    fi
    if [ -e "$parent" ] || [ -L "$parent" ]; then return 1; fi
    p=$parent
  done
}

# collect_owners: every home root and recorded task, as `home<TAB>path` and
# `rec<TAB>home<TAB>id<TAB>terminal<TAB>worktree` lines on stdout.
collect_owners() {
  local queue=() seen=' ' home meta id terminal worktree line reg
  queue+=("$(phys "$FM_HOME")")
  printf 'reap-home\t%s\n' "$(phys "$FM_HOME")"
  if [ -f "$WORK/terminals.json" ]; then
    local discovered
    discovered=$(node - "$WORK/terminals.json" <<'JS'
const fs = require('fs');
const d = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
if (!d || d.ok === false || !Array.isArray(d.result?.terminals)) process.exit(1);
for (const t of d.result.terminals) {
  if ((t.executionHostId || 'local') !== 'local' || !t.worktreePath) continue;
  try {
    if (fs.statSync(t.worktreePath + '/state').isDirectory()) console.log(fs.realpathSync(t.worktreePath));
  } catch (e) { if (!['ENOENT','ENOTDIR'].includes(e.code)) process.exit(1); }
}
JS
    ) || return 1
    while IFS= read -r line; do [ -z "$line" ] || queue+=("$line"); done <<< "$discovered"
  fi
  while [ "${#queue[@]}" -gt 0 ]; do
    home=${queue[0]}
    queue=("${queue[@]:1}")
    case "$seen" in *" $home "*) continue ;; esac
    seen="$seen$home "
    printf 'home\t%s\n' "$home"
    # A record that cannot be read is an owner this run cannot see, so the
    # whole read fails rather than treating it as absent; so does a home, or
    # its state or data directory, that cannot be searched.
    [ -d "$home" ] && [ -r "$home" ] && [ -x "$home" ] || return 1
    if ! absent "$home/state" && { [ ! -d "$home/state" ] || [ ! -r "$home/state" ] || [ ! -x "$home/state" ]; }; then return 1; fi
    if ! absent "$home/state/.lock-session"; then
      [ -r "$home/state/.lock-session" ] || return 1
      terminal=$(fm_meta_get "$home/state/.lock-session" terminal)
      # unknown is recorded absence, not a terminal this run may close or keep.
      case "$terminal" in
        unknown|*[!A-Za-z0-9_.:%-]*) ;;
        *) printf 'rec\t%s\tmain-lock\t%s\t\n' "$home" "$terminal" ;;
      esac
    fi
    if ! absent "$home/state/.lock"; then
      [ -r "$home/state/.lock" ] || return 1
      line=$(cat "$home/state/.lock") || return 1
      case "$line" in ''|*[!0-9]*) ;; *) printf 'lock\t%s\t%s\n' "$home" "$line" ;; esac
    fi
    for meta in "$home"/state/*.meta; do
      [ -f "$meta" ] || continue
      [ -r "$meta" ] || return 1
      id=${meta##*/}; id=${id%.meta}
      terminal=$(fm_meta_get "$meta" terminal)
      worktree=$(fm_meta_get "$meta" worktree)
      [ -z "$worktree" ] || worktree=$(phys "$worktree")
      printf 'rec\t%s\t%s\t%s\t%s\n' "$home" "$id" "$terminal" "$worktree"
    done
    if [ "$home" = "$(phys "$FM_HOME")" ] && ! absent "$home/state/external-lanes"; then
      [ -d "$home/state/external-lanes" ] && [ -r "$home/state/external-lanes" ] && [ -x "$home/state/external-lanes" ] || return 1
      for meta in "$home"/state/external-lanes/*.lane; do
        [ -f "$meta" ] || continue
        [ -r "$meta" ] || return 1
        id=${meta##*/}; id=${id%.lane}
        terminal=$(fm_meta_get "$meta" terminal)
        [ -z "$terminal" ] || printf 'lane\t%s\t%s\t%s\t%s\t%s\n' "$home" "$id" "$terminal" \
          "$(fm_meta_get "$meta" repo)" "$(fm_meta_get "$meta" worktree)"
      done
    fi
    reg="$home/data/secondmates.md"
    if absent "$home/data" || absent "$reg"; then continue; fi
    [ -f "$reg" ] && [ -r "$reg" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
      secondmate_registry_parse_line "$line" || continue
      [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
      case "$SECONDMATE_REGISTRY_HOME" in
        \~/*) SECONDMATE_REGISTRY_HOME="$HOME/${SECONDMATE_REGISTRY_HOME#\~/}" ;;
      esac
      if absent "$SECONDMATE_REGISTRY_HOME"; then continue; fi
      [ -d "$SECONDMATE_REGISTRY_HOME" ] || return 1
      queue+=("$(phys "$SECONDMATE_REGISTRY_HOME")")
      printf 'reap-home\t%s\n' "$(phys "$SECONDMATE_REGISTRY_HOME")"
    done < "$reg"
  done
}

# scan_unix_sockets <out-file>: one `lsof -U -F pfdtiTn` read of every Unix
# domain socket owned by this user (with -E on Linux so peer inodes and peer
# pids are printed). Returns 0 only when lsof succeeded cleanly with no error
# output; any missing lsof, non-zero exit, or stderr error returns 1 so the
# caller fails closed and keeps browser roots.
scan_unix_sockets() {  # <out-file>
  local out=$1 err="$WORK/unix-sock.err" rc=0
  : > "$out"; : > "$err"
  command -v lsof >/dev/null 2>&1 || return 1
  if [ "$(uname -s 2>/dev/null || true)" = Linux ]; then
    LC_ALL=C lsof -w -nP -U -E -a -u "$(id -u)" -F pfdtiTn > "$out" 2> "$err" || rc=$?
  else
    LC_ALL=C lsof -w -nP -U -a -u "$(id -u)" -F pfdtiTn > "$out" 2> "$err" || rc=$?
  fi
  [ "$rc" -eq 0 ] && [ ! -s "$err" ]
}

# scan_tcp_sockets <out-file>: one `lsof -iTCP -F pftnT` read of every TCP
# socket owned by this user so loopback CDP/bridge listeners with outside
# clients are caught too. On hosts with zero TCP sockets lsof exits 1 with
# empty stdout and stderr; any other non-zero exit, partial stdout on exit 1,
# or non-empty stderr returns 1 (fail closed).
scan_tcp_sockets() {  # <out-file>
  local out=$1 err="$WORK/tcp-sock.err" rc=0
  : > "$out"; : > "$err"
  command -v lsof >/dev/null 2>&1 || return 1
  LC_ALL=C lsof -w -nP -iTCP -a -u "$(id -u)" -F pftnT > "$out" 2> "$err" || rc=$?
  case "$rc" in
    0) [ ! -s "$err" ] ;;
    1) [ ! -s "$out" ] && [ ! -s "$err" ] ;;
    *) return 1 ;;
  esac
}

scan_browser_sockets() {
  SOCK_SCAN_OK=0
  : > "$WORK/unix-sock.txt"
  : > "$WORK/tcp-sock.txt"
  [ "$BROWSERS" = 1 ] || return 0
  if scan_unix_sockets "$WORK/unix-sock.txt" && scan_tcp_sockets "$WORK/tcp-sock.txt"; then
    SOCK_SCAN_OK=1
  else
    : > "$WORK/unix-sock.txt"
    : > "$WORK/tcp-sock.txt"
  fi
}

read_inventory() {
  orca terminal list --json > "$WORK/terminals.json" 2>/dev/null || {
    echo "error: orca terminal list failed; nothing was closed" >&2; return 1; }
  collect_owners > "$WORK/owners.tsv" || {
    echo "error: a home, task record, or secondmate registry could not be read; nothing was closed" >&2; return 1; }
  orca diagnostics memory --json > "$WORK/memory.json" 2>/dev/null || {
    echo "error: orca diagnostics memory failed; nothing was closed" >&2; return 1; }
  SNAP_EPOCH=$(date +%s)
  LC_ALL=C ps -axo pid=,ppid=,etime=,args= > "$WORK/ps.txt" 2>/dev/null || {
    echo "error: the process table could not be read; nothing was closed" >&2; return 1; }
  if fm_backend_orca_cwd_scan > "$WORK/cwd.txt"; then
    CWD_SCAN_OK=1
  else
    CWD_SCAN_OK=0
    : > "$WORK/cwd.txt"
  fi
  scan_browser_sockets
}

# classify_node <mode> [extra...]: the JSON and table joins, in one place. Mode
# terminals prints `handle prelim pid path title`; prelim is a final keep class,
# `candidate` for a terminal in a home root, or `external` for a registered
# external lane, whose pid is empty when Orca's sweep names no session for it.
# Mode browsers prints `pid verdict class cwd descendants detail`.
# Mode browser-sockets <pid-list-csv> prints `idle`, `client-live`, or
# `socket-unknown` for that process tree against the latest socket tables.
classify_node() {
  node - "$1" "$WORK" "$MIN_AGE" "$CWD_SCAN_OK" "$BROWSER_MIN_AGE" "$SOCK_SCAN_OK" "${2:-}" <<'JS'
const fs = require("fs");
const [mode, work, minAgeRaw, scanOk, browserMinAgeRaw, sockScanOk, extraArg] = process.argv.slice(2);
const minAge = Number(minAgeRaw);
const browserMinAge = Number(browserMinAgeRaw);
const read = (f) => fs.readFileSync(`${work}/${f}`, "utf8");
const clean = (s) => String(s == null ? "" : s).replace(/[\t\r\n]+/g, " ").trim();
const real = (p) => { try { return fs.realpathSync(p); } catch (_) { return p; } };
// Only a missing path is gone; a lookup that fails any other way is unknown.
const presence = (p) => {
  try { fs.statSync(p); return "present"; }
  catch (err) { return err && (err.code === "ENOENT" || err.code === "ENOTDIR") ? "gone" : "unknown"; }
};
const under = (p, root) => p === root || p.startsWith(root + "/");
// Bash `read` merges adjacent tabs, so an empty field is written as "-".
const row = (fields) => fields.map((f) => (String(f) === "" ? "-" : String(f))).join("\t") + "\n";

function addToMapSet(map, key, val) {
  let set = map.get(key);
  if (!set) { set = new Set(); map.set(key, set); }
  set.add(val);
}

function normHexAddr(raw) {
  const m = /^0x([0-9a-fA-F]+)$/.exec((raw || "").trim());
  if (!m) return null;
  const stripped = m[1].toLowerCase().replace(/^0+/, "");
  return stripped === "" ? "0x0" : "0x" + stripped;
}

function parseUnixName(name) {
  const out = { boundPath: "", hasLinuxType: false, peerAddrs: [], peerInoClauses: [], peerPids: [], ambiguous: false };
  if (!name) return out;
  const arrowIdx = name.indexOf("->");
  const head = (arrowIdx >= 0 ? name.slice(0, arrowIdx) : name).trim();
  if (head) {
    const typeRe = /(?:^|\s)type=(?:STREAM|DGRAM|SEQPACKET|RAW|RDM|UNKNOWN)\b.*$/i;
    if (typeRe.test(head)) out.hasLinuxType = true;
    const cleanedHead = head.replace(typeRe, "").trim();
    if (cleanedHead) {
      if (cleanedHead.startsWith("/") || cleanedHead.startsWith("@")) out.boundPath = cleanedHead;
      else out.ambiguous = true;
    }
  }
  if (arrowIdx < 0) return out;
  const tail = name.slice(arrowIdx).trim();
  const segs = tail.split(/\s*(?=->)/).filter(Boolean);
  if (segs.length === 0) { out.ambiguous = true; return out; }
  for (const seg of segs) {
    const mAddr = /^->0x([0-9a-fA-F]+)$/.exec(seg);
    if (mAddr) {
      const a = normHexAddr("0x" + mAddr[1]);
      if (!a || a === "0x0") out.ambiguous = true;
      else out.peerAddrs.push(a);
      continue;
    }
    const mIno = /^->INO=(\d+)(?:\s+(.*))?$/.exec(seg);
    if (mIno) {
      const ino = mIno[1];
      const pids = [];
      const rest = (mIno[2] || "").trim();
      if (rest) {
        const parts = rest.split(/(?<=,[0-9]+[A-Za-z-]*)\s+(?=\d+,)/);
        for (const part of parts) {
          const mp = /^(\d+),.+,[0-9]+[A-Za-z-]*$/.exec(part);
          if (!mp) { out.ambiguous = true; continue; }
          const pid = Number(mp[1]);
          pids.push(pid);
          out.peerPids.push(pid);
        }
      }
      out.peerInoClauses.push({ ino, pids });
      continue;
    }
    out.ambiguous = true;
  }
  return out;
}

function parseUnixSockets(text) {
  const sockets = [];
  let curPid = null, cur = null;
  for (const rawLine of text.split("\n")) {
    const line = rawLine.replace(/\r$/, "");
    if (!line) continue;
    const tag = line[0], val = line.slice(1);
    if (tag === "p") {
      if (!/^\d+$/.test(val)) return { ok: false, sockets: [] };
      curPid = Number(val);
      cur = null;
    } else if (tag === "f") {
      if (curPid === null || !val) return { ok: false, sockets: [] };
      cur = { pid: curPid, fd: val, type: "", addr: null, ino: "", name: "", states: [] };
      sockets.push(cur);
    } else if (tag === "d") {
      if (!cur) return { ok: false, sockets: [] };
      const trimmed = val.trim();
      if (/^0x/i.test(trimmed)) {
        const a = normHexAddr(trimmed);
        if (!a) return { ok: false, sockets: [] };
        if (a !== "0x0") cur.addr = a;
      }
    } else if (tag === "t") {
      if (!cur) return { ok: false, sockets: [] };
      cur.type = val;
    } else if (tag === "i") {
      if (!cur) return { ok: false, sockets: [] };
      if (val && !/^\d+$/.test(val)) return { ok: false, sockets: [] };
      if (val && val !== "0") cur.ino = val;
    } else if (tag === "T") {
      if (!cur) return { ok: false, sockets: [] };
      if (val.startsWith("ST=")) cur.states.push(val.slice(3));
    } else if (tag === "n") {
      if (!cur) return { ok: false, sockets: [] };
      cur.name = val;
    } else {
      return { ok: false, sockets: [] };
    }
  }
  for (const s of sockets) s.parsed = parseUnixName(s.name);
  return { ok: true, sockets };
}

function parseHostPort(ep) {
  const m = /^(\[[^\]]+\]|[^:\s]+):(\d+)$/.exec((ep || "").trim());
  if (!m) return null;
  return { host: m[1].toLowerCase(), port: m[2] };
}

function normTcpHost(h) {
  const m = /^\[::ffff:(\d+\.\d+\.\d+\.\d+)\]$/.exec(h);
  return m ? m[1] : h;
}

function normTcpEp(ep) {
  const p = parseHostPort(ep);
  return p ? `${normTcpHost(p.host)}:${p.port}` : null;
}

function matchesListener(ep, listener) {
  if (ep.port !== listener.port) return false;
  if (listener.host === "*" || listener.host === "0.0.0.0" || listener.host === "[::]") return true;
  return normTcpHost(listener.host) === normTcpHost(ep.host);
}

function parseTcpSockets(text) {
  const sockets = [];
  let curPid = null, cur = null;
  for (const rawLine of text.split("\n")) {
    const line = rawLine.replace(/\r$/, "");
    if (!line) continue;
    const tag = line[0], val = line.slice(1);
    if (tag === "p") {
      if (!/^\d+$/.test(val)) return { ok: false, sockets: [] };
      curPid = Number(val);
      cur = null;
    } else if (tag === "f") {
      if (curPid === null || !val) return { ok: false, sockets: [] };
      cur = { pid: curPid, fd: val, type: "", name: "", states: [] };
      sockets.push(cur);
    } else if (tag === "t") {
      if (!cur) return { ok: false, sockets: [] };
      cur.type = val;
    } else if (tag === "T") {
      if (!cur) return { ok: false, sockets: [] };
      if (val.startsWith("ST=")) cur.states.push(val.slice(3));
    } else if (tag === "n") {
      if (!cur) return { ok: false, sockets: [] };
      cur.name = val;
    } else {
      return { ok: false, sockets: [] };
    }
  }
  return { ok: true, sockets };
}

function buildSocketChecker() {
  if (sockScanOk !== "1") return () => "socket-unknown";
  let unixParsed, tcpParsed;
  try {
    unixParsed = parseUnixSockets(read("unix-sock.txt"));
    tcpParsed = parseTcpSockets(read("tcp-sock.txt"));
  } catch (_) {
    return () => "socket-unknown";
  }
  if (!unixParsed.ok || !tcpParsed.ok) return () => "socket-unknown";

  const unixSockets = unixParsed.sockets;
  const tcpSockets = tcpParsed.sockets;

  const addrToPids = new Map();
  const inoToPids = new Map();
  const pathToPids = new Map();
  const incomingByAddr = new Map();
  const incomingByIno = new Map();
  const incomingByPeerPid = new Map();

  for (const s of unixSockets) {
    if (s.addr) addToMapSet(addrToPids, s.addr, s.pid);
    if (s.ino) addToMapSet(inoToPids, s.ino, s.pid);
    if (s.parsed.boundPath) addToMapSet(pathToPids, s.parsed.boundPath, s.pid);
    for (const pa of s.parsed.peerAddrs) addToMapSet(incomingByAddr, pa, s.pid);
    for (const cl of s.parsed.peerInoClauses) addToMapSet(incomingByIno, cl.ino, s.pid);
    for (const pp of s.parsed.peerPids) addToMapSet(incomingByPeerPid, pp, s.pid);
  }

  const tcpByPair = new Map();
  const tcpConns = [];
  const tcpListenersByName = new Map();
  for (const s of tcpSockets) {
    if (s.states.includes("LISTEN")) {
      const ep = parseHostPort(s.name);
      if (ep) addToMapSet(tcpListenersByName, `${normTcpHost(ep.host)}:${ep.port}`, s.pid);
    }
    const idx = s.name.indexOf("->");
    if (idx >= 0) {
      const localRaw = s.name.slice(0, idx), remoteRaw = s.name.slice(idx + 2);
      const local = parseHostPort(localRaw), remote = parseHostPort(remoteRaw);
      const nl = normTcpEp(localRaw), nr = normTcpEp(remoteRaw);
      if (nl && nr) addToMapSet(tcpByPair, `${nl}->${nr}`, s.pid);
      tcpConns.push({ pid: s.pid, local, remote, nl, nr, raw: s.name });
    }
  }

  return (treePids) => {
    const ownTree = new Set(treePids);
    let sawLiveClient = false, sawUnknown = false;

    for (const s of unixSockets) {
      if (!ownTree.has(s.pid)) continue;
      if (s.fd === "NOFD") { sawUnknown = true; continue; }
      if (s.type && s.type.toLowerCase() !== "unix") { sawUnknown = true; continue; }
      if (s.addr) {
        for (const q of addrToPids.get(s.addr) || []) if (!ownTree.has(q)) sawLiveClient = true;
        for (const q of incomingByAddr.get(s.addr) || []) if (!ownTree.has(q)) sawLiveClient = true;
      }
      if (s.ino) {
        for (const q of inoToPids.get(s.ino) || []) if (!ownTree.has(q)) sawLiveClient = true;
        for (const q of incomingByIno.get(s.ino) || []) if (!ownTree.has(q)) sawLiveClient = true;
      }
      if (s.parsed.boundPath) {
        for (const q of pathToPids.get(s.parsed.boundPath) || []) if (!ownTree.has(q)) sawLiveClient = true;
      }
      if (s.parsed.ambiguous) sawUnknown = true;
      for (const pa of s.parsed.peerAddrs) {
        const holders = addrToPids.get(pa);
        if (!holders || holders.size === 0) sawUnknown = true;
        else for (const q of holders) if (!ownTree.has(q)) sawLiveClient = true;
      }
      for (const cl of s.parsed.peerInoClauses) {
        const holders = new Set([...(inoToPids.get(cl.ino) || []), ...cl.pids]);
        if (holders.size === 0) sawUnknown = true;
        else for (const q of holders) if (!ownTree.has(q)) sawLiveClient = true;
      }
      const noPeerLinks = s.parsed.peerAddrs.length === 0 && s.parsed.peerInoClauses.length === 0;
      if (noPeerLinks) {
        if (s.states.some((st) => st !== "LISTEN" && st !== "UNCONNECTED")) sawUnknown = true;
        else if ((s.ino || s.parsed.hasLinuxType) && s.states.length === 0) sawUnknown = true;
      }
    }
    for (const p of ownTree) {
      for (const q of incomingByPeerPid.get(p) || []) if (!ownTree.has(q)) sawLiveClient = true;
    }

    const ownListeners = [];
    const outsideListeners = [];
    for (const s of tcpSockets) {
      if (ownTree.has(s.pid)) {
        if (s.fd === "NOFD") { sawUnknown = true; continue; }
        if (s.type && s.type !== "IPv4" && s.type !== "IPv6") { sawUnknown = true; continue; }
        if (s.states.includes("LISTEN")) {
          const ep = parseHostPort(s.name);
          if (!ep) { sawUnknown = true; continue; }
          ownListeners.push(ep);
          const key = `${normTcpHost(ep.host)}:${ep.port}`;
          for (const q of tcpListenersByName.get(key) || []) if (!ownTree.has(q)) sawLiveClient = true;
        } else if (!s.name.includes("->") && s.states.some((st) => st !== "CLOSED" && st !== "BOUND")) {
          sawUnknown = true;
        }
      } else if (s.states.includes("LISTEN")) {
        const ep = parseHostPort(s.name);
        if (ep) outsideListeners.push(ep);
      }
    }
    for (const c of tcpConns) {
      if (ownTree.has(c.pid)) {
        if (!c.local || !c.remote) { sawUnknown = true; continue; }
        if (ownListeners.some((l) => matchesListener(c.local, l))) {
          const rev = tcpByPair.get(`${c.nr}->${c.nl}`);
          if (!rev || rev.size === 0) sawUnknown = true;
          else for (const q of rev) if (!ownTree.has(q)) sawLiveClient = true;
        } else {
          // Catch accepted local TCP clients whose LISTEN socket was already
          // closed, while still ignoring outgoing connections to remote hosts
          // (no local peer) or to an outside local server (outside LISTEN).
          const rev = tcpByPair.get(`${c.nr}->${c.nl}`);
          if (rev && rev.size > 0 && !outsideListeners.some((l) => matchesListener(c.remote, l))) {
            for (const q of rev) if (!ownTree.has(q)) sawLiveClient = true;
          }
        }
      } else if (ownListeners.length > 0) {
        if (!c.remote) {
          sawUnknown = true;
        } else if (ownListeners.some((l) => matchesListener(c.remote, l))) {
          sawLiveClient = true;
        }
      }
    }

    if (sawLiveClient) return "client-live";
    if (sawUnknown) return "socket-unknown";
    return "idle";
  };
}

if (mode === "browser-sockets") {
  const pids = (extraArg || "").split(",").filter(Boolean).map(Number).filter((n) => Number.isInteger(n) && n > 0);
  if (pids.length === 0) { process.stdout.write("socket-unknown\n"); process.exit(0); }
  const checkSockets = buildSocketChecker();
  process.stdout.write(checkSockets(pids) + "\n");
  process.exit(0);
}

const homes = [], reapHomes = [], recs = [], lanes = [];
for (const line of read("owners.tsv").split("\n")) {
  const f = line.split("\t");
  if (f[0] === "home") homes.push(f[1]);
  else if (f[0] === "reap-home") reapHomes.push(f[1]);
  else if (f[0] === "rec") recs.push({ home: f[1], id: f[2], terminal: f[3], worktree: f[4] });
  else if (f[0] === "lane") lanes.push({ home: f[1], id: f[2], terminal: f[3], repo: f[4] || "", worktree: f[5] || "" });
}
const recFor = (pred) => recs.find(pred);

function etimeSecs(s) {
  const m = /^(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)$/.exec(s || "");
  if (!m) return NaN;
  return (Number(m[1] || 0) * 86400) + (Number(m[2] || 0) * 3600) + (Number(m[3]) * 60) + Number(m[4]);
}
const procs = new Map();
for (const line of read("ps.txt").split("\n")) {
  const m = /^\s*(\d+)\s+(\d+)\s+(\S+)\s+(.*)$/.exec(line);
  if (m) procs.set(Number(m[1]), { pid: Number(m[1]), ppid: Number(m[2]), age: etimeSecs(m[3]), args: m[4] });
}
const kids = new Map();
for (const p of procs.values()) {
  if (!kids.has(p.ppid)) kids.set(p.ppid, []);
  kids.get(p.ppid).push(p.pid);
}
function tree(root) {
  const out = [], q = [root], seen = new Set([root]);
  while (q.length) {
    const p = q.shift();
    out.push(p);
    for (const c of kids.get(p) || []) if (!seen.has(c)) { seen.add(c); q.push(c); }
  }
  return out;
}

if (mode === "terminals") {
  let data, mem;
  try { data = JSON.parse(read("terminals.json")); mem = JSON.parse(read("memory.json")); }
  catch (err) { console.error("error: unreadable Orca JSON: " + err.message); process.exit(1); }
  if (!data || data.ok === false || !data.result || !Array.isArray(data.result.terminals)) {
    console.error("error: orca terminal list returned no terminal list"); process.exit(1);
  }
  if (!mem || mem.ok === false || !mem.result || !Array.isArray(mem.result.worktrees)) {
    console.error("error: orca diagnostics memory returned no process sweep"); process.exit(1);
  }
  const total = Number(data.result.totalCount ?? data.result.total_count ?? 0);
  if (data.result.truncated || total > data.result.terminals.length) { console.error("error: Orca terminal list is truncated or short of its totalCount; enumeration incomplete, nothing was closed"); process.exit(1); }
  const pidOf = new Map(), dup = new Set();
  for (const wt of mem.result.worktrees) for (const s of (wt && wt.sessions) || []) {
    if (!s || typeof s.sessionId !== "string") continue;
    if (pidOf.has(s.sessionId)) dup.add(s.sessionId);
    pidOf.set(s.sessionId, s.pid);
  }
  for (const t of data.result.terminals) {
    const handle = clean(t.handle), path = clean(t.worktreePath), title = clean(t.title);
    if (!handle) continue;
    const wt = path ? real(path) : "";
    let prelim = "candidate", pid = "", detail = title;
    const emit = () => process.stdout.write(row([handle, prelim, pid, path, detail]));
    let r;
    if (/^term_f25f1bc6(?:-|$)/.test(handle)) { prelim = 'protected'; emit(); continue; }
    if ((t.executionHostId || "local") !== "local") { prelim = "remote"; emit(); continue; }
    if ((r = recFor((x) => x.terminal && x.terminal === handle))) {
      prelim = "task"; detail = `${r.id} (${r.home})`; emit(); continue;
    }
    if (wt && (r = recFor((x) => x.worktree && x.worktree === wt))) {
      prelim = "task-worktree"; detail = `${r.id} (${r.home}); ${title}`; emit(); continue;
    }
    // A registration is trusted only for a pane rooted in the lane's own
    // repository or worktree, so a wrong handle cannot claim another pane.
    const lane = wt ? lanes.find((x) => x.terminal === handle
      && ((x.repo && under(wt, x.repo)) || (x.worktree && under(wt, x.worktree)))) : undefined;
    if (lane) { prelim = "external"; detail = `${lane.id} (${lane.home}); ${title}`; }
    else if (wt && /^fm-/.test(wt.split("/").pop())) { prelim = "unowned-task"; emit(); continue; }
    else if (!(wt && reapHomes.includes(wt))) { prelim = "foreign"; emit(); continue; }
    const sp = pidOf.get(clean(t.ptyId));
    // A registered lane with no session is judged later from Orca's own
    // record of the terminal: an exited pane is reapable, anything else kept.
    if (lane && !(Number.isInteger(sp) && sp > 1) && !dup.has(clean(t.ptyId))) { emit(); continue; }
    if (!Number.isInteger(sp) || sp <= 1 || dup.has(clean(t.ptyId))) { prelim = "no-session"; emit(); continue; }
    pid = String(sp);
    const p = procs.get(sp);
    if (!p) { prelim = "no-session"; emit(); continue; }
    if (!(p.age >= minAge)) { prelim = "young"; emit(); continue; }
    emit();
  }
} else if (mode === "browsers") {
  const browserName = /^(Google Chrome( for Testing)?|Chromium|chrome|chromium|chromium-browser|chrome-headless-shell|headless_shell|chrome_crashpad_handler|msedge|Microsoft Edge|firefox)$/;
  const browserBundle = /\/(Google Chrome( for Testing)?|Chromium|Microsoft Edge|Firefox|GoogleUpdater)\.app\/Contents\//;
  const isFile = (f) => { try { return fs.statSync(f).isFile(); } catch (_) { return false; } };
  // executable: the command line's executable path. A path with spaces is
  // one word only up to the shortest prefix that is an existing file, so
  // another program's separate arguments never join into one; otherwise it
  // is the first word.
  const executable = (a) => {
    for (let i = a.indexOf(" "); i > 0; i = a.indexOf(" ", i + 1)) {
      if (a.startsWith("/") && isFile(a.slice(0, i))) return a.slice(0, i);
    }
    if (a.startsWith("/") && isFile(a)) return a;
    return a.split(" ")[0];
  };
  const daemonScript = /^((\S*\/)?node(js)? )?(\S*\/agent-browser\/(\S*\/)?daemon\.js|\S*\/chrome-devtools-axi-bridge(\.js)?)( |$)/;
  const isBrowserProc = (p) => {
    const exe = executable(p.args);
    return browserName.test(exe.split("/").pop()) || (isFile(exe) && browserBundle.test(exe));
  };
  const isRoot = (p) => {
    const a = p.args;
    // A daemon or bridge is named by the script node runs, never by an
    // argument some other program was given.
    if (daemonScript.test(a)) return true;
    if (p.ppid !== 1) return false;
    // An automation browser is a browser executable (by name, or any file
    // inside a browser's .app bundle, such as its crash handler), run
    // headless, pipe-debugged, or from a Playwright or Puppeteer build. A
    // browser path passed as an argument to another program never counts.
    if (!isBrowserProc(p)) return false;
    return /((^| )(--headless(=\S*)?|--remote-debugging-pipe)( |$)|\/ms-playwright\/|puppeteer_dev_chrome_profile|playwright_chromiumdev_profile)/.test(a);
  };
  const matched = new Set([...procs.values()].filter(isRoot).map((p) => p.pid));
  const roots = [...matched].filter((pid) => {
    for (let p = procs.get(pid), hops = 0; p && p.ppid > 1 && hops < 512; hops++) {
      if (matched.has(p.ppid)) return false;
      p = procs.get(p.ppid);
    }
    return true;
  });
  const family = new Set();
  const trees = new Map();
  for (const r of roots) { const t = tree(r); trees.set(r, t); for (const x of t) family.add(x); }
  const exclude = new Set(read("exclude.txt").split("\n").filter(Boolean).map(Number));
  const cwd = new Map();
  let cur = null;
  for (const line of read("cwd.txt").split("\n")) {
    if (line[0] === "p") cur = Number(line.slice(1));
    else if (line[0] === "n" && cur !== null) cwd.set(cur, line.slice(1));
  }
  const checkSockets = buildSocketChecker();
  for (const r of roots.sort((a, b) => a - b)) {
    const p = procs.get(r), dir = cwd.get(r) || "";
    let verdict = "keep", cls;
    const rec = dir && recFor((x) => x.worktree && under(dir, x.worktree));
    if (scanOk !== "1" || !dir) cls = "unknown";
    else if (rec) cls = "task";
    else if (homes.some((h) => under(dir, h))) cls = "home";
    else if (!(p.age >= browserMinAge)) cls = "young";
    else if (presence(dir) === "unknown") cls = "unknown";
    else {
      let ownerGone = false;
      if (presence(dir) === "gone") {
        ownerGone = true;
      } else {
        let live = false;
        for (const [pid, d] of cwd) {
          // A browser reparented to pid 1, such as a crash handler, is part
          // of a browser, not an owner. A browser whose parent is still
          // alive is still using this directory.
          if (family.has(pid) || exclude.has(pid)) continue;
          const owner = procs.get(pid);
          if (owner && isBrowserProc(owner) && owner.ppid === 1) continue;
          if (under(d, dir)) { live = true; break; }
        }
        if (live) cls = "owner-live"; else ownerGone = true;
      }
      if (ownerGone) {
        const sockState = checkSockets(trees.get(r));
        if (sockState === "idle") { verdict = "reap"; cls = "owner-gone"; }
        else cls = sockState;
      }
    }
    const detail = (rec ? `${rec.id}: ` : "") + clean(p.args).slice(0, 160);
    process.stdout.write(row([r, verdict, cls, dir, trees.get(r).join(","), detail]));
  }
}
JS
}

# firstmate_title <title>: 0 when a title word, outside its path and branch
# parts, is main, successor, handoff, firstmate, or fm. Parenthesized and
# bracketed segments become a / innermost first, so nesting is handled and any
# word a segment touched is dropped as a path part; a title whose brackets do
# not balance is never a firstmate title.
firstmate_title() {
  printf '%s\n' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' \
    | sed -e ':a' -e 's|([^][()]*)|/|g' -e 's|\[[^][()]*\]|/|g' -e 'ta' \
    | LC_ALL=C awk '
      /[][()]/ { exit 1 }
      { for (i = 1; i <= NF; i++) {
          if ($i ~ /[\/~@]/ || $i ~ /:$/) continue
          n = split($i, w, /[^a-z0-9]+/)
          for (j = 1; j <= n; j++) if (w[j] ~ /^(main|successor|handoff|firstmate|fm)$/) found = 1
      } }
      END { exit found ? 0 : 1 }'
}

# keep_listed <title>: 0 when the whole title matches the live-helper seed.
keep_listed() {
  case "$1" in
    sup-writer-*) return 0 ;;
  esac
  return 1
}

# judge_terminal <pid> <title> [<handle>] -> `<action> <class>` for a
# home-root candidate, or for a registered external lane when <handle> is
# given, and, for a reap, the session's pids on fd 3 so browsers can discount
# them. A lane's registration replaces the firstmate-title proof; a lane with
# no session is reapable only when Orca reports its pane exited.
judge_terminal() {
  local pid=$1 title=$2 lane=${3:-} state tree
  if [ -n "$lane" ] && { [ -z "$pid" ] || [ "$pid" = - ]; }; then
    state=$(fm_backend_orca_agent_state "$lane")
    case "$state" in
      missing) printf 'reap\texternal-lane-exited' ;;
      *) printf 'keep\tno-session' ;;
    esac
    return 0
  fi
  tree=$(fm_backend_orca_process_tree "$pid") || { printf 'keep\tunreadable'; return 0; }
  if lock_in_tree "$tree"; then printf 'keep\tmain-lock'; return 0; fi
  if printf '%s\n' "$tree" | cut -f1 | grep -qx "$$"; then printf 'keep\tself'; return 0; fi
  state=$(fm_backend_orca_tree_state "$pid")
  case "$state" in
    alive) printf 'keep\tlive-agent'; return 0 ;;
    ambiguous) printf 'keep\tbusy'; return 0 ;;
    dead) ;;
    *) printf 'keep\tunreadable'; return 0 ;;
  esac
  if [ -n "$lane" ]; then
    printf 'reap\texternal-lane'
    printf '%s\n' "$tree" | cut -f1 >&3
    return 0
  fi
  firstmate_title "$title" || { printf 'keep\tcaptain'; return 0; }
  printf 'reap\tidle-session'
  printf '%s\n' "$tree" | cut -f1 >&3
}

lock_in_tree() {  # <process-tree>: owners are refreshed before apply
  local locks
  locks=$(awk -F'\t' '$1 == "lock" { print $3 }' "$WORK/owners.tsv")
  [ -n "$locks" ] || return 1
  printf '%s\n' "$1" | cut -f1 | grep -Fxf <(printf '%s\n' "$locks") >/dev/null
}

# recorded_now <handle> <path>: 0 when a fresh read of the records claims this
# terminal or its worktree, 1 when it does not, 2 when the records are unreadable.
recorded_now() {
  local handle=$1 wt owners
  wt=$(phys "$2")
  owners=$(collect_owners) || return 2
  printf '%s\n' "$owners" > "$WORK/owners.tsv" || return 2
  printf '%s\n' "$owners" | awk -F'\t' -v h="$handle" -v w="$wt" '
    $1 == "rec" && (($4 != "" && $4 == h) || ($5 != "" && $5 == w)) { found = 1 }
    END { exit found ? 0 : 1 }'
}

# lane_now <handle> <path>: 0 when the owner read recorded_now just refreshed
# still registers <handle> as an external lane rooted where <path> is.
lane_now() {
  LANE_HANDLE=$1 LANE_PATH=$(phys "$2") awk -F'\t' '
    function under(p, r) { return r != "" && (p == r || index(p, r "/") == 1) }
    $1 == "lane" && $4 == ENVIRON["LANE_HANDLE"] \
      && (under(ENVIRON["LANE_PATH"], $5) || under(ENVIRON["LANE_PATH"], $6)) { found = 1 }
    END { exit found ? 0 : 1 }' "$WORK/owners.tsv"
}

# current_title <handle>: the terminal's title from a fresh Orca listing; exit 1
# when the listing is unreadable or no longer holds the terminal.
current_title() {  # <handle>
  orca terminal list --json 2>/dev/null | node -e '
let d; try { d = JSON.parse(require("fs").readFileSync(0, "utf8")); } catch (_) { process.exit(1); }
if (d && d.result && d.result.truncated) process.exit(1);
const ts = d && d.ok !== false && d.result && Array.isArray(d.result.terminals) ? d.result.terminals : null;
if (!ts) process.exit(1);
const t = ts.find((x) => x && x.handle === process.argv[1]);
if (!t) process.exit(1);
process.stdout.write(typeof t.title === "string" ? t.title.replace(/[\t\r\n]+/g, " ") : "");' "$1"
}

close_terminal() {  # <handle> <path> <pid> [external] -> closed|skipped:<why>|failed:<why>
  local handle=$1 path=$2 pid=$3 external=${4:-} state out facts pty now title
  local rec=0
  [ "$pid" != - ] || pid=
  case "$handle" in term_f25f1bc6|term_f25f1bc6-*) printf 'skipped\tprotected'; return 0 ;; esac
  recorded_now "$handle" "$path" || rec=$?
  case "$rec" in
    0) printf 'skipped\tnow-recorded'; return 0 ;;
    1) ;;
    *) printf 'skipped\tnow-unreadable-records'; return 0 ;;
  esac
  if [ -n "$external" ] && ! lane_now "$handle" "$path"; then printf 'skipped\tnow-unregistered'; return 0; fi
  state=$(fm_backend_orca_agent_state "$handle")
  case "$state" in
    dead|missing) ;;
    *) printf 'skipped\tnow-%s' "$state"; return 0 ;;
  esac
  # A home-root tab is the captain's unless its title still names a firstmate
  # session; it may have been renamed since the listing.
  title=$(current_title "$handle") || { printf 'skipped\tnow-unreadable'; return 0; }
  if [ -z "$external" ]; then
    firstmate_title "$title" || { printf 'skipped\tnow-retitled'; return 0; }
  fi
  if keep_listed "$title"; then printf 'skipped\thelper'; return 0; fi
  # A connected terminal must still be rooted at the classified session pid,
  # whether the liveness read said dead or missing: a session that exited may
  # have been replaced by a new one under the same handle.
  local fread connected
  facts=$(fm_backend_orca_terminal_facts "$handle") || { printf 'skipped\tnow-unreadable'; return 0; }
  IFS=$'\x1f' read -r fread connected _ _ pty _ _ <<FACTS
$facts
FACTS
  [ "$fread" = ok ] || { printf 'skipped\tnow-unreadable'; return 0; }
  case "$connected" in
    false) ;;
    true)
      # A lane classified with no session must still have none.
      [ -n "$pid" ] || { printf 'skipped\tnow-connected'; return 0; }
      now=$(fm_backend_orca_session_pid "$pty") || { printf 'skipped\tnow-unreadable'; return 0; }
      [ "$now" = "$pid" ] || { printf 'skipped\tnow-replaced'; return 0; }
      ;;
    *) printf 'skipped\tnow-unreadable'; return 0 ;;
  esac
  # The last read before the close: the classified session, if it still runs,
  # must still hold shells and nothing else. An agent started under the same
  # session pid during the checks above is caught here.
  local absent=0
  rec=0
  recorded_now "$handle" "$path" || rec=$?
  case "$rec" in
    0) printf 'skipped\tnow-recorded'; return 0 ;;
    1) ;;
    *) printf 'skipped\tnow-unreadable-records'; return 0 ;;
  esac
  if [ -n "$external" ] && ! lane_now "$handle" "$path"; then printf 'skipped\tnow-unregistered'; return 0; fi
  if [ -z "$pid" ]; then
    [ "$(fm_backend_orca_agent_state "$handle")" = missing ] || { printf 'skipped\tnow-not-exited'; return 0; }
  else
    fm_backend_orca_pid_absent "$pid" || absent=$?
  fi
  case "$absent" in
    0) ;;
    1)
      local tree
      tree=$(fm_backend_orca_process_tree "$pid") || { printf 'skipped\tnow-unreadable'; return 0; }
      lock_in_tree "$tree" && { printf 'skipped\tnow-main-lock'; return 0; }
      state=$(fm_backend_orca_tree_state "$pid")
      [ "$state" = dead ] || { printf 'skipped\tnow-%s' "$state"; return 0; }
      ;;
    *) printf 'skipped\tnow-unreadable'; return 0 ;;
  esac
  out=$(fm_orca_cli_mutation orca terminal close --terminal "$handle" --json 2>/dev/null) || true
  if printf '%s' "$out" | node -e '
let d; try { d = JSON.parse(require("fs").readFileSync(0, "utf8")); } catch (_) { process.exit(1); }
process.exit(d && d.ok === true ? 0 : 1);'; then
    printf 'closed\t-'
  else
    printf 'failed\torca-close'
  fi
}

proc_identity() {  # <pid> -> start time and command, or nothing when gone
  LC_ALL=C ps -p "$1" -o lstart=,args= 2>/dev/null
}

etime_secs() {  # <[[dd-]hh:]mm:ss> -> seconds, or nothing when malformed
  local e=$1 d=0 h=0 m s rest
  case "$e" in *-*) d=${e%%-*}; e=${e#*-} ;; esac
  case "$e" in
    *:*:*) h=${e%%:*}; rest=${e#*:}; m=${rest%%:*}; s=${rest#*:} ;;
    *:*) m=${e%%:*}; s=${e#*:} ;;
    *) return 0 ;;
  esac
  case "$d$h$m$s" in *[!0-9]*|'') return 0 ;; esac
  printf '%d' $((10#$d * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#$s))
}

# snapshot_identity <pid>: the pid's identity, printed only when the process
# provably started before SNAP_EPOCH, the time taken just before the process
# table it was classified from. A process that started in or after the
# snapshot's second may be a reused pid and prints nothing.
snapshot_identity() {  # <pid>
  local first second et age
  first=$(proc_identity "$1")
  [ -n "$first" ] || return 0
  et=$(LC_ALL=C ps -p "$1" -o etime= 2>/dev/null | tr -d ' ')
  second=$(proc_identity "$1")
  [ "$first" = "$second" ] || return 0
  age=$(etime_secs "$et")
  [ -n "$age" ] || return 0
  [ $(( $(date +%s) - age )) -lt "$SNAP_EPOCH" ] || return 0
  printf '%s' "$first"
}

stop_browser() {  # <root-pid> <identity-file> -> stopped|skipped:<why>|failed:<why>
  local root=$1 file=$2 pid want have sent=0 first pids="" sock_state
  IFS=$'\t' read -r first _ < "$file" 2>/dev/null || first=
  [ "$first" = "$root" ] || { printf 'skipped\tgone'; return 0; }
  # Verify process identities before the socket re-proof so an exited
  # descendant whose pid was reused by an outside client is never treated as
  # part of this browser's own process tree.
  while IFS=$'\t' read -r pid want; do
    [ -n "$pid" ] || continue
    have=$(proc_identity "$pid")
    if [ "$have" != "$want" ]; then
      [ "$pid" = "$root" ] && { printf 'skipped\tchanged'; return 0; }
      continue
    fi
    pids="${pids:+$pids,}$pid"
  done < "$file"
  [ -n "$pids" ] || { printf 'skipped\tchanged'; return 0; }
  scan_browser_sockets
  sock_state=$(classify_node browser-sockets "$pids" 2>/dev/null) || sock_state=socket-unknown
  case "$sock_state" in
    idle) ;;
    client-live) printf 'skipped\tnow-client-live'; return 0 ;;
    *) printf 'skipped\tnow-socket-unknown'; return 0 ;;
  esac
  while IFS=$'\t' read -r pid want; do
    have=$(proc_identity "$pid")
    if [ "$have" != "$want" ]; then
      [ "$sent" -gt 0 ] && continue
      printf 'skipped\tchanged'; return 0
    fi
    kill -TERM "$pid" 2>/dev/null && sent=$((sent + 1))
  done < "$file"
  if [ "$sent" -gt 0 ]; then printf 'stopped\t-'; else printf 'failed\tsignal'; fi
}

CWD_SCAN_OK=0
SOCK_SCAN_OK=0
read_inventory || exit 1

: > "$WORK/exclude.txt"
classify_node terminals > "$WORK/terminals.tsv" || exit 1

declare -i N_REAP=0 N_KEEP=0 N_DONE=0 N_SKIP=0 N_FAIL=0 B_REAP=0 B_KEEP=0 B_DONE=0 B_SKIP=0 B_FAIL=0 N_TOTAL=0 B_TOTAL=0 INV_FAIL=0
: > "$WORK/terminal-verdicts.tsv"
while IFS=$'\t' read -r handle prelim pid path detail; do
  [ -n "$handle" ] || continue
  if [ "$prelim" = candidate ] || [ "$prelim" = external ]; then
    lane='' title=$detail
    if [ "$prelim" = external ]; then lane=$handle; title=${detail#*; }; fi
    if keep_listed "$title"; then
      verdict=$'keep\thelper'
    else
      verdict=$(judge_terminal "$pid" "$detail" "$lane" 3>>"$WORK/exclude.txt")
    fi
  else
    verdict=$'keep\t'"$prelim"
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$verdict" "$handle" "${pid:--}" "$path" "$detail" >> "$WORK/terminal-verdicts.tsv"
done < "$WORK/terminals.tsv"

# classify_browsers: judge browser roots against the current tables and record
# the identity of each reap root's processes that started before that table.
classify_browsers() {
  local bpid bverdict bdesc p id
  if [ "$BROWSERS" = 1 ]; then
    classify_node browsers > "$WORK/browsers.tsv" || return 1
  else
    : > "$WORK/browsers.tsv"
  fi
  while IFS=$'\t' read -r bpid bverdict _ _ bdesc _; do
    [ "$bverdict" = reap ] || continue
    : > "$WORK/browser-$bpid.id"
    for p in ${bdesc//,/ }; do
      id=$(snapshot_identity "$p")
      if [ -n "$id" ]; then
        printf '%s\t%s\n' "$p" "$id" >> "$WORK/browser-$bpid.id"
      fi
    done
  done < "$WORK/browsers.tsv"
  return 0
}

# A dry run judges browsers now, discounting the sessions it would reap. An
# apply judges them after closing terminals, from fresh tables, so a terminal it
# skipped still counts as a live owner.
if [ "$APPLY" = 0 ]; then
  classify_browsers || exit 1
fi

while IFS=$'\t' read -r action class handle pid path detail; do
  N_TOTAL+=1
  if [ "$action" = reap ] && [ "$APPLY" = 1 ]; then
    case "$class" in external-lane*) external=1 ;; *) external= ;; esac
    result=$(close_terminal "$handle" "$path" "$pid" "$external")
    case "$result" in closed*) N_DONE+=1 ;; skipped*) N_SKIP+=1 ;; *) N_FAIL+=1 ;; esac
    action=${result%%$'\t'*}
    why=${result#*$'\t'}
    [ "$why" = - ] || class="$class:$why"
  elif [ "$action" = reap ]; then
    N_REAP+=1
  else
    N_KEEP+=1
  fi
  printf '%s\tterminal\t%s\t%s\t%s\t%s\n' "$action" "$class" "$handle" "$path" "$detail"
done < "$WORK/terminal-verdicts.tsv"

if [ "$APPLY" = 1 ]; then
  : > "$WORK/exclude.txt"
  SNAP_EPOCH=$(date +%s)
  if ! LC_ALL=C ps -axo pid=,ppid=,etime=,args= > "$WORK/ps.txt" 2>/dev/null; then
    echo "error: the process table could not be re-read; no browser was stopped" >&2
    : > "$WORK/browsers.tsv"
    INV_FAIL+=1
  else
    if fm_backend_orca_cwd_scan > "$WORK/cwd.txt"; then CWD_SCAN_OK=1; else CWD_SCAN_OK=0; : > "$WORK/cwd.txt"; fi
    scan_browser_sockets
    classify_browsers || { echo "error: browsers could not be classified; no browser was stopped" >&2; : > "$WORK/browsers.tsv"; INV_FAIL+=1; }
  fi
fi

while IFS=$'\t' read -r bpid bverdict bclass bdir _ bdetail; do
  [ -n "$bpid" ] || continue
  B_TOTAL+=1
  action=$bverdict
  if [ "$bverdict" = reap ] && [ "$APPLY" = 1 ] && [ "$STOP_BROWSERS" = 1 ]; then
    result=$(stop_browser "$bpid" "$WORK/browser-$bpid.id")
    case "$result" in stopped*) B_DONE+=1 ;; skipped*) B_SKIP+=1 ;; *) B_FAIL+=1 ;; esac
    action=${result%%$'\t'*}
    why=${result#*$'\t'}
    [ "$why" = - ] || bclass="$bclass:$why"
  elif [ "$bverdict" = reap ]; then
    B_REAP+=1
  else
    B_KEEP+=1
  fi
  printf '%s\tbrowser\t%s\t%s\t%s\t%s\n' "$action" "$bclass" "$bpid" "$bdir" "$bdetail"
done < "$WORK/browsers.tsv"

if [ "$APPLY" = 1 ]; then
  N_KEEP=$((N_TOTAL - N_DONE - N_SKIP - N_FAIL))
  B_KEEP=$((B_TOTAL - B_DONE - B_SKIP - B_FAIL - B_REAP))
  printf 'summary: mode=apply terminals=%d closed=%d skipped=%d failed=%d keep=%d browsers=%d stopped=%d skipped=%d failed=%d reap=%d keep=%d\n' \
    "$N_TOTAL" "$N_DONE" "$N_SKIP" "$N_FAIL" "$N_KEEP" "$B_TOTAL" "$B_DONE" "$B_SKIP" "$B_FAIL" "$B_REAP" "$B_KEEP"
  [ $((N_FAIL + B_FAIL + INV_FAIL)) -eq 0 ] || exit 3
else
  printf 'summary: mode=dry-run terminals=%d reap=%d keep=%d browsers=%d reap=%d keep=%d\n' \
    "$N_TOTAL" "$N_REAP" "$N_KEEP" "$B_TOTAL" "$B_REAP" "$B_KEEP"
fi
exit 0
