#!/usr/bin/env bash
# tests/fm-droid-supervision.test.sh - Droid secondmate wake admission and
# delivery binding (bin/fm-droid-supervision.sh). Admission is the real
# read-only preflight that fresh spawn, direct relaunch and control-plane
# relaunch share; each refusal case breaks exactly one input. Publication is
# exercised through the real busy-event writer with only the Orca terminal and
# process observations controlled.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-droid-supervision)
SUP="$ROOT/bin/fm-droid-supervision.sh"

# A seeded local secondmate home with a valid parent binding, plus fake droid
# and orca binaries. ORCA_READY selects the runtime status the fake reports.
make_world() {  # <name>
  local w="$TMP_ROOT/$1"
  mkdir -p "$w/parent/state" "$w/home/state" "$w/fakebin" "$w/user/.factory"
  w=$(cd -P "$w" && pwd -P)
  printf '%s\n' mate > "$w/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$w/parent" > "$w/home/.fm-secondmate-parent"
  cat > "$w/fakebin/droid" <<'SH'
#!/bin/sh
[ "$1" = --version ] && { echo 1.28.0; exit 0; }
exit 1
SH
  cat > "$w/fakebin/orca" <<'SH'
#!/bin/sh
if [ "$1" = status ]; then
  if [ "${ORCA_READY:-yes}" = yes ]; then
    printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'
  else
    printf '{"ok":true,"result":{"runtime":{"reachable":false,"state":"starting"}}}\n'
  fi
  exit 0
fi
exit 1
SH
  chmod +x "$w/fakebin/droid" "$w/fakebin/orca"
  printf '%s\n' "$w"
}

preflight() {  # <world> <backend> [root]
  local root=${3:-$ROOT}
  env HOME="$1/user" PATH="$1/fakebin:$PATH" FM_ORCA_CLI_CACHE=0 \
    "$root/bin/fm-droid-supervision.sh" preflight "$2" "$1/home" 2>&1
}

test_preflight_admits_only_a_complete_candidate() {
  local w out rc
  w=$(make_world complete)
  out=$(preflight "$w" orca) || fail "a complete Droid secondmate candidate should be admitted: $out"

  rc=0; out=$(preflight "$w" tmux) || rc=$?
  expect_code 1 "$rc" "a non-Orca backend must refuse"
  assert_contains "$out" "requires Orca (selected backend: tmux)" "wrong-backend refusal should name the backend"

  rc=0; out=$(FM_DROID_SECONDMATE_ORCA=1 preflight "$w" herdr) || rc=$?
  expect_code 1 "$rc" "a laboratory opt-in must not admit a wrong backend"

  printf '{"hooksDisabled": true}\n' > "$w/user/.factory/settings.json"
  rc=0; out=$(preflight "$w" orca) || rc=$?
  expect_code 1 "$rc" "operator-disabled hooks must refuse"
  assert_contains "$out" "hooks are disabled" "disabled-hook refusal should name the policy"
  rm "$w/user/.factory/settings.json"

  rc=0; out=$(ORCA_READY=no preflight "$w" orca) || rc=$?
  expect_code 1 "$rc" "an Orca runtime that is not ready must refuse"
  assert_contains "$out" "ready local Orca runtime" "route refusal should name the runtime"

  mv "$w/fakebin/droid" "$w/fakebin/droid.off"
  rc=0; out=$(env HOME="$w/user" PATH="$w/fakebin:/usr/bin:/bin" FM_ORCA_CLI_CACHE=0 "$SUP" preflight orca "$w/home" 2>&1) || rc=$?
  expect_code 1 "$rc" "a missing droid binary must refuse"
  assert_contains "$out" "runnable droid binary" "binary refusal should name droid"
  mv "$w/fakebin/droid.off" "$w/fakebin/droid"

  mv "$w/home/.fm-secondmate-parent" "$w/parent.saved"
  rc=0; out=$(preflight "$w" orca) || rc=$?
  expect_code 1 "$rc" "a home without a parent binding must refuse"
  assert_contains "$out" "valid parent binding" "binding refusal should name the parent record"
  mv "$w/parent.saved" "$w/home/.fm-secondmate-parent"

  preflight "$w" orca >/dev/null || fail "restoring every input should admit again"
  pass "Droid wake preflight admits a complete candidate and refuses each missing input"
}

test_preflight_refuses_an_installation_without_the_protocol() {
  local w stale out rc
  w=$(make_world stale-protocol)
  stale="$TMP_ROOT/stale-install"
  mkdir -p "$stale/docs/supervision-protocols"
  cp -R "$ROOT/bin" "$stale/bin"
  rc=0; out=$(preflight "$w" orca "$stale") || rc=$?
  expect_code 1 "$rc" "an installation without the Droid protocol must refuse"
  assert_contains "$out" "protocol is not installed" "absent-protocol refusal should name the protocol"
  printf 'Mode: Droid secondmate protocol reference.\n' > "$stale/docs/supervision-protocols/droid.md"
  chmod 000 "$stale/docs/supervision-protocols/droid.md"
  rc=0; out=$(preflight "$w" orca "$stale") || rc=$?
  chmod 644 "$stale/docs/supervision-protocols/droid.md"
  if [ "$(id -u)" != 0 ]; then
    expect_code 1 "$rc" "an unreadable Droid protocol must refuse"
  fi
  pass "Droid wake preflight refuses an absent or unreadable protocol"
}

# Publication world: a parent state with a registered Droid secondmate record.
publish_world() {  # <name>
  local w
  w=$(make_world "$1")
  fm_write_meta "$w/parent/state/mate.meta" 'kind=secondmate' 'harness=droid' 'backend=orca' \
    "home=$w/home" "worktree=$w/home" "project=$w/home" 'window=fm-mate' 'terminal=term-1' \
    "orca_worktree_id=wt::$w/home" 'endpoint_task_id=mate' 'spawn_gen=g1'
  printf '%s\n' "$w"
}

# Run publish with the Orca observations controlled; everything else is real.
run_publish() {  # <world> <incarnation> <worktree> [timeout]
  # shellcheck disable=SC2016 # The inner shell expands these variables.
  env W="$1" INC="$2" OWT="$3" SUP="$SUP" TIMEOUT="${4:-2}" bash -c '
    . "$SUP"
    fm_droid_supervision_libs
    fm_backend_orca_terminal_facts() { printf "ok\037true\037\037local\037pty-1\037%s\037true\037%s" "$OWT" "$INC"; }
    fm_droid_process_identity() { [ "$1" = pty-1 ] && printf "proc-identity-1"; }
    if [ -n "${LOCK_FAIL:-}" ]; then
      fm_lock_acquire_wait() { return 1; }
      fm_lock_release() { printf "released %s\n" "$1" >> "$W/lock-releases"; }
    fi
    fm_droid_supervision_publish "$W/parent/state" mate "$TIMEOUT"
  ' 2>&1
}

test_publish_requires_the_current_generation_stop() {
  local w gen out rc
  w=$(publish_world publish)
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$w/parent/state" mate --state busy --source droid-hook --event user-prompt-submit)
  printf 'busy_gen=%s\n' "$gen" >> "$w/parent/state/mate.meta"

  rc=0; out=$(run_publish "$w" inc-1 "$w/home" 1) || rc=$?
  expect_code 1 "$rc" "a seed-only record must not publish a delivery binding"
  assert_contains "$out" "did not acknowledge its hooks" "handshake refusal should name the hook acknowledgement"
  if grep -q '^orca_wake_' "$w/parent/state/mate.meta"; then fail "refused handshake published a binding"; fi

  bash "$ROOT/bin/fm-busy-event.sh" apply "$w/parent/state" mate idle --gen "$gen" --source droid-hook --event stop >/dev/null ||
    fail "fixture Stop event was refused"
  rc=0; out=$(run_publish "$w" inc-1 "$w/other") || rc=$?
  expect_code 1 "$rc" "a terminal outside the home must not publish"
  if grep -q '^orca_wake_' "$w/parent/state/mate.meta"; then fail "foreign terminal published a binding"; fi

  out=$(run_publish "$w" inc-1 "$w/home") || fail "current generation Stop should publish: $out"
  [ "$(sed -n "s/^orca_wake_incarnation=//p" "$w/parent/state/mate.meta")" = inc-1 ] || fail "incarnation was not bound"
  [ "$(sed -n "s/^orca_wake_process=//p" "$w/parent/state/mate.meta")" = proc-identity-1 ] || fail "process was not bound"

  # Without the record lock, publication must neither rewrite nor release.
  cp "$w/parent/state/mate.meta" "$w/meta-before-lock"
  rc=0; out=$(LOCK_FAIL=1 run_publish "$w" inc-9 "$w/home") || rc=$?
  expect_code 1 "$rc" "an unheld record lock must refuse publication"
  cmp -s "$w/meta-before-lock" "$w/parent/state/mate.meta" || fail "publication rewrote the record without its lock"
  [ ! -e "$w/lock-releases" ] || fail "publication released a lock it did not hold: $(cat "$w/lock-releases")"

  # A replacement generation's old acknowledgement cannot be reused.
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$w/parent/state" mate --state busy --source droid-hook --event user-prompt-submit)
  sed -i "s/^busy_gen=.*/busy_gen=$gen/" "$w/parent/state/mate.meta"
  sed -i '/^orca_wake_/d' "$w/parent/state/mate.meta"
  rc=0; out=$(run_publish "$w" inc-2 "$w/home" 1) || rc=$?
  expect_code 1 "$rc" "a new generation must acknowledge its own hooks"
  if grep -q '^orca_wake_' "$w/parent/state/mate.meta"; then fail "stale acknowledgement published a binding"; fi
  pass "binding publication requires this generation's Stop acknowledgement and a terminal in the home"
}

fm_test_run \
  test_preflight_admits_only_a_complete_candidate \
  test_preflight_refuses_an_installation_without_the_protocol \
  test_publish_requires_the_current_generation_stop
