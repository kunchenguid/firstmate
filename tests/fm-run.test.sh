#!/usr/bin/env bash
# tests/fm-run.test.sh - bin/fm-run.sh, the two-phase detached runner.
#
# The entry point exists because a tool call can be aborted while the command
# under it runs to completion, and reading that abort as the command's failure
# invites a re-run of finished work. These tests pin the contract that makes
# that impossible:
#   1. The verdict comes from the runner's own completion record: exit 0 is
#      DONE, a nonzero exit is NOT_DONE/failed with that exact code, a job still
#      executing is NOT_DONE/running, and no record at all is UNKNOWN - never
#      DONE, and never a failure the caller could mistake for "run it again".
#   2. Reading is idempotent: repeating `read` on the same job returns the same
#      verdict, because it only reads files the runner wrote.
#   3. One key is one run. A second `start` on a live key refuses, a second
#      `start` on a finished key refuses, and only a deliberate `--replace`
#      starts another run - so a lost output cannot become a duplicate
#      execution.
#   4. An aborted call cannot lose the result: the job outlives a SIGKILL of
#      the whole process group that started it, runs exactly once, and is read
#      afterwards.
#   5. The requesting chain is recorded and handed to the command, because a
#      detached command that kills processes by directory would otherwise no
#      longer be able to spare the caller.
#   6. A crashed run cannot wedge its key: a lock whose runner is provably gone
#      is cleared, and retention prunes a dead job together with its key
#      pointer.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUN="$ROOT/bin/fm-run.sh"
TMP_ROOT=$(fm_test_tmproot fm-run)

new_home() {  # <name>; echoes a home directory with its own state/
  local home
  home="$TMP_ROOT/$1"
  mkdir -p "$home/state"
  printf '%s\n' "$home"
}

cli() {  # <home> <args...>
  local home=$1
  shift
  FM_STATE_OVERRIDE="$home/state" bash "$RUN" "$@"
}

# read_block <home> <key>: the whole `read` output, whatever its exit code.
read_block() {  # <home> <key> [extra args...]
  local home=$1 key=$2
  shift 2
  FM_STATE_OVERRIDE="$home/state" bash "$RUN" read --key "$key" "$@" 2>/dev/null || true
}

block_field() {  # <block> <field>
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -n 1
}

# wait_terminal <home> <key> [polls]: poll `read` until the job stops running.
wait_terminal() {  # sets FM_BLOCK
  local home=$1 key=$2 polls=${3:-100} i=0
  FM_BLOCK=''
  while [ "$i" -lt "$polls" ]; do
    FM_BLOCK=$(read_block "$home" "$key")
    case "$(block_field "$FM_BLOCK" state)" in
      running) ;;
      *) return 0 ;;
    esac
    sleep 0.2
    i=$((i + 1))
  done
  return 0
}

job_dir() {  # <home> <key>
  local home=$1 key=$2 job
  job=$(head -n 1 "$home/state/detached/keys/$key" 2>/dev/null || true)
  printf '%s' "$home/state/detached/jobs/$job"
}

STRAY_PIDS=()
kill_strays() {
  local pid
  for pid in "${STRAY_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -KILL "$pid" 2>/dev/null || true
  done
}
trap 'kill_strays; fm_test_cleanup' EXIT

test_success_reports_done() {
  local home block
  home=$(new_home success)
  cli "$home" start --key ok -- /bin/sh -c 'printf "job output\n"; exit 0' > "$home/start.out" \
    || fail "success: start failed: $(cat "$home/start.out")"
  wait_terminal "$home" ok
  block=$FM_BLOCK
  assert_equals "DONE" "$(block_field "$block" VERDICT)" "success: verdict should be DONE$block"
  assert_equals "done" "$(block_field "$block" state)" "success: state should be done"
  assert_equals "0" "$(block_field "$block" exit)" "success: exit code should be 0"
  cli "$home" read --key ok --tail 5 > "$home/read.out" 2>&1 \
    || fail "success: reading a finished DONE job should exit 0"
  assert_grep "job output" "$home/read.out" "success: --tail did not show the command's output"
  # Reading twice must be a repeat of the same answer, never a new run.
  cli "$home" read --key ok > "$home/read2.out" 2>&1
  assert_grep "VERDICT=DONE" "$home/read2.out" "success: a repeated read changed the verdict"
  pass "a command that exits 0 is reported DONE from its own completion record"
}

test_failure_is_not_done_with_its_exit_code() {
  local home block rc=0
  home=$(new_home failure)
  cli "$home" start --key bad -- /bin/sh -c 'printf "boom\n" >&2; exit 7' > /dev/null
  wait_terminal "$home" bad
  block=$FM_BLOCK
  assert_equals "NOT_DONE" "$(block_field "$block" VERDICT)" "failure: verdict should be NOT_DONE$block"
  assert_equals "failed" "$(block_field "$block" state)" "failure: state should be failed"
  assert_equals "7" "$(block_field "$block" exit)" "failure: the recorded exit code should be 7"
  cli "$home" read --key bad > /dev/null 2>&1 || rc=$?
  assert_equals "1" "$rc" "failure: reading a failed job should exit 1"
  pass "a nonzero exit is reported as a failure carrying the command's own exit code"
}

test_running_then_signalled_is_never_reported_as_success() {
  local home block rc=0 job pid
  home=$(new_home running)
  cli "$home" start --key slow -- /bin/sh -c 'sleep 300' > /dev/null
  wait_terminal "$home" slow 10
  block=$FM_BLOCK
  assert_equals "NOT_DONE" "$(block_field "$block" VERDICT)" "running: verdict should be NOT_DONE$block"
  assert_equals "running" "$(block_field "$block" state)" "running: state should be running"
  cli "$home" read --key slow > /dev/null 2>&1 || rc=$?
  assert_equals "75" "$rc" "running: reading a live job should exit 75"
  job=$(job_dir "$home" slow)
  pid=$(cat "$job/pid" 2>/dev/null || true)
  [ -n "$pid" ] || fail "running: the job never recorded a runner pid"
  kill -TERM "$pid"
  sleep 0.5
  wait_terminal "$home" slow 20
  block=$FM_BLOCK
  assert_equals "UNKNOWN" "$(block_field "$block" VERDICT)" "running: a signalled runner should be UNKNOWN$block"
  assert_equals "runner_signalled" "$(block_field "$block" reason)" \
    "running: the reason should name the signal, not a completion"
  pass "a live job reads as running, and one whose runner was signalled reads as UNKNOWN"
}

test_missing_completion_record_is_unknown() {
  local home block rc=0
  home=$(new_home missing-record)
  # A job that was forked and then killed before it could run: the record exists,
  # the runner does not, and there is no completion record to trust.
  cli "$home" start --key dead -- /bin/sh -c 'sleep 300' > /dev/null
  kill -KILL "$(cat "$(job_dir "$home" dead)/pid" 2>/dev/null)" 2>/dev/null || true
  sleep 0.3
  wait_terminal "$home" dead 20
  block=$FM_BLOCK
  assert_equals "UNKNOWN" "$(block_field "$block" VERDICT)" "missing-record: a dead runner must be UNKNOWN$block"
  cli "$home" read --key dead > /dev/null 2>&1 || rc=$?
  assert_equals "2" "$rc" "missing-record: UNKNOWN should exit 2"
  # A torn completion record is equally UNKNOWN: presence alone is never proof.
  printf 'exit=\n' > "$(job_dir "$home" dead)/done"
  block=$(read_block "$home" dead)
  assert_equals "UNKNOWN" "$(block_field "$block" VERDICT)" \
    "missing-record: an unreadable completion record must be UNKNOWN$block"
  assert_equals "completion_record_unreadable" "$(block_field "$block" reason)" \
    "missing-record: the reason should name the unreadable record"
  pass "a job with no usable completion record reads UNKNOWN, never DONE and never a failure"
}

test_unknown_key_is_unknown() {
  local home block rc=0
  home=$(new_home unknown-key)
  block=$(read_block "$home" never-started)
  assert_equals "UNKNOWN" "$(block_field "$block" VERDICT)" "unknown-key: an unrecorded key must be UNKNOWN$block"
  assert_equals "no_job_record_for_key" "$(block_field "$block" reason)" \
    "unknown-key: the reason should say the key has no record"
  cli "$home" read --key never-started > /dev/null 2>&1 || rc=$?
  assert_equals "2" "$rc" "unknown-key: an unrecorded key should exit 2"
  pass "reading a key that never ran is UNKNOWN rather than an implied success or failure"
}

test_a_second_start_for_the_same_key_refuses() {
  local home rc=0
  home=$(new_home one-key-one-run)
  cli "$home" start --key once -- /bin/sh -c "printf x >> '$home/runs'; sleep 2" > /dev/null
  rc=0
  cli "$home" start --key once -- /bin/sh -c "printf x >> '$home/runs'; exit 0" > "$home/refuse.out" 2>&1 || rc=$?
  assert_equals "6" "$rc" "one-key-one-run: a second start on a live key should refuse (exit 6): $(cat "$home/refuse.out")"
  assert_grep "already has a run in flight" "$home/refuse.out" \
    "one-key-one-run: the refusal should say a run is in flight"
  assert_grep "read it with:" "$home/refuse.out" \
    "one-key-one-run: the refusal should point at read instead of a re-run"
  wait_terminal "$home" once
  rc=0
  cli "$home" start --key once -- /bin/sh -c "printf x >> '$home/runs'; exit 0" > "$home/refuse2.out" 2>&1 || rc=$?
  assert_equals "6" "$rc" "one-key-one-run: a second start on a finished key should refuse too"
  assert_grep "already has a recorded run" "$home/refuse2.out" \
    "one-key-one-run: the second refusal should name the recorded run"
  sleep 0.3
  assert_equals "x" "$(cat "$home/runs" 2>/dev/null)" \
    "one-key-one-run: the command must have run exactly once across the three starts"
  cli "$home" start --key once --replace -- /bin/sh -c "printf y >> '$home/runs'; exit 0" > /dev/null \
    || fail "one-key-one-run: --replace should start a new run deliberately"
  wait_terminal "$home" once
  assert_equals "xy" "$(cat "$home/runs" 2>/dev/null)" \
    "one-key-one-run: only the deliberate --replace run may execute a second time"
  pass "one key is one run: a repeat start refuses until the caller says --replace"
}

# The core promise: the tool call that started a long command can be killed
# outright, and the command still finishes exactly once with a readable verdict.
test_an_aborted_call_still_delivers_its_result() {
  local home block
  home=$(new_home aborted-call)
  cat > "$home/launcher.sh" <<EOF
#!/usr/bin/env bash
# A launcher leading its own process group, killed the way an aborted tool call
# kills its work: after the run is started, SIGKILL to the whole group.
set -m
bash -c '
  FM_STATE_OVERRIDE="$home/state" bash "$RUN" start --key aborted -- /bin/sh -c "printf x >> $home/runs; sleep 1; exit 0" >/dev/null 2>&1
  pg=\$(ps -o pgid= -p \$\$ | tr -d " ")
  kill -KILL -\$pg 2>/dev/null
' &
wait
EOF
  bash "$home/launcher.sh" > "$home/launcher.out" 2>&1
  # The starting call is gone; the job it started is not, and neither is its
  # record. This is the whole point of the two-phase design.
  wait_terminal "$home" aborted 100
  block=$FM_BLOCK
  assert_equals "DONE" "$(block_field "$block" VERDICT)" \
    "aborted-call: the job must survive a group kill of the starting call$block"
  sleep 0.3
  assert_equals "x" "$(cat "$home/runs" 2>/dev/null)" \
    "aborted-call: the command must have run exactly once, not zero and not twice"
  pass "a job survives the SIGKILL of the call that started it, runs once, and reports DONE"
}

test_the_requesting_chain_is_handed_to_the_command() {
  local home block chain
  home=$(new_home caller-chain)
  cli "$home" start --key chain -- /bin/sh -c "printf '%s\n' \"\$FM_DETACHED_CALLER_CHAIN\" > '$home/chain'" > /dev/null
  wait_terminal "$home" chain
  block=$FM_BLOCK
  assert_equals "DONE" "$(block_field "$block" VERDICT)" "caller-chain: the recording command should succeed$block"
  chain=$(cat "$home/chain" 2>/dev/null || true)
  case " $chain " in
    *" $$ "*) ;;
    *) fail "caller-chain: the detached command was not given the requesting chain (got '$chain', wanted $$ among it)" ;;
  esac
  assert_contains "$(sed -n 's/^caller_chain=//p' "$(job_dir "$home" chain)/meta")" " $$" \
    "caller-chain: the job record should name the requesting chain"
  pass "the requesting chain is recorded and handed to the detached command"
}

# Detaching is the whole guarantee, so a platform with neither setsid(1) nor
# perl must refuse rather than quietly run the command in the caller's session,
# where the very interruption this entry point exists to survive would kill it.
test_a_platform_that_cannot_detach_refuses() {
  local home path rc=0 cmd resolved
  home=$(new_home cannot-detach)
  path="$home/path-sans-setsid"
  mkdir -p "$path"
  for cmd in awk bash basename cat chmod cp cut date dirname env grep head ln mkdir mktemp \
    mv ps rm sed sleep sort tail tr uname wc; do
    resolved=$(command -v "$cmd" 2>/dev/null) || continue
    case "$resolved" in /*) ln -sf "$resolved" "$path/$cmd" ;; esac
  done
  PATH="$path" command -v perl >/dev/null 2>&1 && fail "cannot-detach: fixture path still exposes perl"
  PATH="$path" command -v setsid >/dev/null 2>&1 && fail "cannot-detach: fixture path still exposes setsid"
  rc=0
  FM_STATE_OVERRIDE="$home/state" PATH="$path" bash "$RUN" start --key nope -- /bin/sh -c 'exit 0' \
    > "$home/start.out" 2>&1 || rc=$?
  expect_code 3 "$rc" "cannot-detach: starting without a way to detach should refuse (exit 3): $(cat "$home/start.out")"
  assert_grep "cannot detach" "$home/start.out" "cannot-detach: the refusal should say it cannot detach"
  assert_absent "$home/state/detached/keys/nope" "cannot-detach: a refused start must leave no key record"
  pass "a platform with neither setsid nor perl refuses to start instead of running in the caller's session"
}

test_a_stale_lock_does_not_wedge_the_key() {
  local home block
  home=$(new_home stale-lock)
  mkdir -p "$home/state/detached/locks/held"
  printf '4040404\n' > "$home/state/detached/locks/held/pid"
  cli "$home" start --key held -- /bin/sh -c 'exit 0' > "$home/start.out" \
    || fail "stale-lock: a lock whose holder is gone must not block the key: $(cat "$home/start.out")"
  wait_terminal "$home" held
  block=$FM_BLOCK
  assert_equals "DONE" "$(block_field "$block" VERDICT)" "stale-lock: the new run should complete$block"
  assert_absent "$home/state/detached/locks/held" "stale-lock: the finished run should release its lock"
  pass "a lock left by a dead run is cleared instead of wedging its key"
}

test_retention_prunes_a_dead_job_and_its_key() {
  local home old
  home=$(new_home retention)
  old="$home/state/detached/jobs/1000-gone.AAAA"
  mkdir -p "$old" "$home/state/detached/keys"
  printf 'key=gone\njob=1000-gone.AAAA\nstarted=1000\n' > "$old/meta"
  printf '4040404\n' > "$old/pid"
  printf '1000-gone.AAAA\n' > "$home/state/detached/keys/gone"
  FM_DETACHED_RETAIN_SECONDS=0 cli "$home" start --key fresh -- /bin/sh -c 'exit 0' > /dev/null \
    || fail "retention: start should still run with a zero retention horizon"
  assert_absent "$old" "retention: a dead job past the horizon should be pruned"
  assert_absent "$home/state/detached/keys/gone" "retention: the pruned job's key pointer should go with it"
  wait_terminal "$home" fresh
  assert_equals "DONE" "$(block_field "$FM_BLOCK" VERDICT)" "retention: the fresh run must not be pruned"
  # A key whose record is gone is UNKNOWN, never DONE.
  assert_equals "UNKNOWN" "$(block_field "$(read_block "$home" gone)" VERDICT)" \
    "retention: a pruned key must read UNKNOWN"
  pass "retention prunes a dead job and its key, and a pruned key reads UNKNOWN"
}

test_success_reports_done
test_failure_is_not_done_with_its_exit_code
test_running_then_signalled_is_never_reported_as_success
test_missing_completion_record_is_unknown
test_unknown_key_is_unknown
test_a_second_start_for_the_same_key_refuses
test_an_aborted_call_still_delivers_its_result
test_the_requesting_chain_is_handed_to_the_command
test_a_platform_that_cannot_detach_refuses
test_a_stale_lock_does_not_wedge_the_key
test_retention_prunes_a_dead_job_and_its_key
