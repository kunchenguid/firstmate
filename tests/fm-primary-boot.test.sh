#!/usr/bin/env bash
# Linux boot-launch safety: held/unknown locks, concurrent activation, and
# same-boot quarantine all stop before any Herdr operation. Cold launch and
# real Claude Stop-hook/check delivery are exercised separately in a live lab.
# shellcheck disable=SC2016 # Fixture child expands its own parameters.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
if [ ! -f /proc/sys/kernel/random/boot_id ] || ! command -v flock >/dev/null; then
  echo 'skip: Linux boot id and flock required'
  exit 0
fi
command -v jq >/dev/null || { echo 'skip: jq not found (required by the Herdr adapter)'; exit 0; }
TMP_ROOT=$(fm_test_tmproot fm-primary-boot)
FIXTURE="$TMP_ROOT/home with spaces"
mkdir -p "$FIXTURE/state" "$FIXTURE/config/monitoring-autostart" "$TMP_ROOT/bin"
git init -q "$FIXTURE"
touch "$FIXTURE/AGENTS.md"
ln -s "$ROOT/bin" "$FIXTURE/bin"
printf 'herdr\n' > "$FIXTURE/config/backend"
cat > "$TMP_ROOT/bin/herdr" <<'SH'
#!/usr/bin/env bash
echo called >> "$BOOT_TEST_HERDR_CALLS"
exit 99
SH
chmod +x "$TMP_ROOT/bin/herdr"
export BOOT_TEST_HERDR_CALLS="$TMP_ROOT/herdr-calls"
export PATH="$TMP_ROOT/bin:$PATH"
unset FM_BACKEND_HERDR_BIN FM_BACKEND_HERDR_CLIENT_SESSION
holder=
successor=
cleanup() {
  local pid
  for pid in "$holder" "$successor"; do
    [ -n "$pid" ] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  fm_test_cleanup
}
trap cleanup EXIT
run_boot() { bash "$ROOT/bin/fm-primary-boot.sh" "${1:-$FIXTURE}" isolated-test; }

printf 'malformed\n' > "$FIXTURE/state/.lock"
if run_boot > "$TMP_ROOT/out" 2>&1; then fail 'malformed lock accepted'; fi
assert_contains "$(cat "$TMP_ROOT/out")" 'refused: primary lock is unknown'
assert_equals "$(cat "$FIXTURE/state/.lock")" malformed
assert_absent "$BOOT_TEST_HERDR_CALLS"
pass 'malformed lock refuses without mutation or Herdr calls'

# A real live non-harness process is uncertainty, never permission to reclaim.
sleep 120 &
holder=$!
printf '%s\n' "$holder" > "$FIXTURE/state/.lock"
if run_boot > "$TMP_ROOT/out" 2>&1; then fail 'unknown live lock accepted'; fi
assert_absent "$BOOT_TEST_HERDR_CALLS"
kill "$holder"; wait "$holder" 2>/dev/null || true; holder=
pass 'unknown live lock refuses'

# Exercise the shared classifier with a real process under a harness basename.
ln -s "$(command -v bash)" "$TMP_ROOT/bin/claude"
mkfifo "$TMP_ROOT/hold"
"$TMP_ROOT/bin/claude" -c 'read -r _ < "$1"' _ "$TMP_ROOT/hold" &
holder=$!
printf '%s\n' "$holder" > "$FIXTURE/state/.lock"
printf '\n \t herdr \t\n tmux\n' > "$FIXTURE/config/backend"
FM_BACKEND=tmux run_boot "$FIXTURE///" > "$TMP_ROOT/out"
assert_equals "$(cat "$TMP_ROOT/out")" "stand-down: primary pid=$holder already owns $FIXTURE"
assert_equals "$(cat "$FIXTURE/state/.lock")" "$holder"
assert_absent "$BOOT_TEST_HERDR_CALLS"
assert_absent "$FIXTURE/config/monitoring-autostart/attempt"
pass 'live primary stands down before endpoint or attempt creation'

printf 'herdr\n' > "$FIXTURE/config/backend"
printf '%s proc-starttime=1\n' "$holder" > "$FIXTURE/state/.lock-start"
run_boot > "$TMP_ROOT/out" 2>&1 || true
assert_not_contains "$(cat "$TMP_ROOT/out")" 'stand-down' 'reused pid stood the launcher down'
assert_present "$BOOT_TEST_HERDR_CALLS" 'launcher never reached Herdr'
rm "$FIXTURE/state/.lock" "$FIXTURE/state/.lock-start" "$BOOT_TEST_HERDR_CALLS"
pass 'a reused pid does not stand the launcher down'

exec 8>"$FIXTURE/config/monitoring-autostart/activation.lock"
flock -n 8
run_boot > "$TMP_ROOT/out"
assert_contains "$(cat "$TMP_ROOT/out")" 'activation already running'
assert_absent "$BOOT_TEST_HERDR_CALLS"
flock -u 8
exec 8>&-
pass 'concurrent activation stands down'

printf '#!/usr/bin/env bash\nexit 71\n' > "$TMP_ROOT/bin/flock"
chmod +x "$TMP_ROOT/bin/flock"
if run_boot > "$TMP_ROOT/out" 2>&1; then
  fail 'lock tool failure reported success'
else
  assert_equals "$?" 71
fi
assert_absent "$BOOT_TEST_HERDR_CALLS"
assert_absent "$FIXTURE/config/monitoring-autostart/attempt"
rm "$TMP_ROOT/bin/flock"
pass 'activation lock tool failure propagates before launch'

cat /proc/sys/kernel/random/boot_id > "$FIXTURE/config/monitoring-autostart/attempt"
if run_boot > "$TMP_ROOT/out" 2>&1; then fail 'same-boot attempt repeated'; fi
assert_contains "$(cat "$TMP_ROOT/out")" 'this boot already attempted'
assert_absent "$BOOT_TEST_HERDR_CALLS"
pass 'ambiguous same-boot attempt refuses another endpoint'

if bash "$ROOT/bin/fm-primary-boot.sh" --pane "$FIXTURE" isolated-test > "$TMP_ROOT/out" 2>&1; then
  fail 'pane entry accepted a session argument'
fi
assert_absent "$BOOT_TEST_HERDR_CALLS"
pass 'pane entry rejects a session argument'

printf 'tmux\nherdr\n' > "$FIXTURE/config/backend"
if FM_BACKEND=herdr run_boot > "$TMP_ROOT/out" 2>&1; then fail 'ambient Herdr backend overrode home config'; fi
assert_contains "$(cat "$TMP_ROOT/out")" 'home backend must be herdr'
assert_absent "$BOOT_TEST_HERDR_CALLS"
pass 'home backend admission requires the first explicit config value'

rm "$FIXTURE/config/monitoring-autostart/attempt" "$TMP_ROOT/bin/claude"
printf '\n \t herdr \t\n tmux\n' > "$FIXTURE/config/backend"
install -m 755 "$ROOT/bin/fm-primary-boot.sh" "$FIXTURE/config/monitoring-autostart/launch.sh"
printf '%s\n' "$holder" > "$TMP_ROOT/primary-pid"
sleep 120 &
successor=$!
seed_watcher() {
  local lock=$1 pid=$2
  mkdir "$lock"
  printf '%s\n' "$pid" > "$lock/pid"
  printf '%s\n' "$FIXTURE" > "$lock/fm-home"
  printf '%s\n' "$FIXTURE/bin/fm-watch.sh" > "$lock/watcher-path"
  FM_HOME="$FIXTURE" bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$pid" > "$lock/pid-identity"
}
seed_watcher "$FIXTURE/state/watch-early" "$$"
seed_watcher "$FIXTURE/state/watch-successor" "$successor"

BOOT_TEST_REAL_STAT=$(command -v stat)
BOOT_TEST_BEAT=$(date +%s)
export BOOT_TEST_REAL_STAT BOOT_TEST_BEAT BOOT_TEST_ROOT="$TMP_ROOT" BOOT_TEST_HOME="$FIXTURE"
cat > "$TMP_ROOT/bin/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$PWD" "$FM_HOME" "${FM_BACKEND-unset}"
SH
cat > "$TMP_ROOT/bin/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
[[ "$HERDR_SESSION" == isolated-test && "${*: -2}" == '--session isolated-test' ]] || exit 99
printf '%s %s\n' "$1" "$2" >> "$BOOT_TEST_HERDR_CALLS"
case "$1 $2" in
  'status --json') printf '%s\n' '{"server":{"running":true}}' ;;
  'workspace create') printf '%s\n' '{"result":{"root_pane":{"pane_id":"boot-test-pane"}}}' ;;
  'pane run')
    [ "$3" = boot-test-pane ] || exit 99
    cd "$BOOT_TEST_ROOT"
    FM_HOME="$BOOT_TEST_ROOT" FM_BACKEND=tmux bash -c "$4" > "$BOOT_TEST_ROOT/claude-out"
    cp "$BOOT_TEST_ROOT/primary-pid" "$BOOT_TEST_HOME/state/.lock"
    ln -s watch-early "$BOOT_TEST_HOME/state/.watch.lock"
    touch -d "@$((BOOT_TEST_BEAT - 10))" "$BOOT_TEST_HOME/state/.last-watcher-beat"
    ;;
  *) exit 99 ;;
esac
SH
cat > "$TMP_ROOT/bin/stat" <<'SH'
#!/usr/bin/env bash
set -eu
state="$BOOT_TEST_HOME/state"
if [[ "${!#}" == "$state/.last-watcher-beat" && "$state/.watch.lock" -ef "$state/watch-early" ]]; then
  "$BOOT_TEST_REAL_STAT" "$@"
  ln -sfn watch-successor "$state/.watch.lock"
  rm "$state/.last-watcher-beat"
  touch -d "@$BOOT_TEST_BEAT" "$state/.last-watcher-beat"
  exit 0
fi
exec "$BOOT_TEST_REAL_STAT" "$@"
SH
chmod +x "$TMP_ROOT/bin/claude" "$TMP_ROOT/bin/stat"

run_boot "$FIXTURE///" > "$TMP_ROOT/out"
assert_equals "$(cat "$BOOT_TEST_HERDR_CALLS")" $'status --json\nworkspace create\npane run'
assert_equals "$(cat "$TMP_ROOT/claude-out")" "$(printf '%s\n' "$FIXTURE" "$FIXTURE" unset)"
pass 'outer launch runs the pane command and starts Claude in the selected home'
assert_contains "$(cat "$TMP_ROOT/out")" "ready: primary=$holder watcher=$successor beat=$BOOT_TEST_BEAT "
assert_contains "$(cat "$FIXTURE/config/monitoring-autostart/attempt")" \
  "watcher=$successor"$'\n'"first_observed_beat_epoch=$BOOT_TEST_BEAT"
pass 'readiness retries when the watcher changes during heartbeat sampling'
