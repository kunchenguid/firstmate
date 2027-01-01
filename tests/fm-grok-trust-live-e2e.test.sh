#!/usr/bin/env bash
# Opt-in guard for Grok Build's folder-trust dialog.
#
# The dialog is vendor-rendered text. tests/fm-grok-harness.test.sh replays a
# fake pane through bin/fm-spawn.sh. This guard asks the installed binary:
# Enter clears the dialog, the trust entry is the primary checkout's real
# path, the linked worktree is not recorded, and the training opt-in that
# follows is left unanswered.
#
# It submits no prompt. It is opt-in because Grok records the decision in the
# operator's real ~/.grok/trusted_folders.toml (the binary names that path).
# The guard snapshots those bytes and writes them back before it exits.
# Run it after every Grok Build upgrade:
#   FM_GROK_TRUST_LIVE=1 bin/fm-test-run.sh tests/fm-grok-trust-live-e2e.test.sh
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_GROK_TRUST_LIVE grok python3 git

GROK_BIN=$(command -v grok)
VERSION=$("$GROK_BIN" --version)
STORE=${HOME:-}/.grok/trusted_folders.toml
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-grok-trust-live.XXXXXX")
PRIMARY=$LAB/primary
LINKED=$LAB/linked
SNAPSHOT=$LAB/before.toml
GROK_PID=
ORIGIN_ABSENT=0

restore_store() {
  if [ "$ORIGIN_ABSENT" = 1 ]; then
    rm -f "$STORE"
  elif [ -f "$SNAPSHOT" ]; then
    mkdir -p "$(dirname "$STORE")"
    cp -p "$SNAPSHOT" "$STORE"
  fi
}

session_for() {
  python3 -c 'import os,sys,urllib.parse; print(urllib.parse.quote(os.path.realpath(sys.argv[1]), safe=""))' "$1"
}

cleanup() {
  local rc=$? encoded dir
  if [ -f "$LAB/grok.pid" ]; then
    GROK_PID=$(cat "$LAB/grok.pid" 2>/dev/null || true)
  fi
  if [ -n "$GROK_PID" ]; then
    kill -TERM -- "-$GROK_PID" 2>/dev/null || kill -TERM "$GROK_PID" 2>/dev/null || true
    sleep 0.2
    kill -KILL -- "-$GROK_PID" 2>/dev/null || kill -KILL "$GROK_PID" 2>/dev/null || true
  fi
  restore_store
  if [ -d "$LINKED" ]; then
    for dir in "$LINKED" "$PRIMARY"; do
      [ -d "$dir" ] || continue
      encoded=$(session_for "$dir" 2>/dev/null || true)
      [ -n "$encoded" ] || continue
      dir="$HOME/.grok/sessions/$encoded"
      case "$dir" in
        "$HOME/.grok/sessions/"*) [ -d "$dir" ] && rm -rf -- "$dir" ;;
      esac
    done
  fi
  rm -rf -- "$LAB"
  fm_test_cleanup
  exit "$rc"
}
trap cleanup EXIT

if [ -f "$STORE" ]; then
  cp -p "$STORE" "$SNAPSHOT"
else
  ORIGIN_ABSENT=1
fi

git -C "$LAB" init -q -b main "$PRIMARY"
git -C "$PRIMARY" config user.email test@example.com
git -C "$PRIMARY" config user.name test
printf 'probe\n' > "$PRIMARY/README"
git -C "$PRIMARY" add README
git -C "$PRIMARY" commit -q -m 'probe'
git -C "$PRIMARY" worktree add -q -b probe-link "$LINKED"

FM_GROK_TRUST_PIDFILE=$LAB/grok.pid python3 - "$GROK_BIN" "$PRIMARY" "$LINKED" "$STORE" <<'PY'
import os, pty, select, struct, fcntl, termios, subprocess, sys, time

grok, primary, linked, store = sys.argv[1:5]
primary = os.path.realpath(primary)
linked = os.path.realpath(linked)
rows, cols = 40, 120

def screen_from(raw):
    grid = [[" "] * cols for _ in range(rows)]
    r = c = 0
    i = 0
    n = len(raw)
    def put(ch):
        nonlocal r, c
        if ch == "\n":
            r = min(rows - 1, r + 1)
            c = 0
            return
        if ch == "\r":
            c = 0
            return
        if r < rows and c < cols and ch >= " ":
            grid[r][c] = ch
            c += 1
            if c >= cols:
                c = 0
                r = min(rows - 1, r + 1)
    while i < n:
        b = raw[i]
        if b == 0x1b and i + 1 < n and raw[i + 1] == ord("["):
            j = i + 2
            while j < n and not (65 <= raw[j] <= 90 or 97 <= raw[j] <= 122):
                j += 1
            if j >= n:
                break
            cmd = chr(raw[j])
            params = raw[i + 2:j].decode("ascii", "replace")
            parts = params.split(";") if params else []
            def num(k, default=1):
                if k < len(parts) and parts[k].isdigit():
                    return int(parts[k])
                return default
            if cmd in "Hf":
                r = max(0, min(rows - 1, num(0, 1) - 1))
                c = max(0, min(cols - 1, num(1, 1) - 1))
            elif cmd == "A":
                r = max(0, r - num(0))
            elif cmd == "B":
                r = min(rows - 1, r + num(0))
            elif cmd == "C":
                c = min(cols - 1, c + num(0))
            elif cmd == "D":
                c = max(0, c - num(0))
            elif cmd == "J" and (not parts or parts[0] in ("2", "3", "")):
                if not parts or parts[0] in ("2", "3"):
                    grid[:] = [[" "] * cols for _ in range(rows)]
            elif cmd == "K":
                for x in range(c, cols):
                    grid[r][x] = " "
            i = j + 1
            continue
        if b == 0x1b:
            i += 2
            continue
        if b >= 32:
            put(chr(b))
        elif b == 10:
            put("\n")
        elif b == 13:
            put("\r")
        i += 1
    lines = ["".join(row).rstrip() for row in grid]
    while lines and not lines[0]:
        lines.pop(0)
    while lines and not lines[-1]:
        lines.pop()
    return "\n".join(lines)

def dialog_up(screen):
    question = False
    yes = no = risk = False
    for line in screen.splitlines():
        if "posing security risks" in line:
            risk = True
        if "Do you trust the contents of this directory?" in line and "Yes, proceed" not in line:
            question = True
        if "Yes, proceed" in line and line.split()[-1:] == ["y"]:
            yes = True
        if "No, quit" in line and line.split()[-1:] == ["n"]:
            no = True
    return question and yes and no and risk

def training_up(screen):
    return ("[Opt out]" in screen or "[Opt in]" in screen
            or "Off by default. Opt-in to allow SpaceXSI to retain coding data" in screen)

master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
env = os.environ.copy()
env.pop("GROK_HOME", None)
env.update(TERM="xterm-256color", COLUMNS="120", LINES="40")
proc = subprocess.Popen(
    [grok, "--always-approve", "--no-memory"],
    stdin=slave, stdout=slave, stderr=slave,
    cwd=linked, env=env, start_new_session=True,
)
os.close(slave)
pidfile = os.environ.get("FM_GROK_TRUST_PIDFILE")
if pidfile:
    open(pidfile, "w").write(str(proc.pid))
raw = bytearray()
sent = False
sent_at = None
deadline = time.time() + 25
screen = ""
while time.time() < deadline and proc.poll() is None:
    ready, _, _ = select.select([master], [], [], 0.25)
    if master in ready:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        raw.extend(chunk)
    screen = screen_from(bytes(raw))
    if not sent and dialog_up(screen):
        if training_up(screen):
            break
        time.sleep(0.3)
        os.write(master, b"\r")
        sent = True
        sent_at = time.time()
    if sent and sent_at and time.time() - sent_at > 5:
        break

screen = screen_from(bytes(raw))
alive = proc.poll() is None
training = training_up(screen)
cleared = sent and not dialog_up(screen)
if sent and cleared:
    time.sleep(0.5)
text = open(store, encoding="utf-8").read() if os.path.exists(store) else ""
primary_hit = '[folders."%s"]' % primary in text
linked_hit = '[folders."%s"]' % linked in text
try:
    os.killpg(proc.pid, 15)
except OSError:
    pass
try:
    proc.wait(timeout=3)
except subprocess.TimeoutExpired:
    try:
        os.killpg(proc.pid, 9)
    except OSError:
        pass
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        pass
os.close(master)
print("sent=%s" % sent)
print("cleared=%s" % cleared)
print("alive=%s" % alive)
print("training=%s" % training)
print("trusted_primary=%s" % primary_hit)
print("trusted_linked=%s" % linked_hit)
print("primary=%s" % primary)
print("linked=%s" % linked)
ok = sent and cleared and alive and primary_hit and not linked_hit and training
if not ok:
    print("---SCREEN---")
    print(screen)
sys.exit(0 if ok else 1)
PY
PY_RC=$?
[ "$PY_RC" -eq 0 ] || fail "grok $VERSION: Enter did not clear the folder-trust dialog into a primary-path trust entry (rc=$PY_RC)"

pass "grok $VERSION: Enter clears the folder-trust dialog, persists the primary path, and leaves the training opt-in unanswered"
