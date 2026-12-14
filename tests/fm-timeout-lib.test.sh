#!/usr/bin/env bash
# Behavior tests for bin/fm-timeout-lib.sh's bounds, fm_exec_timed and fm_run_timed:
# TERM to the command's process group at the bound, KILL once the grace has
# passed, a forwarded signal, the caller replaced rather than wrapped, and a
# refusal instead of an unbounded run when nothing on the host can enforce the
# bound. Most cases pin the preferred perl watchdog under a PATH that holds no
# timeout variant. Piped stdin exercises every mechanism, with a passthrough
# timeout stub when the external executable is absent; deadline cases use real
# watchdogs.
# shellcheck disable=SC2016 # each bounded bash -c script expands its own arguments
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-timeout-lib)

# A PATH with perl and the shell tools the bounded commands use, and no
# timeout variant: fm_exec_timed must take its perl watchdog here.
PERL_ONLY="$TMP_ROOT/perl-only-bin"
mkdir -p "$PERL_ONLY"
for tool in perl bash sleep; do
  ln -s "$(command -v "$tool")" "$PERL_ONLY/$tool"
done

# exec_timed <path> <seconds> <grace> <command...>: source the library under
# the ordinary PATH, then run the bounded call under <path> as the last command
# of a subshell, exactly as a real caller does.
exec_timed() {
  local path=$1
  shift
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    PATH=$path fm_exec_timed "$@"
  )
}

RUN124="$TMP_ROOT/run124-bin"
mkdir -p "$RUN124"
printf '#!/bin/sh\nshift 3\n"$@"\nexit 124\n' > "$RUN124/timeout"
chmod +x "$RUN124/timeout"

run_timed() {
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    PATH="$RUN124:$PATH" fm_run_timed "$@"
  )
}

wait_for_file() {  # <path>
  local i=0
  while [ ! -s "$1" ]; do
    i=$((i + 1))
    [ "$i" -lt 500 ] || fail "timed out waiting for $1"
    sleep 0.02
  done
}

# Cover both inherited pipe input and a function inside a pipeline: stock
# macOS Bash cannot enable job control in the latter, unlike newer Bash.
test_run_timed_preserves_piped_stdin() {
  local mechanism dir tool runner shape out
  for mechanism in timeout gtimeout perl bash; do
    dir="$TMP_ROOT/stdin-$mechanism"
    mkdir -p "$dir/bin"
    for tool in bash cat mktemp rm sleep; do
      ln -s "$(command -v "$tool")" "$dir/bin/$tool"
    done
    case "$mechanism" in
      timeout|gtimeout)
        runner=$(type -P "$mechanism" 2>/dev/null || true)
        if [ -n "$runner" ]; then
          ln -s "$runner" "$dir/bin/$mechanism"
        else
          printf '#!/bin/sh\nshift 3\nexec "$@"\n' > "$dir/bin/$mechanism"
          chmod +x "$dir/bin/$mechanism"
        fi
        ;;
      perl)
        if ! command -v perl >/dev/null 2>&1; then
          pass 'fm_run_timed piped stdin (skipped: no perl on this host)'
          continue
        fi
        ln -s "$(command -v perl)" "$dir/bin/perl"
        ;;
    esac
    printf 'hello\nsecond line\twith spaces\r\n\000last bytes\n\n' > "$dir/expected"
    for shape in inherited pipeline; do
      out=$(cat "$dir/expected" | PATH="$dir/bin" bash -c '
        unset FM_TIMEOUT_MECHANISM_OVERRIDE
        . "$1/bin/fm-timeout-lib.sh"
        read_timed() { fm_run_timed 5 cat; }
        fm_timeout_mechanism
        if [ "$3" = pipeline ]; then
          cat "$2/expected" | read_timed > "$2/actual"
        else
          read_timed > "$2/actual"
        fi
      ' _ "$ROOT" "$dir" "$shape") || fail "$mechanism failed to read $shape pipe stdin"
      [ "$out" = "$mechanism" ] || fail "stdin case selected $out instead of $mechanism"
      cmp -s "$dir/expected" "$dir/actual" || fail "$mechanism lost or changed $shape pipe stdin"
      pass "fm_run_timed preserves exact $shape pipe stdin through $mechanism"
    done
  done
}

test_passes_the_command_status_and_output_through() {
  local out rc=0
  out=$(exec_timed "$PERL_ONLY" 5 1 bash -c 'echo to-stdout; echo to-stderr >&2; exit 7' 2>&1) || rc=$?
  [ "$rc" -eq 7 ] || fail "the watchdog did not pass the command's own status through (rc=$rc)"
  assert_contains "$out" "to-stdout" "the watchdog lost the command's stdout"
  assert_contains "$out" "to-stderr" "the watchdog lost the command's stderr"
  pass "fm_exec_timed passes a command's status and output through unchanged"
}

# Exercise the installed system Bash explicitly, including stock macOS 3.2:
# neither a top-level call nor a subshell may abort before starting its command.
# Unset BASHPID so newer system Bash also covers the missing-variable case.
test_system_bash_preserves_completion_and_signal_statuses() {
  local mode status command out rc
  for mode in top-level subshell; do
    for status in 0 7 137 143; do
      case "$status" in
        137) command='echo ran; kill -KILL $$' ;;
        143) command='echo ran; kill -TERM $$' ;;
        *) command="echo ran; exit $status" ;;
      esac
      rc=0
      out=$(PATH=$PERL_ONLY /bin/bash -c '
        . "$1/bin/fm-timeout-lib.sh"
        unset BASHPID
        if [ "$2" = subshell ]; then
          ( fm_exec_timed 5 1 bash -c "$3" )
        else
          fm_exec_timed 5 1 bash -c "$3"
        fi
      ' _ "$ROOT" "$mode" "$command" 2>&1) || rc=$?
      [ "$rc" -eq "$status" ] || fail "system Bash $mode lost command status $status (rc=$rc: $out)"
      [ "$out" = ran ] || fail "system Bash $mode did not run the command cleanly: $out"
    done
  done
  pass "system Bash top-level and subshell calls preserve success, failure, and signal status"
}

# Stock macOS Bash 3.2 execs `command <program>` without a fork inside an
# asynchronous function, so the bash mechanism's background child must not run
# the function directly: the program would replace it, skip the rest of the
# function, and report its own status instead of the function's.
test_system_bash_timed_function_survives_command_builtin() {
  local dir="$TMP_ROOT/command-builtin" out rc=0
  mkdir -p "$dir/bin"
  printf '#!/bin/sh\necho fake-ran\nexit 0\n' > "$dir/bin/fm-fake-program"
  chmod +x "$dir/bin/fm-fake-program"
  out=$(PATH="$dir/bin:$PATH" /bin/bash -c '
    . "$1/bin/fm-timeout-lib.sh"
    timed_fn() {
      command fm-fake-program >"$2/fake.out"
      echo after
      return 5
    }
    fm_run_timed_fn 5 timed_fn "$@"
  ' _ "$ROOT" "$dir" 2>&1) || rc=$?
  [ "$(cat "$dir/fake.out" 2>/dev/null)" = fake-ran ] || fail "the timed function did not run its program"
  [ "$out" = after ] || fail "system Bash lost the timed function's work after command <program> (out=$out)"
  [ "$rc" -eq 5 ] || fail "system Bash returned the program's status, not the timed function's (rc=$rc)"
  pass "system Bash runs a timed function past command <program> and returns its own status"
}

# A command that honors TERM ends at the bound, long before the grace would
# have forced it, and is gone afterwards.
test_term_ends_a_cooperative_command_at_the_bound() {
  local dir rc=0 started elapsed pid
  dir="$TMP_ROOT/term"
  mkdir -p "$dir"
  started=$SECONDS
  exec_timed "$PERL_ONLY" 1 30 bash -c 'echo $$ > "$1"; exec sleep 300' _ "$dir/pid" || rc=$?
  elapsed=$((SECONDS - started))
  [ "$rc" -eq 124 ] || fail "an expired bound did not report 124 (rc=$rc)"
  [ "$elapsed" -ge 1 ] || fail "the bound fired before it elapsed (${elapsed}s)"
  [ "$elapsed" -lt 15 ] || fail "a TERM-honoring command waited out the grace (${elapsed}s): TERM was not sent at the bound"
  pid=$(cat "$dir/pid")
  ! kill -0 "$pid" 2>/dev/null || fail "the bounded command outlived its bound"
  pass "fm_exec_timed sends TERM at the bound and a cooperative command ends there"
}

# A command that ignores TERM survives the bound and is killed only once the
# grace has passed, so the grace is what separates the two.
test_kill_ends_a_term_ignoring_command_after_the_grace() {
  local dir rc=0 started elapsed pid
  dir="$TMP_ROOT/kill"
  mkdir -p "$dir"
  started=$SECONDS
  exec_timed "$PERL_ONLY" 1 2 bash -c 'trap "" TERM; echo $$ > "$1"; exec sleep 300' _ "$dir/pid" || rc=$?
  elapsed=$((SECONDS - started))
  [ "$rc" -eq 124 ] || fail "a KILL-forced expiry did not report 124 (rc=$rc)"
  [ "$elapsed" -ge 3 ] || fail "a TERM-ignoring command ended before bound plus grace (${elapsed}s): the grace was skipped"
  [ "$elapsed" -lt 20 ] || fail "a TERM-ignoring command was not killed after the grace (${elapsed}s)"
  pid=$(cat "$dir/pid")
  ! kill -0 "$pid" 2>/dev/null || fail "the TERM-ignoring command survived the KILL"
  pass "fm_exec_timed kills a TERM-ignoring command once the grace has passed"
}

# The bounded command sits where the plain call sat: the calling subshell is
# replaced by the bounding process, whose child the command is. This holds for
# whichever mechanism the host selects, and for the perl watchdog explicitly.
test_the_bound_replaces_the_calling_shell() {
  local dir path caller parent
  dir="$TMP_ROOT/replace"
  mkdir -p "$dir"
  for path in "$PATH" "$PERL_ONLY"; do
    rm -f "$dir/caller" "$dir/parent"
    (
      . "$ROOT/bin/fm-timeout-lib.sh"
      perl -e 'print getppid(), "\n"' > "$dir/caller"
      PATH=$path fm_exec_timed 5 1 bash -c 'echo "$PPID" > "$1"' _ "$dir/parent"
    ) || fail "the bounded probe failed under PATH=$path"
    caller=$(cat "$dir/caller")
    parent=$(cat "$dir/parent")
    [ "$caller" = "$parent" ] \
      || fail "the command's parent $parent is not the replaced caller $caller under PATH=$path"
  done
  pass "fm_exec_timed replaces the calling shell instead of wrapping it"
}

# The regression a direct-child watchdog had: the command dies at the bound
# but a descendant that ignores TERM keeps the captured output open, so the
# caller waits for the descendant instead of the bound.
test_a_descendant_holding_the_output_cannot_outlast_the_bound() {
  local dir out rc=0 started elapsed pid
  dir="$TMP_ROOT/descendant"
  mkdir -p "$dir"
  started=$SECONDS
  # The positional parameter belongs to the bounded shell.
  # shellcheck disable=SC2016
  out=$(exec_timed "$PERL_ONLY" 1 30 bash -c '
    ( trap "" TERM; exec sleep 300 ) &
    echo $! > "$1"
    wait
  ' _ "$dir/pid") || rc=$?
  elapsed=$((SECONDS - started))
  [ "$rc" -eq 124 ] || fail "an expired bound did not report 124 (rc=$rc)"
  [ "$elapsed" -lt 15 ] \
    || fail "a TERM-ignoring descendant held the captured output for ${elapsed}s past a 1s bound"
  pid=$(cat "$dir/pid")
  ! kill -0 "$pid" 2>/dev/null || fail "the TERM-ignoring descendant survived the bound"
  pass "fm_exec_timed reaps a descendant that would otherwise hold the output past the bound"
}

# A TERM delivered to the bounding process itself - a harness tearing down a
# hook, an operator stopping the caller - reaches the command, and a command
# that then exits on its own reports its own status, not the bound's.
test_a_signal_to_the_bounding_process_reaches_the_command() {
  local dir watchdog rc=0
  dir="$TMP_ROOT/forward"
  mkdir -p "$dir"
  # Backgrounded directly, the subshell's pid is the watchdog it becomes.
  # The positional parameters belong to the bounded shell.
  # shellcheck disable=SC2016
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    # shellcheck disable=SC2030  # This subshell's PATH is deliberately its own.
    PATH=$PERL_ONLY
    fm_exec_timed 60 30 bash -c '
      trap "echo forwarded > \"\$2\"; exit 3" TERM
      echo $$ > "$1"
      while :; do sleep 0.1; done
    ' _ "$dir/pid" "$dir/term"
  ) 2>/dev/null &
  watchdog=$!
  wait_for_file "$dir/pid"
  kill -TERM "$watchdog" || fail "could not signal the bounding process"
  wait "$watchdog" || rc=$?
  [ "$(cat "$dir/term" 2>/dev/null)" = forwarded ] || fail "the TERM never reached the bounded command"
  [ "$rc" -eq 3 ] || fail "a forwarded TERM did not report the command's own status (rc=$rc)"
  pass "fm_exec_timed forwards a TERM it receives to the bounded command"
}

# A caller that names its owner before launching the watchdog is watched even
# when that owner died while the watchdog was still starting: the watchdog's
# parent is then not the named owner, so the escalation starts at once rather
# than at the bound.
test_a_named_owner_that_is_gone_ends_the_command() {
  local dir gone rc=0 started elapsed pid
  dir="$TMP_ROOT/owner"
  mkdir -p "$dir"
  sleep 0 &
  gone=$!
  wait "$gone" 2>/dev/null || true
  started=$SECONDS
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    PATH=$PERL_ONLY FM_EXEC_TIMED_OWNER_PID=$gone \
      fm_exec_timed 60 1 bash -c 'echo $$ > "$1"; exec sleep 300' _ "$dir/pid"
  ) || rc=$?
  elapsed=$((SECONDS - started))
  [ "$elapsed" -lt 15 ] || fail "a watchdog whose named owner was gone ran to its bound (${elapsed}s)"
  [ "$rc" -ne 0 ] || fail "a command ended by its owner's death reported success"
  if [ -s "$dir/pid" ]; then
    pid=$(cat "$dir/pid")
    ! kill -0 "$pid" 2>/dev/null || fail "the bounded command outlived its named owner"
  fi
  pass "fm_exec_timed ends the command when its named owner is already gone"
}

# With no named owner the calling script is captured before the watchdog
# starts, so a script that dies while its subshell is still on the way into
# fm_exec_timed - the watchdog then starts already reparented - is still
# detected instead of leaving the command running to its bound.
test_an_owner_that_dies_during_startup_ends_the_command() {
  local dir watchdog started pid
  dir="$TMP_ROOT/startup-owner"
  mkdir -p "$dir"
  # shellcheck disable=SC2016
  PATH=$PERL_ONLY bash -c '
    . "$1/bin/fm-timeout-lib.sh"
    (
      perl -e "print getppid(), qq(\\n)" > "$2/watchdog"
      while kill -0 "$$" 2>/dev/null; do sleep 0.05; done
      fm_exec_timed 60 1 bash -c "echo \$\$ > \"\$1\"; exec sleep 300" _ "$2/pid"
    ) >/dev/null 2>&1 &
    exit 0
  ' _ "$ROOT" "$dir"
  wait_for_file "$dir/watchdog"
  watchdog=$(cat "$dir/watchdog")
  started=$SECONDS
  while kill -0 "$watchdog" 2>/dev/null; do
    if [ "$((SECONDS - started))" -ge 15 ]; then
      if [ -s "$dir/pid" ]; then
        pid=$(cat "$dir/pid")
        kill -KILL -- "-$pid" 2>/dev/null || true
      fi
      kill -KILL "$watchdog" 2>/dev/null || true
      fail "a watchdog whose owner died during startup ran on toward its bound"
    fi
    sleep 0.02
  done
  pass "fm_exec_timed ends the command when its owner dies during watchdog startup"
}

# A top-level calling shell has its own PID in $$, unlike a Bash subshell.
# Capture its parent before exec: that parent can exit while the top-level
# shell is still on its way into the watchdog.
test_a_top_level_parent_that_dies_during_startup_ends_the_command() {
  local dir watchdog started pid
  dir="$TMP_ROOT/top-level-parent"
  mkdir -p "$dir"
  PATH=$PERL_ONLY bash -c '
    bash -c '\''
      . "$1/bin/fm-timeout-lib.sh"
      echo "$$" > "$2/watchdog"
      while kill -0 "$PPID" 2>/dev/null; do sleep 0.05; done
      fm_exec_timed 60 1 bash -c "echo \$\$ > \"\$1\"; exec sleep 300" _ "$2/pid"
    '\'' _ "$1" "$2" >/dev/null 2>&1 &
    while [ ! -s "$2/watchdog" ]; do sleep 0.02; done
    exit 0
  ' _ "$ROOT" "$dir"
  wait_for_file "$dir/watchdog"
  watchdog=$(cat "$dir/watchdog")
  started=$SECONDS
  while kill -0 "$watchdog" 2>/dev/null; do
    if [ "$((SECONDS - started))" -ge 15 ]; then
      if [ -s "$dir/pid" ]; then
        pid=$(cat "$dir/pid")
        kill -KILL -- "-$pid" 2>/dev/null || true
      fi
      kill -KILL "$watchdog" 2>/dev/null || true
      fail "top-level watchdog lost its pre-exec parent and ran toward its bound"
    fi
    sleep 0.02
  done
  pass "fm_exec_timed preserves a top-level shell's parent across exec startup"
}

# perl is preferred whenever it exists, because only its watchdog can reap a
# leftover descendant after replacing the caller.
test_perl_is_preferred_over_timeout() {
  local dir out
  dir="$TMP_ROOT/prefer"
  mkdir -p "$dir/bin"
  for tool in perl bash; do
    ln -s "$(command -v "$tool")" "$dir/bin/$tool"
  done
  printf '#!/bin/sh\necho timeout-used > "%s"\nexit 99\n' "$dir/timeout-used" > "$dir/bin/timeout"
  chmod +x "$dir/bin/timeout"
  out=$(exec_timed "$dir/bin" 5 1 bash -c 'echo ran') || fail "the bounded call failed: $out"
  [ "$out" = ran ] || fail "the bounded call printed '$out'"
  [ ! -e "$dir/timeout-used" ] || fail "fm_exec_timed used timeout although perl was available"
  pass "fm_exec_timed prefers its perl watchdog over timeout"
}

test_refuses_rather_than_running_unbounded() {
  local dir out rc=0
  dir="$TMP_ROOT/unboundable"
  mkdir -p "$dir/bin"
  ln -s "$(command -v bash)" "$dir/bin/bash"
  out=$(exec_timed "$dir/bin" 5 1 bash -c ': > "$1"' _ "$dir/ran" 2>&1) || rc=$?
  [ "$rc" -eq 127 ] || fail "fm_exec_timed ran with nothing to bound it (rc=$rc)"
  assert_contains "$out" "cannot bound bash within 5s" "the refusal did not say what it could not bound"
  [ ! -e "$dir/ran" ] || fail "the command ran although nothing could bound it"
  pass "fm_exec_timed refuses instead of running unbounded when no mechanism exists"
}

test_rejects_malformed_bounds_before_running_anything() {
  local dir out rc
  dir="$TMP_ROOT/malformed"
  mkdir -p "$dir"
  for args in '0 1' '5 0' '05 1' '5 x' '' '5'; do
    rc=0
    # shellcheck disable=SC2086 # deliberate splitting of the bound pair
    out=$(exec_timed "$PERL_ONLY" $args bash -c ': > "$1"' _ "$dir/ran" 2>&1) || rc=$?
    [ "$rc" -eq 125 ] || fail "bounds '$args' were not rejected (rc=$rc: $out)"
    [ ! -e "$dir/ran" ] || fail "bounds '$args' still ran the command"
  done
  rc=0
  out=$(exec_timed "$PERL_ONLY" 5 1 2>&1) || rc=$?
  [ "$rc" -eq 125 ] || fail "a call with no command was not rejected (rc=$rc: $out)"
  assert_contains "$out" "usage: fm_exec_timed" "the rejection did not print the usage"
  pass "fm_exec_timed rejects a zero, padded, non-numeric, or missing bound and a missing command"
}

test_gnu_timeout_kills_a_term_ignoring_command_after_the_grace() {
  local dir fb rc=0 started elapsed verdict
  if ! command -v timeout >/dev/null 2>&1; then
    pass "fm_exec_timed's GNU timeout fallback (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/gnu"
  fb="$dir/bin"
  mkdir -p "$fb"
  # No perl here, so the call falls back to GNU timeout.
  for tool in timeout bash sleep; do
    ln -s "$(command -v "$tool")" "$fb/$tool"
  done
  started=$SECONDS
  exec_timed "$fb" 1 2 bash -c 'trap "" TERM; exec sleep 300' || rc=$?
  elapsed=$((SECONDS - started))
  verdict=$( . "$ROOT/bin/fm-timeout-lib.sh"; fm_timed_out "$rc" && echo expired)
  [ "$verdict" = expired ] || fail "the GNU path's expiry status $rc is not a timed-out status"
  [ "$elapsed" -ge 3 ] || fail "the GNU path ended a TERM-ignoring command before bound plus grace (${elapsed}s)"
  [ "$elapsed" -lt 20 ] || fail "the GNU path did not kill a TERM-ignoring command after the grace (${elapsed}s)"
  pass "fm_exec_timed's GNU timeout fallback kills a TERM-ignoring command once the grace has passed"
}

# A TERM sent to a caller bounded by an external timeout runner must stop the
# runner's group, so a TERM-ignoring command never outlives its caller.
test_run_timed_external_forwards_a_caller_term() {
  local dir fb tool caller pid rc=0 i=0
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    pass "fm_run_timed forwards a caller TERM through its external runner (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/external-term"
  fb="$dir/bin"
  mkdir -p "$fb"
  for tool in timeout gtimeout bash sleep cat rm mktemp; do
    command -v "$tool" >/dev/null 2>&1 && ln -s "$(command -v "$tool")" "$fb/$tool"
  done
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    PATH=$fb fm_run_timed 60 bash -c 'trap "" TERM; echo $$ > "$1"; exec sleep 300' _ "$dir/pid"
  ) &
  caller=$!
  wait_for_file "$dir/pid"
  pid=$(cat "$dir/pid")
  kill -TERM "$caller"
  wait "$caller" 2>/dev/null || rc=$?
  [ "$rc" -ne 0 ] || fail "a caller stopped by TERM reported success"
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 250 ]; then
      kill -KILL "$pid" 2>/dev/null || true
      fail "a TERM-ignoring command outlived its caller's TERM under the external runner"
    fi
    sleep 0.02
  done
  pass "fm_run_timed forwards a caller TERM through its external runner"
}

test_run_timed_external_forwards_a_caller_term_under_a_trapping_parent() {
  local dir fb tool parent caller pid i=0
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    pass "fm_run_timed forwards a subshell caller's TERM under a parent that traps every forwarded signal (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/external-term-trapping-parent"
  fb="$dir/bin"
  mkdir -p "$fb"
  for tool in timeout gtimeout bash sleep cat rm mktemp; do
    command -v "$tool" >/dev/null 2>&1 && ln -s "$(command -v "$tool")" "$fb/$tool"
  done
  # The parent's traps are not the subshell caller's, though newer Bash still
  # reports their text inside the subshell until its first trap change.
  (
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    (
      . "$ROOT/bin/fm-timeout-lib.sh"
      PATH=$fb fm_run_timed 60 bash -c 'trap "" TERM; echo $$ > "$1"; exec sleep 300' _ "$dir/pid"
    ) &
    echo "$!" > "$dir/caller"
    wait
  ) &
  parent=$!
  wait_for_file "$dir/pid"
  wait_for_file "$dir/caller"
  pid=$(cat "$dir/pid")
  caller=$(cat "$dir/caller")
  kill -TERM "$caller"
  wait "$parent" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 250 ]; then
      kill -KILL "$pid" 2>/dev/null || true
      fail "a TERM-ignoring command outlived its subshell caller's TERM under a parent that traps every forwarded signal"
    fi
    sleep 0.02
  done
  pass "fm_run_timed forwards a subshell caller's TERM under a parent that traps every forwarded signal"
}

test_run_timed_external_keeps_a_caller_trap_that_defers_term() {
  local dir fb tool caller rc=0 out
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    pass "fm_run_timed keeps a caller's deferring TERM trap under its external runner (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/external-term-deferred"
  fb="$dir/bin"
  mkdir -p "$fb"
  for tool in timeout gtimeout bash sleep cat rm mktemp; do
    command -v "$tool" >/dev/null 2>&1 && ln -s "$(command -v "$tool")" "$fb/$tool"
  done
  # The caller absorbs TERM the way a cleanup handler does. A TERM during the
  # bounded command must neither stop that command nor drop the caller's trap.
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    # shellcheck disable=SC2064  # The event path is fixed when the trap is set.
    trap "echo absorbed >> '$dir/events'" TERM
    PATH=$fb fm_run_timed 30 bash -c 'echo $$ > "$1/pid"; sleep 2; echo finished >> "$1/events"' _ "$dir"
    echo "rc=$?" >> "$dir/events"
    trap -p TERM >> "$dir/events"
  ) &
  caller=$!
  wait_for_file "$dir/pid"
  kill -TERM "$caller"
  wait "$caller" 2>/dev/null || rc=$?
  out=$(cat "$dir/events" 2>/dev/null || true)
  [ "$rc" -eq 0 ] || fail "a caller that absorbs TERM exited $rc under the external runner: $out"
  printf '%s\n' "$out" | grep -qx absorbed || fail "the caller's TERM trap did not run: $out"
  printf '%s\n' "$out" | grep -qx finished || fail "a deferred TERM stopped the bounded command: $out"
  printf '%s\n' "$out" | grep -qx 'rc=0' || fail "the bounded command did not report its own status after a deferred TERM: $out"
  printf '%s\n' "$out" | grep -q "^trap -- .*absorbed.* SIGTERM$" || fail "the caller's TERM trap was dropped after the bounded command: $out"
  pass "fm_run_timed keeps a caller's deferring TERM trap under its external runner"
}

# A shell started with TERM ignored cannot restore it, so the watchdog and its
# sleep ignore TERM too. A finished call must still return at once rather than
# wait on that watchdog forever (no deadline) or until its bound (a deadline).
# A caller whose TERM trap exits (as teardown's does, to release its locks)
# keeps that trap, so the external runner installs no forwarding of its own.
# fm_stop_background_jobs in that trap must end the runner's group before the
# caller exits, including a command that ignores TERM.
test_stop_background_jobs_ends_an_external_runner_before_the_caller_exits() {
  local dir fb tool shell caller pid rc
  dir="$TMP_ROOT/external-exiting-trap"
  fb="$dir/bin"
  mkdir -p "$fb"
  for tool in bash sleep cat rm mktemp; do
    ln -s "$(command -v "$tool")" "$fb/$tool"
  done
  # Like GNU timeout without --foreground, the runner leads its own group.
  printf '#!%s\nsetpgrp(0, 0); splice(@ARGV, 0, 3); exec @ARGV or exit 127;\n' \
    "$(command -v perl)" > "$fb/timeout"
  chmod +x "$fb/timeout"
  for shell in "$(command -v bash)" /bin/bash; do
    [ -x "$shell" ] || continue
    rm -rf "$dir/pid" "$dir/tmp"
    mkdir "$dir/tmp"
    TMPDIR="$dir/tmp" "$shell" -c '
      . "$1/bin/fm-timeout-lib.sh"
      trap "fm_stop_background_jobs; exit 143" TERM
      PATH=$2 fm_run_timed 60 bash -c "trap \"\" TERM; echo \$\$ > \"\$1\"; exec sleep 300" _ "$3"
    ' _ "$ROOT" "$fb" "$dir/pid" &
    caller=$!
    wait_for_file "$dir/pid"
    pid=$(cat "$dir/pid")
    kill -TERM "$caller"
    rc=0
    wait "$caller" 2>/dev/null || rc=$?
    [ "$rc" -eq 143 ] || fail "a caller with an exiting TERM trap returned $rc under $shell"
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
      fail "the external runner's TERM-ignoring command outlived its exiting caller under $shell"
    fi
    [ -z "$(ls -A "$dir/tmp")" ] || fail "the interrupted runner left its status file under $shell: $(ls -A "$dir/tmp")"
  done
  pass "fm_stop_background_jobs ends an external runner's group and its status file before an exiting caller trap returns"
}

# A job that leads no process group shares the caller's group, so a group ID
# equal to its PID can only ever belong to some other process. Model that
# foreign group as live for the whole grace: it must never receive a signal.
test_stop_background_jobs_never_signals_a_group_it_did_not_lead() {
  local shell out
  for shell in "$(command -v bash)" /bin/bash; do
    [ -x "$shell" ] || continue
    out=$("$shell" -c '
      . "$1/bin/fm-timeout-lib.sh"
      sleep 30 &
      job=$!
      kill() {
        if [ "${2:-}" = -- ] && [ "${3:-}" = "-$job" ]; then
          echo "group $1"
          [ "$1" != -0 ] || return 0
        fi
        builtin kill "$@"
      }
      fm_stop_background_jobs
      # Bash can keep a terminated job in its table after it has been reaped.
      if builtin kill -0 "$job" 2>/dev/null; then
        builtin kill -TERM %1 2>/dev/null || true
        builtin wait "$job" 2>/dev/null || true
      else
        echo joined
      fi
    ' _ "$ROOT")
    case "$out" in
      *"group -KILL"*) fail "a reused group ID equal to a non-leader job's PID got KILL under $shell: $out" ;;
    esac
    printf '%s\n' "$out" | grep -qx joined || fail "the non-leader job was not joined under $shell: $out"
  done
  pass "fm_stop_background_jobs never escalates against a group the job did not lead"
}

test_bash_runner_returns_when_term_is_ignored_on_entry() {
  local dir bound caller i
  dir="$TMP_ROOT/term-ignored-on-entry"
  mkdir -p "$dir"
  for bound in none 30; do
    (
      trap '' TERM
      exec bash -c '
        . "$1/bin/fm-timeout-lib.sh"
        work() { echo done; }
        if [ "$2" = none ]; then fm_run_cancellable_fn work; else fm_run_timed_fn "$2" work; fi
        echo "rc=$?" > "$3"
      ' _ "$ROOT" "$bound" "$dir/rc-$bound" >/dev/null 2>&1
    ) &
    caller=$!
    i=0
    while kill -0 "$caller" 2>/dev/null; do
      i=$((i + 1))
      if [ "$i" -ge 500 ]; then
        pkill -KILL -P "$caller" 2>/dev/null || true
        kill -KILL "$caller" 2>/dev/null || true
        fail "a finished call under bound $bound did not return within 10s when TERM was ignored on entry"
      fi
      sleep 0.02
    done
    wait "$caller" 2>/dev/null || true
    [ "$(cat "$dir/rc-$bound" 2>/dev/null)" = rc=0 ] \
      || fail "a finished call under bound $bound lost its status when TERM was ignored on entry"
  done
  pass "the bash runner returns a finished call at once even when TERM is ignored on entry"
}

# A caller killed before its parent reaps it is a zombie that still answers
# kill -0. Its cancellable call has no deadline, so the watchdog must treat the
# zombie as gone and stop the command.
test_cancellable_command_stops_when_its_killed_caller_is_unreaped() {
  local dir holder owner pid state i=0
  dir="$TMP_ROOT/unreaped-caller"
  mkdir -p "$dir"
  cat > "$dir/owner.sh" <<'OWNER'
. "$1/bin/fm-timeout-lib.sh"
echo "$$" > "$2/owner"
fm_run_cancellable_fn bash -c 'echo "$$" > "$1"; exec sleep 300' _ "$2/pid"
OWNER
  # sh becomes a sleep that never reaps, so the killed caller stays a zombie.
  sh -c 'bash "$1" "$2" "$3" & exec sleep 60' _ "$dir/owner.sh" "$ROOT" "$dir" >/dev/null 2>&1 &
  holder=$!
  wait_for_file "$dir/pid"
  owner=$(cat "$dir/owner")
  pid=$(cat "$dir/pid")
  kill -KILL "$owner"
  while :; do
    state=$(ps -o stat= -p "$owner" 2>/dev/null || true)
    case "$state" in *Z*) break ;; '') kill -KILL "$pid" "$holder" 2>/dev/null; fail 'fixture: the killed caller was reaped, so the case is vacuous' ;; esac
    i=$((i + 1))
    [ "$i" -lt 250 ] || { kill -KILL "$pid" "$holder" 2>/dev/null; fail 'fixture: the killed caller never became a zombie'; }
    sleep 0.02
  done
  i=0
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 500 ]; then
      kill -KILL "$pid" "$holder" 2>/dev/null || true
      fail 'a cancellable command outlived its killed, unreaped caller by 10s'
    fi
    sleep 0.02
  done
  kill -KILL "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass 'a cancellable command stops when its killed caller is a zombie not yet reaped'
}

# The zombie probe forks a ps process, and most bounded commands finish inside
# the watchdog's first second, so a check made before the watchdog has slept
# must not probe. The caller's xtrace, which the watchdog inherits, shows every
# probe it runs; a command that lasts past a sleep proves the trace reaches it.
test_watchdog_does_not_probe_for_a_zombie_before_its_first_sleep() {
  local dir kind probes
  dir="$TMP_ROOT/first-check-probe"
  mkdir -p "$dir"
  cat > "$dir/caller.sh" <<'CALLER'
. "$1/bin/fm-timeout-lib.sh"
dir=$2
caller=$$
watchdog_slept() {
  local w n=0
  while :; do
    for w in $(pgrep -P "$caller"); do
      pgrep -P "$w" -f '^sleep 1$' >/dev/null && return 0
    done
    n=$((n + 1))
    [ "$n" -lt 500 ] || return 3
    command -p sleep 0.02
  done
}
traced() {  # <trace-name> <runner...>
  local name=$1 rc=0
  shift
  set -x
  "$@" 2> "$dir/$name.trace" || rc=$?
  set +x
  echo "$rc" > "$dir/$name.rc"
}
traced bounded fm_run_timed_fn 30 watchdog_slept
traced cancellable fm_run_cancellable_fn watchdog_slept
traced long fm_run_timed_fn 30 command -p sleep 2.5
CALLER
  bash "$dir/caller.sh" "$ROOT" "$dir" >/dev/null 2>&1
  for kind in bounded cancellable long; do
    [ "$(cat "$dir/$kind.rc" 2>/dev/null)" = 0 ] || fail "fixture: the $kind call did not finish cleanly"
  done
  probes=$(grep -cE '^[+]+ (command -p )?ps( |$)' "$dir/long.trace" || true)
  [ "$probes" -gt 0 ] || fail 'fixture: the trace never showed the watchdog probe after a sleep, so the case is vacuous'
  for kind in bounded cancellable; do
    probes=$(grep -cE '^[+]+ (command -p )?ps( |$)' "$dir/$kind.trace" || true)
    [ "$probes" -eq 0 ] || fail "a $kind call forked $probes zombie probe(s) before the watchdog first slept"
  done
  pass 'the watchdog does not fork a zombie probe before its first sleep'
}

# A caller that cancels from its TERM trap and is then killed during the cancel
# grace must still not leave a command that ignores TERM running: the watchdog
# outlives the grace and stops it once the caller is gone.
test_cancelled_command_stops_when_its_caller_is_killed_during_the_grace() {
  local dir owner pid i=0
  dir="$TMP_ROOT/killed-during-cancel"
  mkdir -p "$dir"
  cat > "$dir/owner.sh" <<'OWNER'
. "$1/bin/fm-timeout-lib.sh"
echo "$$" > "$2/owner"
trap 'fm_cancel_bash_timeout; exit 143' TERM
fm_run_cancellable_fn bash -c 'trap "" TERM; echo "$$" > "$1"; exec sleep 300' _ "$2/pid"
OWNER
  bash "$dir/owner.sh" "$ROOT" "$dir" >/dev/null 2>&1 &
  wait_for_file "$dir/pid"
  owner=$(cat "$dir/owner")
  pid=$(cat "$dir/pid")
  kill -TERM "$owner"
  sleep 0.3
  kill -KILL "$owner" 2>/dev/null || true
  wait "$owner" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 500 ]; then
      kill -KILL "$pid" 2>/dev/null || true
      fail 'a command that ignores TERM outlived its caller killed during the cancel grace by 10s'
    fi
    sleep 0.02
  done
  pass 'a cancelled command stops when its caller is killed during the cancel grace'
}

# A cancel can land after the command starts but before its watchdog exists.
# The owner's DEBUG trap cancels at the first command it runs after its first
# background launch, so the caller is killed during the cancel with no
# watchdog yet launched to outlive it.
test_command_cancelled_before_its_watchdog_stops_when_its_caller_is_killed() {
  local dir owner pid i=0
  dir="$TMP_ROOT/killed-before-watchdog"
  mkdir -p "$dir"
  cat > "$dir/owner.sh" <<'OWNER'
. "$1/bin/fm-timeout-lib.sh"
case_dir=$2
echo "$$" > "$case_dir/owner"
on_term() { fm_cancel_bash_timeout; exit 143; }
trap on_term TERM
cancel_after_first_launch() {
  local last nounset=0
  case $- in *u*) nounset=1; set +u ;; esac
  last=$!
  [ "$nounset" -eq 0 ] || set -u
  [ -n "$last" ] && [ ! -e "$case_dir/cancelling" ] || return 0
  while [ ! -s "$case_dir/pid" ]; do command -p sleep 0.02; done
  : > "$case_dir/cancelling"
  on_term
}
set -T
trap cancel_after_first_launch DEBUG
fm_run_cancellable_fn bash -c 'trap "" TERM; echo "$$" > "$1"; exec sleep 300' _ "$case_dir/pid"
OWNER
  bash "$dir/owner.sh" "$ROOT" "$dir" >/dev/null 2>&1 &
  owner=$!
  while [ ! -e "$dir/cancelling" ]; do
    i=$((i + 1))
    [ "$i" -lt 500 ] || fail 'the owner never cancelled after launching its command'
    sleep 0.02
  done
  pid=$(cat "$dir/pid")
  sleep 0.3
  kill -KILL "$owner" 2>/dev/null || true
  wait "$owner" 2>/dev/null || true
  i=0
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 500 ]; then
      kill -KILL "$pid" 2>/dev/null || true
      fail 'a command cancelled before its watchdog outlived its caller killed during the cancel by 10s'
    fi
    sleep 0.02
  done
  pass 'a command cancelled before its watchdog stops when its caller is killed during the cancel'
}

# Succeeds once <pid> is gone or a zombie; KILLs it and fails after 5s.
ended_soon() {  # <pid>
  local i=0 state
  while :; do
    state=$(ps -o stat= -p "$1" 2>/dev/null) || return 0
    case "$state" in ''|*Z*) return 0 ;; esac
    i=$((i + 1))
    [ "$i" -lt 250 ] || { kill -KILL "$1" 2>/dev/null || true; return 1; }
    sleep 0.02
  done
}

# A TERM that reaches the caller after the external runner has returned, while
# the runner's status file is being read, must not strand what the bound left.
test_run_timed_external_ends_leftovers_before_a_late_term() {
  local dir caller pid stub_path
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    pass "fm_run_timed ends the bound's leftovers before a late TERM (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/external-late-term"
  mkdir -p "$dir/bin"
  printf '#!/bin/sh\ncase "$1" in *fm-timeout-status.*) echo read > "%s/reading"; sleep 1 ;; esac\nexec "%s" "$@"\n' \
    "$dir" "$(command -v cat)" > "$dir/bin/cat"
  chmod +x "$dir/bin/cat"
  # shellcheck disable=SC2031  # The test's own PATH, untouched by other subshells.
  stub_path="$dir/bin:$PATH"
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    PATH=$stub_path fm_run_timed 1 bash -c '( trap "" TERM; echo "$BASHPID" > "$1"; exec sleep 300 ) & wait' _ "$dir/pid"
  ) &
  caller=$!
  wait_for_file "$dir/pid"
  wait_for_file "$dir/reading"
  pid=$(cat "$dir/pid")
  kill -TERM "$caller"
  wait "$caller" 2>/dev/null || true
  ended_soon "$pid" || fail "a TERM-ignoring descendant outlived a TERM that arrived after the bound fired"
  pass "fm_run_timed ends the bound's leftovers before a late TERM"
}

# An outer bound that stops a nested fm_run_timed must leave the inner one time
# to end its own group, even when its runner is slow to exit. The inner runner
# is a stand-in that takes 0.1s to exit after TERM.
test_run_timed_external_gives_a_nested_bound_time_to_stop() {
  local dir pid
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    pass "fm_run_timed gives a nested bound time to stop (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/external-nested-stop"
  mkdir -p "$dir/bin"
  cat > "$dir/bin/timeout" <<'STUB'
#!/usr/bin/env perl
use POSIX qw(setpgid);
shift for 1 .. 3;   # -k 1 <seconds>
setpgid(0, 0);
my $stop = 0;
$SIG{TERM} = sub { $stop = 1 };
my $child = fork;
if (!$child) { $SIG{TERM} = "DEFAULT"; exec @ARGV }
select undef, undef, undef, 0.02 until $stop;
kill "TERM", $child;
waitpid $child, 0;
select undef, undef, undef, 0.1;
exit 124;
STUB
  chmod +x "$dir/bin/timeout"
  cat > "$dir/inner.sh" <<'INNER'
. "$1/bin/fm-timeout-lib.sh"
PATH="$2/bin:$PATH" fm_run_timed 30 bash -c '( trap "" TERM; echo "$BASHPID" > "$1"; exec sleep 300 ) & wait' _ "$2/pid"
INNER
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    fm_run_timed 2 bash -c 'bash "$1/inner.sh" "$2" "$1"; :' _ "$dir" "$ROOT"
  ) || true
  [ -s "$dir/pid" ] || fail "the nested command never started"
  pid=$(cat "$dir/pid")
  ended_soon "$pid" || fail "an outer bound killed the nested bound before it ended its own command"
  pass "fm_run_timed gives a nested bound time to stop"
}

# A caller whose own TERM trap exits gets no forwarding trap. A TERM during the
# grace must still not skip the group kill.
test_run_timed_external_grace_survives_an_exiting_caller_trap() {
  local dir caller pid runner i=0
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    pass "fm_run_timed's grace survives an exiting caller trap (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/external-grace-caller-trap"
  mkdir -p "$dir"
  (
    trap 'exit 143' TERM
    . "$ROOT/bin/fm-timeout-lib.sh"
    fm_run_timed 1 bash -c '( trap "" TERM; echo "$BASHPID" > "$1"; exec sleep 300 ) & wait' _ "$dir/pid"
  ) &
  caller=$!
  wait_for_file "$dir/pid"
  pid=$(cat "$dir/pid")
  runner=$(ps -o pgid= -p "$pid" | tr -d ' ')
  while kill -0 "$runner" 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 500 ] || fail "the external runner never returned"
    sleep 0.01
  done
  kill -TERM "$caller" 2>/dev/null || true
  wait "$caller" 2>/dev/null || true
  ended_soon "$pid" || fail "a caller's exiting TERM trap skipped the group kill"
  pass "fm_run_timed's grace survives an exiting caller trap"
}

# A trap the caller installs during the wait, here from its own USR1 handler, is
# the caller's: the external runner must not remove it when it restores the
# forwarding traps it set, even when the caller's trap calls the forwarding
# handler as one of its steps. A TERM that reaches such a trap runs it once and
# leaves control with it rather than re-raising TERM into it.
test_run_timed_external_keeps_a_trap_the_caller_set_during_the_wait() {
  local dir fb tool action caller i=0 cleanups
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    pass "fm_run_timed keeps a trap the caller set during the wait (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/external-caller-trap"
  fb="$dir/bin"
  mkdir -p "$fb"
  for tool in timeout gtimeout bash sleep cat rm mktemp; do
    command -v "$tool" >/dev/null 2>&1 && ln -s "$(command -v "$tool")" "$fb/$tool"
  done
  for action in 'echo caller-cleanup' 'echo caller-cleanup; _fm_external_timeout_forward TERM'; do
    rm -f "$dir/trap"
    # shellcheck disable=SC2016  # Expanded by the child shell.
    bash -c '
      . "$1/bin/fm-timeout-lib.sh"
      self=$(exec /bin/sh -c "echo \$PPID")
      trap "trap \"$4\" TERM" USR1
      ( sleep 1; kill -USR1 "$self" ) &
      PATH=$2 fm_run_timed 10 sleep 2
      trap -p TERM > "$3"
    ' _ "$ROOT" "$fb" "$dir/trap" "$action" >/dev/null 2>&1
    grep -q 'caller-cleanup' "$dir/trap" \
      || fail "the external runner removed the TERM trap [$action] the caller set during the wait: [$(cat "$dir/trap" 2>/dev/null)]"
  done
  rm -f "$dir/events"
  # shellcheck disable=SC2016  # Expanded by the child shell.
  bash -c '
    . "$1/bin/fm-timeout-lib.sh"
    self=$(exec /bin/sh -c "echo \$PPID")
    trap "trap \"echo cleanup >> $3/events; _fm_external_timeout_forward TERM\" TERM" USR1
    ( sleep 1; kill -USR1 "$self"; sleep 1; kill -TERM "$self" ) &
    PATH=$2 fm_run_timed 10 sleep 5
    echo returned >> "$3/events"
  ' _ "$ROOT" "$fb" "$dir" >/dev/null 2>&1 &
  caller=$!
  while kill -0 "$caller" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 500 ]; then
      kill -KILL "$caller" 2>/dev/null || true
      fail "a caller trap that calls the forwarding handler still had TERM re-raised into it after 10s"
    fi
    sleep 0.02
  done
  wait "$caller" 2>/dev/null || true
  cleanups=$(grep -c cleanup "$dir/events" 2>/dev/null || true)
  [ "$cleanups" = 1 ] || fail "a caller trap that calls the forwarding handler ran ${cleanups:-0} times for one TERM, not once"
  grep -q returned "$dir/events" || fail "a caller trap that calls the forwarding handler lost control: the call never returned to it"
  pass "fm_run_timed keeps a trap the caller set during the wait, including one that calls the forwarding handler"
}

# fm_run_cancellable_fn has no deadline, so a runner that cannot start must not
# report the bound status 124; a finite bound keeps its 124 refusal.
test_cancellable_runner_start_failure_is_not_a_bound() {
  local dir rc_none=0 rc_bound=0 ran
  dir="$TMP_ROOT/cancellable-start-failure"
  mkdir -p "$dir"
  ran="$dir/ran"
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    TMPDIR="$dir/missing" fm_run_cancellable_fn touch "$ran"
  ) || rc_none=$?
  [ "$rc_none" -eq 125 ] || fail "a cancellable runner that could not start returned $rc_none, not 125"
  [ ! -e "$ran" ] || fail "a cancellable runner that could not start still ran its command"
  fm_timed_out "$rc_none" && fail "a cancellable runner start failure reads as a fired bound"
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    TMPDIR="$dir/missing" fm_run_timed_fn 5 touch "$ran"
  ) || rc_bound=$?
  [ "$rc_bound" -eq 124 ] || fail "a bounded runner that could not start returned $rc_bound, not its 124 refusal"
  pass "a cancellable runner start failure reports 125, never the bound status"
}

# A missing TMPDIR stops the watchdog runner before it runs anything (its 124
# refusal), so a call that still runs here took fm_run_timed_cmd's lean path.
test_run_timed_cmd_bounds_a_command_without_the_watchdog() {
  local dir rc out started elapsed
  dir="$TMP_ROOT/run-timed-cmd"
  mkdir -p "$dir"
  if type -P timeout >/dev/null 2>&1 || type -P gtimeout >/dev/null 2>&1; then
    rc=0
    out=$(
      . "$ROOT/bin/fm-timeout-lib.sh"
      TMPDIR="$dir/missing" fm_run_timed_cmd 5 bash -c 'echo out; exit 3'
    ) || rc=$?
    [ "$rc" -eq 3 ] && [ "$out" = out ] || fail "a lean bounded command returned '$out' status $rc, not its own 'out' and 3"
    out=$(printf 'piped\n' | (
      . "$ROOT/bin/fm-timeout-lib.sh"
      TMPDIR="$dir/missing" fm_run_timed_cmd 5 cat
    ))
    [ "$out" = piped ] || fail "a lean bounded command lost its standard input: '$out'"
  fi
  rc=0
  started=$(date +%s)
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    fm_run_timed_cmd 1 sleep 30
  ) || rc=$?
  elapsed=$(( $(date +%s) - started ))
  case "$rc" in 124 | 137) ;; *) fail "a hung lean bounded command returned $rc, not the bound status" ;; esac
  [ "$elapsed" -le 4 ] || fail "a hung lean bounded command ran ${elapsed}s past its 1s bound"
  pass "fm_run_timed_cmd runs a command under its bound without the watchdog runner"
}

test_run_timed_cmd_keeps_the_watchdog_where_it_cannot_exec() {
  local dir rc
  dir="$TMP_ROOT/run-timed-cmd-fallback"
  mkdir -p "$dir"
  rc=0
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    local_fn() { echo fn; }
    TMPDIR="$dir/missing" fm_run_timed_cmd 5 local_fn
  ) >/dev/null || rc=$?
  [ "$rc" -eq 124 ] || fail "a shell function under fm_run_timed_cmd skipped the watchdog runner (status $rc)"
  rc=0
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    slow_fn() { sleep 30; }
    fm_run_timed_cmd 1 slow_fn
  ) || rc=$?
  [ "$rc" -eq 124 ] || fail "a hung shell function under fm_run_timed_cmd returned $rc, not its bound"
  rc=0
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    TMPDIR="$dir/missing" FM_TIMEOUT_MECHANISM_OVERRIDE=bash fm_run_timed_cmd 5 true
  ) || rc=$?
  [ "$rc" -eq 124 ] || fail "FM_TIMEOUT_MECHANISM_OVERRIDE=bash did not select the watchdog runner (status $rc)"
  rc=0
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    TMPDIR="$dir/missing" PATH=$PERL_ONLY fm_run_timed_cmd 5 bash -c true
  ) || rc=$?
  [ "$rc" -eq 124 ] || fail "a host with no external timeout did not fall back to the watchdog runner (status $rc)"
  pass "fm_run_timed_cmd falls back to the watchdog for a function, the bash override, or no external timeout"
}

test_timed_out_names_exactly_the_bound_statuses() {
  local status verdict
  for status in 124 137 0 1 125 127 143 ''; do
    verdict=$( . "$ROOT/bin/fm-timeout-lib.sh"; if fm_timed_out "$status"; then echo yes; else echo no; fi)
    case "$status" in
      124|137) [ "$verdict" = yes ] || fail "status '$status' was not read as the bound" ;;
      *) [ "$verdict" = no ] || fail "status '$status' was misread as the bound" ;;
    esac
  done
  pass "fm_timed_out accepts 124 and 137 and nothing else"
}

test_run_timed_reports_the_bound_when_the_wrapper_records_a_signal_death() {
  local rc=0
  run_timed 5 bash -c 'kill -TERM $$' || rc=$?
  [ "$rc" -eq 124 ] || fail "a bound-killed read leaked the signal death as its own status (rc=$rc)"
  pass 'fm_run_timed reports 124 when the bound TERMs a read whose wrapper recorded 143'
}

test_run_timed_passes_a_natural_exit_through_a_fired_bound() {
  local out rc=0
  out=$(run_timed 5 bash -c 'echo through') || rc=$?
  [ "$rc" -eq 0 ] || fail "a completed read lost its own status to the fired bound (rc=$rc)"
  [ "$out" = through ] || fail 'a completed read lost its output to the fired bound'
  pass 'fm_run_timed passes a natural exit through when the bound fired after completion'
}

# An omp shell defines timeout as a builtin, and a function of that name is
# ahead of both the builtin and the executable. command -v reports the name
# and a bare call runs the shadow, which drops the command's stdout and
# replaces its status. gtimeout is shadowed the same way, so a host whose
# external runner is gtimeout is covered without installing one.
# A non-interactive bash assigns /dev/null to an async command's stdin. The
# external timeout and bash mechanisms background their command, so a pipe or
# file must be restored or a remote steer payload arrives empty. A terminal is
# not attached, and a closed stdin still runs the command.
test_run_timed_delivers_piped_stdin_on_every_mechanism() {
  local payload=piped-stdin-payload out rc mechanism timeout_path perl_bin dir
  dir="$TMP_ROOT/stdin"
  perl_bin="$dir/perl-bin"
  mkdir -p "$perl_bin"
  for tool in perl bash cat; do
    ln -s "$(command -v "$tool")" "$perl_bin/$tool" || fail "could not link $tool for the stdin case"
  done
  printf '%s' "$payload" > "$dir/file"

  rc=0
  out=$(printf '%s' "$payload" | bash -c '. "$1"; fm_run_timed 10 cat' _ "$ROOT/bin/fm-timeout-lib.sh") || rc=$?
  [ "$rc" -eq 0 ] || fail "fm_run_timed did not pass cat's status (rc=$rc out=$out)"
  [ "$out" = "$payload" ] || fail "fm_run_timed lost piped stdin (out=$out)"

  timeout_path=$(. "$ROOT/bin/fm-timeout-lib.sh"; fm_external_timeout_path || true)
  if [ -n "$timeout_path" ]; then
    rc=0
    out=$(printf '%s' "$payload" | bash -c '
      . "$1"
      fm_run_external_timeout "$2" 10 cat
    ' _ "$ROOT/bin/fm-timeout-lib.sh" "$timeout_path") || rc=$?
    [ "$rc" -eq 0 ] || fail "external timeout did not pass cat's status (rc=$rc out=$out)"
    [ "$out" = "$payload" ] || fail "external timeout lost piped stdin (out=$out)"

    rc=0
    out=$(bash -c '
      . "$1"
      fm_run_external_timeout "$2" 10 cat
    ' _ "$ROOT/bin/fm-timeout-lib.sh" "$timeout_path" < "$dir/file") || rc=$?
    [ "$rc" -eq 0 ] || fail "external timeout did not pass a file stdin status (rc=$rc out=$out)"
    [ "$out" = "$payload" ] || fail "external timeout lost file stdin (out=$out)"

    rc=0
    out=$(bash -c '
      . "$1"
      fm_run_external_timeout "$2" 5 bash -c "printf ok"
    ' _ "$ROOT/bin/fm-timeout-lib.sh" "$timeout_path" <&-) || rc=$?
    [ "$rc" -eq 0 ] || fail "external timeout failed with closed stdin (rc=$rc out=$out)"
    [ "$out" = ok ] || fail "external timeout did not run with closed stdin (out=$out)"
  fi

  mechanism=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c '. "$1"; fm_timeout_mechanism' _ "$ROOT/bin/fm-timeout-lib.sh")
  [ "$mechanism" = bash ] || fail "bash override selected $mechanism"
  rc=0
  out=$(printf '%s' "$payload" | FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c '
    . "$1"
    fm_run_timed 10 bash -c "cat; exit 9"
  ' _ "$ROOT/bin/fm-timeout-lib.sh") || rc=$?
  [ "$rc" -eq 9 ] || fail "bash timeout lost the command status after reading stdin (rc=$rc out=$out)"
  [ "$out" = "$payload" ] || fail "bash timeout lost piped stdin (out=$out)"

  rc=0
  out=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c '
    . "$1"
    fm_run_timed 5 bash -c "printf ok"
  ' _ "$ROOT/bin/fm-timeout-lib.sh" <&-) || rc=$?
  [ "$rc" -eq 0 ] || fail "bash timeout failed with closed stdin (rc=$rc out=$out)"
  [ "$out" = ok ] || fail "bash timeout did not run with closed stdin (out=$out)"

  mechanism=$(PATH="$perl_bin" bash -c '. "$1"; fm_timeout_mechanism' _ "$ROOT/bin/fm-timeout-lib.sh")
  [ "$mechanism" = perl ] || fail "a PATH without timeout selected $mechanism"
  rc=0
  out=$(printf '%s' "$payload" | PATH="$perl_bin" bash -c '
    . "$1"
    fm_run_timed 10 cat
  ' _ "$ROOT/bin/fm-timeout-lib.sh") || rc=$?
  [ "$rc" -eq 0 ] || fail "perl timeout did not pass cat's status (rc=$rc out=$out)"
  [ "$out" = "$payload" ] || fail "perl timeout lost piped stdin (out=$out)"

  if ( : </dev/tty ) 2>/dev/null; then
    rc=0
    out=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c '
      . "$1"
      fm_run_timed 5 bash -c "if [ -t 0 ]; then echo tty; else echo notty; fi"
    ' _ "$ROOT/bin/fm-timeout-lib.sh" </dev/tty) || rc=$?
    [ "$rc" -eq 0 ] || fail "bash timeout failed with a terminal stdin (rc=$rc out=$out)"
    [ "$out" = notty ] || fail "bash timeout attached a terminal stdin (out=$out)"
    if [ -n "$timeout_path" ]; then
      rc=0
      out=$(bash -c '
        . "$1"
        fm_run_external_timeout "$2" 5 bash -c "if [ -t 0 ]; then echo tty; else echo notty; fi"
      ' _ "$ROOT/bin/fm-timeout-lib.sh" "$timeout_path" </dev/tty) || rc=$?
      [ "$rc" -eq 0 ] || fail "external timeout failed with a terminal stdin (rc=$rc out=$out)"
      [ "$out" = notty ] || fail "external timeout attached a terminal stdin (out=$out)"
    fi
  fi

  # The runner and the fd 3 write share one shell, so a mechanism that leaves
  # the caller's fd 3 pointing at its stdin dup fails the write.
  local fd3_mechanisms=bash
  [ -z "$timeout_path" ] || fd3_mechanisms="external bash"
  for mechanism in $fd3_mechanisms; do
    rm -f "$dir/fd3" "$dir/out"
    rc=0
    out=$(bash -c '
      . "$1"
      exec 3>"$2"
      if [ "$5" = external ]; then
        fm_run_external_timeout "$6" 10 cat < "$3" > "$4"
      else
        FM_TIMEOUT_MECHANISM_OVERRIDE=bash fm_run_timed 10 cat < "$3" > "$4"
      fi
      echo still >&3
    ' _ "$ROOT/bin/fm-timeout-lib.sh" "$dir/fd3" "$dir/file" "$dir/out" "$mechanism" "$timeout_path" 2>&1) || rc=$?
    [ "$rc" -eq 0 ] || fail "caller fd 3 was not usable after the $mechanism mechanism (rc=$rc out=$out)"
    [ "$(cat "$dir/fd3")" = still ] || fail "the $mechanism mechanism disturbed the caller's fd 3"
    [ "$(cat "$dir/out")" = "$payload" ] || fail "the $mechanism fd 3 case lost file stdin"
  done

  pass "fm_run_timed delivers piped stdin through every available mechanism"
}
test_run_timed_keeps_stdout_and_nonzero_status_when_a_function_shadows_timeout() {
  local out rc=0
  # The functions live in this subshell so they cannot leak into later cases.
  out=$(
    unset FM_TIMEOUT_MECHANISM_OVERRIDE
    # shellcheck disable=SC2329 # Steal a bare timeout invocation; the runner must not call it.
    timeout() { echo shadowed-timeout; return 0; }
    # shellcheck disable=SC2329 # Steal a bare gtimeout invocation; the runner must not call it.
    gtimeout() { echo shadowed-gtimeout; return 0; }
    . "$ROOT/bin/fm-timeout-lib.sh"
    fm_run_timed 5 bash -c 'echo hello-stdout; exit 7'
  ) || rc=$?
  [ "$rc" -eq 7 ] || fail "a function shadowing timeout changed the command status (rc=$rc out=$out)"
  [ "$out" = hello-stdout ] || fail "a function shadowing timeout changed the command stdout (rc=$rc out=$out)"
  pass "fm_run_timed keeps stdout and nonzero status when a function shadows timeout"
}

test_run_timed_perl_interrupt_cleanup() {
  local signal target disposition
  for signal in INT HUP TERM timeout; do
    for target in caller group; do
      [ "$signal:$target" != timeout:group ] || continue
      for disposition in default exit return ignore substitution-default substitution-exit substitution-return substitution-ignore substitution-partial; do
        [ "$signal" != timeout ] || [ "$disposition" = default ] || [ "$disposition" = substitution-default ] || continue
        PATH=$PERL_ONLY perl -MPOSIX=setpgid,WNOHANG -MTime::HiRes=time,sleep -MIO::Select -e '
          my ($root, $dir, $signal, $target, $disposition) = @ARGV;
          mkdir $dir or die "mkdir $dir: $!";
          pipe(my $output, my $writer) or die "pipe: $!";
          my $caller = fork;
          die "fork: $!" unless defined $caller;
          if (!$caller) {
            close $output;
            setpgid(0, 0) == 0 or die "setpgid: $!";
            $SIG{$_} = "DEFAULT" for qw(INT HUP TERM);
            open STDOUT, ">&", $writer or die "stdout: $!";
            close $writer;
            exec "/bin/bash", "-c", q{
              . "$1/bin/fm-timeout-lib.sh"
              run_fixture() {
                case ${4#substitution-} in
                  exit|return)
                    handler_exit=""
                    [ "${4#substitution-}" != exit ] || handler_exit="; exit 61"
                    for caught in INT HUP TERM; do
                      trap "printf \"handled $caught\\n\"$handler_exit" "$caught"
                    done
                    ;;
                  ignore) trap "" INT HUP TERM ;;
                  partial) trap "printf \"handled TERM\\n\"" TERM ;;
                esac
                printf "%s\n" "$(exec perl -e '\''print getppid()'\'')" > "$2/owner"
                fm_run_timed "$3" perl -e '\''
                  my $dir = shift;
                  $SIG{$_} = "IGNORE" for qw(INT HUP TERM);
                  my $child = fork;
                  die "fork: $!" unless defined $child;
                  if (!$child) {
                    open my $f, ">", "$dir/descendant" or die $!;
                    print $f "$$\n";
                    close $f;
                    sleep 300;
                    exit;
                  }
                  open my $f, ">", "$dir/command" or die $!;
                  print $f "$$\n";
                  close $f;
                  waitpid $child, 0;
                '\'' "$2"
                rc=$?
                printf "continued %s\n" "$rc"
                exit "$rc"
              }
              case $4 in
                substitution-*)
                  for caught in INT HUP TERM; do
                    trap "printf \"parent $caught\\n\"" "$caught"
                  done
                  out=$(run_fixture "$@")
                  rc=$?
                  printf "%s" "$out" > "$2/captured"
                  exit "$rc"
                  ;;
                *) run_fixture "$@" ;;
              esac
          }, "_", $root, $dir, ($signal eq "timeout" ? 1 : 30), $disposition;
          die "exec: $!";
        }
        close $writer;
        setpgid($caller, $caller);
        my ($command, $descendant, $owner, $status, $eof, $error);
        my $captured = "";
        eval {
          my $ready_by = time + 10;
          for my $entry ([command => \$command], [descendant => \$descendant], [owner => \$owner]) {
            my ($name, $pid) = @$entry;
            until (-s "$dir/$name") {
              die "fixture not ready" if time >= $ready_by;
              sleep 0.02;
            }
            open my $f, "<", "$dir/$name" or die $!;
            $$pid = <$f>;
            chomp $$pid;
            die "invalid fixture pid" unless $$pid =~ /^\d+$/ && $$pid > 1;
          }
          if ($signal ne "timeout") {
            kill $signal, ($target eq "group" ? -$caller : $owner) or die "signal: $!";
          }
          my $end = time + 5;
          my $select = IO::Select->new($output);
          until (defined $status && $eof) {
            if (!defined $status && waitpid($caller, WNOHANG) == $caller) { $status = $? }
            if (!$eof && $select->can_read(0.02)) {
              my $n = sysread $output, my $buf, 4096;
              die "read: $!" unless defined $n;
              $captured .= $buf;
              $eof = 1 if !$n;
            }
            die "caller or captured stdout exceeded interrupt cleanup bound" if time >= $end;
          }
          my %number = (HUP => 1, INT => 2, TERM => 15);
          my $rc = ($status & 127) ? 128 + ($status & 127) : $status >> 8;
          my $substitution = $disposition =~ s/^substitution-//;
          $disposition = $signal eq "TERM" ? "return" : "default" if $disposition eq "partial";
          my $expected = $signal eq "timeout" ? 124 : 128 + $number{$signal};
          $expected = 61 if $disposition eq "exit";
          die "incorrect status $rc" unless $rc == $expected;
          my $expected_output = $signal eq "timeout" || $disposition eq "ignore"
            ? "continued $expected\n" : $disposition eq "exit" ? "handled $signal\n"
            : $disposition eq "return" ? "handled $signal\ncontinued $expected\n" : "";
          if ($substitution) {
            open my $f, "<", "$dir/captured" or die "captured stdout missing: $!";
            local $/;
            $captured = <$f> // "";
            $expected_output =~ s/\n+\z//;
          }
          die "incorrect caller behavior: $captured" unless $captured eq $expected_output;
          # Allow the host init to reap orphaned descendants after KILL.
          while (kill(0, $command) || kill(0, $descendant) || kill(0, -$command)) {
            die "owned command or group survived" if time >= $end;
            sleep 0.02;
          }
        };
        $error = $@;
        # These groups were created solely by this fixture, never the test runner.
        kill "KILL", -$command if $command;
        kill "KILL", -$caller;
        waitpid $caller, 0 unless defined $status;
        die "$signal to $target with $disposition disposition: $error" if $error;
      ' "$ROOT" "$TMP_ROOT/interrupt-$signal-$target-$disposition" "$signal" "$target" "$disposition" \
        || fail "fm_run_timed perl cleanup for $signal to $target with $disposition disposition"
      done
    done
  done
  pass "fm_run_timed perl reaps owned groups and preserves caller signal dispositions on INT/HUP/TERM and timeout"
}

test_run_timed_perl_startup_interrupt_cleanup() {
  local startup_bin real_perl signal target monitor
  startup_bin="$TMP_ROOT/perl-startup-bin"
  real_perl=$(command -v perl)
  mkdir -p "$startup_bin"
  ln -s "$(command -v bash)" "$startup_bin/bash"
  printf '#!%s\n' "$real_perl" > "$startup_bin/perl"
  cat >> "$startup_bin/perl" <<'PERL'
use strict;
use warnings;
use Time::HiRes qw(sleep);
my $dir = $ENV{FM_TIMEOUT_STARTUP_DIR};
if (!-e "$dir/runner") {
  open my $f, ">", "$dir/runner" or die $!;
  print $f "$$\n";
  close $f;
  sleep 300;
}
exec $ENV{FM_TIMEOUT_STARTUP_PERL}, @ARGV;
die "exec: $!";
PERL
  chmod +x "$startup_bin/perl"
  for monitor in off on; do
    for signal in INT HUP TERM; do
      for target in caller group; do
        "$real_perl" -MPOSIX=setpgid,WNOHANG -MTime::HiRes=time,sleep -MIO::Select -e '
          my ($root, $bin, $dir, $signal, $target, $monitor, $real_perl) = @ARGV;
          mkdir $dir or die "mkdir: $!";
          pipe(my $output, my $writer) or die "pipe: $!";
          my $caller = fork;
          die "fork: $!" unless defined $caller;
          if (!$caller) {
            close $output;
            setpgid(0, 0) == 0 or die "setpgid: $!";
            $SIG{$_} = "DEFAULT" for qw(INT HUP TERM);
            open STDOUT, ">&", $writer or die "stdout: $!";
            close $writer;
            @ENV{qw(PATH FM_TIMEOUT_STARTUP_DIR FM_TIMEOUT_STARTUP_PERL)} = ($bin, $dir, $real_perl);
            exec "/bin/bash", "-c", q{
              . "$1/bin/fm-timeout-lib.sh"
              [ "$4" != on ] || set -m
              before=$-
              trap "printf \"handled $3\\n\"" "$3"
              fm_run_timed 30 bash -c '\''printf launched > "$1"'\'' _ "$2/command"
              rc=$?
              [ "$-" = "$before" ] || exit 98
              exit "$rc"
            }, "_", $root, $dir, $signal, $monitor;
            die "exec: $!";
          }
          close $writer;
          setpgid($caller, $caller);
          my ($runner, $status, $eof);
          my $captured = "";
          eval {
            my $ready_by = time + 5;
            until (-s "$dir/runner") {
              die "runner not ready" if time >= $ready_by;
              sleep 0.01;
            }
            open my $f, "<", "$dir/runner" or die $!;
            $runner = <$f>;
            chomp $runner;
            die "invalid runner pid" unless $runner =~ /^\d+$/ && $runner > 1;
            kill $signal, ($target eq "group" ? -$caller : $caller) or die "signal: $!";
            my $end = time + 5;
            my $select = IO::Select->new($output);
            until (defined $status && $eof) {
              if (!defined $status && waitpid($caller, WNOHANG) == $caller) { $status = $? }
              if (!$eof && $select->can_read(0.01)) {
                my $n = sysread $output, my $buf, 4096;
                die "read: $!" unless defined $n;
                $captured .= $buf;
                $eof = 1 if !$n;
              }
              die "startup interrupt exceeded cleanup bound" if time >= $end;
            }
            die "command launched despite startup interrupt" if -e "$dir/command";
            my %number = (HUP => 1, INT => 2, TERM => 15);
            my $rc = ($status & 127) ? 128 + ($status & 127) : $status >> 8;
            die "incorrect status $rc" unless $rc == 128 + $number{$signal};
            die "caller handler not preserved: $captured" unless $captured eq "handled $signal\n";
            die "runner survived startup interrupt" if kill(0, $runner) || kill(0, -$runner);
          };
          my $error = $@;
          if ($runner) {
            kill "KILL", -$runner;
            kill "KILL", $runner;
          }
          kill "KILL", -$caller;
          waitpid $caller, 0 unless defined $status;
          die "$signal to $target with monitor $monitor: $error" if $error;
        ' "$ROOT" "$startup_bin" "$TMP_ROOT/startup-$monitor-$signal-$target" "$signal" "$target" "$monitor" "$real_perl" \
          || fail "fm_run_timed perl startup $signal to $target with monitor $monitor"
      done
    done
  done
  pass "fm_run_timed perl cancels before handler installation and preserves caller job control and signal handlers"
}

test_run_timed_perl_preserves_completion_and_caller_traps() {
  local out rc status monitor
  for monitor in off on; do
    for status in 0 7 137 143; do
      rc=0
      out=$(PATH=$PERL_ONLY /bin/bash -c '
        . "$1/bin/fm-timeout-lib.sh"
        [ "$3" != on ] || set -m
        before_options=$-
        trap ": original INT" INT
        trap ": original HUP" HUP
        trap ": original TERM" TERM
        before=$(trap -p INT HUP TERM)
        fm_run_timed 5 bash -c '\''
          read -r line
          echo "$line"
          case $1 in
            137) kill -KILL $$ ;;
            143) kill -TERM $$ ;;
            *) exit "$1" ;;
          esac
        '\'' _ "$2"
        rc=$?
        [ "$-" = "$before_options" ] || exit 98
        [ "$(trap -p INT HUP TERM)" = "$before" ] || exit 99
        exit "$rc"
      ' _ "$ROOT" "$status" "$monitor" <<< input 2>/dev/null) || rc=$?
      [ "$rc" -eq "$status" ] || fail "Perl completion status $status became $rc"
      [ "$out" = input ] || fail "Perl completion lost stdin or stdout: $out"
    done
  done
  pass "fm_run_timed perl preserves stdin, output, completion statuses and caller traps"
}

run_timed_edge_fixture() {
  local mode=$1 signal=$2 dir real_perl
  dir="$TMP_ROOT/edge-$mode-$signal"
  real_perl=$(command -v perl)
  mkdir -p "$dir"
  cat > "$dir/TimeoutClockFixture.pm" <<'PERL'
package TimeoutClockFixture;
use Time::HiRes ();
my $dir = $ENV{FM_TIMEOUT_CLOCK_DIR};
my $mode = $ENV{FM_TIMEOUT_CLOCK_MODE};
my $monotonic = \&Time::HiRes::clock_gettime;
if (!-e "$dir/runner") {
  open my $f, ">", "$dir/runner" or die $!;
  print $f "$$\n";
  close $f;
}
if ($mode eq "jump") {
  my $reads = 0;
  no warnings 'redefine';
  *Time::HiRes::time = sub { return $reads++ ? -1e12 : 1e12 };
  *main::time = \&Time::HiRes::time;
}
my $held = 0;
*CORE::GLOBAL::kill = sub {
  my ($signal, @pids) = @_;
  my $sent = CORE::kill($signal, @pids);
  if ($mode eq "grace" && $signal eq "TERM" && !$held) {
    $held = 1;
    my $received = 0;
    for my $name (qw(INT HUP TERM)) {
      my $handler = $SIG{$name};
      die "fixture requires an installed signal handler" unless ref($handler) eq "CODE";
      $SIG{$name} = sub { $handler->(@_); $received = 1 };
    }
    open my $f, ">", "$dir/grace" or die $!;
    print $f "TERM delivered\n";
    close $f;
    my $end = $monotonic->(Time::HiRes::CLOCK_MONOTONIC()) + 10;
    until ($received) {
      die "fixture received no interrupt" if $monotonic->(Time::HiRes::CLOCK_MONOTONIC()) >= $end;
      select undef, undef, undef, 0.01;
    }
  }
  return $sent;
};
1;
PERL
  "$real_perl" -MPOSIX=setpgid,WNOHANG -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MIO::Select -e '
    my ($root, $path, $dir, $mode, $signal) = @ARGV;
    pipe(my $output, my $writer) or die "pipe: $!";
    my $caller = fork;
    die "fork: $!" unless defined $caller;
    if (!$caller) {
      close $output;
      setpgid(0, 0) == 0 or die "setpgid: $!";
      $SIG{$_} = "DEFAULT" for qw(INT HUP TERM);
      open STDOUT, ">&", $writer or die "stdout: $!";
      close $writer;
      open STDERR, ">", "$dir/stderr" or die $!;
      @ENV{qw(PATH PERL5LIB PERL5OPT FM_TIMEOUT_CLOCK_DIR FM_TIMEOUT_CLOCK_MODE)}
        = ($path, $dir, "-MTimeoutClockFixture", $dir, $mode);
      exec "/bin/bash", "-c", q{
        unset FM_TIMEOUT_MECHANISM_OVERRIDE
        . "$1/bin/fm-timeout-lib.sh"
        trap ":" INT HUP TERM
        rc=0
        fm_run_timed 1 bash -c '\''
          trap "" INT HUP TERM
          printf "%s\n" "$$" > "$1/command"
          exec sleep 300
        '\'' _ "$2" || rc=$?
        printf "result %s\n" "$rc"
        exit "$rc"
      }, "_", $root, $dir;
      die "exec: $!";
    }
    close $writer;
    setpgid($caller, $caller);
    my ($runner, $command, $status, $eof);
    my $captured = "";
    sub read_pid {
      my $path = shift;
      open my $f, "<", $path or die $!;
      my $pid = <$f>;
      chomp $pid;
      die "invalid fixture pid" unless $pid =~ /^\d+$/ && $pid > 1;
      return $pid;
    }
    eval {
      my $ready_by = clock_gettime(CLOCK_MONOTONIC) + 10;
      for my $entry ([runner => \$runner], [command => \$command]) {
        my ($name, $pid) = @$entry;
        until (-s "$dir/$name") {
          die "fixture not ready: $name" if clock_gettime(CLOCK_MONOTONIC) >= $ready_by;
          sleep 0.01;
        }
        $$pid = read_pid("$dir/$name");
      }
      if ($mode eq "grace") {
        until (-s "$dir/grace") {
          die "timeout cleanup did not start" if clock_gettime(CLOCK_MONOTONIC) >= $ready_by;
          sleep 0.01;
        }
        kill $signal, $caller or die "signal: $!";
      }
      my $end = clock_gettime(CLOCK_MONOTONIC) + 5;
      my $select = IO::Select->new($output);
      until (defined $status && $eof) {
        if (!defined $status && waitpid($caller, WNOHANG) == $caller) { $status = $? }
        if (!$eof && $select->can_read(0.01)) {
          my $n = sysread $output, my $buf, 4096;
          die "read: $!" unless defined $n;
          $captured .= $buf;
          $eof = 1 if !$n;
        }
        die "caller or stdout exceeded the bound" if clock_gettime(CLOCK_MONOTONIC) >= $end;
      }
      my %number = (HUP => 1, INT => 2, TERM => 15);
      my $expected = $mode eq "jump" ? 124 : 128 + $number{$signal};
      my $rc = ($status & 127) ? 128 + ($status & 127) : $status >> 8;
      die "expected status $expected, got $rc" unless $rc == $expected;
      die "incorrect caller output: $captured" unless $captured eq "result $expected\n";
      while (kill(0, $command) || kill(0, -$command) || kill(0, $runner)) {
        die "owned process or group survived" if clock_gettime(CLOCK_MONOTONIC) >= $end;
        sleep 0.01;
      }
    };
    my $error = $@;
    if ($error) {
      $command ||= eval { read_pid("$dir/command") } || 0;
      $runner ||= eval { read_pid("$dir/runner") } || 0;
      kill "KILL", -$command if $command;
      kill "KILL", -$runner if $runner;
      kill "KILL", -$caller;
      waitpid $caller, 0 unless defined $status;
      die "$mode/$signal: $error";
    }
  ' "$ROOT" "$PERL_ONLY" "$dir" "$mode" "$signal"
}

test_run_timed_perl_interrupt_wins_during_timeout_cleanup() {
  local signal
  for signal in INT HUP TERM; do
    run_timed_edge_fixture grace "$signal" || fail "Perl $signal during timeout cleanup lost its status"
  done
  pass "fm_run_timed perl preserves interruption status during timeout cleanup"
}

test_run_timed_perl_timeout_ignores_wall_clock_changes() {
  run_timed_edge_fixture jump TERM || fail "Perl timeout moved with a wall-clock jump"
  pass "fm_run_timed perl bounds its deadline and cleanup despite wall-clock changes"
}

test_run_timed_perl_interrupt_wins_during_timeout_cleanup
test_run_timed_perl_timeout_ignores_wall_clock_changes
test_run_timed_perl_interrupt_cleanup
test_run_timed_perl_startup_interrupt_cleanup
test_run_timed_perl_preserves_completion_and_caller_traps
test_run_timed_preserves_piped_stdin
test_passes_the_command_status_and_output_through
test_system_bash_preserves_completion_and_signal_statuses
test_system_bash_timed_function_survives_command_builtin
test_run_timed_reports_the_bound_when_the_wrapper_records_a_signal_death
test_run_timed_passes_a_natural_exit_through_a_fired_bound
test_run_timed_keeps_stdout_and_nonzero_status_when_a_function_shadows_timeout
test_run_timed_delivers_piped_stdin_on_every_mechanism
test_term_ends_a_cooperative_command_at_the_bound
test_kill_ends_a_term_ignoring_command_after_the_grace
test_the_bound_replaces_the_calling_shell
test_a_descendant_holding_the_output_cannot_outlast_the_bound
test_a_signal_to_the_bounding_process_reaches_the_command
test_a_named_owner_that_is_gone_ends_the_command
test_an_owner_that_dies_during_startup_ends_the_command
test_a_top_level_parent_that_dies_during_startup_ends_the_command
test_perl_is_preferred_over_timeout
test_refuses_rather_than_running_unbounded
test_rejects_malformed_bounds_before_running_anything
test_gnu_timeout_kills_a_term_ignoring_command_after_the_grace
test_run_timed_external_forwards_a_caller_term
test_run_timed_external_forwards_a_caller_term_under_a_trapping_parent
test_run_timed_external_keeps_a_caller_trap_that_defers_term
test_stop_background_jobs_ends_an_external_runner_before_the_caller_exits
test_stop_background_jobs_never_signals_a_group_it_did_not_lead
test_bash_runner_returns_when_term_is_ignored_on_entry
test_cancellable_command_stops_when_its_killed_caller_is_unreaped
test_watchdog_does_not_probe_for_a_zombie_before_its_first_sleep
test_cancelled_command_stops_when_its_caller_is_killed_during_the_grace
test_command_cancelled_before_its_watchdog_stops_when_its_caller_is_killed
test_run_timed_external_keeps_a_trap_the_caller_set_during_the_wait
test_run_timed_external_ends_leftovers_before_a_late_term
test_run_timed_external_gives_a_nested_bound_time_to_stop
test_run_timed_external_grace_survives_an_exiting_caller_trap
test_cancellable_runner_start_failure_is_not_a_bound
test_run_timed_cmd_bounds_a_command_without_the_watchdog
test_run_timed_cmd_keeps_the_watchdog_where_it_cannot_exec
test_timed_out_names_exactly_the_bound_statuses
