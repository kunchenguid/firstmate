#!/usr/bin/env bash
# Behavioral coverage for bin/fm-agent-chrome.sh: the daily reset quits only
# browsers start launched (by their root token) and their helpers, never one
# on the user's profile, another directory, or a path alias; it refuses to
# wipe while anything else names the root; the root guards refuse every path
# that can reach another directory; acting commands refuse outside live or a
# complete test mode; the launchd plist runs live at 04:00 with absolute /bin
# paths; and start launches and reuses only a tokened agent browser.
#
# The script under test reads only a fake process listing that prints a
# fixture table and signals only through a fake kill that records each signal
# and edits that table; lsof, curl and the Chrome executable are fakes too, so
# no real process is started or signalled. Every fixture pid is above any real
# pid (macOS stays below 100000, Linux pid_max is at most 4194304), so even a
# script that wrongly reached the real kill could not name a live process. HOME is a temp directory, so the user's
# Chrome directory the guards protect is a fixture as well.
# Optional arguments select test functions; no arguments run the full suite.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-agentprofile) || { echo "not ok - could not create the fixture root" >&2; exit 1; }
case "$TMP_ROOT" in
  /?*/?*) [ -d "$TMP_ROOT" ] || { echo "not ok - fixture root $TMP_ROOT is not a directory" >&2; exit 1; } ;;
  *) echo "not ok - unusable fixture root '$TMP_ROOT'" >&2; exit 1 ;;
esac
SCRIPT="$ROOT/bin/fm-agent-chrome.sh"
H="$TMP_ROOT/home"
GOOGLE="$H/Library/Application Support/Google"
PERSONAL="$GOOGLE/Chrome"
AGENT="$GOOGLE/Chrome-Agents"
APP="$TMP_ROOT/Fake Chrome.app/Contents/MacOS"
CHROME="$APP/Google Chrome"
TABLE="$TMP_ROOT/ps-table"    # "<pid> <ppid> <args>" rows
SIGNALS="$TMP_ROOT/signals"   # "<SIGNAL> <pid>" per kill
STUBBORN="$TMP_ROOT/stubborn" # pids that ignore TERM
REREAD="$TMP_ROOT/reread"     # "<pid> <args>" rows a per-pid read returns instead
mkdir -p "$PERSONAL" "$AGENT" "$APP"
echo keep > "$PERSONAL/sentinel"
# The program a browser row names must exist and be executable; it never runs.
for f in "$CHROME" "$APP/Google Chrome Helper" "$TMP_ROOT/not-a-browser"; do
  printf '#!/bin/sh\nexit 0\n' > "$f"
  chmod +x "$f"
done

# Fake ps: a table read prints the fixture; a per-pid args read prints the
# override row when one exists, else that pid's table row.
cat > "$TMP_ROOT/ps" <<'SH'
#!/bin/bash
pid=
want_ppid=0
want_pid=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    -p) pid=$2; shift ;;
    ppid=) want_ppid=1 ;;
    pid=) want_pid=1 ;;
  esac
  shift
done
if [ -n "$pid" ]; then
  if [ "$want_pid" = 1 ]; then
    awk -v p="$pid" '$1 == p { print $1; exit }' "$FAKE_TABLE"
    exit 0
  fi
  row=$(awk -v p="$pid" '$1 == p { $1 = ""; sub(/^ /, ""); print; exit }' "$FAKE_REREAD" 2>/dev/null)
  [ -n "$row" ] || row=$(awk -v p="$pid" '$1 == p { $1 = ""; $2 = ""; sub(/^  /, ""); print; exit }' "$FAKE_TABLE")
  [ -n "$row" ] && printf '%s\n' "$row"
  exit 0
fi
[ "${FAKE_PS_FAIL:-0}" = 1 ] && { echo "ps: Operation not permitted" >&2; exit 1; }
printf '5000001 5000000 /sbin/launchd\n'
if [ "$want_ppid" = 1 ]; then cat "$FAKE_TABLE"; else awk '{ $1 = ""; $2 = ""; sub(/^  /, ""); print }' "$FAKE_TABLE"; fi
SH
# Fake kill: record the signal; TERM ends a pid unless it is stubborn, KILL
# always ends it. Ending a pid removes its row, as a real exit would.
cat > "$TMP_ROOT/kill" <<'SH'
#!/bin/bash
sig=${1#-}
pid=$2
printf '%s %s\n' "$sig" "$pid" >> "$FAKE_SIGNALS"
if [ "$sig" = KILL ] || ! grep -qx "$pid" "$FAKE_STUBBORN" 2>/dev/null; then
  awk -v p="$pid" '$1 != p' "$FAKE_TABLE" > "$FAKE_TABLE.new" && mv "$FAKE_TABLE.new" "$FAKE_TABLE"
fi
SH
chmod +x "$TMP_ROOT/ps" "$TMP_ROOT/kill"
export FM_AGENT_CHROME_TEST_ROOT="$TMP_ROOT" FM_AGENT_CHROME_PS="$TMP_ROOT/ps" FM_AGENT_CHROME_KILL="$TMP_ROOT/kill" \
  FAKE_TABLE="$TABLE" FAKE_SIGNALS="$SIGNALS" FAKE_STUBBORN="$STUBBORN" FAKE_REREAD="$REREAD" \
  FM_AGENT_CHROME_WAIT=1
unset FM_AGENT_CHROME_PRODUCTION
OUT=
RC=0

run() {
  RC=0
  OUT=$(HOME="$H" "$SCRIPT" "$@" 2>&1) || RC=$?
}

fresh() {
  : > "$TABLE"
  : > "$SIGNALS"
  : > "$STUBBORN"
  : > "$REREAD"
  rm -rf "$AGENT" "$AGENT.lock"
  mkdir -p "$AGENT"
  printf 'testtoken' > "$AGENT/.fm-agent-chrome"
}

row() { printf '%s\n' "$*" >> "$TABLE"; }

signalled() { grep -q " $1\$" "$SIGNALS"; }

test_help_and_usage() {
  run --help
  assert_equals 0 "$RC" "--help exits 0"
  assert_contains "$OUT" "fm-agent-chrome.sh reset [--dry-run]" "--help prints the usage"
  run bogus
  assert_equals 2 "$RC" "an unknown command exits 2"
  pass "help and usage"
}

test_reset_quits_only_agent_browsers() {
  local p
  fresh
  row "5000101 5000001 $CHROME --user-data-dir=$AGENT --fm-agent-chrome=testtoken --remote-debugging-port=1"
  row "5000102 5000101 $APP/Google Chrome Helper --type=renderer --user-data-dir=$AGENT"
  row "5000103 5000101 $CHROME --no-first-run"
  row "5000201 5000001 $CHROME"
  row "5000202 5000001 $CHROME --user-data-dir=$PERSONAL"
  row "5000203 5000001 $CHROME --no-first-run"
  : > "$AGENT/Local State"
  : > "$PERSONAL/Local State"

  run reset --dry-run
  assert_equals 0 "$RC" "dry-run exits 0"
  assert_contains "$OUT" "would quit pid 5000101:" "dry-run names the agent browser"
  assert_contains "$OUT" "would quit pid 5000102:" "dry-run names its helper"
  for p in 5000103 5000201 5000202 5000203; do
    assert_not_contains "$OUT" "pid $p:" "dry-run never names non-agent pid $p"
  done
  assert_contains "$OUT" "would wipe $AGENT" "dry-run names the wipe"
  assert_equals "" "$(cat "$SIGNALS")" "dry-run signals nothing"
  assert_present "$AGENT/Local State" "dry-run leaves the agent root intact"

  run reset
  assert_equals 0 "$RC" "reset exits 0"
  signalled 5000101 || fail "reset signalled the agent browser"
  signalled 5000102 || fail "reset signalled its helper"
  for p in 5000103 5000201 5000202 5000203; do
    signalled "$p" && fail "reset signalled non-agent pid $p"
  done
  assert_absent "$AGENT/Local State" "reset wiped the agent root"
  assert_not_equals "testtoken" "$(cat "$AGENT/.fm-agent-chrome")" "reset gave the recreated root a new token"
  assert_present "$PERSONAL/Local State" "reset never touched the user's Chrome directory"
  pass "reset quits only the agent browser and its helpers"
}

test_reset_never_selects_look_alikes() {
  local p
  fresh
  # Each row names the agent root but is not a browser start launched.
  row "5000301 5000001 $CHROME --user-data-dir=$AGENT --fm-agent-chrome=wrong"
  row "5000302 5000001 $CHROME --user-data-dir=$AGENT/../Chrome --fm-agent-chrome=testtoken"
  row "5000303 5000001 $CHROME --user-data-dir=$AGENT other --fm-agent-chrome=testtoken"
  row "5000304 5000001 $TMP_ROOT/not-a-browser --user-data-dir=$AGENT --fm-agent-chrome=testtoken"
  row "5000305 5000001 $CHROME https://x/Chrome --user-data-dir=$AGENT --fm-agent-chrome=testtoken"
  row "5000306 5000001 $CHROME --user-data-dir=$AGENT"
  : > "$AGENT/Local State"
  run reset
  assert_equals 1 "$RC" "reset refuses to wipe while another process names the root"
  assert_contains "$OUT" "still names" "the refusal says why"
  for p in 5000301 5000302 5000303 5000304 5000305 5000306; do
    signalled "$p" && fail "reset signalled look-alike pid $p"
  done
  assert_present "$AGENT/Local State" "a refused wipe leaves the root intact"
  pass "reset never selects a look-alike and never wipes under one"
}

test_dry_run_reports_refusal_for_unselected_root_process() {
  fresh
  row "5000311 5000001 $CHROME --user-data-dir=$AGENT --fm-agent-chrome=testtoken"
  row "5000312 5000311 $APP/Google Chrome Helper --type=renderer --user-data-dir=$AGENT"
  row "5000313 5000001 $CHROME --user-data-dir=$AGENT --fm-agent-chrome=other"
  : > "$AGENT/keep"
  run reset --dry-run
  assert_equals 0 "$RC" "dry-run reports the expected reset outcome"
  assert_contains "$OUT" "would quit pid 5000311:" "dry-run lists the selected browser"
  assert_contains "$OUT" "would quit pid 5000312:" "dry-run lists the selected helper"
  assert_not_contains "$OUT" "would quit pid 5000313:" "dry-run does not select the other browser"
  assert_contains "$OUT" "would refuse to wipe $AGENT" "dry-run reports the acting reset refusal"
  assert_not_contains "$OUT" "would wipe $AGENT" "dry-run does not promise a wipe"
  assert_equals "" "$(cat "$SIGNALS")" "dry-run signals nothing"
  assert_present "$AGENT/keep" "dry-run preserves the agent root"
  pass "dry-run reports a refusal when an unselected process names the root"
}

# A lock holder is this suite's own perl child: it takes the flock and exits by itself once the stop file appears. It is never
# signalled.
hold_lock() {
  rm -f "$TMP_ROOT/held" "$TMP_ROOT/stop"
  /usr/bin/perl -MFcntl=:flock -e '
    open(my $f, "<", $ARGV[0]) or die; flock($f, LOCK_EX) or die;
    open(my $r, ">", $ARGV[1]) or die; close $r;
    for (1 .. 300) { last if -e $ARGV[2]; select(undef, undef, undef, 0.1) }
  ' "$AGENT.lock" "$TMP_ROOT/held" "$TMP_ROOT/stop" &
  HOLDER=$!
  for _ in $(seq 1 100); do [ -e "$TMP_ROOT/held" ] && return 0; sleep 0.1; done
  fail "lock holder never took the lock"
}

release_holder() {
  : > "$TMP_ROOT/stop"
  wait "$HOLDER"
}

test_live_lock_holder_blocks_acting_commands() {
  fresh
  : > "$AGENT/keep"
  : > "$AGENT.lock"
  hold_lock
  run reset
  assert_equals 1 "$RC" "reset refuses while another caller holds the lock"
  assert_contains "$OUT" "held by another" "reset says the lock is held"
  assert_present "$AGENT/keep" "reset preserves the agent root"
  run start
  assert_equals 1 "$RC" "start refuses while another caller holds the lock"
  assert_contains "$OUT" "held by another" "start says the lock is held"
  run reset --dry-run
  assert_equals 0 "$RC" "dry-run ignores the acting lock"
  release_holder
  assert_equals "" "$(cat "$SIGNALS")" "a held lock causes no signals"
  run reset
  assert_equals 0 "$RC" "reset proceeds once the holder has exited"
  assert_absent "$AGENT/keep" "reset wipes after taking the released lock"
  pass "a held lock blocks start and reset, and its release lets them proceed"
}

test_dead_holder_leaves_no_lock() {
  fresh
  printf '5000902\n' > "$AGENT.lock"
  : > "$AGENT/keep"
  run reset
  assert_equals 0 "$RC" "a lock file naming a dead pid does not block reset"
  assert_absent "$AGENT/keep" "reset wipes"
  assert_present "$AGENT.lock" "the lock file is never deleted"
  rm -f "$AGENT.lock"
  : > "$AGENT/keep"
  ln -s "$PERSONAL/sentinel" "$AGENT.lock"
  run reset
  assert_equals 1 "$RC" "reset refuses a symlinked lock file"
  assert_equals "keep" "$(cat "$PERSONAL/sentinel")" "the symlink target is untouched"
  rm -f "$AGENT.lock"
  ln "$PERSONAL/sentinel" "$AGENT.lock"
  run reset
  assert_equals 1 "$RC" "reset refuses a hard-linked lock file"
  assert_present "$AGENT/keep" "a refused lock wipes nothing"
  assert_equals "keep" "$(cat "$PERSONAL/sentinel")" "the hard-link target is untouched"
  rm -f "$AGENT.lock"
  pass "a dead holder leaves nothing to reclaim; a symlinked or hard-linked lock is refused"
}

test_reset_kills_a_browser_that_ignores_term() {
  fresh
  row "5000401 5000001 $CHROME --user-data-dir=$AGENT --fm-agent-chrome=testtoken"
  echo 5000401 > "$STUBBORN"
  run reset
  assert_equals 0 "$RC" "reset exits 0 after escalating"
  assert_equals "TERM 5000401"$'\n'"KILL 5000401" "$(cat "$SIGNALS")" "reset sends TERM, then KILL"
  pass "reset escalates to KILL after the wait"
}

test_reset_kills_a_selected_helper_after_its_browser_exits() {
  fresh
  row "5000402 5000001 $CHROME --user-data-dir=$AGENT --fm-agent-chrome=testtoken"
  row "5000403 5000402 $APP/Google Chrome Helper --type=renderer --user-data-dir=$AGENT"
  printf '5000403\n' > "$STUBBORN"
  : > "$AGENT/keep"
  run reset
  assert_equals 0 "$RC" "reset succeeds after the browser exits before its helper"
  assert_equals "TERM 5000402"$'\n'"TERM 5000403"$'\n'"KILL 5000403" "$(cat "$SIGNALS")" "reset escalates only the surviving helper"
  assert_absent "$AGENT/keep" "reset wipes after the selected helper exits"
  pass "reset kills a selected helper orphaned by its browser exit"
}

test_reset_skips_a_pid_whose_arguments_changed() {
  fresh
  row "5000501 5000001 $CHROME --user-data-dir=$AGENT --fm-agent-chrome=testtoken"
  # The per-pid re-read shows other arguments, as after pid reuse.
  echo "5000501 $CHROME --no-first-run" > "$REREAD"
  run reset
  assert_equals 1 "$RC" "reset refuses to wipe while the selected entry remains"
  assert_equals "" "$(cat "$SIGNALS")" "reset never signals a pid whose arguments changed"
  pass "reset skips a pid whose arguments changed since selection"
}

test_reset_stops_when_ps_fails() {
  fresh
  row "5000601 5000001 $CHROME --user-data-dir=$AGENT --fm-agent-chrome=testtoken"
  : > "$AGENT/keep"
  RC=0
  OUT=$(HOME="$H" FAKE_PS_FAIL=1 "$SCRIPT" reset 2>&1) || RC=$?
  assert_equals 1 "$RC" "reset stops when the process table cannot be read"
  assert_contains "$OUT" "could not read the process table" "the stop names the cause"
  assert_present "$AGENT/keep" "a failed process read never wipes the root"
  assert_equals "" "$(cat "$SIGNALS")" "a failed process read signals nothing"
  pass "reset stops when the process table cannot be read"
}

test_acting_commands_need_live_or_test_mode() {
  local cmd
  fresh
  : > "$AGENT/keep"
  for cmd in reset start; do
    RC=0
    OUT=$(env -u FM_AGENT_CHROME_TEST_ROOT HOME="$H" "$SCRIPT" "$cmd" 2>&1) || RC=$?
    assert_equals 1 "$RC" "$cmd refuses without FM_AGENT_CHROME_PRODUCTION or a test root"
    assert_contains "$OUT" "FM_AGENT_CHROME_PRODUCTION=1" "$cmd names the live flag"
    RC=0
    OUT=$(FM_AGENT_CHROME_TEST_ROOT="$TMP_ROOT/elsewhere" HOME="$H" "$SCRIPT" "$cmd" 2>&1) || RC=$?
    assert_equals 1 "$RC" "$cmd refuses a root outside the test root"
    RC=0
    OUT=$(env -u FM_AGENT_CHROME_KILL HOME="$H" "$SCRIPT" "$cmd" 2>&1) || RC=$?
    assert_equals 1 "$RC" "$cmd refuses test mode without an injected kill"
    RC=0
    OUT=$(env -u FM_AGENT_CHROME_PS HOME="$H" "$SCRIPT" "$cmd" 2>&1) || RC=$?
    assert_equals 1 "$RC" "$cmd refuses test mode without an injected process listing"
  done
  RC=0
  OUT=$(FM_AGENT_CHROME_PRODUCTION=yes HOME="$H" "$SCRIPT" reset 2>&1) || RC=$?
  assert_equals 1 "$RC" "reset refuses a malformed live flag"
  assert_present "$AGENT/keep" "a refused command never wipes"
  assert_equals "" "$(cat "$SIGNALS")" "a refused command signals nothing"
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_BIN=./chrome "$SCRIPT" start 2>&1) || RC=$?
  assert_equals 1 "$RC" "start refuses a relative Chrome path"
  assert_contains "$OUT" "must be absolute" "the refusal names the relative path"
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_KILL=kill "$SCRIPT" reset 2>&1) || RC=$?
  assert_equals 1 "$RC" "reset refuses a relative injected kill"
  pass "acting commands run only live or in a complete test mode"
}

# refuse_home <home> <what>: reset and start under that HOME refuse.
refuse_home() {
  RC=0
  OUT=$(HOME="$1" "$SCRIPT" reset 2>&1) || RC=$?
  assert_equals 1 "$RC" "reset refuses when $2"
  assert_contains "$OUT" "refusing" "the refusal names itself when $2"
  RC=0
  OUT=$(HOME="$1" FM_AGENT_CHROME_BIN="$TMP_ROOT/must-not-run" "$SCRIPT" start 2>&1) || RC=$?
  assert_equals 1 "$RC" "start refuses when $2"
}

test_root_guards() {
  local g="$TMP_ROOT/guards"
  fresh
  mkdir -p "$g/link-google/Library/Application Support" "$g/link-agents/Library/Application Support/Google" \
    "$g/link-library" "$g/unmarked/Library/Application Support/Google/Chrome-Agents" "$g/elsewhere/Library"
  ln -s "$PERSONAL" "$g/link-google/Library/Application Support/Google"
  ln -s "$PERSONAL" "$g/link-agents/Library/Application Support/Google/Chrome-Agents"
  ln -s "$PERSONAL" "$g/link-library/Library"
  ln -s "$g/elsewhere" "$g/homelink"
  echo mine > "$g/unmarked/Library/Application Support/Google/Chrome-Agents/file"
  mkdir -p "$g/marklink/Library/Application Support/Google/Chrome-Agents"
  : > "$PERSONAL/empty-file"
  ln -s "$PERSONAL/empty-file" "$g/marklink/Library/Application Support/Google/Chrome-Agents/.fm-agent-chrome"
  refuse_home "relative/home" "HOME is relative"
  refuse_home "$H/../home" "HOME has a .. component"
  refuse_home "$g/link-google" "the root's parent is a symlink into the user's Chrome directory"
  refuse_home "$g/link-agents" "the root itself is a symlink to the user's Chrome directory"
  refuse_home "$g/link-library" "a symlink sits above a missing parent"
  refuse_home "$g/homelink" "a symlink sits above the nearest existing directory"
  refuse_home "$g/unmarked" "the root is an unmarked non-empty directory"
  refuse_home "$g/marklink" "the marker is a symlink"
  mkdir -p "$g/markhard/Library/Application Support/Google/Chrome-Agents"
  ln "$PERSONAL/empty-file" "$g/markhard/Library/Application Support/Google/Chrome-Agents/.fm-agent-chrome"
  refuse_home "$g/markhard" "the marker is a hard link"
  assert_equals 0 "$(wc -c < "$PERSONAL/empty-file" | tr -d ' ')" "a linked marker is never written through"
  assert_present "$PERSONAL/sentinel" "a refused root never removed the user's Chrome directory"
  assert_equals "" "$(find "$PERSONAL" -name Chrome-Agents -o -name .fm-agent-chrome)" "a refused root never created anything in the user's Chrome directory"
  assert_present "$g/unmarked/Library/Application Support/Google/Chrome-Agents/file" "a refused root never removed an unmarked directory"
  assert_equals "" "$(cat "$SIGNALS")" "a refused root signals nothing"
  pass "root guards refuse every path that can reach another directory"
}

plist_value() {
  if [ -x /usr/bin/plutil ]; then
    /usr/bin/plutil -extract "$1" raw "$TMP_ROOT/job.plist"
  else
    python3 - "$TMP_ROOT/job.plist" "$1" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as source:
    value = plistlib.load(source)
try:
    for part in sys.argv[2].split("."):
        value = value[int(part)] if isinstance(value, list) else value[part]
except (IndexError, KeyError):
    sys.exit(1)
print(value)
PY
  fi
}

test_plist() {
  run plist
  assert_equals 0 "$RC" "plist exits 0"
  printf '%s\n' "$OUT" > "$TMP_ROOT/job.plist"
  if [ -x /usr/bin/plutil ]; then
    /usr/bin/plutil -lint "$TMP_ROOT/job.plist" >/dev/null || fail "plist is valid"
  fi
  assert_equals "com.firstmate.agent-chrome-reset" "$(plist_value Label)" "plist has the expected label"
  assert_equals "/bin/bash" "$(plist_value ProgramArguments.0)" "plist runs /bin/bash"
  assert_equals "$ROOT/bin/fm-agent-chrome.sh" "$(plist_value ProgramArguments.1)" "plist names the script by absolute path"
  assert_equals "reset" "$(plist_value ProgramArguments.2)" "plist runs reset"
  plist_value ProgramArguments.3 >/dev/null 2>&1 && fail "plist has an extra program argument"
  assert_equals "1" "$(plist_value EnvironmentVariables.FM_AGENT_CHROME_PRODUCTION)" "plist runs reset live"
  assert_equals "/usr/bin:/bin:/usr/sbin:/sbin" "$(plist_value EnvironmentVariables.PATH)" "plist pins a system PATH"
  assert_equals "4" "$(plist_value StartCalendarInterval.Hour)" "plist runs at 04"
  assert_equals "0" "$(plist_value StartCalendarInterval.Minute)" "plist runs on the hour"
  assert_equals "$H/Library/Logs/firstmate-agent-chrome-reset.log" "$(plist_value StandardOutPath)" "plist sends stdout to the reset log"
  assert_equals "$H/Library/Logs/firstmate-agent-chrome-reset.log" "$(plist_value StandardErrorPath)" "plist sends stderr to the reset log"
  plist_value RunAtLoad >/dev/null 2>&1 && fail "plist runs at load"
  plist_value EnvironmentVariables.FM_AGENT_CHROME_TEST_ROOT >/dev/null 2>&1 && fail "plist carries a test setting"
  pass "plist is a valid live 04:00 job with absolute /bin paths"
}

# Fakes for start: curl answers once FAKE_LISTENING exists; lsof prints the
# pids in FAKE_LISTENERS; the Chrome executable adds its own row and listens.
write_start_fakes() {
  # shellcheck disable=SC2016 # the fakes expand their variables when they run
  printf '#!/bin/sh\n[ -e "$FAKE_LISTENING" ]\n' > "$TMP_ROOT/curl"
  # shellcheck disable=SC2016 # as above
  printf '#!/bin/sh\ncat "$FAKE_LISTENERS"\n' > "$TMP_ROOT/lsof"
  # shellcheck disable=SC2016 # as above
  printf '#!/bin/sh\n[ ! -e /dev/fd/9 ] || : > "$FAKE_TABLE.fd9"\necho "5000777 5000001 $0 $*" >> "$FAKE_TABLE"\necho 5000777 > "$FAKE_LISTENERS"\n: > "$FAKE_LISTENING"\n' > "$APP/Google Chrome Launch"
  chmod +x "$TMP_ROOT/curl" "$TMP_ROOT/lsof" "$APP/Google Chrome Launch"
}

start_run() {
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_PORT=9399 FM_AGENT_CHROME_CURL="$TMP_ROOT/curl" FM_AGENT_CHROME_LSOF="$TMP_ROOT/lsof" \
    FAKE_LISTENING="$TMP_ROOT/listening" FAKE_LISTENERS="$TMP_ROOT/listeners" "$SCRIPT" start 2>&1) || RC=$?
}

test_start_reuses_only_the_agent_listener() {
  fresh
  write_start_fakes
  : > "$TMP_ROOT/listening"
  row "5000801 5000001 $CHROME --user-data-dir=$AGENT --fm-agent-chrome=testtoken --remote-debugging-port=9399"
  row "5000802 5000001 $CHROME --remote-debugging-port=9399"
  export FM_AGENT_CHROME_BIN="$TMP_ROOT/must-not-run"
  echo 5000802 > "$TMP_ROOT/listeners"
  start_run
  assert_equals 1 "$RC" "start refuses a port served by a browser off the agent root"
  assert_contains "$OUT" "not an agent Chrome" "the refusal says why"
  : > "$TMP_ROOT/listeners"
  start_run
  assert_equals 1 "$RC" "start refuses a port with no identifiable listener"
  echo 5000801 > "$TMP_ROOT/listeners"
  start_run
  assert_equals 0 "$RC" "start reuses the agent browser serving the port"
  assert_equals "http://127.0.0.1:9399" "$OUT" "start prints the CDP URL"
  unset FM_AGENT_CHROME_BIN
  rm -f "$TMP_ROOT/listening"
  pass "start reuses only the agent browser that serves the port"
}

test_start_launches_a_tokened_browser() {
  fresh
  write_start_fakes
  rm -f "$TMP_ROOT/listening" "$TMP_ROOT/listeners"
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_BIN="$APP/Google Chrome Launch" FM_AGENT_CHROME_PORT=9399 \
    FM_AGENT_CHROME_CURL="$TMP_ROOT/curl" FM_AGENT_CHROME_LSOF="$TMP_ROOT/lsof" \
    FAKE_LISTENING="$TMP_ROOT/listening" FAKE_LISTENERS="$TMP_ROOT/listeners" "$SCRIPT" start 2>&1) || RC=$?
  assert_equals 0 "$RC" "start launches and confirms an agent browser"
  assert_equals "http://127.0.0.1:9399" "$OUT" "start prints the new browser's URL"
  assert_contains "$(cat "$TABLE")" "--user-data-dir=$AGENT --fm-agent-chrome=testtoken " \
    "start launches the browser with the root and its existing token first"
  assert_absent "$TABLE.fd9" "the launched browser does not inherit the lock"
  run reset --dry-run
  assert_contains "$OUT" "would quit pid 5000777:" "reset recognizes the browser start launched"
  rm -f "$TMP_ROOT/listening"
  pass "start launches a browser that reset recognizes"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit 0
fi

fm_test_run \
  test_help_and_usage \
  test_reset_quits_only_agent_browsers \
  test_reset_never_selects_look_alikes \
  test_dry_run_reports_refusal_for_unselected_root_process \
  test_live_lock_holder_blocks_acting_commands \
  test_dead_holder_leaves_no_lock \
  test_reset_kills_a_browser_that_ignores_term \
  test_reset_kills_a_selected_helper_after_its_browser_exits \
  test_reset_skips_a_pid_whose_arguments_changed \
  test_reset_stops_when_ps_fails \
  test_acting_commands_need_live_or_test_mode \
  test_root_guards \
  test_plist \
  test_start_reuses_only_the_agent_listener \
  test_start_launches_a_tokened_browser
