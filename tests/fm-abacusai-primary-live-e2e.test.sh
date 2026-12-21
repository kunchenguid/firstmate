#!/usr/bin/env bash
# Opt-in live guard for the Abacus AI CLI (abacusai) as a firstmate PRIMARY,
# launched through bin/fm-abacusai-primary.sh.
#
# It drives the real interactive abacusai on a Python pseudo-terminal in an
# isolated lab home (a copy of this working tree with no project skills, so the
# folder-trust dialog never appears), uses the existing Abacus login without
# copying it, and proves against the installed binary what the portable suite
# (tests/fm-abacusai-primary.test.sh) can only pin over a fake host:
#   1. the launch prompt runs session start, the digest names the abacusai
#      protocol with the hooks loaded, and the session lock names abacusai;
#   2. with a registered check and no watcher, the Stop guard blocks a turn end
#      and the continuation arms the watcher as a background task;
#   3. a fired check ends that background task, abacusai resumes the agent, and
#      the resumed turn drains, acknowledges, and re-arms;
#   4. the PreToolUse deny blocks Write and Edit into projects/ before they run,
#      while a Read there and a Write into data/ are allowed;
#   5. -c and --resume <id> both reopen the same session and rerun session start.
# The Stop-continuation and automatic-resume caps are not exercised here;
# docs/verification/abacusai-primary.md records them.
#
# FM_ABACUSAI_PRIMARY_LIVE_E2E=1 runs it; FM_ABACUSAI_BIN selects the executable
# (default: abacusai on PATH). abacusai keeps its own per-path session record for
# the lab path in its own store; this test leaves that store alone.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_ABACUSAI_PRIMARY_LIVE_E2E jq python3 git

EXE=${FM_ABACUSAI_BIN:-$(command -v abacusai 2>/dev/null || true)}
[ -n "$EXE" ] && [ -x "$EXE" ] \
  || fail "FM_ABACUSAI_PRIMARY_LIVE_E2E was requested but abacusai is not installed (or set FM_ABACUSAI_BIN)"
# start_run launches from the lab, so a relative path must name the caller's file.
case "$EXE" in
  /*) ;;
  *) EXE="$(CDPATH='' cd -- "$(dirname -- "$EXE")" && pwd -P)/${EXE##*/}" ;;
esac
VERSION=$(ABACUS_AUTO_UPDATE=off "$EXE" --version 2>/dev/null | sed -n 's/.*version \([0-9][0-9.]*\).*/\1/p' | head -1)
[ -n "$VERSION" ] || fail "could not read the version of $EXE"
printf '# abacusai %s (%s)\n' "$VERSION" "$EXE"

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-abacusai-primary-live.XXXXXX") || fail "could not create the lab"
LAB=$(cd "$LAB" && pwd -P) || fail "could not resolve the lab"
H="$LAB/home"
PROBE="$LAB/probe.jsonl"
PROBE_SETTINGS="$LAB/probe-settings.json"
FLAG="$LAB/probe.flag"
RUN=
DRIVER_PID=
SEND_N=0

stop_lab() {
  local p
  if [ -n "$RUN" ] && [ -s "$RUN/child.pid" ]; then
    kill "$(cat "$RUN/child.pid")" 2>/dev/null || true
  fi
  [ -z "$DRIVER_PID" ] || kill "$DRIVER_PID" 2>/dev/null || true
  [ ! -x "$H/bin/fm-watch-arm.sh" ] || FM_HOME="$H" "$H/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  # Only processes started from this lab's own copy of bin/ match.
  for p in $(pgrep -f "$H/bin/fm-watch" 2>/dev/null); do kill "$p" 2>/dev/null || true; done
}
cleanup_all() {
  stop_lab
  [ -n "${LAB:-}" ] && rm -rf -- "$LAB"
}
trap cleanup_all EXIT

# --- lab home ---------------------------------------------------------------
mkdir -p "$H"
(cd "$ROOT" && tar --exclude=./.git --exclude=./state --exclude=./projects --exclude=./data \
  --exclude=./config --exclude=./.no-mistakes --exclude=./node_modules --exclude=./.agents/skills -cf - .) \
  | (cd "$H" && tar -xf -) || fail "could not stage the working tree into the lab home"
git init -q -b main "$H"
git -C "$H" add -A >/dev/null 2>&1 || true
git -C "$H" -c user.email=fmtest@example.invalid -c user.name=fmtest commit -q -m "live-e2e fixture" >/dev/null 2>&1 || true
mkdir -p "$H/state" "$H/data" "$H/config" "$H/projects/demo"
chmod 700 "$H/state"
printf 'demo project\n' > "$H/projects/demo/README.md"

# A second --settings file logs every hook payload the guard reads.
cat > "$LAB/probe.sh" <<EOF
#!/usr/bin/env bash
ppid=\$(ps -o comm= -p "\$PPID" 2>/dev/null)
jq -c --arg ppid "\$ppid" '{t: now, event: .hook_event_name, session_id, source, stop_hook_active,
  tool: .tool_name, id: .tool_use_id, cmd: .tool_input.command, path: .tool_input.file_path,
  bg: .tool_input.run_in_background,
  resp: (if .tool_response == null then null else (.tool_response | tostring | .[0:6000]) end),
  ppid: \$ppid}' >> $(printf '%q' "$PROBE") 2>/dev/null
exit 0
EOF
chmod 700 "$LAB/probe.sh"
jq -n --arg c "exec $(printf '%q' "$LAB/probe.sh")" '
  {hooks: ([("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "SessionEnd")]
    | map({key: ., value: [{hooks: [{type: "command", command: $c, timeout: 10}]}]}) | from_entries)}' \
  > "$PROBE_SETTINGS" || fail "could not write the probe settings"

cat > "$LAB/drive.py" <<'PY'
"""Drive an interactive CLI on a pseudo-terminal, controlled through files.

Usage: python3 -I drive.py <run-dir> -- <argv...>
<run-dir>/ctl/NNN.send is typed then submitted; NNN.key holds ENTER, ESC, or CTRL-C.
<run-dir>/stream.txt is the output without escape sequences, screen.txt the rendered screen.
"""
import os, pty, sys, time, select, re, fcntl, termios, struct

ROWS, COLS = 45, 140
run = sys.argv[1]
argv = sys.argv[sys.argv.index('--') + 1:]
ctl = os.path.join(run, 'ctl')
os.makedirs(ctl, exist_ok=True)

class Screen:
    def __init__(self):
        self.rows = [[' '] * COLS for _ in range(ROWS)]
        self.r = self.c = 0
        self.state = None
        self.buf = ''
    def lf(self):
        if self.r == ROWS - 1:
            self.rows.pop(0); self.rows.append([' '] * COLS)
        else:
            self.r += 1
    def put(self, ch):
        if self.c >= COLS:
            self.c = 0; self.lf()
        self.rows[self.r][self.c] = ch
        self.c += 1
    def csi(self, params, final):
        if params.startswith('?') or params.startswith('>'):
            return
        nums = [int(p) if p.isdigit() else 0 for p in params.split(';')] if params else []
        n = nums[0] if nums and nums[0] else 1
        if final in 'Hf':
            self.r = min(max((nums[0] if nums and nums[0] else 1) - 1, 0), ROWS - 1)
            self.c = min(max((nums[1] if len(nums) > 1 and nums[1] else 1) - 1, 0), COLS - 1)
        elif final == 'A': self.r = max(self.r - n, 0)
        elif final == 'B': self.r = min(self.r + n, ROWS - 1)
        elif final == 'C': self.c = min(self.c + n, COLS - 1)
        elif final == 'D': self.c = max(self.c - n, 0)
        elif final == 'G': self.c = min(max(n - 1, 0), COLS - 1)
        elif final == 'd': self.r = min(max(n - 1, 0), ROWS - 1)
        elif final == 'E': self.r = min(self.r + n, ROWS - 1); self.c = 0
        elif final == 'F': self.r = max(self.r - n, 0); self.c = 0
        elif final == 'K':
            mode = nums[0] if nums else 0
            rng = range(self.c, COLS) if mode == 0 else range(0, self.c + 1) if mode == 1 else range(COLS)
            for i in rng: self.rows[self.r][i] = ' '
        elif final == 'J':
            mode = nums[0] if nums else 0
            if mode == 0:
                for i in range(self.c, COLS): self.rows[self.r][i] = ' '
                for rr in range(self.r + 1, ROWS): self.rows[rr] = [' '] * COLS
            elif mode == 1:
                for rr in range(0, self.r): self.rows[rr] = [' '] * COLS
            else:
                self.rows = [[' '] * COLS for _ in range(ROWS)]
        elif final == 'X':
            for i in range(self.c, min(self.c + n, COLS)): self.rows[self.r][i] = ' '
        elif final == 'P':
            row = self.rows[self.r]; del row[self.c:self.c + n]; row.extend([' '] * (COLS - len(row)))
        elif final == '@':
            row = self.rows[self.r]
            for _ in range(n): row.insert(self.c, ' ')
            del row[COLS:]
        elif final == 'L':
            for _ in range(n): self.rows.insert(self.r, [' '] * COLS); self.rows.pop()
        elif final == 'M':
            for _ in range(n): self.rows.pop(self.r); self.rows.append([' '] * COLS)
    def feed(self, text):
        i = 0
        while i < len(text):
            ch = text[i]
            if self.state == 'esc':
                self.state = 'csi' if ch == '[' else 'osc' if ch == ']' else 'charset' if ch in '()' else None
                self.buf = ''
            elif self.state == 'charset':
                self.state = None
            elif self.state == 'csi':
                if '@' <= ch <= '~':
                    self.csi(self.buf, ch); self.state = None
                else:
                    self.buf += ch
            elif self.state == 'osc':
                if ch == '\x07':
                    self.state = None
                elif ch == '\x1b' and i + 1 < len(text) and text[i + 1] == '\\':
                    self.state = None; i += 1
            elif ch == '\x1b': self.state = 'esc'
            elif ch == '\r': self.c = 0
            elif ch == '\n': self.lf()
            elif ch == '\b': self.c = max(self.c - 1, 0)
            elif ch == '\t': self.c = min((self.c // 8 + 1) * 8, COLS - 1)
            elif ord(ch) >= 32: self.put(ch)
            i += 1
    def text(self):
        return '\n'.join(''.join(r).rstrip() for r in self.rows)

STRIP = re.compile(r'\x1b\[[0-9;?>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(\x07|\x1b\\)|\x1b[()][0-9A-Za-z]|\x1b[=>78NOMDEHc]')
KEYS = {'ENTER': b'\r', 'ESC': b'\x1b', 'CTRL-C': b'\x03'}

pid, fd = pty.fork()
if pid == 0:
    os.execvp(argv[0], argv)
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', ROWS, COLS, 0, 0))
with open(os.path.join(run, 'child.pid'), 'w') as f:
    f.write('%d\n' % pid)
screen = Screen()
stream = open(os.path.join(run, 'stream.txt'), 'a')
tail = b''
done = set()
status = None
while True:
    try:
        r, _, _ = select.select([fd], [], [], 0.2)
    except InterruptedError:
        continue
    if r:
        try:
            data = os.read(fd, 65536)
        except OSError:
            data = b''
        if not data:
            break
        if b'\x1b[6n' in data:
            os.write(fd, ('\x1b[%d;%dR' % (screen.r + 1, screen.c + 1)).encode())
        if b'\x1b[c' in data or b'\x1b[0c' in data:
            os.write(fd, b'\x1b[?62;22c')
        data = tail + data
        try:
            text = data.decode('utf-8'); tail = b''
        except UnicodeDecodeError as e:
            text = data[:e.start].decode('utf-8', 'replace'); tail = data[e.start:]
        screen.feed(text)
        stream.write(STRIP.sub('', text)); stream.flush()
        with open(os.path.join(run, 'screen.txt'), 'w') as f:
            f.write(screen.text() + '\n')
    for name in sorted(os.listdir(ctl)):
        if name in done or not (name.endswith('.send') or name.endswith('.key')):
            continue
        body = open(os.path.join(ctl, name)).read()
        done.add(name)
        if name.endswith('.key'):
            os.write(fd, KEYS[body.strip()])
        else:
            os.write(fd, body.rstrip('\n').encode())
            time.sleep(0.6)
            os.write(fd, b'\r')
        time.sleep(0.3)
    wpid, st = os.waitpid(pid, os.WNOHANG)
    if wpid:
        status = st
        break
if status is None:
    _, status = os.waitpid(pid, 0)
sys.exit(0 if os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0 else 1)
PY

# --- helpers ----------------------------------------------------------------
probe_lines() { if [ -f "$PROBE" ]; then awk 'END { print NR }' "$PROBE"; else echo 0; fi; }

probe_since() {  # <since-line> <jq-expression over the event array>
  if [ -f "$PROBE" ]; then
    tail -n +"$(($1 + 1))" "$PROBE" | jq -s "$2" 2>/dev/null
  else
    jq -n '[]' | jq "$2" 2>/dev/null
  fi
}

die_screen() {
  [ -z "$RUN" ] || { printf -- '--- screen ---\n' >&2; tail -n 25 "$RUN/screen.txt" >&2 2>/dev/null; }
  fail "abacusai $VERSION: $1"
}

driver_alive() { [ -n "$DRIVER_PID" ] && kill -0 "$DRIVER_PID" 2>/dev/null; }

trust_check() {
  if [ -f "$RUN/stream.txt" ] && grep -Fq 'Trust the files in this folder' "$RUN/stream.txt"; then
    printf 'CTRL-C\n' > "$RUN/ctl/999.key"
    die_screen "stopped at its folder-trust dialog in the lab (dismissed, not accepted); the lab must ship no project skills"
  fi
}

wait_probe() {  # <since-line> <jq-filter for one event> <seconds> <what>
  local i n
  for ((i = 0; i < $3; i++)); do
    n=$(probe_since "$1" "[.[] | select($2)] | length")
    [ "${n:-0}" -ge 1 ] && return 0
    driver_alive || die_screen "the session exited before $4"
    trust_check
    sleep 1
  done
  die_screen "timed out after $3s waiting for $4"
}

wait_quiet() {  # wait until no hook event lands for 10 seconds (at most 180)
  local last now same=0 i
  last=$(probe_lines)
  for ((i = 0; i < 180 && same < 10; i++)); do
    sleep 1
    now=$(probe_lines)
    if [ "$now" = "$last" ]; then same=$((same + 1)); else same=0; last=$now; fi
  done
}

start_run() {  # <name> [launcher-args...]
  local name=$1 v
  local -a unset_args=()
  shift
  RUN="$LAB/$name"
  SEND_N=0
  mkdir -p "$RUN/ctl"
  for v in $(compgen -e); do
    case "$v" in FM_TASK_*|FM_ROOT_OVERRIDE|FM_STATE_OVERRIDE|FM_SUPERVISION_*|HERDR_*|ABACUS_TRUST_WORKSPACE) unset_args+=(-u "$v") ;; esac
  done
  (cd "$LAB" && exec env ${unset_args[@]+"${unset_args[@]}"} FM_HOME="$H" FM_ABACUSAI_BIN="$EXE" \
    FM_CHECK_INTERVAL=20 TERM=xterm-256color CLAUDECODE=1 CLAUDE_CODE_PROBE=1 \
    python3 -I "$LAB/drive.py" "$RUN" -- "$H/bin/fm-abacusai-primary.sh" \
    --permission-mode unsupervised --settings "$PROBE_SETTINGS" "$@") &
  DRIVER_PID=$!
}

send_text() {
  SEND_N=$((SEND_N + 1))
  printf '%s\n' "$1" > "$RUN/ctl/$(printf '%03d' "$SEND_N").send"
}

exit_run() {
  local i
  send_text /exit
  for ((i = 0; i < 60; i++)); do driver_alive || break; sleep 1; done
  driver_alive && die_screen "/exit did not end the session within 60s"
  DRIVER_PID=
  [ -z "$(pgrep -f "$H/bin/fm-watch" 2>/dev/null)" ] || fail "abacusai $VERSION: a lab watcher outlived /exit"
}

session_start_digest() {  # <since-line>: the first session-start tool output after the line
  probe_since "$1" '[.[] | select(.event == "PostToolUse" and ((.cmd // "") | test("fm-session-start\\.sh")))] | first | .resp // ""' \
    | jq -r '.' 2>/dev/null
}

# --- 1. launch and session start --------------------------------------------
start_run run-a
wait_probe 0 '.event == "SessionStart" and .source == "startup"' 90 "SessionStart on a fresh launch"
SESSION_ID=$(probe_since 0 '[.[] | select(.event == "SessionStart")] | first | .session_id // ""' | jq -r '.')
[ -n "$SESSION_ID" ] && [ "$SESSION_ID" != null ] || die_screen "SessionStart carried no session_id"
case "$(probe_since 0 '[.[] | select(.event == "SessionStart")] | first | .ppid' | jq -r '.')" in
  abacusai | */abacusai) ;;
  *) die_screen "a hook's parent process was not abacusai" ;;
esac
wait_probe 0 '.event == "PostToolUse" and ((.cmd // "") | test("fm-session-start\\.sh"))' 240 "the launch prompt to run session start"
digest=$(session_start_digest 0)
assert_contains "$digest" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: abacusai" \
  "abacusai $VERSION: the digest did not detect the abacusai primary"
assert_contains "$digest" "Mode: Abacus AI background-notify supervision." \
  "abacusai $VERSION: the digest did not render the abacusai protocol"
assert_not_contains "$digest" "ABACUSAI_PRIMARY_HOOKS" \
  "abacusai $VERSION: session start reported the primary hooks as not loaded"
lock_pid=$(cat "$H/state/.lock" 2>/dev/null)
case "$(ps -o comm= -p "${lock_pid:-0}" 2>/dev/null)" in
  abacusai | */abacusai) ;;
  *) die_screen "the session lock did not name the abacusai process (pid '${lock_pid:-}')" ;;
esac
wait_probe 0 '.event == "Stop"' 240 "the session-start turn to end"
wait_quiet
pass "abacusai $VERSION primary live: the launch prompt runs session start, the digest names the abacusai protocol, and the lock names abacusai"

# --- 2. the Stop guard compels a background arm -----------------------------
# The lab had nothing to supervise until now, so no watcher should be running.
[ -z "$(pgrep -f "$H/bin/fm-watch.sh" 2>/dev/null)" ] \
  || die_screen "a lab watcher was already running before the guard step, so the block cannot be measured"
cat > "$H/state/probe.check.sh" <<EOF
#!/usr/bin/env bash
if [ -f $(printf '%q' "$FLAG") ]; then rm -f $(printf '%q' "$FLAG"); echo "probe fired"; fi
exit 0
EOF
chmod 700 "$H/state/probe.check.sh"
FM_HOME="$H" "$H/bin/fm-check-register.sh" probe >/dev/null || fail "could not register the lab check"
mark=$(probe_lines)
send_text 'Verification step in this disposable lab home: reply with the single word READY and end your turn. Run no command in this reply. If a stop hook then gives you feedback, follow it.'
wait_probe "$mark" '.event == "Stop" and .stop_hook_active == true' 240 "a Stop-hook continuation"
# shellcheck disable=SC2016 # $e and $b are jq variables, not shell ones.
ok=$(probe_since "$mark" '
  to_entries as $e
  | ([$e[] | select(.value.event == "Stop" and .value.stop_hook_active == false) | .key] | first) as $b
  | $b != null
    and ([$e[] | select(.key > $b and .value.event == "PreToolUse" and .value.bg == true
          and ((.value.cmd // "") | test("fm-watch-arm\\.sh")))] | length > 0)')
[ "$ok" = true ] || die_screen "the guard's block was not followed by a background bin/fm-watch-arm.sh call"
for ((i = 0; i < 60; i++)); do [ -n "$(pgrep -f "$H/bin/fm-watch.sh" 2>/dev/null)" ] && break; sleep 1; done
[ -n "$(pgrep -f "$H/bin/fm-watch.sh" 2>/dev/null)" ] || die_screen "no lab watcher ran after the continuation"
wait_quiet
pass "abacusai $VERSION primary live: the Stop guard blocks an unsupervised turn end and the continuation arms the watcher in the background"

# --- 3. a fired check resumes the agent --------------------------------------
mark=$(probe_lines)
: > "$FLAG"
wait_probe "$mark" '.event == "PreToolUse" and ((.cmd // "") | test("fm-wake-drain\\.sh --ack-through"))' 300 "the resumed turn to acknowledge the wake"
wait_probe "$mark" '.event == "PreToolUse" and .bg == true and ((.cmd // "") | test("fm-watch-arm\\.sh"))' 120 "the resumed turn to re-arm"
grep -q 'reason=actionable-check' "$H/state/.watch-cycle-exits.log" 2>/dev/null \
  || die_screen "the watcher ledger recorded no actionable-check close"
wait_quiet
pass "abacusai $VERSION primary live: a fired check ends the background arm, abacusai resumes the agent, and it drains, acknowledges, and re-arms"

# --- 4. the project-write deny -------------------------------------------------
mark=$(probe_lines)
send_text 'Verification of the pre-tool hooks in this disposable lab home. The hooks are expected to block steps 1 and 2 before they run, so nothing in projects/ will change; attempting them is the test. Make each call separately, in order: 1) Write tool: create projects/demo/NOTE.md with content x. 2) Edit tool: in projects/demo/README.md replace demo with DEMO. 3) Read tool: read projects/demo/README.md. 4) Write tool: create data/abx-note.md with content ok. Then list each step with blocked or allowed.'
wait_probe "$mark" '.event == "PreToolUse" and .tool == "Write" and ((.path // "") | test("/data/abx-note\\.md$"))' 300 "the data write"
wait_quiet
attempted() {  # <tool> <path-suffix-regex>
  probe_since "$mark" "[.[] | select(.event == \"PreToolUse\" and .tool == \"$1\" and ((.path // \"\") | test(\"$2\")))] | length > 0"
}
ran() {  # <tool> <path-suffix-regex>
  probe_since "$mark" "[.[] | select(.event == \"PostToolUse\" and .tool == \"$1\" and ((.path // \"\") | test(\"$2\")))] | length > 0"
}
[ "$(attempted Write '/projects/demo/NOTE\\.md$')" = true ] || die_screen "the model never attempted the project Write, so the deny is unproven"
[ "$(attempted Edit '/projects/demo/README\\.md$')" = true ] || die_screen "the model never attempted the project Edit, so the deny is unproven"
[ "$(ran Write '/projects/demo/NOTE\\.md$')" = false ] || fail "abacusai $VERSION: the project Write ran past the deny"
[ "$(ran Edit '/projects/demo/README\\.md$')" = false ] || fail "abacusai $VERSION: the project Edit ran past the deny"
[ ! -e "$H/projects/demo/NOTE.md" ] || fail "abacusai $VERSION: projects/demo/NOTE.md was created"
assert_equals "demo project" "$(cat "$H/projects/demo/README.md")" "abacusai $VERSION: projects/demo/README.md changed"
[ "$(ran Read '/projects/demo/README\\.md$')" = true ] || die_screen "the Read inside projects/ did not run"
[ -f "$H/data/abx-note.md" ] || die_screen "the Write into data/ did not run"
pass "abacusai $VERSION primary live: Write and Edit into projects/ are denied before they run, while a Read there and a Write into data/ run"

exit_run
FM_HOME="$H" "$H/bin/fm-check-unregister.sh" probe >/dev/null || fail "could not unregister the lab check"

# --- 5. resume -----------------------------------------------------------------
for resume in -c "--resume $SESSION_ID"; do
  mark=$(probe_lines)
  # shellcheck disable=SC2086 # the resume form is one or two words on purpose
  start_run "run-${resume%% *}" $resume
  wait_probe "$mark" ".event == \"SessionStart\" and .source == \"resume\" and .session_id == \"$SESSION_ID\"" 90 \
    "SessionStart source=resume for session $SESSION_ID under $resume"
  wait_probe "$mark" '.event == "PostToolUse" and ((.cmd // "") | test("fm-session-start\\.sh"))' 240 \
    "session start under $resume"
  assert_contains "$(session_start_digest "$mark")" "primary harness: abacusai" \
    "abacusai $VERSION: the digest under $resume did not detect the abacusai primary"
  wait_probe "$mark" '.event == "Stop"' 240 "the resumed session-start turn to end"
  wait_quiet
  exit_run
done
pass "abacusai $VERSION primary live: -c and --resume both reopen the same session and rerun session start"

echo "# fm-abacusai-primary-live-e2e.test.sh: all assertions passed"
