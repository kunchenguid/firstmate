#!/usr/bin/env bash
# Behavior tests for fm-check-unregister.sh: refuse empty-variable retirement,
# and remove only the two named custom-check files on the happy path.
# Also covers fm-check-register.sh --run-once.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

UNREGISTER="$ROOT/bin/fm-check-unregister.sh"
REGISTER="$ROOT/bin/fm-check-register.sh"
TMP_ROOT=$(fm_test_tmproot fm-check-unregister)
REAL_RM=$(command -v rm)

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

write_registered_check() {
  local home=$1 id=$2
  cat > "$home/state/$id.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'custom-ready\n'
SH
  chmod 0700 "$home/state/$id.check.sh"
  FM_HOME="$home" "$REGISTER" "$id" >/dev/null \
    || fail "could not register custom check $id"
}

install_rm_logger() {
  local home=$1 fakebin log
  fakebin=$(fm_fakebin "$home")
  log="$home/rm.log"
  : > "$log"
  cat > "$fakebin/rm" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exec "$REAL_RM" "\$@"
SH
  chmod +x "$fakebin/rm"
  printf '%s\n' "$log"
}

assert_rm_not_invoked() {
  local log=$1
  [ -s "$log" ] && fail "retire path invoked rm while refusing"$'\n'"--- rm log ---"$'\n'"$(cat "$log")"
}

write_check() {  # <home> <id>, body on stdin
  cat > "$1/state/$2.check.sh"
  chmod 0700 "$1/state/$2.check.sh"
}

assert_no_snapshot_left() {
  local left
  left=$(find "$1/state" -name '.fm-custom-check*')
  [ -z "$left" ] || fail "run-once left a private file behind: $left"
}

test_run_once_shows_output_and_exit_code() {
  local home status expected
  home=$(make_home run-once)
  write_check "$home" nightly <<'SH'
#!/usr/bin/env bash
printf 'ran\n' >> "$FM_HOME/runs"
printf '%s\n' "$0" > "$FM_HOME/ran-from"
umask > "$FM_HOME/umask"
printf 'due'
printf 'why\n' >&2
exit 3
SH
  status=0
  ( umask 022; FM_HOME="$home" "$REGISTER" nightly --run-once ) >"$home/out" 2>"$home/err" || status=$?
  expect_code 3 "$status" "run-once with a failing check"
  expected=$'registered: state/nightly.check.sh\ndue\nexit code: 3'
  [ "$(cat "$home/out")" = "$expected" ] || fail "run-once printed: $(cat "$home/out")"
  [ "$(cat "$home/err")" = why ] || fail "run-once hid the check's stderr: $(cat "$home/err")"
  [ "$(cat "$home/runs")" = ran ] || fail "run-once did not run the check exactly once"
  assert_contains "$(cat "$home/ran-from")" "$home/state/.fm-custom-check." \
    "run-once did not execute the private snapshot"
  [ "$(cat "$home/umask")" = 0022 ] || fail "run-once changed the check's umask to $(cat "$home/umask")"
  assert_present "$home/state/nightly.check-trust" "a failing run-once dropped the registration"
  assert_no_snapshot_left "$home"

  write_check "$home" quiet <<'SH'
#!/usr/bin/env bash
cat
SH
  status=0
  FM_HOME="$home" "$REGISTER" quiet --run-once <<<'caller input' >"$home/out" 2>"$home/err" || status=$?
  expect_code 0 "$status" "run-once with a silent check"
  assert_not_contains "$(cat "$home/out")" "caller input" "the check read the caller's standard input"
  assert_contains "$(cat "$home/out")" "exit code: 0" "a silent check did not report its exit code"
  pass "run-once shows the check's output and exit code from the trusted snapshot"
}

test_run_once_stops_at_the_check_timeout() {
  local home status
  home=$(make_home run-once-timeout)
  write_check "$home" slow <<'SH'
#!/usr/bin/env bash
trap 'sleep 0.3; printf "cleaned up\n"; exit 7' TERM
printf 'before the cut\n'
sleep 30
printf 'after the cut\n'
SH
  status=0
  FM_HOME="$home" FM_CHECK_TIMEOUT=1 "$REGISTER" slow --run-once >"$home/out" 2>"$home/err" || status=$?
  expect_code 124 "$status" "run-once past the check timeout"
  assert_contains "$(cat "$home/out")" "before the cut" "run-once dropped output printed before the timeout"
  assert_contains "$(cat "$home/out")" "cleaned up" "run-once cut the check's own cleanup short"
  assert_contains "$(cat "$home/out")" "exit code: 124" "run-once did not report the timeout"
  assert_not_contains "$(cat "$home/out")" "after the cut" "run-once let the check outlive the timeout"
  assert_no_snapshot_left "$home"
  pass "run-once stops a check at FM_CHECK_TIMEOUT"
}

process_is_running() {  # <pid>
  case "$(ps -o stat= -p "$1" 2>/dev/null)" in ''|Z*) return 1 ;; esac
}

run_once_with_children() {  # <label> <PATH> <timeout> <expected-exit> <last-command>
  local label=$1 path=$2 bound=$3 expected=$4 last=$5 home status bystander child left='' count=0
  home=$(make_home "run-once-children-$label")
  { cat <<'SH'; printf '%s\n' "$last"; } | write_check "$home" forks
#!/usr/bin/env bash
printf '%s\n' "$$" "$PPID" > "$FM_HOME/owned"
sleep 60 &
printf '%s\n' "$!" >> "$FM_HOME/owned"
bash -c 'trap "" TERM; : > "$FM_HOME/stubborn"; while :; do sleep 1; done' &
printf '%s\n' "$!" >> "$FM_HOME/owned"
while [ ! -e "$FM_HOME/stubborn" ]; do sleep 0.01; done
printf 'children up\n'
SH
  sleep 120 &
  bystander=$!
  status=0
  # The outer bound turns a hung --run-once into a failure instead of a hung suite.
  fm_run_timed 60 env PATH="$path" FM_HOME="$home" FM_CHECK_TIMEOUT="$bound" "$REGISTER" forks --run-once \
    >"$home/out" 2>"$home/err" || status=$?
  while read -r child; do
    count=$((count + 1))
    process_is_running "$child" || continue
    left="$left $child"
    kill -KILL "$child" 2>/dev/null || true
  done < "$home/owned"
  process_is_running "$bystander" || fail "$label: run-once ended a process the check does not own"
  kill "$bystander" 2>/dev/null || true
  [ "$count" -eq 4 ] || fail "$label: the check did not start both children: $(cat "$home/err")"
  [ -z "$left" ] || fail "$label: run-once left the check's processes running:$left"
  expect_code "$expected" "$status" "$label"
  [ "$(cat "$home/out")" = $'registered: state/forks.check.sh\nchildren up\n\nexit code: '"$expected" ] \
    || fail "$label: run-once printed: $(cat "$home/out")"
  [ "$expected" -ge 124 ] || [ ! -s "$home/err" ] || fail "$label: run-once wrote to stderr: $(cat "$home/err")"
  assert_no_snapshot_left "$home"
}

make_run_once_paths() {  # sets NOPERL and BUSYBOX_PATHS
  local dir real
  NOPERL=$TMP_ROOT/noperl
  mkdir -p "$NOPERL" "$TMP_ROOT/busybox-like"
  while IFS= read -r dir; do
    [ ! -d "$dir" ] || find "$dir" -maxdepth 1 ! -type d ! -name perl -exec ln -s {} "$NOPERL/" \; 2>/dev/null
  done <<<"${PATH//:/$'\n'}"
  ! PATH="$NOPERL" command -v perl >/dev/null 2>&1 || fail "perl is still reachable on the no-perl PATH"

  # BusyBox timeout becomes the command and signals it from a helper process, so
  # its caller sees the command's own status at the bound, never a 124 of its own.
  cat > "$TMP_ROOT/busybox-like/timeout" <<'SH'
#!/usr/bin/env bash
[ "$1" = -k ] || exit 125
seconds=$3 pid=$$
shift 3
( SECONDS=0
  while kill -0 "$pid"; do
    [ "$SECONDS" -le "$seconds" ] || { kill -TERM "$pid"; exit; }
    sleep 0.1
  done ) </dev/null >/dev/null 2>&1 3>&- 4>&- &
exec "$@"
SH
  chmod 0755 "$TMP_ROOT/busybox-like/timeout"
  BUSYBOX_PATHS=("$TMP_ROOT/busybox-like:$NOPERL")
  if real=$(type -P busybox) && "$real" timeout 1 true 2>/dev/null; then
    mkdir "$TMP_ROOT/busybox-real"
    ln -s "$real" "$TMP_ROOT/busybox-real/timeout"
    BUSYBOX_PATHS+=("$TMP_ROOT/busybox-real:$NOPERL")
  fi
}

test_run_once_ends_only_the_checks_children() {
  local path n=0 ignore_term='trap "" TERM; while :; do sleep 1; done'
  run_once_with_children returned "$PATH" 30 4 'exit 4'
  run_once_with_children timed-out "$PATH" 3 124 "$ignore_term"
  run_once_with_children returned-without-perl "$NOPERL" 30 4 'exit 4'
  run_once_with_children timed-out-without-perl "$NOPERL" 3 124 "$ignore_term"
  run_once_with_children stopped "$PATH" 3 124 'kill -STOP 0'
  run_once_with_children stopped-without-perl "$NOPERL" 3 124 'kill -STOP 0'
  for path in "${BUSYBOX_PATHS[@]}"; do
    n=$((n + 1))
    run_once_with_children "timed-out-busybox-$n" "$path" 3 143 "$ignore_term"
    run_once_with_children "stopped-busybox-$n" "$path" 3 143 'kill -STOP 0'
  done
  pass "run-once ends the check's children, and nothing else, on every timeout backend"
}

test_run_once_ends_a_check_that_stops_before_the_supervisor_waits() {
  local path hook=$TMP_ROOT/hold-supervisor.sh n=0 stopped
  # shellcheck disable=SC2016 # The check expands its own variables.
  local stop_group='trap "" HUP TERM; kill -STOP 0; while :; do sleep 1; done'
  stopped=$((128 + $(kill -l STOP)))
  # Holds the supervisor, the only "bash -c" that turns job control off, until the
  # check has stopped, so Bash records the stop. TERM at the bound ends the hold.
  cat > "$hook" <<'SH'
if [ -n "${BASH_EXECUTION_STRING:-}" ]; then
  set() {
    [ "$*" != +m ] || : "$(
      until case "$(ps -o stat= -p "$(sed -n 1p "$FM_HOME/owned" 2>/dev/null)" 2>/dev/null)" in T*) ;; *) false ;; esac
      do sleep 0.05; done
      sleep "$HOLD_SUPERVISOR"
    )"
    builtin set "$@"
  }
fi
SH
  for path in "$PATH" "$NOPERL"; do
    n=$((n + 1))
    BASH_ENV="$hook" HOLD_SUPERVISOR=0.2 run_once_with_children "early-stop-$n" "$path" 20 "$stopped" "$stop_group"
    BASH_ENV="$hook" HOLD_SUPERVISOR=30 run_once_with_children "early-stop-timed-out-$n" "$path" 3 124 "$stop_group"
  done
  pass "run-once ends a check that ignores HUP and TERM and stops its group before the supervisor waits"
}

test_run_once_keeps_143_apart_from_a_timeout() {
  local path n=0 home status id
  for path in "$PATH" "$NOPERL" "${BUSYBOX_PATHS[@]}"; do
    n=$((n + 1))
    home=$(make_home "run-once-143-$n")
    write_check "$home" returns <<'SH'
#!/usr/bin/env bash
exit 143
SH
    # The runner's parent is the process every backend signals at the bound.
    write_check "$home" stopped-early <<'SH'
#!/usr/bin/env bash
kill -TERM "$(ps -o ppid= -p "$PPID" | tr -d '[:space:]')"
sleep 60
SH
    for id in returns stopped-early; do
      status=0
      PATH="$path" FM_HOME="$home" FM_CHECK_TIMEOUT=30 "$REGISTER" "$id" --run-once >"$home/out" 2>/dev/null || status=$?
      expect_code 143 "$status" "run-once $id on PATH $n"
      assert_contains "$(cat "$home/out")" "exit code: 143" "run-once $id on PATH $n was reported as something else"
      assert_no_snapshot_left "$home"
    done
  done
  pass "run-once reports 143 for a check that exits 143 or is stopped before the bound"
}

test_run_once_reports_a_check_that_kills_its_runner() {
  local home status=0
  home=$(make_home run-once-killed-runner)
  write_check "$home" nightly <<'SH'
#!/usr/bin/env bash
kill -KILL "$PPID"
SH
  FM_HOME="$home" "$REGISTER" nightly --run-once >"$home/out" 2>/dev/null || status=$?
  expect_code 137 "$status" "run-once whose check killed its runner"
  assert_contains "$(cat "$home/out")" "exit code: 137" "a killed runner was not reported"
  assert_no_snapshot_left "$home"
  pass "run-once does not report success when the check kills its runner"
}

test_run_once_refuses_without_proof_of_its_own_group() {
  local home status
  home=$(make_home run-once-unowned)
  mkdir "$home/fakebin"
  printf '#!/usr/bin/env bash\necho 1\n' > "$home/fakebin/ps"
  chmod 0755 "$home/fakebin/ps"
  write_check "$home" nightly <<'SH'
#!/usr/bin/env bash
printf 'ran\n' >> "$FM_HOME/runs"
SH
  status=0
  PATH="$home/fakebin:$PATH" FM_HOME="$home" "$REGISTER" nightly --run-once >"$home/out" 2>"$home/err" || status=$?
  expect_code 1 "$status" "run-once without its own process group"
  assert_contains "$(cat "$home/err")" "error: check not run" "an unproved process group was not reported"
  assert_not_contains "$(cat "$home/out")" "exit code:" "a check that never ran was given an exit code"
  assert_absent "$home/runs" "run-once ran the check without proving its process group"
  assert_no_snapshot_left "$home"
  pass "run-once refuses to run a check whose process group it cannot prove"
}

test_run_once_gives_no_exit_code_when_the_check_never_started() {
  local home status case_name path bound code notool=$TMP_ROOT/no-bounding-tool
  home=$(make_home run-once-not-started)
  cp -RP "$NOPERL" "$notool"
  rm -f "$notool/timeout" "$notool/gtimeout"
  write_check "$home" nightly <<'SH'
#!/usr/bin/env bash
printf 'ran\n' >> "$FM_HOME/runs"
SH
  while read -r case_name path bound; do
    status=0
    PATH="$path" FM_HOME="$home" FM_CHECK_TIMEOUT="$bound" "$REGISTER" nightly --run-once \
      >"$home/out" 2>"$home/err" </dev/null || status=$?
    expect_code 1 "$status" "run-once with $case_name"
    assert_contains "$(cat "$home/err")" "error: check not run" "$case_name was not reported as a check that never ran"
    assert_not_contains "$(cat "$home/out")" "exit code:" "$case_name was given an exit code"
    assert_absent "$home/runs" "$case_name still ran the check"
    assert_no_snapshot_left "$home"
  done <<EOF
fractional-bound $PATH 0.5
suffixed-bound $PATH 1m
zero-bound $PATH 0
no-bounding-tool $notool 30
EOF

  for code in 125 127; do
    write_check "$home" nightly <<SH
#!/usr/bin/env bash
exit $code
SH
    status=0
    FM_HOME="$home" "$REGISTER" nightly --run-once >"$home/out" 2>"$home/err" || status=$?
    expect_code "$code" "$status" "run-once whose check exits $code"
    assert_contains "$(cat "$home/out")" "exit code: $code" "the check's own $code was not shown"
    [ ! -s "$home/err" ] || fail "the check's own $code was reported as an error: $(cat "$home/err")"
  done
  pass "run-once tells a check that never started from one that exits 125 or 127"
}

test_run_once_refusals_and_default_never_run_the_check() {
  local home status args
  home=$(make_home run-once-refusals)
  write_check "$home" nightly <<'SH'
#!/usr/bin/env bash
printf 'ran\n' >> "$FM_HOME/runs"
SH
  for args in "nightly --bogus" "--run-once nightly" "nightly --run-once extra" "../nightly --run-once"; do
    status=0
    # shellcheck disable=SC2086 # Each case is a deliberate argument list.
    FM_HOME="$home" "$REGISTER" $args >"$home/out" 2>"$home/err" || status=$?
    expect_code 2 "$status" "register $args"
    assert_absent "$home/state/nightly.check-trust" "register $args bound the check"
  done

  chmod 0755 "$home/state/nightly.check.sh"
  status=0
  FM_HOME="$home" "$REGISTER" nightly --run-once >"$home/out" 2>"$home/err" || status=$?
  expect_code 1 "$status" "run-once on a non-private check"
  assert_absent "$home/state/nightly.check-trust" "run-once bound a non-private check"

  chmod 0700 "$home/state/nightly.check.sh"
  FM_HOME="$home" "$REGISTER" nightly >"$home/out" 2>"$home/err" || fail "plain registration failed"
  [ "$(cat "$home/out")" = "registered: state/nightly.check.sh" ] \
    || fail "plain registration output changed: $(cat "$home/out")"
  assert_absent "$home/runs" "a refusal or a plain registration ran the check"
  pass "refused arguments, unsafe checks and plain registration never run the check"
}

test_empty_id_and_empty_state_refuse_without_stray_rm() {
  local home out err status log canary_empty_id canary_sibling decoy
  home=$(make_home empty-var)
  out="$home/out.txt"
  err="$home/err.txt"
  log=$(install_rm_logger "$home")
  canary_empty_id="$home/state/.check.sh"
  canary_sibling="$home/state/keep.check.sh"
  decoy="$home/decoy.check.sh"
  printf 'canary-empty-id\n' > "$canary_empty_id"
  printf 'sibling\n' > "$canary_sibling"
  printf 'decoy\n' > "$decoy"
  chmod 0700 "$canary_empty_id" "$canary_sibling"

  status=0
  PATH="$home/fakebin:$PATH" STATE='' ID='' FM_HOME="$home" \
    "$UNREGISTER" >"$out" 2>"$err" || status=$?
  expect_code 2 "$status" "unregister with no id"
  assert_contains "$(cat "$err")" "error:" "missing-id refusal had no stderr"
  assert_present "$canary_empty_id" "empty-id expansion deleted state/.check.sh"
  assert_present "$canary_sibling" "missing-id call deleted a sibling check file"
  assert_present "$decoy" "missing-id call deleted a decoy outside state/"
  assert_rm_not_invoked "$log"

  status=0
  : > "$log"
  PATH="$home/fakebin:$PATH" STATE='' ID='' FM_HOME="$home" \
    "$UNREGISTER" "" >"$out" 2>"$err" || status=$?
  expect_code 2 "$status" "unregister with empty id"
  assert_contains "$(cat "$err")" "error:" "empty-id refusal had no stderr"
  assert_present "$canary_empty_id" "empty-string id deleted state/.check.sh"
  assert_rm_not_invoked "$log"

  status=0
  : > "$log"
  PATH="$home/fakebin:$PATH" STATE='' ID='' FM_HOME="$home" \
    "$UNREGISTER" "../escape" >"$out" 2>"$err" || status=$?
  expect_code 2 "$status" "unregister with unsafe id"
  assert_present "$canary_empty_id" "unsafe id deleted state/.check.sh"
  assert_rm_not_invoked "$log"

  mkdir -p "$home/nostate-home"
  printf 'pre-state-canary\n' > "$home/nostate-home/.check.sh"
  status=0
  : > "$log"
  PATH="$home/fakebin:$PATH" STATE='' ID='' FM_HOME="$home/nostate-home" \
    "$UNREGISTER" demo-check >"$out" 2>"$err" || status=$?
  expect_code 1 "$status" "unregister with missing state dir"
  assert_contains "$(cat "$err")" "state directory is unavailable" \
    "missing state dir refusal used the wrong stderr"
  assert_present "$home/nostate-home/.check.sh" \
    "missing-state-dir call deleted a stray path in the home"
  assert_present "$canary_empty_id" "missing-state-dir call reached another home's files"
  assert_rm_not_invoked "$log"

  status=0
  : > "$log"
  PATH="$home/fakebin:$PATH" STATE='' ID='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/missing-state" \
    "$UNREGISTER" demo-check >"$out" 2>"$err" || status=$?
  expect_code 1 "$status" "unregister with empty-equivalent state override"
  assert_contains "$(cat "$err")" "state directory is unavailable" \
    "non-directory state override refusal used the wrong stderr"
  assert_present "$canary_empty_id" "bad state override deleted state/.check.sh"
  assert_present "$canary_sibling" "bad state override deleted a sibling"
  assert_rm_not_invoked "$log"

  pass "empty id or missing state dir refuses loudly and never rms a stray path"
}

# An empty FM_STATE_OVERRIDE means unset, exactly as fm-check-register.sh reads
# it, so a check registered under that environment can also be retired.
test_empty_state_override_means_home_state() {
  local home out err status sibling
  home=$(make_home override-empty)
  out="$home/out.txt"
  err="$home/err.txt"
  sibling="$home/state/keep.check.sh"
  printf 'sibling\n' > "$sibling"
  chmod 0700 "$sibling"
  cat > "$home/state/override-empty.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'custom-ready\n'
SH
  chmod 0700 "$home/state/override-empty.check.sh"
  FM_HOME="$home" FM_STATE_OVERRIDE='' "$REGISTER" override-empty >/dev/null \
    || fail "register refused an empty state override"
  assert_present "$home/state/override-empty.check-trust" \
    "register with an empty override did not bind trust under the home state"

  status=0
  FM_HOME="$home" FM_STATE_OVERRIDE='' \
    "$UNREGISTER" override-empty >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "unregister with an empty state override"
  assert_absent "$home/state/override-empty.check.sh" \
    "empty state override left the home state check in place"
  assert_absent "$home/state/override-empty.check-trust" \
    "empty state override left the home state trust binding in place"
  assert_present "$sibling" "empty state override removed a sibling check"
  pass "an empty state override retires the check from the home state, like register"
}

test_happy_path_removes_only_check_and_trust() {
  local home out err status sibling meta
  home=$(make_home happy)
  out="$home/out.txt"
  err="$home/err.txt"
  sibling="$home/state/other.check.sh"
  meta="$home/state/demo-check.meta"
  write_registered_check "$home" demo-check
  printf '#!/usr/bin/env bash\nprintf other\n' > "$sibling"
  chmod 0700 "$sibling"
  printf 'keep-meta\n' > "$meta"
  assert_present "$home/state/demo-check.check.sh" "fixture check.sh missing before unregister"
  assert_present "$home/state/demo-check.check-trust" "fixture check-trust missing before unregister"

  status=0
  STATE='' ID='' FM_HOME="$home" "$UNREGISTER" demo-check >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "happy-path unregister"
  assert_contains "$(cat "$out")" "unregistered: state/demo-check.check.sh" \
    "happy path did not report unregistration"
  assert_absent "$home/state/demo-check.check.sh" "happy path left check.sh behind"
  assert_absent "$home/state/demo-check.check-trust" "happy path left check-trust behind"
  assert_present "$sibling" "happy path deleted a sibling check.sh"
  assert_present "$meta" "happy path deleted an unrelated state file"

  pass "happy path removes only the named check.sh and check-trust"
}

test_unsafe_hardlink_or_symlink_is_refused() {
  local home out err status alias
  home=$(make_home unsafe)
  out="$home/out.txt"
  err="$home/err.txt"
  write_registered_check "$home" custom
  alias="$home/custom-check.alias"
  ln "$home/state/custom.check.sh" "$alias"

  status=0
  FM_HOME="$home" "$UNREGISTER" custom >"$out" 2>"$err" || status=$?
  expect_code 1 "$status" "unregister hard-linked check.sh"
  assert_contains "$(cat "$err")" "unsafe to remove" "hard-link refusal used the wrong stderr"
  assert_present "$home/state/custom.check.sh" "hard-link refusal deleted check.sh"
  assert_present "$home/state/custom.check-trust" "hard-link refusal deleted check-trust"
  assert_present "$alias" "hard-link refusal deleted the external alias"

  rm -f "$alias"
  rm -f "$home/state/custom.check.sh"
  printf '#!/usr/bin/env bash\nprintf target\n' > "$home/outside.check.sh"
  chmod 0700 "$home/outside.check.sh"
  ln -s "$home/outside.check.sh" "$home/state/custom.check.sh"

  status=0
  FM_HOME="$home" "$UNREGISTER" custom >"$out" 2>"$err" || status=$?
  expect_code 1 "$status" "unregister symlink check.sh"
  assert_contains "$(cat "$err")" "unsafe to remove" "symlink refusal used the wrong stderr"
  assert_present "$home/state/custom.check.sh" "symlink refusal removed the state symlink"
  assert_present "$home/outside.check.sh" "symlink refusal deleted the external target"
  assert_present "$home/state/custom.check-trust" "symlink refusal deleted check-trust"

  pass "hard-linked or symlinked artifacts are refused and left in place"
}

test_run_once_shows_output_and_exit_code
test_run_once_stops_at_the_check_timeout
make_run_once_paths
test_run_once_ends_only_the_checks_children
test_run_once_ends_a_check_that_stops_before_the_supervisor_waits
test_run_once_keeps_143_apart_from_a_timeout
test_run_once_reports_a_check_that_kills_its_runner
test_run_once_refuses_without_proof_of_its_own_group
test_run_once_gives_no_exit_code_when_the_check_never_started
test_run_once_refusals_and_default_never_run_the_check
test_empty_id_and_empty_state_refuse_without_stray_rm
test_empty_state_override_means_home_state
test_happy_path_removes_only_check_and_trust
test_unsafe_hardlink_or_symlink_is_refused
