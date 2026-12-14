#!/usr/bin/env bash
# Behavior tests for fm-fleet-sync.sh drift handling.
#
# fm-fleet-sync fast-forwards a clone that is cleanly on its default branch. This
# suite pins the two behavioral additions on top of that:
#   - the one safe drift self-heals: a clean, detached HEAD that holds no unique
#     commits (it is an ancestor of origin/<default>) and whose <default> is free
#     to check out is re-attached and then fast-forwarded ("recovered:").
#   - every other off-default state is left untouched and reported as a loud,
#     quantified "STUCK: ... N commits behind ... - needs attention" warning
#     instead of a quiet skip.
# The pre-existing fast-forward / already-current / local-only / no-origin paths
# must be unchanged, and bootstrap must relay the new outcomes as FLEET_SYNC lines.
#
# It also pins the clone-root guard: a plain directory under projects/ resolves,
# through git's upward repository discovery, to the ENCLOSING repository - in a
# firstmate home, the firstmate checkout itself - so it must be skipped by name
# with the enclosing repo left untouched, in both the whole-fleet and
# single-project forms, while a symlinked clone dir still syncs.
#
# It also pins the orphaned .git/packed-refs.lock recovery in the fetch step
# (fetch_with_packed_refs_lock_guard, backed by bin/fm-lock-lib.sh's shared
# staleness proof): a provably-stale lock is retried then removed and the clone
# syncs (with a "recovered:" summary on stdout so a session-start refresh, which
# discards stderr, still surfaces it); a live lock (fake lsof holder) is never
# removed and the sync fails loudly; a live process merely holding the clone
# worktree dir as its cwd also blocks removal (the clone-dir liveness check); a
# transient lock that self-clears is retried without a force-remove; and any
# non-packed-refs.lock fetch failure keeps today's behavior with no retry.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity fmtest fmtest@example.invalid

TMP_ROOT=$(fm_test_tmproot fm-fleet-sync-tests)
HOME_N=0

# --- fixtures ---------------------------------------------------------------

# new_home: fresh isolated FM_HOME with an empty projects/ dir. Each test gets its
# own so the whole-fleet form never sees another test's clones.
new_home() {
  HOME_N=$((HOME_N + 1))
  local h="$TMP_ROOT/home-$HOME_N"
  mkdir -p "$h/projects"
  printf '%s\n' "$h"
}

commit_file() {
  local dir=$1 file=$2 content=$3 msg=$4
  printf '%s\n' "$content" > "$dir/$file"
  git -C "$dir" add "$file"
  git -C "$dir" commit -qm "$msg"
}

# build_pair <home> <name>: create projects/<name>, a clone of a fresh bare origin
# with one commit on main, plus a side "work-<name>" repo wired to that origin for
# advancing it later. Portable branch naming (no init -b) for older git.
build_pair() {
  local home=$1 name=$2 work remote clone remote_abs
  work="$home/work-$name"
  remote="$home/remotes/$name.git"
  clone="$home/projects/$name"
  mkdir -p "$home/remotes"

  git init -q "$work"
  git -C "$work" symbolic-ref HEAD refs/heads/main
  commit_file "$work" file.txt v0 C0

  git clone --quiet --bare "$work" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$work" remote add origin "file://$remote_abs"
  git -C "$work" push -q -u origin main

  git clone --quiet "file://$remote_abs" "$clone"
  printf '%s\n' "$clone"
}

# advance_origin <home> <name> <msg>: push one more commit to <name>'s origin via
# its work repo, so the clone (until it fetches) is one commit behind origin/main.
advance_origin() {
  local home=$1 name=$2 msg=$3 work
  work="$home/work-$name"
  commit_file "$work" file.txt "$msg" "$msg"
  git -C "$work" push -q origin main
}

head_sha() { git -C "$1" rev-parse HEAD; }

assert_expected_provider() {
  local home=$1 checkout=$2 expected=$3 actual
  actual=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$home/data" \
    bash -c '. "$1"; fm_forge_detect_provider "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$checkout")
  [ "$actual" = "$expected" ] \
    || fail "expected $checkout to classify as $expected before sync, got: $actual"
}

snapshot_clone_state() {
  local project=$1 output=$2 head
  {
    if head=$(git -C "$project" symbolic-ref -q HEAD 2>/dev/null); then
      printf 'HEAD=%s\n' "$head"
    else
      printf 'HEAD=%s\n' "$(git -C "$project" rev-parse -q --verify HEAD 2>/dev/null || true)"
    fi
    printf '%s\n' REFS
    git -C "$project" for-each-ref --format='%(refname) %(objectname)'
    printf '%s\n' WORKTREE
    git -C "$project" status --porcelain --untracked-files=all
  } > "$output"
}

# run_sync <home> [args...]: run fleet-sync against an isolated home, stdout only.
run_sync() {
  local home=$1
  shift
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" "$@" 2>/dev/null
}

# build_enclosing_home <name>: an FM_HOME that is itself nested inside another git
# repository - firstmate's own layout, where projects/ sits inside the firstmate
# checkout. The enclosing repo is a clean clone of a bare origin that is one commit
# ahead, so a sync that walked git discovery UP out of projects/<dir> would find a
# fast-forward available and visibly take it. Echoes the enclosing repo, which is
# also the home. Its work tree is left pristine so the only thing under projects/
# is what the test puts there.
build_enclosing_home() {
  local name=$1 root work remote enclosing remote_abs
  root="$TMP_ROOT/enclosing-$name"
  work="$root/work"
  remote="$root/remote.git"
  enclosing="$root/enclosing"
  mkdir -p "$root"

  git init -q "$work"
  git -C "$work" symbolic-ref HEAD refs/heads/main
  printf '/projects/\n' > "$work/.gitignore"
  git -C "$work" add .gitignore
  commit_file "$work" AGENTS.md v0 C0

  git clone --quiet --bare "$work" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$work" remote add origin "file://$remote_abs"
  git -C "$work" push -q -u origin main

  git clone --quiet "file://$remote_abs" "$enclosing"
  commit_file "$work" AGENTS.md v1 C1
  git -C "$work" push -q origin main

  mkdir -p "$enclosing/projects"
  printf '%s\n' "$enclosing"
}

# --- packed-refs.lock fixtures ----------------------------------------------

# build_packed_prunable <home> <name>: like build_pair, but the clone has PACKED
# refs plus a local `feature` branch tracking a since-deleted origin/feature, so a
# fetch --prune must rewrite packed-refs - which an orphaned .git/packed-refs.lock
# blocks with Git's "Unable to create '...packed-refs.lock': File exists". origin/main
# is advanced by one commit so a successful sync fast-forwards. Echoes the clone path.
build_packed_prunable() {
  local home=$1 name=$2 work remote clone remote_abs
  work="$home/work-$name"
  remote="$home/remotes/$name.git"
  clone="$home/projects/$name"
  mkdir -p "$home/remotes"

  git init -q "$work"
  git -C "$work" symbolic-ref HEAD refs/heads/main
  commit_file "$work" file.txt v0 C0
  git clone --quiet --bare "$work" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$work" remote add origin "file://$remote_abs"
  git -C "$work" push -q -u origin main
  git -C "$work" push -q origin main:refs/heads/feature

  git clone --quiet "file://$remote_abs" "$clone"
  git -C "$clone" branch -q feature origin/feature
  commit_file "$work" file.txt v1 C1
  git -C "$work" push -q origin main
  git -C "$work" push -q origin --delete feature
  git -C "$clone" pack-refs --all
  printf '%s\n' "$clone"
}

plant_packed_refs_lock() { : > "$1/.git/packed-refs.lock"; }

# lsof shims mirror tests/fm-teardown.test.sh: no-holder (provably free), a live
# holder, and an lsof error. Written into a per-home fakebin/ prepended to PATH.
lsof_no_holder() {
  cat > "$1/lsof" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$1/lsof"
}
lsof_live_holder() {
  cat > "$1/lsof" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$1/lsof"
}

# lsof shim: a holder ONLY for $FLEET_TEST_LIVE_DIR (a live `git -C <clone>` keeping
# its cwd there), and no holder of the lock file itself - the exact window the
# clone-dir liveness check must cover.
lsof_holds_only_live_dir() {
  cat > "$1/lsof" <<'SH'
#!/usr/bin/env bash
target=
for a in "$@"; do case "$a" in --|-*) ;; *) target=$a ;; esac; done
[ -n "${FLEET_TEST_LIVE_DIR:-}" ] && [ "$target" = "$FLEET_TEST_LIVE_DIR" ] && exit 0
exit 1
SH
  chmod +x "$1/lsof"
}

# git shim: fail the FIRST `fetch` with the packed-refs.lock signature and drop
# the lock (simulating the dying ref-rewrite finishing), then delegate every
# later call - including the retried fetch - to the real git so the sync completes.
git_transient_packed_refs_lock() {
  cat > "$1/git" <<'SH'
#!/usr/bin/env bash
real=${REAL_GIT_FOR_TEST:?}
dir=; is_fetch=0
for a in "$@"; do [ "$a" = fetch ] && is_fetch=1; done
prev=
for a in "$@"; do [ "$prev" = -C ] && dir=$a; prev=$a; done
if [ "$is_fetch" = 1 ]; then
  n=$(cat "${GIT_FETCH_COUNTER:?}" 2>/dev/null || echo 0); n=$(( n + 1 ))
  printf '%s\n' "$n" > "$GIT_FETCH_COUNTER"
  if [ "$n" -eq 1 ]; then
    lock="$dir/.git/packed-refs.lock"
    echo "error: could not delete reference refs/remotes/origin/feature: Unable to create '$lock': File exists." >&2
    rm -f "$lock"
    exit 1
  fi
fi
exec "$real" "$@"
SH
  chmod +x "$1/git"
}

# run_sync_guarded <home> <fakebin> <outfile> <errfile> [args...]: run fleet-sync
# with the fakebin on PATH and stdout/stderr captured separately. Per-test knobs
# (FM_FLEET_SYNC_PACKED_REFS_LOCK_*, GIT_FETCH_COUNTER) are read from the caller's
# exported environment.
run_sync_guarded() {
  local home=$1 fakebin=$2 outf=$3 errf=$4 realgit
  shift 4
  realgit=$(command -v git)
  PATH="$fakebin:$PATH" REAL_GIT_FOR_TEST="$realgit" \
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-fleet-sync.sh" "$@" >"$outf" 2>"$errf"
}

# --- tests ------------------------------------------------------------------

test_detached_clean_ancestor_recovers() {
  local home clone out before after
  home=$(new_home)
  clone=$(build_pair "$home" alpha)
  advance_origin "$home" alpha C1
  before=$(head_sha "$clone")
  # Detach at the clone's main (C0), an ancestor of the now-advanced origin/main.
  git -C "$clone" checkout --detach --quiet

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "alpha: recovered: re-attached main, synced" "detached-clean-ancestor reports recovered"
  assert_not_contains "$out" "STUCK" "recovered case is not flagged STUCK"
  [ "$(git -C "$clone" symbolic-ref --short HEAD 2>/dev/null)" = "main" ] \
    || fail "expected re-attach to main, HEAD still detached"
  after=$(head_sha "$clone")
  [ "$after" != "$before" ] || fail "expected fast-forward after re-attach, HEAD unchanged"
  [ "$after" = "$(git -C "$clone" rev-parse origin/main)" ] \
    || fail "expected HEAD at origin/main after recovery"
  pass "detached clean ancestor is re-attached and fast-forwarded (recovered)"
}

test_detached_unique_commit_is_stuck_untouched() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" beta)
  git -C "$clone" checkout --detach --quiet
  commit_file "$clone" extra.txt unique "local unique work"
  before=$(head_sha "$clone")
  advance_origin "$home" beta C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "beta: STUCK:" "detached-with-unique-commit reports STUCK"
  assert_contains "$out" "unique commits" "STUCK names the unique-commit state"
  assert_contains "$out" "commits behind origin/main - needs attention" "STUCK is quantified"
  assert_not_contains "$out" "recovered" "unique-commit case is never recovered"
  [ "$(head_sha "$clone")" = "$before" ] || fail "expected unique-commit detached HEAD left untouched"
  pass "detached HEAD with unique commits is reported STUCK and left untouched"
}

test_detached_clean_ancestor_with_diverged_local_default_is_stuck_untouched() {
  local home clone out before local_main
  home=$(new_home)
  clone=$(build_pair "$home" beta-local-default)
  commit_file "$clone" local.txt local "local divergent main commit"
  local_main=$(git -C "$clone" rev-parse main)
  git -C "$clone" checkout --detach --quiet HEAD^
  before=$(head_sha "$clone")
  advance_origin "$home" beta-local-default C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "beta-local-default: STUCK:" "diverged local default reports STUCK"
  assert_contains "$out" "local main diverged from origin/main" "STUCK names the unsafe local default"
  assert_not_contains "$out" "recovered" "diverged local default is never recovered"
  [ "$(head_sha "$clone")" = "$before" ] || fail "detached HEAD was moved"
  ! git -C "$clone" symbolic-ref -q HEAD >/dev/null || fail "clone re-attached to local default"
  [ "$(git -C "$clone" rev-parse main)" = "$local_main" ] || fail "local default branch was moved"
  pass "detached clean ancestor with diverged local default is reported STUCK and left untouched"
}

test_dirty_is_stuck_untouched() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" gamma)
  advance_origin "$home" gamma C1
  before=$(head_sha "$clone")
  printf 'uncommitted edit\n' >> "$clone/file.txt"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "gamma: STUCK:" "dirty clone reports STUCK"
  assert_contains "$out" "uncommitted changes" "STUCK names the dirty state"
  assert_contains "$out" "1 commits behind origin/main" "STUCK quantifies how far behind"
  [ "$(head_sha "$clone")" = "$before" ] || fail "dirty clone HEAD was moved"
  grep -q "uncommitted edit" "$clone/file.txt" || fail "dirty working-tree change was discarded"
  pass "dirty working tree is reported STUCK and left untouched"
}

test_non_default_branch_is_stuck_untouched() {
  local home clone out
  home=$(new_home)
  clone=$(build_pair "$home" delta)
  git -C "$clone" checkout -q -b feature
  advance_origin "$home" delta C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "delta: STUCK: on branch feature" "non-default branch reports STUCK with branch name"
  assert_contains "$out" "commits behind origin/main - needs attention" "STUCK is quantified"
  assert_not_contains "$out" "recovered" "named branch is never auto-changed"
  [ "$(git -C "$clone" symbolic-ref --short HEAD)" = "feature" ] || fail "named branch checkout was changed"
  pass "non-default named branch is reported STUCK and left untouched"
}

test_diverged_is_stuck_untouched() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" epsilon)
  # Local main gains its own commit; origin advances down a different line.
  commit_file "$clone" local.txt local "local divergent commit"
  before=$(head_sha "$clone")
  advance_origin "$home" epsilon C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "epsilon: STUCK:" "diverged clone reports STUCK"
  assert_contains "$out" "diverged main" "STUCK names the diverged state"
  assert_contains "$out" "commits behind origin/main - needs attention" "STUCK is quantified"
  [ "$(head_sha "$clone")" = "$before" ] || fail "diverged clone was moved"
  pass "diverged default branch is reported STUCK and left untouched"
}

test_on_default_clean_behind_fast_forwards() {
  local home clone out
  home=$(new_home)
  clone=$(build_pair "$home" zeta)
  advance_origin "$home" zeta C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "zeta: synced" "on-default clean behind fast-forwards as before"
  assert_not_contains "$out" "recovered" "ordinary fast-forward is not labelled recovered"
  assert_not_contains "$out" "STUCK" "ordinary fast-forward is not flagged STUCK"
  [ "$(head_sha "$clone")" = "$(git -C "$clone" rev-parse origin/main)" ] || fail "clone was not fast-forwarded"
  pass "on-default clean behind clone still fast-forwards"
}

test_already_current_unchanged() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" eta)
  before=$(head_sha "$clone")

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "eta: already current" "already-current clone reports unchanged"
  assert_not_contains "$out" "STUCK" "already-current is not flagged STUCK"
  assert_not_contains "$out" "recovered" "already-current is not labelled recovered"
  [ "$(head_sha "$clone")" = "$before" ] || fail "already-current clone was moved"
  pass "already-current clone is reported unchanged"
}

test_no_origin_skipped() {
  local home clone out
  home=$(new_home)
  clone="$home/projects/theta"
  git init -q "$clone"
  git -C "$clone" symbolic-ref HEAD refs/heads/main
  commit_file "$clone" file.txt v0 C0

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "theta: skipped: no origin remote" "no-origin clone is skipped as before"
  assert_not_contains "$out" "STUCK" "no-origin skip is not escalated to STUCK"
  pass "no-origin clone is skipped (benign), not flagged STUCK"
}

test_unknown_origin_is_skipped_even_when_invoked_directly() {
  local home project out before after
  home="$TMP_ROOT/unknown-origin"
  mkdir -p "$home/projects"
  project="$home/projects/unknown"
  mkdir -p "$project"
  git init -q "$project"
  git -C "$project" remote add origin https://code.example/team/project.git
  before="$home/unknown-before"
  after="$home/unknown-after"
  snapshot_clone_state "$project" "$before"

  out=$(run_sync "$home")
  snapshot_clone_state "$project" "$after"

  [ -z "$out" ] || fail "direct fleet-sync must silently skip an unsupported origin, got: $out"
  cmp -s "$before" "$after" || fail "direct fleet-sync mutated an unsupported-origin clone"
  pass "direct fleet-sync fails closed for unsupported forge origins"
}

test_explicit_gerrit_binding_allows_sync() {
  local home clone out remote_url
  home=$(new_home)
  clone=$(build_pair "$home" gerrit-project)
  advance_origin "$home" gerrit-project C1
  remote_url=$(git -C "$clone" remote get-url origin)
  git -C "$clone" remote set-url origin ssh://review.example:29418/team/project
  git -C "$clone" config url."$remote_url".insteadOf ssh://review.example:29418/team/project
  mkdir -p "$home/data"
  printf -- '- gerrit-project [no-mistakes forge=gerrit] - review project (added 2026-09-15)\n' \
    > "$home/data/projects.md"
  assert_expected_provider "$home" "$clone" gerrit
  snapshot_clone_state "$clone" "$home/gerrit-before"

  out=$(run_sync "$home" "$clone")
  snapshot_clone_state "$clone" "$home/gerrit-after"

  assert_contains "$out" "gerrit-project: synced" \
    "an explicit Gerrit binding must allow the normal clone refresh path"
  [ "$(head_sha "$clone")" = "$(git -C "$clone" rev-parse origin/main)" ] \
    || fail "an explicit Gerrit binding did not fast-forward the clone"
  ! cmp -s "$home/gerrit-before" "$home/gerrit-after" \
    || fail "an explicit Gerrit binding reported sync without changing clone state"
  pass "direct fleet-sync honors an explicit Gerrit binding"
}

test_explicit_legacy_bindings_allow_sync() {
  local home clone forge host remote_url origin_url
  home=$(new_home)
  mkdir -p "$home/data"
  for forge in forgejo external; do
    clone=$(build_pair "$home" "$forge-project")
    advance_origin "$home" "$forge-project" C1
    remote_url=$(git -C "$clone" remote get-url origin)
    case "$forge" in
      forgejo) host=forge.example ;;
      external) host=review.example ;;
    esac
    origin_url="https://$host/$forge-project.git"
    git -C "$clone" remote set-url origin "$origin_url"
    git -C "$clone" config url."$remote_url".insteadOf "$origin_url"
    printf -- '- %s-project [no-mistakes forge=%s] - review project (added 2026-09-15)\n' "$forge" "$forge" \
      >> "$home/data/projects.md"
    assert_expected_provider "$home" "$clone" "$forge"
    snapshot_clone_state "$clone" "$home/$forge-before"
  done

  out=$(run_sync "$home")
  for forge in forgejo external; do
    snapshot_clone_state "$home/projects/$forge-project" "$home/$forge-after"
  done
  assert_contains "$out" "forgejo-project: synced" \
    "an explicit Forgejo binding must allow clone refresh"
  assert_contains "$out" "external-project: synced" \
    "an explicit external binding must allow clone refresh"
  [ "$(head_sha "$home/projects/forgejo-project")" = "$(git -C "$home/work-forgejo-project" rev-parse HEAD)" ] \
    || fail "Forgejo binding did not fast-forward the unknown-origin clone"
  [ "$(head_sha "$home/projects/external-project")" = "$(git -C "$home/work-external-project" rev-parse HEAD)" ] \
    || fail "external binding did not fast-forward the unknown-origin clone"
  for forge in forgejo external; do
    ! cmp -s "$home/$forge-before" "$home/$forge-after" \
      || fail "$forge binding reported sync without changing clone state"
  done
  pass "direct fleet-sync honors explicit Forgejo and external bindings"
}

test_explicit_binding_does_not_cross_same_basename() {
  local home canonical foreign remote_url origin_url before out
  home=$(new_home)
  canonical=$(build_pair "$home" collision)
  remote_url=$(git -C "$canonical" remote get-url origin)
  mkdir -p "$home/foreign"
  foreign="$home/foreign/collision"
  git clone --quiet "$remote_url" "$foreign"
  origin_url="https://unrecognized.example/team/collision.git"
  git -C "$canonical" remote set-url origin "$origin_url"
  git -C "$canonical" config url."$remote_url".insteadOf "$origin_url"
  git -C "$foreign" remote set-url origin "$origin_url"
  mkdir -p "$home/data"
  printf -- '- collision [no-mistakes forge=external] - review project (added 2026-09-15)\n' \
    > "$home/data/projects.md"
  advance_origin "$home" collision C1
  assert_expected_provider "$home" "$canonical" external
  out=$(run_sync "$home" "$canonical")
  assert_contains "$out" "collision: synced" \
    "the registered clone must still sync through its explicit forge binding"
  before=$(head_sha "$foreign")

  assert_expected_provider "$home" "$foreign" unknown
  out=$(run_sync "$home" "$foreign")

  [ -z "$out" ] || fail "an unrelated same-basename clone must be skipped silently, got: $out"
  [ "$(head_sha "$foreign")" = "$before" ] \
    || fail "an explicit binding crossed into an unrelated same-basename clone"
  pass "explicit forge bindings stay scoped to registered checkout paths"
}

test_explicit_binding_survives_registered_symlink() {
  local home clone remote_url origin_url out
  home=$(new_home)
  clone=$(build_pair "$home" symlinked)
  advance_origin "$home" symlinked C1
  remote_url=$(git -C "$clone" remote get-url origin)
  mv "$clone" "$home/real-symlinked"
  ln -s "$home/real-symlinked" "$clone"
  origin_url="https://unrecognized.example/team/symlinked.git"
  git -C "$clone" remote set-url origin "$origin_url"
  git -C "$clone" config url."$remote_url".insteadOf "$origin_url"
  mkdir -p "$home/data"
  printf -- '- symlinked [no-mistakes forge=external] - review project (added 2026-09-15)\n' \
    > "$home/data/projects.md"
  assert_expected_provider "$home" "$clone" external
  snapshot_clone_state "$clone" "$home/symlinked-before"

  out=$(run_sync "$home")
  snapshot_clone_state "$clone" "$home/symlinked-after"

  assert_contains "$out" "symlinked: synced" \
    "an explicit binding must apply to its registered symlinked clone"
  [ "$(head_sha "$clone")" = "$(git -C "$home/work-symlinked" rev-parse HEAD)" ] \
    || fail "the registered symlinked clone did not fast-forward"
  ! cmp -s "$home/symlinked-before" "$home/symlinked-after" \
    || fail "a registered symlink binding reported sync without changing clone state"
  pass "explicit forge bindings survive registered symlink paths"
}

test_registered_symlink_physical_path_preserves_posture_refusal() {
  local home clone physical out before after
  home=$(new_home)
  clone=$(build_pair "$home" symlink-posture)
  physical="$home/real-symlink-posture"
  mv "$clone" "$physical"
  ln -s "$physical" "$clone"
  git -C "$physical" remote set-url origin https://review.example/team/project.git
  mkdir -p "$home/data"
  printf -- '- symlink-posture [local-only forge=gerrit] - local work (added 2026-09-15)\n' \
    > "$home/data/projects.md"
  assert_expected_provider "$home" "$physical" registry-refused
  before="$home/symlink-posture-before"
  after="$home/symlink-posture-after"
  snapshot_clone_state "$physical" "$before"

  out=$(run_sync "$home" "$physical")
  snapshot_clone_state "$physical" "$after"

  assert_contains "$out" "skipped: registry entry does not resolve to a delivery posture" \
    "a physical path to a registered symlink target must preserve the posture refusal"
  assert_contains "$out" "bin/fm-project-mode.sh symlink-posture" \
    "the posture refusal must name the canonical registry project"
  cmp -s "$before" "$after" \
    || fail "a refused physical symlink target must remain unchanged"
  pass "registered symlink physical paths preserve posture refusals"
}

test_custom_git_ssh_command_fails_closed_for_sync() {
  local home clone custom out before after
  home=$(new_home)
  clone=$(build_pair "$home" custom-ssh-sync)
  advance_origin "$home" custom-ssh-sync C1
  custom="$home/custom.conf"
  printf '%s\n' 'Host github.com' '  HostName review.example' > "$custom"
  git -C "$clone" remote set-url origin git@github.com:example/project.git
  git -C "$clone" config core.sshCommand "ssh -F $custom"
  assert_expected_provider "$home" "$clone" unknown
  before="$home/custom-ssh-before"
  after="$home/custom-ssh-after"
  snapshot_clone_state "$clone" "$before"

  out=$(run_sync "$home" "$clone")
  snapshot_clone_state "$clone" "$after"

  [ -z "$out" ] || fail "sync must skip an unsupported effective custom SSH host, got: $out"
  cmp -s "$before" "$after" || fail "sync mutated a clone whose custom SSH host was unsupported"
  pass "fleet-sync fails closed for repository custom SSH transport"
}

test_unsupported_ssh_include_fails_closed_for_sync() {
  local home clone out before after provider tilde

  home=$(new_home)
  clone=$(build_pair "$home" unsupported-include-sync)
  advance_origin "$home" unsupported-include-sync C1
  git -C "$clone" remote set-url origin git@github.com:example/project.git
  mkdir -p "$home/.ssh"
  tilde=$(printf '\176')
  printf '%s\n' "Include ${tilde}otheruser/.ssh/config" > "$home/.ssh/config"
  provider=$(HOME="$home" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    bash -c '. "$1"; fm_forge_detect_provider "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$clone")
  [ "$provider" = unknown ] || fail "unsupported SSH Include must classify as unknown, got: $provider"
  before="$home/unsupported-include-before"
  after="$home/unsupported-include-after"
  snapshot_clone_state "$clone" "$before"

  out=$(HOME="$home" run_sync "$home" "$clone")
  snapshot_clone_state "$clone" "$after"

  [ -z "$out" ] || fail "sync must skip an unsupported SSH Include, got: $out"
  cmp -s "$before" "$after" || fail "sync mutated a clone with unsupported SSH Include syntax"
  pass "fleet-sync fails closed for unsupported SSH Include expansion"
}

test_local_only_skipped() {
  local home clone out
  home=$(new_home)
  clone=$(build_pair "$home" iota)
  advance_origin "$home" iota C1
  mkdir -p "$home/data"
  printf -- '- iota [local-only] - test project (added 2026-06-27)\n' > "$home/data/projects.md"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "iota: skipped: local-only project" "local-only clone is skipped as before"
  assert_not_contains "$out" "STUCK" "local-only skip is not escalated to STUCK"
  pass "local-only clone is skipped (benign), not flagged STUCK"
}

# A registry entry the parser refuses resolves to no posture at all, so sync must
# skip the clone rather than fall back to the default posture: reading a refusal
# as "no-mistakes" is how a local-only clone would be fetched and fast-forwarded.
test_unresolvable_registry_posture_skipped() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" "omicron project")
  advance_origin "$home" "omicron project" C1
  before=$(head_sha "$clone")
  mkdir -p "$home/data"
  printf -- '- omicron project [local-only forge=githb] - test project (added 2026-06-27)\n' > "$home/data/projects.md"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "omicron project: skipped: registry entry does not resolve to a delivery posture" \
    "a refused registry entry was not reported as a skip"
  assert_contains "$out" "bin/fm-project-mode.sh omicron\\ project for the refusal" \
    "a refused spaced registry entry must have a copy-paste-safe remediation command"
  assert_not_contains "$out" "STUCK" "a refused registry entry was escalated to STUCK"
  [ "$(head_sha "$clone")" = "$before" ] || fail "a clone whose registry entry was refused was still fast-forwarded"
  pass "a clone whose registry entry the parser refuses is skipped, never synced on the default posture"
}

test_single_project_by_bare_name_resolves() {
  local home out
  home=$(new_home)
  build_pair "$home" kappa >/dev/null
  advance_origin "$home" kappa C1

  out=$(run_sync "$home" "kappa")

  assert_contains "$out" "kappa: synced" "bare project name resolves against the home's projects dir"
  pass "single-project form accepts a bare project name"
}

test_single_project_by_bare_name_ignores_cwd_shadow() {
  local home cwd out
  home=$(new_home)
  build_pair "$home" mu >/dev/null
  advance_origin "$home" mu C1
  cwd="$home/shadow"
  mkdir -p "$cwd/mu"

  out=$(cd "$cwd" && run_sync "$home" "mu")

  assert_contains "$out" "mu: synced" "bare project name prefers the home's projects dir"
  assert_not_contains "$out" "skipped: not a git repo" "bare project name ignores a cwd shadow directory"
  pass "single-project bare name resolution is not cwd-sensitive"
}

test_single_project_by_projects_relative_name_resolves() {
  local home out
  home=$(new_home)
  build_pair "$home" lambda >/dev/null
  advance_origin "$home" lambda C1

  out=$(run_sync "$home" "projects/lambda")

  assert_contains "$out" "lambda: synced" "projects/<name> form resolves against the home's projects dir"
  pass "single-project form accepts a projects/<name> relative name"
}

test_single_project_by_projects_relative_name_ignores_cwd_shadow() {
  local home cwd out
  home=$(new_home)
  build_pair "$home" nu >/dev/null
  advance_origin "$home" nu C1
  cwd="$home/shadow"
  mkdir -p "$cwd/projects/nu"

  out=$(cd "$cwd" && run_sync "$home" "projects/nu")

  assert_contains "$out" "nu: synced" "projects/<name> form prefers the home's projects dir"
  assert_not_contains "$out" "skipped: not a git repo" "projects/<name> form ignores a cwd shadow directory"
  pass "single-project projects/<name> resolution is not cwd-sensitive"
}

test_single_project_unresolvable_name_still_skips() {
  local home out
  home=$(new_home)

  out=$(run_sync "$home" "does-not-exist")

  assert_contains "$out" "skipped: not a directory" "an unresolvable name still hits the existing not-a-directory skip"
  pass "single-project form leaves a genuinely bad name unresolved"
}

test_whole_fleet_form() {
  local home behind current out
  home=$(new_home)
  behind=$(build_pair "$home" fleet-behind)
  advance_origin "$home" fleet-behind C1
  current=$(build_pair "$home" fleet-current)

  # Whole-fleet form: no project-dir argument.
  out=$(run_sync "$home")

  assert_contains "$out" "fleet-behind: synced" "whole-fleet form syncs a behind clone"
  assert_contains "$out" "fleet-current: already current" "whole-fleet form reports a current clone"
  : "$behind $current"
  pass "whole-fleet form processes every clone under projects/"
}

# A fast-forward that cannot create its output temp file must be reported for
# that project and must not abort the rest of the run.
test_fast_forward_temp_file_failure_is_reported_and_run_continues() {
  local home first second out
  home=$(new_home)
  first=$(build_pair "$home" tmpfail-a)
  advance_origin "$home" tmpfail-a C1
  second=$(build_pair "$home" tmpfail-b)
  advance_origin "$home" tmpfail-b C1

  out=$(TMPDIR="$home/no-such-tmpdir" run_sync "$home")

  assert_contains "$out" "tmpfail-a: skipped: fast-forward failed" "first project reports the failed fast-forward"
  assert_contains "$out" "tmpfail-b: skipped: fast-forward failed" "run continues to the next project"
  : "$first $second"
  pass "a fast-forward temp-file failure is reported per project and the run continues"
}

test_bootstrap_relays_recovered_and_stuck() {
  local home stuck rec out
  home=$(new_home)
  # A clone we will leave STUCK (dirty), and one that self-heals (detached-clean-ancestor).
  stuck=$(build_pair "$home" stuck-clone)
  advance_origin "$home" stuck-clone C1
  printf 'dirty\n' >> "$stuck/file.txt"
  rec=$(build_pair "$home" rec-clone)
  advance_origin "$home" rec-clone C1
  git -C "$rec" checkout --detach --quiet

  # Full bootstrap: no state/ dir -> secondmate sync no-ops; no .env -> X mode off.
  # We only assert the fleet-sync relay lines; other detect lines are irrelevant.
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)

  assert_contains "$out" "FLEET_SYNC: stuck-clone: STUCK:" "bootstrap relays the STUCK outcome"
  assert_contains "$out" "FLEET_SYNC: rec-clone: recovered:" "bootstrap relays the recovered outcome"
  pass "bootstrap relays recovered: and STUCK: fleet-sync outcomes"
}

# --- interrupted fast-forward tests -----------------------------------------

# git_slow_merge <fakebin>: git shim that marks $FF_STARTED_MARKER when a merge
# starts and then holds it for a while before running it, so a test can deliver
# bootstrap's process-group TERM while the fast-forward is in progress.
git_slow_merge() {
  cat > "$1/git" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = merge ]; then
    : > "${FF_STARTED_MARKER:?}"
    sleep 2
    break
  fi
done
exec "${REAL_GIT_FOR_TEST:?}" "$@"
SH
  chmod +x "$1/git"
}

test_bootstrap_group_kill_lets_started_fast_forward_finish() {
  local home fakebin clone marker out pid rc=0 tries=0 realgit
  home=$(new_home)
  fakebin="$home/fb-slowmerge"; mkdir -p "$fakebin"
  git_slow_merge "$fakebin"
  clone=$(build_pair "$home" ffkill)
  advance_origin "$home" ffkill C1
  marker="$home/ff-started"
  out="$home/ffkill.out"
  realgit=$(command -v git)

  # Same shape as bin/fm-bootstrap.sh fleet_sync: a job-control background run
  # whose whole process group gets TERM once the timeout passes.
  set -m
  PATH="$fakebin:$PATH" REAL_GIT_FOR_TEST="$realgit" FF_STARTED_MARKER="$marker" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-fleet-sync.sh" "$clone" >"$out" 2>/dev/null &
  pid=$!
  set +m
  while [ ! -e "$marker" ] && [ "$tries" -lt 500 ]; do
    sleep 0.02
    tries=$((tries + 1))
  done
  [ -e "$marker" ] || fail "fast-forward never started"
  kill -TERM "-$pid" 2>/dev/null || fail "could not signal the fleet-sync process group"
  wait "$pid" || rc=$?

  [ "$rc" -eq 143 ] || fail "expected fleet-sync to honor the deferred TERM (exit 143), got $rc"
  assert_contains "$(cat "$out")" "ffkill: synced" "the started fast-forward is reported"
  [ "$(head_sha "$clone")" = "$(git -C "$clone" rev-parse origin/main)" ] \
    || fail "fast-forward did not complete after the group TERM"
  [ -z "$(git -C "$clone" status --porcelain)" ] || fail "clone left dirty after the group TERM"
  pass "a group TERM during a started fast-forward lets it finish and leaves the clone consistent"
}

# build_interrupted_ff <home> <name>: a clone whose working tree was left part way
# through `git merge --ff-only` to origin/main: ORIG_HEAD written, HEAD and index
# still old, one file deleted, one changed and one new file written, and one new
# file only partly written. Echoes the clone path; the target is origin/main.
build_interrupted_ff() {
  local home=$1 name=$2 work clone target
  clone=$(build_pair "$home" "$name")
  work="$home/work-$name"
  commit_file "$work" old.txt old "add old"
  git -C "$work" push -q origin main
  git -C "$clone" pull -q --ff-only
  printf 'v1\n' > "$work/file.txt"
  printf 'aaa\n' > "$work/a.txt"
  printf 'bbbbbbbbbb\n' > "$work/b.txt"
  git -C "$work" rm -q old.txt
  git -C "$work" add file.txt a.txt b.txt
  git -C "$work" commit -qm C2
  git -C "$work" push -q origin main
  git -C "$clone" fetch -q origin
  target=$(git -C "$clone" rev-parse origin/main)
  git -C "$clone" update-ref ORIG_HEAD HEAD
  rm "$clone/old.txt"
  git -C "$clone" show "$target:a.txt" > "$clone/a.txt"
  printf 'bbb' > "$clone/b.txt"
  git -C "$clone" show "$target:file.txt" > "$clone/file.txt"
  printf '%s\n' "$clone"
}

test_interrupted_fast_forward_is_reported_with_recovery() {
  local home clone out target before cmd
  home=$(new_home)
  clone=$(build_interrupted_ff "$home" iff)
  target=$(git -C "$clone" rev-parse origin/main)
  before=$(head_sha "$clone")
  # Origin moves on after the interruption; the report must still name the
  # commit the interrupted run was moving to.
  advance_origin "$home" iff C3

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "iff: STUCK: interrupted fast-forward on main" "interrupted fast-forward is named"
  assert_contains "$out" "reset --hard $target" "report gives the recovery command for the interrupted target"
  assert_contains "$out" "2 commits behind origin/main" "report stays quantified"
  assert_not_contains "$out" "uncommitted changes" "interrupted fast-forward is not reported as ordinary dirty work"
  [ "$(head_sha "$clone")" = "$before" ] || fail "interrupted clone HEAD was moved"
  [ "$(cat "$clone/b.txt")" = bbb ] || fail "partly written file was touched"

  cmd=${out##*finish it with: }
  eval "$cmd" >/dev/null
  [ "$(head_sha "$clone")" = "$target" ] || fail "recovery command did not land on the interrupted target"
  [ -z "$(git -C "$clone" status --porcelain)" ] || fail "recovery command left the clone dirty"
  pass "interrupted fast-forward is reported with its recovery command and left untouched"
}

test_interrupted_fast_forward_with_crlf_checkout_is_reported() {
  local home clone work out target
  home=$(new_home)
  clone=$(build_pair "$home" iffcrlf)
  work="$home/work-iffcrlf"
  printf '* text eol=crlf\n' > "$clone/.git/info/attributes"
  printf 'one\ntwo\nthree\n' > "$work/b.txt"
  git -C "$work" add b.txt
  git -C "$work" commit -qm C2
  git -C "$work" push -q origin main
  git -C "$clone" fetch -q origin
  target=$(git -C "$clone" rev-parse origin/main)
  git -C "$clone" update-ref ORIG_HEAD HEAD
  # Cut off mid-file after a CRLF line ending, as git writes it in checkout form.
  printf 'one\r\ntwo\r\n' > "$clone/b.txt"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "iffcrlf: STUCK: interrupted fast-forward on main" "a CRLF partial write is named an interrupted fast-forward"
  assert_contains "$out" "reset --hard $target" "CRLF report gives the recovery command"
  pass "an interrupted fast-forward under CRLF checkout rules is reported with its recovery command"
}

test_interrupted_fast_forward_with_real_edit_stays_dirty() {
  local home clone out
  home=$(new_home)
  clone=$(build_interrupted_ff "$home" iffedit)
  printf 'hand edit\n' >> "$clone/a.txt"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "iffedit: STUCK: on branch main with uncommitted changes" "a real edit keeps the ordinary dirty report"
  assert_not_contains "$out" "interrupted fast-forward" "a real edit is never offered the reset recovery"
  grep -q "hand edit" "$clone/a.txt" || fail "hand edit was discarded"
  pass "an interrupted-looking tree with a real edit is still reported as dirty work"
}

# --- packed-refs.lock guard tests -------------------------------------------

test_orphaned_stale_packed_refs_lock_recovers() {
  local home fakebin clone out err
  home=$(new_home)
  fakebin="$home/fb-lockstale"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_packed_prunable "$home" lockstale)
  plant_packed_refs_lock "$clone"
  lsof_no_holder "$fakebin"           # provably no live holder
  out="$home/out-lockstale"; err="$home/err-lockstale"

  set +e
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=2 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" lockstale
  set -e

  assert_grep "removed provably-stale packed-refs lock" "$err" \
    "stale lock: guard did not force-remove the provably-stale lock"
  assert_grep "fetch succeeded after stale packed-refs lock cleanup" "$err" \
    "stale lock: fetch did not succeed after cleanup"
  assert_contains "$(cat "$out")" "lockstale: synced" "stale lock: clone did not sync after recovery"
  assert_grep "recovered: removed a stale packed-refs lock" "$out" \
    "stale lock: recovery summary not emitted on stdout (bootstrap relays stdout, discards stderr)"
  assert_absent "$clone/.git/packed-refs.lock" "stale lock: lock should be gone after removal"
  [ "$(git -C "$clone" rev-parse HEAD)" = "$(git -C "$clone" rev-parse origin/main)" ] \
    || fail "stale lock: clone HEAD not at origin/main after recovery"
  pass "orphaned provably-stale packed-refs.lock is cleared and the clone syncs"
}

test_live_packed_refs_lock_is_never_removed() {
  local home fakebin clone out err before
  home=$(new_home)
  fakebin="$home/fb-locklive"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_packed_prunable "$home" locklive)
  plant_packed_refs_lock "$clone"
  lsof_live_holder "$fakebin"         # a live process holds the lock/.git open
  before=$(head_sha "$clone")
  out="$home/out-locklive"; err="$home/err-locklive"

  set +e
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=2 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" locklive
  set -e

  assert_grep "is not provably stale" "$err" "live lock: guard did not explain the refusal"
  assert_no_grep "removed provably-stale packed-refs lock" "$err" \
    "live lock: guard force-removed a live lock"
  assert_contains "$(cat "$out")" "locklive: skipped: fetch failed" "live lock: fleet-sync did not skip"
  assert_present "$clone/.git/packed-refs.lock" "live lock: lock must never be removed"
  [ "$(head_sha "$clone")" = "$before" ] || fail "live lock: clone was advanced despite the refusal"
  pass "a live packed-refs.lock is never removed and the sync fails loudly"
}

test_live_git_cwd_in_clone_dir_blocks_removal() {
  local home fakebin clone out err before
  home=$(new_home)
  fakebin="$home/fb-lockcwd"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_packed_prunable "$home" lockcwd)
  plant_packed_refs_lock "$clone"
  # Nobody holds the lock file, but a live process holds the clone worktree as its
  # cwd - the narrow race where git closed packed-refs.lock but has not yet exited.
  lsof_holds_only_live_dir "$fakebin"
  before=$(head_sha "$clone")
  out="$home/out-lockcwd"; err="$home/err-lockcwd"

  set +e
  FLEET_TEST_LIVE_DIR="$clone" \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=2 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" lockcwd
  set -e

  assert_grep "is not provably stale" "$err" "clone-cwd holder: guard did not refuse"
  assert_no_grep "removed provably-stale packed-refs lock" "$err" \
    "clone-cwd holder: guard removed a lock while a live process held the clone dir"
  assert_present "$clone/.git/packed-refs.lock" "clone-cwd holder: lock must not be removed"
  [ "$(head_sha "$clone")" = "$before" ] || fail "clone-cwd holder: clone was advanced despite the refusal"
  pass "a live process holding the clone worktree dir blocks lock removal (clone-dir liveness)"
}

test_transient_packed_refs_lock_self_clears() {
  local home fakebin clone out err counter
  home=$(new_home)
  fakebin="$home/fb-locktrans"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_packed_prunable "$home" locktrans)
  plant_packed_refs_lock "$clone"
  git_transient_packed_refs_lock "$fakebin"   # fail once + drop lock, then real git
  counter="$home/git-fetch-count"; : > "$counter"
  out="$home/out-locktrans"; err="$home/err-locktrans"

  set +e
  GIT_FETCH_COUNTER="$counter" \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=3 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" locktrans
  set -e

  assert_grep "cleared on its own" "$err" "transient lock: guard did not report the self-clear"
  assert_no_grep "removed provably-stale packed-refs lock" "$err" \
    "transient lock: guard force-removed a lock that only needed patience"
  assert_contains "$(cat "$out")" "locktrans: synced" "transient lock: clone did not sync after self-clear"
  assert_grep "recovered: packed-refs lock cleared on its own" "$out" \
    "transient lock: recovery summary not emitted on stdout"
  assert_absent "$clone/.git/packed-refs.lock" "transient lock: lock should be gone after self-clear"
  pass "a transient packed-refs.lock that self-clears is retried without a force-remove"
}

test_non_clone_dir_never_syncs_the_enclosing_repo() {
  local home before out after
  home=$(build_enclosing_home nonclone)
  # A worktree container, not a clone: the repo is one level BELOW it.
  mkdir -p "$home/projects/not-a-clone/wt"
  before=$(head_sha "$home")

  out=$(run_sync "$home")
  after=$(head_sha "$home")

  assert_contains "$out" "not-a-clone: skipped: not a clone root" \
    "a non-repo directory under projects/ must be skipped by name"
  assert_not_contains "$out" "not-a-clone: synced" \
    "a non-repo directory must never be reported as a synced project"
  [ "$before" = "$after" ] || \
    fail "fleet-sync fast-forwarded the enclosing repo ($before -> $after) under a project's label"
  pass "a non-repo directory under projects/ never fast-forwards the enclosing repo"
}

test_non_clone_dir_named_directly_never_syncs_the_enclosing_repo() {
  local home before out after
  home=$(build_enclosing_home nonclonedirect)
  mkdir -p "$home/projects/not-a-clone"
  before=$(head_sha "$home")

  out=$(run_sync "$home" not-a-clone)
  after=$(head_sha "$home")

  assert_contains "$out" "not-a-clone: skipped: not a clone root" \
    "the single-project form must apply the same clone-root guard"
  [ "$before" = "$after" ] || \
    fail "the single-project form fast-forwarded the enclosing repo ($before -> $after)"
  pass "the single-project form also refuses a directory that is not its own clone root"
}

test_symlinked_clone_still_syncs() {
  local home clone out
  home=$(new_home)
  clone=$(build_pair "$home" sigma)
  advance_origin "$home" sigma C1
  # A symlinked clone dir is a real clone root and must not be mistaken for a
  # directory nested in someone else's repo.
  mv "$clone" "$home/real-sigma"
  ln -s "$home/real-sigma" "$clone"

  out=$(run_sync "$home")

  assert_contains "$out" "sigma: synced" "a symlinked clone must still fast-forward"
  pass "the clone-root guard accepts a symlinked clone directory"
}

test_clone_root_named_by_another_spelling_still_syncs() {
  local home clone fakebin alias out
  home=$(new_home)
  clone=$(build_pair "$home" tau)
  advance_origin "$home" tau C1
  fakebin="$home/fb-rootalias"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  # git reports the clone's own root through an alias that is the same directory
  # but a different string, as it does on a case-insensitive volume when the home
  # was recorded with other casing. A symlink stands in for the case difference so
  # the test also holds on a case-sensitive filesystem.
  alias="$home/root-alias"
  ln -s "$clone" "$alias"
  cat > "$fakebin/git" <<'SH'
#!/usr/bin/env bash
real=${REAL_GIT_FOR_TEST:?}
case " $* " in
  *" rev-parse --show-toplevel "*) printf '%s\n' "${ROOT_ALIAS_FOR_TEST:?}"; exit 0 ;;
esac
exec "$real" "$@"
SH
  chmod +x "$fakebin/git"
  out="$home/out"; err="$home/err"

  ROOT_ALIAS_FOR_TEST="$alias" run_sync_guarded "$home" "$fakebin" "$out" "$err" tau || true

  assert_contains "$(cat "$out")" "tau: synced" \
    "a clone root that git names with another spelling must still fast-forward"
  assert_not_contains "$(cat "$out")" "not a clone root" \
    "the guard must compare the directory itself, not the spelling of its path"
  pass "the clone-root guard accepts a root named by a different spelling of the same directory"
}

test_non_signature_fetch_failure_is_not_retried() {
  local home fakebin clone out err
  home=$(new_home)
  fakebin="$home/fb-locknonsig"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_pair "$home" locknonsig)
  advance_origin "$home" locknonsig C1
  git -C "$clone" remote set-url origin "file://$home/remotes/does-not-exist.git"
  out="$home/out-locknonsig"; err="$home/err-locknonsig"

  set +e
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=3 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" locknonsig
  set -e

  assert_contains "$(cat "$out")" "locknonsig: skipped: fetch failed" "non-signature: fleet-sync did not report the fetch failure"
  assert_no_grep "waiting" "$err" "non-signature: a non-lock failure was wrongly retried"
  assert_no_grep "packed-refs lock" "$err" "non-signature: a non-lock failure entered the lock guard"
  pass "a non-packed-refs.lock fetch failure keeps today's behavior (no retry)"
}

test_detached_clean_ancestor_recovers
test_detached_unique_commit_is_stuck_untouched
test_detached_clean_ancestor_with_diverged_local_default_is_stuck_untouched
test_dirty_is_stuck_untouched
test_non_default_branch_is_stuck_untouched
test_diverged_is_stuck_untouched
test_on_default_clean_behind_fast_forwards
test_already_current_unchanged
test_no_origin_skipped
test_unknown_origin_is_skipped_even_when_invoked_directly
test_explicit_gerrit_binding_allows_sync
test_explicit_legacy_bindings_allow_sync
test_explicit_binding_does_not_cross_same_basename
test_explicit_binding_survives_registered_symlink
test_registered_symlink_physical_path_preserves_posture_refusal
test_custom_git_ssh_command_fails_closed_for_sync
test_unsupported_ssh_include_fails_closed_for_sync
test_local_only_skipped
test_unresolvable_registry_posture_skipped
test_single_project_by_bare_name_resolves
test_single_project_by_bare_name_ignores_cwd_shadow
test_single_project_by_projects_relative_name_resolves
test_single_project_by_projects_relative_name_ignores_cwd_shadow
test_single_project_unresolvable_name_still_skips
test_whole_fleet_form
test_fast_forward_temp_file_failure_is_reported_and_run_continues
test_bootstrap_relays_recovered_and_stuck
test_bootstrap_group_kill_lets_started_fast_forward_finish
test_interrupted_fast_forward_is_reported_with_recovery
test_interrupted_fast_forward_with_crlf_checkout_is_reported
test_interrupted_fast_forward_with_real_edit_stays_dirty
test_orphaned_stale_packed_refs_lock_recovers
test_live_packed_refs_lock_is_never_removed
test_live_git_cwd_in_clone_dir_blocks_removal
test_transient_packed_refs_lock_self_clears
test_non_signature_fetch_failure_is_not_retried
test_non_clone_dir_never_syncs_the_enclosing_repo
test_non_clone_dir_named_directly_never_syncs_the_enclosing_repo
test_symlinked_clone_still_syncs
test_clone_root_named_by_another_spelling_still_syncs
