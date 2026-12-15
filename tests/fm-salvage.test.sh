#!/usr/bin/env bash
# Behavioral coverage for bin/fm-salvage.sh against real Git copies: a copy with
# unpushed commits, edits, deletions and new files is restored from the second
# copy alone (plus what the remote already holds) to the copy's exact files,
# and every refusal leaves the copy byte-identical. The second copy goes through
# a fake ssh that runs the remote command in a local folder.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-salvage)
SALVAGE="$ROOT/bin/fm-salvage.sh"
OUT=
RC=0

git_q() { git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }

# new_case <name>: a home, a remote, a main clone and a task copy with one
# pushed commit; sets H, ORIGIN, CLONE, WT, REMOTE, FAKEBIN.
new_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir"
  dir=$(cd "$dir" && pwd -P)
  H="$dir/home"
  ORIGIN="$dir/origin.git"
  CLONE="$H/projects/proj"
  WT="$dir/copies/proj-task"
  REMOTE="$dir/remote-home"
  FAKEBIN="$dir/fakebin"
  mkdir -p "$H/state" "$H/data" "$H/config" "$H/projects" "$REMOTE" "$FAKEBIN" "$dir/copies"
  git_q init -q --bare "$ORIGIN"
  git_q clone -q "$ORIGIN" "$CLONE" 2>/dev/null
  printf 'one\n' > "$CLONE/a.txt"
  printf 'keep\n' > "$CLONE/gone.txt"
  printf '*.log\n' > "$CLONE/.gitignore"
  git_q -C "$CLONE" add -A
  git_q -C "$CLONE" commit -q -m base
  git_q -C "$CLONE" push -q origin main 2>/dev/null
  git_q -C "$CLONE" worktree add -q -b fm/task "$WT" 2>/dev/null
  printf 'kind=ship\nproject=%s\nworktree=%s\nbranch=fm/task\n' "$CLONE" "$WT" > "$H/state/task.meta"
  printf 'fleet-two\n' > "$H/config/salvage-host"
  cat > "$FAKEBIN/ssh" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; -*) shift ;; *) break ;; esac
done
printf '%s\n' "$1" >> "$FAKE_SSH_LOG"
shift
[ "${FAKE_SSH_FAIL:-}" != 1 ] || exit 255
if [ "${FAKE_SSH_FAIL_RENAME:-}" = 1 ]; then
  case "$*" in *'mv -f '*) exit 255 ;; esac
fi
[ -z "${FAKE_SSH_TOUCH:-}" ] || printf 'late\n' >> "$FAKE_SSH_TOUCH"
cd "$FAKE_REMOTE_HOME" || exit 255
if [ "${FAKE_SSH_FAIL_UPLOAD:-}" = 1 ]; then
  case "$*" in
    *'cat > '*)
      tmp=$(printf '%s\n' "$*" | sed -n "s/.*cat > '\\([^']*\\)'.*/\\1/p")
      mkdir -p "$(dirname "$tmp")" || exit 1
      printf x > "$tmp" || exit 1
      exit 1
      ;;
  esac
fi
sh -c "$*"
rc=$?
if [ "${FAKE_SSH_CORRUPT:-}" = 1 ]; then
  find . \( -name '*.bundle' -o -name '*.bundle.tmp' \) -exec sh -c 'printf x >> "$1"' _ {} \;
fi
if [ "${FAKE_SSH_CORRUPT_TMP:-}" = 1 ]; then
  find . -name '*.bundle.tmp' -exec sh -c 'printf x >> "$1"' _ {} \;
fi
exit "$rc"
EOF
  chmod +x "$FAKEBIN/ssh"
}

# add_checked_out_submodule: commit a real local submodule at vendor and push
# that commit, so the copy's head is on the remote and vendor is checked out.
add_checked_out_submodule() {
  local lib
  lib="$(dirname "$H")/lib.git"
  git_q init -q "$lib"
  printf 'lib\n' > "$lib/lib.txt"
  git_q -C "$lib" add lib.txt
  git_q -C "$lib" commit -q -m lib
  git_q -c protocol.file.allow=always -C "$WT" submodule add -q "$lib" vendor >/dev/null \
    || fail "the submodule fixture could not be added"
  git_q -C "$WT" commit -q -m "add vendor"
  git_q -C "$WT" push -q origin fm/task 2>/dev/null \
    || fail "the submodule fixture could not be pushed"
}

# add_embedded_repo <path>: an untracked folder in the copy that is its own
# repository with one commit, so git add would record it as a gitlink.
add_embedded_repo() {
  mkdir -p "$WT/$1"
  git_q -C "$WT/$1" init -q
  printf 'secret\n' > "$WT/$1/secret.txt"
  git_q -C "$WT/$1" add secret.txt
  git_q -C "$WT/$1" commit -q -m secret
}

# stage_index_only <repo> <path>: stage a blob, then put the worktree back to
# HEAD, so the change lives only in the index.
stage_index_only() {
  local repo=$1 path=$2
  printf 'staged\n' >> "$repo/$path"
  git_q -C "$repo" add "$path"
  git -C "$repo" show "HEAD:$path" > "$repo/$path"
}

expect_submodule_refused() {  # <before-state> <what> <object-count> <index-cksum>
  expect_refused_untouched "$1" "$2"
  assert_contains "$OUT" "does not handle copies with submodules" "$2: the refusal does not say submodules are unsupported"
  assert_contains "$OUT" "nothing was written or removed" "$2: the refusal does not say nothing was written"
  [ ! -e "$H/data/salvage/task" ] || fail "$2: a salvage directory was created"
  git -C "$CLONE" rev-parse -q --verify salvage/task >/dev/null && fail "$2: a branch was written"
  [ ! -e "$H/ssh.log" ] || fail "$2: a host was contacted"
  [ "$(object_count)" = "$3" ] || fail "$2: objects were written"
  [ "$(index_cksum)" = "$4" ] || fail "$2: the index changed"
}

# dirty_copy: an unpushed commit, a tracked edit, a deleted tracked file, new
# files in a new folder and one ignored file.
dirty_copy() {
  printf 'two\n' > "$WT/b.txt"
  git_q -C "$WT" add b.txt
  git_q -C "$WT" commit -q -m unpushed
  printf 'edited\n' >> "$WT/a.txt"
  rm "$WT/gone.txt"
  mkdir -p "$WT/new/dir"
  printf 'fresh\n' > "$WT/new/dir/file.txt"
  printf 'top\n' > "$WT/untracked.txt"
  printf 'noise\n' > "$WT/build.log"
}

# copy_state: every file's path and bytes, plus HEAD, branch and Git status.
copy_state() {
  (
    cd "$WT" || exit 1
    find . -path ./.git -prune -o -print | LC_ALL=C sort
    find . -path ./.git -prune -o -type f -exec cksum {} + | LC_ALL=C sort
    git rev-parse HEAD
    git symbolic-ref -q HEAD || echo detached
    git status --porcelain=v1 --untracked-files=all
  )
}

salvage() {  # [env assignments...]
  RC=0
  OUT=$(env FM_HOME="$H" PATH="$FAKEBIN:$PATH" FAKE_SSH_LOG="$H/ssh.log" \
    FAKE_REMOTE_HOME="$REMOTE" "$@" bash "$SALVAGE" task 2>&1) || RC=$?
}

field() { sed -n "s/^$1=//p" "$H/data/salvage/task/receipt" 2>/dev/null | head -n 1; }

object_count() {
  git -C "$CLONE" count-objects -v | awk '/^(count|in-pack):/ { n += $2 } END { print n + 0 }'
}

index_cksum() {
  cksum "$(git -C "$WT" rev-parse --path-format=absolute --git-path index)"
}

expect_refused_untouched() {  # <before-state> <what>
  [ "$RC" -eq 1 ] || fail "$2: expected exit 1, got $RC: $OUT"
  assert_contains "$OUT" "REFUSED" "$2: no refusal message"
  [ "$(copy_state)" = "$1" ] || fail "$2: the copy changed"
  [ "$(field result)" != verified ] || fail "$2: a verified receipt was written"
}

test_a_dirty_copy_is_restored_from_the_second_copy() {
  new_case restore
  dirty_copy
  local before restore bundle copy
  before=$(copy_state)
  salvage
  [ "$RC" -eq 0 ] || fail "salvage failed: $OUT"
  [ "$(copy_state)" = "$before" ] || fail "salvage changed the copy"
  assert_equals "$(field result)" verified "receipt result"
  assert_equals "$(field salvage_branch)" salvage/task "salvage branch"
  bundle=$(field bundle)
  copy=$(field second_copy)
  case "$copy" in fleet-two:*) ;; *) fail "second copy is not on the configured host: $copy" ;; esac
  assert_contains "$(cat "$H/ssh.log")" fleet-two "ssh did not reach the configured host"
  cmp -s "$bundle" "$REMOTE/${copy#fleet-two:}" || fail "the second copy differs from the first"
  # Oracle: what the remote already holds plus the second copy alone.
  restore="$TMP_ROOT/restore/restored"
  git_q clone -q "$ORIGIN" "$restore" 2>/dev/null
  git_q -C "$restore" fetch -q "$REMOTE/${copy#fleet-two:}" "salvage/task:refs/heads/r" \
    || fail "the second copy does not restore onto the remote's history"
  git_q -C "$restore" checkout -q r
  diff -r -x .git -x build.log "$restore" "$WT" >/dev/null || fail "restored files differ from the copy"
  [ ! -e "$restore/build.log" ] || fail "an ignored file was saved"
  assert_equals "$(git -C "$CLONE" rev-parse salvage/task^)" "$(git -C "$WT" rev-parse HEAD)" \
    "the snapshot commit does not sit on the copy's head"
  pass "a dirty copy is restored from the second copy and the copy is untouched"
}

test_unpushed_commits_alone_are_saved() {
  new_case commits
  printf 'two\n' > "$WT/b.txt"
  git_q -C "$WT" add b.txt
  git_q -C "$WT" commit -q -m unpushed
  local before head copy
  head=$(git -C "$WT" rev-parse HEAD)
  git -C "$CLONE" branch salvage/task main
  before=$(copy_state)
  salvage
  expect_refused_untouched "$before" "existing branch on a clean copy"
  assert_contains "$OUT" "already exists" "the refusal does not name the existing branch"
  git -C "$CLONE" branch -D -q salvage/task
  salvage
  [ "$RC" -eq 0 ] || fail "salvage failed: $OUT"
  [ "$(copy_state)" = "$before" ] || fail "salvage changed the copy"
  assert_equals "$(field snapshot)" none "a clean copy got a snapshot commit"
  assert_equals "$(field salvage_commit)" "$head" "the branch is not at the copy's head"
  copy=$(field second_copy)
  git_q clone -q "$ORIGIN" "$TMP_ROOT/commits/restored" 2>/dev/null
  git_q -C "$TMP_ROOT/commits/restored" fetch -q "$REMOTE/${copy#fleet-two:}" "salvage/task:refs/heads/r" \
    || fail "the second copy does not restore onto the remote's history"
  assert_equals "$(git -C "$TMP_ROOT/commits/restored" rev-parse r)" "$head" "the restored branch is not the copy's head"
  pass "unpushed commits on a clean copy are saved without a snapshot commit"
}

test_a_detached_copy_gets_a_branch_first() {
  new_case detached
  dirty_copy
  git -C "$WT" checkout -q --detach
  printf 'more\n' >> "$WT/a.txt"
  local before head
  head=$(git -C "$WT" rev-parse HEAD)
  before=$(copy_state)
  salvage
  [ "$RC" -eq 0 ] || fail "salvage failed: $OUT"
  [ "$(copy_state)" = "$before" ] || fail "salvage changed the copy"
  assert_equals "$(git -C "$CLONE" rev-parse salvage/task^)" "$head" "the branch does not start at the detached commit"
  assert_equals "$(git -C "$CLONE" show salvage/task:a.txt)" "$(cat "$WT/a.txt")" "the edit is not on the branch"
  pass "a detached copy is saved on a new salvage branch"
}

test_a_clean_pushed_copy_needs_no_copy() {
  new_case clean
  rm -f "$H/config/salvage-host"
  salvage
  [ "$RC" -eq 0 ] || fail "salvage of a clean pushed copy failed: $OUT"
  assert_equals "$(field result)" verified "receipt result"
  assert_equals "$(field bundle)" none "bundle"
  assert_equals "$(field second_copy)" none "second copy"
  [ ! -e "$H/ssh.log" ] || fail "ssh was called for a copy with nothing to save"
  pass "a clean copy whose head is on the remote needs no snapshot"
}

test_no_configured_host_refuses() {
  new_case nohost
  dirty_copy
  rm -f "$H/config/salvage-host"
  local before objects
  before=$(copy_state)
  objects=$(object_count)
  salvage
  expect_refused_untouched "$before" "no host"
  assert_contains "$OUT" "config/salvage-host" "the refusal does not name the setting"
  [ ! -e "$H/data/salvage/task" ] || fail "a salvage directory was created"
  [ "$(object_count)" = "$objects" ] || fail "objects were written before the host check"
  git -C "$CLONE" rev-parse -q --verify salvage/task >/dev/null && fail "a branch was made before the host check"
  # A clean copy with only an unpushed commit is work to save too.
  new_case nohost-unpushed
  printf 'two\n' > "$WT/b.txt"
  git_q -C "$WT" add b.txt
  git_q -C "$WT" commit -q -m unpushed
  rm -f "$H/config/salvage-host"
  before=$(copy_state)
  objects=$(object_count)
  salvage
  expect_refused_untouched "$before" "no host, unpushed only"
  assert_contains "$OUT" "config/salvage-host" "the refusal does not name the setting"
  [ ! -e "$H/data/salvage/task" ] || fail "a salvage directory was created for unpushed commits"
  [ "$(object_count)" = "$objects" ] || fail "objects were written for unpushed commits with no host"
  git -C "$CLONE" rev-parse -q --verify salvage/task >/dev/null && fail "a branch was made for unpushed commits with no host"
  pass "with no second-copy host configured, salvage refuses before it writes anything"
}

test_size_limits_refuse() {
  new_case size
  dirty_copy
  head -c 300 /dev/zero > "$WT/big.bin"
  local before
  before=$(copy_state)
  salvage FM_TEST_SEAM=1 FM_SALVAGE_MAX_FILE_BYTES=200
  expect_refused_untouched "$before" "file limit"
  assert_contains "$OUT" "big.bin" "the refusal does not name the file"
  salvage FM_TEST_SEAM=1 FM_SALVAGE_MAX_TOTAL_BYTES=100
  expect_refused_untouched "$before" "total limit"
  git -C "$CLONE" rev-parse -q --verify salvage/task >/dev/null && fail "a branch was made before the size check"
  # Without the seam the overrides are ignored and the real limits apply.
  salvage FM_TEST_SEAM= FM_SALVAGE_MAX_FILE_BYTES=200 FM_SALVAGE_MAX_TOTAL_BYTES=100
  [ "$RC" -eq 0 ] || fail "the limits were lowered without the test seam: $OUT"
  pass "an oversized file or snapshot refuses, and only the test seam lowers the limits"
}

test_a_pending_rebase_refuses() {
  new_case rebase
  git_q -C "$WT" checkout -q -b side main
  printf 'side\n' > "$WT/a.txt"
  git_q -C "$WT" commit -q -am side
  git_q -C "$WT" checkout -q fm/task
  printf 'task\n' > "$WT/a.txt"
  git_q -C "$WT" commit -q -am task
  git_q -C "$WT" rebase side >/dev/null 2>&1 && fail "the rebase did not stop"
  local before
  before=$(copy_state)
  salvage
  expect_refused_untouched "$before" "rebase"
  pass "a pending rebase refuses and leaves the copy as it is"
}

test_a_checksum_mismatch_refuses() {
  new_case corrupt
  dirty_copy
  local before
  before=$(copy_state)
  salvage FAKE_SSH_CORRUPT=1
  expect_refused_untouched "$before" "checksum"
  assert_contains "$OUT" "checksum" "the refusal does not name the checksum"
  salvage FAKE_SSH_FAIL=1
  expect_refused_untouched "$before" "unreachable host"
  pass "a second copy that does not match or cannot be written refuses"
}

test_a_bad_repeat_leaves_the_verified_second_copy() {
  new_case repeat-bad
  dirty_copy
  local before remote rb bundle
  before=$(copy_state)
  salvage
  [ "$RC" -eq 0 ] || fail "the first salvage failed: $OUT"
  assert_equals "$(field result)" verified "the first receipt"
  bundle=$(field bundle)
  remote=$(field second_copy)
  rb="$REMOTE/${remote#fleet-two:}"
  cp "$bundle" "$TMP_ROOT/repeat-bad/first.local"
  cp "$rb" "$TMP_ROOT/repeat-bad/first.bundle"
  cp "$H/data/salvage/task/receipt" "$TMP_ROOT/repeat-bad/first.receipt"
  salvage FAKE_SSH_CORRUPT_TMP=1
  [ "$RC" -eq 1 ] || fail "a corrupt repeat was accepted: $OUT"
  assert_contains "$OUT" "checksum" "the refusal does not name the checksum"
  [ "$(copy_state)" = "$before" ] || fail "the copy changed"
  cmp -s "$bundle" "$TMP_ROOT/repeat-bad/first.local" \
    || fail "the local bundle was replaced"
  cmp -s "$H/data/salvage/task/receipt" "$TMP_ROOT/repeat-bad/first.receipt" \
    || fail "the verified receipt was rewritten"
  cmp -s "$rb" "$TMP_ROOT/repeat-bad/first.bundle" \
    || fail "the verified second copy was replaced"
  [ ! -e "$rb.tmp" ] || fail "the corrupt upload was left in place"
  [ ! -e "$bundle.stage" ] || fail "the local staging file was left in place"
  pass "a repeat whose upload does not match leaves the verified second copy in place"
}

test_a_stale_index_stat_is_left_unchanged() {
  local before
  new_case stale-clean
  touch -t 202001010000 "$WT/a.txt"
  before=$(index_cksum)
  salvage
  [ "$RC" -eq 0 ] || fail "a clean copy was not nothing-to-save: $OUT"
  assert_contains "$OUT" "nothing to save" "a stat-only touch counted as work"
  [ "$(index_cksum)" = "$before" ] || fail "nothing-to-save rewrote the copy's index"
  new_case stale-nohost
  printf 'two\n' > "$WT/b.txt"
  git_q -C "$WT" add b.txt
  git_q -C "$WT" commit -q -m unpushed
  rm -f "$H/config/salvage-host"
  touch -t 202001010000 "$WT/a.txt"
  before=$(index_cksum)
  salvage
  [ "$RC" -eq 1 ] || fail "unpushed work with no host was accepted: $OUT"
  assert_contains "$OUT" "config/salvage-host" "the refusal does not name the setting"
  [ "$(index_cksum)" = "$before" ] || fail "a no-host refusal rewrote the copy's index"
  pass "a stale index stat is left unchanged"
}

test_a_failed_rename_leaves_the_local_bundle() {
  new_case rename-fail
  dirty_copy
  local bundle remote rb
  salvage
  [ "$RC" -eq 0 ] || fail "the first salvage failed: $OUT"
  assert_equals "$(field result)" verified "the first receipt"
  bundle=$(field bundle)
  remote=$(field second_copy)
  rb="$REMOTE/${remote#fleet-two:}"
  cp "$bundle" "$TMP_ROOT/rename-fail/first.bundle"
  cp "$H/data/salvage/task/receipt" "$TMP_ROOT/rename-fail/first.receipt"
  cp "$rb" "$TMP_ROOT/rename-fail/first.remote"
  salvage FAKE_SSH_FAIL_RENAME=1
  [ "$RC" -eq 1 ] || fail "a failed rename was accepted: $OUT"
  assert_contains "$OUT" "could not be written" "the refusal does not name the second copy"
  cmp -s "$bundle" "$TMP_ROOT/rename-fail/first.bundle" \
    || fail "the local bundle was replaced before the remote rename"
  cmp -s "$H/data/salvage/task/receipt" "$TMP_ROOT/rename-fail/first.receipt" \
    || fail "the verified receipt was rewritten"
  cmp -s "$rb" "$TMP_ROOT/rename-fail/first.remote" \
    || fail "the verified second copy was replaced"
  [ ! -e "$rb.tmp" ] || fail "the upload was left in place after the rename failed"
  [ ! -e "$bundle.stage" ] || fail "the local staging file was left in place"
  pass "a failed rename leaves the local bundle and the verified second copy"
}

test_a_failed_upload_leaves_no_remote_temp() {
  new_case upload-fail
  dirty_copy
  local bundle remote rb
  salvage
  [ "$RC" -eq 0 ] || fail "the first salvage failed: $OUT"
  assert_equals "$(field result)" verified "the first receipt"
  bundle=$(field bundle)
  remote=$(field second_copy)
  rb="$REMOTE/${remote#fleet-two:}"
  cp "$bundle" "$TMP_ROOT/upload-fail/first.bundle"
  cp "$H/data/salvage/task/receipt" "$TMP_ROOT/upload-fail/first.receipt"
  cp "$rb" "$TMP_ROOT/upload-fail/first.remote"
  salvage FAKE_SSH_FAIL_UPLOAD=1
  [ "$RC" -eq 1 ] || fail "a failed upload was accepted: $OUT"
  assert_contains "$OUT" "could not be written" "the refusal does not name the second copy"
  cmp -s "$bundle" "$TMP_ROOT/upload-fail/first.bundle" \
    || fail "the local bundle was replaced"
  cmp -s "$H/data/salvage/task/receipt" "$TMP_ROOT/upload-fail/first.receipt" \
    || fail "the verified receipt was rewritten"
  cmp -s "$rb" "$TMP_ROOT/upload-fail/first.remote" \
    || fail "the verified second copy was replaced"
  [ ! -e "$rb.tmp" ] || fail "the failed upload was left on the host"
  [ ! -e "$bundle.stage" ] || fail "the local staging file was left in place"
  pass "a failed upload leaves no remote temp and keeps the verified copies"
}

test_an_existing_salvage_branch_is_never_moved() {
  new_case existing
  dirty_copy
  local before mark
  # Other unpushed work already holds the name.
  mark=$(git_q -C "$CLONE" commit-tree -p main -m other "$(git -C "$CLONE" rev-parse 'main^{tree}')")
  git -C "$CLONE" branch salvage/task "$mark"
  before=$(copy_state)
  salvage
  expect_refused_untouched "$before" "existing branch"
  assert_contains "$OUT" "already exists" "the refusal does not name the existing branch"
  assert_equals "$(git -C "$CLONE" rev-parse salvage/task)" "$mark" "the existing branch moved"
  git -C "$CLONE" branch -D -q salvage/task
  salvage
  [ "$RC" -eq 0 ] || fail "salvage failed: $OUT"
  mark=$(git -C "$CLONE" rev-parse salvage/task)
  salvage
  [ "$RC" -eq 0 ] || fail "a repeat run on the same copy failed: $OUT"
  assert_equals "$(git -C "$CLONE" rev-parse salvage/task)" "$mark" "a repeat run moved the branch"
  pass "a salvage branch for other content is never moved, and a repeat run reuses its own"
}

test_another_tasks_pool_slot_refuses() {
  new_case slot
  local pool="$TMP_ROOT/slot/pool" before
  mkdir -p "$pool/s1"
  printf '{}\n' > "$pool/treehouse-state.json"
  git -C "$CLONE" worktree remove --force "$WT"
  WT="$pool/s1/proj"
  git_q -C "$CLONE" worktree add -q "$WT" fm/task 2>/dev/null
  printf 'kind=ship\nproject=%s\nworktree=%s\nbranch=fm/task\n' "$CLONE" "$WT" > "$H/state/task.meta"
  printf 'task=other\nhome=%s\n' "$H" > "$pool/s1/.fm-slot-owner"
  dirty_copy
  before=$(copy_state)
  salvage
  expect_refused_untouched "$before" "pool slot"
  assert_contains "$OUT" "other" "the refusal does not name the claimant"
  pass "a pool slot another task claims is never snapshotted"
}

test_a_nested_repository_refuses() {
  new_case nested
  dirty_copy
  mkdir -p "$WT/vendor/lib"
  git_q -C "$WT/vendor/lib" init -q
  printf 'inner\n' > "$WT/vendor/lib/inner.txt"
  git_q -C "$WT/vendor/lib" add inner.txt
  git_q -C "$WT/vendor/lib" commit -q -m inner
  git_q -C "$WT" add vendor/lib >/dev/null 2>&1
  git_q -C "$WT" commit -q -m "add nested"
  local before objects index
  before=$(copy_state)
  objects=$(object_count)
  index=$(index_cksum)
  salvage
  expect_submodule_refused "$before" "nested repository" "$objects" "$index"
  pass "a nested repository whose files would not be saved refuses"
}

test_an_untracked_embedded_repository_refuses() {
  local where before objects index
  for where in top tracked beside; do
    new_case "embedded-$where"
    case $where in
      top) add_embedded_repo vendor ;;
      tracked)
        mkdir -p "$WT/src"
        printf 'kept\n' > "$WT/src/kept.txt"
        git_q -C "$WT" add src/kept.txt
        git_q -C "$WT" commit -q -m src
        add_embedded_repo src/vendor
        ;;
      beside)
        mkdir -p "$WT/extra"
        printf 'note\n' > "$WT/extra/note.txt"
        add_embedded_repo extra/vendor
        ;;
    esac
    before=$(copy_state)
    objects=$(object_count)
    index=$(index_cksum)
    salvage
    expect_submodule_refused "$before" "embedded repository ($where)" "$objects" "$index"
  done
  pass "an untracked embedded repository refuses with nothing written, wherever it sits"
}

# A name Git quotes (non-ASCII, or a double quote) still has to refuse. The
# extra file sorts after the repository, so a check that only looks at the end
# of the whole listing would miss the repository marker.
test_a_quoted_untracked_embedded_repository_refuses() {
  local where name before objects index
  for where in accent quote; do
    new_case "embedded-$where"
    case $where in
      accent) name='cafés' ;;
      quote) name='ven"dor' ;;
    esac
    add_embedded_repo "$name"
    printf 'note\n' > "$WT/z.txt"
    before=$(copy_state)
    objects=$(object_count)
    index=$(index_cksum)
    salvage
    expect_submodule_refused "$before" "embedded repository ($where)" "$objects" "$index"
  done
  pass "an untracked embedded repository whose name Git quotes refuses with nothing written"
}

test_an_embedded_repository_made_during_the_fetch_refuses() {
  new_case embedded-late
  dirty_copy
  local real_git objects index
  real_git=$(command -v git)
  cat > "$FAKEBIN/git" <<EOF
#!/bin/sh
case " \$* " in
  *" fetch "*)
    if [ ! -e "$WT/late" ]; then
      mkdir -p "$WT/late" && "$real_git" -C "$WT/late" init -q \\
        && printf 'late\\n' > "$WT/late/secret.txt" \\
        && "$real_git" -C "$WT/late" add secret.txt \\
        && "$real_git" -C "$WT/late" -c user.name=t -c user.email=t@example.invalid commit -q -m late
    fi
    ;;
esac
exec "$real_git" "\$@"
EOF
  chmod +x "$FAKEBIN/git"
  objects=$(object_count)
  index=$(index_cksum)
  salvage
  rm -f "$FAKEBIN/git"
  [ "$RC" -eq 1 ] || fail "a repository made during the fetch was accepted: $OUT"
  [ -e "$WT/late/.git" ] || fail "the fetch hook did not run, so this case proves nothing"
  assert_contains "$OUT" "does not handle copies with submodules" "the late repository refusal does not say submodules are unsupported"
  [ ! -e "$H/data/salvage/task" ] || fail "a salvage directory was created for a late repository"
  if git -C "$CLONE" rev-parse -q --verify salvage/task >/dev/null; then fail "a branch was written for a late repository"; fi
  [ ! -e "$H/ssh.log" ] || fail "a host was contacted for a late repository"
  [ "$(object_count)" = "$objects" ] || fail "objects were written for a late repository"
  [ "$(index_cksum)" = "$index" ] || fail "the index changed for a late repository"
  pass "an embedded repository made while salvage fetches refuses before any write"
}

test_a_copy_that_changes_during_salvage_refuses() {
  new_case racing
  dirty_copy
  salvage FAKE_SSH_TOUCH="$WT/untracked.txt"
  [ "$RC" -eq 1 ] || fail "a copy that changed during salvage was accepted: $OUT"
  assert_contains "$OUT" "differ" "the refusal does not say the files differ"
  [ "$(field result)" != verified ] || fail "a verified receipt was written"
  pass "a copy that changes while salvage runs is refused, not half saved"
}

test_a_deltified_edit_is_restored() {
  new_case delta
  seq 1 3000 > "$CLONE/long.txt"
  git_q -C "$CLONE" add long.txt
  git_q -C "$CLONE" commit -q -m long
  git_q -C "$CLONE" push -q origin main 2>/dev/null
  git_q -C "$WT" merge -q --ff-only main
  git_q -C "$WT" push -q origin fm/task 2>/dev/null
  printf 'committed\n' >> "$WT/long.txt"
  git_q -C "$WT" commit -q -am "edit long"
  printf 'working\n' >> "$WT/long.txt"
  local before copy restore
  before=$(copy_state)
  salvage
  [ "$RC" -eq 0 ] || fail "salvage of an edit to a long file failed: $OUT"
  [ "$(copy_state)" = "$before" ] || fail "salvage changed the copy"
  copy=$(field second_copy)
  restore="$TMP_ROOT/delta/restored"
  git_q clone -q "$ORIGIN" "$restore" 2>/dev/null
  git_q -C "$restore" fetch -q "$REMOTE/${copy#fleet-two:}" "salvage/task:refs/heads/r" \
    || fail "the second copy does not restore onto the remote's history"
  git_q -C "$restore" checkout -q r
  cmp -s "$restore/long.txt" "$WT/long.txt" || fail "the restored long file differs from the copy"
  pass "an edit stored as a delta against pushed history is saved and restored exactly"
}

test_a_staged_large_file_refuses() {
  new_case staged
  head -c 300 /dev/zero > "$WT/big.bin"
  git_q -C "$WT" add big.bin
  local before
  before=$(copy_state)
  salvage FM_TEST_SEAM=1 FM_SALVAGE_MAX_FILE_BYTES=200
  expect_refused_untouched "$before" "staged file limit"
  assert_contains "$OUT" "big.bin" "the refusal does not name the staged file"
  pass "a large file that is staged and unchanged since refuses under the file limit"
}

test_a_file_both_staged_and_edited_counts_once() {
  new_case twice
  head -c 3000 /dev/zero > "$WT/s.bin"
  git_q -C "$WT" add s.bin
  head -c 3500 /dev/zero > "$WT/s.bin"
  salvage FM_TEST_SEAM=1 FM_SALVAGE_MAX_TOTAL_BYTES=5000
  [ "$RC" -eq 0 ] || fail "a 3500-byte snapshot refused under a 5000-byte limit: $OUT"
  assert_equals "$(field result)" verified "the snapshot was not verified"
  pass "a file that is staged and edited again counts once toward the snapshot limit"
}

test_a_bundle_missing_an_owed_object_refuses() {
  new_case lacking
  seq 1 3000 > "$WT/f.txt"
  seq 1 3001 > "$WT/h.txt"
  git_q -C "$WT" add f.txt h.txt
  git_q -C "$WT" commit -q -m "two long files"
  local blob tree before
  blob=$(git -C "$WT" rev-parse HEAD:f.txt)
  # A tree that holds only f.txt's blob: the seam rebuilds the bundle's pack
  # without it. The copy's own objects still hold the blob, so every ref check
  # passes and only the bundle's contents show the gap.
  tree=$(printf '100644 blob %s\tf.txt\n' "$blob" | git -C "$WT" mktree)
  before=$(copy_state)
  salvage FM_TEST_SEAM=1 FM_SALVAGE_TEST_PACK_EXCLUDE="$tree"
  expect_refused_untouched "$before" "owed object missing"
  assert_contains "$OUT" "the bundle is missing objects" "the refusal does not name the missing objects"
  salvage FM_TEST_SEAM= FM_SALVAGE_TEST_PACK_EXCLUDE="$tree"
  [ "$RC" -eq 0 ] || fail "the pack was changed without the test seam: $OUT"
  pass "a bundle that lacks an object it owes refuses"
}

test_a_commit_only_on_the_gate_mirror_is_saved() {
  new_case gate
  local gate="$TMP_ROOT/gate/gate.git" head copy
  git_q init -q --bare "$gate"
  git_q -C "$WT" remote add no-mistakes "$gate"
  printf 'two\n' > "$WT/b.txt"
  git_q -C "$WT" add b.txt
  git_q -C "$WT" commit -q -m parked
  git_q -C "$WT" push -q no-mistakes fm/task 2>/dev/null
  head=$(git -C "$WT" rev-parse HEAD)
  salvage
  [ "$RC" -eq 0 ] || fail "salvage failed: $OUT"
  assert_not_contains "$OUT" "nothing to save" "a commit only on the gate mirror counted as pushed"
  assert_equals "$(field salvage_commit)" "$head" "the parked commit is not saved"
  copy=$(field second_copy)
  git_q clone -q "$ORIGIN" "$TMP_ROOT/gate/restored" 2>/dev/null
  git_q -C "$TMP_ROOT/gate/restored" fetch -q "$REMOTE/${copy#fleet-two:}" "salvage/task:refs/heads/r" \
    || fail "the second copy does not restore onto origin's history"
  assert_equals "$(git -C "$TMP_ROOT/gate/restored" rev-parse r)" "$head" "the restored branch is not the parked commit"
  pass "a commit pushed only to the local gate mirror is still saved"
}

test_a_deleted_remote_branch_does_not_count_as_pushed() {
  new_case pruned
  local head
  printf 'two\n' > "$WT/b.txt"
  git_q -C "$WT" add b.txt
  git_q -C "$WT" commit -q -m closed
  git_q -C "$WT" push -q origin fm/task 2>/dev/null
  git_q -C "$CLONE" fetch -q origin
  git_q --git-dir="$ORIGIN" branch -D -q fm/task
  git -C "$WT" rev-parse -q --verify refs/remotes/origin/fm/task >/dev/null || fail "the fixture lost its stale tracking ref"
  head=$(git -C "$WT" rev-parse HEAD)
  salvage
  [ "$RC" -eq 0 ] || fail "salvage failed: $OUT"
  assert_not_contains "$OUT" "nothing to save" "a stale tracking ref counted as pushed"
  assert_equals "$(field salvage_commit)" "$head" "the commit of the deleted branch is not saved"
  git -C "$WT" rev-parse -q --verify refs/remotes/origin/fm/task >/dev/null || fail "salvage pruned the project's own tracking refs"
  pass "a commit whose remote branch was deleted is saved, not treated as pushed"
}

test_a_clean_submodule_refuses() {
  new_case sub-clean
  add_checked_out_submodule
  local before objects index
  before=$(copy_state)
  objects=$(object_count)
  index=$(index_cksum)
  salvage
  expect_submodule_refused "$before" "clean submodule" "$objects" "$index"
  pass "a copy with a clean submodule refuses with nothing written"
}

test_a_dirty_submodule_refuses() {
  new_case sub-dirty
  add_checked_out_submodule
  printf 'changed\n' >> "$WT/vendor/lib.txt"
  printf 'extra\n' > "$WT/vendor/new.txt"
  local before objects index
  before=$(copy_state)
  objects=$(object_count)
  index=$(index_cksum)
  salvage
  expect_submodule_refused "$before" "dirty submodule" "$objects" "$index"
  pass "a copy with a dirty submodule refuses with nothing written"
}

test_a_moved_submodule_commit_refuses() {
  new_case sub-moved
  add_checked_out_submodule
  printf 'moved\n' >> "$WT/vendor/lib.txt"
  git_q -C "$WT/vendor" add lib.txt
  git_q -C "$WT/vendor" commit -q -m moved
  git_q -C "$WT" add vendor
  git_q -C "$WT" commit -q -m "move vendor"
  local before objects index
  before=$(copy_state)
  objects=$(object_count)
  index=$(index_cksum)
  salvage
  expect_submodule_refused "$before" "moved submodule commit" "$objects" "$index"
  pass "a copy with a moved submodule commit refuses with nothing written"
}

test_a_staged_parent_blob_refuses() {
  new_case parent-staged
  stage_index_only "$WT" a.txt
  local before objects
  before=$(copy_state)
  objects=$(object_count)
  salvage
  expect_refused_untouched "$before" "staged parent blob"
  assert_contains "$OUT" "a.txt" "the refusal does not name the staged file"
  [ ! -e "$H/data/salvage/task" ] || fail "a salvage directory was created"
  git -C "$CLONE" rev-parse -q --verify salvage/task >/dev/null && fail "a branch was written"
  [ ! -e "$H/ssh.log" ] || fail "a host was contacted"
  [ "$(object_count)" = "$objects" ] || fail "objects were written"
  pass "a staged blob whose worktree matches HEAD is not certified saved"
}

test_an_unreachable_remote_refuses() {
  new_case unreachable
  dirty_copy
  git_q -C "$WT" remote add mirror "$TMP_ROOT/unreachable/missing.git"
  local before
  before=$(copy_state)
  salvage
  expect_refused_untouched "$before" "unreachable remote"
  assert_contains "$OUT" "remote mirror could not be refreshed" "the refusal does not name the remote"
  pass "a remote that cannot be refreshed refuses and leaves the copy as it is"
}

fm_test_run \
  test_a_dirty_copy_is_restored_from_the_second_copy \
  test_a_detached_copy_gets_a_branch_first \
  test_unpushed_commits_alone_are_saved \
  test_a_clean_pushed_copy_needs_no_copy \
  test_no_configured_host_refuses \
  test_size_limits_refuse \
  test_a_pending_rebase_refuses \
  test_a_checksum_mismatch_refuses \
  test_a_bad_repeat_leaves_the_verified_second_copy \
  test_a_stale_index_stat_is_left_unchanged \
  test_a_failed_rename_leaves_the_local_bundle \
  test_a_failed_upload_leaves_no_remote_temp \
  test_an_existing_salvage_branch_is_never_moved \
  test_another_tasks_pool_slot_refuses \
  test_a_nested_repository_refuses \
  test_a_clean_submodule_refuses \
  test_a_dirty_submodule_refuses \
  test_a_moved_submodule_commit_refuses \
  test_an_untracked_embedded_repository_refuses \
  test_a_quoted_untracked_embedded_repository_refuses \
  test_an_embedded_repository_made_during_the_fetch_refuses \
  test_a_staged_parent_blob_refuses \
  test_a_copy_that_changes_during_salvage_refuses \
  test_a_deltified_edit_is_restored \
  test_a_staged_large_file_refuses \
  test_a_file_both_staged_and_edited_counts_once \
  test_a_bundle_missing_an_owed_object_refuses \
  test_a_commit_only_on_the_gate_mirror_is_saved \
  test_a_deleted_remote_branch_does_not_count_as_pushed \
  test_an_unreachable_remote_refuses
