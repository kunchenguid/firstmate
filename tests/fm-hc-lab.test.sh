#!/usr/bin/env bash
# Public lab CLI regressions. Oracle: roots must exclude untrusted writers,
# sessions must never be adopted, and incomplete inventories cannot verify.
# Command stubs inject filesystem failures, not expected inventory contents.
set -eu
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-hc-lab-tests)
LAB=${1:-$ROOT/bin/fm-hc-lab.sh}
LAB=$(cd "$(dirname "$LAB")" && pwd)/$(basename "$LAB")
export FM_HC_LAB_DIR="$TMP_ROOT/lab" FM_HC_LAB_SOCK_DIR="$TMP_ROOT/sockets"
export XDG_STATE_HOME="$TMP_ROOT/state" XDG_RUNTIME_DIR="$TMP_ROOT/runtime"
mkdir -p "$TMP_ROOT/fakebin" "$XDG_STATE_HOME/herdr-core"
printf 'real state\n' > "$XDG_STATE_HOME/herdr-core/state"
export REAL_FIND REAL_CAT
REAL_FIND=$(command -v find)
REAL_CAT=$(command -v cat)
cat > "$TMP_ROOT/fakebin/hc" <<'SH'
#!/usr/bin/env bash
printf '{"pid":123}\n'
SH
cat > "$TMP_ROOT/fakebin/find" <<'SH'
#!/usr/bin/env bash
[ "${FAIL_READ:-}" != find ] || exit 1
if [ "${FAIL_READ:-}" = metadata ]; then
  # Simulate a file disappearing between inventory and metadata collection.
  printf '%s/missing-file\n' "$1"
  exit 0
fi
exec "$REAL_FIND" "$@"
SH
cat > "$TMP_ROOT/fakebin/cat" <<'SH'
#!/usr/bin/env bash
case "${FAIL_READ:-}:$*" in
  roots:*/fleet-roots.txt|baseline:*/fleet-state.txt) exit 1 ;;
esac
exec "$REAL_CAT" "$@"
SH
# No real Core processes exist in these tests.
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP_ROOT/fakebin/ps"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP_ROOT/fakebin/sleep"
chmod +x "$TMP_ROOT/fakebin/"*
export FM_HC_BIN="$TMP_ROOT/fakebin/hc" PATH="$TMP_ROOT/fakebin:$PATH"

refuse() {
  local diagnostic=$1
  shift
  if "$@" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
    fail "unexpected success: $*"
  fi
  grep -q "$diagnostic" "$TMP_ROOT/err" || fail "missing diagnostic: $diagnostic"
}

for root in "$FM_HC_LAB_DIR" "$FM_HC_LAB_SOCK_DIR"; do
  mkdir -m 777 "$root"
  chmod 777 "$root"
  for command in provision run stop teardown; do
    refuse 'unsafe root' bash "$LAB" "$command" fm-hclab-unsafe ls
  done
  [ ! -e "$FM_HC_LAB_DIR/fm-hclab-unsafe" ] || fail 'unsafe root accepted'
  rm -rf "$root"
  mkdir -m 700 "$TMP_ROOT/redirect"
  ln -s "$TMP_ROOT/redirect" "$root"
  refuse 'unsafe root' bash "$LAB" provision fm-hclab-redirected
  [ ! -e "$TMP_ROOT/redirect/fm-hclab-redirected" ] || fail 'symlink root accepted'
  rm "$root"
  rmdir "$TMP_ROOT/redirect"
done

bash "$LAB" provision fm-hclab-good
# The filesystem's permission bits are the owned output contract here.
python3 - "$FM_HC_LAB_DIR" "$FM_HC_LAB_SOCK_DIR" <<'PY'
import os, stat, sys
for path in sys.argv[1:]:
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o700, path
PY
printf 'do not overwrite\n' > "$FM_HC_LAB_DIR/fm-hclab-good/sentinel"
refuse 'refusing to adopt or overwrite' bash "$LAB" provision fm-hclab-good
[ "$(cat "$FM_HC_LAB_DIR/fm-hclab-good/sentinel")" = 'do not overwrite' ] || fail 'existing session overwritten'

for failure in find metadata roots baseline; do
  refuse 'refusing unverified teardown' env FAIL_READ="$failure" bash "$LAB" teardown fm-hclab-good
  [ -d "$FM_HC_LAB_DIR/fm-hclab-good" ] || fail 'failed verification removed evidence'
done
refuse 'could not record the fleet-state tripwire' env FAIL_READ=find bash "$LAB" provision fm-hclab-incomplete
[ ! -e "$FM_HC_LAB_DIR/fm-hclab-incomplete" ] || fail 'incomplete provision retained'
bash "$LAB" teardown fm-hclab-good
[ ! -e "$FM_HC_LAB_DIR/fm-hclab-good" ] || fail 'successful teardown retained session'
printf 'ok - private roots, exclusive sessions, and fail-closed tripwire\n'

# A real core holds an exclusive flock on its session's core.lock while live.
if [ ! -r /proc/locks ]; then
  printf 'skip: /proc/locks not readable; live-session tripwire cases need it\n'
  exit 0
fi
# The lab trusts a lock holder only when it runs the binary the lab resolves.
# A symlink to the real bash stands in for that core: the lab's
# `herdr-core server ...` calls run the `server` stub found on PATH, and a core
# holder is a lock-taking process that then execs it. The fixture root is the
# working directory so a stray `server` file in the caller's is never run.
CORE="$TMP_ROOT/core/herdr-core"
mkdir -p "$TMP_ROOT/core"
ln -s "$(PATH=${PATH#"$TMP_ROOT/fakebin:"} command -v bash)" "$CORE"
REAL_SLEEP=$(PATH=${PATH#"$TMP_ROOT/fakebin:"} command -v sleep)
# Like a real lab core, `server stop` drains the lab's terminals.json.
cat > "$TMP_ROOT/fakebin/server" <<'SH'
#!/usr/bin/env bash
own="$XDG_STATE_HOME/herdr-core/$HC_SESSION/terminals.json"
[ "$1" != stop ] || [ ! -e "$own" ] || printf '{"holder":null,"terminals":{}}\n' > "$own"
printf '{"pid":123}\n'
SH
chmod +x "$TMP_ROOT/fakebin/server"
export FM_HC_BIN="$CORE"
mkfifo "$TMP_ROOT/hold.fifo"
cd "$TMP_ROOT"
HOLDERS=()
trap 'kill ${HOLDERS[@]+"${HOLDERS[@]}"} 2>/dev/null || true; fm_test_cleanup' EXIT
hold() { # <core|impostor> <lock|open> <session-dir>
  mkdir -p "$3"
  python3 - "$@" "$CORE" "$TMP_ROOT/hold.fifo" > "$TMP_ROOT/held" <<'PY' &
import fcntl, os, sys, time
who, mode, session, core, fifo = sys.argv[1:]
fd = os.open(os.path.join(session, "core.lock"), os.O_RDWR | os.O_CREAT)
if mode == "lock":
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
if who == "core":
    # exec keeps this pid and the locked descriptor, so /proc/locks names the
    # core binary's process; it reports held only once it runs that binary.
    os.set_inheritable(fd, True)
    os.execv(core, [core, "-c", 'echo held; read -r -t 120 _ <> "$1"', "core", fifo])
with open("/proc/self/comm", "w") as comm:
    comm.write("herdr-core")
print("held", flush=True)
time.sleep(120)
PY
  HOLDERS+=("$!")
  until grep -q held "$TMP_ROOT/held" 2>/dev/null; do
    kill -0 "$!" 2>/dev/null || fail "could not $2 $3/core.lock as $1"
    "$REAL_SLEEP" 0.05
  done
  rm -f "$TMP_ROOT/held"
}
trips() { # <session>
  refuse 'FLEET-STATE TRIPWIRE FAILED' bash "$LAB" teardown "$1"
  [ -d "$FM_HC_LAB_DIR/$1" ] || fail "tripped teardown removed evidence for $1"
}
rewrite_terminals() { # <session-dir>
  printf '{"t1":{}}\n' > "$1/terminals.tmp"
  mv "$1/terminals.tmp" "$1/terminals.json"
}
STATE="$XDG_STATE_HOME/herdr-core"
mkdir -p "$STATE/stopped"
printf '{}\n' > "$STATE/stopped/terminals.json"
hold core lock "$STATE/live"
printf '{}\n' > "$STATE/live/terminals.json"
printf '{}\n' > "$STATE/live/core.json"

lab_terminal() { # <session> <scope>: the lab core's own record of one terminal
  mkdir -p "$FM_HC_LAB_DIR/$1/env/xdg-state/herdr-core/$1"
  printf '{"next_id":2,"holder":null,"terminals":{"1":{"address":"t1","scope":"%s"}}}\n' "$2" \
    > "$FM_HC_LAB_DIR/$1/env/xdg-state/herdr-core/$1/terminals.json"
}

bash "$LAB" provision fm-hclab-quiet
# The live core's own t1 shares only its address with the lab's t1.
lab_terminal fm-hclab-quiet 7-quietscope
rewrite_terminals "$STATE/live"
printf 'transient\n' > "$STATE/live/terminals.tmp"
bash "$LAB" teardown fm-hclab-quiet || fail "a live session's own terminals.json rewrite tripped teardown"
[ ! -e "$FM_HC_LAB_DIR/fm-hclab-quiet" ] || fail 'passing teardown retained session'
rm "$STATE/live/terminals.tmp"

# Model a btrfs lock table device that differs from stat. A second fixture
# models a candidate with a colliding inode on another device: the actual
# holder binary matches but its open-file identity must still refuse it.
export REAL_AWK REAL_STAT LOCK_TABLE_PID LOCK_TABLE_INODE FD_COLLISION_PID FD_COLLISION_ID FD_COLLISION_INODE
REAL_AWK=$(command -v awk)
REAL_STAT=$(command -v stat)
cat > "$TMP_ROOT/fakebin/awk" <<'SH'
#!/usr/bin/env bash
if [ "${*: -1}" != /proc/locks ] || [ -z "${LOCK_TABLE_PID:-}" ]; then
  exec "$REAL_AWK" "$@"
fi
"$REAL_AWK" -v pid="$LOCK_TABLE_PID" -v ino="${LOCK_TABLE_INODE:-}" '
  $2 == "FLOCK" && $4 == "WRITE" && $5 == pid {
    split($6, fields, ":")
    $6 = "ff:ff:" (ino == "" ? fields[3] : ino)
  }
  { print }
' /proc/locks | "$REAL_AWK" "${@:1:$#-1}" -
SH
cat > "$TMP_ROOT/fakebin/stat" <<'SH'
#!/usr/bin/env bash
result=$("$REAL_STAT" "$@") || exit $?
case "${*: -1}" in
  /proc/"${FD_COLLISION_PID:-}"/fd/*)
    if [ "$result" = "${FD_COLLISION_ID:-}" ]; then
      # Even if the inode is equal, the foreign device must differ.
      printf '%s %s\n' "$(( ${result% *} + 1 ))" "$FD_COLLISION_INODE"
      exit 0
    fi
    ;;
esac
printf '%s\n' "$result"
SH
chmod +x "$TMP_ROOT/fakebin/awk" "$TMP_ROOT/fakebin/stat"
LOCK_TABLE_PID=${HOLDERS[0]}
LOCK_TABLE_INODE=
bash "$LAB" provision fm-hclab-btrfs
assert_grep "$LOCK_TABLE_PID $STATE/live" "$FM_HC_LAB_DIR/fm-hclab-btrfs/fleet-live.txt" "device-mismatched live core must be recognized"
rewrite_terminals "$STATE/live"
bash "$LAB" teardown fm-hclab-btrfs || fail "device mismatch tripped a proven live core's rewrite"

mkdir -p "$STATE/collision"
touch "$STATE/collision/core.lock"
printf '{}\n' > "$STATE/collision/terminals.json"
hold core lock "$TMP_ROOT/foreign-holder"
FD_COLLISION_PID=${HOLDERS[${#HOLDERS[@]}-1]}
FD_COLLISION_ID=$("$REAL_STAT" -c '%d %i' "$TMP_ROOT/foreign-holder/core.lock")
FD_COLLISION_INODE=$("$REAL_STAT" -c '%i' "$STATE/collision/core.lock")
LOCK_TABLE_PID=$FD_COLLISION_PID LOCK_TABLE_INODE=$FD_COLLISION_INODE
bash "$LAB" provision fm-hclab-collision
assert_no_grep "$STATE/collision" "$FM_HC_LAB_DIR/fm-hclab-collision/fleet-live.txt" "foreign fd with same inode must not prove liveness"
rewrite_terminals "$STATE/collision"
trips fm-hclab-collision
unset LOCK_TABLE_PID LOCK_TABLE_INODE FD_COLLISION_PID FD_COLLISION_ID FD_COLLISION_INODE
rm -f "$TMP_ROOT/fakebin/awk" "$TMP_ROOT/fakebin/stat"

# A lab write into a live session's terminals.json names the lab, so it trips.
for mark in dir socket scope; do
  bash "$LAB" provision "fm-hclab-w$mark"
  case $mark in
    dir) text="$FM_HC_LAB_DIR/fm-hclab-w$mark" ;;
    socket) text="$FM_HC_LAB_SOCK_DIR/fm-hclab-w$mark.sock" ;;
    scope) text=9-labscope; lab_terminal "fm-hclab-w$mark" "$text" ;;
  esac
  printf '{"t1":{"cwd":"%s"}}\n' "$text" > "$STATE/live/terminals.json"
  trips "fm-hclab-w$mark"
done
# A retried teardown still knows the scope the first one read before the drain.
trips fm-hclab-wscope
# JSON escapes decode to a lab mark, as a value or as a key; unparsable content trips.
bash "$LAB" provision fm-hclab-escscope
lab_terminal fm-hclab-escscope 9-labscope
printf '{"t1":{"scope":"9-lab\\u0073cope"}}\n' > "$STATE/live/terminals.json"
trips fm-hclab-escscope
bash "$LAB" provision fm-hclab-escdir
printf '{"%s":{}}\n' "${FM_HC_LAB_DIR//\//\\/}\\/fm-hclab-escdir" > "$STATE/live/terminals.json"
trips fm-hclab-escdir
bash "$LAB" provision fm-hclab-invalid
printf '{"t1":\n' > "$STATE/live/terminals.json"
trips fm-hclab-invalid
bash "$LAB" provision fm-hclab-wdelete
rm "$STATE/live/terminals.json"
trips fm-hclab-wdelete
printf '{}\n' > "$STATE/live/terminals.json"

bash "$LAB" provision fm-hclab-livecore
printf '{"lab":1}\n' > "$STATE/live/core.json"
trips fm-hclab-livecore

bash "$LAB" provision fm-hclab-livenew
printf 'x\n' > "$STATE/live/written-by-lab"
trips fm-hclab-livenew

hold core open "$STATE/openonly"
printf '{}\n' > "$STATE/openonly/terminals.json"
bash "$LAB" provision fm-hclab-openonly
rewrite_terminals "$STATE/openonly"
trips fm-hclab-openonly

hold impostor lock "$STATE/impostor"
printf '{}\n' > "$STATE/impostor/terminals.json"
bash "$LAB" provision fm-hclab-impostor
rewrite_terminals "$STATE/impostor"
trips fm-hclab-impostor

bash "$LAB" provision fm-hclab-newdir
mkdir "$STATE/written-by-lab"
printf 'x\n' > "$STATE/written-by-lab/terminals.json"
trips fm-hclab-newdir

bash "$LAB" provision fm-hclab-stopped
printf 'x\n' >> "$STATE/stopped/terminals.json"
trips fm-hclab-stopped

hold core lock "$STATE/fm-hclab-leaked"
bash "$LAB" provision fm-hclab-labnamed
printf 'x\n' > "$STATE/fm-hclab-leaked/terminals.json"
trips fm-hclab-labnamed

bash "$LAB" provision fm-hclab-restarted
kill "${HOLDERS[0]}"
wait "${HOLDERS[0]}" 2>/dev/null || true
hold core lock "$STATE/live"
trips fm-hclab-restarted
printf 'ok - live sessions keep their own terminals.json; every other write still trips\n'
