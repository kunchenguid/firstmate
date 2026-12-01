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
TMP_ROOT=$(fm_test_tmproot fm-primary-boot)
FIXTURE="$TMP_ROOT/home"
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
holder=
cleanup() {
  [ -z "$holder" ] || { kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; }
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
kill "$holder"; wait "$holder" 2>/dev/null || true; holder=
rm "$FIXTURE/state/.lock"
pass 'live primary stands down before endpoint or attempt creation'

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

rm "$TMP_ROOT/bin/claude"
cat > "$TMP_ROOT/bin/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$PWD" "$FM_HOME" "${FM_BACKEND-unset}"
SH
chmod +x "$TMP_ROOT/bin/claude"
FM_BACKEND=tmux bash "$ROOT/bin/fm-primary-boot.sh" --pane "$FIXTURE///" > "$TMP_ROOT/out"
assert_equals "$(cat "$TMP_ROOT/out")" "$(printf '%s\n' "$FIXTURE" "$FIXTURE" unset)"
if bash "$ROOT/bin/fm-primary-boot.sh" --pane "$FIXTURE" isolated-test > "$TMP_ROOT/out" 2>&1; then
  fail 'pane entry accepted a session argument'
fi
assert_absent "$BOOT_TEST_HERDR_CALLS"
pass 'pane entry starts Claude with only the normalized home and its backend config'

printf 'tmux\nherdr\n' > "$FIXTURE/config/backend"
if FM_BACKEND=herdr run_boot > "$TMP_ROOT/out" 2>&1; then fail 'ambient Herdr backend overrode home config'; fi
assert_contains "$(cat "$TMP_ROOT/out")" 'home backend must be herdr'
assert_absent "$BOOT_TEST_HERDR_CALLS"
pass 'home backend admission requires the first explicit config value'
