#!/usr/bin/env bash
# Behavior tests for bin/fm-parallel-lib.sh: bounded batches of independent
# jobs land per-job exit statuses faithfully (including failure codes a
# caller maps to its own error class), a name with no recorded status reads
# back as missing rather than as a fabricated code, the concurrency cap
# actually bounds wall time in both directions, invalid caps fall back to
# the default, and a failed batch setup reports failure so the caller can
# run its serial path instead.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=bin/fm-parallel-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-parallel-lib.sh"

exit_with() { bash -c 'exit "$1"' _ "$1"; }

test_statuses_land_per_job() {
  fm_par_begin 4 || fail "fm_par_begin failed"
  fm_par_submit ok exit_with 0
  fm_par_submit bad exit_with 3
  fm_par_submit worse exit_with 124
  fm_par_finish
  fm_par_rc ok;    assert_equals 0 "$FM_PAR_RC" "a zero exit reads back as 0"
  fm_par_rc bad;   assert_equals 3 "$FM_PAR_RC" "a failure exit reads back verbatim"
  fm_par_rc worse; assert_equals 124 "$FM_PAR_RC" "a bound-style 124 reads back verbatim"
  fm_par_cleanup
  pass "per-job exit statuses (0, 3, 124) land and read back per name"
}

test_missing_status_reads_as_missing() {
  local rc=0
  fm_par_begin 2 || fail "fm_par_begin failed"
  fm_par_submit present exit_with 5
  fm_par_finish
  fm_par_rc never-submitted || rc=$?
  assert_equals 1 "$rc" "an unsubmitted name reports missing"
  assert_equals "" "$FM_PAR_RC" "a missing status leaves FM_PAR_RC empty, never a fabricated code"
  fm_par_cleanup
  pass "a job with no recorded status reads back as missing (rc 1, empty), not as a code"
}

test_unsafe_name_round_trips() {
  fm_par_begin 2 || fail "fm_par_begin failed"
  fm_par_submit "weird name/x" exit_with 7
  fm_par_finish
  fm_par_rc "weird name/x"
  assert_equals 7 "$FM_PAR_RC" "a name needing sanitization still maps submit and rc to the same status file"
  fm_par_cleanup
  pass "job names flow through the same sanitization on submit and on read-back"
}

test_cap_bounds_wall_time() {
  local start elapsed i
  # Six 1-second jobs under a cap of 6 pay ~1s, not ~6s. Whole-second clock:
  # serial would measure >= 5 even with coarse rounding; parallel <= 2.
  start=$(date +%s)
  fm_par_begin 6 || fail "fm_par_begin failed"
  for i in 1 2 3 4 5 6; do fm_par_submit "job-$i" sleep 1; done
  fm_par_finish
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -le 2 ] || fail "cap 6 ran six 1s jobs in ${elapsed}s (expected <= 2s; serial is ~6s)"
  fm_par_cleanup

  # The same shape under a cap of 1 pays the serial cost: batch-wait after
  # every submit means three 1s jobs measure >= 2 whole seconds.
  start=$(date +%s)
  fm_par_begin 1 || fail "fm_par_begin failed"
  for i in 1 2 3; do fm_par_submit "seq-$i" sleep 1; done
  fm_par_finish
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -ge 2 ] || fail "cap 1 ran three 1s jobs in ${elapsed}s (expected >= 2s; the cap did not serialize)"
  fm_par_cleanup
  pass "the concurrency cap bounds wall time in both directions (parallel ~1s, cap-1 serial ~3s)"
}

test_invalid_caps_fall_back_to_default() {
  fm_par_begin abc; assert_equals 8 "$FM_PAR_MAX" "a non-numeric cap falls back to 8"
  fm_par_cleanup
  fm_par_begin 0;   assert_equals 8 "$FM_PAR_MAX" "a zero cap falls back to 8 (never serial-by-accident, never unbounded)"
  fm_par_cleanup
  fm_par_begin 999; assert_equals 32 "$FM_PAR_MAX" "an oversized cap clamps to 32"
  fm_par_cleanup
  pass "invalid caps fall back to the default and oversized caps clamp"
}

test_failed_begin_reports_for_serial_fallback() {
  local rc=0
  TMPDIR="$ROOT/tests-does-not-exist-dir" fm_par_begin 4 || rc=$?
  assert_equals 1 "$rc" "a batch setup that cannot create its dir reports failure"
  [ -z "$FM_PAR_DIR" ] || fail "a failed begin leaves no usable batch dir behind"
  rc=0
  fm_par_submit orphan exit_with 0 || rc=$?
  assert_equals 1 "$rc" "submitting with no active batch fails instead of running untracked"
  pass "a failed fm_par_begin reports rc 1 so callers fall back to their serial path"
}

test_cleanup_is_idempotent() {
  fm_par_begin 2 || fail "fm_par_begin failed"
  local dir=$FM_PAR_DIR
  fm_par_cleanup
  assert_absent "$dir" "cleanup removes the batch dir"
  fm_par_cleanup
  pass "fm_par_cleanup removes the batch dir and tolerates being called twice"
}

fm_test_run \
  test_statuses_land_per_job \
  test_missing_status_reads_as_missing \
  test_unsafe_name_round_trips \
  test_cap_bounds_wall_time \
  test_invalid_caps_fall_back_to_default \
  test_failed_begin_reports_for_serial_fallback \
  test_cleanup_is_idempotent
