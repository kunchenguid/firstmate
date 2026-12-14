#!/usr/bin/env bash
# tests/fm-pr-resync.test.sh - behavioral tests for bin/fm-pr-resync.sh, the
# published-head resync owner. Each case builds a real bare origin and reproduces
# the pipeline shape: the published branch is rebased onto a moved main, extended
# by a review fix and published with lease, while the task's local branch still
# holds the pre-rebase commit. A `no-mistakes` stand-in on PATH replays branch
# custody verdict shapes recorded from no-mistakes v1.84.0 (blocked_diverged then
# synchronized after the reset; pipeline_owned recover_custody; the terminal-run
# blocked_recover_manual_reconciliation, bind-only archive binding, bound-archive
# keep-local recovery and custody_returned/gate_ready sequence). Races are driven
# by stand-in side effects or a reference-transaction hook, never by timing.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

OWNER=${FM_PR_RESYNC_UNDER_TEST:-$ROOT/bin/fm-pr-resync.sh}
TMP_ROOT=$(fm_test_tmproot fm-pr-resync-tests)
fm_git_identity
B=fm/t-resync
TASK=t1

STUB_BIN=$TMP_ROOT/stub-bin
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/no-mistakes" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$NM_STUB/count" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$NM_STUB/count"
printf '%s\n' "$*" >> "$NM_STUB/calls"
[ -f "$NM_STUB/resp.$n" ] || { echo "stub: no response $n for: $*" >&2; exit 97; }
. "$NM_STUB/resp.$n"
EOF
chmod +x "$STUB_BIN/no-mistakes"

REAL_GIT=$(command -v git)
export REAL_GIT
cat > "$STUB_BIN/git" <<'SH'
#!/usr/bin/env bash
op=$1
[ "$op" != -C ] || op=$3
if [ "${GIT_CAPTURE_FAIL:-0}" = 1 ] && [ "$op" = rev-parse ]; then
  case "$*" in *' --verify HEAD') exit 1 ;; esac
fi
if [ "$op" = read-tree ] && [ -n "${GIT_READ_TREE_WRITER_SHA:-}" ]; then
  "$REAL_GIT" -C "$GIT_READ_TREE_WT" update-ref "refs/heads/$GIT_READ_TREE_BRANCH" "$GIT_READ_TREE_WRITER_SHA"
  exit 1
fi
if [ -n "${GIT_NETWORK_CALLS:-}" ]; then
  case "$op" in
    fetch|ls-remote)
      n=$(( $(cat "$GIT_NETWORK_CALLS" 2>/dev/null || echo 0) + 1 ))
      echo "$n" > "$GIT_NETWORK_CALLS"
      if [ "$n" = "${GIT_NETWORK_HANG_AT:-0}" ]; then
        printf '%s:%s\n' "$op" "$n" > "$GIT_NETWORK_CALLS.hung"
        sleep 30 &
        child=$!
        printf '%s\n' "$child" > "$GIT_NETWORK_CALLS.child"
        trap 'wait "$child" 2>/dev/null; exit 124' TERM
        wait "$child"
        exit $?
      fi
      if [ "$n" = "${GIT_NETWORK_COMMIT_AT:-0}" ]; then
        "$REAL_GIT" -C "$GIT_NETWORK_WT" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm concurrent
        "$REAL_GIT" -C "$GIT_NETWORK_WT" rev-parse HEAD > "$GIT_NETWORK_WT/../concurrent-head"
      fi
      ;;
  esac
fi
exec "$REAL_GIT" "$@"
SH
chmod +x "$STUB_BIN/git"

cm() {  # <repo> <file>: commit one new file
  printf '%s\n' "$2" > "$1/$2"
  git -C "$1" add "$2"
  git -C "$1" commit -qm "$2"
}

fixture() {  # <name>: origin publishes $B at A; repo's worktree WT holds $B at A
  D=$TMP_ROOT/$1
  fm_git_init_commit "$D/seed"
  git clone -q --bare "$D/seed" "$D/origin.git"
  git clone -q "$D/origin.git" "$D/pipe"
  git -C "$D/pipe" switch -q -c "$B"
  cm "$D/pipe" a
  git -C "$D/pipe" push -q origin "$B"
  git clone -q "$D/origin.git" "$D/repo"
  git -C "$D/repo" worktree add -q "$D/wt" "$B"
  mkdir -p "$D/nm" "$D/hooks"
  WT=$D/wt
  A=$(ref "refs/heads/$B")
  PUB=$A
}

rebase_publish() {  # the pipeline rebases $B onto a moved main, adds a review fix, publishes with lease
  local old
  old=$(git -C "$D/pipe" rev-parse "$B")
  git -C "$D/pipe" switch -q main
  cm "$D/pipe" m2
  git -C "$D/pipe" push -q origin main
  git -C "$D/pipe" switch -q "$B"
  git -C "$D/pipe" rebase -q main
  cm "$D/pipe" fix
  git -C "$D/pipe" push -q --force-with-lease="$B:$old" origin "$B"
  PUB=$(git -C "$D/origin.git" rev-parse "$B")
}

race_commit() {  # prepare (unpublished) one more pipeline commit on $B
  cm "$D/pipe" race
}

race_hook() {  # <ref>: when <ref> is updated in the task repo, publish the race commit once
  cat > "$D/hooks/reference-transaction" <<EOF
#!/usr/bin/env bash
[ "\$1" = committed ] || exit 0
grep -q " $1\$" || exit 0
[ -e "$D/hooks/fired" ] && exit 0
: > "$D/hooks/fired"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX
git -C "$D/pipe" push -q origin "$B"
EOF
  chmod +x "$D/hooks/reference-transaction"
}

gate() {  # give the task repo a no-mistakes gate remote
  git clone -q --bare "$D/origin.git" "$D/gate.git"
  git -C "$D/gate.git" config uploadpack.allowAnySHA1InWant true
  git -C "$D/repo" remote add no-mistakes "$D/gate.git"
}

resp() {  # <n> <rc> <text> [side-effect shell]: the stand-in's nth answer
  { [ -z "${4:-}" ] || printf '%s\n' "$4"
    printf "cat <<'TOON'\n%s\nTOON\nexit %s\n" "$3" "$2"
  } > "$D/nm/resp.$1"
}

bs() {  # <state> <safety> <code> <command> [run] [current_head] [extra]: v1.84.0 branch_sync shape
  printf 'branch_sync:\n  state: %s\n  changed: false\n  pipeline:\n    run: "%s"\n    status: cancelled\n    current_head: "%s"\n  relation: diverged\n  safety: %s\n%s  next_action:\n    code: %s\n    command: %s\n' \
    "$1" "${5:-}" "${6:-}" "$2" "${7:+$7$'\n'}" "$3" "$4"
}

recov() {  # <required> <preserved> <archive_ref> <proof>
  printf '  recovery:\n    source: bound_archive\n    required_head: %s\n    preserved_head: "%s"\n    archive_ref: %s\n    keep_local: true\n    proof: %s\n' "$@"
}

DIVERGED=$(bs diverged blocked_diverged inspect_and_reconcile_manually 'git log --oneline --left-right HEAD...x' 01RUN)
SYNCED=$(bs synchronized synchronized run_pipeline 'no-mistakes axi run' 01RUN)
ACTIVE=$(bs pipeline_owned pipeline_owned_active continue_active_run 'no-mistakes axi run' 01RUN)
RETURNED=$(bs custody_returned gate_ready run_pipeline 'no-mistakes axi run' 01RUN)

ref() { git -C "$WT" rev-parse -q --verify "$1" 2>/dev/null; }
archives() { git -C "$WT" for-each-ref --format='%(refname)' refs/heads/archive; }
calls() { cat "$D/nm/calls" 2>/dev/null; }
run_owner() {  # [branch] [--check]
  local branch=${1:-$B}
  [ "$#" -eq 0 ] || shift
  # The owner's git sees only this case's hooks, whatever hooks path the caller pins.
  OUT=$(PATH="$STUB_BIN:$PATH" NM_STUB="$D/nm" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath \
    GIT_CONFIG_VALUE_0="${RESYNC_TEST_HOOKS:-$D/hooks}" bash "$OWNER" "$TASK" "$WT" "$branch" "$@" 2>&1)
  RC=$?
  LAST=$(printf '%s\n' "$OUT" | tail -1)
}
no_transport_child() {
  local pid state
  pid=$(cat "$1.child")
  state=$(ps -p "$pid" -o stat= 2>/dev/null | tr -d '[:space:]')
  # A zombie has exited; the transport cannot keep running after refusal.
  case "$state" in ''|Z*) ;; *) fail "network timeout left transport child $pid running ($state)" ;; esac
}
pre() { printf 'refs/heads/archive/%s-pre-rebase-%.8s' "$TASK" "$1"; }

# --- git step without a gate ---------------------------------------------------

fixture diverged; rebase_publish; run_owner
expect_code 0 "$RC" "diverged: exit"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "diverged: branch advanced to the published head"
assert_equals "$A" "$(ref "$(pre "$A")")" "diverged: stale pre-rebase head archived"
assert_equals "fm-pr-resync: result=archived-advanced archive=$(pre "$A") custody=none head=$PUB" "$LAST" "diverged: result line"
assert_equals "" "$(calls)" "diverged without a gate: no no-mistakes call"
pass "diverged stale local branch is archived and advanced to the pipeline-rebased published head"

fixture behind; cm "$D/pipe" fix; git -C "$D/pipe" push -q origin "$B"; PUB=$(git -C "$D/origin.git" rev-parse "$B"); run_owner
expect_code 0 "$RC" "behind: exit"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "behind: advanced"
assert_equals "" "$(archives)" "behind: no archive"
assert_contains "$LAST" "result=advanced archive=- custody=none" "behind: result line"
pass "behind branch advances without an archive"

fixture behind-refuse-flag; cm "$D/pipe" fix; git -C "$D/pipe" push -q origin "$B"; PUB=$(git -C "$D/origin.git" rev-parse "$B"); run_owner "$B" --refuse-diverged
expect_code 0 "$RC" "behind with refusal flag: exit"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "behind with refusal flag: advanced"
pass "the divergence refusal flag still allows a behind branch to advance"

fixture diverged-refuse-flag; rebase_publish; run_owner "$B" --refuse-diverged
expect_code 1 "$RC" "diverged with refusal flag: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "diverged with refusal flag: branch unchanged"
assert_equals "$A" "$(ref HEAD)" "diverged with refusal flag: worktree unchanged"
assert_equals "" "$(archives)" "diverged with refusal flag: no archive"
assert_contains "$OUT" "branch was left as-is" "diverged with refusal flag: reason"
pass "the divergence refusal flag leaves a diverged branch and worktree untouched"

fixture equal; printf 'x\n' > "$WT/untracked"; run_owner
expect_code 0 "$RC" "equal: exit"
assert_equals "fm-pr-resync: result=equal archive=- custody=none head=$A" "$LAST" "equal: result line"
pass "equal branch changes nothing, even with an untracked file"

fixture ahead; cm "$WT" local1; L=$(ref "refs/heads/$B"); run_owner
expect_code 0 "$RC" "ahead: exit"
assert_equals "$L" "$(ref "refs/heads/$B")" "ahead: unpublished local commit kept"
assert_contains "$LAST" "result=ahead:1 archive=- custody=none head=$L" "ahead: reports the unpublished count"
pass "ahead branch changes nothing and reports ahead:1"

# --- refusals --------------------------------------------------------------------

fixture dirty; rebase_publish; printf 'x\n' > "$WT/untracked"; run_owner
expect_code 1 "$RC" "dirty: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "dirty: branch unchanged"
assert_equals "" "$(archives)" "dirty: no archive"
assert_contains "$OUT" "local changes" "dirty: reason"
pass "a dirty tree refuses when the branch must move"

fixture bisect; rebase_publish; git -C "$WT" bisect start -q 2>/dev/null || git -C "$WT" bisect start >/dev/null; run_owner
expect_code 1 "$RC" "in-progress: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "in-progress: branch unchanged"
assert_contains "$OUT" "in-progress operation" "in-progress: reason"
pass "an in-progress operation refuses"

fixture otherwt; rebase_publish; git -C "$WT" switch -q --detach; git -C "$D/repo" worktree add -q "$D/other" "$B"; run_owner
expect_code 1 "$RC" "other worktree: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "other worktree: branch unchanged"
assert_contains "$OUT" "checked out in another worktree" "other worktree: reason"
pass "a branch checked out in another worktree refuses"

fixture named; git -C "$WT" switch -q -c side; run_owner
expect_code 1 "$RC" "other named branch: exit"
assert_contains "$OUT" "on branch side" "other named branch: reason"
pass "a worktree on a different named branch refuses"

fixture absent; git -C "$WT" switch -q --detach; run_owner fm/absent
expect_code 1 "$RC" "origin lacks branch: exit"
assert_equals "" "$(ref refs/heads/fm/absent)" "origin lacks branch: nothing created"
assert_contains "$OUT" "origin has no branch fm/absent" "origin lacks branch: reason"
pass "a branch missing on origin refuses"

fixture mismatch; rebase_publish; race_commit; race_hook "refs/remotes/origin/$B"; run_owner
expect_code 1 "$RC" "fetched/advertised mismatch: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "mismatch: branch unchanged"
assert_equals "" "$(archives)" "mismatch: no archive"
assert_contains "$OUT" "advertises" "mismatch: reason"
pass "a fetched head that differs from the advertised head refuses"

fixture collide; rebase_publish; git -C "$WT" update-ref "$(pre "$A")" "$(ref refs/heads/main)"; run_owner
expect_code 1 "$RC" "archive collision: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "collision: branch unchanged"
assert_equals "$(ref refs/heads/main)" "$(ref "$(pre "$A")")" "collision: existing archive untouched"
assert_contains "$OUT" "already exists" "collision: reason"
pass "an archive name held by another commit refuses before any move"

fixture reuse; rebase_publish; git -C "$WT" update-ref "$(pre "$A")" "$A"; run_owner
expect_code 0 "$RC" "archive reuse: exit"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "archive reuse: advanced"
pass "an archive already at the stale head is reused"

fixture after; rebase_publish; race_commit; race_hook "refs/heads/$B"; run_owner
expect_code 1 "$RC" "remote move after advance: exit"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "after: branch at the previously verified published head"
assert_equals "$A" "$(ref "$(pre "$A")")" "after: stale head archived"
assert_contains "$OUT" "after the advance" "after: reason"
assert_contains "$LAST" "archive=$(pre "$A") custody=refused head=$PUB" "after: archive and head reported"
pass "a remote move after the advance refuses with the archive and verified head reported"

# The final advertisement deterministically commits on the branch after classification.
fixture concurrent; cm "$D/pipe" fix; git -C "$D/pipe" push -q origin "$B"
GIT_NETWORK_CALLS="$D/net.count" GIT_NETWORK_COMMIT_AT=3 GIT_NETWORK_WT="$WT" run_owner
expect_code 1 "$RC" "concurrent local writer: exit"
C=$(cat "$D/concurrent-head")
assert_equals "$C" "$(ref "refs/heads/$B")" "concurrent local writer: commit stays on branch"
assert_contains "$OUT" "conditional advance" "concurrent local writer: reason"
pass "a concurrent local commit refuses the old-OID-conditional advance"

fixture concurrent-after; cm "$D/pipe" fix; git -C "$D/pipe" push -q origin "$B"
cat > "$D/hooks/reference-transaction" <<EOF
#!/usr/bin/env bash
[ "\$1" = committed ] || exit 0
grep -q ' refs/heads/$B\$' || exit 0
[ ! -e "$D/hooks/fired" ] || exit 0
: > "$D/hooks/fired"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX
git -C "$WT" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm concurrent-after
git -C "$WT" rev-parse HEAD > "$D/concurrent-head"
EOF
chmod +x "$D/hooks/reference-transaction"
run_owner
expect_code 1 "$RC" "concurrent post-advance writer: exit"
assert_equals "$(cat "$D/concurrent-head")" "$(ref "refs/heads/$B")" "concurrent post-advance writer: commit stays on branch"
assert_contains "$OUT" "changed after the conditional advance" "concurrent post-advance writer: reason"
pass "a concurrent local commit after the conditional advance is preserved and reported"

fixture index-locked; rebase_publish
LOCK=$(git -C "$WT" rev-parse --git-path index.lock)
: > "$LOCK"
run_owner
expect_code 1 "$RC" "index update refused: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "index update refused: branch moved back"
assert_equals "$A" "$(ref HEAD)" "index update refused: worktree HEAD moved back"
assert_equals "" "$(git -C "$WT" status --porcelain)" "index update refused: index and worktree stay clean"
assert_equals "$A" "$(ref "$(pre "$A")")" "index update refused: archive kept"
assert_contains "$OUT" "keep-style index/worktree update" "index update refused: reason"
assert_contains "$OUT" "advanced $B from $A to $PUB" "index update refused: earlier advance reported"
assert_contains "$OUT" "moved $B back from $PUB to $A" "index update refused: move-back reported"
pass "an index update failure restores the branch and reports the retained archive"

fixture index-writer; rebase_publish
git -C "$WT" fetch -q origin "$B"
WRITER=$(git -C "$WT" -c user.name=Tests -c user.email=tests@example.invalid commit-tree "$PUB^{tree}" -p "$PUB" -m writer)
GIT_READ_TREE_WRITER_SHA="$WRITER" GIT_READ_TREE_WT="$WT" GIT_READ_TREE_BRANCH="$B" run_owner
expect_code 1 "$RC" "index update concurrent writer: exit"
assert_equals "$WRITER" "$(ref "refs/heads/$B")" "index update concurrent writer: writer preserved"
assert_equals "$A" "$(ref "$(pre "$A")")" "index update concurrent writer: archive kept"
assert_contains "$OUT" "was not moved back" "index update concurrent writer: reason"
pass "a concurrent writer after advance survives the failed index update"

fixture detached-capture; git -C "$WT" switch -q --detach; cm "$WT" detached-fix
S=$(ref HEAD)
GIT_CAPTURE_FAIL=1 run_owner
expect_code 1 "$RC" "detached HEAD capture failure: exit"
assert_equals "$S" "$(ref HEAD)" "detached HEAD capture failure: HEAD unchanged"
assert_contains "$OUT" "could not capture detached HEAD" "detached HEAD capture failure: reason"
pass "a detached HEAD capture failure refuses without switching or losing its commit"

fixture detached-uncontained; git -C "$WT" switch -q --detach; cm "$WT" detached-fix
S=$(ref HEAD)
run_owner
expect_code 1 "$RC" "detached unpublished commit: exit"
assert_equals "$S" "$(ref HEAD)" "detached unpublished commit: HEAD unchanged"
assert_equals "" "$(git -C "$WT" symbolic-ref -q HEAD)" "detached unpublished commit: stays detached"
assert_equals "$A" "$(ref "refs/heads/$B")" "detached unpublished commit: branch unchanged"
assert_contains "$OUT" "detached HEAD" "detached unpublished commit: reason"
run_owner "$B" --check
expect_code 1 "$RC" "detached unpublished commit: check refuses too"
pass "a detached unpublished commit refuses without switching HEAD"

detach_at_moved_main() {  # the copy detaches at an origin/main one commit past the published head's base
  git -C "$D/pipe" switch -q main; cm "$D/pipe" m3; git -C "$D/pipe" push -q origin main
  git -C "$WT" fetch -q origin main:refs/remotes/origin/main; git -C "$WT" switch -q --detach origin/main
}
fixture detached-main; rebase_publish
detach_at_moved_main; git -C "$D/repo" branch -q -D "$B"; run_owner
expect_code 0 "$RC" "detached at a moved origin/main: exit"
assert_equals "$B" "$(git -C "$WT" symbolic-ref -q --short HEAD)" "detached at a moved origin/main: switched"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "detached at a moved origin/main: created at the published head"
pass "a copy detached at an origin/main newer than the published head's base continues the branch"

fixture detached-main-existing; rebase_publish; detach_at_moved_main; run_owner
expect_code 0 "$RC" "detached at a moved origin/main with a stale branch: exit"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "detached at a moved origin/main with a stale branch: advanced"
assert_equals "$A" "$(ref "$(pre "$A")")" "detached at a moved origin/main with a stale branch: archived"
assert_contains "$OUT" "switched the detached worktree to $B" "detached at a moved origin/main with a stale branch: switch reported"
pass "a copy detached at a moved origin/main switches to and archive-advances its stale branch"

fixture detached-main-unanchored; rebase_publish; detach_at_moved_main; cm "$WT" detached-fix
S=$(ref HEAD); run_owner
expect_code 1 "$RC" "unanchored commit past a moved origin/main: exit"
assert_equals "$S" "$(ref HEAD)" "unanchored commit past a moved origin/main: HEAD unchanged"
assert_equals "$A" "$(ref "refs/heads/$B")" "unanchored commit past a moved origin/main: branch unchanged"
assert_contains "$OUT" "changed: nothing" "unanchored commit past a moved origin/main: nothing changed"
pass "an unanchored detached commit on top of a moved origin/main still refuses"

# Every network site is reached with preceding calls real and a bounded hang at that site.
for mode in normal check; do
  case "$mode" in normal) sites='1 2 3 4' ;; check) sites='1 2 3' ;; esac
  for site in $sites; do
    fixture "timeout-$mode-$site"; rebase_publish
    if [ "$mode" = check ]; then
      FM_PR_RESYNC_TIMEOUT=1 GIT_NETWORK_CALLS="$D/net.count" GIT_NETWORK_HANG_AT=$site run_owner "$B" --check
    else
      FM_PR_RESYNC_TIMEOUT=1 GIT_NETWORK_CALLS="$D/net.count" GIT_NETWORK_HANG_AT=$site run_owner
    fi
    assert_contains "$(cat "$D/net.count.hung")" ":$site" "network timeout $mode/$site: selected operation reached"
    expect_code 1 "$RC" "network timeout $mode/$site: exit"
    assert_contains "$OUT" "timeout" "network timeout $mode/$site: reason"
    no_transport_child "$D/net.count"
    if [ "$mode/$site" = normal/4 ]; then
      assert_equals "$PUB" "$(ref "refs/heads/$B")" "post-advance timeout: advanced branch kept"
      assert_equals "$A" "$(ref "$(pre "$A")")" "post-advance timeout: archive kept"
      assert_contains "$OUT" "changed: created archive" "post-advance timeout: changes reported"
      assert_contains "$LAST" "result=archived-advanced" "post-advance timeout: result"
    else
      assert_equals "$A" "$(ref "refs/heads/$B")" "network timeout $mode/$site: branch unchanged"
      assert_equals "" "$(archives)" "network timeout $mode/$site: no archive"
    fi
    pass "Git network timeout refuses safely at $mode operation $site"
  done
done

# --- custody through the no-mistakes gate ------------------------------------------

fixture before; gate; rebase_publish; race_commit
resp 1 1 "$DIVERGED"; resp 2 1 "$DIVERGED" "git -C '$D/pipe' push -q origin '$B'"; run_owner
expect_code 1 "$RC" "remote move before advance: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "before: branch unchanged"
assert_equals "" "$(archives)" "before: no archive"
assert_contains "$OUT" "before the advance" "before: reason"
pass "a remote move before the advance refuses with nothing moved"

fixture active; gate; rebase_publish; resp 1 0 "$ACTIVE"; run_owner
expect_code 3 "$RC" "preflight active: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "preflight active: branch unchanged"
assert_equals "" "$(archives)" "preflight active: no archive"
assert_contains "$OUT" "monitoring-only" "preflight active: monitoring-only contract"
assert_contains "$LAST" "custody=pipeline-active" "preflight active: result line"
pass "custody active at preflight exits 3 with nothing changed"

fixture pr47; gate; rebase_publish; resp 1 1 "$DIVERGED"; resp 2 1 "$DIVERGED"; resp 3 0 "$SYNCED"; run_owner
expect_code 0 "$RC" "blocked_diverged: exit"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "blocked_diverged: advanced"
assert_contains "$LAST" "result=archived-advanced archive=$(pre "$A") custody=settled" "blocked_diverged: settled"
pass "blocked_diverged custody settles after archive and advance"

for code in recover_custody adopt_published; do
  case $code in
    recover_custody) cmd='no-mistakes axi sync --recover'; args='axi sync --recover' ;;
    *) cmd='no-mistakes axi sync --adopt-published'; args='axi sync --adopt-published' ;;
  esac
  V=$(bs pipeline_owned blocked_pipeline_owned_recoverable "$code" "$cmd" 01RUN)
  fixture "$code"; gate; resp 1 1 "$V"; resp 2 1 "$V"; resp 3 0 recovered; resp 4 0 "$RETURNED"; run_owner
  expect_code 0 "$RC" "$code: exit"
  assert_equals "$args" "$(calls | sed -n 3p)" "$code: fixed command run"
  assert_contains "$LAST" "custody=settled" "$code: settled after re-check"
  pass "$code runs its fixed command and re-checks to settled"
done

V=$(bs pipeline_owned blocked_pipeline_owned_recoverable recover_custody 'no-mistakes axi sync --recover' 01RUN)
# The native sync process can run Git in a different repository.
# Its gate must use its own hooks even when the caller overrides hooksPath.
for override in parameters count; do
  fixture "gate-hook-$override"; gate
  gate_ref=refs/heads/gate-protected
  git -C "$D/gate.git" update-ref "$gate_ref" "$A"
  cat > "$D/gate.git/hooks/reference-transaction" <<EOF
#!/usr/bin/env bash
[ "\$1" = prepared ] || exit 0
grep -q ' $gate_ref\$' || exit 0
touch "$D/gate-hook-fired"
exit 1
EOF
  chmod +x "$D/gate.git/hooks/reference-transaction"
  git -C "$D/gate.git" config core.hooksPath "$D/gate.git/hooks"
  resp 1 1 "$V"; resp 2 1 "$V"
  resp 3 0 recovered "git -C '$D/gate.git' update-ref -d '$gate_ref' '$A' || exit 1"
  resp 4 0 "$RETURNED"
  case $override in
    parameters) GIT_CONFIG_PARAMETERS="'core.hooksPath'='/dev/null'" run_owner ;;
    count) RESYNC_TEST_HOOKS=/dev/null run_owner ;;
  esac
  expect_code 1 "$RC" "gate recovery with inherited $override override: exit"
  assert_equals 'axi sync --recover' "$(calls | sed -n 3p)" "gate recovery reached native sync"
  [ -f "$D/gate-hook-fired" ] || fail "native recovery did not run the gate hook"
  assert_equals "$A" "$(git -C "$D/gate.git" rev-parse -q --verify "$gate_ref")" "gate recovery kept the protected ref"
  pass "native recovery honors the gate hook with inherited $override override"
done

fixture still; gate; resp 1 1 "$V"; resp 2 1 "$V"; resp 3 0 recovered; resp 4 1 "$V"; run_owner
expect_code 1 "$RC" "recovery that does not settle: exit"
assert_contains "$LAST" "custody=refused" "recovery that does not settle: result line"
pass "a recovery whose fresh re-check is not settled refuses"

p44() {  # <proof> <archive_ref-or-empty>: the retained PR44 terminal-run sequence
  fixture "pr44-$1${2:+-foreign}${3:+-$3}"; gate
  git -C "$D/pipe" switch -q main; cm "$D/pipe" m2
  git -C "$D/pipe" switch -q -c nmrun; cm "$D/pipe" a-rebased
  P=$(git -C "$D/pipe" rev-parse nmrun)
  git -C "$D/pipe" push -q "$D/gate.git" "+nmrun:refs/heads/$B"
  PIPE_ARCHIVE=refs/heads/archive/$TASK-pipeline-${P:0:8}
  if [ -n "${2:-}" ]; then  # a real archive at the preserved head, but not one of this task's
    git -C "$D/repo" fetch -q "$D/gate.git" "refs/heads/$B"
    git -C "$WT" update-ref "$2" "$P"
  fi
  MANUAL=$(bs pipeline_owned blocked_recover_manual_reconciliation inspect_and_reconcile_manually 'no-mistakes axi status' 01RUN "$P")
  resp 1 1 "$MANUAL"; resp 2 1 "$MANUAL"; resp 3 0 'Archive evidence bound; follow the exact guarded recovery action shown above.'
  local required=$A preserved=$P
  case "${3:-}" in preserved) preserved=$A ;; required) required=$P ;; esac
  resp 4 1 "$(bs pipeline_owned blocked_pipeline_owned_recoverable recover_custody 'no-mistakes axi sync --recover --keep-local' 01RUN "$P" "$(recov "$required" "$preserved" "${2:-$PIPE_ARCHIVE}" "$1")")"
  resp 5 0 recovered; resp 6 0 "$RETURNED"
  run_owner
}

FM_PR_RESYNC_TIMEOUT=1 GIT_NETWORK_CALLS="$TMP_ROOT/gate-timeout.count" GIT_NETWORK_HANG_AT=3 p44 verified "" gate-timeout
expect_code 1 "$RC" "gate fetch timeout: exit"
assert_contains "$OUT" "timeout" "gate fetch timeout: reason"
no_transport_child "$TMP_ROOT/gate-timeout.count"
assert_equals "$A" "$(ref "refs/heads/$B")" "gate fetch timeout: branch unchanged"
assert_equals "" "$(archives)" "gate fetch timeout: no archive"
assert_equals "2" "$(calls | wc -l | tr -d ' ')" "gate fetch timeout: no bind/recovery"
pass "a preserved pipeline-head fetch timeout refuses before binding or recovering"

p44 verified
expect_code 0 "$RC" "PR44 shape: exit"
assert_equals "$P" "$(ref "$PIPE_ARCHIVE")" "PR44 shape: preserved pipeline head archived from the gate"
assert_equals "sync --bind-archive-ref $PIPE_ARCHIVE" "$(calls | sed -n 3p)" "PR44 shape: bind-only call"
assert_equals "axi sync --recover --keep-local" "$(calls | sed -n 5p)" "PR44 shape: keep-local recovery under proof"
assert_equals "fm-pr-resync: result=equal archive=$PIPE_ARCHIVE custody=settled head=$A" "$LAST" "PR44 shape: result line"
pass "terminal-run manual reconciliation archives, binds and recovers only under verified proof"

for bad in unverified foreign preserved required; do
  case "$bad" in
    foreign) p44 verified refs/heads/archive/other ;;
    unverified) p44 unverified ;;
    *) p44 verified "" "$bad" ;;
  esac
  expect_code 1 "$RC" "keep-local without proof ($bad): exit"
  assert_equals "4" "$(calls | wc -l | tr -d ' ')" "keep-local without proof ($bad): no recovery call"
  assert_equals "$P" "$(ref "$PIPE_ARCHIVE")" "keep-local without proof ($bad): archive kept and reported"
  assert_contains "$LAST" "archive=$PIPE_ARCHIVE custody=refused" "keep-local without proof ($bad): result line"
  pass "keep-local recovery without a verified own-archive proof refuses ($bad)"
done

fixture other; gate
V=$(bs pipeline_owned blocked_remote_rewritten inspect_and_reconcile_manually 'no-mistakes axi status' 01RUN)
resp 1 1 "$V"; resp 2 1 "$V"; run_owner
expect_code 1 "$RC" "unhandled verdict: exit"
assert_contains "$OUT" "safety: blocked_remote_rewritten" "unhandled verdict: native output verbatim"
assert_contains "$LAST" "custody=refused" "unhandled verdict: result line"
pass "an unhandled native verdict refuses with its output"

UNKNOWN=$(bs pipeline_owned blocked_some_new_verdict inspect_and_reconcile_manually 'no-mistakes axi status' 01RUN)
fixture unknownpre; gate; rebase_publish; resp 1 1 "$UNKNOWN"; run_owner
expect_code 1 "$RC" "unhandled preflight verdict: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "unhandled preflight verdict: branch unchanged"
assert_equals "" "$(archives)" "unhandled preflight verdict: no archive"
assert_contains "$OUT" "safety: blocked_some_new_verdict" "unhandled preflight verdict: native output verbatim"
pass "a native verdict outside the handled set refuses before any change"

fixture unknownmove; gate; rebase_publish; resp 1 1 "$DIVERGED"; resp 2 1 "$UNKNOWN"; run_owner
expect_code 1 "$RC" "unhandled pre-move verdict: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "unhandled pre-move verdict: branch unchanged"
assert_equals "" "$(archives)" "unhandled pre-move verdict: no archive"
pass "a native verdict outside the handled set just before the move refuses with nothing moved"

fixture unreadable; gate; resp 1 1 'error: daemon unavailable'; rebase_publish; run_owner
expect_code 1 "$RC" "unreadable custody: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "unreadable custody: branch unchanged"
assert_contains "$OUT" "daemon unavailable" "unreadable custody: native output"
pass "unreadable custody refuses before any change"

fixture check; gate; rebase_publish; TRACK=$(ref "refs/remotes/origin/$B"); resp 1 1 "$DIVERGED"; run_owner "$B" --check
expect_code 0 "$RC" "--check: exit"
assert_equals "$TRACK" "$(ref "refs/remotes/origin/$B")" "--check: remote-tracking ref unchanged"
assert_absent "$(git -C "$WT" rev-parse --path-format=absolute --git-path FETCH_HEAD)" "--check: no FETCH_HEAD written"
assert_equals "$A" "$(ref "refs/heads/$B")" "--check: branch unchanged"
assert_equals "" "$(archives)" "--check: no archive"
assert_equals "1" "$(calls | wc -l | tr -d ' ')" "--check: read-only preflight only"
assert_equals "fm-pr-resync: result=planned:archive-advance archive=- custody=none head=$A" "$LAST" "--check: planned action"
pass "--check reports the planned action and changes nothing"

race_upload_pack() {  # <n>: move origin's $B back to the stale local A right after the nth origin read
  cat > "$D/upload-pack" <<EOF
#!/usr/bin/env bash
n=\$(( \$(cat "$D/up.count" 2>/dev/null || echo 0) + 1 ))
echo "\$n" > "$D/up.count"
git upload-pack "\$@"
rc=\$?
if [ "\$n" = "$1" ]; then
  (unset GIT_DIR GIT_WORK_TREE GIT_PROTOCOL; git -C "$D/pipe" push -q --force origin "$A:refs/heads/$B")
fi
exit "\$rc"
EOF
  chmod +x "$D/upload-pack"
  git -C "$D/repo" config remote.origin.uploadpack "$D/upload-pack"
}

for n in 1 2; do
  fixture "checkrace$n"; rebase_publish; race_upload_pack "$n"; run_owner "$B" --check
  expect_code 1 "$RC" "--check origin move to a present commit after read $n: exit"
  assert_contains "$OUT" "moved" "--check origin move after read $n: reason"
  pass "--check refuses when origin moves to an already-present commit around its fetch (after read $n)"
done

fixture between; gate; rebase_publish; resp 1 1 "$DIVERGED"; resp 2 0 "$ACTIVE"; run_owner
expect_code 3 "$RC" "custody between preflight and move: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "between: branch unchanged"
assert_equals "" "$(archives)" "between: no archive"
pass "custody taken between preflight and move is caught before any ref moves"

fixture late; gate; rebase_publish; resp 1 1 "$DIVERGED"; resp 2 1 "$DIVERGED"; resp 3 0 "$ACTIVE"; run_owner
expect_code 3 "$RC" "custody after the pre-move check: exit"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "late: advance kept"
assert_equals "$A" "$(ref "$(pre "$A")")" "late: stale head archived"
assert_contains "$LAST" "result=archived-advanced archive=$(pre "$A") custody=pipeline-active" "late: archive and advance reported"
pass "custody taken after the pre-move check is reported with the archive and advance"

fixture detached; gate; git -C "$WT" switch -q --detach; git -C "$D/repo" branch -q -D "$B"; resp 1 0 "$ACTIVE"; run_owner
expect_code 3 "$RC" "detached without a local branch: exit"
assert_equals "$B" "$(git -C "$WT" symbolic-ref -q --short HEAD)" "detached: switched to the branch"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "detached: created at the published head"
assert_contains "$OUT" "created local branch $B" "detached: creation reported"
pass "a detached worktree without a local branch reports the created branch on exit 3"

fixture detached-existing-active; gate; rebase_publish; git -C "$WT" switch -q --detach; resp 1 0 "$ACTIVE"; run_owner
expect_code 3 "$RC" "detached with a local branch under active custody: exit"
assert_equals "$B" "$(git -C "$WT" symbolic-ref -q --short HEAD)" "detached existing active: switched"
assert_equals "$A" "$(ref "refs/heads/$B")" "detached existing active: branch unchanged"
assert_contains "$OUT" "changed: switched the detached worktree from $A to $B" "detached existing active: switch reported"
assert_contains "$LAST" "custody=pipeline-active" "detached existing active: result line"
pass "a detached worktree switched to its existing branch reports the switch on exit 3"

fixture detached-existing-unsettled; gate; rebase_publish; git -C "$WT" switch -q --detach
resp 1 1 "$(bs pipeline_owned blocked_unknown inspect 'no-mistakes axi status' 01RUN)"; run_owner
expect_code 1 "$RC" "detached with a local branch and unsettled custody: exit"
assert_equals "$B" "$(git -C "$WT" symbolic-ref -q --short HEAD)" "detached existing unsettled: HEAD state matches the report"
assert_equals "$A" "$(ref "refs/heads/$B")" "detached existing unsettled: branch unchanged"
assert_equals "" "$(archives)" "detached existing unsettled: no archive"
assert_contains "$OUT" "changed: switched the detached worktree from $A to $B" "detached existing unsettled: switch reported"
pass "an unsettled verdict after a detached switch refuses and reports the switch"

# A clean branch strictly ahead of the published head, with the native
# local_ahead / blocked_local_ahead / run_pipeline verdict, stays put and
# settles. Every neighboring predicate still refuses or keeps its own path.
AHEAD_RUN=$(bs local_ahead blocked_local_ahead run_pipeline 'no-mistakes axi run --intent "<what the user set out to accomplish>"' 01RUN)
heads() { git -C "$WT" for-each-ref --format='%(refname) %(objectname)' refs/heads; }

fixture ahead-run; gate; cm "$WT" local1; L=$(ref "refs/heads/$B"); HEADS=$(heads)
resp 1 0 "$AHEAD_RUN"; resp 2 0 "$AHEAD_RUN"; run_owner "$B" --refuse-diverged
expect_code 0 "$RC" "ahead run_pipeline: exit"
assert_equals "$L" "$(ref "refs/heads/$B")" "ahead run_pipeline: local commit kept"
assert_equals "$L" "$(ref HEAD)" "ahead run_pipeline: HEAD kept"
assert_equals "$HEADS" "$(heads)" "ahead run_pipeline: no ref movement"
assert_equals "$(printf '%s\n' 'axi sync --check' 'axi sync --check')" "$(calls)" "ahead run_pipeline: read-only checks only"
assert_equals "fm-pr-resync: result=ahead:1 archive=- custody=settled head=$L" "$LAST" "ahead run_pipeline: result line"
pass "a clean strictly-ahead run_pipeline verdict settles and keeps the local commit"

fixture ahead-recheck; gate; cm "$WT" local1; L=$(ref "refs/heads/$B"); HEADS=$(heads)
resp 1 0 "$AHEAD_RUN"; resp 2 1 "$(bs pipeline_owned blocked_some_new_verdict inspect_and_reconcile_manually 'no-mistakes axi status' 01RUN)"
run_owner "$B" --refuse-diverged
expect_code 1 "$RC" "ahead recheck changed: exit"
assert_equals "$L" "$(ref HEAD)" "ahead recheck changed: HEAD kept"
assert_equals "$HEADS" "$(heads)" "ahead recheck changed: no ref movement"
assert_contains "$OUT" "blocked_some_new_verdict" "ahead recheck changed: native output"
pass "a changed custody recheck refuses the ahead exception and keeps the commit"

fixture ahead-dirty; gate; cm "$WT" local1; L=$(ref "refs/heads/$B"); printf 'x\n' > "$WT/untracked"; HEADS=$(heads)
resp 1 0 "$AHEAD_RUN"; run_owner "$B" --refuse-diverged
expect_code 1 "$RC" "dirty ahead: exit"
assert_equals "$L" "$(ref HEAD)" "dirty ahead: HEAD kept"
assert_equals "$HEADS" "$(heads)" "dirty ahead: no ref movement"
assert_contains "$OUT" "not a verdict this owner settles" "dirty ahead: refused"
pass "a dirty tree does not gain the ahead run_pipeline exception"

fixture equal-ahead-verdict; gate; HEADS=$(heads)
resp 1 0 "$AHEAD_RUN"; run_owner "$B" --refuse-diverged
expect_code 1 "$RC" "equal with ahead verdict: exit"
assert_equals "$A" "$(ref HEAD)" "equal with ahead verdict: HEAD kept"
assert_equals "$HEADS" "$(heads)" "equal with ahead verdict: no ref movement"
pass "an equal branch does not gain the ahead run_pipeline exception"

fixture behind-ahead-verdict; gate; cm "$D/pipe" fix; git -C "$D/pipe" push -q origin "$B"; HEADS=$(heads)
resp 1 0 "$AHEAD_RUN"; run_owner "$B" --refuse-diverged
expect_code 1 "$RC" "behind with ahead verdict: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "behind with ahead verdict: branch not advanced"
assert_equals "$HEADS" "$(heads)" "behind with ahead verdict: no ref movement"
pass "a behind branch does not gain the ahead run_pipeline exception"

fixture diverged-ahead-verdict; gate; rebase_publish; HEADS=$(heads)
resp 1 0 "$AHEAD_RUN"; run_owner
expect_code 1 "$RC" "diverged with ahead verdict: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "diverged with ahead verdict: branch unchanged"
assert_equals "" "$(archives)" "diverged with ahead verdict: no archive"
assert_equals "$HEADS" "$(heads)" "diverged with ahead verdict: no ref movement"
pass "a diverged branch does not gain the ahead run_pipeline exception"

for bad in safety state code; do
  case "$bad" in
    safety) V=$(bs local_ahead blocked_other run_pipeline 'no-mistakes axi run' 01RUN) ;;
    state) V=$(bs pipeline_owned blocked_local_ahead run_pipeline 'no-mistakes axi run' 01RUN) ;;
    code) V=$(bs local_ahead blocked_local_ahead inspect_and_reconcile_manually 'no-mistakes axi status' 01RUN) ;;
  esac
  fixture "ahead-bad-$bad"; gate; cm "$WT" local1; L=$(ref "refs/heads/$B"); HEADS=$(heads)
  resp 1 0 "$V"; run_owner "$B" --refuse-diverged
  expect_code 1 "$RC" "ahead bad $bad: exit"
  assert_equals "$L" "$(ref HEAD)" "ahead bad $bad: HEAD kept"
  assert_equals "$HEADS" "$(heads)" "ahead bad $bad: no ref movement"
  pass "an ahead branch with a mismatched $bad does not gain the exception"
done

fixture manual-diverged; gate; rebase_publish; HEADS=$(heads)
MANUAL=$(bs pipeline_owned blocked_recover_manual_reconciliation inspect_and_reconcile_manually 'no-mistakes axi status' 01RUN "$A")
resp 1 1 "$MANUAL"; resp 2 1 "$MANUAL"; run_owner "$B" --refuse-diverged
expect_code 1 "$RC" "diverged manual reconciliation: exit"
assert_equals "$A" "$(ref "refs/heads/$B")" "diverged manual reconciliation: branch unchanged"
assert_equals "" "$(archives)" "diverged manual reconciliation: no archive"
assert_equals "$HEADS" "$(heads)" "diverged manual reconciliation: no ref movement"
assert_contains "$OUT" "branch was left as-is" "diverged manual reconciliation: existing refusal"
pass "a diverged manual-reconciliation verdict stays refused under the relaunch flag"

fixture ahead-monitor; gate; cm "$WT" local1; L=$(ref "refs/heads/$B"); HEADS=$(heads)
resp 1 0 "$ACTIVE"; run_owner "$B" --refuse-diverged
expect_code 3 "$RC" "ahead active run: exit"
assert_equals "$L" "$(ref HEAD)" "ahead active run: HEAD kept"
assert_equals "$HEADS" "$(heads)" "ahead active run: no ref movement"
assert_contains "$OUT" "monitoring-only" "ahead active run: monitoring contract"
assert_contains "$LAST" "custody=pipeline-active" "ahead active run: result line"
pass "an active run on an ahead branch stays monitoring-only"

# A clean branch strictly behind its own live pipeline push binding, with the
# native behind / safe_fast_forward / sync verdict (v1.106.1 shape after a
# failed pr step), fast-forwards and settles. Neighboring predicates refuse.
ffv() {  # <local_head> [pushed_head] [observed_head] [freshness] [command]: live strict fast-forward plan
  printf 'branch_sync:\n  state: behind\n  changed: false\n  local:\n    branch: %s\n    head: %s\n    clean: true\n  pipeline:\n    run: "01RUN"\n    status: failed\n    phase: pr\n    submitted_head: %s\n    current_head: %s\n    pushed_head: %s\n    pushed_at: 1794699000\n    push_generation: 1\n  target:\n    kind: origin\n    remote: origin\n    url: "%s"\n    ref: refs/heads/%s\n  remote:\n    observed_head: %s\n    freshness: %s\n    observed_at: 1794699043\n  relation: behind\n  safety: safe_fast_forward\n  pr_state: none\n  next_action:\n    code: sync\n    command: %s\n' \
    "$B" "$1" "$1" "${2:-$PUB}" "${2:-$PUB}" "$D/origin.git" "$B" "${3:-${2:-$PUB}}" "${4:-live}" "${5:-no-mistakes axi sync}"
}
AFTER_FF=$(bs synchronized already_synchronized '' '' 01RUN)
publish_fix() { cm "$D/pipe" fix; git -C "$D/pipe" push -q origin "$B"; PUB=$(git -C "$D/origin.git" rev-parse "$B"); }

for flag in "" --refuse-diverged; do
  fixture "behind-ff${flag:+-relaunch}"; gate; publish_fix
  resp 1 0 "$(ffv "$A")"; resp 2 0 "$(ffv "$A")"; resp 3 0 "$AFTER_FF"; run_owner "$B" ${flag:+"$flag"}
  expect_code 0 "$RC" "behind safe_fast_forward ${flag:-plain}: exit"$'\n'"$OUT"
  assert_equals "$PUB" "$(ref "refs/heads/$B")" "behind safe_fast_forward: branch at the pipeline-pushed head"
  assert_equals "$PUB" "$(ref HEAD)" "behind safe_fast_forward: HEAD at the pipeline-pushed head"
  assert_equals "" "$(git -C "$WT" status --porcelain)" "behind safe_fast_forward: worktree clean"
  assert_equals "" "$(archives)" "behind safe_fast_forward: no archive"
  assert_equals "$(printf '%s\n' 'axi sync --check' 'axi sync --check' 'axi sync --check')" "$(calls)" "behind safe_fast_forward: read-only checks only"
  assert_equals "fm-pr-resync: result=advanced archive=- custody=settled head=$PUB" "$LAST" "behind safe_fast_forward: result line"
  pass "a clean behind safe_fast_forward sync verdict fast-forwards and settles ${flag:-without a flag}"
done

fixture behind-ff-check; gate; publish_fix; HEADS=$(heads)
resp 1 0 "$(ffv "$A")"; run_owner "$B" --check
expect_code 0 "$RC" "behind safe_fast_forward --check: exit"
assert_equals "$HEADS" "$(heads)" "behind safe_fast_forward --check: no ref movement"
assert_contains "$LAST" "result=planned:advance" "behind safe_fast_forward --check: planned advance"
pass "--check plans the safe fast-forward without moving anything"

ff_refused() {  # <label> [run_owner args...]: nothing moved and the owner refused
  expect_code 1 "$RC" "$1: exit"$'\n'"$OUT"
  assert_equals "$HEADS" "$(heads)" "$1: no ref movement"
  assert_equals "" "$(archives)" "$1: no archive"
}

fixture behind-ff-dirty; gate; publish_fix; printf 'x\n' > "$WT/untracked"; HEADS=$(heads)
resp 1 0 "$(ffv "$A")"; run_owner "$B" --refuse-diverged
ff_refused "dirty behind safe_fast_forward"
assert_contains "$OUT" "not a verdict this owner settles" "dirty behind safe_fast_forward: refused"
assert_equals "x" "$(cat "$WT/untracked")" "dirty behind safe_fast_forward: local file kept"
pass "a dirty tree does not gain the safe fast-forward settlement"

fixture behind-ff-diverged; gate; rebase_publish; HEADS=$(heads)
resp 1 0 "$(ffv "$A")"; run_owner "$B" --refuse-diverged
ff_refused "diverged with safe_fast_forward verdict"
assert_equals "$A" "$(ref "refs/heads/$B")" "diverged with safe_fast_forward verdict: branch unchanged"
pass "a diverged branch does not gain the safe fast-forward settlement"

fixture behind-ff-ahead; gate; cm "$WT" local1; L=$(ref "refs/heads/$B"); HEADS=$(heads)
resp 1 0 "$(ffv "$L")"; run_owner "$B" --refuse-diverged
ff_refused "ahead with safe_fast_forward verdict"
assert_equals "$L" "$(ref HEAD)" "ahead with safe_fast_forward verdict: local commit kept"
pass "an ahead branch does not gain the safe fast-forward settlement"

for bad in pushed observed freshness local command; do
  fixture "behind-ff-bad-$bad"; gate; publish_fix; HEADS=$(heads)
  case "$bad" in
    pushed) V=$(ffv "$A" "$A" "$PUB") ;;  # the pipeline binding is not the published head
    observed) V=$(ffv "$A" "$PUB" "$A") ;;
    freshness) V=$(ffv "$A" "$PUB" "$PUB" pipeline_push) ;;
    local) V=$(ffv "$PUB") ;;
    command) V=$(ffv "$A" "$PUB" "$PUB" live 'no-mistakes axi sync --force') ;;
  esac
  resp 1 0 "$V"; run_owner "$B" --refuse-diverged
  ff_refused "safe_fast_forward with mismatched $bad"
  assert_equals "$A" "$(ref "refs/heads/$B")" "safe_fast_forward with mismatched $bad: branch unchanged"
  assert_contains "$OUT" "not a verdict this owner settles" "safe_fast_forward with mismatched $bad: refused"
  pass "a safe fast-forward verdict with a mismatched $bad is refused"
done

fixture behind-ff-recheck; gate; publish_fix; HEADS=$(heads)
resp 1 0 "$(ffv "$A")"; resp 2 1 "$DIVERGED"; run_owner "$B" --refuse-diverged
ff_refused "safe_fast_forward recheck changed"
assert_contains "$OUT" "blocked_diverged" "safe_fast_forward recheck changed: native output"
pass "a changed custody recheck before the move refuses the safe fast-forward"

fixture behind-ff-unsettled; gate; publish_fix
resp 1 0 "$(ffv "$A")"; resp 2 0 "$(ffv "$A")"; resp 3 1 "$(bs pipeline_owned blocked_some_new_verdict inspect_and_reconcile_manually 'no-mistakes axi status' 01RUN)"
run_owner "$B" --refuse-diverged
expect_code 1 "$RC" "safe_fast_forward unsettled after the move: exit"
assert_equals "$PUB" "$(ref "refs/heads/$B")" "safe_fast_forward unsettled after the move: advance kept"
assert_contains "$OUT" "advanced $B from $A to $PUB" "safe_fast_forward unsettled after the move: reports the advance"
assert_contains "$LAST" "custody=refused" "safe_fast_forward unsettled after the move: result line"
pass "a safe fast-forward whose fresh re-check is not settled refuses and reports the advance"

fixture check-empty-advertised; publish_fix
real_git=$(command -v git)
mkdir -p "$D/fakegit"
cat > "$D/fakegit/git" <<SH
#!/usr/bin/env bash
for a; do
  if [ "\$a" = ls-remote ]; then
    printf 'not-a-valid-oid\trefs/heads/%s\n' "$B"
    exit 0
  fi
done
exec "$real_git" "\$@"
SH
chmod +x "$D/fakegit/git"
OUT=$(PATH="$D/fakegit:$STUB_BIN:$PATH" bash "$OWNER" "$TASK" "$WT" "$B" --check 2>&1)
RC=$?
expect_code 1 "$RC" "--check malformed ls-remote OID: must refuse, not vacuously match empty"
assert_contains "$OUT" "refused: origin advertises $B at nothing" "--check malformed ls-remote OID: refusal message"
pass "--check refuses when advertised() yields empty on a malformed OID while fetch succeeds"

for bad_timeout in 0 00 invalid; do
  FM_PR_RESYNC_TIMEOUT=$bad_timeout run_owner
  expect_code 2 "$RC" "invalid network bound $bad_timeout: usage"
  assert_contains "$OUT" 'must be a positive integer' "invalid network bound: reason"
done
pass "an invalid timeout cannot disable the Git network bound"

run_owner_rel() { OUT=$(bash "$OWNER" "$TASK" relative/wt "$B" 2>&1); RC=$?; }
run_owner_rel
expect_code 2 "$RC" "usage: relative worktree"
pass "a relative worktree is a usage error"
