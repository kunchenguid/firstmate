#!/usr/bin/env bash
# Run with the Worktrunk binary under test on PATH.
set -euo pipefail

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
fm_live_gate default-on FM_WORKTRUNK_TEST wt jq tmux

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-worktrunk-test.XXXXXX")
real_tmux=$(command -v tmux)
socket="$LAB/test.sock"
trap '"$real_tmux" -S "$socket" kill-server 2>/dev/null || true; fm_test_remove_tree "$LAB"; fm_test_cleanup' EXIT

export FM_HOME="$LAB/firstmate"
mkdir -p "$FM_HOME/config" "$LAB/main checkout"
repo="$LAB/main checkout"
git init -q -b main "$repo"
printf '%s\n' 'cache/' '.env.local' > "$repo/.gitignore"
printf 'cache/\n' > "$repo/.worktreeinclude"
git -C "$repo" add .gitignore .worktreeinclude
git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm initial
mkdir "$repo/cache"
printf 'fixture cache\n' > "$repo/cache/object"
printf 'private fixture\n' > "$repo/.env.local"
base=$(git -C "$repo" rev-parse HEAD)

# shellcheck source=bin/fm-worktree-allocator.sh
. "$ROOT/bin/fm-worktree-allocator.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"

mkdir -p "$LAB/no-jq/bin"
for command in git dirname mkdir mktemp; do
  ln -s "$(command -v "$command")" "$LAB/no-jq/bin/$command"
done
if PATH="$LAB/no-jq/bin" fm_worktrunk_allocate "$repo" missing-jq "$FM_HOME" > "$LAB/missing-jq" 2>&1; then
  fail "Worktrunk allocation accepted a missing jq"
fi
grep -F 'allocation requires git and jq' "$LAB/missing-jq"
test ! -e "$LAB/.firstmate-worktrunk"

test "$(fm_worktree_allocator "$FM_HOME/config")" = treehouse
printf 'worktrunk\n' > "$FM_HOME/config/worktree-allocator"
test "$(fm_worktree_allocator "$FM_HOME/config")" = worktrunk
test "$(FM_WORKTREE_ALLOCATOR=treehouse fm_worktree_allocator "$FM_HOME/config")" = treehouse
if FM_WORKTREE_ALLOCATOR=typo fm_worktree_allocator "$FM_HOME/config" >/dev/null 2>&1; then
  echo "unknown allocator accepted" >&2
  exit 1
fi

export FM_FIXTURE_REF_HOOK_LOG="$LAB/ref-hook.log"
mkdir -p "$LAB/hooks"
cat > "$LAB/hooks/reference-transaction" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_FIXTURE_REF_HOOK_LOG"
cat >> "$FM_FIXTURE_REF_HOOK_LOG"
[ "$1" != prepared ]
EOF
chmod +x "$LAB/hooks/reference-transaction"
git -C "$repo" config core.hooksPath "$LAB/hooks"
worktree=$(fm_worktrunk_allocate "$repo" first "$FM_HOME")
second=$(fm_worktrunk_allocate "$repo" second "$FM_HOME" 1)
test "$worktree" != "$second"
test ! -e "$worktree/cache"
cmp "$repo/cache/object" "$second/cache/object"
test ! -e "$second/.env.local"
test "$(git -C "$worktree" rev-parse HEAD)" = "$base"
test "$(git -C "$repo" branch --show-current)" = main
test -z "$(git -C "$worktree" branch --show-current)"
test "$(git -C "$repo" for-each-ref --format='%(refname:short)' refs/heads)" = main
fm_worktrunk_require_owner "$repo" "$worktree" first "$FM_HOME"
test ! -e "$FM_FIXTURE_REF_HOOK_LOG"
if git -C "$repo" branch ordinary-git-operation > "$LAB/hook-probe" 2>&1; then
  fail "the fixture reference hook did not veto an ordinary Git operation"
fi
grep -F 'refs/heads/ordinary-git-operation' "$FM_FIXTURE_REF_HOOK_LOG"
git -C "$repo" config --unset core.hooksPath
pass "Worktrunk allocation bypasses project ref hooks without changing ordinary Git behavior"

if fm_worktrunk_remove "$repo" "$worktree" second "$FM_HOME" 2>/dev/null; then
  echo "removal accepted another task's checkout" >&2
  exit 1
fi
printf 'retain me\n' > "$worktree/unlanded.txt"
if fm_worktrunk_remove "$repo" "$worktree" first "$FM_HOME" 2>/dev/null; then
  echo "removal accepted a dirty checkout" >&2
  exit 1
fi
test -f "$worktree/unlanded.txt"
rm -- "$worktree/unlanded.txt"

# An allocator invoked from an allocated home must leave its child outside
# the parent's reservation so the parent can be removed after the child.
nested=$(fm_worktrunk_allocate "$worktree" nested "$FM_HOME")
fm_worktrunk_remove "$worktree" "$nested" nested "$FM_HOME"

# Changing the default for future allocations must not affect old custody.
printf 'treehouse\n' > "$FM_HOME/config/worktree-allocator"
fm_worktrunk_remove "$repo" "$worktree" first "$FM_HOME"
test ! -e "$worktree"
test -d "$second"
test -z "$(git -C "$repo" status --porcelain)"

detached=$(fm_worktrunk_allocate "$repo" detached "$FM_HOME")
git -C "$detached" -c user.name=Fixture -c user.email=fixture@example.invalid \
  commit -qm 'Detached draft' --allow-empty
detached_commit=$(git -C "$detached" rev-parse HEAD)
if fm_worktrunk_remove "$repo" "$detached" detached "$FM_HOME" --force > "$LAB/detached-refusal" 2>&1; then
  fail "forced removal lost a detached commit"
fi
grep -F 'has no durable ref' "$LAB/detached-refusal"
test "$(git -C "$detached" rev-parse HEAD)" = "$detached_commit"
test -f "${detached%/*}/owner.json"
git -C "$repo" branch recovered-draft "$detached_commit"
fm_worktrunk_remove "$repo" "$detached" detached "$FM_HOME"
test "$(git -C "$repo" rev-parse recovered-draft)" = "$detached_commit"

parent_repo="$LAB/submodule-parent"
fm_git_init_commit "$parent_repo"
git -C "$parent_repo" -c protocol.file.allow=always submodule add -q "$repo" nested
git -C "$parent_repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm 'Add submodule'
submodule_copy=$(fm_worktrunk_allocate "$parent_repo" submodule-draft "$FM_HOME")
git -C "$submodule_copy" -c protocol.file.allow=always submodule update -q --init
git -C "$submodule_copy" config submodule.nested.ignore all
printf 'nested draft\n' > "$submodule_copy/nested/draft"
if fm_worktrunk_remove "$parent_repo" "$submodule_copy" submodule-draft "$FM_HOME" --force \
  > "$LAB/submodule-refusal" 2>&1; then
  fail "forced removal lost a submodule draft"
fi
grep -F 'cannot preserve submodule changes' "$LAB/submodule-refusal"
test "$(cat "$submodule_copy/nested/draft")" = 'nested draft'
test -f "${submodule_copy%/*}/owner.json"

# A checkout recreated at the same path does not inherit the previous owner.
git -C "$repo" worktree remove "$second"
git -C "$repo" worktree add -q --detach "$second" "$base"
if fm_worktrunk_require_owner "$repo" "$second" second "$FM_HOME" 2>/dev/null; then
  echo "replacement checkout inherited a stale owner" >&2
  exit 1
fi
test -d "$second"
printf 'Worktrunk allocation, branch parity, removal and replacement tests passed\n'

# Exercise the executable lifecycle with a private tmux server and a fixture
# command that records its launch directory. No worker account is used.
export HOME="$LAB/user" FM_BACKEND=tmux FM_SPAWN_NO_GUARD=1
export FM_TEST_TMUX="$real_tmux" FM_TEST_TMUX_SOCKET="$socket"
unset TMUX
mkdir -p "$HOME" "$LAB/fakebin" "$FM_HOME"/{data,projects,state}
export PATH="$LAB/fakebin:$PATH"
cat > "$LAB/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -eu
case "$*" in
  *" -l . '"*)
    if [ -n "${FM_TEST_FAILED_DELIVERY:-}" ]; then
      # Model a send that started the worker but returned a transport error.
      copy=$(sed -n 's/^worktree=//p' "$FM_HOME/state/$FM_TEST_FAILED_DELIVERY.meta")
      printf 'worker draft\n' > "$copy/draft"
      exit 1
    fi
    ;;
esac
exec "$FM_TEST_TMUX" -S "$FM_TEST_TMUX_SOCKET" "$@"
SH
cat > "$LAB/fakebin/codex" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  echo 'codex-cli 0.190.0'
  exit 0
fi
printf '%s\n' "$PWD" >> "$FM_HOME/state/fixture-worker-cwd"
SH
cat > "$LAB/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/state/unexpected-treehouse"
exit 1
SH
chmod +x "$LAB/fakebin/"*
touch "$FM_HOME/state/.last-watcher-beat"
project="$FM_HOME/projects/demo"
fm_git_init_commit "$project"
git -C "$project" config user.name 'Firstmate Tests'
git -C "$project" config user.email tests@example.invalid
printf '%s\n' '- demo [local-only] - Worktrunk fixture' > "$FM_HOME/data/projects.md"

spawn_fixture() {
  mkdir -p "$FM_HOME/data/$1"
  printf '# Task\n\n## Captain\x27s intent\nFixture worker.\n\n## Firstmate spec\nRecord the launch directory.\n' \
    > "$FM_HOME/data/$1/brief.md"
  "$ROOT/bin/fm-spawn.sh" "$1" "$project" codex --mode local-only --yolo off
}

id="wt-test-$$"
printf 'worktrunk\n' > "$FM_HOME/config/worktree-allocator"
spawn_fixture "$id"
meta="$FM_HOME/state/$id.meta"
copy=$(sed -n 's/^worktree=//p' "$meta")
grep -Fx 'worktree_allocator=worktrunk' "$meta"
test "$(git -C "$copy" rev-parse HEAD)" = "$(git -C "$project" rev-parse HEAD)"
tmux_pid=$(tmux display-message -p '#{pid}')
export TMUX="$socket,$tmux_pid,0"
printf 'treehouse\n' > "$FM_HOME/config/worktree-allocator"
"$ROOT/bin/fm-spawn.sh" "$id" --relaunch
test "$(sed -n 's/^worktree=//p' "$meta")" = "$copy"
for _ in $(seq 1 50); do
  [ -f "$FM_HOME/state/fixture-worker-cwd" ] &&
    [ "$(grep -Fxc "$copy" "$FM_HOME/state/fixture-worker-cwd")" = 2 ] && break
  sleep 0.1
done
test "$(wc -l < "$FM_HOME/state/fixture-worker-cwd" | tr -d '[:space:]')" = 2
test "$(sort -u "$FM_HOME/state/fixture-worker-cwd")" = "$copy"
branch=$(sed -n 's/^branch=//p' "$meta")
git -C "$copy" -c core.hooksPath=/dev/null switch --quiet --create "$branch"

gitdir=$(git -C "$copy" rev-parse --absolute-git-dir)
mv "$gitdir/firstmate-worktrunk-owner" "$LAB/task-owner"
if "$ROOT/bin/fm-teardown.sh" "$id" > "$LAB/ownership-refusal" 2>&1; then
  fail "teardown accepted a checkout with ambiguous ownership"
fi
grep -F 'cannot verify Worktrunk ownership' "$LAB/ownership-refusal"
test -f "$meta"
test -d "$copy"
mv "$LAB/task-owner" "$gitdir/firstmate-worktrunk-owner"
git -C "$project" worktree move "$copy" "$LAB/moved-copy"
if "$ROOT/bin/fm-teardown.sh" "$id" --force > "$LAB/missing-refusal" 2>&1; then
  fail "forced teardown accepted an allocation whose checkout moved"
fi
grep -F 'cannot verify Worktrunk ownership' "$LAB/missing-refusal"
test -f "$meta"
git -C "$project" worktree move "$LAB/moved-copy" "$copy"
"$ROOT/bin/fm-teardown.sh" "$id"
test ! -e "$meta"
test ! -e "$copy"
git -C "$project" show-ref --verify --quiet "refs/heads/$branch"

failed="wt-send-fail-$$"
if FM_TEST_FAILED_DELIVERY="$failed" FM_WORKTREE_ALLOCATOR=worktrunk \
  spawn_fixture "$failed" > "$LAB/failed-delivery" 2>&1; then
  fail "fixture send reported success"
fi
cat "$LAB/failed-delivery"
failed_meta="$FM_HOME/state/$failed.meta"
test -f "$failed_meta"
failed_copy=$(sed -n 's/^worktree=//p' "$failed_meta")
test "$(cat "$failed_copy/draft")" = 'worker draft'
if "$ROOT/bin/fm-teardown.sh" "$failed" > "$LAB/dirty-refusal" 2>&1; then
  fail "teardown accepted unlanded work after a failed launch delivery"
fi
test -f "$failed_meta"
test -f "$failed_copy/draft"
echo 'mapped change' >> "$failed_copy/README.md"
"$ROOT/bin/fm-teardown.sh" "$failed" --force
test ! -e "$failed_meta"
test ! -e "$failed_copy"
test "$(git -C "$project" show refs/wt-backup/HEAD:draft)" = 'worker draft'
backup=$(git -C "$project" rev-parse refs/wt-backup/HEAD)
collision="wt-collision-$$"
if FM_TEST_FAILED_DELIVERY="$collision" FM_WORKTREE_ALLOCATOR=worktrunk \
  spawn_fixture "$collision" > "$LAB/collision-delivery" 2>&1; then
  fail "fixture send reported success"
fi
collision_meta="$FM_HOME/state/$collision.meta"
collision_copy=$(sed -n 's/^worktree=//p' "$collision_meta")
echo 'second draft' > "$collision_copy/draft"
if "$ROOT/bin/fm-teardown.sh" "$collision" --force > "$LAB/collision-refusal" 2>&1; then
  fail "forced teardown overwrote another detached checkout's backup"
fi
grep -F 'would replace recovery ref refs/wt-backup/HEAD' "$LAB/collision-refusal"
test "$(git -C "$project" rev-parse refs/wt-backup/HEAD)" = "$backup"
test "$(cat "$collision_copy/draft")" = 'second draft'
test -f "$collision_meta"
test -f "${collision_copy%/*}/owner.json"
grep -F "update-ref -d refs/wt-backup/HEAD" "$LAB/collision-refusal"
git -C "$project" branch recovered-detached-draft "$backup"
git -C "$project" update-ref -d refs/wt-backup/HEAD "$backup"
"$ROOT/bin/fm-teardown.sh" "$collision" --force
test ! -e "$collision_meta"
test ! -e "$collision_copy"
test "$(git -C "$project" show recovered-detached-draft:draft)" = 'worker draft'
test "$(git -C "$project" show refs/wt-backup/HEAD:draft)" = 'second draft'
test ! -e "$FM_HOME/state/unexpected-treehouse"
pass "Worktrunk spawn, relaunch, teardown, and ambiguous delivery preserve task custody"

git clone --quiet --shared "$ROOT" "$LAB/firstmate-code"
git -C "$LAB/firstmate-code" branch fixture-base HEAD
other_copy=$(fm_worktrunk_allocate "$LAB/firstmate-code" worker "$FM_HOME")
if FM_ROOT_OVERRIDE="$LAB/firstmate-code" FM_SECONDMATE_CHARTER='Fixture mate' \
  FM_SECONDMATE_SCOPE='Fixture scope' "$ROOT/bin/fm-home-seed.sh" fixture-mate "$other_copy" --no-projects \
  > "$LAB/seed-refusal" 2>&1; then
  fail "secondmate seed accepted another task's checkout"
fi
grep -F 'cannot verify Worktrunk home ownership' "$LAB/seed-refusal"
test ! -e "$other_copy/.fm-secondmate-home"
test ! -e "$FM_HOME/data/secondmates.md"
fm_worktrunk_remove "$LAB/firstmate-code" "$other_copy" worker "$FM_HOME"
pass "Worktrunk secondmate seed refuses to adopt a worker's checkout"

export FM_ROOT_OVERRIDE="$LAB/firstmate-code"
mate=$(fm_worktrunk_allocate "$FM_ROOT_OVERRIDE" retiring-mate "$FM_HOME")
mkdir -p "$mate"/{config,data,projects,state}
printf 'retiring-mate\n' > "$mate/.fm-secondmate-home"
printf 'worktrunk\n' > "$mate/config/worktree-allocator"
"$real_tmux" -S "$socket" new-session -d -s custody-fixture -n fm-retiring-mate
mate_meta="$FM_HOME/state/retiring-mate.meta"
printf '%s\n' 'kind=secondmate' 'backend=tmux' 'window=custody-fixture:fm-retiring-mate' \
  'endpoint_task_id=retiring-mate' 'worktree_allocator=worktrunk' 'mode=local-only' 'spawn_gen=fixture-mate' \
  "worktree=$mate" "home=$mate" "project=$FM_ROOT_OVERRIDE" > "$mate_meta"

expect_retirement_refusal() {
  local diagnostic=$1
  shift
  if "$ROOT/bin/fm-teardown.sh" retiring-mate "$@" > "$LAB/retirement-refusal" 2>&1; then
    fail "retirement succeeded despite $diagnostic"
  fi
  grep -F "$diagnostic" "$LAB/retirement-refusal"
  test -f "$mate_meta"
  test -d "$mate"
}

seeded_project="$mate/projects/demo"
git clone -q "$project" "$seeded_project"
child=$(fm_worktrunk_allocate "$seeded_project" retained-worker "$mate")
enrollment="$seeded_project/.git/firstmate-worktrunk-project.json"
test -f "$enrollment"
rm -- "$enrollment" # Simulate a legacy clone with a surviving allocation.
if FM_HOME="$mate" "$ROOT/bin/fm-worktrunk-adopt.sh" "$seeded_project" "$child" another-task; then
  fail "legacy adoption accepted a mismatched task"
fi
test ! -e "$enrollment"
FM_HOME="$mate" "$ROOT/bin/fm-worktrunk-adopt.sh" "$seeded_project" "$child" retained-worker
FM_HOME="$mate" "$ROOT/bin/fm-worktrunk-adopt.sh" "$seeded_project" "$child" retained-worker
expect_retirement_refusal 'unresolved Worktrunk allocation'
expect_retirement_refusal 'unresolved Worktrunk allocation' --force
fm_worktrunk_require_owner "$seeded_project" "$child" retained-worker "$mate"

child_meta="$mate/state/retained-worker.meta"
printf '%s\n' 'kind=scout' 'backend=tmux' 'window=custody-fixture:fm-retained-worker' \
  'endpoint_task_id=retained-worker' 'worktree_allocator=worktrunk' \
  "worktree=$child" "project=$seeded_project" > "$child_meta"
printf 'unpublished draft\n' > "$child/draft"
expect_retirement_refusal 'would delete recovery data for retained-worker' --force
test "$(cat "$child/draft")" = 'unpublished draft'
test -f "$child_meta"
rm -- "$child/draft"

git -C "$seeded_project" switch -q -c local-draft
git -C "$seeded_project" -c user.name=Fixture -c user.email=fixture@example.invalid \
  commit -qm unpublished --allow-empty
unpublished=$(git -C "$seeded_project" rev-parse HEAD)
printf 'treehouse\n' > "$mate/config/worktree-allocator"
expect_retirement_refusal 'would delete unpublished Git history' --force
test "$(git -C "$seeded_project" rev-parse refs/heads/local-draft)" = "$unpublished"
git -C "$seeded_project" switch -q -
# Simulate a lost native removal reply. The releasing journal must survive.
FM_FIXTURE_WT=$(command -v wt)
export FM_FIXTURE_WT
mkdir -p "$LAB/lost-reply-bin" "$LAB/refuse-remove-bin"
cat > "$LAB/lost-reply-bin/wt" <<'EOF'
#!/usr/bin/env bash
"$FM_FIXTURE_WT" "$@" || exit $?
[ "${3:-}" != remove ]
EOF
chmod +x "$LAB/lost-reply-bin/wt"
if PATH="$LAB/lost-reply-bin:$PATH" fm_worktrunk_remove "$seeded_project" "$child" retained-worker "$mate"; then
  fail "the removal fixture failed to lose its reply"
fi
test ! -e "$child"
test -f "${child%/*}/owner.json"
fm_worktrunk_finish_release "$seeded_project" "$child" retained-worker "$mate"
test ! -e "${child%/*}"
fm_worktrunk_finish_release "$seeded_project" "$child" retained-worker "$mate"
rm -- "$child_meta"
git -C "$seeded_project" update-ref refs/remotes/origin/stale-draft "$unpublished"
expect_retirement_refusal 'would delete unpublished Git history'
expect_retirement_refusal 'would delete unpublished Git history' --force
test "$(git -C "$seeded_project" rev-parse refs/heads/local-draft)" = "$unpublished"
git -C "$project" fetch -q "$seeded_project" local-draft:refs/heads/recovered-draft

# A moved worktree still owns its administrative marker even when its original
# checkout path is absent. Leave the releasing journal in place until the copy
# can be addressed again.
moving=$(fm_worktrunk_allocate "$seeded_project" moving-worker "$mate")
cat > "$LAB/refuse-remove-bin/wt" <<'EOF'
#!/usr/bin/env bash
[ "${3:-}" != remove ] || exit 1
exec "$FM_FIXTURE_WT" "$@"
EOF
chmod +x "$LAB/refuse-remove-bin/wt"
if PATH="$LAB/refuse-remove-bin:$PATH" fm_worktrunk_remove "$seeded_project" "$moving" moving-worker "$mate"; then
  fail "native removal refusal unexpectedly succeeded"
fi
git -C "$seeded_project" worktree move "$moving" "$LAB/moved-worker"
if fm_worktrunk_finish_release "$seeded_project" "$moving" moving-worker "$mate"; then
  fail "release replay accepted a moved Worktrunk checkout"
fi
test -f "${moving%/*}/owner.json"
test -d "$LAB/moved-worker"
git -C "$seeded_project" worktree move "$LAB/moved-worker" "$moving"
fm_worktrunk_remove "$seeded_project" "$moving" moving-worker "$mate"
pass "release replay preserves the journal of a moved checkout"

# Tags can make a detached worker releasable without making its history
# available in a surviving clone.
tagged=$(fm_worktrunk_allocate "$seeded_project" tagged-worker "$mate")
git -C "$tagged" -c user.name=Fixture -c user.email=fixture@example.invalid commit --allow-empty -qm tagged-draft
git -C "$tagged" tag draft-only
fm_worktrunk_remove "$seeded_project" "$tagged" tagged-worker "$mate"
expect_retirement_refusal 'would delete unpublished Git history'
git -C "$seeded_project" tag -d draft-only
printf 'first stash\n' >> "$seeded_project/README.md"
git -C "$seeded_project" -c user.name=Fixture -c user.email=fixture@example.invalid stash push -qm first
printf 'second stash\n' >> "$seeded_project/README.md"
git -C "$seeded_project" -c user.name=Fixture -c user.email=fixture@example.invalid stash push -qm second
older_stash=$(git -C "$seeded_project" rev-parse 'stash@{1}')
git -C "$seeded_project" branch fixture-newest-stash refs/stash
git -C "$project" fetch -q "$seeded_project" fixture-newest-stash:refs/heads/recovered-stash
git -C "$seeded_project" branch -D fixture-newest-stash
test "$(git -C "$project" rev-parse recovered-stash)" = "$(git -C "$seeded_project" rev-parse refs/stash)"
if git -C "$project" cat-file -e "$older_stash^{commit}" 2>/dev/null; then
  fail "the surviving origin already contains the older stash"
fi
expect_retirement_refusal 'would delete unpublished Git history'
test "$(git -C "$seeded_project" rev-parse 'stash@{1}')" = "$older_stash"
git -C "$seeded_project" stash clear
pass "retirement preserves only-copy tags and stash history"

git -C "$project" commit --allow-empty -qm ancestor-under-test
ancestor=$(git -C "$project" rev-parse HEAD)
git -C "$project" commit --allow-empty -qm published-tip
git -C "$seeded_project" pull -q --ff-only
git clone -q --depth=1 --no-single-branch "file://$project" "$LAB/shallow-origin"
# A clone advertises only local heads. Publish every fixture branch so missing
# branch tips cannot independently cause the refusal below.
while IFS= read -r branch; do
  git -C "$LAB/shallow-origin" update-ref "refs/heads/$branch" "refs/remotes/origin/$branch"
done < <(git -C "$project" for-each-ref --format='%(refname:short)' refs/heads)
test "$(git ls-remote --heads "$LAB/shallow-origin")" = "$(git ls-remote --heads "$project")"
test "$(git -C "$LAB/shallow-origin" rev-parse --is-shallow-repository)" = true
if git -C "$LAB/shallow-origin" cat-file -e "$ancestor^{commit}" 2>/dev/null; then
  fail "the shallow origin contains the ancestor under test"
fi
git -C "$seeded_project" branch ancestor-only "$ancestor"
git -C "$seeded_project" remote set-url origin "$LAB/shallow-origin"
expect_retirement_refusal 'would delete unpublished Git history'
expect_retirement_refusal 'would delete unpublished Git history' --force
test "$(git -C "$seeded_project" rev-parse ancestor-only)" = "$ancestor"
git -C "$seeded_project" remote set-url origin "$project"
pass "retirement preserves history missing from a shallow origin"

printf 'worktrunk\n' > "$mate/config/worktree-allocator"
FM_HOME="$mate" FM_ROOT_OVERRIDE="$mate" FM_SECONDMATE_CHARTER='Fixture nested mate' \
  FM_SECONDMATE_SCOPE='Fixture scope' "$ROOT/bin/fm-home-seed.sh" seeded-mate - --no-projects
expect_retirement_refusal 'registered secondmate home'
expect_retirement_refusal 'registered secondmate home' --force
nested_home=$(sed -n 's/.*(home: \([^;]*\);.*/\1/p' "$mate/data/secondmates.md")
test "$(cat "$nested_home/.fm-secondmate-home")" = seeded-mate
fm_worktrunk_require_owner "$mate" "$nested_home" seeded-mate "$mate"
pass "Worktrunk retirement preserves unresolved allocations, drafts, and seeded homes"
fm_worktrunk_remove "$mate" "$nested_home" seeded-mate "$mate"
rm -- "$mate/data/secondmates.md"
git -C "$seeded_project" worktree add -q --detach "$LAB/unrecorded-copy"
expect_retirement_refusal 'would remove the Git store for unresolved checkout'
expect_retirement_refusal 'would remove the Git store for unresolved checkout' --force
test -d "$LAB/unrecorded-copy"
git -C "$seeded_project" worktree remove "$LAB/unrecorded-copy"
# A parent-owned receipt can bind evidence inside the retiring Worktrunk home.
artifact="$mate/state/retirement-evidence.txt"
printf 'retirement evidence\n' > "$artifact"
hash=$(sha256sum < "$artifact" | awk '{ print $1 }')
touch "$FM_HOME/state/receiver.meta"
"$ROOT/bin/fm-delegated.sh" register --task retiring-mate --deliverable report \
  --artifact "$artifact" --heartbeat-secs 60 --silence-secs 300
"$ROOT/bin/fm-delegated.sh" handoff --task retiring-mate --id retirement-evidence --receiver receiver \
  --path "$artifact" --hash "$hash" --alt-dir "$LAB/hosted" --location read
expect_retirement_refusal 'cleanup deferred: handoff retirement-evidence'
expect_retirement_refusal 'cleanup deferred: handoff retirement-evidence' --force
test -f "$artifact"
mv "$FM_HOME/state/receiver.inbox/001.msg" "$FM_HOME/state/receiver.inbox/handled/"
"$ROOT/bin/fm-teardown.sh" retiring-mate
test ! -e "$mate"
test ! -f "$mate_meta"
test "$(git -C "$project" rev-parse recovered-draft)" = "$unpublished"
pass "retirement succeeds when the surviving origin contains all enrolled clone history"
"$ROOT/bin/fm-delegated.sh" view | grep -F 'handoff=retirement-evidence state=read'
pass "Worktrunk home retirement retains handed-off evidence until receipt"
