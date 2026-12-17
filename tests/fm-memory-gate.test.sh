#!/usr/bin/env bash
# Behavioral coverage for bin/fm-memory-gate.sh: the macOS and Linux readers,
# both inclusive limits, the flags, and a deferral when a reading is missing.
# memory_pressure and sysctl are PATH fakes that print fixture readings.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-memory-gate)
GATE="$ROOT/bin/fm-memory-gate.sh"
FAKE=$(fm_fakebin "$TMP_ROOT")
trap fm_test_cleanup EXIT

cat > "$FAKE/memory_pressure" <<'SH'
#!/usr/bin/env bash
[ -n "$FM_FAKE_FREE" ] || exit 1
printf 'The system has 38654705664 (2359296 pages with a page size of 16384).\n'
printf 'System-wide memory free percentage: %s%%\n' "$FM_FAKE_FREE"
SH
cat > "$FAKE/sysctl" <<'SH'
#!/usr/bin/env bash
[ -n "$FM_FAKE_SWAP" ] || exit 1
printf 'total = 8192.00M  used = %s  free = 1.00M  (encrypted)\n' "$FM_FAKE_SWAP"
SH
chmod +x "$FAKE/memory_pressure" "$FAKE/sysctl"

OUT='' RC=0
gate() {  # <free-pct> <swap-used> [os] [args...]
  local free=$1 swap=$2 os=${3:-Darwin}
  shift 3 2>/dev/null || shift $#
  RC=0
  OUT=$(PATH="$FAKE:$BASE_PATH" FM_FAKE_FREE="$free" FM_FAKE_SWAP="$swap" FM_TEST_SEAM=1 \
    FM_MEMORY_GATE_OS="$os" FM_MEMORY_GATE_MEMINFO="$TMP_ROOT/meminfo" "$GATE" "$@" 2>&1) || RC=$?
}

test_macos_limits_are_inclusive() {
  gate 25 4095.99M Darwin
  assert_equals 0 "$RC" "25% free and swap under 4096 MB must admit: $OUT"
  assert_contains "$OUT" "memory-gate: verdict=admit mem_free_pct=25 swap_used_mb=4095 min_free_pct=25 max_swap_mb=4096" "the verdict line"
  gate 24 0.00M Darwin
  assert_equals 75 "$RC" "24% free must defer"
  assert_contains "$OUT" "deferred: memory: free memory 24% is under 25%" "the free-memory term"
  gate 60 4.00G Darwin
  assert_equals 75 "$RC" "4 GiB of swap must defer"
  assert_contains "$OUT" "deferred: memory: swap used 4096 MB is at or over 4096 MB" "the swap term"
  gate 10 9.00G Darwin
  assert_contains "$OUT" "free memory 10% is under 25%; swap used 9216 MB is at or over 4096 MB" "both terms are named"
  pass "on macOS both limits are inclusive and every failed term is named"
}

test_flags_change_the_limits() {
  gate 30 100.00M Darwin --min-free-pct 40
  assert_equals 75 "$RC" "--min-free-pct 40 must defer at 30%"
  gate 30 100.00M Darwin --max-swap-mb 50
  assert_equals 75 "$RC" "--max-swap-mb 50 must defer at 100 MB"
  gate 30 100.00M Darwin --min-free-pct x
  assert_equals 2 "$RC" "a malformed flag is a usage error"
  pass "the flags set the limits and a malformed one is a usage error"
}

test_linux_reader() {
  printf 'MemTotal: 1000000 kB\nMemAvailable: 300000 kB\nSwapTotal: 8388608 kB\nSwapFree: 8388608 kB\n' > "$TMP_ROOT/meminfo"
  gate '' '' Linux
  assert_equals 0 "$RC" "30% available and no swap must admit on Linux: $OUT"
  assert_contains "$OUT" "mem_free_pct=30 swap_used_mb=0 " "the Linux readings"
  printf 'MemTotal: 1000000 kB\nMemAvailable: 300000 kB\nSwapTotal: 8388608 kB\nSwapFree: 2097152 kB\n' > "$TMP_ROOT/meminfo"
  gate '' '' Linux
  assert_equals 75 "$RC" "6 GiB of Linux swap must defer"
  local bad
  for bad in 'SwapTotal: bogus kB\nSwapFree: 0 kB' 'SwapTotal: 8388608 kB\nSwapFree: -1 kB' \
    'SwapTotal: 1024 kB\nSwapFree: 1500 kB' 'SwapTotal: 8388608 kB' \
    'SwapTotal: 8388608 MB\nSwapFree: 8388608 MB' \
    'SwapTotal: 8388608 kB\nSwapFree: 8388608 MB'; do
    printf 'MemTotal: 1000000 kB\nMemAvailable: 300000 kB\n%b\n' "$bad" > "$TMP_ROOT/meminfo"
    gate '' '' Linux
    assert_equals 75 "$RC" "malformed or inconsistent swap must defer: $bad"
    assert_contains "$OUT" "swap use is unreadable" "the swap reading stays unknown: $bad"
  done
  for bad in 'MemTotal: x kB\nMemAvailable: 300000 kB' 'MemTotal: 1000 kB\nMemAvailable: 2000 kB' \
    'MemTotal: 1000000 MB\nMemAvailable: 300000 MB' \
    'MemTotal: 1000000 kB\nMemAvailable: 300000 MB'; do
    printf '%b\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' "$bad" > "$TMP_ROOT/meminfo"
    gate '' '' Linux
    assert_equals 75 "$RC" "malformed or inconsistent memory must defer: $bad"
    assert_contains "$OUT" "free memory is unreadable" "the memory reading stays unknown: $bad"
  done
  pass "the Linux reader uses MemAvailable and SwapTotal - SwapFree and refuses malformed or inconsistent fields"
}

test_unreadable_defers() {
  gate '' 0.00M Darwin
  assert_equals 75 "$RC" "an unreadable free percentage must defer"
  assert_contains "$OUT" "free memory is unreadable" "the unreadable term"
  gate 60 '' Darwin
  assert_equals 75 "$RC" "an unreadable swap reading must defer"
  assert_contains "$OUT" "swap use is unreadable" "the unreadable swap term"
  pass "an unmeasured host is deferred, never admitted"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit 0
fi

fm_test_run \
  test_macos_limits_are_inclusive \
  test_flags_change_the_limits \
  test_linux_reader \
  test_unreadable_defers
