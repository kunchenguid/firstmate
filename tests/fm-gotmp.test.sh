#!/usr/bin/env bash
# Behavior tests for per-task GOTMPDIR support (fm-gotmp).
#
# fm-spawn gives workers a private home/state/scratch/<id>/ root, with Go temp at
# gotmp/, exports GOTMPDIR into the crewmate pane, and records tasktmp= in the task's
# meta. fm-teardown reads tasktmp= and removes the whole root on cleanup.
#
# These tests exercise fm-teardown directly as a subprocess against a fake FM_HOME/FM_ROOT
# built so the real script resolves into it, with stub helper scripts.
# The isolated fm-spawn subprocess in fm-kimi-harness.test.sh covers temp-root creation,
# metadata publication, and the pane environment export.
set -u

# This suite does not source tests/lib.sh, so exempt its teardown subprocess from
# the gate-lifecycle refusal (bin/fm-gate-refuse-lib.sh) the way lib.sh does for
# the rest of the suite: the no-mistakes gate runs this suite from a gate worktree,
# which the guard would otherwise refuse.
export FM_GATE_REFUSE_BYPASS=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEARDOWN="$ROOT/bin/fm-teardown.sh"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

TMP_ROOT=

cleanup() {
  if [ -n "${TMP_ROOT:-}" ]; then
    rm -rf "$TMP_ROOT"
  fi
}
trap cleanup EXIT

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-gotmp-tests.XXXXXX")

# Build a fake FM_HOME/FM_ROOT so the real fm-teardown.sh (symlinked in) resolves
# state and helper scripts inside it. Stub the helper scripts fm-teardown calls so no
# live tmux/treehouse/fleet state is touched. A nonexistent worktree path makes both
# `if [ -d "$WT" ]` guards skip, so teardown runs straight to the cleanup + state rm.
make_fake_root() {
  local id=$1 tasktmp=$2
  local fake="$TMP_ROOT/$id"
  mkdir -p "$fake/bin/backends" "$fake/state" "$fake/data"
  # Symlink the REAL teardown so the test exercises actual code, not a copy.
  ln -s "$TEARDOWN" "$fake/bin/fm-teardown.sh"
  # fm-backend.sh is real, while its adapter is stubbed so this temp-cleanup
  # test cannot depend on or mutate a host tmux server. Teardown still refuses
  # unless every sibling the real tmux adapter sources is present.
  ln -s "$ROOT/bin/fm-backend.sh" "$fake/bin/fm-backend.sh"
  cat > "$fake/bin/backends/tmux.sh" <<'SH'
fm_backend_tmux_kill() { return 0; }
SH
  ln -s "$ROOT/bin/fm-tmux-lib.sh" "$fake/bin/fm-tmux-lib.sh"
  ln -s "$ROOT/bin/fm-hermes-process-lib.sh" "$fake/bin/fm-hermes-process-lib.sh"
  ln -s "$ROOT/bin/fm-session-lock-lib.sh" "$fake/bin/fm-session-lock-lib.sh"
  ln -s "$ROOT/bin/fm-omp-process-lib.sh" "$fake/bin/fm-omp-process-lib.sh"
  ln -s "$ROOT/bin/fm-agent-process-lib.sh" "$fake/bin/fm-agent-process-lib.sh"
  ln -s "$ROOT/bin/fm-gemini-lib.sh" "$fake/bin/fm-gemini-lib.sh"
  ln -s "$ROOT/bin/fm-cursor-lib.sh" "$fake/bin/fm-cursor-lib.sh"
  ln -s "$ROOT/bin/fm-composer-lib.sh" "$fake/bin/fm-composer-lib.sh"
  ln -s "$ROOT/bin/fm-nm-run-lib.sh" "$fake/bin/fm-nm-run-lib.sh"
  # fm-lock-lib.sh: teardown sources it for the shared lock-staleness proof.
  ln -s "$ROOT/bin/fm-lock-lib.sh" "$fake/bin/fm-lock-lib.sh"
  # fm-lease-lib.sh: teardown sources it for the supervision lease guard.
  ln -s "$ROOT/bin/fm-lease-lib.sh" "$fake/bin/fm-lease-lib.sh"
  # Lifecycle serialization, status presentation retirement, and shared adapter
  # ownership are sourced by teardown.
  ln -s "$ROOT/bin/fm-control-lib.sh" "$fake/bin/fm-control-lib.sh"
  ln -s "$ROOT/bin/fm-classify-lib.sh" "$fake/bin/fm-classify-lib.sh"
  # fm-timeout-lib.sh: the shared hard bound fm-classify-lib.sh sources for the
  # wedge detector's bounded worktree write probe.
  ln -s "$ROOT/bin/fm-timeout-lib.sh" "$fake/bin/fm-timeout-lib.sh"
  ln -s "$ROOT/bin/fm-wake-lib.sh" "$fake/bin/fm-wake-lib.sh"
  ln -s "$ROOT/bin/fm-path-lib.sh" "$fake/bin/fm-path-lib.sh"
  ln -s "$ROOT/bin/fm-task-scratch-lib.sh" "$fake/bin/fm-task-scratch-lib.sh"
  # fm-gate-refuse-lib.sh: teardown sources it before any fleet mutation.
  ln -s "$ROOT/bin/fm-gate-refuse-lib.sh" "$fake/bin/fm-gate-refuse-lib.sh"
  # fm-pr-lib.sh: teardown uses its canonical task-ID validator for poll cleanup.
  ln -s "$ROOT/bin/fm-pr-lib.sh" "$fake/bin/fm-pr-lib.sh"
  # fm-dod-lib.sh (and the fm-brief-heading-lib.sh and fm-external-review-lib.sh
  # it sources from its own directory): teardown sources it for the shared
  # bounded remote-ref refresh before its landed-work check.
  ln -s "$ROOT/bin/fm-dod-lib.sh" "$fake/bin/fm-dod-lib.sh"
  ln -s "$ROOT/bin/fm-brief-heading-lib.sh" "$fake/bin/fm-brief-heading-lib.sh"
  ln -s "$ROOT/bin/fm-external-review-lib.sh" "$fake/bin/fm-external-review-lib.sh"
  # fm-public-followup-lib.sh (and the fm-x-lib.sh and fm-env-lib.sh it
  # sources): teardown sources it for the relay-activation gate on the
  # promised-public-reply check. None does anything in this fixture, which has
  # no .env, but all three are real siblings teardown now requires.
  ln -s "$ROOT/bin/fm-public-followup-lib.sh" "$fake/bin/fm-public-followup-lib.sh"
  ln -s "$ROOT/bin/fm-x-lib.sh" "$fake/bin/fm-x-lib.sh"
  ln -s "$ROOT/bin/fm-env-lib.sh" "$fake/bin/fm-env-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-registry-lib.sh" "$fake/bin/fm-secondmate-registry-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-parent-lib.sh" "$fake/bin/fm-secondmate-parent-lib.sh"
  # Receiver-wake retirement sources the pending-reply library, which in turn
  # requires the marker helper even for this ordinary-task teardown fixture.
  ln -s "$ROOT/bin/fm-pending-reply-lib.sh" "$fake/bin/fm-pending-reply-lib.sh"
  ln -s "$ROOT/bin/fm-marker-lib.sh" "$fake/bin/fm-marker-lib.sh"
  ln -s "$ROOT/bin/fm-operational-input.sh" "$fake/bin/fm-operational-input.sh"
  # Ordinary teardown reports any final ledger outcome before removing records.
  ln -s "$ROOT/bin/fm-inactive-reconcile.sh" "$fake/bin/fm-inactive-reconcile.sh"
  ln -s "$ROOT/bin/fm-parent-channel-lib.sh" "$fake/bin/fm-parent-channel-lib.sh"
  # fm-guard.sh: stub (teardown calls it with `|| true`).
  cat > "$fake/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-guard.sh"
  # fm-fleet-sync.sh: stub (called for non-scout/non-local-only teardowns).
  cat > "$fake/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-fleet-sync.sh"
  # fm-tasks-axi-lib.sh: stub (teardown sources it). Report no backend so the
  # fused backlog close is skipped and the follow-up echo takes the plain-message
  # path; there is no tasks-axi and no backlog in this fixture.
  cat > "$fake/bin/fm-tasks-axi-lib.sh" <<'SH'
FM_TASKS_AXI_MIN=0.2.6
fm_tasks_axi_backend() { printf 'markdown\n'; }
fm_tasks_axi_backend_available() { return 1; }
fm_tasks_axi_compatible() { return 1; }
fm_backlog_backend_manual() { return 1; }
SH
  ln -s "$ROOT/bin/fm-backlog-transition-lib.sh" "$fake/bin/fm-backlog-transition-lib.sh"
  # Meta with a nonexistent worktree so the dirty/treehouse blocks skip.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-worktree-$id
project=$TMP_ROOT/nonexistent-project-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
tasktmp=$tasktmp
META
  printf '%s' "$fake"
}

# --- fm-teardown side (real subprocess) ---

test_teardown_removes_tasktmp_dir() {
  local id=td-rm-z2 task_tmp fake
  task_tmp="$TMP_ROOT/$id/state/scratch/$id"
  mkdir -p "$task_tmp/gotmp"
  chmod 700 "$task_tmp"
  printf 'leftover\n' > "$task_tmp/gotmp/build-artifact"
  fake=$(make_fake_root "$id" "$task_tmp")
  git init -q "$fake" || fail "could not initialize the Firstmate home checkout"
  # Sanity: dir + contents exist before teardown.
  [ -d "$task_tmp/gotmp" ] || fail "precondition: gotmp missing before teardown"
  # Run the REAL teardown against the fake root.
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero with a valid tasktmp"
  [ ! -e "$task_tmp" ] \
    || fail "teardown did not remove the tasktmp dir ($task_tmp still exists)"
  pass "fm-teardown removes the dir pointed to by tasktmp= in meta"
}

test_teardown_skips_gracefully_without_tasktmp() {
  # Backward compat: a meta from a pre-fix task has no tasktmp= line. Teardown must
  # not error and must not remove anything.
  local id=td-absent-z3
  local fake="$TMP_ROOT/$id-root"
  mkdir -p "$fake/bin/backends" "$fake/state" "$fake/data"
  ln -s "$TEARDOWN" "$fake/bin/fm-teardown.sh"
  ln -s "$ROOT/bin/fm-backend.sh" "$fake/bin/fm-backend.sh"
  cat > "$fake/bin/backends/tmux.sh" <<'SH'
fm_backend_tmux_kill() { return 0; }
SH
  ln -s "$ROOT/bin/fm-tmux-lib.sh" "$fake/bin/fm-tmux-lib.sh"
  ln -s "$ROOT/bin/fm-hermes-process-lib.sh" "$fake/bin/fm-hermes-process-lib.sh"
  ln -s "$ROOT/bin/fm-session-lock-lib.sh" "$fake/bin/fm-session-lock-lib.sh"
  ln -s "$ROOT/bin/fm-omp-process-lib.sh" "$fake/bin/fm-omp-process-lib.sh"
  ln -s "$ROOT/bin/fm-agent-process-lib.sh" "$fake/bin/fm-agent-process-lib.sh"
  ln -s "$ROOT/bin/fm-gemini-lib.sh" "$fake/bin/fm-gemini-lib.sh"
  ln -s "$ROOT/bin/fm-cursor-lib.sh" "$fake/bin/fm-cursor-lib.sh"
  ln -s "$ROOT/bin/fm-composer-lib.sh" "$fake/bin/fm-composer-lib.sh"
  ln -s "$ROOT/bin/fm-nm-run-lib.sh" "$fake/bin/fm-nm-run-lib.sh"
  ln -s "$ROOT/bin/fm-lock-lib.sh" "$fake/bin/fm-lock-lib.sh"
  # fm-lease-lib.sh: teardown sources it for the supervision lease guard.
  ln -s "$ROOT/bin/fm-lease-lib.sh" "$fake/bin/fm-lease-lib.sh"
  ln -s "$ROOT/bin/fm-control-lib.sh" "$fake/bin/fm-control-lib.sh"
  ln -s "$ROOT/bin/fm-classify-lib.sh" "$fake/bin/fm-classify-lib.sh"
  # fm-timeout-lib.sh: the shared hard bound fm-classify-lib.sh sources for the
  # wedge detector's bounded worktree write probe.
  ln -s "$ROOT/bin/fm-timeout-lib.sh" "$fake/bin/fm-timeout-lib.sh"
  ln -s "$ROOT/bin/fm-wake-lib.sh" "$fake/bin/fm-wake-lib.sh"
  ln -s "$ROOT/bin/fm-path-lib.sh" "$fake/bin/fm-path-lib.sh"
  ln -s "$ROOT/bin/fm-task-scratch-lib.sh" "$fake/bin/fm-task-scratch-lib.sh"
  # fm-gate-refuse-lib.sh: teardown sources it before any fleet mutation.
  ln -s "$ROOT/bin/fm-gate-refuse-lib.sh" "$fake/bin/fm-gate-refuse-lib.sh"
  # fm-pr-lib.sh: teardown uses its canonical task-ID validator for poll cleanup.
  ln -s "$ROOT/bin/fm-pr-lib.sh" "$fake/bin/fm-pr-lib.sh"
  # fm-dod-lib.sh (and the fm-brief-heading-lib.sh and fm-external-review-lib.sh
  # it sources from its own directory): teardown sources it for the shared
  # bounded remote-ref refresh before its landed-work check.
  ln -s "$ROOT/bin/fm-dod-lib.sh" "$fake/bin/fm-dod-lib.sh"
  ln -s "$ROOT/bin/fm-brief-heading-lib.sh" "$fake/bin/fm-brief-heading-lib.sh"
  ln -s "$ROOT/bin/fm-external-review-lib.sh" "$fake/bin/fm-external-review-lib.sh"
  # fm-public-followup-lib.sh (and the fm-x-lib.sh and fm-env-lib.sh it
  # sources): teardown sources it for the relay-activation gate on the
  # promised-public-reply check. None does anything in this fixture, which has
  # no .env, but all three are real siblings teardown now requires.
  ln -s "$ROOT/bin/fm-public-followup-lib.sh" "$fake/bin/fm-public-followup-lib.sh"
  ln -s "$ROOT/bin/fm-x-lib.sh" "$fake/bin/fm-x-lib.sh"
  ln -s "$ROOT/bin/fm-env-lib.sh" "$fake/bin/fm-env-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-registry-lib.sh" "$fake/bin/fm-secondmate-registry-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-parent-lib.sh" "$fake/bin/fm-secondmate-parent-lib.sh"
  ln -s "$ROOT/bin/fm-pending-reply-lib.sh" "$fake/bin/fm-pending-reply-lib.sh"
  ln -s "$ROOT/bin/fm-marker-lib.sh" "$fake/bin/fm-marker-lib.sh"
  ln -s "$ROOT/bin/fm-operational-input.sh" "$fake/bin/fm-operational-input.sh"
  ln -s "$ROOT/bin/fm-inactive-reconcile.sh" "$fake/bin/fm-inactive-reconcile.sh"
  ln -s "$ROOT/bin/fm-parent-channel-lib.sh" "$fake/bin/fm-parent-channel-lib.sh"
  cat > "$fake/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-guard.sh"
  cat > "$fake/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-fleet-sync.sh"
  cat > "$fake/bin/fm-tasks-axi-lib.sh" <<'SH'
FM_TASKS_AXI_MIN=0.2.6
fm_tasks_axi_backend() { printf 'markdown\n'; }
fm_tasks_axi_backend_available() { return 1; }
fm_tasks_axi_compatible() { return 1; }
fm_backlog_backend_manual() { return 1; }
SH
  ln -s "$ROOT/bin/fm-backlog-transition-lib.sh" "$fake/bin/fm-backlog-transition-lib.sh"
  # No tasktmp= line at all.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-wt-$id
project=$TMP_ROOT/nonexistent-proj-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
META
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp= was absent"
  pass "fm-teardown skips gracefully when tasktmp= is absent (backward compat)"
}

test_teardown_skips_gracefully_when_dir_missing() {
  # tasktmp= points to a path that does not exist. Teardown must not error.
  local id=td-missing-z4
  local task_tmp="$TMP_ROOT/never-created-fm-$id"
  # Intentionally do NOT create $task_tmp.
  [ ! -e "$task_tmp" ] || fail "precondition: task_tmp should not exist yet"
  local fake
  fake=$(make_fake_root "$id" "$task_tmp")
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp dir was missing"
  [ ! -e "$task_tmp" ] || fail "teardown created/left the tasktmp dir unexpectedly"
  pass "fm-teardown skips gracefully when tasktmp= points to a nonexistent dir"
}

# Real descriptor/cwd holders must survive scratch retirement; the test owns
# their lifetime and cleans them itself after checking both the folder and log.
test_teardown_keeps_busy_scratch() {
  local mode=$1 encoding=${2:-plain} id fake task_tmp holder out rc reason='in use'
  local parent=$TMP_ROOT
  id="td-busy-$mode-$encoding"
  if [ "$encoding" = escaped ]; then
    parent="$TMP_ROOT/"$'\303\251quipe'
    mkdir -p "$parent"
    reason='cannot prove unused'
  fi
  task_tmp="$parent/$id-scratch"
  mkdir -m 700 "$task_tmp"
  printf 'keep\n' >"$task_tmp/evidence"
  fake=$(make_fake_root "$id" "$task_tmp")
  if [ "$mode" = cwd ]; then
    ( cd "$task_tmp" && exec sleep 60 ) &
  else
    sleep 60 3<"$task_tmp/evidence" &
  fi
  holder=$!
  sleep 0.2
  rc=0
  out=$(LC_ALL=C FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" 2>&1) || rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  [ "$rc" = 0 ] || fail "busy $mode: teardown failed: $out"
  [ -f "$task_tmp/evidence" ] || fail "busy $mode: scratch was removed"
  case "$out" in *"keeping scratch"*"$reason"*) ;; *) fail "busy $mode: missing keep report: $out" ;; esac
  grep -q "kept .*$reason" "$fake/data/$id/scratch-cleanup.log" || fail "busy $mode: keep not recorded"
  pass "scratch with a live $mode holder is kept and reported ($encoding path)"
}

test_teardown_legacy_scratch() {
  local id fake task_tmp
  id="td-legacy-$$"
  task_tmp="/tmp/fm-$id"
  mkdir -m 700 "$task_tmp"
  fake=$(make_fake_root "$id" "$task_tmp")
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >"$fake/out" 2>&1 || fail "legacy cleanup failed"
  [ ! -e "$task_tmp" ] || fail "legacy scratch survived"
  grep -q "removed $task_tmp" "$fake/data/$id/scratch-cleanup.log" || fail "legacy removal not recorded"
  pass "legacy recorded /tmp task scratch is retired"
}

test_teardown_keeps_protected_scratch() {
  local protected=$1 id fake alias
  id="td-protected-${protected%%/*}"
  fake="$TMP_ROOT/$id"
  alias="$fake-alias"
  fake=$(make_fake_root "$id" "$alias/$protected")
  ln -s "$fake" "$alias"
  mkdir -p "$fake/${protected%/*}"
  mkdir -m 700 "$fake/$protected"
  if [ "$protected" = sibling/fixtures ]; then
    git init -q "$fake/sibling" || fail "could not initialize sibling checkout"
  fi
  printf 'keep\n' >"$fake/$protected/evidence"
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >"$fake/out" 2>&1 || fail "protected scratch teardown failed"
  [ -f "$fake/$protected/evidence" ] || fail "teardown removed protected $protected"
  grep -q 'kept .*unsafe scratch boundary' "$fake/data/$id/scratch-cleanup.log" || fail "protected scratch preservation not recorded"
  pass "teardown preserves recorded scratch aliases into $protected"
}

test_retirement_keeps_metadata_lock() {
  local id=td-retirement-lock fake task_tmp
  task_tmp="$TMP_ROOT/$id-scratch"
  mkdir -m 700 "$task_tmp"
  fake=$(make_fake_root "$id" "$task_tmp")
  mkdir "$fake/fakebin"
  cat >"$fake/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
meta="$FM_HOME/state/$FM_TEST_TASK.meta"
[ ! -e "$meta" ] && [ ! -L "$meta" ] || exit 1
. "$FM_HOME/bin/fm-wake-lib.sh"
lock=$(fm_meta_lock_path "$meta") || exit 1
printf 'attempted\n' >"$FM_HOME/lock-probe" || exit 1
if fm_lock_try_acquire "$lock"; then
  fm_lock_release "$lock"
  exit 1
fi
fm_lock_holder_alive "$lock" "$FM_LOCK_HELD_PID" || exit 1
printf 'refused\n' >>"$FM_HOME/lock-probe" || exit 1
printf 'p%s\nn%s\n' "$$" "$FM_HOME"
SH
  chmod +x "$fake/fakebin/lsof"
  PATH="$fake/fakebin:$PATH" FM_HOME="$fake" FM_TEST_TASK="$id" \
    bash "$fake/bin/fm-teardown.sh" "$id" >"$fake/out" 2>&1 || fail "retirement lock teardown failed"
  [ -f "$fake/lock-probe" ] && [ "$(cat "$fake/lock-probe")" = $'attempted\nrefused' ] \
    || fail "a replacement did not attempt and get refused the metadata lock during scratch retirement: $(cat "$fake/out")"
  [ ! -d "$task_tmp" ] || fail "scratch was not retired after the competing attempt"
  pass "teardown keeps the metadata lock through scratch retirement"
}

test_teardown_keeps_unsafe_scratch() {
  local id=td-unsafe fake target task_tmp
  target="$TMP_ROOT/protected-target"
  task_tmp="$TMP_ROOT/unsafe-link"
  mkdir -m 700 "$target"
  printf 'protected\n' >"$target/evidence"
  ln -s "$target" "$task_tmp"
  fake=$(make_fake_root "$id" "$task_tmp")
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >"$fake/out" 2>&1 || fail "unsafe scratch teardown failed"
  [ -L "$task_tmp" ] && [ -f "$target/evidence" ] || fail "unsafe symlink was followed or removed"
  grep -q 'kept .*unsafe' "$fake/data/$id/scratch-cleanup.log" || fail "unsafe preservation not recorded"
  pass "teardown preserves a scratch symlink and its target"
}

test_teardown_keeps_uninspectable_scratch() {
  local id=td-scan-failed fake task_tmp
  task_tmp="$TMP_ROOT/scan-failed-scratch"
  mkdir -m 700 "$task_tmp"
  fake=$(make_fake_root "$id" "$task_tmp")
  mkdir "$fake/fakebin"
  printf '#!/usr/bin/env bash\nexit 1\n' >"$fake/fakebin/lsof"
  chmod +x "$fake/fakebin/lsof"
  PATH="$fake/fakebin:$PATH" FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >"$fake/out" 2>&1 || fail "failed-scan teardown failed"
  [ -d "$task_tmp" ] || fail "scratch removed without a successful inspection"
  grep -q 'kept .*cannot prove unused' "$fake/data/$id/scratch-cleanup.log" || fail "failed scan was not recorded"
  pass "scratch survives a failed process inspection"
}

test_scratch_failure_preserves_teardown_success() {
  local id=td-remove-failed fake task_tmp real_rm
  task_tmp="$TMP_ROOT/remove-failed-scratch"
  mkdir -m 700 "$task_tmp"
  fake=$(make_fake_root "$id" "$task_tmp")
  real_rm=$(command -v rm)
  mkdir "$fake/fakebin"
  cat >"$fake/fakebin/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  [ "$arg" != "$FM_FAIL_SCRATCH" ] || exit 1
done
exec "$FM_REAL_RM" "$@"
SH
  chmod +x "$fake/fakebin/rm"
  PATH="$fake/fakebin:$PATH" FM_FAIL_SCRATCH="$(cd "$task_tmp" && pwd -P)" FM_REAL_RM="$real_rm" \
    FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >"$fake/out" 2>&1 || fail "scratch error replaced teardown success"
  [ -d "$task_tmp" ] || fail "failed removal unexpectedly removed scratch"
  [ ! -e "$fake/state/$id.meta" ] || fail "scratch error retained a completed task record"
  grep -q 'kept .*removal failed' "$fake/data/$id/scratch-cleanup.log" || fail "removal failure not recorded"
  grep -q "preserving teardown's successful verdict" "$fake/out" || fail "scratch error was not reported"
  pass "scratch removal failure is recorded without changing successful teardown's exit"
}

test_teardown_removes_tasktmp_dir
test_teardown_skips_gracefully_without_tasktmp
test_teardown_skips_gracefully_when_dir_missing

test_teardown_keeps_busy_scratch cwd
test_teardown_keeps_busy_scratch descriptor
test_teardown_keeps_busy_scratch cwd escaped
test_teardown_keeps_busy_scratch descriptor escaped
test_teardown_legacy_scratch
test_teardown_keeps_protected_scratch projects/sibling/src
test_teardown_keeps_protected_scratch data/task
test_teardown_keeps_protected_scratch sibling/fixtures
test_retirement_keeps_metadata_lock
test_teardown_keeps_unsafe_scratch

test_teardown_keeps_uninspectable_scratch

test_scratch_failure_preserves_teardown_success
