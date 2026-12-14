#!/usr/bin/env bash
# Behavioral coverage for automatic linked-worktree cleanup.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CLEAN="$ROOT/bin/fm-worktree-cleanup.sh"
TMP_ROOT=$(fm_test_tmproot fm-worktree-cleanup)
SECRET='FM_ENV_SECRET_9f3a'
PR_URL='https://github.com/example/repo/pull/7'

make_case() {
  local name=$1 dir
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/state" "$dir/bin"
  printf '%s\n' "$dir"
}

install_gh() {
  local dir=$1
  mkdir -p "$dir"
  cat > "$dir/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_TEST_GH_LOG:?}"
if [ "${FM_TEST_GH_RC:-0}" != 0 ]; then
  exit "$FM_TEST_GH_RC"
fi
cat "${FM_TEST_GH_JSON_FILE:?}"
SH
  chmod +x "$dir/gh"
}

install_orca() {
  local dir=$1
  mkdir -p "$dir/bin"
  cat > "$dir/bin/orca" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_ORCA_RC:-0}" != 0 ]; then
  exit "$FM_TEST_ORCA_RC"
fi
case "$1 $2" in
  'worktree rm')
    printf '%s\n' "$*" >> "${FM_TEST_ORCA_JSON_FILE:?}.rm"
    [ "${FM_TEST_ORCA_RM_RC:-0}" = 0 ] || exit "$FM_TEST_ORCA_RM_RC"
    [ "${FM_TEST_ORCA_RM_STALL:-0}" = 0 ] || exit 0
    # Real Orca answers success at once and removes the directory afterward.
    target=${4#path:}
    (sleep 2; git -C "$target" worktree remove "$target") >/dev/null 2>&1 &
    exit 0
    ;;
esac
cat "${FM_TEST_ORCA_JSON_FILE:?}"
SH
  chmod +x "$dir/bin/orca"
  orca_json "$dir/orca.json" false
}

orca_json() {
  local file=$1 truncated=$2 worktree=${3:-} terminal=${4:-}
  jq -n --arg worktree "$worktree" --arg terminal "$terminal" --argjson truncated "$truncated" '
    {ok: true, result: {
      worktrees: (if $worktree == "" then [] else [{path: $worktree}] end),
      terminals: (if $terminal == "" then [] else [{worktreePath: $terminal}] end),
      truncated: $truncated
    }}' > "$file"
}

# Time advances past the pass budget once the fake gh has run.
install_budget_clock() {
  local dir=$1
  cat > "$dir/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_TEST_GH_LOG:?}"
: > "${FM_TEST_BUDGET_FLAG:?}"
cat "${FM_TEST_GH_JSON_FILE:?}"
SH
  cat > "$dir/bin/date" <<'SH'
#!/bin/sh
if [ "${1:-}" = '+%s' ] && [ -n "${FM_TEST_BUDGET_FLAG:-}" ]; then
  if [ -e "$FM_TEST_BUDGET_FLAG" ]; then
    echo 2000000000
  else
    echo 1000
  fi
  exit 0
fi
exec /bin/date "$@"
SH
  chmod +x "$dir/bin/gh" "$dir/bin/date"
}

install_failing_lsof() {
  local dir=$1
  mkdir -p "$dir"
  cat > "$dir/lsof" <<'SH'
#!/bin/sh
exit 1
SH
  chmod +x "$dir/lsof"
}

# repo, linked worktree, and branch. The branch commit is the pull-request head
# unless a case adds commits afterward.
make_linked() {
  local dir=$1 branch=$2 repo wt
  repo="$dir/repo"
  wt="$dir/linked"
  fm_git_worktree "$repo" "$wt" "$branch"
  printf '%s\n' "$repo" "$wt"
}

commit_ignore_rules() {
  local repo=$1 wt=$2
  printf '.env\n.work\n.omc\n' > "$repo/.gitignore"
  git -C "$repo" add .gitignore
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm 'ignore private files'
  git -C "$wt" merge --ff-only --quiet main
}

pr_json() {
  local file=$1 state=$2 head=$3
  printf '[%s]\n' "$(pr_row 7 "$state" "$head")" > "$file"
}

pr_row() {
  local number=$1 state=$2 head=$3 owner=${4:-example}
  printf '{"number":%s,"state":"%s","headRefOid":"%s","url":"https://github.com/example/repo/pull/%s","headRepositoryOwner":{"login":"%s"}}' \
    "$number" "$state" "$head" "$number" "$owner"
}

run_clean() {
  local dir=$1 repo=$2
  shift 2
  PATH="$dir/bin:$PATH" \
    FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_JSON_FILE="$dir/pr.json" \
    FM_TEST_GH_RC="${FM_TEST_GH_RC:-0}" \
    FM_TEST_ORCA_JSON_FILE="$dir/orca.json" \
    FM_TEST_ORCA_RC="${FM_TEST_ORCA_RC:-0}" \
    FM_TEST_ORCA_RM_RC="${FM_TEST_ORCA_RM_RC:-0}" \
    FM_TEST_ORCA_RM_STALL="${FM_TEST_ORCA_RM_STALL:-0}" \
    FM_HOME="$dir" \
    FM_STATE_OVERRIDE="$dir/state" \
    FM_PROJECTS_OVERRIDE="$dir/projects" \
    "$CLEAN" "$@" "$repo"
}

begin_case() {
  local name=$1 branch=${2:-feature} pair
  CASE_DIR=$(make_case "$name")
  install_gh "$CASE_DIR/bin"
  install_orca "$CASE_DIR"
  pair=$(make_linked "$CASE_DIR" "$branch") || fail "could not create the linked worktree"
  CASE_REPO=$(printf '%s\n' "$pair" | sed -n '1p')
  CASE_WT=$(printf '%s\n' "$pair" | sed -n '2p')
  [ -d "$CASE_REPO" ] || fail "repo was not created"
  [ -d "$CASE_WT" ] || fail "worktree was not created"
}

publish_pr() {
  local state=$1 sha
  sha=$(git -C "$CASE_WT" rev-parse HEAD) || fail "could not read the worktree head"
  pr_json "$CASE_DIR/pr.json" "$state" "$sha"
}

capture_clean() {
  local dir=$1
  shift
  : > "$dir/stderr"
  CAP_OUT=$(run_clean "$dir" "$CASE_REPO" "$@" 2>"$dir/stderr") || fail "cleanup exited nonzero"
  if [ -s "$dir/stderr" ]; then
    if grep -F "$SECRET" "$dir/stderr" >/dev/null; then
      fail "cleanup stderr included private file contents"
    fi
    fail "cleanup wrote to stderr: $(cat "$dir/stderr")"
  fi
}

assert_branch() {
  local repo=$1 branch=$2
  git -C "$repo" show-ref --verify --quiet "refs/heads/$branch" \
    || fail "branch $branch was deleted"
}

assert_no_secret() {
  local dir=$1 text=$2 file
  case "$text" in
    *"$SECRET"*) fail "decision output included private file contents" ;;
  esac
  for file in "$dir/state/worktree-cleanup.log" "$dir/stderr" "$dir/gh.log"; do
    [ -f "$file" ] || continue
    if grep -F "$SECRET" "$file" >/dev/null; then
      fail "cleanup record included private file contents"
    fi
  done
  if [ -f "$dir/gh.log" ] && grep -E 'branch -D|--delete' "$dir/gh.log" >/dev/null; then
    fail "pull request lookup asked to delete a branch"
  fi
}

assert_out() {
  local needle=$1
  case "$CAP_OUT" in
    *"$needle"*) ;;
    *) fail "missing [$needle] in decision output: $CAP_OUT" ;;
  esac
}

assert_kept() {
  [ -d "$CASE_WT" ] || fail "worktree was removed"
}

assert_removed() {
  [ ! -e "$CASE_WT" ] || fail "worktree was not removed"
}

add_stale_worktree() {
  local repo=$1 dir=$2 stale
  stale="$dir/stale-marker"
  git -C "$repo" worktree add --quiet -b stale-marker "$stale"
  rm -rf -- "$stale"
  git -C "$repo" worktree list --porcelain | grep -q 'stale-marker' \
    || fail "stale worktree registration was not created"
}

test_merged_pr_removes_worktree_keeps_branch_and_prunes() {
  begin_case merged
  publish_pr MERGED
  add_stale_worktree "$CASE_REPO" "$CASE_DIR"
  capture_clean "$CASE_DIR"
  assert_removed
  assert_branch "$CASE_REPO" feature
  assert_branch "$CASE_REPO" stale-marker
  assert_branch "$CASE_REPO" main
  if git -C "$CASE_REPO" worktree list --porcelain | grep -q 'stale-marker'; then
    fail "stale worktree registration remained after removal"
  fi
  assert_out "remove "
  assert_out "pull request MERGED $PR_URL"
  assert_no_secret "$CASE_DIR" "$CAP_OUT"
  pass "merged pull request removes the worktree, keeps the branch, and prunes"
}

test_moved_worktrunk_checkout_is_kept() {
  local git_dir moved
  begin_case moved-worktrunk
  publish_pr MERGED
  git_dir=$(git -C "$CASE_WT" rev-parse --absolute-git-dir) || fail "could not locate the worktree record"
  printf 'fixture-ownership-token\n' > "$git_dir/firstmate-worktrunk-owner"
  moved="$CASE_DIR/moved"
  git -C "$CASE_REPO" worktree move "$CASE_WT" "$moved" || fail "could not move the checkout"
  mkdir -p "$moved/.cache"
  touch "$moved/.cache/fixture"
  capture_clean "$CASE_DIR"
  assert_out "Firstmate Worktrunk allocation owns it"
  [ -f "$moved/.cache/fixture" ] || fail "cleanup removed a cache in the moved checkout"
  [ -f "$git_dir/firstmate-worktrunk-owner" ] || fail "cleanup removed the worktree ownership record"
  pass "cleanup preserves a moved Worktrunk checkout and its caches"
}

test_plain_mv_worktrunk_checkout_survives_cleanup() {
  local original moved git_dir tip
  begin_case plain-mv-worktrunk
  publish_pr MERGED
  original="$CASE_DIR/original"
  moved="$CASE_DIR/moved"
  git -C "$CASE_REPO" worktree add -q --detach "$original" main || fail "could not add detached checkout"
  git -C "$original" -c user.name=Fixture -c user.email=fixture@example.invalid \
    commit -qm only-copy --allow-empty || fail "could not commit in detached checkout"
  tip=$(git -C "$original" rev-parse HEAD) || fail "could not read detached HEAD"
  [ -z "$(git -C "$CASE_REPO" for-each-ref --contains "$tip")" ] || fail "detached tip has another ref"
  git_dir=$(git -C "$original" rev-parse --absolute-git-dir) || fail "could not locate the worktree record"
  printf 'fixture-ownership-token\n' > "$git_dir/firstmate-worktrunk-owner"
  mv "$original" "$moved" || fail "could not move the checkout"
  capture_clean "$CASE_DIR"
  assert_removed
  assert_out "pull request MERGED $PR_URL"
  [ -f "$git_dir/firstmate-worktrunk-owner" ] || fail "cleanup pruned the moved Worktrunk ownership record"
  [ "$(git -C "$moved" rev-parse HEAD)" = "$tip" ] || fail "cleanup lost the detached HEAD"
  pass "cleanup preserves ownership and the detached HEAD after a plain mv"
}

test_closed_pr_removes_worktree_keeps_branch() {
  begin_case closed
  publish_pr CLOSED
  capture_clean "$CASE_DIR"
  assert_removed
  assert_branch "$CASE_REPO" feature
  assert_branch "$CASE_REPO" main
  assert_out "pull request CLOSED $PR_URL"
  assert_no_secret "$CASE_DIR" "$CAP_OUT"
  pass "closed pull request removes the worktree and keeps the branch"
}

test_tracked_changes_are_reported() {
  begin_case tracked
  publish_pr MERGED
  printf 'edit\n' >> "$CASE_WT/README.md"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_out "uncommitted tracked changes"
  pass "uncommitted tracked changes are reported"
}

test_untracked_files_are_reported() {
  begin_case untracked
  publish_pr MERGED
  printf 'note\n' > "$CASE_WT/notes.txt"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_out "untracked files"
  pass "non-ignored untracked files are reported"
}

test_landed_caches_and_profiles_are_pruned() {
  begin_case caches
  publish_pr MERGED
  mkdir -p "$CASE_WT/.cache/x" "$CASE_WT/playwright_chromiumdev_profile-1" "$CASE_WT/node_modules/.cache"
  printf 'cache\n' > "$CASE_WT/.cache/x/f"
  printf 'profile\n' > "$CASE_WT/playwright_chromiumdev_profile-1/f"
  printf 'cache\n' > "$CASE_WT/node_modules/.cache/f"
  capture_clean "$CASE_DIR"
  assert_removed
  assert_out "prune caches"
  assert_out "pull request MERGED $PR_URL"
  pass "landed worktree caches and browser profiles are pruned before removal"
}

test_cache_beside_real_untracked_work_is_kept() {
  begin_case cache-mixed
  publish_pr MERGED
  mkdir -p "$CASE_WT/.cache"
  printf 'cache\n' > "$CASE_WT/.cache/f"
  printf 'note\n' > "$CASE_WT/notes.txt"
  capture_clean "$CASE_DIR"
  assert_kept
  [ -f "$CASE_WT/.cache/f" ] || fail "a cache beside real untracked work was pruned"
  assert_out "untracked files"
  pass "a cache beside real untracked work keeps the worktree and the cache"
}

test_open_pr_caches_are_kept() {
  begin_case cache-open
  publish_pr OPEN
  mkdir -p "$CASE_WT/.cache"
  printf 'cache\n' > "$CASE_WT/.cache/f"
  capture_clean "$CASE_DIR"
  assert_kept
  [ -f "$CASE_WT/.cache/f" ] || fail "an open pull request's cache was pruned"
  pass "unlanded work keeps its caches"
}

test_cache_root_holding_tracked_files_is_kept() {
  begin_case cache-tracked
  mkdir -p "$CASE_WT/.playwright"
  printf 'config\n' > "$CASE_WT/.playwright/config.json"
  git -C "$CASE_WT" add .playwright/config.json
  git -C "$CASE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm 'track playwright config'
  printf 'cache\n' > "$CASE_WT/.playwright/cache.bin"
  publish_pr MERGED
  capture_clean "$CASE_DIR"
  assert_kept
  [ -f "$CASE_WT/.playwright/config.json" ] || fail "a tracked file inside a cache root was deleted"
  [ -f "$CASE_WT/.playwright/cache.bin" ] || fail "a cache root holding tracked files was pruned"
  pass "a cache root holding tracked files keeps the worktree"
}

test_profile_directory_with_a_space_is_pruned() {
  begin_case cache-space
  publish_pr MERGED
  mkdir -p "$CASE_WT/playwright_chromiumdev_profile 1"
  printf 'profile\n' > "$CASE_WT/playwright_chromiumdev_profile 1/f"
  capture_clean "$CASE_DIR"
  assert_removed
  assert_out "prune caches"
  pass "a browser profile directory whose name holds a space is pruned whole"
}

test_low_disk_alarm_is_logged() {
  begin_case diskalarm
  publish_pr MERGED
  cat > "$CASE_DIR/bin/df" <<'SH'
#!/bin/sh
printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted' '/dev/disk 1000000 900000 4000000 20% /'
SH
  chmod +x "$CASE_DIR/bin/df"
  FM_TEST_SEAM=1 FM_DISK_ALARM_VOLUME="$CASE_DIR" capture_clean "$CASE_DIR"
  assert_out "disk-alarm: level=stop"
  pass "a low-disk reading is logged by the cleanup pass"
}

test_closed_unmerged_pr_keeps_worktree_and_caches() {
  begin_case closed-unmerged
  printf 'work\n' > "$CASE_WT/feature.txt"
  git -C "$CASE_WT" add feature.txt
  git -C "$CASE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm 'unmerged feature work'
  mkdir -p "$CASE_WT/.cache"
  printf 'cache\n' > "$CASE_WT/.cache/f"
  publish_pr CLOSED
  capture_clean "$CASE_DIR"
  assert_kept
  [ -f "$CASE_WT/.cache/f" ] || fail "a closed unmerged pull request's cache was pruned"
  assert_out "closed pull request did not land"
  pass "a closed, unmerged pull request keeps the worktree and its caches"
}

test_ignored_private_files_do_not_block_removal() {
  begin_case ignored
  commit_ignore_rules "$CASE_REPO" "$CASE_WT" || fail "could not commit ignore rules"
  printf '%s\n' "$SECRET" > "$CASE_WT/.env"
  mkdir -p "$CASE_WT/.work" "$CASE_WT/.omc"
  printf '%s\n' "$SECRET" > "$CASE_WT/.work/x"
  printf '%s\n' "$SECRET" > "$CASE_WT/.omc/y"
  publish_pr MERGED
  capture_clean "$CASE_DIR"
  assert_removed
  assert_branch "$CASE_REPO" feature
  assert_no_secret "$CASE_DIR" "$CAP_OUT"
  pass "ignored private files do not block removal"
}

test_dry_run_changes_nothing() {
  begin_case dry
  publish_pr MERGED
  add_stale_worktree "$CASE_REPO" "$CASE_DIR"
  capture_clean "$CASE_DIR" --dry-run
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_branch "$CASE_REPO" stale-marker
  assert_out "dry-run "
  assert_out "pull request MERGED $PR_URL"
  case "$CAP_OUT" in
    *"remove "*) fail "dry-run recorded a removal" ;;
  esac
  git -C "$CASE_REPO" worktree list --porcelain | grep -q 'stale-marker' \
    || fail "dry-run pruned a stale worktree registration"
  assert_no_secret "$CASE_DIR" "$CAP_OUT"
  pass "dry-run records the removal and changes nothing"
}

test_main_checkout_is_skipped() {
  local main_phys
  begin_case mainkeep
  printf '[]\n' > "$CASE_DIR/pr.json"
  main_phys=$(CDPATH='' cd -- "$CASE_REPO" && pwd -P) || fail "could not resolve the main checkout"
  capture_clean "$CASE_DIR"
  assert_kept
  [ -d "$main_phys" ] || fail "main checkout was removed"
  assert_branch "$CASE_REPO" feature
  assert_branch "$CASE_REPO" main
  assert_out "skip $main_phys main checkout"
  assert_out "no pull request"
  pass "a main checkout is skipped"
}

test_live_process_is_skipped() {
  local pid ready i
  begin_case live
  publish_pr MERGED
  bash -c 'cd "$1" && sleep 120' _ "$CASE_WT" &
  pid=$!
  ready=0
  i=0
  while [ "$i" -lt 25 ]; do
    if lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | grep -F "$CASE_WT" >/dev/null; then
      ready=1
      break
    fi
    sleep 0.1
    i=$((i + 1))
  done
  if [ "$ready" -ne 1 ]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "live process was not visible in its worktree"
  fi
  capture_clean "$CASE_DIR"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_out "live process"
  pass "a live process keeps the worktree"
}

test_commits_not_on_pr_head_are_reported() {
  local sha
  begin_case ahead
  sha=$(git -C "$CASE_WT" rev-parse HEAD) || fail "could not read the worktree head"
  printf 'later\n' >> "$CASE_WT/README.md"
  git -C "$CASE_WT" add README.md
  git -C "$CASE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm later \
    || fail "could not add a commit past the pull request head"
  pr_json "$CASE_DIR/pr.json" MERGED "$sha"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_out "commits not on PR head"
  pass "commits that are not on the pull request head are reported"
}

test_open_pr_is_kept() {
  begin_case openpr
  publish_pr OPEN
  capture_clean "$CASE_DIR"
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_out "pull request is open"
  pass "an open pull request keeps the worktree"
}

test_unknown_process_scan_removes_nothing() {
  begin_case nolsof
  install_failing_lsof "$CASE_DIR/bin"
  publish_pr MERGED
  capture_clean "$CASE_DIR"
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_out "cannot tell whether a process is using it"
  pass "an unknown process scan removes nothing"
}

test_scan_is_silent_and_logged() {
  local log
  begin_case scanlog
  publish_pr MERGED
  : > "$CASE_DIR/stderr"
  CAP_OUT=$(run_clean "$CASE_DIR" "$CASE_REPO" scan 2>"$CASE_DIR/stderr") || fail "scan exited nonzero"
  [ -z "$CAP_OUT" ] || fail "scan printed a decision: $CAP_OUT"
  [ ! -s "$CASE_DIR/stderr" ] || fail "scan wrote to stderr: $(cat "$CASE_DIR/stderr")"
  [ -f "$CASE_DIR/state/worktree-cleanup.log" ] || fail "scan did not write a log"
  log=$(cat "$CASE_DIR/state/worktree-cleanup.log")
  case "$log" in
    *"remove "*) ;;
    *) fail "scan log has no removal" ;;
  esac
  case "$log" in
    *"pull request MERGED $PR_URL"*) ;;
    *) fail "scan log omitted the pull request" ;;
  esac
  assert_removed
  assert_branch "$CASE_REPO" feature
  assert_no_secret "$CASE_DIR" "$log"
  pass "scan is silent and logs the removal"
}

test_pull_request_lookup_failure_removes_nothing() {
  begin_case ghfail
  publish_pr MERGED
  FM_TEST_GH_RC=1 capture_clean "$CASE_DIR"
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_out "pull request lookup failed"
  pass "a failed pull request lookup removes nothing"
}

# The fake forge honors --limit like gh: 21 pull requests exist, the first 20
# merged at the worktree head and the open one past the 20-row bound.
test_pull_request_list_at_the_bound_removes_nothing() {
  local sha i rows=''
  begin_case prbound
  cat > "$CASE_DIR/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_TEST_GH_LOG:?}"
limit=30
while [ "$#" -gt 0 ]; do
  [ "$1" = --limit ] && { limit=$2; shift; }
  shift
done
jq --argjson n "$limit" '.[:$n]' "${FM_TEST_GH_JSON_FILE:?}"
SH
  chmod +x "$CASE_DIR/bin/gh"
  sha=$(git -C "$CASE_WT" rev-parse HEAD) || fail "could not read the worktree head"
  for i in $(seq 1 20); do rows="$rows$(pr_row "$i" MERGED "$sha"),"; done
  printf '[%s%s]\n' "$rows" "$(pr_row 21 OPEN "$sha")" > "$CASE_DIR/pr.json"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_out "pull request lookup failed"
  pass "a pull request list at its 20-row bound removes nothing and reports the lookup"
}

test_locked_worktree_is_not_removed() {
  begin_case locked
  publish_pr MERGED
  git -C "$CASE_REPO" worktree lock "$CASE_WT" || fail "could not lock the worktree"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_branch "$CASE_REPO" feature
  assert_out "worktree is locked"
  pass "a locked worktree is not removed"
}

test_disabled_scan_leaves_the_worktree() {
  begin_case disabled
  publish_pr MERGED
  : > "$CASE_DIR/stderr"
  CAP_OUT=$(FM_WORKTREE_CLEANUP=0 run_clean "$CASE_DIR" "$CASE_REPO" scan 2>"$CASE_DIR/stderr") \
    || fail "disabled scan exited nonzero"
  [ -z "$CAP_OUT" ] || fail "disabled scan printed a decision: $CAP_OUT"
  [ ! -s "$CASE_DIR/stderr" ] || fail "disabled scan wrote to stderr: $(cat "$CASE_DIR/stderr")"
  [ ! -f "$CASE_DIR/state/worktree-cleanup.log" ] || fail "disabled scan wrote a log"
  assert_kept
  assert_branch "$CASE_REPO" feature
  pass "a disabled scan leaves the worktree"
}

test_task_record_keeps_the_worktree() {
  begin_case taskrecord
  publish_pr CLOSED
  fm_write_meta "$CASE_DIR/state/t1.meta" "worktree=$CASE_WT"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_out "task record owns it"
  pass "a worktree a task record names is reported"
}

test_unreadable_task_records_keep_the_worktree() {
  begin_case taskunreadable
  publish_pr MERGED
  mkdir -p "$CASE_DIR/data"
  printf 'not a registry line\n- malformed\n' > "$CASE_DIR/data/secondmates.md"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_out "cannot read task records"
  pass "unreadable task records remove nothing"
}

test_treehouse_pool_slot_is_reported() {
  local slot
  begin_case poolslot
  slot="$CASE_DIR/pool/slot-1/repo"
  mkdir -p "$CASE_DIR/pool/slot-1"
  printf '{}\n' > "$CASE_DIR/pool/treehouse-state.json"
  git -C "$CASE_REPO" worktree remove "$CASE_WT" || fail "could not remove the default worktree"
  git -C "$CASE_REPO" worktree add --quiet -B feature "$slot" || fail "could not create the pool slot"
  CASE_WT=$slot
  publish_pr MERGED
  capture_clean "$CASE_DIR"
  assert_kept
  assert_out "Treehouse pool owns it"
  pass "a Treehouse pool slot is reported"
}

test_orca_listed_worktree_is_removed_through_orca() {
  begin_case orcalisted
  publish_pr MERGED
  add_stale_worktree "$CASE_REPO" "$CASE_DIR"
  orca_json "$CASE_DIR/orca.json" false "$CASE_WT"
  capture_clean "$CASE_DIR"
  assert_removed
  grep -F "worktree rm --worktree path:" "$CASE_DIR/orca.json.rm" >/dev/null \
    || fail "removal did not go through Orca"
  if grep -F -- "--force" "$CASE_DIR/orca.json.rm" >/dev/null; then
    fail "Orca removal was forced"
  fi
  if git -C "$CASE_REPO" worktree list --porcelain | grep -q 'stale-marker'; then
    fail "stale worktree registration remained after Orca removal"
  fi
  assert_out "pull request MERGED $PR_URL"
  pass "a worktree Orca lists is removed through Orca"
}

test_orca_listed_dirty_worktree_is_reported() {
  begin_case orcadirty
  publish_pr MERGED
  printf 'note\n' > "$CASE_WT/notes.txt"
  orca_json "$CASE_DIR/orca.json" false "$CASE_WT"
  capture_clean "$CASE_DIR"
  assert_kept
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "Orca was asked to remove a dirty worktree"
  assert_out "untracked files"
  pass "a dirty worktree Orca lists is reported"
}

test_orca_dry_run_changes_nothing() {
  begin_case orcadry
  publish_pr MERGED
  orca_json "$CASE_DIR/orca.json" false "$CASE_WT"
  capture_clean "$CASE_DIR" --dry-run
  assert_kept
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "dry-run asked Orca to remove the worktree"
  assert_out "dry-run "
  pass "dry-run does not ask Orca to remove a worktree"
}

test_orca_refusal_is_reported() {
  begin_case orcarefuse
  publish_pr MERGED
  orca_json "$CASE_DIR/orca.json" false "$CASE_WT"
  FM_TEST_ORCA_RM_RC=1 capture_clean "$CASE_DIR"
  assert_kept
  assert_out "removal refused"
  pass "an Orca refusal is reported"
}

test_unfinished_orca_removal_is_reported() {
  begin_case orcastall
  publish_pr MERGED
  orca_json "$CASE_DIR/orca.json" false "$CASE_WT"
  # Removes the wait, so the bounded poll ends at once.
  printf '#!/bin/sh\nexit 0\n' > "$CASE_DIR/bin/sleep"
  chmod +x "$CASE_DIR/bin/sleep"
  FM_TEST_ORCA_RM_STALL=1 capture_clean "$CASE_DIR"
  assert_kept
  assert_out "Orca removal did not finish"
  if printf '%s\n' "$CAP_OUT" | grep -F "worktree-cleanup: remove " >/dev/null; then
    fail "an unfinished Orca removal was logged as removed"
  fi
  pass "an unfinished Orca removal is reported"
}

test_live_orca_terminal_keeps_the_worktree() {
  begin_case orcaterminal
  publish_pr MERGED
  orca_json "$CASE_DIR/orca.json" false "$CASE_WT" "$CASE_WT"
  capture_clean "$CASE_DIR"
  assert_kept
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "Orca was asked to remove a worktree with a live terminal"
  assert_out "Orca terminal is live"
  pass "a live Orca terminal keeps the worktree"
}

test_unreadable_orca_list_keeps_the_worktree() {
  begin_case orcafail
  publish_pr MERGED
  FM_TEST_ORCA_RC=1 capture_clean "$CASE_DIR"
  assert_kept
  assert_out "cannot read Orca"
  pass "a failed Orca lookup removes nothing"
}

test_truncated_orca_list_keeps_the_worktree() {
  begin_case orcatrunc
  publish_pr MERGED
  orca_json "$CASE_DIR/orca.json" true
  capture_clean "$CASE_DIR"
  assert_kept
  assert_out "cannot read Orca"
  pass "a truncated Orca list removes nothing"
}

test_worktree_containing_a_dirty_worktree_is_kept() {
  local child
  begin_case nested
  child="$CASE_WT/.worktrees/child"
  printf '.worktrees\n' > "$CASE_WT/.gitignore"
  git -C "$CASE_WT" add .gitignore
  git -C "$CASE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm 'ignore nested worktrees' \
    || fail "could not commit the ignore rule"
  git -C "$CASE_REPO" worktree add --quiet -b child "$child" || fail "could not add the nested worktree"
  printf 'keep\n' > "$child/notes.txt"
  [ -z "$(git -C "$CASE_WT" status --porcelain)" ] || fail "the parent is not clean"
  publish_pr MERGED
  capture_clean "$CASE_DIR"
  assert_kept
  [ -f "$child/notes.txt" ] || fail "the nested worktree lost its untracked file"
  git -C "$CASE_REPO" worktree list --porcelain | grep -F "/.worktrees/child" >/dev/null \
    || fail "the nested worktree registration was pruned"
  assert_out "contains another worktree"
  assert_out "untracked files"
  pass "a worktree that contains another worktree is reported"
}

test_missing_pr_head_is_fetched_from_the_pull_ref() {
  local gate sha
  begin_case pipelinehead
  gate="$CASE_DIR/gate"
  git clone --quiet "$CASE_REPO.origin.git" "$gate" || fail "could not clone origin"
  git -C "$gate" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit --allow-empty -qm 'pipeline fix' \
    || fail "could not add the pipeline commit"
  git -C "$gate" push --quiet origin HEAD:refs/pull/7/head || fail "could not publish the pull ref"
  sha=$(git -C "$gate" rev-parse HEAD) || fail "could not read the pipeline head"
  if git -C "$CASE_REPO" cat-file -e "$sha^{commit}" 2>/dev/null; then
    fail "the pipeline head was already local"
  fi
  pr_json "$CASE_DIR/pr.json" MERGED "$sha"
  capture_clean "$CASE_DIR"
  assert_removed
  assert_branch "$CASE_REPO" feature
  assert_out "pull request MERGED $PR_URL"
  pass "a pipeline head that is missing locally is fetched"
}

test_failed_head_fetch_is_reported() {
  begin_case nopullref
  pr_json "$CASE_DIR/pr.json" MERGED 0123456789012345678901234567890123456789
  capture_clean "$CASE_DIR"
  assert_kept
  assert_out "pull request head is not in this repository"
  pass "a failed head fetch removes nothing"
}

test_newest_terminal_pr_decides() {
  local sha
  begin_case multiterminal
  sha=$(git -C "$CASE_WT" rev-parse HEAD) || fail "could not read the worktree head"
  printf '[%s,%s]\n' \
    "$(pr_row 9 MERGED "$sha")" \
    "$(pr_row 4 CLOSED 0123456789012345678901234567890123456789)" > "$CASE_DIR/pr.json"
  capture_clean "$CASE_DIR"
  assert_removed
  assert_out "pull request MERGED https://github.com/example/repo/pull/9"
  pass "the newest of several terminal pull requests decides removal"
}

test_commits_off_the_newest_terminal_head_are_reported() {
  local sha
  begin_case multiahead
  sha=$(git -C "$CASE_WT" rev-parse HEAD) || fail "could not read the worktree head"
  git -C "$CASE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit --allow-empty -qm later \
    || fail "could not add a later commit"
  printf '[%s,%s]\n' \
    "$(pr_row 9 CLOSED "$sha")" \
    "$(pr_row 4 MERGED "$(git -C "$CASE_WT" rev-parse HEAD)")" > "$CASE_DIR/pr.json"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_out "commits not on PR head"
  pass "commits that are not on the newest terminal head are reported"
}

test_fork_pull_requests_do_not_count() {
  local sha
  begin_case forks
  sha=$(git -C "$CASE_WT" rev-parse HEAD) || fail "could not read the worktree head"
  printf '[%s,%s]\n' \
    "$(pr_row 12 OPEN "$sha" stranger)" \
    "$(pr_row 7 MERGED "$sha" EXAMPLE)" > "$CASE_DIR/pr.json"
  capture_clean "$CASE_DIR"
  assert_removed
  assert_out "pull request MERGED $PR_URL"

  begin_case forkonly
  sha=$(git -C "$CASE_WT" rev-parse HEAD) || fail "could not read the worktree head"
  printf '[%s]\n' "$(pr_row 12 MERGED "$sha" stranger)" > "$CASE_DIR/pr.json"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_out "no pull request"
  pass "pull requests from another owner do not count"
}

scan_pass() {
  rm -f "$CASE_DIR/spent" "$CASE_DIR/gh.log"
  PATH="$CASE_DIR/bin:$PATH" \
    FM_TEST_GH_LOG="$CASE_DIR/gh.log" \
    FM_TEST_GH_JSON_FILE="$CASE_DIR/pr.json" \
    FM_TEST_BUDGET_FLAG="$CASE_DIR/spent" \
    FM_TEST_ORCA_JSON_FILE="$CASE_DIR/orca.json" \
    FM_HOME="$CASE_DIR" \
    FM_STATE_OVERRIDE="$CASE_DIR/state" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/projects" \
    "$CLEAN" "$@" || fail "cleanup pass exited nonzero"
}

assert_scanned_only() {
  local branch=$1
  [ "$(wc -l < "$CASE_DIR/gh.log" | tr -d '[:space:]')" = 1 ] \
    || fail "pass looked up more than one branch: $(cat "$CASE_DIR/gh.log")"
  grep -F -- "--head $branch " "$CASE_DIR/gh.log" >/dev/null \
    || fail "pass did not reach branch $branch: $(cat "$CASE_DIR/gh.log")"
}

test_budget_stops_rotate_through_every_worktree() {
  local repo sha cursor
  CASE_DIR=$(make_case rotate)
  install_orca "$CASE_DIR"
  install_budget_clock "$CASE_DIR"
  repo="$CASE_DIR/projects/repo"
  fm_git_worktree "$repo" "$CASE_DIR/wt-a" branch-a
  git -C "$repo" worktree add --quiet -b branch-b "$CASE_DIR/wt-b" || fail "could not add wt-b"
  git -C "$repo" worktree add --quiet -b branch-c "$CASE_DIR/wt-c" || fail "could not add wt-c"
  sha=$(git -C "$repo" rev-parse HEAD) || fail "could not read the head"

  pr_json "$CASE_DIR/pr.json" MERGED "$sha"
  scan_pass scan
  assert_scanned_only branch-a
  [ ! -e "$CASE_DIR/wt-a" ] || fail "first pass did not remove wt-a"

  pr_json "$CASE_DIR/pr.json" OPEN "$sha"
  scan_pass scan
  assert_scanned_only branch-b
  grep -F "stop budget reached" "$CASE_DIR/state/worktree-cleanup.log" >/dev/null \
    || fail "the budget stop was not logged"
  cursor=$(cat "$CASE_DIR/state/worktree-cleanup.cursor")

  scan_pass --dry-run
  assert_scanned_only branch-c
  [ "$(cat "$CASE_DIR/state/worktree-cleanup.cursor")" = "$cursor" ] \
    || fail "dry-run moved the cursor"

  scan_pass scan
  assert_scanned_only branch-c
  scan_pass scan
  assert_scanned_only branch-b
  pass "budget stops rotate through every worktree, past a removed cursor path"
}

test_lowercase_pr_state_is_a_failed_lookup() {
  local sha
  begin_case lowerstate
  sha=$(git -C "$CASE_WT" rev-parse HEAD) || fail "could not read the worktree head"
  printf '[%s]\n' "$(pr_row 7 merged "$sha")" > "$CASE_DIR/pr.json"
  capture_clean "$CASE_DIR"
  assert_kept
  assert_out "pull request lookup failed"
  pass "a pull request state outside gh's uppercase set is a failed lookup"
}

test_bare_project_name_is_refused() {
  local dir repo status=0
  dir=$(make_case barename)
  install_gh "$dir/bin"
  install_orca "$dir"
  repo="$dir/projects/repo"
  fm_git_worktree "$repo" "$dir/linked" feature
  pr_json "$dir/pr.json" MERGED "$(git -C "$repo" rev-parse HEAD)"
  (cd "$dir" && run_clean "$dir" repo >"$dir/out" 2>"$dir/err") || status=$?
  [ "$status" -ne 0 ] || fail "a bare project name was accepted"
  [ -d "$dir/linked" ] || fail "a refused argument removed a worktree"
  grep -F "not a clone root: repo" "$dir/err" >/dev/null || fail "refusal was not named: $(cat "$dir/err")"
  pass "a bare project name is refused"
}

test_failed_pass_waits_for_the_next_check_interval() {
  local dir repo marker status=0
  dir=$(make_case watcher)
  install_orca "$dir"
  mkdir -p "$dir/config"
  fm_test_track_watcher_state "$dir/state"
  cat > "$dir/bin/gh" <<'SH'
#!/usr/bin/env bash
exec sleep 20
SH
  chmod +x "$dir/bin/gh"
  repo="$dir/projects/repo"
  fm_git_worktree "$repo" "$dir/linked" feature
  marker="$dir/state/.last-worktree-cleanup"
  PATH="$dir/bin:$PATH" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_PROJECTS_OVERRIDE="$dir/projects" FM_TEST_ORCA_JSON_FILE="$dir/orca.json" \
    FM_WATCH_HELPER_BUDGET=1 FM_WATCH_ONCE=1 FM_WEDGE_ALARM_CHANNEL=off \
    bash "$ROOT/bin/fm-watch.sh" >"$dir/out" 2>"$dir/err" || status=$?
  [ "$status" -eq 0 ] || fail "watcher failed: $(cat "$dir/err")"
  [ -f "$dir/state/worktree-cleanup.cursor" ] \
    || fail "the watcher did not run the pass"
  [ -f "$marker" ] || fail "a failed pass left the next pass due on the next cycle"
  [ -d "$dir/linked" ] || fail "a failed pass removed the worktree"
  pass "a failed pass waits for the next check interval"
}

# An externally launched lane: a repository outside this home's projects, a
# worktree Orca lists, and the lane's own terminal rooted at the main checkout
# like a Casco lane. The pass is run with no project argument.
begin_lane_case() {
  local name=$1
  begin_case "$name"
  CASE_REPO=$(cd "$CASE_REPO" && pwd -P) || fail "could not resolve the repository"
  CASE_WT=$(cd "$CASE_WT" && pwd -P) || fail "could not resolve the worktree"
  LANE_ID=n11-g1
  LANE_RECORD="$CASE_DIR/state/external-lanes/$LANE_ID.lane"
  FM_HOME="$CASE_DIR" "$ROOT/bin/fm-lane-register.sh" "$LANE_ID" --repo "$CASE_REPO" \
    --terminal term-lane --worktree "$CASE_WT" >/dev/null \
    || fail "the lane could not be registered"
  [ -f "$LANE_RECORD" ] || fail "registration wrote no record"
  lane_orca_json ""
}

lane_orca_json() {  # <extra-handle>: the lane terminal handle when still open
  jq -n --arg wt "$CASE_WT" --arg repo "$CASE_REPO" --arg extra "$1" '
    {ok: true, result: {
      worktrees: [{path: $wt}],
      terminals: ([{worktreePath: $repo, handle: "term-captain"}]
        + (if $extra == "" then [] else [{worktreePath: $repo, handle: $extra}] end)),
      truncated: false
    }}' > "$CASE_DIR/orca.json"
}

capture_pass() {
  local dir=$1
  shift
  : > "$dir/stderr"
  CAP_OUT=$(PATH="$dir/bin:$PATH" \
    FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_JSON_FILE="$dir/pr.json" \
    FM_TEST_ORCA_JSON_FILE="$dir/orca.json" \
    FM_HOME="$dir" \
    FM_STATE_OVERRIDE="$dir/state" \
    FM_PROJECTS_OVERRIDE="$dir/projects" \
    "$CLEAN" "$@" 2>"$dir/stderr") || fail "cleanup exited nonzero: $(cat "$dir/stderr")"
  [ ! -s "$dir/stderr" ] || fail "cleanup wrote to stderr: $(cat "$dir/stderr")"
}

wait_gone() {  # <path>: Orca's fake removes the directory after it answers
  local i
  for i in $(seq 1 100); do
    [ -e "$1" ] || return 0
    sleep 0.1
  done
  return 1
}

test_registered_lane_merged_clean_worktree_is_removed() {
  local sibling
  begin_lane_case lane-merged
  sibling="$CASE_DIR/sibling"
  git -C "$CASE_REPO" worktree add --quiet -b sibling "$sibling"
  publish_pr MERGED
  capture_pass "$CASE_DIR"
  wait_gone "$CASE_WT" || fail "the registered lane's merged clean worktree was not removed"
  grep -F -- "--worktree path:$CASE_WT" "$CASE_DIR/orca.json.rm" >/dev/null \
    || fail "Orca was not asked to remove the lane worktree"
  if grep -F -- '--force' "$CASE_DIR/orca.json.rm" >/dev/null; then
    fail "the lane worktree was removed with --force"
  fi
  assert_branch "$CASE_REPO" feature
  assert_out "pull request MERGED $PR_URL"
  assert_out "forget lane $LANE_ID worktree removed"
  [ ! -e "$LANE_RECORD" ] || fail "the lane record outlived its removed worktree"
  [ -d "$sibling" ] || fail "an unregistered worktree of the lane's repository was removed"
  case "$CAP_OUT" in
    *"$sibling"*) fail "an unregistered worktree of the lane's repository was judged" ;;
  esac
  pass "a registered lane's merged clean worktree is removed and its record dropped"
}

test_registered_lane_with_tracked_changes_is_kept() {
  begin_lane_case lane-tracked
  publish_pr MERGED
  printf 'edit\n' >> "$CASE_WT/README.md"
  capture_pass "$CASE_DIR"
  assert_kept
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "Orca was asked to remove a dirty lane worktree"
  assert_out "report $CASE_WT uncommitted tracked changes"
  [ -f "$LANE_RECORD" ] || fail "a kept lane lost its record"
  pass "a registered lane with uncommitted tracked changes is kept and reported"
}

test_registered_lane_with_untracked_file_is_kept() {
  begin_lane_case lane-untracked
  publish_pr MERGED
  printf 'note\n' > "$CASE_WT/notes.txt"
  capture_pass "$CASE_DIR"
  assert_kept
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "Orca was asked to remove a lane worktree with untracked files"
  assert_out "report $CASE_WT untracked files"
  [ -f "$LANE_RECORD" ] || fail "a kept lane lost its record"
  pass "a registered lane with a non-ignored untracked file is kept and reported"
}

test_registered_lane_with_open_terminal_is_kept() {
  begin_lane_case lane-open
  publish_pr MERGED
  lane_orca_json term-lane
  capture_pass "$CASE_DIR"
  assert_kept
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "Orca was asked to remove a lane worktree whose terminal is open"
  assert_out "registered lane $LANE_ID terminal is open"
  [ -f "$LANE_RECORD" ] || fail "a kept lane lost its record"
  pass "a registered lane's worktree is kept while its terminal is open"
}

test_targeted_pass_keeps_a_registered_lane_until_its_terminal_closes() {
  local other other_wt other_record other_before
  begin_lane_case lane-target
  publish_pr MERGED
  lane_orca_json term-lane
  other="$CASE_DIR/other-repo"
  other_wt="$CASE_DIR/other-wt"
  fm_git_worktree "$other" "$other_wt" other
  other=$(cd "$other" && pwd -P) || fail "could not resolve the other repository"
  other_wt=$(cd "$other_wt" && pwd -P) || fail "could not resolve the other worktree"
  other_record="$CASE_DIR/state/external-lanes/n11-g2.lane"
  FM_HOME="$CASE_DIR" "$ROOT/bin/fm-lane-register.sh" n11-g2 --repo "$other" \
    --terminal term-other --worktree "$other_wt" >/dev/null \
    || fail "the other lane could not be registered"
  git -C "$other" worktree remove "$other_wt" \
    || fail "could not remove the other lane's worktree"
  other_before=$(cat "$other_record")
  capture_pass "$CASE_DIR" "$CASE_REPO"
  assert_kept
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "the targeted pass removed a lane worktree whose terminal is open"
  assert_out "registered lane $LANE_ID terminal is open"
  [ -f "$LANE_RECORD" ] || fail "a kept lane lost its record"
  [ -f "$other_record" ] || fail "the targeted pass forgot a lane whose worktree is not in the clone"
  [ "$(cat "$other_record")" = "$other_before" ] || fail "the targeted pass changed a lane whose worktree is not in the clone"
  lane_orca_json ""
  capture_pass "$CASE_DIR" "$CASE_REPO"
  wait_gone "$CASE_WT" || fail "the targeted pass left the lane worktree after its terminal closed"
  grep -F -- "--worktree path:$CASE_WT" "$CASE_DIR/orca.json.rm" >/dev/null \
    || fail "Orca was not asked to remove the lane worktree"
  if grep -F -- '--force' "$CASE_DIR/orca.json.rm" >/dev/null; then
    fail "the lane worktree was removed with --force"
  fi
  [ ! -e "$LANE_RECORD" ] || fail "the lane record outlived its removed worktree"
  [ -f "$other_record" ] || fail "the targeted pass forgot a lane whose worktree is not in the clone"
  [ "$(cat "$other_record")" = "$other_before" ] || fail "the targeted pass changed a lane whose worktree is not in the clone"
  pass "a clone-path pass keeps a registered lane while its terminal is open, then removes the clean worktree and the record"
}

test_registered_lane_dry_run_changes_nothing() {
  begin_lane_case lane-dry
  publish_pr MERGED
  capture_pass "$CASE_DIR" --dry-run
  assert_kept
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "a dry run asked Orca to remove a lane worktree"
  assert_out "dry-run $CASE_WT pull request MERGED $PR_URL"
  [ -f "$LANE_RECORD" ] || fail "a dry run dropped the lane record"
  pass "a dry run over a registered lane changes nothing"
}

test_spent_lane_record_is_forgotten() {
  begin_lane_case lane-spent
  printf '[]\n' > "$CASE_DIR/pr.json"
  git -C "$CASE_REPO" worktree remove "$CASE_WT"
  capture_pass "$CASE_DIR"
  assert_out "forget lane $LANE_ID worktree is gone"
  [ ! -e "$LANE_RECORD" ] || fail "a spent lane record was kept"
  pass "a lane whose worktree and terminal are both gone is forgotten"
}

test_incomplete_lane_terminal_inventory_is_reported() {
  local shape mode record
  for shape in missing-worktree missing-repository no-worktree; do
    begin_lane_case "lane-incomplete-$shape"
    printf '[]\n' > "$CASE_DIR/pr.json"
    git -C "$CASE_REPO" worktree remove "$CASE_WT"
    case "$shape" in
      missing-repository) rm -rf "$CASE_REPO" ;;
      no-worktree)
        rm "$LANE_RECORD"
        FM_HOME="$CASE_DIR" "$ROOT/bin/fm-lane-register.sh" "$LANE_ID" --repo "$CASE_REPO" \
          --terminal term-lane >/dev/null || fail "could not register a terminal-only lane"
        ;;
    esac
    jq -n '{ok: true, result: {worktrees: [],
      terminals: [range(0; 200) | {handle: ("term-" + tostring)}],
      truncated: true, totalCount: 211}}' > "$CASE_DIR/orca.json"
    record=$(cat "$LANE_RECORD")
    for mode in direct scan; do
      if [ "$mode" = scan ]; then
        : > "$CASE_DIR/state/worktree-cleanup.log"
        capture_pass "$CASE_DIR" scan
        assert_equals '' "$CAP_OUT" "a watcher scan must keep its output in the log"
        CAP_OUT=$(cat "$CASE_DIR/state/worktree-cleanup.log")
      else
        capture_pass "$CASE_DIR"
      fi
      assert_out 'lane terminal term-lane inventory is unreadable or incomplete'
      assert_equals "$record" "$(cat "$LANE_RECORD")" "an incomplete inventory must preserve the lane record"
      assert_not_contains "$CAP_OUT" 'forget lane' "an incomplete inventory must not forget the lane"
    done
    lane_orca_json term-lane
    capture_pass "$CASE_DIR"
    [ -f "$LANE_RECORD" ] || fail "a live terminal lost its lane record"
    lane_orca_json ''
    capture_pass "$CASE_DIR"
    assert_out "forget lane $LANE_ID"
    [ ! -e "$LANE_RECORD" ] || fail "a complete absent-terminal proof did not retire the lane"
  done
  pass "every lane-record cleanup path visibly refuses an incomplete terminal inventory"
}

test_registered_lane_cache_files_are_kept() {
  begin_lane_case lane-cache
  publish_pr MERGED
  mkdir -p "$CASE_WT/.cache"
  printf 'cache\n' > "$CASE_WT/.cache/x"
  capture_pass "$CASE_DIR"
  assert_kept
  [ -f "$CASE_WT/.cache/x" ] || fail "an untracked cache file in a registered lane was deleted"
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "Orca was asked to remove a lane worktree with untracked files"
  assert_out "report $CASE_WT untracked files"
  case "$CAP_OUT" in
    *"prune caches"*) fail "caches were pruned in a registered lane: $CAP_OUT" ;;
  esac
  [ -f "$LANE_RECORD" ] || fail "a kept lane lost its record"
  pass "a registered lane's untracked cache files are kept, not pruned, and reported"
}

test_registered_lane_orca_does_not_list_is_removed_by_git() {
  begin_lane_case lane-git
  publish_pr MERGED
  jq -n --arg repo "$CASE_REPO" '{ok: true, result: {
    worktrees: [], terminals: [{worktreePath: $repo, handle: "term-captain"}], truncated: false}}' \
    > "$CASE_DIR/orca.json"
  capture_pass "$CASE_DIR"
  assert_removed
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "Orca was asked to remove a worktree it does not list"
  assert_out "remove $CASE_WT pull request MERGED $PR_URL"
  assert_out "forget lane $LANE_ID worktree removed"
  assert_branch "$CASE_REPO" feature
  [ ! -e "$LANE_RECORD" ] || fail "the lane record outlived its removed worktree"
  pass "a registered lane's worktree that Orca does not list is removed with git worktree remove"
}

# path_without_orca <dir>: a PATH directory holding every command on PATH
# except orca, so a pass can run on a host with no Orca installed.
path_without_orca() {
  local out=$1 d f name
  mkdir -p "$out"
  local IFS=:
  for d in $PATH; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      name=${f##*/}
      [ "$name" != orca ] && [ -x "$f" ] && [ ! -e "$out/$name" ] || continue
      ln -s "$f" "$out/$name"
    done
  done
}

test_lane_record_is_kept_when_orca_is_absent() {
  local saved=$PATH
  begin_lane_case lane-no-orca
  printf '[]\n' > "$CASE_DIR/pr.json"
  git -C "$CASE_REPO" worktree remove "$CASE_WT"
  rm -f "$CASE_DIR/bin/orca"
  path_without_orca "$CASE_DIR/path"
  ! PATH="$CASE_DIR/path" command -v orca >/dev/null 2>&1 || fail "the test PATH still has orca"
  PATH="$CASE_DIR/path" capture_pass "$CASE_DIR"
  [ "$PATH" = "$saved" ] || fail "the test PATH leaked out of the pass"
  [ -f "$LANE_RECORD" ] || fail "a lane record was forgotten while Orca could not say its pane closed"
  case "$CAP_OUT" in
    *"forget lane"*) fail "a lane was forgotten with no Orca: $CAP_OUT" ;;
  esac
  pass "without Orca, a lane's pane is never read as closed and its record is kept"
}

test_worktree_two_lanes_name_is_kept() {
  begin_lane_case lane-twice
  publish_pr MERGED
  cp "$LANE_RECORD" "$CASE_DIR/state/external-lanes/n11-g2.lane"
  capture_pass "$CASE_DIR"
  assert_kept
  [ ! -e "$CASE_DIR/orca.json.rm" ] || fail "a worktree two lanes name was removed"
  assert_out "names a worktree another lane also names"
  [ -f "$LANE_RECORD" ] && [ -f "$CASE_DIR/state/external-lanes/n11-g2.lane" ] \
    || fail "a conflicted lane lost its record"
  pass "a worktree that two lanes name is kept and reported"
}

test_task_record_beats_a_lane_registration() {
  begin_lane_case lane-task
  publish_pr MERGED
  printf 'worktree=%s\n' "$CASE_WT" > "$CASE_DIR/state/task.meta"
  capture_pass "$CASE_DIR"
  assert_kept
  assert_out "report $CASE_WT task record owns it"
  [ -f "$LANE_RECORD" ] || fail "a lane whose worktree a task owns lost its record"
  pass "a task record owns a worktree even when a lane registered it"
}

test_lane_inside_a_registered_project_keeps_the_lane_checks() {
  local dir repo wt
  dir=$(make_case lane-project)
  install_gh "$dir/bin"
  install_orca "$dir"
  mkdir -p "$dir/projects"
  fm_git_worktree "$dir/projects/repo" "$dir/linked" feature
  repo=$(cd "$dir/projects/repo" && pwd -P) || fail "could not resolve the project"
  wt=$(cd "$dir/linked" && pwd -P) || fail "could not resolve the worktree"
  CASE_DIR=$dir CASE_REPO=$repo CASE_WT=$wt
  FM_HOME="$dir" "$ROOT/bin/fm-lane-register.sh" n11-g1 --repo "$repo" \
    --terminal term-lane --worktree "$wt" >/dev/null || fail "the lane could not be registered"
  publish_pr MERGED
  lane_orca_json term-lane
  capture_pass "$dir"
  assert_kept
  [ ! -e "$dir/orca.json.rm" ] || fail "a project worktree a lane registered was removed while its terminal is open"
  assert_out "registered lane n11-g1 terminal is open"
  [ "$(printf '%s\n' "$CAP_OUT" | grep -cF -- "$wt ")" -eq 1 ] \
    || fail "the project worktree was judged more than once: $CAP_OUT"
  pass "a lane worktree inside a registered project is judged once, with the lane checks"
}

fm_test_run \
  test_merged_pr_removes_worktree_keeps_branch_and_prunes \
  test_moved_worktrunk_checkout_is_kept \
  test_plain_mv_worktrunk_checkout_survives_cleanup \
  test_closed_pr_removes_worktree_keeps_branch \
  test_tracked_changes_are_reported \
  test_untracked_files_are_reported \
  test_landed_caches_and_profiles_are_pruned \
  test_cache_beside_real_untracked_work_is_kept \
  test_open_pr_caches_are_kept \
  test_cache_root_holding_tracked_files_is_kept \
  test_profile_directory_with_a_space_is_pruned \
  test_low_disk_alarm_is_logged \
  test_closed_unmerged_pr_keeps_worktree_and_caches \
  test_ignored_private_files_do_not_block_removal \
  test_dry_run_changes_nothing \
  test_main_checkout_is_skipped \
  test_live_process_is_skipped \
  test_commits_not_on_pr_head_are_reported \
  test_open_pr_is_kept \
  test_unknown_process_scan_removes_nothing \
  test_scan_is_silent_and_logged \
  test_pull_request_lookup_failure_removes_nothing \
  test_pull_request_list_at_the_bound_removes_nothing \
  test_locked_worktree_is_not_removed \
  test_disabled_scan_leaves_the_worktree \
  test_task_record_keeps_the_worktree \
  test_unreadable_task_records_keep_the_worktree \
  test_treehouse_pool_slot_is_reported \
  test_orca_listed_worktree_is_removed_through_orca \
  test_orca_listed_dirty_worktree_is_reported \
  test_orca_dry_run_changes_nothing \
  test_orca_refusal_is_reported \
  test_unfinished_orca_removal_is_reported \
  test_live_orca_terminal_keeps_the_worktree \
  test_worktree_containing_a_dirty_worktree_is_kept \
  test_unreadable_orca_list_keeps_the_worktree \
  test_truncated_orca_list_keeps_the_worktree \
  test_missing_pr_head_is_fetched_from_the_pull_ref \
  test_failed_head_fetch_is_reported \
  test_newest_terminal_pr_decides \
  test_commits_off_the_newest_terminal_head_are_reported \
  test_fork_pull_requests_do_not_count \
  test_budget_stops_rotate_through_every_worktree \
  test_lowercase_pr_state_is_a_failed_lookup \
  test_bare_project_name_is_refused \
  test_failed_pass_waits_for_the_next_check_interval \
  test_registered_lane_merged_clean_worktree_is_removed \
  test_registered_lane_with_tracked_changes_is_kept \
  test_registered_lane_with_untracked_file_is_kept \
  test_registered_lane_with_open_terminal_is_kept \
  test_targeted_pass_keeps_a_registered_lane_until_its_terminal_closes \
  test_registered_lane_dry_run_changes_nothing \
  test_spent_lane_record_is_forgotten \
  test_incomplete_lane_terminal_inventory_is_reported \
  test_registered_lane_cache_files_are_kept \
  test_registered_lane_orca_does_not_list_is_removed_by_git \
  test_lane_record_is_kept_when_orca_is_absent \
  test_worktree_two_lanes_name_is_kept \
  test_task_record_beats_a_lane_registration \
  test_lane_inside_a_registered_project_keeps_the_lane_checks
