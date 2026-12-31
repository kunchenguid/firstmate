#!/usr/bin/env bash
# Behavior tests for the Claude Stop-owned watcher auto-arm
# (bin/fm-claude-stop-autoarm.sh, docs/watcher-continuity.md).
#
# The hook fires as a Claude asyncRewake Stop hook. These tests run it hermetically
# as a child of a fake harness (a bash symlink named "claude") whose pid is
# written into the fixture home's state/.lock for ordinary owned-lock cases.
# Stale-owner cases instead leave a dead recorded pid for the hook to reclaim
# through the real fm-lock.sh path. The arm wrapper is a per-test fixture, so no
# real watcher, model, or fleet state is touched.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child, and grep needles are literal strings
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-stop-autoarm)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
export FAKE_CLAUDE

# Copy the hook and its sourced dependencies into a fixture checkout.
install_autoarm_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-parent-channel-lib.sh" "$ROOT/bin/fm-secondmate-parent-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$dir/bin/fm-session-lock-lib.sh"
  cp "$ROOT/bin/fm-omp-process-lib.sh" "$dir/bin/fm-omp-process-lib.sh"
  cp "$ROOT/bin/fm-agy-process-lib.sh" "$dir/bin/fm-agy-process-lib.sh"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  cp "$ROOT/bin/fm-lease-lib.sh" "$dir/bin/fm-lease-lib.sh"
  cp "$ROOT/bin/fm-afk-contract.sh" "$dir/bin/fm-afk-contract.sh"
  cp "$ROOT/bin/fm-classify-lib.sh" "$dir/bin/fm-classify-lib.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-lock.sh" "$dir/bin/fm-afk-contract.sh"
}

# A Claude home runs the supervision host unless config/supervision-host-off
# opts it out, so the fixture home opts out: most cases exercise the plain arm,
# and the supervision-host cases below remove the opt-out.
make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/config"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/config/supervision-host-off"
  install_autoarm_scripts "$dir"
  printf '%s\n' "$dir"
}

make_secondmate_dir() {
  local dir=$1
  make_primary_dir "$dir" >/dev/null
  printf 'sm-autoarm-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# A genuine linked git worktree: the shape every crewmate/scout task worktree
# has (git-dir != git-common-dir), which must keep the hook inert.
make_crewmate_worktree_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/autoarm-test-branch
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_autoarm_scripts "$dir"
  printf '%s\n' "$dir"
}

# Run the hook as a child of the fake harness holding the fixture home's
# session lock. $1 = fixture dir. $2 = optional Stop payload, defaulting to a
# bare Claude-shaped payload with no transcript_path. Any extra env
# assignments must be exported before invocation. Captures stdout+stderr;
# exit code on stdout of the caller.
run_autoarm() {
  local dir=$1 payload=${2:-'{"session_id":"sess-autoarm","stop_hook_active":false}'} rc=0
  printf '%s\n' "$payload" \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1 || rc=$?
  printf 'RC=%s\n' "$rc" >&2
  return "$rc"
}

# Arm fixture variants, installed per test as <dir>/bin/fm-watch-arm.sh.
write_arm_fixture() {
  local dir=$1 kind=$2
  # Every fixture records the hook's foreground arms in state/arm-ran. A handling
  # successor (FM_WATCH_PREDECESSOR_ARM_PID set) is recorded apart in
  # state/successor-ran so attempt counts stay about the foreground; it confirms
  # a started watcher and exits, parks while state/successor-park exists, or
  # fails while state/successor-fail exists.
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  printf 'arm=%s predecessor=%s\n' "$$" "$FM_WATCH_PREDECESSOR_ARM_PID" >> "$FM_HOME/state/successor-ran"
  if [ -e "$FM_HOME/state/successor-fail" ]; then
    printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
    exit 1
  fi
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  while [ -e "$FM_HOME/state/successor-park" ]; do sleep 0.05; done
  exit 0
fi
echo "$$" >> "$FM_HOME/state/arm-ran"
SH
  case "$kind" in
    actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    failed)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    clean)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
exit 0
SH
      ;;
    benign-live)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    actionable-many)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'stale: fixture-%s actionable\n' "$i"; done
exit 0
SH
      ;;
    reset-boundary)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
: > "$FM_HOME/state/arm-waiting"
while [ ! -e "$FM_HOME/state/arm-release" ]; do sleep 0.02; done
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    slow-actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
sleep 2
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: slow fixture\n'
exit 0
SH
      ;;
    blocking-actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
sleep 6
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    supersede-then-fail)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'epoch=999 owner_pid=1 outcome=arming updated_at=%s\nfixture-superseder-identity\n' "$(date +%s)" \
  > "$FM_HOME/state/.claude-autoarm-epoch"
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    meta-vanishes)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
rm -f "$FM_HOME/state/task.meta"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: fixture\n'
exit 0
SH
      ;;
    afk-appears)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
: > "$FM_HOME/state/.afk"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    records-grace)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf '%s\n' "${FM_GUARD_GRACE:-unset}" > "$FM_HOME/state/arm-received-grace"
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
exit 0
SH
      ;;
    attached-delivered)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
printf 'signal: task.status done: fixture peer cycle ended\n'
exit 0
SH
      ;;
    gated-actionable)
      # Cycle whose watcher closes only when the test releases it, so a second
      # session can fire its Stop while the cycle is still under way.
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
while [ ! -e "$FM_HOME/state/arm-release" ]; do sleep 0.02; done
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: %s/state/tfmut-116.turn-ended\n' "$FM_HOME"
exit 0
SH
      ;;
    *)
      echo "unknown arm fixture: $kind" >&2
      return 2
      ;;
  esac
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

epoch_outcome() {
  sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$1/state/.claude-autoarm-epoch" 2>/dev/null || true
}

# Run the hook in the background under the fake harness, output captured to a
# file. Sets RUN_AUTOARM_BG_PID (a direct child of the calling shell, so the
# caller can `wait` on it for the hook's exit status).
RUN_AUTOARM_BG_PID=
run_autoarm_bg() {
  local dir=$1 out=$2 session_id=${3:-}
  printf '%s\n' '{"session_id":"sess-autoarm","stop_hook_active":false}' \
    | FM_HOME="$dir" python3 -c '
import os, signal, sys
# Noninteractive bash backgrounds inherit ignored SIGINT. Restore the host
# signal disposition before exec so the fixture can exercise the INT trap too.
signal.signal(signal.SIGINT, signal.SIG_DFL)
os.execv(sys.argv[1], sys.argv[1:])
' "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        if [ -n "$1" ]; then
          export CLAUDE_CODE_SESSION_ID=$1 CLAUDE_PID=$$
          printf "%s\n" "$1" > "$FM_HOME/state/.lock-session"
        fi
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' _ "$session_id" > "$out" 2>&1 &
  RUN_AUTOARM_BG_PID=$!
}

watcher_identity() {
  local dir=$1 pid=$2
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid"
}

record_watcher_lock() {
  local dir=$1 pid=$2 identity=$3 root bin_dir
  root=$dir
  bin_dir=$(cd "$dir/bin" && pwd)
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$root" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$bin_dir/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
}

# --- registration contract ----------------------------------------------------

# --- scope and gates ----------------------------------------------------------

test_inert_in_child_worktree() {
  local base dir out status
  base="$TMP_ROOT/crew-base"
  dir="$TMP_ROOT/crew-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must stay inert in a child task worktree"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed inside a child worktree"
  [ ! -e "$dir/state/.claude-autoarm-epoch" ] || fail "hook wrote an epoch inside a child worktree"
  pass "auto-arm: inert in a linked child worktree even when in-flight"
}

test_inert_without_session_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/no-lock")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # No state/.lock: run the hook directly (no fake harness, no lock file).
  out=$(printf '%s\n' '{"session_id":"s"}' | FM_HOME="$dir" bash "$dir/bin/fm-claude-stop-autoarm.sh" 2>&1); status=$?
  expect_code 0 "$status" "hook must stay inert when no session holds the home lock"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed without a session lock"
  pass "auto-arm: inert with no session lock"
}

test_reclaims_stale_session_lock_before_arming() {
  local dir out status expected_owner actual_owner
  dir=$(make_primary_dir "$TMP_ROOT/stale-lock")
  : > "$dir/state/task.meta"
  printf '9999999\n' > "$dir/state/.lock"
  write_arm_fixture "$dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/expected-owner"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1); status=$?
  expect_code 2 "$status" "a dead recorded session owner must be reclaimed before the actionable rewake"
  expected_owner=$(cat "$dir/state/expected-owner")
  actual_owner=$(cat "$dir/state/.lock")
  [ "$actual_owner" = "$expected_owner" ] || fail "stale session lock was not claimed by the current harness: expected $expected_owner, got $actual_owner"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm after reclaiming the stale session lock"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "stale-lock recovery must record outcome=rewake"
  pass "auto-arm: a demonstrably dead recorded session owner is reclaimed through fm-lock.sh before arming"
}

test_inert_when_lock_held_by_other_harness() {
  local dir other out status owner_after
  dir=$(make_primary_dir "$TMP_ROOT/other-lock")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # The trailing no-op keeps the fake harness process alive instead of allowing
  # bash to exec the final sleep into a non-harness process.
  "$FAKE_CLAUDE" -c 'sleep 60; :' &
  other=$!
  printf '%s\n' "$other" > "$dir/state/.lock"
  out=$(printf '%s\n' '{"session_id":"s"}' | FM_HOME="$dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  owner_after=$(cat "$dir/state/.lock")
  kill "$other" 2>/dev/null || true
  wait "$other" 2>/dev/null || true
  expect_code 0 "$status" "hook must stay inert when another live harness holds the session lock"
  [ "$owner_after" = "$other" ] || fail "hook replaced another live harness owner: expected $other, got $owner_after"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed while another session owned the lock"
  [ ! -e "$dir/state/.claude-autoarm-epoch" ] || fail "hook wrote an epoch while another session owned the lock"
  pass "auto-arm: inert without arm, rewake, or lock replacement when another live harness owns the home"
}

test_inert_when_afk() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/afk")
  : > "$dir/state/task.meta"
  : > "$dir/state/.afk"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must never arm or rewake while away mode owns triage"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed while state/.afk existed"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "AFK without positive recovery reset the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "AFK without positive recovery reset the attended alarm"
  pass "auto-arm: inert while AFK owns supervision"
}

test_stale_lock_recovery_preserves_afk_and_need_gates() {
  local afk_dir idle_dir out status
  afk_dir=$(make_primary_dir "$TMP_ROOT/stale-afk")
  : > "$afk_dir/state/task.meta"
  : > "$afk_dir/state/.afk"
  printf '9999999\n' > "$afk_dir/state/.lock"
  write_arm_fixture "$afk_dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale-afk"}' | FM_HOME="$afk_dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  expect_code 0 "$status" "a stale owner must not widen the AFK gate"
  [ "$(cat "$afk_dir/state/.lock")" = 9999999 ] || fail "AFK stale lock was reclaimed despite away ownership"
  [ ! -e "$afk_dir/state/arm-ran" ] || fail "stale AFK home armed"

  idle_dir=$(make_primary_dir "$TMP_ROOT/stale-idle")
  printf '9999999\n' > "$idle_dir/state/.lock"
  write_arm_fixture "$idle_dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale-idle"}' | FM_HOME="$idle_dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  expect_code 0 "$status" "a stale owner must not widen the supervision-need gate"
  [ "$(cat "$idle_dir/state/.lock")" = 9999999 ] || fail "idle stale lock was reclaimed without supervision need"
  [ ! -e "$idle_dir/state/arm-ran" ] || fail "stale idle home armed"
  pass "auto-arm: stale-owner recovery leaves the AFK and supervision-need gates unchanged"
}

test_resolves_outermost_claude_pid_in_nested_bgspare_chain() {
  local dir out status inner_pid lock_pid
  dir=$(make_primary_dir "$TMP_ROOT/nested-chain")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # A genuine multi-level contiguous claude-named ancestry: the hook fires
  # inside an inner fake-claude process (its recorded pid is distinct from its
  # own parent, a second, outer fake-claude process holding the session lock -
  # the bg-spare shape). Only the outer pid may own the lock; a
  # first-match-wins walk would resolve to the inner pid instead and leave the
  # hook inert. The inner process records its own pid before running the hook
  # so bash cannot tail-exec-collapse it into the outer pid, which would
  # collapse the two-hop chain this test depends on down to one hop.
  out=$(printf '%s\n' '{"session_id":"nested"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FAKE_CLAUDE" -c "
          printf \"%s\n\" \"\$\$\" > \"\$FM_HOME/state/inner-pid\"
          \"\$FM_HOME/bin/fm-claude-stop-autoarm.sh\"
        "
      ' 2>&1); status=$?
  inner_pid=$(cat "$dir/state/inner-pid" 2>/dev/null || true)
  lock_pid=$(cat "$dir/state/.lock" 2>/dev/null || true)
  [ -n "$inner_pid" ] && [ "$inner_pid" != "$lock_pid" ] \
    || fail "test setup did not produce a genuine two-hop claude chain: inner=$inner_pid lock=$lock_pid"
  expect_code 2 "$status" "a nested contiguous claude ancestry must resolve to the outer lock-owning pid and arm"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not resolve past the inner claude-named process to the outer lock owner"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "nested-chain arm must record outcome=rewake"
  pass "auto-arm: resolves the outermost pid of a nested contiguous claude ancestry (bg-spare chain)"
}

test_inert_when_fleet_idle() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/idle")
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must exit 0 in an idle home with no X-mode poll"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed an idle home"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "idle state without positive recovery reset the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "idle state without positive recovery reset the attended alarm"
  pass "auto-arm: inert with nothing in flight and no X-mode need"
}

# --- the armed cycle ----------------------------------------------------------

test_actionable_close_rewakes_with_reason() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/actionable")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an actionable arm close must exit 2 so Claude rewakes"
  assert_contains "$out" "firstmate watcher wake" "rewake must carry the wake banner"
  assert_contains "$out" "stale: fixture-win actionable" "rewake must carry the arm's reason line"
  assert_contains "$out" "bin/fm-wake-drain.sh" "rewake must direct the drain-first protocol"
  assert_contains "$out" "do NOT run bin/fm-watch-arm.sh" "rewake must forbid a duplicate model re-arm"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" session_pid)" = "$(cat "$dir/state/.lock")" ] \
    || fail "rewake epoch must bind the lock-owning Claude session"
  [ "$(epoch_field "$dir" recovery_generation)" = fixture-generation ] \
    || fail "rewake epoch must bind the watcher recovery generation"
  [ ! -e "$dir/state/.claude-autoarm.lock" ] || fail "owner lock must be released after the cycle"
  [ -e "$dir/state/arm-ran" ] || fail "hook never foregrounded the arm wrapper"
  pass "auto-arm: actionable close translates to exactly one exit-2 rewake with reason"
}

# pi-code (Pi's Claude-hook compatibility extension) delivers a Claude-shaped
# Stop payload but awaits the hook with no asyncRewake support, so the hook
# must stand down or it wedges Pi's turn for the declared timeout (issue
# #3343). The discriminator is the payload's transcript_path: pi-code stamps
# Pi's own session file under .pi/, which a Claude transcript path never
# contains, so the stand-down must not overmatch a genuine Claude payload or a
# payload with no transcript_path at all.
test_stands_down_only_on_pi_code_transcript_path() {
  local dir out status

  dir=$(make_primary_dir "$TMP_ROOT/picode-pi")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" '{"session_id":"sess-pi","stop_hook_active":false,"transcript_path":"/home/u/.pi/agent/sessions/s.jsonl"}' 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must stand down silently on a pi-code-delivered transcript_path"
  [ -z "$out" ] || fail "pi-code stand-down printed output: $out"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed on a pi-code-delivered payload"

  dir=$(make_primary_dir "$TMP_ROOT/picode-claude")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" '{"session_id":"sess-claude","stop_hook_active":false,"transcript_path":"/home/u/.claude/projects/-home-u--pi-proj/s.jsonl"}' 2>/dev/null); status=$?
  expect_code 2 "$status" "a Claude-shaped transcript_path must still arm and rewake"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm with a Claude-shaped transcript_path present"

  dir=$(make_primary_dir "$TMP_ROOT/picode-none")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a payload without transcript_path must still arm"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm without a transcript_path"

  pass "auto-arm: stands down only on a pi-code-delivered transcript_path (/.pi/)"
}

test_actionable_close_with_live_successor_rewakes_once() {
  local dir out out2 status status2 pid identity
  dir=$(make_primary_dir "$TMP_ROOT/actionable-live-successor")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live successor for actionable close"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"

  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  write_arm_fixture "$dir" benign-live
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?

  expect_code 2 "$status" "an actionable close must rewake when a live successor already exists"
  expect_code 0 "$status2" "a repeated non-actionable close with the live successor must stay quiet"
  [ "$(printf '%s\n' "$out" | grep -c '^firstmate watcher wake')" -eq 1 ] \
    || fail "actionable close with a live successor did not emit exactly one wake banner: $out"
  [ "$(printf '%s\n' "$out" | grep -c '^stale: fixture-win actionable')" -eq 1 ] \
    || fail "actionable close with a live successor did not surface its reason exactly once: $out"
  [ -z "$out2" ] || fail "repeated hook duplicated the delivered actionable result: $out2"
  kill -0 "$pid" 2>/dev/null || fail "actionable delivery stopped or replaced the live successor"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "the later benign close must record outcome=clean"

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "auto-arm: actionable close survives a healthy successor without duplicate delivery"
}

# A StopFailure firing is the API-error turn end that skips the whole Stop
# phase, and it must drive the same claim/arm/rewake cycle a Stop does. No
# Stop phase charges the guard's block budget during an error storm, so every
# StopFailure-driven exit-2 continuation is paced instead: one inside the
# previous one's cooldown waits out the remainder and then still delivers,
# because dropping it would leave no further hook firing. An ordinary Stop is
# never paced, and an expired cooldown delivers at once.
test_stopfailure_close_rewakes_paced_per_cooldown() {
  local dir out status fail_payload marker t0 elapsed
  fail_payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"connection_failed","transcript_path":"/tmp/sess.jsonl"}'

  dir=$(make_primary_dir "$TMP_ROOT/stopfailure")
  marker="$dir/state/.claude-autoarm-stopfailure-rewake"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  expect_code 2 "$status" "a StopFailure firing with an actionable close must rewake like Stop"
  assert_contains "$out" "stale: fixture-win actionable" "StopFailure rewake must carry the arm's reason line"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "StopFailure epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ -e "$dir/state/arm-ran" ] || fail "the StopFailure hook never ran the arm"
  [ -e "$marker" ] || fail "the committed StopFailure rewake never recorded its cooldown marker"

  fm_touch_epoch $(( $(date +%s) - 1 )) "$marker"
  t0=$(date +%s)
  # Decimal configuration accepts leading zeros: 08 must wait eight seconds,
  # not abort as an invalid octal once the previous commit's marker exists.
  out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=08 run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  elapsed=$(( $(date +%s) - t0 ))
  expect_code 2 "$status" "a StopFailure inside the cooldown must still deliver its rewake once the cooldown elapses"
  assert_contains "$out" "stale: fixture-win actionable" "the paced StopFailure rewake must carry the arm's reason line"
  [ "$elapsed" -ge 5 ] || fail "a StopFailure inside an 08s decimal cooldown set 1s ago must wait it out before delivering, took ${elapsed}s"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the paced StopFailure must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ "$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker")" -ge $(( t0 + 5 )) ] || fail "the paced StopFailure rewake must restart the cooldown at its commit"

  : > "$marker"
  t0=$(date +%s)
  out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=60 run_autoarm "$dir" 2>/dev/null); status=$?
  elapsed=$(( $(date +%s) - t0 ))
  expect_code 2 "$status" "an ordinary Stop inside the cooldown window must still rewake"
  [ "$elapsed" -lt 60 ] || fail "an ordinary Stop must never wait out the StopFailure cooldown, took ${elapsed}s"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the ordinary Stop must record outcome=rewake, got: $(epoch_outcome "$dir")"

  fm_touch_epoch $(( $(date +%s) - 400 )) "$marker"
  out=$(run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  expect_code 2 "$status" "a StopFailure after the cooldown must rewake the still-pending wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the post-cooldown StopFailure must record outcome=rewake, got: $(epoch_outcome "$dir")"

  pass "auto-arm: StopFailure rewakes are paced to one per cooldown and never dropped"
}

# config/claude-turn-failure-stop absent: every StopFailure keeps its
# continuation, an account error included, and the hook records nothing new.
test_turn_failure_stop_off_keeps_every_continuation() {
  local dir rc error i
  dir=$(make_primary_dir "$TMP_ROOT/turn-failure-off")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  for error in server_error authentication_failed; do
    for i in 1 2 3 4; do
      FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" \
        "{\"session_id\":\"sess-autoarm\",\"hook_event_name\":\"StopFailure\",\"error\":\"$error\"}" >/dev/null 2>&1; rc=$?
      expect_code 2 "$rc" "without the flag, $error firing $i must keep its continuation"
    done
  done
  [ ! -e "$dir/state/supervisor-health.status" ] || fail "without the flag, no turn-failure blocker may be written"
  [ ! -e "$dir/state/.claude-turn-failure-count" ] || fail "without the flag, no failure count may be kept"
  pass "auto-arm: without config/claude-turn-failure-stop every StopFailure keeps its continuation"
}

# With the flag, a transient error keeps its continuation until three in a row
# fail; a successful turn resolves the blocker and resets the count, so the
# next transient error gets its continuation again.
test_turn_failure_stop_transient_errors_stop_after_three() {
  local dir rc payload i
  dir=$(make_primary_dir "$TMP_ROOT/turn-failure-transient")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"server_error"}'
  for i in 1 2; do
    FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
    expect_code 2 "$rc" "transient error $i must keep its continuation"
  done
  [ ! -e "$dir/state/supervisor-health.status" ] || fail "two transient errors must not report a blocker"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "the third consecutive failure must stop continuations"
  assert_grep 'blocked [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "three failures in a row must report a keyed blocker"
  assert_grep 'transient_or_unknown' "$dir/state/supervisor-health.status" "the blocker must name the error class"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "a fourth failure must stay stopped"
  [ "$(grep -c 'blocked' "$dir/state/supervisor-health.status")" -eq 1 ] || fail "a repeated failure must not repeat the blocker"

  run_autoarm "$dir" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a successful turn must keep its ordinary rewake"
  assert_grep 'resolved [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "a successful turn must resolve the blocker"
  [ ! -e "$dir/state/.claude-turn-failure-count" ] || fail "a successful turn must reset the count"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a transient error after recovery must keep its continuation"
  pass "auto-arm: with the flag, transient errors keep continuations until three in a row, and a good turn resets"
}

# With the flag, an account error stops at once and reaches a secondmate's
# parent once; a successful turn tells the parent it recovered.
test_turn_failure_stop_account_error_reports_once() {
  local dir rc payload
  dir=$(make_secondmate_dir "$TMP_ROOT/turn-failure-auth")
  : > "$dir/config/claude-turn-failure-stop"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=parent\n' > "$dir/.fm-secondmate-parent"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed"}'
  run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "an authentication failure must not schedule another turn"
  assert_grep 'Claude cannot complete turns (authentication_failed)' "$dir/state/parent-replies.status" "the parent must learn why its mate cannot answer"
  assert_grep 'blocked [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "the home's own record must show the failure"
  run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "a repeated authentication failure must stay stopped"
  [ "$(wc -l < "$dir/state/parent-replies.status")" -eq 1 ] || fail "the same failure must reach the parent only once"
  run_autoarm "$dir" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a successful turn must keep its ordinary rewake"
  assert_grep 'resolved [key=claude-turn-failure]' "$dir/state/parent-replies.status" "a successful turn must tell the parent it recovered"
  pass "auto-arm: with the flag, an account error stops at once and reaches the parent once"
}

# With the flag, a secondmate whose parent binding goes missing after its stop was
# reported cannot deliver the resolution: one transient error must still keep its
# continuation, and the next Stop with a working binding delivers it and clears the count.
test_turn_failure_stop_undelivered_resolution_keeps_transient_continuation() {
  local dir rc
  dir=$(make_secondmate_dir "$TMP_ROOT/turn-failure-undelivered")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=parent\n' > "$dir/.fm-secondmate-parent"
  run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed"}' >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "an authentication failure must not schedule another turn"
  rm -f "$dir/.fm-secondmate-parent"
  run_autoarm "$dir" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a successful turn must keep its ordinary rewake"
  assert_grep 'resolved [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "the home's own record must show the recovery"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"server_error"}' >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "one transient error after an undelivered resolution must keep its continuation"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=parent\n' > "$dir/.fm-secondmate-parent"
  run_autoarm "$dir" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a successful turn must keep its ordinary rewake"
  assert_grep 'resolved [key=claude-turn-failure]' "$dir/state/parent-replies.status" "the retried resolution must reach the parent"
  [ ! -e "$dir/state/.claude-turn-failure-count" ] || fail "a delivered resolution must clear the count"
  pass "auto-arm: with the flag, an undelivered resolution is retried and never holds a transient error to a stop"
}

# With the flag, a secondmate whose stop cannot reach its parent, through a
# missing parent binding or an unwritable parent channel, must keep its
# continuation so the next failure that trips the breaker retries the report; once the report lands the
# stop holds, and a good turn still resolves the blocker recorded meanwhile.
test_turn_failure_stop_unreported_parent_keeps_continuation() {
  local dir rc payload
  payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed"}'
  dir=$(make_secondmate_dir "$TMP_ROOT/turn-failure-unreported-parent")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "an account error the parent cannot hear of must keep its continuation"
  assert_grep 'blocked [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "the home's own record must still show the failure"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=parent\n' > "$dir/.fm-secondmate-parent"
  mkdir "$dir/state/parent-replies.status"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "an account error whose parent channel cannot be written must keep its continuation"
  rmdir "$dir/state/parent-replies.status"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "once the parent channel works, the retried report must land and the stop hold"
  assert_grep 'Claude cannot complete turns (authentication_failed)' "$dir/state/parent-replies.status" "the retried report must reach the parent"
  rm -f "$dir/.fm-secondmate-parent"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"server_error"}' >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "a transient error after the parent heard the stop must still stop"
  [ "$(grep -c 'blocked \[key=claude-turn-failure\]' "$dir/state/parent-replies.status")" = 1 ] || fail "a later failure must not report the stop again"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=parent\n' > "$dir/.fm-secondmate-parent"
  run_autoarm "$dir" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a successful turn must keep its ordinary rewake"
  assert_grep 'resolved [key=claude-turn-failure]' "$dir/state/parent-replies.status" "a successful turn must tell the parent it recovered"

  dir=$(make_secondmate_dir "$TMP_ROOT/turn-failure-unreported-parent-recovers")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" "$payload" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "an account error the parent cannot hear of must keep its continuation"
  run_autoarm "$dir" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a successful turn must keep its ordinary rewake"
  assert_grep 'resolved [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "a good turn must resolve a blocker whose parent report never landed"
  pass "auto-arm: with the flag, a stop the parent cannot hear of keeps the continuation and retries the report"
}

# With the flag, a count that cannot be saved must not publish a blocker that
# no later Stop could find and resolve: the failure keeps its continuation.
test_turn_failure_stop_unsaved_count_keeps_continuation() {
  local dir rc
  dir=$(make_primary_dir "$TMP_ROOT/turn-failure-unsaved")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  mkdir "$dir/state/.claude-turn-failure-count.tmp"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed"}' >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "an account error whose count cannot be saved must keep its continuation"
  [ ! -e "$dir/state/supervisor-health.status" ] || fail "an unsaved count must not publish a blocker"
  pass "auto-arm: with the flag, an unsaved failure count publishes no blocker and keeps the continuation"
}

# With the flag, a stop whose blocker cannot be recorded would leave the
# session silent with nothing on record, so the failure keeps its continuation.
test_turn_failure_stop_unrecorded_blocker_keeps_continuation() {
  local dir rc i
  dir=$(make_primary_dir "$TMP_ROOT/turn-failure-unrecorded")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  mkdir "$dir/state/supervisor-health.status"
  for i in 1 2; do
    FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed"}' >/dev/null 2>&1; rc=$?
    expect_code 2 "$rc" "account error $i whose blocker cannot be recorded must keep its continuation"
  done
  [ ! -e "$dir/state/.claude-turn-failure-count" ] || fail "an unrecorded stop must not leave the count tripped"
  pass "auto-arm: with the flag, a blocker that cannot be recorded keeps the continuation"
}

# Removing the flag after a trip must release the breaker: a leftover count of 3
# may not refuse a transient error's continuation, because the flag is the switch.
test_turn_failure_stop_removed_flag_releases_a_tripped_count() {
  local dir rc
  dir=$(make_primary_dir "$TMP_ROOT/turn-failure-removed-flag")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed"}' >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "an authentication failure must trip the breaker"
  rm -f "$dir/config/claude-turn-failure-stop"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"server_error"}' >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "with the flag removed, a transient error must keep its continuation"
  pass "auto-arm: removing config/claude-turn-failure-stop releases a tripped breaker"
}

# A stop the parent already heard of must not be re-described by a later failure:
# the first cause stays the only blocker in the home and on the parent channel.
test_turn_failure_stop_tripped_stop_is_not_republished() {
  local dir rc
  dir=$(make_secondmate_dir "$TMP_ROOT/turn-failure-tripped-republish")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=parent\n' > "$dir/.fm-secondmate-parent"
  write_arm_fixture "$dir" actionable
  run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed"}' >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "an authentication failure must trip the breaker"
  FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"server_error"}' >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "a transient error after a tripped stop must still stop"
  [ "$(grep -c 'blocked \[key=claude-turn-failure\]' "$dir/state/supervisor-health.status")" = 1 ] || fail "a tripped stop must keep exactly one blocker at home"
  [ "$(grep -c 'blocked \[key=claude-turn-failure\]' "$dir/state/parent-replies.status")" = 1 ] || fail "the parent must hear the stop exactly once"
  pass "auto-arm: a failure after a tripped stop neither re-records nor re-reports the blocker"
}

# A hook killed after it saved the trip but before the parent heard of it must
# not count as a finished stop: the next failure, whatever its error, delivers
# the missing report once, and a good turn still resolves an unfinished stop.
test_turn_failure_stop_interrupted_report_is_retried() {
  local dir rc point next
  for point in before-blocker before-parent-report; do
    for next in failure unreported-failure stop; do
      dir=$(make_secondmate_dir "$TMP_ROOT/turn-failure-interrupted-$point-$next")
      : > "$dir/config/claude-turn-failure-stop"
      : > "$dir/state/task.meta"
      printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=parent\n' > "$dir/.fm-secondmate-parent"
      write_arm_fixture "$dir" actionable
      # The hook loads this library between saving the count and recording the stop.
      mv "$dir/bin/fm-parent-channel-lib.sh" "$dir/bin/real-parent-channel-lib.sh"
      if [ "$point" = before-blocker ]; then
        printf 'kill -9 "$$"\n' > "$dir/bin/fm-parent-channel-lib.sh"
      else
        printf '. "$SCRIPT_DIR/real-parent-channel-lib.sh"\nfm_parent_channel_report() { kill -9 "$$"; }\n' > "$dir/bin/fm-parent-channel-lib.sh"
      fi
      run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed"}' >/dev/null 2>&1; rc=$?
      expect_code 137 "$rc" "$point: the fixture must kill the hook"
      [ ! -e "$dir/state/parent-replies.status" ] || fail "$point: the killed hook must not have reached the parent"
      mv -f "$dir/bin/real-parent-channel-lib.sh" "$dir/bin/fm-parent-channel-lib.sh"
      if [ "$next" = stop ]; then
        run_autoarm "$dir" >/dev/null 2>&1; rc=$?
        expect_code 2 "$rc" "$point: a successful turn must keep its ordinary rewake"
        assert_grep 'resolved [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "$point: a good turn must resolve an unfinished stop"
        [ ! -e "$dir/state/.claude-turn-failure-count" ] || fail "$point: a good turn must clear an unfinished stop"
        continue
      fi
      if [ "$next" = unreported-failure ]; then
        rm -f "$dir/.fm-secondmate-parent"
        FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"server_error"}' >/dev/null 2>&1; rc=$?
        expect_code 2 "$rc" "$point: a retry the parent cannot hear must keep its continuation"
        continue
      fi
      for _ in 1 2; do
        FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"server_error"}' >/dev/null 2>&1; rc=$?
        expect_code 0 "$rc" "$point: a failure after an interrupted stop must stay stopped"
        assert_grep 'Claude cannot complete turns (authentication_failed)' "$dir/state/parent-replies.status" "$point: the retried report must name the error that stopped the mate"
        [ "$(grep -c 'blocked \[key=claude-turn-failure\]' "$dir/state/parent-replies.status")" = 1 ] || fail "$point: the parent must hear the stop exactly once"
        [ "$(grep -c 'blocked \[key=claude-turn-failure\]' "$dir/state/supervisor-health.status")" = 1 ] || fail "$point: the home must record the stop exactly once"
      done
    done
  done
  pass "auto-arm: a stop interrupted before its parent report is finished by the next failure or resolved by a good turn"
}

# A count file saved before unfinished stops were recorded holds a bare 3, or 3
# with an undelivered resolution: both are finished stops and stay stopped.
test_turn_failure_stop_existing_count_values_stay_finished() {
  local dir rc value
  for value in '3' '3 resolving'; do
    dir=$(make_primary_dir "$TMP_ROOT/turn-failure-existing-${value// /-}")
    : > "$dir/config/claude-turn-failure-stop"
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" actionable
    printf '%s\n' "$value" > "$dir/state/.claude-turn-failure-count"
    run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"server_error"}' >/dev/null 2>&1; rc=$?
    expect_code 0 "$rc" "a saved count of '$value' must stay stopped"
    [ ! -e "$dir/state/supervisor-health.status" ] || fail "a saved count of '$value' must not be reported again"
    run_autoarm "$dir" >/dev/null 2>&1; rc=$?
    expect_code 2 "$rc" "a successful turn must keep its ordinary rewake"
    assert_grep 'resolved [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "a good turn must resolve a saved count of '$value'"
  done
  pass "auto-arm: existing count-file values are still read as finished stops"
}

# The first hook of a session that inherits a dead owner's .lock recovers it
# after the gates: a good turn must resolve a saved stop there, and an account
# error must still stop.
test_turn_failure_stop_runs_after_stale_lock_recovery() {
  local dir rc
  dir=$(make_primary_dir "$TMP_ROOT/turn-failure-stale-lock")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  printf '3\n' > "$dir/state/.claude-turn-failure-count"
  printf '9999999\n' > "$dir/state/.lock"
  printf '%s\n' '{"session_id":"stale","hook_event_name":"Stop"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"; exit $?' >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a good turn that recovers a stale lock must keep its ordinary rewake"
  assert_grep 'resolved [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "a good turn that recovers a stale lock must resolve the stop"
  [ ! -e "$dir/state/.claude-turn-failure-count" ] || fail "a good turn that recovers a stale lock must clear the count"

  rm -f "$dir/state/arm-ran"
  printf '9999999\n' > "$dir/state/.lock"
  printf '%s\n' '{"session_id":"stale","hook_event_name":"StopFailure","error":"authentication_failed"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"; exit $?' >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "an account error that recovers a stale lock must not schedule another turn"
  assert_grep 'Claude cannot complete turns (authentication_failed)' "$dir/state/supervisor-health.status" "an account error that recovers a stale lock must be recorded"
  [ ! -e "$dir/state/arm-ran" ] || fail "a stopped session must not arm after recovering a stale lock"
  pass "auto-arm: the turn-failure stop also runs after stale-lock recovery"
}

# A real directory at the lock path that holds a foreign file cannot be
# reclaimed. The hook must give up on it and keep the continuation, not wait
# until Claude kills it.
test_turn_failure_stop_unreclaimable_lock_keeps_continuation() {
  local dir rc hook_pid i=0
  dir=$(make_primary_dir "$TMP_ROOT/turn-failure-stuck-lock")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  mkdir -p "$dir/state/.claude-turn-failure-count.lock/foreign"
  ( FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=0 run_autoarm "$dir" '{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed"}' >/dev/null 2>&1; echo "$?" > "$dir/hook-rc" ) &
  hook_pid=$!
  while [ ! -s "$dir/hook-rc" ] && [ "$i" -lt 600 ]; do
    sleep 0.1; i=$((i + 1))
  done
  if [ ! -s "$dir/hook-rc" ]; then
    # Removing the lock lets the waiting hook finish.
    rm -rf "$dir/state/.claude-turn-failure-count.lock"
    wait "$hook_pid"
    fail "the hook kept waiting on a lock that cannot be reclaimed"
  fi
  wait "$hook_pid"
  rc=$(cat "$dir/hook-rc")
  expect_code 2 "$rc" "a failure whose lock cannot be reclaimed must keep its continuation"
  [ ! -e "$dir/state/supervisor-health.status" ] || fail "a hook without the lock must not record a stop"
  pass "auto-arm: an unreclaimable turn-failure lock keeps the continuation"
}

# With the flag, a Stop hook from an earlier turn may still be waiting on its
# watcher when the next turn fails with an account error. Once the breaker
# stops continuations, that earlier hook must not wake the session either.
test_turn_failure_stop_silences_an_earlier_waiting_hook() {
  local dir a_rc b_rc
  dir=$(make_primary_dir "$TMP_ROOT/turn-failure-earlier-hook")
  : > "$dir/config/claude-turn-failure-stop"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" blocking-actionable
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    fire() { printf "%s\n" "$2" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/$1.out" 2>&1; echo $? > "$FM_HOME/state/$1.rc"; }
    fire a "{\"session_id\":\"s\",\"stop_hook_active\":false}" &
    a_pid=$!
    i=0
    while ! grep -q "outcome=arming" "$FM_HOME/state/.claude-autoarm-epoch" 2>/dev/null || [ ! -e "$FM_HOME/state/arm-ran" ]; do
      [ "$i" -lt 50 ] || { echo "the earlier hook never published its arming claim" > "$FM_HOME/state/scenario-fail"; exit 1; }
      sleep 0.1; i=$((i + 1))
    done
    fire b "{\"session_id\":\"s\",\"hook_event_name\":\"StopFailure\",\"error\":\"authentication_failed\"}"
    kill -0 "$a_pid" 2>/dev/null || { echo "the earlier hook finished before the breaker tripped" > "$FM_HOME/state/scenario-fail"; exit 1; }
    wait "$a_pid"
  '
  [ ! -e "$dir/state/scenario-fail" ] || fail "$(cat "$dir/state/scenario-fail")"
  b_rc=$(cat "$dir/state/b.rc"); a_rc=$(cat "$dir/state/a.rc")
  expect_code 0 "$b_rc" "the account error must stop continuations"
  assert_grep 'blocked [key=claude-turn-failure]' "$dir/state/supervisor-health.status" "the stop must be on record"
  # Claude delivers a hook's stderr only on exit 2, so exit 0 is what keeps the session asleep.
  expect_code 0 "$a_rc" "the earlier hook must not wake the session after the stop"
  [ "$(epoch_outcome "$dir")" != rewake ] || fail "the earlier hook committed a rewake after the stop"
  pass "auto-arm: with the flag, a stop also silences a Stop hook still waiting from an earlier turn"
}

# A persistent API error with a broken watcher start reaches the failure
# continuations instead of an actionable rewake. They are StopFailure-driven
# exit-2 continuations too, so the same pace must bound the notice and every
# suppressed retry after it, or error -> failure rewake -> error runs at full
# speed with no Stop phase to charge the guard's budget.
test_stopfailure_failure_continuations_are_paced() {
  local dir out status fail_payload marker t0 elapsed
  fail_payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed","transcript_path":"/tmp/sess.jsonl"}'

  dir=$(make_primary_dir "$TMP_ROOT/stopfailure-failed")
  marker="$dir/state/.claude-autoarm-stopfailure-rewake"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  expect_code 2 "$status" "a StopFailure with a broken watcher start must deliver the failure notice"
  assert_contains "$out" "automatic supervision mechanism is broken" "the StopFailure failure notice must describe the broken mechanism"
  [ -e "$marker" ] || fail "the StopFailure failure notice must start the continuation cooldown"

  fm_touch_epoch $(( $(date +%s) - 1 )) "$marker"
  t0=$(date +%s)
  out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=6 run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  elapsed=$(( $(date +%s) - t0 ))
  expect_code 2 "$status" "a suppressed StopFailure failure retry must still keep the retry alive"
  assert_contains "$out" "suppressed continuation" "the paced failure retry must carry its one-line reason: $out"
  [ "$elapsed" -ge 3 ] || fail "a StopFailure failure retry inside a 6s cooldown set 1s ago must wait it out, took ${elapsed}s"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "the paced failure retry must record failed-suppressed, got: $(epoch_outcome "$dir")"
  [ "$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker")" -ge $(( t0 + 3 )) ] || fail "the paced failure retry must restart the cooldown at its commit"

  pass "auto-arm: StopFailure failure continuations are paced by the same cooldown"
}

# A StopFailure continuation that waits out the cooldown must re-honor the
# gates it passed before the arm: AFK hands supervision to the away daemon and
# a vanished need leaves nothing to supervise, so either one appearing during
# the wait ends the firing silently instead of waking the primary late.
test_stopfailure_paced_rewake_honors_afk_and_need_after_wait() {
  local dir case_name status fail_payload rcfile hook_pid
  fail_payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"connection_failed","transcript_path":"/tmp/sess.jsonl"}'
  for case_name in afk need; do
    dir=$(make_primary_dir "$TMP_ROOT/stopfailure-wait-$case_name")
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" actionable
    : > "$dir/state/.claude-autoarm-stopfailure-rewake"
    rcfile="$dir/hook-rc"
    ( FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=5 run_autoarm "$dir" "$fail_payload" >/dev/null 2>&1; echo "$?" > "$rcfile" ) &
    hook_pid=$!
    for _ in $(seq 1 100); do
      [ -e "$dir/state/successor-ran" ] && break
      sleep 0.05
    done
    [ -e "$dir/state/successor-ran" ] || fail "$case_name: the paced StopFailure never reached its handling successor"
    sleep 0.5
    [ ! -e "$rcfile" ] || fail "$case_name: the StopFailure inside the cooldown finished before waiting it out"
    if [ "$case_name" = afk ]; then
      : > "$dir/state/.afk"
    else
      rm -f "$dir/state/task.meta"
    fi
    wait "$hook_pid"
    status=$(cat "$rcfile")
    expect_code 0 "$status" "$case_name appearing during the StopFailure cooldown wait must end the firing silently"
    if [ "$case_name" = afk ]; then
      [ "$(epoch_outcome "$dir")" = afk ] || fail "AFK during the wait must record outcome=afk, got: $(epoch_outcome "$dir")"
    else
      [ "$(epoch_outcome "$dir")" = clean ] || fail "a vanished need during the wait must record outcome=clean, got: $(epoch_outcome "$dir")"
    fi
  done
  pass "auto-arm: a paced StopFailure rewake stands down when AFK or a lost need appears during its wait"
}

# An arm that attached to a peer cycle returns when that cycle ends with the wake
# the peer delivered. Pi, omp, and OpenCode start the next arm before notifying
# the model; the hook must do the same, naming the closed arm as the successor's
# predecessor, and the successor must outlive the hook's exit-2 rewake.
test_attached_cycle_end_starts_handling_successor() {
  local dir out status foreground predecessor successor i
  dir=$(make_primary_dir "$TMP_ROOT/attached-successor")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" attached-delivered
  : > "$dir/state/successor-park"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an attached cycle's delivered wake must still rewake"
  assert_contains "$out" "signal: task.status done: fixture peer cycle ended" "rewake must carry the delivered reason"
  [ -s "$dir/state/successor-ran" ] \
    || fail "the hook returned from the ended attached cycle without starting a handling successor"
  [ "$(wc -l < "$dir/state/successor-ran" | tr -d ' ')" -eq 1 ] \
    || fail "exactly one handling successor must start per actionable close: $(cat "$dir/state/successor-ran")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 1 ] || fail "the foreground arm must run once"
  foreground=$(cat "$dir/state/arm-ran")
  predecessor=$(sed -n 's/^arm=[0-9]* predecessor=\([0-9]*\)$/\1/p' "$dir/state/successor-ran")
  [ "$predecessor" = "$foreground" ] \
    || fail "the successor must name the closed foreground arm $foreground as its predecessor, got: $(cat "$dir/state/successor-ran")"
  successor=$(sed -n 's/^arm=\([0-9]*\) .*$/\1/p' "$dir/state/successor-ran")
  kill -0 "$successor" 2>/dev/null || fail "the handling successor did not outlive the hook's rewake"
  rm -f "$dir/state/successor-park"
  i=0
  while kill -0 "$successor" 2>/dev/null && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ "$(printf '%s\n' "$out" | grep -c '^firstmate watcher wake')" -eq 1 ] \
    || fail "the successor start must not change the single wake banner: $out"
  assert_not_contains "$out" "did not confirm" "a confirmed successor adds nothing to the rewake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  pass "auto-arm: an attached cycle's end starts a handling successor named after the closed arm before the rewake"
}

test_unconfirmed_handling_successor_still_rewakes() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/successor-unconfirmed")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" attached-delivered
  : > "$dir/state/successor-fail"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a failed handling successor must never withhold the delivered wake"
  assert_contains "$out" "signal: task.status done: fixture peer cycle ended" "rewake must still carry the delivered reason"
  assert_contains "$out" "did not confirm a live watcher" "the rewake must say this turn runs uncovered"
  assert_contains "$out" "watcher: FAILED - no live watcher with a fresh beacon" "the rewake must carry the successor's own failure line"
  [ "$(wc -l < "$dir/state/successor-ran" | tr -d ' ')" -eq 1 ] || fail "the failed successor must not be retried inside the rewake path"
  pass "auto-arm: an unconfirmed handling successor is reported in the rewake instead of blocking it"
}

test_failed_close_rewakes_with_failure_banner() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/failed")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a typed watcher failure must rewake as an alarm"
  assert_contains "$out" "automatic supervision mechanism is broken" "failure rewake must describe the automatic mechanism failure"
  assert_contains "$out" "watcher: FAILED" "failure rewake must carry the arm's typed failure"
  assert_not_contains "$out" "bin/fm-watch-arm.sh" "failure rewake must not create a manual arm loop"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "epoch must record outcome=failed, got: $(epoch_outcome "$dir")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "failure must exhaust exactly two bounded arm attempts"
  pass "auto-arm: bounded failure verification emits one automatic-mechanism alarm"
}

test_failed_cycles_notify_once_and_keep_retrying() {
  local dir out1 out2 status1 status2
  dir=$(make_primary_dir "$TMP_ROOT/failed-dedup")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out1=$(run_autoarm "$dir" 2>/dev/null); status1=$?
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  expect_code 2 "$status1" "the first exhausted failure must notify"
  expect_code 2 "$status2" "a consecutive exhausted failure must force another Stop-owned retry"
  [ -n "$out1" ] || fail "the first exhausted failure did not notify"
  assert_contains "$out2" "suppressed continuation" "a suppressed continuation did not carry its one-line reason: $out2"
  assert_not_contains "$out2" "automatic supervision mechanism is broken" "consecutive exhausted failure repeated the operator notice: $out2"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 4 ] || fail "each cycle must retain bounded automatic retries"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "failure episode marker was not recorded"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "second failure must record failed-suppressed"
  pass "auto-arm: consecutive failures keep Stop-owned retry without repeating notice"
}

test_failure_notice_marker_write_refuses_delivery_and_retries() {
  local dir marker out1 out2 out3 status1 status2 status3 gen1 delivered
  dir=$(make_primary_dir "$TMP_ROOT/failed-marker-refusal")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  marker="$dir/state/.claude-autoarm-failure-notified"
  ln -s "$dir/state/missing/notice" "$marker"

  out1=$(run_autoarm "$dir" 2>/dev/null); status1=$?
  expect_code 0 "$status1" "an unrecordable failure notice must refuse delivery"
  [ -L "$marker" ] || fail "the failed marker write unexpectedly replaced its dangling symlink"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "the refused generation must leave its terminal ledger outcome"
  gen1=$(epoch_field "$dir" epoch)

  rm -f "$marker"
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  out3=$(run_autoarm "$dir" 2>/dev/null); status3=$?
  expect_code 2 "$status2" "a successor must retry and deliver after the marker path is restored"
  expect_code 2 "$status3" "a later failure must retain the Stop-owned retry"
  [ "$(epoch_field "$dir" epoch)" -gt "$gen1" ] || fail "the successor did not supersede the refused terminal entry"
  assert_present "$marker" "the successful successor did not record the failure notice"
  assert_contains "$out2" "automatic supervision mechanism is broken" "the successful successor did not deliver the failure notice"
  assert_contains "$out3" "suppressed continuation" "a suppressed continuation did not carry its one-line reason: $out3"
  assert_not_contains "$out3" "automatic supervision mechanism is broken" "the firing after the successful marker commit repeated the notice: $out3"
  delivered=$(printf '%s\n%s\n' "$out2" "$out3" | grep -c 'automatic supervision mechanism is broken' || true)
  [ "$delivered" -eq 1 ] || fail "the restored episode delivered $delivered failure notices instead of one"
  pass "auto-arm: marker-write refusal defers delivery until one successor commits the notice"
}

test_unverified_clean_close_exhausts_retries() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/clean")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" clean
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a non-actionable close without a healthy watcher must fail closed"
  assert_contains "$out" "automatic supervision mechanism is broken" "unverified close must report automatic failure"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "unverified close must exhaust exactly two bounded attempts"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "epoch must record outcome=failed, got: $(epoch_outcome "$dir")"
  pass "auto-arm: unverified clean close exhausts retries and fails closed"
}

test_post_alarm_actionable_close_is_suppressed() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/post-alarm-actionable")
  : > "$dir/state/task.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an actionable result after attended fail-open must not continue"
  assert_contains "$out" "suppressed continuation" "a suppressed post-alarm result did not carry its one-line reason: $out"
  assert_not_contains "$out" "automatic supervision mechanism is broken" "post-alarm result repeated the operator notice: $out"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "post-alarm actionable result cleared the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "post-alarm actionable result cleared the attended alarm"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "post-alarm actionable result must record failed-suppressed"
  pass "auto-arm: post-alarm actionable outcomes cannot continue or reset failure state"
}

test_benign_cycle_end_with_live_watcher_is_silent() {
  local dir out out2 status status2 pid identity
  dir=$(make_primary_dir "$TMP_ROOT/benign-live")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" benign-live
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live watcher holder for benign close"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a failed-looking cycle with a live fresh watcher must be benign"
  expect_code 0 "$status2" "the next Stop-owned cycle must remain benign with the live watcher"
  [ -z "$out" ] || fail "benign live cycle produced an operator notice: $out"
  [ -z "$out2" ] || fail "next benign live cycle produced an operator notice: $out2"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "benign live cycle must record outcome=clean, got: $(epoch_outcome "$dir")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "the next Stop-owned cycle must run its own bounded arm"
  [ ! -e "$dir/state/.turnend-claude-blocks" ] || fail "benign live cycle must clear the prior block budget"
  [ ! -e "$dir/state/.claude-autoarm-failure-notified" ] || fail "benign live cycle must not leave a failure-notice marker"
  [ ! -e "$dir/state/.claude-autoarm-failure-alarmed" ] || fail "benign live cycle must not leave an attended-alarm marker"
  pass "auto-arm: benign cycle end with a live watcher and fresh beacon stays silent across the next cycle"
}

test_positive_recovery_budget_contention_preserves_episode() {
  local dir out status pid identity holder
  dir=$(make_primary_dir "$TMP_ROOT/recovery-budget-contention")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" benign-live
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live watcher holder for recovery contention"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a healthy auto-arm must continue when the episode reset lock is busy"
  assert_contains "$out" "suppressed continuation" "a reset-refused suppressed continuation did not carry its one-line reason: $out"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "recovery contention must not record ordinary clean recovery"
  assert_present "$dir/state/.turnend-claude-blocks" "recovery contention partially cleared the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "recovery contention partially cleared the failure notice"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a later healthy auto-arm must complete the episode reset"
  assert_absent "$dir/state/.turnend-claude-blocks" "successful retry left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "successful retry left the failure notice"
  pass "auto-arm: budget contention preserves the episode and forces a reset retry"
}

test_owner_mutex_contention_preserves_failure_episode_reset() {
  local dir out hook_pid status watcher watcher_id holder i
  dir=$(make_primary_dir "$TMP_ROOT/reset-owner-contention")
  : > "$dir/state/task.meta"
  : > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" reset-boundary
  sleep 60 &
  watcher=$!
  watcher_id=$(watcher_identity "$dir" "$watcher") || fail "could not identify reset-contention watcher"
  record_watcher_lock "$dir" "$watcher" "$watcher_id"
  touch "$dir/state/.last-watcher-beat"
  out="$dir/state/hook.out"
  run_autoarm_bg "$dir" "$out"
  hook_pid=$RUN_AUTOARM_BG_PID
  # Reaching the boundary is hook startup, which slows with host contention:
  # stop on the arm handshake or the hook's own exit, and keep the generous
  # finite bound for a hook that stalls before the boundary.
  i=0
  while [ ! -e "$dir/state/arm-waiting" ]; do
    case "$(ps -p "$hook_pid" -o stat= 2>/dev/null || true)" in
      ''|Z*)
        [ ! -e "$dir/state/arm-waiting" ] || break
        wait "$hook_pid"; status=$?
        fail "healthy owner exited with status $status before the reset boundary: $(cat "$out")"
        ;;
    esac
    [ "$i" -lt 600 ] || fail "healthy owner never reached the reset boundary"
    sleep 0.05
    i=$((i + 1))
  done
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$holder" > "$dir/state/.claude-autoarm.lock/pid"
  : > "$dir/state/arm-release"
  wait "$hook_pid"; status=$?
  expect_code 0 "$status" "owner-mutex contention at reset must close quietly"
  [ ! -s "$out" ] || fail "owner-mutex contention at reset produced output: $(cat "$out")"
  assert_present "$dir/state/.turnend-claude-blocks" "contended reset deleted the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "contended reset deleted the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "contended reset deleted the attended alarm"
  kill "$holder" "$watcher" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  rm -rf "$dir/state/.claude-autoarm.lock"
  pass "auto-arm: owner-mutex contention preserves successor episode state"
}

test_arms_for_x_mode_poll_need_without_inflight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/x-need")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/state/x-watch.check.sh"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an X-mode relay poll need must keep the auto-arm active with zero tasks in flight"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm for the X-mode poll need"
  pass "auto-arm: X-mode poll need arms the cycle even with no tasks in flight"
}

test_arms_for_registered_custom_check_without_inflight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/check-need")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/state/issue-comments.check.sh"
  chmod 700 "$dir/state/issue-comments.check.sh"
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-check-register.sh" issue-comments >/dev/null \
    || fail "fm-check-register.sh could not register the custom check"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a registered custom check must keep the auto-arm active with zero tasks in flight"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm for the registered custom check"
  pass "auto-arm: a registered custom check arms the cycle even with no tasks in flight"
}

test_single_flight_admits_exactly_one_owner() {
  local dir rc1 rc2 count
  dir=$(make_primary_dir "$TMP_ROOT/single-flight")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" slow-actionable
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    printf "%s\n" "{\"session_id\":\"s\"}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>"$FM_HOME/state/err1" &
    p1=$!
    printf "%s\n" "{\"session_id\":\"s\"}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>"$FM_HOME/state/err2" &
    p2=$!
    wait "$p1"; echo $? > "$FM_HOME/state/rc1"
    wait "$p2"; echo $? > "$FM_HOME/state/rc2"
  '
  rc1=$(cat "$dir/state/rc1")
  rc2=$(cat "$dir/state/rc2")
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "concurrent firings must foreground exactly one arm, saw $count"
  { [ "$rc1" = 2 ] && [ "$rc2" = 0 ]; } || { [ "$rc1" = 0 ] && [ "$rc2" = 2 ]; } \
    || fail "exactly one firing must translate the close (rc 2) and the other must no-op (rc 0), got rc1=$rc1 rc2=$rc2"
  pass "auto-arm: concurrent firings admit one owner and one rewake translation"
}

# Claude terminates the complete async hook process tree when the declared hook
# timeout expires. The hook owner must turn that TERM into the same durable,
# rewake-triggering failure handoff as any other exhausted arm failure; leaving
# the generation at `arming` cannot recover without a later manual turn.
test_term_mid_arm_commits_failure_and_rewakes() {
  local dir out hook_pid i status=0
  dir=$(make_primary_dir "$TMP_ROOT/term-mid-arm")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" blocking-actionable
  out="$dir/state/autoarm.out"
  run_autoarm_bg "$dir" "$out"

  hook_pid=
  i=0
  while [ "$i" -lt 100 ]; do
    hook_pid=$(epoch_field "$dir" owner_pid)
    [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] && break
    sleep 0.02
    i=$((i + 1))
  done
  [ -n "$hook_pid" ] || fail "auto-arm did not publish its generation owner before TERM"
  [ -e "$dir/state/arm-ran" ] || fail "auto-arm did not enter the foreground arm before TERM"

  kill -TERM "$hook_pid" 2>/dev/null || fail "could not TERM the foreground auto-arm owner"
  wait "$RUN_AUTOARM_BG_PID" || status=$?

  expect_code 2 "$status" "TERM mid-arm must preserve Claude's rewake-triggering hook exit"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "TERM mid-arm left no durable failure marker"
  [ "$(epoch_outcome "$dir")" = failed ] \
    || fail "TERM mid-arm left a nonterminal ledger outcome: $(sed -n '1p' "$dir/state/.claude-autoarm-epoch")"
  assert_contains "$(cat "$out")" "firstmate watcher auto-arm INTERRUPTED" \
    "TERM mid-arm omitted the rewake failure banner"
  pass "auto-arm: TERM mid-arm commits a durable failure and exits 2 for rewake"
}

# Session teardown can signal the hook before its harness dies. The replacement
# must retire that notice rather than spend its own first real failure silently.
test_replacement_retires_interrupted_session_episode() {
  local signal dir out hook_pid i status replacement
  for signal in HUP TERM INT; do
    dir=$(make_primary_dir "$TMP_ROOT/replaced-$signal")
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" blocking-actionable
    out="$dir/state/interrupted.out"
    run_autoarm_bg "$dir" "$out" sess-producing
    hook_pid=
    i=0
    while [ "$i" -lt 100 ]; do
      hook_pid=$(epoch_field "$dir" owner_pid)
      [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] && break
      sleep 0.02
      i=$((i + 1))
    done
    [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] || fail "$signal hook did not park"
    kill -"$signal" "$hook_pid" || fail "could not signal $signal hook"
    status=0
    wait "$RUN_AUTOARM_BG_PID" || status=$?
    expect_code 2 "$status" "$signal in a live session must retain timeout recovery"
    assert_contains "$(cat "$out")" 'auto-arm INTERRUPTED' "$signal omitted its current-session notice"
    assert_present "$dir/state/.claude-autoarm-failure-notified" "$signal lost its durable notice"
    assert_contains "$(cat "$dir/state/.claude-autoarm-failure-notified")" 'session_id=sess-producing' \
      "$signal did not bind its notice to the recorded session id"

    write_arm_fixture "$dir" actionable
    replacement=$(printf '%s\n' '{"session_id":"replacement"}' \
      | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
          printf "%s\n" "$$" > "$FM_HOME/state/.lock"
          "$FM_HOME/bin/fm-claude-stop-autoarm.sh"; rc=$?
          . "$FM_HOME/bin/fm-wake-lib.sh"
          fm_autoarm_midturn_healthy "$FM_HOME/state" || exit 11
          exit "$rc"
        ' 2>&1); status=$?
    expect_code 2 "$status" "$signal replacement inherited a phantom mid-turn failure"
    assert_absent "$dir/state/.claude-autoarm-failure-notified" "$signal replacement retained the old notice"
    [ "$(epoch_outcome "$dir")" = rewake ] || fail "$signal replacement retained the old failure"

    # Its first real failure must still notify and retain bounded retries.
    write_arm_fixture "$dir" failed
    replacement=$(run_autoarm "$dir" 2>/dev/null); status=$?
    expect_code 2 "$status" "$signal replacement must report its real failure"
    assert_contains "$replacement" 'automatic supervision mechanism is broken' \
      "$signal replacement inherited the previous session's consumed notice"
    [ "$(epoch_outcome "$dir")" = failed ] || fail "$signal replacement suppressed its first failure"
    [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 4 ] || fail "$signal replacement lost bounded retries"
  done
  pass "auto-arm: HUP, TERM and INT episodes do not consume the replacement session's notice"
}

# An interrupted failure belongs to the session, including when fm-lock moves
# its live anchor to the current model process within that same session.
test_same_session_lock_move_preserves_interrupted_episode() {
  local dir status=0
  dir=$(make_primary_dir "$TMP_ROOT/interrupted-lock-move")
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    export CLAUDE_CODE_SESSION_ID=sess-moving CLAUDE_PID=$$
    . "$FM_HOME/bin/fm-wake-lib.sh"
    . "$FM_HOME/bin/fm-session-lock-lib.sh"
    "$FAKE_CLAUDE" -c "while :; do sleep 1; done" &
    holder=$!
    trap '\''kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null'\'' EXIT
    printf "%s\n" "$holder" > "$FM_HOME/state/.lock"
    printf "%s\n" "$CLAUDE_CODE_SESSION_ID" > "$FM_HOME/state/.lock-session"
    fm_autoarm_claim_next "$FM_HOME/state" || exit 90
    identity=$(fm_session_pid_identity "$holder") || exit 91
    fm_autoarm_write_owned "$FM_HOME/state" "$FM_AUTOARM_MY_GEN" failed \
      "$FM_HOME/state/.claude-autoarm-failure-notified" "" "" "$identity" "$CLAUDE_CODE_SESSION_ID" || exit 92
    printf "alarmed\n" > "$FM_HOME/state/.claude-autoarm-failure-alarmed"
    printf "2\n" > "$FM_HOME/state/.turnend-claude-blocks"
    "$FAKE_CLAUDE" -c '\''
      export CLAUDE_PID=$$
      old_pid=$(cat "$FM_HOME/state/.lock")
      "$FM_HOME/bin/fm-lock.sh" || exit 93
      [ "$(cat "$FM_HOME/state/.lock")" = "$$" ] || exit 94
      [ "$old_pid" != "$$" ] || exit 95
      . "$FM_HOME/bin/fm-wake-lib.sh"
      fm_autoarm_claim_next "$FM_HOME/state" || exit 96
      [ -e "$FM_HOME/state/.claude-autoarm-failure-notified" ] || exit 11
      [ "$(cat "$FM_HOME/state/.claude-autoarm-failure-alarmed")" = alarmed ] || exit 12
      [ "$(cat "$FM_HOME/state/.turnend-claude-blocks")" = 2 ] || exit 13
    '\''
  ' > "$dir/state/probe.out" 2>&1 || status=$?
  expect_code 0 "$status" "ci-1: verified same-session lock move must preserve the interrupted notice, alarm and budget"
  pass "auto-arm: verified same-session lock moves preserve the interrupted episode"
}

# Model the Windows identity collision: the same process identity answers for
# a replacement, but the lock sidecar and trusted session id name a new session.
test_reused_identity_with_new_session_retires_interrupted_episode() {
  local dir status=0
  dir=$(make_primary_dir "$TMP_ROOT/interrupted-reused-identity")
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    export CLAUDE_CODE_SESSION_ID=sess-old CLAUDE_PID=$$
    . "$FM_HOME/bin/fm-wake-lib.sh"
    . "$FM_HOME/bin/fm-session-lock-lib.sh"
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    printf "%s\n" "$CLAUDE_CODE_SESSION_ID" > "$FM_HOME/state/.lock-session"
    fm_autoarm_claim_next "$FM_HOME/state" || exit 90
    identity=$(fm_session_pid_identity "$$") || exit 91
    fm_autoarm_write_owned "$FM_HOME/state" "$FM_AUTOARM_MY_GEN" failed \
      "$FM_HOME/state/.claude-autoarm-failure-notified" "" "" "$identity" "$CLAUDE_CODE_SESSION_ID" || exit 92
    printf "alarmed\n" > "$FM_HOME/state/.claude-autoarm-failure-alarmed"
    printf "2\n" > "$FM_HOME/state/.turnend-claude-blocks"
    export CLAUDE_CODE_SESSION_ID=sess-replacement
    printf "%s\n" "$CLAUDE_CODE_SESSION_ID" > "$FM_HOME/state/.lock-session"
    [ "$identity" = "$(fm_session_pid_identity "$$")" ] || exit 93
    fm_autoarm_claim_next "$FM_HOME/state" || exit 94
    [ ! -e "$FM_HOME/state/.claude-autoarm-failure-notified" ] || exit 11
    [ ! -e "$FM_HOME/state/.claude-autoarm-failure-alarmed" ] || exit 12
    [ ! -e "$FM_HOME/state/.turnend-claude-blocks" ] || exit 13
  ' > "$dir/state/probe.out" 2>&1 || status=$?
  expect_code 0 "$status" "ci-2: replacement session with an identical process identity must retire the old interrupted episode"
  pass "auto-arm: a new session id retires an interrupted episode despite process identity reuse"
}

test_missing_lock_interruption_is_silent() {
  local signal dir out hook_pid i status
  for signal in HUP TERM INT; do
    dir=$(make_primary_dir "$TMP_ROOT/ended-$signal")
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" blocking-actionable
    out="$dir/state/interrupted.out"
    run_autoarm_bg "$dir" "$out"
    hook_pid=
    for i in $(seq 1 100); do
      hook_pid=$(epoch_field "$dir" owner_pid)
      [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] && break
      sleep 0.02
    done
    [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] || fail "$signal hook did not park before lock loss"
    mv "$dir/state/.lock" "$dir/state/retired-lock"
    kill -"$signal" "$hook_pid" || fail "could not signal ended $signal hook"
    status=0
    wait "$RUN_AUTOARM_BG_PID" || status=$?
    expect_code 0 "$status" "$signal after lock loss must exit silently"
    [ ! -s "$out" ] || fail "$signal after lock loss produced output: $(cat "$out")"
    [ "$(epoch_outcome "$dir")" = session-ended ] || fail "$signal after lock loss left a nonterminal session"
    assert_absent "$dir/state/.claude-autoarm-failure-notified" "$signal after lock loss consumed a notice"
    assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "$signal after lock loss created an alarm"
  done
  pass "auto-arm: HUP, TERM and INT after lock loss close silently as session-ended"
}

# Exercise both sides of the session proof in the real signal handler and its
# owned notice commit, while the process identities remain live and inspectable.
test_signal_session_identity_proof() {
  local mode signal dir out hook_pid i status
  for mode in reanchor replacement-id; do
    for signal in HUP TERM INT; do
      dir=$(make_primary_dir "$TMP_ROOT/signal-$mode-$signal")
      : > "$dir/state/task.meta"
      write_arm_fixture "$dir" blocking-actionable
      out="$dir/state/interrupted.out"
      run_autoarm_bg "$dir" "$out" sess-signal
      hook_pid=
      for i in $(seq 1 100); do
        hook_pid=$(epoch_field "$dir" owner_pid)
        [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] && break
        sleep 0.02
      done
      [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] || fail "$mode $signal hook did not park"
      if [ "$mode" = reanchor ]; then
        FM_HOME="$dir" "$FAKE_CLAUDE" -c '
          export CLAUDE_CODE_SESSION_ID=sess-signal CLAUDE_PID=$$
          old=$(cat "$FM_HOME/state/.lock")
          "$FM_HOME/bin/fm-lock.sh" || exit 90
          [ "$(cat "$FM_HOME/state/.lock")" = "$$" ] && [ "$old" != "$$" ] || exit 91
          kill -"$2" "$1" || exit 92
          for _ in $(seq 1 500); do
            kill -0 "$1" 2>/dev/null || exit 0
            sleep 0.02
          done
          exit 93
        ' _ "$hook_pid" "$signal" > "$dir/state/reanchor.out" 2>&1 \
          || fail "$signal could not hold a verified same-session re-anchor"
      else
        # Keep the lock pid and its identity unchanged, varying only the
        # independently recorded session id, as on Windows process-number reuse.
        printf 'sess-replacement\n' > "$dir/state/.lock-session"
        kill -"$signal" "$hook_pid" || fail "could not signal replacement-id $signal hook"
      fi
      status=0
      wait "$RUN_AUTOARM_BG_PID" || status=$?
      if [ "$mode" = reanchor ]; then
        expect_code 2 "$status" "$signal after verified same-session re-anchor must retain timeout recovery"
        assert_contains "$(cat "$out")" 'auto-arm INTERRUPTED' "$signal re-anchor lost its failure notice"
        assert_contains "$(cat "$dir/state/.claude-autoarm-failure-notified")" 'session_id=sess-signal' \
          "$signal re-anchor lost its recorded session id"
        [ "$(epoch_outcome "$dir")" = failed ] || fail "$signal re-anchor did not commit its failure"
      else
        expect_code 0 "$status" "$signal after session-id replacement must close silently"
        [ ! -s "$out" ] || fail "$signal after session-id replacement produced output"
        [ "$(epoch_outcome "$dir")" = session-ended ] || fail "$signal session-id replacement did not end its session"
        assert_absent "$dir/state/.claude-autoarm-failure-notified" "$signal replacement consumed a notice"
        assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "$signal replacement created an alarm"
      fi
    done
  done
  pass "auto-arm: all interruption signals preserve verified re-anchors and reject replacement session ids"
}

# --- abandoned single-flight claim recovery (legacy shim) ----------------------
# The 2026-08-14 lapse: one cycle armed, beat its beacon, delivered a single
# rewake, and exited, leaving its owner lock behind with a live pid. The single
# flight gate then turned every later firing into exit 0, so with two tasks in
# flight and a beacon 40 minutes cold nothing re-armed and both workers' reports
# sat unread until an operator drained the queue by hand. The lock alone is not
# enough to prove that: the ledger naming that same pid with a finished outcome,
# or a recorded pid-identity the live pid no longer matches, is what distinguishes
# an abandoned claim from one still deciding.
#
# These fixtures fabricate the LOCK-HOLDING claim shape a pre-generation build
# leaves behind, so this section pins the legacy shim: a live legacy owner
# still defers the gate, and an abandoned one is reclaimed once so the home
# re-arms - with an identity-verified live owner retired via TERM first, and
# an identityless one reclaimed without any signalling. The generation-claim
# section below pins the current contract.

# Fabricate a held owner lock: <dir> <pid> <role>. Plain-dir shape on purpose -
# the hook must reclaim whatever a crashed or blocked owner left behind.
record_autoarm_owner() {
  local dir=$1 pid=$2 role=${3:-autoarm}
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$pid" > "$dir/state/.claude-autoarm.lock/pid"
  printf '%s\n' "$role" > "$dir/state/.claude-autoarm.lock/role"
}

# Record the pid-identity a claim leaves inside its own lock: <dir> <pid>. The
# claim writes the identity of the process that took the lock, so passing a pid
# OTHER than the lock's own reproduces pid reuse - the recorded claimant is gone
# and an unrelated live process now answers to its number.
record_autoarm_owner_identity() {
  local dir=$1 pid=$2 identity
  identity=$(fm_test_pid_identity "$pid") || return 1
  [ -n "$identity" ] || return 1
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
}

# <dir> <epoch-seq> <owner-pid> <outcome>, aged well past any freshness window.
record_autoarm_epoch() {
  local dir=$1 seq=$2 owner=$3 outcome=$4
  printf 'epoch=%s owner_pid=%s outcome=%s updated_at=1\n' "$seq" "$owner" "$outcome" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
}

epoch_field() {
  local dir=$1 field=$2
  sed -n "s/^.*[[:space:]]\{0,1\}$field=\([A-Za-z0-9_-]*\).*\$/\1/p" \
    "$dir/state/.claude-autoarm-epoch" 2>/dev/null || true
}

test_abandoned_owner_claim_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/abandoned-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_epoch "$dir" 464 "$pid" rewake
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "an identityless abandoned owner must be reclaimed without being signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose ledger outcome is already terminal must be reclaimed, not deferred to forever"
  [ -e "$dir/state/arm-ran" ] || fail "abandoned claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "reclaimed cycle did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "reclaimed cycle did not record its own outcome: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" owner_pid)" != "$pid" ] || fail "reclaimed ledger still names the abandoned owner"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left its serialization mutex behind"
  pass "auto-arm: an abandoned owner claim is reclaimed so a lapsed cycle re-arms"
}

# An interrupted reclaim leaves the abandoned-claim mutex linked to a dead
# owner. The next reclaim must reap it directly, never by nesting another
# .steal.steal mutex around it.
test_abandoned_claim_reclaim_reaps_dead_steal_without_nesting() {
  local dir out status pid holder lnbin lnlog i
  dir=$(make_primary_dir "$TMP_ROOT/abandoned-claim-dead-steal")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_epoch "$dir" 464 "$pid" rewake
  FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1"
    fm_lock_try_create "$2" || exit 7
    exec sleep 30
  ' _ "$dir/bin/fm-wake-lib.sh" "$dir/state/.claude-autoarm.lock.steal" >/dev/null 2>&1 &
  holder=$!
  i=0
  while [ "$i" -lt 50 ] && [ ! -s "$dir/state/.claude-autoarm.lock.steal/pid" ]; do
    sleep 0.02
    i=$((i + 1))
  done
  kill -KILL "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_present "$dir/state/.claude-autoarm.lock.steal" "fixture did not leave a dead-owner steal mutex"
  lnbin="$dir/lnbin"
  lnlog="$dir/ln.log"
  mkdir -p "$lnbin"
  cat > "$lnbin/ln" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
printf '%s\n' "$last" >> "$FM_TEST_LN_LOG"
exec /bin/ln "$@"
SH
  chmod +x "$lnbin/ln"
  : > "$lnlog"
  out=$(PATH="$lnbin:$PATH" FM_TEST_LN_LOG="$lnlog" run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a dead-owner steal mutex must not keep an abandoned claim unrecoverable"
  [ -e "$dir/state/arm-ran" ] || fail "dead-owner steal mutex left the home unarmed with work in flight"
  ! grep -q '\.steal\.steal$' "$lnlog" \
    || fail "reclaiming past a dead steal owner created a nested steal marker: $(tr '\n' ' ' < "$lnlog")"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left the dead steal mutex behind"
  pass "auto-arm: an abandoned-claim reclaim reaps a dead steal mutex without nesting"
}

test_arming_claim_with_fresh_beacon_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/arming-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # An owner foregrounds the arm for the whole watcher cycle, so an old "arming"
  # entry is still in progress while its watcher keeps beating the beacon.
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a legacy claim still arming under a fresh beacon must keep the single-flight gate closed"
  [ -z "$out" ] || fail "deferring to an arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an arming claim was stolen and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the arming ledger entry"
  assert_present "$dir/state/.claude-autoarm.lock" "an arming claim lost its owner lock"
  pass "auto-arm: a legacy owner still arming is never reclaimed while its watcher keeps beating"
}

# The other legitimate legacy arming shape: a claim that JUST started arming
# after a real lapse, so the beacon is long stale but the entry is fresh. The
# arm's bounded startup window must never be stolen out from under it.
test_fresh_arming_claim_with_stale_beacon_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/fresh-arming-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=%s\n' "$pid" "$(date +%s)" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a freshly arming legacy claim must keep the single-flight gate closed even after a long lapse"
  [ -z "$out" ] || fail "deferring to a fresh arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a fresh arming claim was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "a fresh arming claim lost its owner lock"
  pass "auto-arm: a fresh legacy arming claim is never reclaimed while its startup window is still open"
}

test_claim_not_named_by_the_ledger_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/unnamed-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # A fresh claimant holds the lock before it writes "arming", so until it does
  # the ledger still names the PREVIOUS owner. Requiring the two pids to match is
  # what keeps that window from being mistaken for abandonment.
  record_autoarm_epoch "$dir" 464 999 rewake
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live claim the ledger does not name is unproven and must be left alone"
  [ -z "$out" ] || fail "deferring to an unnamed claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a claim the ledger does not name was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "an unproven claim lost its owner lock"
  pass "auto-arm: a live claim the ledger does not name is never reclaimed"
}

# The same unrecoverable lapse, reached where the ledger cannot prove it: a session
# teardown kills the claim's whole process group before it records any outcome, so
# the entry still reads "arming" while the recorded pid is later handed to an
# unrelated live process. Only the identity the claim recorded inside its own lock
# separates that from a real arm in progress, so keep the beacon fresh here: this
# case must reclaim on the identity leg alone, not the stuck-arming leg. The
# reclaim must not signal the unrelated live process that inherited the number.
test_pid_reused_arming_claim_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/reused-pid-arming")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$$" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "the unrelated live process inheriting the number must never be signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose recorded identity no longer matches its live pid must be reclaimed, arming entry or not"
  [ -e "$dir/state/arm-ran" ] || fail "a reused-pid claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "reclaimed cycle did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left its serialization mutex behind"
  pass "auto-arm: a claim whose pid was reused is reclaimed even while its ledger entry still reads arming"
}

# The other ledger-blind shape: no ledger at all (a fresh or hand-cleared home)
# plus a reused pid. Without the recorded identity nothing proves abandonment, so
# every later firing exits at the lock and the home never re-arms.
test_pid_reused_claim_with_no_ledger_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/reused-pid-no-ledger")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$$" || fail "could not record a claim pid-identity"
  assert_absent "$dir/state/.claude-autoarm-epoch" "this case must start with no ledger at all"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a reused-pid claim with no ledger to consult must still be reclaimed"
  [ -e "$dir/state/arm-ran" ] || fail "a reused-pid claim with no ledger left the home unarmed"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "reclaimed cycle did not record its own outcome: $(epoch_outcome "$dir")"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  pass "auto-arm: a reused-pid claim is reclaimed even with no ledger entry to prove it"
}

# The negative control for the identity leg: a claim whose recorded identity still
# matches the process holding the lock is genuinely in flight, so an arm that has
# legitimately been running for hours - its watcher beating the whole time - must
# keep the single-flight gate closed.
test_identity_matched_arming_claim_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/identity-matched-arming")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "an identity-matched claim still arming must keep the single-flight gate closed"
  [ -z "$out" ] || fail "deferring to an identity-matched arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an identity-matched arming claim was stolen and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the arming ledger entry"
  assert_present "$dir/state/.claude-autoarm.lock" "an identity-matched arming claim lost its owner lock"
  pass "auto-arm: an identity-matched owner still arming is never reclaimed"
}

test_terminal_check_claim_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/terminal-check-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  # The synchronous guard takes the same lock under its own role while it decides
  # the attended fail-open. Reclaiming that would race the guard's own decision.
  record_autoarm_owner "$dir" "$pid" terminal-check
  record_autoarm_epoch "$dir" 464 "$pid" failed-suppressed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the guard's own terminal-check claim must never be reclaimed by the arm hook"
  [ -z "$out" ] || fail "deferring to a terminal-check claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a terminal-check claim was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "a terminal-check claim lost its owner lock"
  pass "auto-arm: the guard's terminal-check claim is never reclaimed"
}

# A proven-stuck legacy owner that is still ALIVE and identity-verified is
# retired with TERM before its lock is removed, because old-build code cannot
# re-check generations and would otherwise resume and act after supersession.
test_stuck_live_legacy_owner_is_retired_and_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/legacy-term")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a proven-stuck identity-verified live legacy owner must be retired and reclaimed"
  kill -0 "$pid" 2>/dev/null && fail "the stuck legacy owner was reclaimed without being retired"
  wait "$pid" 2>/dev/null || true
  [ -e "$dir/state/arm-ran" ] || fail "the reclaimed home did not re-arm"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaim left the legacy owner lock behind"
  pass "auto-arm: a stuck live legacy owner is retired via TERM and its lock reclaimed"
}

# The SIGSTOP counterfactual: a stopped legacy owner survives the bounded
# retirement wait with TERM queued, and the reclaim must proceed anyway - a
# pending TERM on the verified owner is retirement-safe because delivery
# precedes any further user code when the process continues.
test_stopped_legacy_owner_is_reclaimed_with_term_pending() {
  local dir out status pid i
  dir=$(make_primary_dir "$TMP_ROOT/legacy-term-stopped")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  kill -STOP "$pid" 2>/dev/null || fail "could not stop the legacy owner fixture"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a stopped legacy owner with TERM queued must not block the reclaim forever"
  [ -e "$dir/state/arm-ran" ] || fail "the reclaimed home did not re-arm past the stopped owner"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaim left the stopped owner's lock behind"
  kill -CONT "$pid" 2>/dev/null || true
  i=0
  while [ "$i" -lt 40 ] && kill -0 "$pid" 2>/dev/null; do
    sleep 0.05
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null && fail "the queued TERM did not retire the owner on continue"
  wait "$pid" 2>/dev/null || true
  pass "auto-arm: a SIGSTOPped legacy owner is reclaimed with TERM pending and dies on continue"
}

# --- generation claims: optimistic single-flight and supersession --------------
# The current claim is the two-line ledger entry itself (line 1 the classic
# epoch record, line 2 the owner's MANDATORY pid-identity); no lock is held
# across arming or output. A live open claim defers every firing; a stuck,
# dead, identity-mismatched, identityless, or finished claim is superseded by
# taking the next generation; a superseded owner goes completely silent.

# Fabricate a v2 generation claim: <dir> <gen> <owner-pid> <outcome>
# <identity-pid>. The identity of <identity-pid> is recorded as line 2 (the
# claim's own pid for a matched claim, another pid to reproduce pid reuse).
record_autoarm_v2_claim() {
  local dir=$1 gen=$2 owner=$3 outcome=$4 identity_pid=$5 identity
  identity=$(fm_test_pid_identity "$identity_pid") || return 1
  [ -n "$identity" ] || return 1
  printf 'epoch=%s owner_pid=%s outcome=%s updated_at=1\n%s\n' \
    "$gen" "$owner" "$outcome" "$identity" > "$dir/state/.claude-autoarm-epoch"
}

# A live open generation claim needs no lock to keep the gate closed: the
# ledger alone defers a concurrent firing, however old the entry, while the
# watcher keeps beating the beacon. The owner is a child of the lock-holding
# session, as a real concurrent hook is; an owner outside that session is the
# orphan case tested below.
test_open_generation_claim_defers_without_any_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/v2-open-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  : > "$dir/state/.last-watcher-beat"
  assert_absent "$dir/state/.claude-autoarm.lock" "this case must start with no owner lock at all"
  out=$(printf '%s\n' '{"session_id":"sess-autoarm","stop_hook_active":false}' \
    | FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        sleep 60 &
        owner=$!
        identity=$(. "$FM_HOME/bin/fm-wake-lib.sh"; fm_pid_identity "$owner") || exit 97
        printf "epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n" "$owner" "$identity" \
          > "$FM_HOME/state/.claude-autoarm-epoch"
        touch -t 202001010000 "$FM_HOME/state/.claude-autoarm-epoch"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh" 2>&1
        rc=$?
        kill "$owner" 2>/dev/null
        exit "$rc"
      '); status=$?
  [ "$status" -ne 97 ] || fail "could not record a v2 claim for the session-owned sleeper"
  expect_code 0 "$status" "a live open generation claim must keep the single-flight gate closed with no lock held"
  [ -z "$out" ] || fail "deferring to an open generation claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an open generation claim was superseded and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the open claim's ledger entry"
  pass "auto-arm: a live open generation claim defers concurrent firings with no lock held"
}

# The 2026-08-26 watcher flap in the generation model: a live, identity-matched
# owner whose ledger entry and watcher beacon are both older than grace is
# stuck, and the next firing supersedes it by taking the next generation.
test_stuck_generation_claim_is_superseded_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-stuck-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_v2_claim "$dir" 464 "$pid" arming "$pid" || fail "could not record a v2 claim"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live owner stuck arming past grace with a beacon just as stale must be superseded, not deferred to forever"
  [ -e "$dir/state/arm-ran" ] || fail "a stuck generation claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the superseding generation must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "superseding claim did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_field "$dir" owner_pid)" != "$pid" ] || fail "superseding claim left the stuck owner on the ledger"
  assert_absent "$dir/state/.claude-autoarm.lock" "the generation claim left a lock held after finishing"
  pass "auto-arm: a hung generation owner with no watcher beat is superseded so re-arming self-heals"
}

# A session restart mid-cycle: the dying session's Stop hook armed
# a cycle and then the session exited, leaving the hook alive but orphaned - no
# parent to deliver its exit 2 to. The replacement session's first Stop must NOT
# defer to that claim: a claim is open only while its owner still descends from
# the pid in state/.lock, so the replacement takes the next generation, attaches
# to the same cycle, and is the hook that delivers the actionable close. The
# orphan is superseded and goes silent. Without this the home stays deaf until a
# captain turn, and the orphan's banner write into its dead parent's pipe leaves
# a stranded state/.claude-autoarm-output.* holding the reason line.
test_orphaned_claim_from_dead_session_is_superseded_by_replacement() {
  local dir out status orphan_pid orphan_out lock_pid dead_lock_pid i
  dir=$(make_primary_dir "$TMP_ROOT/orphaned-claim")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" gated-actionable
  orphan_out="$dir/state/orphan-out"
  # Dying session: hold the lock, fire the hook as a background child, exit
  # once the hook has claimed and armed, so the hook outlives its session.
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      printf "%s\n" "{\"session_id\":\"sess-dying\",\"stop_hook_active\":false}" \
        | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/orphan-out" 2>&1 &
      printf "%s\n" "$!" > "$FM_HOME/state/orphan-hook-pid"
      for _ in $(seq 1 250); do [ -e "$FM_HOME/state/arm-ran" ] && break; sleep 0.02; done
    '
  orphan_pid=$(cat "$dir/state/orphan-hook-pid")
  kill -0 "$orphan_pid" 2>/dev/null || fail "the orphaned hook did not survive its session's exit"
  [ "$(epoch_field "$dir" owner_pid)" = "$orphan_pid" ] || fail "the dying session's hook did not claim the ledger: $(cat "$dir/state/.claude-autoarm-epoch")"
  [ "$(epoch_outcome "$dir")" = arming ] || fail "the orphaned claim is not arming: $(epoch_outcome "$dir")"

  # Replacement session: it does NOT write the lock itself. The dead session's
  # pid is still on line 1, so the hook reclaims it through the real fm-lock.sh
  # recovery path, exactly as production does, and line 1 becomes the
  # replacement's own anchor pid. The first Stop fires while the orphan's cycle
  # is still under way. Wait for it to either defer (the regression) or take the
  # next generation and arm.
  dead_lock_pid=$(sed -n 1p "$dir/state/.lock")
  printf '%s\n' '{"session_id":"sess-replacement","stop_hook_active":false}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' > "$dir/state/replacement-out" 2>&1 &
  RUN_AUTOARM_BG_PID=$!
  for i in $(seq 1 250); do
    kill -0 "$RUN_AUTOARM_BG_PID" 2>/dev/null || break
    [ "$(wc -l < "$dir/state/arm-ran")" -ge 2 ] && break
    sleep 0.02
  done
  lock_pid=$(sed -n 1p "$dir/state/.lock")
  : > "$dir/state/arm-release"
  wait "$RUN_AUTOARM_BG_PID"; status=$?
  out=$(cat "$dir/state/replacement-out")
  for i in $(seq 1 250); do kill -0 "$orphan_pid" 2>/dev/null || break; sleep 0.02; done
  kill -0 "$orphan_pid" 2>/dev/null && { kill "$orphan_pid" 2>/dev/null; fail "the orphaned hook never finished after its cycle closed"; }

  expect_code 2 "$status" "the replacement session's first Stop must supersede the dead session's orphaned claim and rewake, not defer to it"
  assert_contains "$out" "firstmate watcher wake" "the replacement's rewake must carry the wake banner"
  assert_contains "$out" "signal: $dir/state/tfmut-116.turn-ended" "the replacement's rewake must carry the cycle's reason line"
  # Three arms: the orphan's foreground arm, the replacement's foreground arm,
  # and the handling successor the hook starts after its actionable close
  # (bin/fm-claude-stop-autoarm.sh owns that contract); the superseded orphan
  # starts none.
  [ "$(wc -l < "$dir/state/arm-ran")" -eq 3 ] || fail "expected the orphan's arm, the replacement's arm, and the replacement's handling successor: $(cat "$dir/state/arm-ran")"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the ledger must record the replacement's rewake, got: $(cat "$dir/state/.claude-autoarm-epoch")"
  [ "$(epoch_field "$dir" owner_pid)" != "$orphan_pid" ] || fail "the orphaned hook still owns the ledger"
  [ "$(epoch_field "$dir" session_pid)" = "$lock_pid" ] || fail "the rewake must bind the replacement session's lock pid"
  [ "$lock_pid" != "$dead_lock_pid" ] || fail "fm-lock.sh recovery left the dead session's pid on lock line 1: $lock_pid"
  ! grep -q 'firstmate watcher wake' "$orphan_out" || fail "the superseded orphan still delivered a banner: $(cat "$orphan_out")"
  [ -z "$(find "$dir/state" -maxdepth 1 -name '.claude-autoarm-output.*')" ] \
    || fail "a stranded arm output survived the cycle: $(find "$dir/state" -maxdepth 1 -name '.claude-autoarm-output.*')"
  pass "auto-arm: a dead session's orphaned open claim is superseded so the replacement session delivers the wake"
}

# The same session restart, RESUMED (`claude --resume <id>`): the replacement
# carries the dead session's conversation id, so bin/fm-lock.sh leaves the
# state/.lock-session sidecar naming that id untouched and the orphan's recorded
# owner_session_id still matches it. It must still be superseded, because the
# resumed session holds the lock in a new process and the orphan's recorded
# lock-holder identity is the dead holder's. Deferring here would leave the resumed
# home deaf for exactly the case this change exists to fix.
test_resumed_same_id_session_supersedes_the_orphan() {
  local dir out status orphan_pid orphan_out lock_pid dead_lock_pid i
  dir=$(make_primary_dir "$TMP_ROOT/resumed-same-id-orphan")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" gated-actionable
  orphan_out="$dir/state/orphan-out"
  printf 'sess-resumed\n' > "$dir/state/.lock-session"
  export CLAUDE_CODE_SESSION_ID=sess-resumed
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
      export CLAUDE_PID=$$
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      printf "%s\n" "{\"session_id\":\"sess-resumed\",\"stop_hook_active\":false}" \
        | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/orphan-out" 2>&1 &
      printf "%s\n" "$!" > "$FM_HOME/state/orphan-hook-pid"
      for _ in $(seq 1 250); do [ -e "$FM_HOME/state/arm-ran" ] && break; sleep 0.02; done
    '
  orphan_pid=$(cat "$dir/state/orphan-hook-pid")
  kill -0 "$orphan_pid" 2>/dev/null || fail "the orphaned hook did not survive its session's exit"
  [ "$(epoch_field "$dir" owner_session_id)" = sess-resumed ] \
    || fail "the dying session's claim did not record its session id: $(cat "$dir/state/.claude-autoarm-epoch")"
  [ -n "$(sed -n 3p "$dir/state/.claude-autoarm-epoch")" ] \
    || fail "the dying session's claim did not record its lock holder identity: $(cat "$dir/state/.claude-autoarm-epoch")"

  # Resumed session: same conversation id, new process. It does NOT write the
  # lock itself - the dead session's pid is still on line 1, so the hook reclaims
  # it through the real fm-lock.sh recovery path and line 1 becomes this
  # process's own anchor pid, while the same-id sidecar is left untouched.
  dead_lock_pid=$(sed -n 1p "$dir/state/.lock")
  printf '%s\n' '{"session_id":"sess-resumed","stop_hook_active":false}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        export CLAUDE_PID=$$
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' > "$dir/state/replacement-out" 2>&1 &
  RUN_AUTOARM_BG_PID=$!
  for i in $(seq 1 250); do
    kill -0 "$RUN_AUTOARM_BG_PID" 2>/dev/null || break
    [ "$(wc -l < "$dir/state/arm-ran")" -ge 2 ] && break
    sleep 0.02
  done
  lock_pid=$(sed -n 1p "$dir/state/.lock")
  : > "$dir/state/arm-release"
  wait "$RUN_AUTOARM_BG_PID"; status=$?
  out=$(cat "$dir/state/replacement-out")
  for i in $(seq 1 250); do kill -0 "$orphan_pid" 2>/dev/null || break; sleep 0.02; done
  kill -0 "$orphan_pid" 2>/dev/null && { kill "$orphan_pid" 2>/dev/null; fail "the orphaned hook never finished after its cycle closed"; }
  unset CLAUDE_CODE_SESSION_ID

  expect_code 2 "$status" "a resumed session sharing the dead session's id must supersede its orphaned claim and rewake, not defer to it"
  assert_contains "$out" "firstmate watcher wake" "the resumed session's rewake must carry the wake banner"
  [ "$(sed -n 1p "$dir/state/.lock-session")" = sess-resumed ] \
    || fail "the resumed session's lock recovery rewrote the sidecar, so the test no longer reproduces the same-id path"
  [ "$(epoch_field "$dir" owner_pid)" != "$orphan_pid" ] || fail "the orphaned hook still owns the ledger"
  [ "$(epoch_field "$dir" session_pid)" = "$lock_pid" ] || fail "the rewake must bind the resumed session's lock pid"
  [ "$lock_pid" != "$dead_lock_pid" ] || fail "fm-lock.sh recovery left the dead session's pid on lock line 1: $lock_pid"
  ! grep -q 'firstmate watcher wake' "$orphan_out" || fail "the superseded orphan still delivered a banner: $(cat "$orphan_out")"
  pass "auto-arm: a resumed session with the dead session's id still supersedes its orphaned claim"
}

# A background session whose bridge is recycled mid-cycle loses the contiguous
# ancestry from its hook to the still-live pid on state/.lock, but keeps the
# trusted session id recorded beside it (bin/fm-session-lock-lib.sh owns that
# second ownership signal, and the claiming hook's own admission accepts it). Its
# live claim must stay open on those signals alone, or a concurrent Stop
# supersedes a healthy arming owner and the guard reads live recovery as absent.
# The id signal is pinned to the lock holder's pid-identity recorded at claim
# time: a claim whose recorded id does not match, one with no sidecar at all, one
# whose recorded holder identity no longer recomputes from the lock's holder pid
# (a resumed session keeps the conversation id and may even reuse the dead
# holder's pid number, but never its identity), and a pre-change entry that
# records neither field all stay closed on broken ancestry.
test_recycled_bridge_claim_stays_open_on_session_id_match() {
  local dir rc
  dir=$(make_primary_dir "$TMP_ROOT/v2-recycled-bridge-claim")
  : > "$dir/state/.last-watcher-beat"
  # $2 is the ledger's owner_session_id field ("" writes a pre-change entry with
  # neither field), $3 the sidecar's recorded id ("absent" writes no sidecar),
  # and $4 whether entry line 3 carries the lock holder's own pid-identity
  # ("current") or a different live process's ("reused": the lock pid number on
  # line 1 of state/.lock is unchanged, the identity behind it is not). The lock pid is a live sibling of the claim
  # owner, so the descent signal always fails.
  probe() {
    FM_STATE_OVERRIDE="$dir/state" bash -c '
        . "$1/bin/fm-wake-lib.sh"
        . "$1/bin/fm-session-lock-lib.sh"
        sleep 60 &
        owner=$!
        sleep 60 &
        other=$!
        sleep 61 &
        predecessor=$!
        identity=$(fm_pid_identity "$owner") || exit 97
        lock_identity=$(fm_pid_identity "$other") || exit 97
        if [ "$4" != current ]; then
          lock_identity=$(fm_pid_identity "$predecessor") || exit 97
          [ "$lock_identity" != "$(fm_pid_identity "$other")" ] || exit 95
        fi
        if [ -n "$2" ]; then
          printf "epoch=470 owner_pid=%s outcome=arming updated_at=1 owner_session_id=%s\n%s\n%s\n" \
            "$owner" "$2" "$identity" "$lock_identity" > "$1/state/.claude-autoarm-epoch"
        else
          printf "epoch=470 owner_pid=%s outcome=arming updated_at=1\n%s\n" \
            "$owner" "$identity" > "$1/state/.claude-autoarm-epoch"
        fi
        printf "%s\n" "$other" > "$1/state/.lock"
        if [ "$3" = absent ]; then
          rm -f "$1/state/.lock-session"
        else
          printf "%s\n" "$3" > "$1/state/.lock-session"
        fi
        fm_pid_descends_from "$owner" "$other" && exit 96
        fm_autoarm_claim_open "$1/state"; rc=$?
        kill "$owner" "$other" "$predecessor" 2>/dev/null
        exit "$rc"
      ' _ "$dir" "$1" "$2" "$3"
  }
  probe sess-bridge sess-bridge current; rc=$?
  [ "$rc" -ne 97 ] || fail "could not record a claim for the probe owner"
  [ "$rc" -ne 95 ] || fail "the probe could not build two distinguishable lock-holder identities"
  [ "$rc" -ne 96 ] || fail "the probe lock pid was an ancestor of the claim owner, so ancestry was not broken"
  expect_code 0 "$rc" "a live claim whose recorded session id matches and whose recorded lock-holder identity still recomputes must stay open across a recycled bridge"
  probe sess-bridge sess-other current; rc=$?
  expect_code 1 "$rc" "a claim whose recorded session id does not match the sidecar must not be open"
  probe sess-bridge absent current; rc=$?
  expect_code 1 "$rc" "a claim with no recorded sidecar id must not be open on broken ancestry"
  probe sess-bridge sess-bridge reused; rc=$?
  expect_code 1 "$rc" "a claim whose recorded lock-holder identity does not recompute from the lock's holder pid must not be open, even on a reused pid number"
  probe "" sess-bridge current; rc=$?
  expect_code 1 "$rc" "a pre-change entry recording neither field must fall back to ancestry alone"
  pass "auto-arm: a recycled-bridge claim stays open on its recorded session id and lock-holder identity, and nothing else does"
}

# A claim with no numeric session-lock pid is never open: nothing can receive
# its rewake (the hook itself goes silent on a missing or malformed lock), so
# deferring to it would leave the home deaf. Same live, identity-matched,
# fresh-beacon owner, three lock states, one predicate.
test_claim_without_numeric_session_lock_is_not_open() {
  local dir rc
  dir=$(make_primary_dir "$TMP_ROOT/v2-lockless-claim")
  : > "$dir/state/.last-watcher-beat"
  probe() {
    FM_STATE_OVERRIDE="$dir/state" bash -c '
        . "$1/bin/fm-wake-lib.sh"
        sleep 60 &
        owner=$!
        identity=$(fm_pid_identity "$owner") || exit 97
        printf "epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n" "$owner" "$identity" \
          > "$1/state/.claude-autoarm-epoch"
        case "$2" in
          self) printf "%s\n" "$$" > "$1/state/.lock" ;;
          absent) rm -f "$1/state/.lock" ;;
          *) printf "%s\n" "$2" > "$1/state/.lock" ;;
        esac
        fm_autoarm_claim_open "$1/state"; rc=$?
        kill "$owner" 2>/dev/null
        exit "$rc"
      ' _ "$dir" "$1"
  }
  probe self; rc=$?
  [ "$rc" -ne 97 ] || fail "could not record a v2 claim for the probe's sleeper"
  expect_code 0 "$rc" "a live claim owned by a child of the numeric lock pid must be open"
  probe absent; rc=$?
  expect_code 1 "$rc" "a claim with no state/.lock at all must not be open"
  probe not-a-pid; rc=$?
  expect_code 1 "$rc" "a claim under a malformed state/.lock must not be open"
  pass "auto-arm: a claim is open only under a numeric session lock its owner descends from"
}

# Identity is mandatory at read time: a bare identityless one-line arming
# ledger naming an unrelated live pid is NOT an open claim - it must neither
# defer the hook nor survive as the current entry, whatever the beacon says.
test_identityless_ledger_never_defers() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-identityless-ledger")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "the unrelated live pid on an identityless ledger must never be signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "an identityless arming ledger must be superseded, never deferred to"
  [ -e "$dir/state/arm-ran" ] || fail "an identityless ledger left the home unarmed"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "the identityless entry was not superseded: $(epoch_field "$dir" epoch)"
  pass "auto-arm: an identityless arming ledger never defers the gate (reused-pid loophole closed)"
}

# A superseded owner must not start or attach another watcher: when its claim
# is superseded between arm attempts, the retry boundary goes silent instead
# of invoking the arm again.
test_superseded_owner_never_reinvokes_the_arm() {
  local dir out status count
  dir=$(make_primary_dir "$TMP_ROOT/v2-superseded-arm-boundary")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" supersede-then-fail
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an owner superseded between arm attempts must exit 0 silently"
  [ -z "$out" ] || fail "a superseded owner produced output at the arm boundary: $out"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "a superseded owner re-invoked the arm, saw $count arms"
  [ "$(epoch_field "$dir" epoch)" = 999 ] || fail "a superseded owner rewrote its successor's ledger entry: $(epoch_field "$dir" epoch)"
  pass "auto-arm: a superseded owner never re-invokes the arm and leaves its successor's claim untouched"
}

# End-to-end regression for all three concurrency edge classes at once, with a
# REAL hook process hung mid-arm:
#   1. no mutex across blocking steps - while owner A is mid-arm, a concurrent
#      firing B defers promptly instead of queueing on any lock;
#   2. stuck-owner supersession - once A's claim and the beacon age past grace
#      while A is still alive arming, firing C takes the next generation and
#      translates its own close (exit 2);
#   3. no double-translation - when A's arm finally returns, A finds itself
#      superseded and goes completely silent (exit 0, no banner, no ledger
#      write), so one supersession episode produces exactly one translation.
test_superseded_owner_goes_silent_and_never_double_translates() {
  local dir a_out b_out b_status c_out c_status a_status count
  dir=$(make_primary_dir "$TMP_ROOT/v2-superseded-silence")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" blocking-actionable
  a_out="$dir/state/a.out"
  # All three firings belong to ONE session, as concurrent Stop hooks do: the
  # fake harness holds the lock for the whole scenario and each hook runs as
  # its child, with exit codes and output left in state/ for the assertions.
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    fire() { printf "%s\n" "{\"session_id\":\"s\",\"stop_hook_active\":false}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/$1.out" 2>&1; echo $? > "$FM_HOME/state/$1.rc"; }
    fire a &
    a_pid=$!
    i=0
    while ! grep -q "outcome=arming" "$FM_HOME/state/.claude-autoarm-epoch" 2>/dev/null || [ ! -e "$FM_HOME/state/arm-ran" ]; do
      [ "$i" -lt 50 ] || { echo "owner A never published its arming claim" > "$FM_HOME/state/scenario-fail"; exit 1; }
      sleep 0.1; i=$((i + 1))
    done
    fire b
    cp "$FM_HOME/state/arm-ran" "$FM_HOME/state/arm-ran.after-b"
    kill -0 "$a_pid" 2>/dev/null || { echo "owner A finished before the supersession could be exercised" > "$FM_HOME/state/scenario-fail"; exit 1; }
    touch -t 202001010000 "$FM_HOME/state/.claude-autoarm-epoch"
    touch -t 202001010000 "$FM_HOME/state/.last-watcher-beat"
    fire c
    wait "$a_pid"
  '
  [ ! -e "$dir/state/scenario-fail" ] || fail "$(cat "$dir/state/scenario-fail")"
  b_status=$(cat "$dir/state/b.rc"); b_out=$(cat "$dir/state/b.out")
  c_status=$(cat "$dir/state/c.rc"); c_out=$(cat "$dir/state/c.out")
  a_status=$(cat "$dir/state/a.rc")
  expect_code 0 "$b_status" "a firing during a live open claim must defer promptly (no mutex is held across arming)"
  [ -z "$b_out" ] || fail "deferring firing produced output: $b_out"
  count=$(wc -l < "$dir/state/arm-ran.after-b" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "deferring firing must not arm, saw $count arms"
  expect_code 2 "$c_status" "the superseding generation must translate its own close"
  assert_contains "$c_out" "firstmate watcher wake" "the superseding generation must carry the rewake banner"
  expect_code 0 "$a_status" "the superseded owner must exit 0 instead of double-translating"
  [ ! -s "$a_out" ] || fail "the superseded owner emitted output after losing its generation: $(cat "$a_out")"
  [ "$(epoch_field "$dir" epoch)" = 2 ] || fail "the superseded owner advanced the ledger past its successor: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the superseding generation's outcome was overwritten: $(epoch_outcome "$dir")"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "expected exactly the owner and superseder arms, saw $count"
  pass "auto-arm: a superseded owner goes silent - one supersession episode, one translation, no held mutex"
}

# Claude delivers a hook's exit-2 rewake to the session that launched it. When
# Claude continues the conversation under a new session id (a backgrounded
# session resumes with --fork-session), the conversation keeps running under
# the same front-end process that holds the session lock, so an owner claimed
# by the earlier session stays alive, open, and reachable by descent. The
# continued session's firings must not defer to it, because its close could
# only wake the abandoned session. A firing from the claim's own session still
# defers, and the earlier owner goes silent.
test_open_claim_from_an_earlier_session_is_superseded() {
  local dir a_out b_out b_status c_out c_status a_status count
  dir=$(make_primary_dir "$TMP_ROOT/earlier-session-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" blocking-actionable
  a_out="$dir/state/a.out"
  # One fake harness holds the lock for the whole scenario, as the front-end
  # does across the fork; each firing names its Claude session in the payload.
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    fire() { printf "%s\n" "{\"session_id\":\"$2\",\"stop_hook_active\":false}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/$1.out" 2>&1; echo $? > "$FM_HOME/state/$1.rc"; }
    fire a sess-before-fork &
    a_pid=$!
    i=0
    while ! grep -q "outcome=arming" "$FM_HOME/state/.claude-autoarm-epoch" 2>/dev/null || [ ! -e "$FM_HOME/state/arm-ran" ]; do
      [ "$i" -lt 50 ] || { echo "owner A never published its arming claim" > "$FM_HOME/state/scenario-fail"; exit 1; }
      sleep 0.1; i=$((i + 1))
    done
    fire b sess-before-fork
    cp "$FM_HOME/state/arm-ran" "$FM_HOME/state/arm-ran.after-b"
    kill -0 "$a_pid" 2>/dev/null || { echo "owner A finished before the session change could be exercised" > "$FM_HOME/state/scenario-fail"; exit 1; }
    fire c sess-after-fork
    wait "$a_pid"
  '
  [ ! -e "$dir/state/scenario-fail" ] || fail "$(cat "$dir/state/scenario-fail")"
  b_status=$(cat "$dir/state/b.rc"); b_out=$(cat "$dir/state/b.out")
  c_status=$(cat "$dir/state/c.rc"); c_out=$(cat "$dir/state/c.out")
  a_status=$(cat "$dir/state/a.rc")
  expect_code 0 "$b_status" "a firing from the claim's own session must still defer to its open claim"
  [ -z "$b_out" ] || fail "same-session deferring firing produced output: $b_out"
  count=$(wc -l < "$dir/state/arm-ran.after-b" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "same-session deferring firing must not arm, saw $count arms"
  expect_code 2 "$c_status" "a firing from the continued session must take over and translate its own close"
  assert_contains "$c_out" "firstmate watcher wake" "the continued session's generation must carry the rewake banner"
  expect_code 0 "$a_status" "the earlier session's owner must exit 0 instead of translating into the abandoned session"
  [ ! -s "$a_out" ] || fail "the earlier session's owner emitted output after losing its generation: $(cat "$a_out")"
  [ "$(epoch_field "$dir" epoch)" = 2 ] || fail "expected the continued session's generation on the ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the continued session's outcome was overwritten: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" claude_session)" = sess-after-fork ] \
    || fail "the rewake entry must name the continued session it wakes: $(sed -n '1p' "$dir/state/.claude-autoarm-epoch")"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "expected exactly the earlier owner's and the continued session's arms, saw $count"
  pass "auto-arm: a claim from an earlier Claude session no longer defers the continued session's firings"
}

test_need_vanished_mid_cycle_closes_quietly() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/vanished")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" meta-vanishes
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an actionable close after the fleet went idle must not rewake"
  [ -z "$out" ] || fail "vanished-need close produced output: $out"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "epoch must record outcome=clean, got: $(epoch_outcome "$dir")"
  pass "auto-arm: need vanishing mid-cycle closes without a rewake"
}

test_afk_mid_cycle_suppresses_rewake() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/afk-mid")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" afk-appears
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "AFK appearing mid-cycle must suppress the primary rewake"
  [ -z "$out" ] || fail "AFK-suppressed close produced output: $out"
  [ "$(epoch_outcome "$dir")" = afk ] || fail "epoch must record outcome=afk, got: $(epoch_outcome "$dir")"
  pass "auto-arm: mid-cycle AFK hands triage to the daemon with no rewake"
}

test_active_in_marked_secondmate_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/secondmate")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a marked secondmate home must get the same active auto-arm as the main primary"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm in a marked secondmate home"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "secondmate epoch must record outcome=rewake"
  pass "auto-arm: active in a marked secondmate home"
}

test_long_poll_grace_reaches_arm_wrapper() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/long-poll-grace")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" records-grace
  out=$(unset FM_GUARD_GRACE; FM_POLL=900 run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an unverified close without a healthy watcher must still fail closed"
  [ -e "$dir/state/arm-received-grace" ] || fail "arm wrapper never recorded FM_GUARD_GRACE"
  [ "$(cat "$dir/state/arm-received-grace")" = 960 ] || fail "arm wrapper must see the poll-derived grace (900+60), got: $(cat "$dir/state/arm-received-grace")"
  pass "auto-arm: a long FM_POLL with FM_GUARD_GRACE unset reaches fm-watch-arm.sh with the derived grace"
}

# Supervision-host fixture variants, installed per test as
# <dir>/bin/fm-supervision-host.sh. Each run appends its pid to state/host-ran
# and records the environment the hook handed it.
write_host_fixture() {
  local dir=$1 kind=$2
  {
    printf '#!/usr/bin/env bash\n'
    printf 'echo "$$" >> "$FM_HOME/state/host-ran"\n'
    printf 'printf "gen=%%s owner=%%s primary=%%s mode=%%s\\n" "${FM_SUPERVISION_HOST_AUTOARM_GEN:-}" "${FM_SUPERVISION_HOST_OWNER_PID:-}" "${FM_SUPERVISION_HOST_PRIMARY:-}" "${1:-}" > "$FM_HOME/state/host-env"\n'
    case "$kind" in
      boundary)
        printf "printf 'pending:downtime:fixture-generation\\n' > \"\$FM_HOME/state/.watcher-down\"\n"
        printf 'touch "$FM_HOME/state/.last-watcher-beat"\n'
        printf "printf 'supervision-host: cycle boundary - fixture\\n'\n"
        ;;
      handed-back)
        printf "printf 'pending:downtime:fixture-generation\\n' > \"\$FM_HOME/state/.watcher-down\"\n"
        printf 'touch "$FM_HOME/state/.last-watcher-beat"\n'
        printf "printf 'signal: fixture.status\\n'\n"
        printf "printf 'supervision-host: the away session could not take this wake: fixture; this wake is yours\\n'\n"
        ;;
      stood-down)
        printf "printf 'supervision-host stood down: this session no longer owns supervision\\n'\n"
        ;;
      lost-handback|lost-announced-handback)
        local marker=pending
        [ "$kind" = lost-handback ] || marker=announced
        printf "printf '%s:handling:fixture-generation\\\\n' > \"\$FM_HOME/state/.watcher-down\"\\n" "$marker"
        cat <<'SH'
printf 'signal: fixture.status\n'
printf 'supervision-host: branch-outcome: fixture\n'
printf 'supervision-host: watcher downtime could not be restored for the main hand-back\n'
exit 1
SH
        ;;
      benign-refusal)
        cat <<'SH'
printf 'acked:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
printf 'signal: fixture.status\n'
printf 'supervision-host: branch-outcome: fixture\n'
SH
        ;;
      outcome-ended-fleet|boundary-ended-fleet)
        cat <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
rm -f "$FM_HOME/state/task.meta"
SH
        if [ "$kind" = outcome-ended-fleet ]; then
          printf "printf 'supervision-host: branch-outcome: fixture\\\\n'\\n"
        else
          printf "printf 'supervision-host: cycle boundary - fixture\\\\n'\\n"
        fi
        ;;
      handed-back-many)
        cat <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'signal: fixture-%s.status\n' "$i"; done
printf 'supervision-host: the away session could not take this wake: fixture; relay its outcomes\n'
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'supervision-host: outcome %s for demo [routine]: fixture %s\n' "$i" "$i"; done
SH
        ;;
      crash)
        printf 'kill -KILL "$$"\n'
        ;;
    esac
    printf 'exit 0\n'
  } > "$dir/bin/fm-supervision-host.sh"
  chmod +x "$dir/bin/fm-supervision-host.sh"
}

test_host_off_flag_keeps_the_arm() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-flag-off")
  : > "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a home opted out by config/supervision-host-off must still rewake from the arm"
  assert_present "$dir/state/arm-ran" "a home opted out by config/supervision-host-off did not run the arm"
  [ ! -e "$dir/state/host-ran" ] || fail "a home opted out by config/supervision-host-off ran the supervision host"
  assert_contains "$out" "stale: fixture-win actionable" "the arm's reason must still reach the rewake"
  assert_not_contains "$out" "supervision-host" "an opted-out home's rewake must carry no host line"
  pass "auto-arm: config/supervision-host-off keeps the hook on the arm exactly as before"
}

test_host_absent_flag_runs_the_host() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-flag-absent")
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a host cycle boundary on a Claude home without the file must rewake main"
  assert_present "$dir/state/host-ran" "a Claude home without config/supervision-host did not run the supervision host"
  [ ! -e "$dir/state/arm-ran" ] || fail "a Claude home without config/supervision-host ran the plain arm instead of the host"
  assert_contains "$out" "supervision-host: cycle boundary - fixture" "the rewake must carry the host's line"
  [ "$(sed -n 's/^.* primary=\([a-z]*\) .*$/\1/p' "$dir/state/host-env")" = claude ] \
    || fail "the host was not told its primary harness: $(cat "$dir/state/host-env")"
  pass "auto-arm: a Claude home without config/supervision-host runs the host by default"
}

test_host_boundary_rewakes_with_the_host_line() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-boundary")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a host cycle boundary must rewake main"
  assert_contains "$out" "firstmate watcher wake" "the host close must carry the wake banner"
  assert_contains "$out" "supervision-host: cycle boundary - fixture" "the rewake must carry the host's line"
  [ ! -e "$dir/state/arm-ran" ] || fail "an opted-in home ran the plain arm instead of the host"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "a host boundary must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ "$(sed -n 's/^.* mode=//p' "$dir/state/host-env")" = park ] || fail "the host was not run in park mode: $(cat "$dir/state/host-env")"
  [ "$(sed -n 's/^.* primary=\([a-z]*\) .*$/\1/p' "$dir/state/host-env")" = claude ] \
    || fail "the host was not told its primary harness: $(cat "$dir/state/host-env")"
  [ "$(sed -n 's/^gen=\([0-9]*\) .*$/\1/p' "$dir/state/host-env")" = "$(epoch_field "$dir" epoch)" ] \
    || fail "the host was not bound to the hook's generation: $(cat "$dir/state/host-env") vs $(head -n 1 "$dir/state/.claude-autoarm-epoch")"
  [ "$(sed -n 's/^.* owner=\([0-9]*\) .*$/\1/p' "$dir/state/host-env")" = "$(epoch_field "$dir" owner_pid)" ] \
    || fail "the host was not bound to the hook's owner pid: $(cat "$dir/state/host-env")"
  pass "auto-arm: an opted-in home runs the host bound to its generation, and a host line rewakes like a wake"
}

test_host_handback_under_away_record_is_not_a_return() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-handback")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  : > "$dir/state/.afk-contract"
  write_host_fixture "$dir" handed-back
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a wake the host hands back must rewake main"
  assert_contains "$out" "signal: fixture.status" "the handed-back wake must carry its reason line"
  assert_contains "$out" "supervision-host: the away session could not take this wake" "the handed-back wake must say why"
  assert_contains "$out" "not from the captain: it is not a return" "an away-posture handback must say it is not the captain's return"
  pass "auto-arm: a wake the host hands back under the away record says it is automatic supervision, not a return"
}

# Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
# QUIET), so a wake the host hands back beside it carries no away note.
test_host_handback_beside_a_quiet_record_carries_no_away_note() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-handback-quiet")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  FM_HOME="$dir" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
    || fail "fixture: could not record quiet mode"
  write_host_fixture "$dir" handed-back
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a wake the host hands back must rewake main"
  assert_contains "$out" "signal: fixture.status" "the handed-back wake must carry its reason line"
  assert_not_contains "$out" "not a return" "a present captain's rewake must not call itself away-posture supervision"
  pass "auto-arm: a wake the host hands back beside a quiet record carries no away note"
}

test_plain_arm_banner_keeps_its_wake_line_cap() {
  local dir out expected
  dir=$(make_primary_dir "$TMP_ROOT/plain-banner")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable-many
  out=$(run_autoarm "$dir" 2>/dev/null)
  expected=$(
    printf 'firstmate watcher wake - one supervision event needs a handling turn now.\n'
    for i in 1 2 3 4 5 6 7 8; do printf 'stale: fixture-%s actionable\n' "$i"; done
    printf 'Run bin/fm-wake-drain.sh first, handle the wake, then run its exact WAKE_ACK_REQUIRED --ack-through command. Until that post-handling acknowledgement, interruption leaves the wake durable for idempotent re-handling. This Stop hook owns watcher continuity: when the handling turn ends, the next needed cycle arms automatically - do NOT run bin/fm-watch-arm.sh after an ordinary wake.\n'
  )
  [ "$out" = "$expected" ] || fail "the plain-arm rewake banner changed:"$'\n'"$out"
  pass "auto-arm: without the host the rewake banner is unchanged, eight wake lines at most"
}

test_host_handback_carries_every_host_line() {
  local dir out status expected
  dir=$(make_primary_dir "$TMP_ROOT/host-many")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" handed-back-many
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a wake the host hands back must rewake main"
  expected=$(
    printf 'supervision-host: the away session could not take this wake: fixture; relay its outcomes\n'
    for i in 1 2 3 4 5 6 7 8 9 10; do printf 'supervision-host: outcome %s for demo [routine]: fixture %s\n' "$i" "$i"; done
  )
  [ "$(printf '%s\n' "$out" | grep '^supervision-host:')" = "$expected" ] \
    || fail "the rewake must carry every host line in the host's order:"$'\n'"$out"
  [ "$(printf '%s\n' "$out" | grep -c '^signal: ')" -eq 8 ] || fail "the host's wake lines must keep the eight-line cap:"$'\n'"$out"
  assert_contains "$out" "signal: fixture-8.status" "the first eight wake lines must reach the rewake"
  pass "auto-arm: a host handback delivers every host line, while its wake lines keep their cap"
}

test_host_stand_down_is_silent() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-stand-down")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" stood-down
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "a host that stood down must not rewake main"
  [ -z "$out" ] || fail "a host stand-down printed to main: $out"
  [ "$(wc -l < "$dir/state/host-ran" | tr -d ' ')" -eq 1 ] || fail "a host stand-down was retried"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "a host stand-down must record outcome=clean, got: $(epoch_outcome "$dir")"
  pass "auto-arm: a host that stood down closes silently without a retry"
}

# The handled turn that recorded a captain outcome is often the one that cleaned
# up the last task, so the host's branch-outcome hand-back still rewakes main
# after the need vanished, through a paced StopFailure wait too. Any other host
# close whose need vanished still closes quietly.
test_host_branch_outcome_rewakes_after_the_need_vanished() {
  local case_name dir out status payload kind
  for case_name in stop stopfailure boundary; do
    dir=$(make_primary_dir "$TMP_ROOT/host-ended-fleet-$case_name")
    rm -f "$dir/config/supervision-host-off"
    : > "$dir/state/task.meta"
    payload='{"session_id":"sess-autoarm","stop_hook_active":false}'
    kind='outcome-ended-fleet'
    case "$case_name" in
      stopfailure)
        payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"connection_failed","transcript_path":"/tmp/sess.jsonl"}'
        : > "$dir/state/.claude-autoarm-stopfailure-rewake"
        ;;
      boundary) kind='boundary-ended-fleet' ;;
    esac
    write_host_fixture "$dir" "$kind"
    out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=2 run_autoarm "$dir" "$payload" 2>/dev/null); status=$?
    assert_absent "$dir/state/task.meta" "$case_name: fixture: the host left the task in flight"
    if [ "$case_name" = boundary ]; then
      expect_code 0 "$status" "a host boundary after the need vanished must not rewake main"
      [ -z "$out" ] || fail "a host boundary after the need vanished printed to main: $out"
      [ "$(epoch_outcome "$dir")" = clean ] || fail "a host boundary after the need vanished must record outcome=clean, got: $(epoch_outcome "$dir")"
      continue
    fi
    expect_code 2 "$status" "$case_name: a branch-outcome hand-back must rewake main after the need vanished"
    assert_contains "$out" "supervision-host: branch-outcome: fixture" "$case_name: the rewake must carry the hand-back"
    [ "$(epoch_outcome "$dir")" = rewake ] || fail "$case_name: the hand-back must record outcome=rewake, got: $(epoch_outcome "$dir")"
  done
  pass "auto-arm: a branch-outcome hand-back rewakes main after its turn ended the need, and nothing else does"
}

# Main already drained and acknowledged the wake, so the rewake is refused on a
# marker that is no longer downtime: that refusal stays silent and opens no
# failure episode.
test_host_benign_rewake_refusal_opens_no_failure_episode() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-benign-refusal")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" benign-refusal
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "a refused rewake on an acknowledged marker must stay silent"
  assert_not_contains "$out" "auto-arm FAILED" "a benign refusal must not deliver a failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "a benign refusal opened a failure episode"
  [ "$(epoch_outcome "$dir")" != failed ] || fail "a benign refusal must not record outcome=failed"
  pass "auto-arm: a host rewake refused on an acknowledged marker opens no failure episode"
}

# The host handed a wake back but left the marker in handling (pending or
# announced) with no live successor, so no rewake can commit: the hook delivers
# the failure notice once per episode and keeps exiting 2 without repeating it.
assert_host_lost_handback_notifies_once_per_episode() {
  local kind=$1 dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-$kind")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" "$kind"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a lost hand-back must reach main"
  assert_contains "$out" "auto-arm FAILED - the supervision host returned an actionable wake" "a lost hand-back must deliver the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "a lost hand-back did not record its failure episode"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "a lost hand-back must record outcome=failed, got: $(epoch_outcome "$dir")"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a repeated lost hand-back must still reach main"
  assert_not_contains "$out" "auto-arm FAILED" "a repeated lost hand-back must not repeat the failure notice"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] \
    || fail "a repeated lost hand-back must record outcome=failed-suppressed, got: $(epoch_outcome "$dir")"
}

test_host_lost_handback_notifies_once_per_episode() {
  assert_host_lost_handback_notifies_once_per_episode lost-handback
  pass "auto-arm: a lost host hand-back notifies once per failure episode"
}

test_host_lost_announced_handback_notifies_once_per_episode() {
  assert_host_lost_handback_notifies_once_per_episode lost-announced-handback
  pass "auto-arm: a lost host hand-back on an announced marker notifies once per failure episode"
}

test_host_crash_is_retried_then_reported() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-crash")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" crash
  # A live watcher with a fresh beacon would pass the plain arm's benign-close
  # check; a host that died has no owner for such a cycle, so it must not.
  printf 'pending:downtime:fixture-generation\n' > "$dir/state/.watcher-down"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an exhausted host crash must notify"
  [ "$(wc -l < "$dir/state/host-ran" | tr -d ' ')" -eq 2 ] || fail "a crashed host was not retried within the attempt bound"
  assert_contains "$out" "auto-arm FAILED" "an exhausted host crash must deliver the failure notice"
  assert_contains "$out" "The supervision host (docs/supervision-host.md) ran these cycles; its last one exited 137 without a wake." \
    "the failure notice must name the host and its exit"
  pass "auto-arm: a host that died without a close is retried, then reported as a failure"
}

# A model running the hook by hand mid-turn (for example to read its help) is a
# tool process under the lock-owning session with no Stop payload. Any argument
# must print help or refuse before anything is armed, since the host or arm it
# starts would be owned by that short-lived process.
test_arguments_never_arm() {
  local dir arg rc out before after before_contents after_contents status
  dir=$(make_primary_dir "$TMP_ROOT/help-mode")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  # The fake session writes state/.lock itself; everything else must be untouched.
  for arg in --help -h --bogus; do
    before=$(find "$dir/state" -mindepth 1 ! -name .lock | sort)
    before_contents=$(find "$dir/state" -type f ! -name .lock -exec cksum {} + | sort)
    rc=0
    out=$(FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh" "$1" </dev/null 2>"$FM_HOME/help-stderr"
      ' _ "$arg") || rc=$?
    after=$(find "$dir/state" -mindepth 1 ! -name .lock | sort)
    after_contents=$(find "$dir/state" -type f ! -name .lock -exec cksum {} + | sort)
    case "$arg" in
      --bogus)
        expect_code 2 "$rc" "an unknown argument must be refused"
        assert_contains "$(cat "$dir/help-stderr")" "unknown argument: --bogus" "the refusal must name the argument"
        ;;
      *)
        expect_code 0 "$rc" "$arg must exit 0"
        assert_contains "$out" "Usage: fm-claude-stop-autoarm.sh" "$arg must print usage to stdout"
        ;;
    esac
    [ ! -e "$dir/state/host-ran" ] || fail "$arg started the supervision host"
    [ ! -e "$dir/state/arm-ran" ] || fail "$arg ran the arm"
    [ "$before" = "$after" ] || fail "$arg changed state: before=[$before] after=[$after]"
    [ "$before_contents" = "$after_contents" ] || fail "$arg changed state file contents: before=[$before_contents] after=[$after_contents]"
  done
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "the ordinary Stop path must still rewake from the host"
  assert_present "$dir/state/host-ran" "the ordinary Stop path did not run the host in the same home"
  pass "auto-arm: --help, -h, and an unknown argument arm nothing; the Stop path still arms"
}

test_fm_lock_status_still_works_with_shared_lib() {
  local out
  out=$(FM_HOME="$TMP_ROOT/lock-status-home" bash "$ROOT/bin/fm-lock.sh" status 2>&1)
  assert_contains "$out" "lock: free" "fm-lock.sh status must keep working after the session-lock lib extraction"
  pass "fm-lock: shared session-lock lib preserves the status path"
}

test_inert_in_child_worktree
test_inert_without_session_lock
test_reclaims_stale_session_lock_before_arming
test_inert_when_lock_held_by_other_harness
test_inert_when_afk
test_stale_lock_recovery_preserves_afk_and_need_gates
test_resolves_outermost_claude_pid_in_nested_bgspare_chain
test_inert_when_fleet_idle
test_actionable_close_rewakes_with_reason
test_actionable_close_with_live_successor_rewakes_once
test_stopfailure_close_rewakes_paced_per_cooldown
test_turn_failure_stop_off_keeps_every_continuation
test_turn_failure_stop_transient_errors_stop_after_three
test_turn_failure_stop_account_error_reports_once
test_turn_failure_stop_undelivered_resolution_keeps_transient_continuation
test_turn_failure_stop_unreported_parent_keeps_continuation
test_turn_failure_stop_unsaved_count_keeps_continuation
test_turn_failure_stop_unrecorded_blocker_keeps_continuation
test_turn_failure_stop_silences_an_earlier_waiting_hook
test_turn_failure_stop_removed_flag_releases_a_tripped_count
test_turn_failure_stop_tripped_stop_is_not_republished
test_turn_failure_stop_interrupted_report_is_retried
test_turn_failure_stop_existing_count_values_stay_finished
test_turn_failure_stop_runs_after_stale_lock_recovery
test_turn_failure_stop_unreclaimable_lock_keeps_continuation
test_stopfailure_failure_continuations_are_paced
test_stopfailure_paced_rewake_honors_afk_and_need_after_wait
test_attached_cycle_end_starts_handling_successor
test_unconfirmed_handling_successor_still_rewakes
test_failed_close_rewakes_with_failure_banner
test_failed_cycles_notify_once_and_keep_retrying
test_failure_notice_marker_write_refuses_delivery_and_retries
test_unverified_clean_close_exhausts_retries
test_post_alarm_actionable_close_is_suppressed
test_benign_cycle_end_with_live_watcher_is_silent
test_positive_recovery_budget_contention_preserves_episode
test_owner_mutex_contention_preserves_failure_episode_reset
test_arms_for_x_mode_poll_need_without_inflight
test_arms_for_registered_custom_check_without_inflight
test_single_flight_admits_exactly_one_owner
test_term_mid_arm_commits_failure_and_rewakes
test_replacement_retires_interrupted_session_episode
test_reused_identity_with_new_session_retires_interrupted_episode
test_same_session_lock_move_preserves_interrupted_episode
test_missing_lock_interruption_is_silent
test_signal_session_identity_proof
test_abandoned_owner_claim_is_reclaimed_and_rearms
test_abandoned_claim_reclaim_reaps_dead_steal_without_nesting
test_arming_claim_with_fresh_beacon_is_never_reclaimed
test_fresh_arming_claim_with_stale_beacon_is_never_reclaimed
test_claim_not_named_by_the_ledger_is_never_reclaimed
test_pid_reused_arming_claim_is_reclaimed_and_rearms
test_pid_reused_claim_with_no_ledger_is_reclaimed_and_rearms
test_identity_matched_arming_claim_is_never_reclaimed
test_terminal_check_claim_is_never_reclaimed
test_stuck_live_legacy_owner_is_retired_and_reclaimed
test_stopped_legacy_owner_is_reclaimed_with_term_pending
test_open_generation_claim_defers_without_any_lock
test_stuck_generation_claim_is_superseded_and_rearms
test_orphaned_claim_from_dead_session_is_superseded_by_replacement
test_resumed_same_id_session_supersedes_the_orphan
test_claim_without_numeric_session_lock_is_not_open
test_recycled_bridge_claim_stays_open_on_session_id_match
test_identityless_ledger_never_defers
test_superseded_owner_never_reinvokes_the_arm
test_superseded_owner_goes_silent_and_never_double_translates
test_open_claim_from_an_earlier_session_is_superseded
test_need_vanished_mid_cycle_closes_quietly
test_afk_mid_cycle_suppresses_rewake
test_active_in_marked_secondmate_home
test_long_poll_grace_reaches_arm_wrapper
test_host_off_flag_keeps_the_arm
test_host_absent_flag_runs_the_host
test_host_boundary_rewakes_with_the_host_line
test_host_handback_under_away_record_is_not_a_return
test_host_handback_beside_a_quiet_record_carries_no_away_note
test_plain_arm_banner_keeps_its_wake_line_cap
test_host_handback_carries_every_host_line
test_host_stand_down_is_silent
test_host_branch_outcome_rewakes_after_the_need_vanished
test_host_benign_rewake_refusal_opens_no_failure_episode
test_host_lost_handback_notifies_once_per_episode
test_host_lost_announced_handback_notifies_once_per_episode
test_host_crash_is_retried_then_reported
test_arguments_never_arm
test_fm_lock_status_still_works_with_shared_lib
test_stands_down_only_on_pi_code_transcript_path
