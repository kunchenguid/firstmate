#!/usr/bin/env bash
# Behavior tests for bin/fm-parallel-lib.sh: bounded batches of independent
# jobs land per-job exit statuses faithfully (including failure codes a
# caller maps to its own error class), a name with no recorded status reads
# back as missing rather than as a fabricated code, the concurrency cap
# actually bounds wall time in both directions, invalid caps fall back to
# the default, and a failed batch setup reports failure so the caller can
# run its serial path instead. Names that sanitize alike stay distinct via
# the hash suffix, a command-less submit records nothing, garbage status
# content is rejected, cleanup settles outstanding jobs, and no-argument
# calls never kill the host shell.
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
  fm_par_begin 08;  assert_equals 8 "$FM_PAR_MAX" "a leading-zero cap normalizes to decimal 8 (never an octal trap)"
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

test_colliding_names_stay_distinct() {
  # Arbitrary byte names must map to distinct status files, including the
  # reported rolling-hash collision. Empty and long names must also round-trip.
  local longname crafted_one='!\' crafted_two='";'
  longname=$(printf 'x%.0s' $(seq 1 300))
  fm_par_begin 4 || fail "fm_par_begin failed"
  fm_par_submit 'a:b' exit_with 7
  fm_par_submit 'a?b' exit_with 3
  fm_par_submit 'a b' exit_with 5
  fm_par_submit '' exit_with 9
  fm_par_submit 'job' exit_with 11
  fm_par_submit "$crafted_one" exit_with 17
  fm_par_submit "$crafted_two" exit_with 19
  fm_par_submit "$longname" exit_with 13
  fm_par_finish
  fm_par_rc 'a:b'; assert_equals 7 "$FM_PAR_RC" "name 'a:b' keeps its own status"
  fm_par_rc 'a?b'; assert_equals 3 "$FM_PAR_RC" "name 'a?b' keeps its own status"
  fm_par_rc 'a b'; assert_equals 5 "$FM_PAR_RC" "name 'a b' keeps its own status"
  fm_par_rc '';    assert_equals 9 "$FM_PAR_RC" "an empty name keeps its own status"
  fm_par_rc 'job'; assert_equals 11 "$FM_PAR_RC" "the literal name 'job' does not collide with the empty name"
  fm_par_rc "$crafted_one"; assert_equals 17 "$FM_PAR_RC" "exclamation plus backslash keeps its own status"
  fm_par_rc "$crafted_two"; assert_equals 19 "$FM_PAR_RC" "quote plus semicolon keeps its own status"
  fm_par_rc "$longname"; assert_equals 13 "$FM_PAR_RC" "a 300-char name round-trips its status"
  fm_par_cleanup
  pass "names that sanitize alike (and overlong names) still map to distinct status files"
}

test_submit_without_command_is_refused() {
  local rc=0
  fm_par_begin 2 || fail "fm_par_begin failed"
  fm_par_submit onlyname || rc=$?
  assert_equals 1 "$rc" "submitting no command returns failure instead of fabricating a status"
  fm_par_finish
  rc=0
  fm_par_rc onlyname || rc=$?
  assert_equals 1 "$rc" "the refused submit recorded no status (never a fabricated 0/alive)"
  assert_equals "" "$FM_PAR_RC" "the refused submit leaves FM_PAR_RC empty"
  fm_par_cleanup
  pass "submitting a name with no command is refused and records nothing"
}

test_garbage_status_file_is_rejected() {
  local rc=0
  fm_par_begin 2 || fail "fm_par_begin failed"
  fm_par_submit g exit_with 4
  fm_par_finish
  fm_par_sanitize g
  printf '1-2' > "$FM_PAR_DIR/$FM_PAR_NAME.rc"
  fm_par_rc g || rc=$?
  assert_equals 1 "$rc" "a status file holding '1-2' is rejected, not parsed by the caller"
  assert_equals "" "$FM_PAR_RC" "a rejected status leaves FM_PAR_RC empty"
  fm_par_cleanup
  pass "status validation accepts digits only; dash garbage reads back as missing"
}

test_cleanup_waits_and_begin_refuses_reentry() {
  local start elapsed rc=0 dir
  fm_par_begin 2 || fail "fm_par_begin failed"
  dir=$FM_PAR_DIR
  fm_par_begin 2 || rc=$?
  assert_equals 1 "$rc" "beginning a second batch while one is active is refused"
  fm_par_submit slow sleep 2
  start=$(date +%s)
  fm_par_cleanup
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -ge 1 ] || fail "cleanup returned after ${elapsed}s with a 2s job still running (it must settle outstanding jobs)"
  assert_absent "$dir" "cleanup removes the batch dir after settling jobs"
  pass "cleanup waits for outstanding jobs and a second begin is refused while active"
}

test_no_arg_calls_do_not_kill_the_shell() {
  # Under set -u a bare $1 in an entry point exits the whole shell (127);
  # the lib's crash-isolation premise forbids that. Each call runs so a
  # regression shows up as a wrong code/name here, not a dead test shell.
  local out rc=0
  out=$(fm_par_sanitize; printf %s "$FM_PAR_NAME") || rc=$?
  assert_equals 0 "$rc" "fm_par_sanitize with no argument must not kill the shell"
  assert_equals "job" "$out" "fm_par_sanitize with no argument yields the empty-name file stem"
  rc=0
  ( fm_par_rc ) 2>/dev/null || rc=$?
  assert_equals 1 "$rc" "fm_par_rc with no argument reports missing (rc 1), never 127"
  pass "no-argument entry-point calls degrade gracefully instead of killing the shell"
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
  test_colliding_names_stay_distinct \
  test_submit_without_command_is_refused \
  test_garbage_status_file_is_rejected \
  test_cleanup_waits_and_begin_refuses_reentry \
  test_no_arg_calls_do_not_kill_the_shell \
  test_cleanup_is_idempotent
