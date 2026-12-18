#!/usr/bin/env bash
# fm-agent-chrome.sh - a Chrome profile that belongs to agents, separate from
# the user's own Chrome profile, and its daily reset.
#
# Usage:
#   fm-agent-chrome.sh start [--headed]
#       (live: FM_AGENT_CHROME_PRODUCTION=1 fm-agent-chrome.sh start)
#       Start one agent Chrome on the agent root with the DevTools protocol on
#       127.0.0.1:<port>, or reuse the one already listening, and print its URL
#       (http://127.0.0.1:<port>). Headless unless --headed. Attach tools to it
#       instead of to the user's Chrome:
#         CHROME_DEVTOOLS_AXI_BROWSER_URL=<url> chrome-devtools-axi ...
#         agent-browser --cdp <port> ...
#       A port answered by a browser that is not on the agent root is refused.
#   fm-agent-chrome.sh reset [--dry-run]
#       Quit every agent browser (see below) and its helpers
#       (TERM, then KILL after the wait), then delete and
#       recreate the agent root. --dry-run prints what it would quit and wipe
#       and changes nothing. The root is never wiped while any process still
#       names it; reset waits for them, up to the wait, without signalling.
#   fm-agent-chrome.sh plist
#       Print a launchd user agent that runs `reset` daily at 04:00 local time,
#       with absolute /bin paths. Installing it is the operator's step:
#         fm-agent-chrome.sh plist > ~/Library/LaunchAgents/com.firstmate.agent-chrome-reset.plist
#         launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.firstmate.agent-chrome-reset.plist
#   fm-agent-chrome.sh --help
#
# The agent root is fixed: $HOME/Library/Application Support/Google/Chrome-Agents.
# It is not configurable, so no setting can point a reset at another directory.
#
# Which processes reset may quit: an agent browser is one that start
# launched. Its first two arguments are exactly `--user-data-dir=<root>` and
# `--fm-agent-chrome=<token>`, where the token is the random value in the root's
# `.fm-agent-chrome` marker; its program, the text before them, is an existing
# executable named like Chrome or Chromium. Its helpers are its children that
# name exactly the root as --user-data-dir. Identity rests on the token, not
# on a path: a browser on another directory, on a path alias of the root, or on
# a directory renamed after launch never carries it. A Chrome on the root that
# start did not launch is never signalled; reset waits for it to exit and
# refuses to wipe while it runs. A failed process read stops the reset.
# Each pid is re-read immediately before it is signalled and skipped unless its
# arguments are unchanged.
# ponytail: macOS has no pidfd, so a pid that exits and is reused between that
# re-read and the signal would be signalled. The re-read requires the root's
# random token, so a reused pid that passes it is itself an agent browser; the
# residual window is the instant between the re-read and kill(2), and macOS
# assigns pids sequentially, so it needs the whole pid space to wrap there.
#
# Root guards (start and reset): $HOME must be absolute; the nearest
# existing ancestor of the root (or the root) must be a real directory that
# equals its own resolved path, so no symlink can send the root elsewhere,
# including into the user's Chrome directory; and the root must be absent,
# empty, or carry the `.fm-agent-chrome` marker that start and reset write,
# which must be a regular file with one link (never a symlink or hard link
# into another directory). A refused root exits 1 without signalling a
# process or modifying the root; an acting command may create its lock parent.
# Acting start and reset hold an exclusive flock(2) on the file
# <agent-root>.lock, beside the wiped root, from root validation through
# launch or wipe; the file is never written or deleted. The kernel releases the lock when the holder exits, however it exits, so a dead
# holder never leaves a lock to reclaim. A symlinked or hard-linked lock is
# refused (see acquire_lock). A
# held lock is waited on for up to FM_AGENT_CHROME_WAIT seconds, then refused.
# The launched Chrome does not inherit the lock. Dry-run and plist do not
# take it.
#
# Live and test modes: `reset` (without --dry-run) and `start` act on real
# processes and the real agent root only when FM_AGENT_CHROME_PRODUCTION=1;
# the launchd job sets it. Without it they run only in test mode, which needs
# FM_AGENT_CHROME_TEST_ROOT set, the agent root inside it, and the process
# listing and the kill step both injected (FM_AGENT_CHROME_PS and
# FM_AGENT_CHROME_KILL), so a test can never read the live process table to
# choose a target or signal a real process; anything else is refused. Live
# mode ignores every injection. `reset --dry-run` and `plist` neither signal
# nor write and run in either mode.
#
# Environment:
#   FM_AGENT_CHROME_PRODUCTION  1 to act on real processes and the real root
#   FM_AGENT_CHROME_PORT        DevTools port for start (default: 9333)
#   FM_AGENT_CHROME_BIN         Chrome executable for start
#                               (default: /Applications/Google Chrome.app/Contents/MacOS/Google Chrome)
#   FM_AGENT_CHROME_WAIT        seconds reset waits after TERM before KILL (default: 10)
# Test mode only:
#   FM_AGENT_CHROME_TEST_ROOT   directory the agent root must sit inside
#   FM_AGENT_CHROME_PS          process listing (ps-compatible)
#   FM_AGENT_CHROME_KILL        kill step (kill-compatible: -<SIGNAL> <pid>)
#   FM_AGENT_CHROME_LSOF        port listener lookup (lsof-compatible)
#   FM_AGENT_CHROME_CURL        port probe (curl-compatible)
#
# Exit: 0 success, 1 refused or failed, 2 usage.
SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-bash-compat-lib.sh
. "$SCRIPT_DIR/fm-bash-compat-lib.sh"
set -u

usage() {
  cat <<'EOF'
usage: fm-agent-chrome.sh start [--headed]
       fm-agent-chrome.sh reset [--dry-run]
       fm-agent-chrome.sh plist
       fm-agent-chrome.sh --help
EOF
}

die() {
  printf 'fm-agent-chrome: %s\n' "$1" >&2
  exit 1
}

AGENT_ROOT="$HOME/Library/Application Support/Google/Chrome-Agents"
PORT=${FM_AGENT_CHROME_PORT:-9333}
CHROME_BIN=${FM_AGENT_CHROME_BIN:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}
WAIT=${FM_AGENT_CHROME_WAIT:-10}
PRODUCTION=${FM_AGENT_CHROME_PRODUCTION:-0}
if [ "$PRODUCTION" = 1 ]; then
  CURL=/usr/bin/curl LSOF=/usr/sbin/lsof PS=/bin/ps KILL=/bin/kill
else
  CURL=${FM_AGENT_CHROME_CURL:-/usr/bin/curl}
  LSOF=${FM_AGENT_CHROME_LSOF:-/usr/sbin/lsof}
  PS=${FM_AGENT_CHROME_PS:-/bin/ps}
  KILL=${FM_AGENT_CHROME_KILL:-}
fi
MARKER=.fm-agent-chrome
LOCK="$AGENT_ROOT.lock"

# require_mode: allow an acting command only in live mode or in a complete
# test mode (see the header).
require_mode() {
  local test_root cmd
  # acquire_lock changes the working directory, so every command must be absolute.
  for cmd in "$CHROME_BIN" "$CURL" "$LSOF" "$PS" "$KILL"; do
    case "$cmd" in
      '' | /*) ;;
      *) die "refusing: command path '$cmd' must be absolute" ;;
    esac
  done
  [ "$PRODUCTION" = 1 ] && return 0
  [ "$PRODUCTION" = 0 ] || die "refusing: FM_AGENT_CHROME_PRODUCTION must be 1 or unset"
  test_root=${FM_AGENT_CHROME_TEST_ROOT:-}
  [ -n "$test_root" ] || die "refusing: set FM_AGENT_CHROME_PRODUCTION=1 to act on the real agent Chrome"
  case "$AGENT_ROOT/" in
    "${test_root%/}/"*) ;;
    *) die "refusing: test mode needs the agent root inside $test_root" ;;
  esac
  [ -n "${FM_AGENT_CHROME_PS:-}" ] && [ -n "${FM_AGENT_CHROME_KILL:-}" ] ||
    die "refusing: test mode needs FM_AGENT_CHROME_PS and FM_AGENT_CHROME_KILL injected"
}

check_path() {
  local path=$1 probe=$1 resolved
  case "$path" in
    /*) ;;
    *) die "refusing root '$path': HOME is not an absolute path" ;;
  esac
  # Resolve the nearest existing ancestor (or the root itself) and require it
  # to be its own physical path, so no symlink anywhere on the way can send
  # the root into the user's Chrome directory or anywhere else.
  while [ ! -e "$probe" ] && [ ! -L "$probe" ]; do
    probe=${probe%/*}
    [ -n "$probe" ] || probe=/
  done
  resolved=$(CDPATH='' cd -P -- "$probe" && pwd -P) || die "refusing root '$path': cannot resolve '$probe'"
  [ "$resolved" = "$probe" ] || die "refusing root '$path': '$probe' resolves through a symlink to '$resolved'"
}

check_root() {
  local root=$AGENT_ROOT
  check_path "$root"
  [ ! -e "$root/$MARKER" ] || [ -n "$(/usr/bin/find "$root/$MARKER" -prune -type f -links 1)" ] ||
    die "refusing root '$root': its $MARKER marker is not a regular file with one link (a symlink is not)"
  if [ -e "$root" ]; then
    [ -f "$root/$MARKER" ] || [ -z "$(/bin/ls -A "$root")" ] ||
      die "refusing root '$root': not empty and has no $MARKER marker"
  fi
}

# Takes the lock on fd 9, which this shell keeps open until it exits; perl
# only performs checks and the flock(2) on that shared open file description.
# The lock file is created with O_NOFOLLOW|O_EXCL, opened read-only, and never
# written, so no symlink or hard link at its path can change another file. The
# open descriptor must be the same single-link regular file the path names
# without following a symlink, before and after flock(2), so a path swapped
# around the open or the lock is refused. All of it happens by relative name
# inside the lock's parent, pinned as the working directory after it is shown
# to be its own physical path, so no parent swap can redirect it.
acquire_lock() {
  local dir=${LOCK%/*} name=${LOCK##*/}
  check_path "$dir"
  /bin/mkdir -p "$dir" || die "could not create the agent Chrome lock parent"
  # Pin the parent as the working directory once it is proven to be its own
  # physical path; every lock operation below is relative to that pinned
  # directory, so a later swap of any parent path cannot redirect it.
  CDPATH='' cd -P -- "$dir" 2>/dev/null && [ "$(pwd -P)" = "$dir" ] ||
    die "refusing agent Chrome lock parent '$dir': it does not resolve to itself"
  /usr/bin/perl -MFcntl -e 'sysopen(my $f, $ARGV[0], O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or $!{EEXIST} or exit 1' "$name" ||
    die "could not create the agent Chrome lock at $LOCK"
  # Checked before the open too, so a symlink to a FIFO cannot block it.
  [ -f "$name" ] && [ ! -L "$name" ] || die "refusing agent Chrome lock at $LOCK: not a regular file"
  exec 9<"$name" || die "could not open the agent Chrome lock at $LOCK"
  /usr/bin/perl -MFcntl=:flock -e '
    open(my $f, "<&=", 9) or exit 2;
    sub same { my @fd = stat($f) or return 0; my @path = lstat($ARGV[0]) or return 0;
      -f _ && $fd[0] == $path[0] && $fd[1] == $path[1] && $fd[3] == 1 }
    same() or exit 2;
    my $wait = $ARGV[1];
    until (flock($f, LOCK_EX | LOCK_NB)) { exit 1 if $wait-- <= 0; sleep 1 }
    same() or exit 2;
  ' "$name" "$WAIT"
  case $? in
    0) ;;
    1) die "agent Chrome lock at $LOCK is held by another start or reset; refusing" ;;
    *) die "refusing agent Chrome lock at $LOCK: not the single-link regular file its path names" ;;
  esac
}

# make_root: create the root and give it a token unless it already has one.
make_root() {
  /bin/mkdir -p "$AGENT_ROOT" || die "could not create $AGENT_ROOT"
  [ -s "$AGENT_ROOT/$MARKER" ] && return 0
  /usr/bin/od -An -tx1 -N16 /dev/urandom | /usr/bin/tr -d ' \n' > "$AGENT_ROOT/$MARKER" &&
    [ -s "$AGENT_ROOT/$MARKER" ] || die "could not write the token in $AGENT_ROOT"
}

# names_root <args>: 0 when the argument text names exactly the root as a
# --user-data-dir, as a whole word.
names_root() {
  case "$1" in
    *" --user-data-dir=$AGENT_ROOT" | *" --user-data-dir=$AGENT_ROOT "*) return 0 ;;
  esac
  return 1
}

# Print "<pid> <args>" for each agent browser and each of its helpers. An agent browser is launched by start as
# "<chrome> --user-data-dir=<root> --fm-agent-chrome=<token> ...", so it
# carries the root's current token; a helper is a child of one that also
# names the root.
agent_chrome_pids() {
  local table token pid ppid args before mains=' '
  table=$("$PS" -axww -o pid= -o ppid= -o args=) || die "could not read the process table"
  [ -n "$table" ] || die "the process table read empty"
  token=$(/bin/cat "$AGENT_ROOT/$MARKER" 2>/dev/null)
  [ -n "$token" ] || return 0
  while read -r pid ppid args; do
    case "$args" in
      *" --user-data-dir=$AGENT_ROOT --fm-agent-chrome=$token" | *" --user-data-dir=$AGENT_ROOT --fm-agent-chrome=$token "*) ;;
      *) continue ;;
    esac
    before=${args%%" --user-data-dir=$AGENT_ROOT --fm-agent-chrome=$token"*}
    case "${before##*/}" in
      *Chrome* | *Chromium* | *chrome* | *chromium*) ;;
      *) continue ;;
    esac
    [ -f "$before" ] && [ -x "$before" ] || continue
    mains="$mains$pid "
    printf '%s %s\n' "$pid" "$args"
  done <<<"$table"
  [ "$mains" != ' ' ] || return 0
  while read -r pid ppid args; do
    case "$mains" in
      *" $ppid "*) names_root " $args" && printf '%s %s\n' "$pid" "$args" ;;
    esac
  done <<<"$table"
}

# signal_if_same <signal> <pid> <args>: signal pid only while its arguments
# still read exactly as when it was selected.
signal_if_same() {
  [ "$("$PS" -ww -o args= -p "$2" 2>/dev/null)" = "$3" ] || return 1
  "$KILL" -"$1" "$2" 2>/dev/null
}

# 0 when any process argument list names the root as a --user-data-dir.
# Read-only: used only to wait, never to choose what to signal.
root_named() {
  local table pid ppid args excluded=${1:-' '}
  table=$("$PS" -axww -o pid= -o ppid= -o args=) || die "could not read the process table"
  while read -r pid ppid args; do
    case "$excluded" in
      *" $pid "*) continue ;;
    esac
    case " $args" in
      *" --user-data-dir=$AGENT_ROOT" | *" --user-data-dir=$AGENT_ROOT "* | *" --user-data-dir=$AGENT_ROOT/"*) return 0 ;;
    esac
  done <<<"$table"
  return 1
}

cmd_reset() {
  local dry=0 targets initial_targets pid rest i selected=' '
  case "${1:-}" in
    '') ;;
    --dry-run) dry=1 ;;
    *) usage >&2; exit 2 ;;
  esac
  if [ "$dry" != 1 ]; then
    require_mode
    acquire_lock
  fi
  check_root
  targets=$(agent_chrome_pids) || exit 1
  if [ "$dry" = 1 ]; then
    while read -r pid rest; do
      [ -n "$pid" ] || continue
      printf 'would quit pid %s: %s\n' "$pid" "$rest"
      selected="$selected$pid "
    done <<<"$targets"
    if root_named "$selected"; then
      printf 'would refuse to wipe %s: another process still names it\n' "$AGENT_ROOT"
      return 0
    fi
    printf 'would wipe %s\n' "$AGENT_ROOT"
    return 0
  fi
  if [ -n "$targets" ]; then
    initial_targets=$targets
    while read -r pid rest; do
      signal_if_same TERM "$pid" "$rest" && printf 'quit pid %s: %s\n' "$pid" "$rest"
    done <<<"$targets"
    i=0
    while [ "$i" -lt "$WAIT" ]; do
      targets=$(agent_chrome_pids) || exit 1
      [ -n "$targets" ] || break
      /bin/sleep 1
      i=$((i + 1))
    done
    while read -r pid rest; do
      [ -n "$pid" ] || continue
      signal_if_same KILL "$pid" "$rest" && printf 'kill pid %s\n' "$pid"
    done <<<"$initial_targets"
    /bin/sleep 1
    targets=$(agent_chrome_pids) || exit 1
    [ -z "$targets" ] || die "an agent Chrome survived KILL; not wiping $AGENT_ROOT"
  fi
  # Helpers orphaned by their browser's exit still name the root while they
  # wind down. Wait for every process that names it, signalling none of them.
  i=0
  while root_named; do
    [ "$i" -lt "$WAIT" ] || die "a process still names $AGENT_ROOT; not wiping it"
    /bin/sleep 1
    i=$((i + 1))
  done
  /bin/rm -rf "$AGENT_ROOT" || die "could not remove $AGENT_ROOT"
  make_root
  printf 'wiped %s\n' "$AGENT_ROOT"
}

# 0 when the process listening on $PORT is an agent browser launched with
# that port.
port_is_agent() {
  local listeners mains pid
  listeners=$("$LSOF" -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null) || return 1
  mains=$(agent_chrome_pids) || exit 1
  [ -n "$listeners" ] || return 1
  for pid in $listeners; do
    printf '%s\n' "$mains" | /usr/bin/grep -Eq -- "^$pid .* --remote-debugging-port=$PORT( |\$)" || return 1
  done
}

cmd_start() {
  local headless=--headless=new url i
  case "${1:-}" in
    '') ;;
    --headed) headless= ;;
    *) usage >&2; exit 2 ;;
  esac
  require_mode
  acquire_lock
  check_root
  url="http://127.0.0.1:$PORT"
  if "$CURL" -sf -m 2 "$url/json/version" >/dev/null 2>&1; then
    if port_is_agent; then
      printf '%s\n' "$url"
      return 0
    fi
    die "port $PORT answers but is not an agent Chrome on $AGENT_ROOT; set FM_AGENT_CHROME_PORT"
  fi
  make_root
  # shellcheck disable=SC2086 # $headless is one flag or empty
  nohup "$CHROME_BIN" "--user-data-dir=$AGENT_ROOT" "--fm-agent-chrome=$(/bin/cat "$AGENT_ROOT/$MARKER")" "--remote-debugging-port=$PORT" \
    --remote-debugging-address=127.0.0.1 --no-first-run --no-default-browser-check \
    $headless about:blank >/dev/null 2>&1 9>&- &
  i=0
  while [ "$i" -lt 30 ]; do
    if "$CURL" -sf -m 2 "$url/json/version" >/dev/null 2>&1; then
      port_is_agent || die "port $PORT answered but not from the agent Chrome on $AGENT_ROOT"
      printf '%s\n' "$url"
      return 0
    fi
    /bin/sleep 0.5
    i=$((i + 1))
  done
  die "agent Chrome did not answer on $url"
}

xml_escape() {
  local s=$1
  s=${s//&/&amp;}
  s=${s//</&lt;}
  s=${s//>/&gt;}
  printf '%s' "$s"
}

cmd_plist() {
  local self="$SCRIPT_DIR/fm-agent-chrome.sh"
  check_root
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.firstmate.agent-chrome-reset</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>/usr/bin:/bin:/usr/sbin:/sbin</string>
		<key>FM_AGENT_CHROME_PRODUCTION</key>
		<string>1</string>
	</dict>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
		<string>$(xml_escape "$self")</string>
		<string>reset</string>
	</array>
	<key>StartCalendarInterval</key>
	<dict>
		<key>Hour</key>
		<integer>4</integer>
		<key>Minute</key>
		<integer>0</integer>
	</dict>
	<key>StandardOutPath</key>
	<string>$(xml_escape "$HOME/Library/Logs/firstmate-agent-chrome-reset.log")</string>
	<key>StandardErrorPath</key>
	<string>$(xml_escape "$HOME/Library/Logs/firstmate-agent-chrome-reset.log")</string>
</dict>
</plist>
EOF
}

case "${1:-}" in
  start) shift; cmd_start "$@" ;;
  reset) shift; cmd_reset "$@" ;;
  plist) shift; [ "$#" -eq 0 ] || { usage >&2; exit 2; }; cmd_plist ;;
  -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
