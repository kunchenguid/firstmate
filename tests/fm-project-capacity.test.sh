#!/usr/bin/env bash
# Behavior tests for project capacity admission: a project that declares how
# many workers it admits at once on this machine never gets a fresh worker
# launched beyond that number (bin/fm-project-capacity-lib.sh owns the
# contract; bin/fm-spawn.sh runs the check).
#
# Every case drives the real bin/fm-spawn.sh against a real project clone with
# an origin, fake tmux and treehouse binaries that log every call, and a real
# markdown backlog when tasks-axi is installed. A deferred spawn is judged by
# what it left behind - no task record, no rendered launch brief, no endpoint,
# no worktree allocation, and a backlog item still queued - never by wording
# alone.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_BACKEND || :

SPAWN="$ROOT/bin/fm-spawn.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-project-capacity)
DEFER_EXIT=75
HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

# --- fixture ----------------------------------------------------------------

write_brief() {  # <home> <id>
  mkdir -p "$1/data/$2"
  cat > "$1/data/$2/brief.md" <<EOF
# Task
## Captain's intent
Run the project's heavy suite for $2.

## Firstmate spec
Exercise project capacity admission.

# Definition of done
Delivery contract: mode=no-mistakes
EOF
}

# A Firstmate home with its own backlog (when tasks-axi is installed) and a
# brief for every named task.
make_home() {  # <home> [task-id...]
  local home=$1 id
  shift
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' codex > "$home/config/crew-harness"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' \
      > "$home/data/backlog.md"
    cat > "$home/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
EOF
  fi
  for id in "$@"; do
    write_brief "$home" "$id"
    add_item "$home" "$id"
  done
}

# A case: one home, a project clone with an origin, and fake tmux/treehouse
# that record every call so a deferral can be proved to have created nothing.
make_case() {  # <name> [task-id...]
  local name=$1 case_dir fakebin
  shift
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir"
  fakebin=$(fm_fakebin "$case_dir")
  : > "$case_dir/calls.log"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
window_file="$FM_FAKE_CALL_LOG.window"
case "$*" in
  *"#{pane_current_path}"*)
    # A spawn that is told to hold waits here, after its capacity check and
    # while it still holds the project lock, until the test releases it.
    if [ -n "${FM_FAKE_HOLD:-}" ]; then
      : > "$FM_FAKE_HOLD.reached"
      i=0
      while [ ! -f "$FM_FAKE_HOLD.release" ]; do
        i=$((i + 1))
        [ "$i" -lt 400 ] || exit 1
        sleep 0.05
      done
    fi
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    # A spawn's endpoint starts here, after its preflight checks and before
    # its backlog commit, so a test can change the backlog mid-launch.
    [ -z "${FM_FAKE_ON_NEW_WINDOW:-}" ] || bash -c "$FM_FAKE_ON_NEW_WINDOW"
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    grep -Fqx -- "$name" "$window_file" 2>/dev/null || printf '%s\n' "$name" >> "$window_file"
    ;;
  kill-window)
    target=
    previous=
    for arg in "$@"; do
      [ "$previous" = -t ] && target=$arg
      previous=$arg
    done
    target=${target##*:}
    target=${target#=}
    grep -Fvx -- "$target" "$window_file" 2>/dev/null > "$window_file.tmp" || true
    mv "$window_file.tmp" "$window_file"
    ;;
esac
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 0
SH
  chmod +x "$fakebin/tmux" "$fakebin/treehouse"
  fm_fake_exit0 "$fakebin" gh gh-axi no-mistakes
  fm_git_init_commit "$case_dir/project"
  fm_git_add_origin "$case_dir/project" "$case_dir/project.origin.git"
  fm_git_init_commit "$case_dir/other-project"
  fm_git_add_origin "$case_dir/other-project" "$case_dir/other-project.origin.git"
  make_home "$case_dir/home" "$@"
  printf '%s\n' "$case_dir"
}

add_item() {  # <home> <id>
  [ "$HAVE_TASKS_AXI" = 1 ] || return 0
  tasks-axi add "$2" "item for $2" --kind ship --file "$1/data/backlog.md" >/dev/null
}

row_state() {  # <home> <id>
  tasks-axi show "$2" --file "$1/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

declare_capacity() {  # <home> <line>...
  local home=$1
  shift
  printf '%s\n' "$@" > "$home/config/project-capacity"
}

# A live worker already on a project: the record shape bin/fm-spawn.sh
# publishes, with its backlog item In flight so cleanup can close it.
write_live() {  # <home> <id> <project-dir> [extra-line...]
  local home=$1 id=$2 project=$3
  shift 3
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$home/absent-worktree-$id" \
    "project=$project" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes" \
    "yolo=off" \
    "spawn_gen=s-$id" \
    "$@"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    add_item "$home" "$id"
    tasks-axi start "$id" --file "$home/data/backlog.md" >/dev/null
  fi
}

# One isolated worktree per spawn, so every admitted launch has its own copy.
new_worktree() {  # <case-dir> <name>
  git -C "$1/project" worktree add --quiet -b "wt-$2" "$1/wt-$2"
  printf '%s\n' "$1/wt-$2"
}

run_spawn() {  # <case-dir> <home> <pane-path> <args...>
  local case_dir=$1 home=$2 pane=$3
  shift 3
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux \
    FM_FAKE_PANE_PATH="$pane" FM_FAKE_CALL_LOG="$case_dir/calls.log" \
    PATH="$case_dir/fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

spawn_ship() {  # <case-dir> <id> [pane-path]
  local case_dir=$1 id=$2 pane=${3:-}
  [ -n "$pane" ] || pane=$(new_worktree "$case_dir" "$id")
  run_spawn "$case_dir" "$case_dir/home" "$pane" "$id" "$case_dir/project" --mode no-mistakes --yolo off
}

# Everything a deferred spawn must not have created for <id>; <worktrees-before>
# is worktree_list taken before the spawn.
assert_nothing_created() {  # <case-dir> <home> <id> <calls-before> <worktrees-before>
  local case_dir=$1 home=$2 id=$3 before=$4 worktrees=$5 after
  assert_absent "$home/state/$id.meta" "a deferred spawn published a task record for $id"
  assert_absent "$home/data/$id/launch-brief.md" "a deferred spawn rendered a launch brief for $id"
  after=$(call_count "$case_dir")
  [ "$after" -eq "$before" ] ||
    fail "a deferred spawn touched the terminal or worktree pool for $id: $(tail -n +"$((before + 1))" "$case_dir/calls.log")"
  assert_equals "$worktrees" "$(worktree_list "$case_dir")" "a deferred spawn left a git worktree for $id"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" "$id")" = queued ] ||
      fail "a deferred spawn moved $id's backlog item: $(row_state "$home" "$id")"
  fi
}

call_count() { wc -l < "$1/calls.log" | tr -d ' '; }

worktree_list() { git -C "$1/project" worktree list --porcelain; }

# --- cases ------------------------------------------------------------------

# The reported incident's shape before any declaration: the project is already
# busy, and nothing caps a further launch. Absent a declaration that stays true.
test_undeclared_capacity_keeps_dispatch_uncapped() {
  local case_dir home out rc=0
  case_dir=$(make_case undeclared task-c)
  home="$case_dir/home"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "an undeclared project refused a spawn: $out"
  assert_contains "$out" "spawned task-c" "an undeclared project did not launch the worker"
  assert_present "$home/state/task-c.meta" "an undeclared project's spawn published no record"
  pass "a project with no declared capacity keeps today's uncapped dispatch"
}

test_available_capacity_admits_the_worker() {
  local case_dir home out rc=0
  case_dir=$(make_case available task-c)
  home="$case_dir/home"
  declare_capacity "$home" "# heavy suite serves two workers" "project 2" "other-project 1"
  write_live "$home" live-a "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a spawn with a free place was refused: $out"
  assert_contains "$out" "spawned task-c" "a spawn with a free place did not launch"
  assert_not_contains "$out" "deferred:" "a spawn with a free place reported a deferral"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" task-c)" = in_flight ] || fail "an admitted spawn did not move its item In flight"
  fi
  pass "a spawn is admitted while its project still has a free place"
}

test_exhausted_capacity_defers_without_leaving_anything_behind() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case exhausted task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn beyond capacity was not deferred: $out"
  assert_contains "$out" "deferred: project project admits 2 worker(s) at once on this machine ($home/config/project-capacity) and 2 already hold a place (live-a, live-b)" \
    "the deferral did not name the capacity and its holders"
  assert_contains "$out" "task task-c was not launched and its backlog item stays queued" \
    "the deferral did not say the task stays queued"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  pass "a spawn beyond capacity is deferred before any record, brief, endpoint, worktree, or backlog move exists"
}

test_finished_occupants_release_their_place() {
  local case_dir home out rc=0
  case_dir=$(make_case finished task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" finished-a "$case_dir/project"
  printf 'done [at=1]: PR https://github.com/o/r/pull/1 checks green\n' > "$home/state/finished-a.status"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a finished occupant must not defer a spawn: $out"
  assert_contains "$out" "spawned task-c" "a spawn behind only a finished occupant did not launch"
  pass "a finished occupant releases its project-capacity place"
}

test_prioritized_spawn_preempts_capacity_without_stopping_other_lanes() {
  local case_dir home pane out rc=0
  case_dir=$(make_case priority-preemption task-p0)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    tasks-axi update task-p0 --priority 0 --file "$home/data/backlog.md" >/dev/null
  fi
  pane=$(new_worktree "$case_dir" task-p0)
  out=$(run_spawn "$case_dir" "$home" "$pane" task-p0 "$case_dir/project" \
    --mode no-mistakes --yolo off --priority 0) || rc=$?
  expect_code 0 "$rc" "a P0 spawn waited behind full ordinary lanes: $out"
  assert_contains "$out" "spawned task-p0" "the P0 did not receive its dedicated worker"
  assert_equals 0 "$(sed -n 's/^priority=//p' "$home/state/task-p0.meta")" \
    "the dedicated worker did not retain its P0 identity for supervision"
  assert_present "$home/state/live-a.meta" "priority preemption stopped the first existing lane"
  assert_present "$home/state/live-b.meta" "priority preemption stopped the second existing lane"
  pass "a prioritized order gets a dedicated worker immediately while full ordinary lanes keep running"
}

# The capacity is the last field, so a project whose clone directory name holds
# spaces can be declared. An indented '#' line is still a comment.
test_spaced_project_name_is_declared() {
  local case_dir home spaced out rc=0
  case_dir=$(make_case spaced task-c)
  home="$case_dir/home"
  spaced="$case_dir/my  heavy project"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$spaced"
  declare_capacity "$home" "   # my  heavy project 9" "my  heavy project 1" "project 5"
  write_live "$home" live-a "$spaced"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$spaced" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a project whose name holds spaces was not capped by its declaration: $out"
  assert_contains "$out" "deferred: project my  heavy project admits 1 worker(s) at once" \
    "the deferral did not use the spaced project's declared capacity"
  assert_absent "$home/state/task-c.meta" "the deferred spaced-name spawn published a record"
  pass "a project name with spaces is declared by taking the capacity from the last field"
}

# A clone directory may be named with a leading '#'. That name is declared when
# the '#' is written against the rest of the name and the line ends with the
# capacity. A '#' followed by whitespace stays a comment even when the line
# ends with a number, and a '#' note that is not a capacity stays a comment.
test_hash_prefixed_project_name_is_declared() {
  local case_dir home hashed spaced out rc=0 wt
  case_dir=$(make_case hash-name task-c task-d)
  home="$case_dir/home"
  hashed="$case_dir/#hash-project"
  spaced="$case_dir/# serves"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$hashed"
  git clone -q "$(git -C "$case_dir/other-project" remote get-url origin)" "$spaced"
  declare_capacity "$home" "# serves 2" "#not-a-capacity" "#hash-project 1"
  write_live "$home" live-a "$hashed"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$hashed" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a project whose name begins with # was not capped by its declaration: $out"
  assert_contains "$out" "deferred: project #hash-project admits 1 worker(s) at once" \
    "the deferral did not use the hash-prefixed project's declared capacity"
  assert_absent "$home/state/task-c.meta" "the deferred hash-prefixed spawn published a record"

  write_live "$home" live-b "$spaced"
  write_live "$home" live-c "$spaced"
  git -C "$spaced" worktree add --quiet -b wt-d "$case_dir/wt-d"
  wt="$case_dir/wt-d"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt" task-d "$spaced" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a '#' comment that ends with a number was read as a capacity: $out"
  assert_contains "$out" "spawned task-d" "a project whose declaration line is a comment did not stay uncapped"
  pass "a project name beginning with # is declared, and a # comment stays a comment"
}

# A home reached through a symlink is still one home: its workers hold one
# place each, not one per spelling of its state directory.
test_symlinked_home_counts_each_worker_once() {
  local case_dir home out rc=0
  case_dir=$(make_case symlinked-home task-c)
  home="$case_dir/home"
  ln -s "$home" "$case_dir/home-link"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  out=$(run_spawn "$case_dir" "$case_dir/home-link" "$(new_worktree "$case_dir" task-c)" \
    task-c "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a spawn through a symlinked home counted its own worker twice: $out"
  assert_contains "$out" "spawned task-c" "a spawn through a symlinked home did not launch"
  pass "a home reached through a symlink counts each of its workers once"
}

# A fresh spawn that restarts an existing task id replaces that task's own
# record, so the record does not hold a place against it. Any other task on the
# project still sees that record as a holder.
test_restart_does_not_count_its_own_record() {
  local case_dir home out rc=0
  case_dir=$(make_case restart task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  fm_write_meta "$home/state/task-c.meta" \
    "window=firstmate:fm-task-c" \
    "project=$case_dir/project" \
    "kind=ship"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  assert_not_contains "$out" "deferred:" "a restart was deferred by its own record"
  [ "$rc" -ne "$DEFER_EXIT" ] || fail "a restart exited with the deferral code: $out"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "another task ignored the restarted task's place: $out"
  assert_contains "$out" "1 already hold a place (task-c)" "another task did not count the restarted task"
  pass "a restart of a task id does not count that task's own record"
}

# A place frees when a worker records its ready PR and when a task is cleaned
# up; each release admits exactly one more worker.
test_release_frees_a_place() {
  local case_dir home out rc=0
  case_dir=$(make_case release task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the full project admitted a worker: $out"

  # PR handoff: the line bin/fm-pr-check.sh records for a ready PR.
  printf 'pr=%s\n' "https://github.com/o/r/pull/7" >> "$home/state/live-a.meta"
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a recorded PR handoff did not free a place: $out"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "one freed place admitted two workers: $out"
  assert_contains "$out" "2 already hold a place (live-b, task-c)" "the new worker did not take the freed place"

  # Cleanup: the real teardown removes the record, which frees its place.
  rc=0
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" live-b 2>&1) || rc=$?
  expect_code 0 "$rc" "cleanup of a live worker failed: $out"
  assert_absent "$home/state/live-b.meta" "cleanup left the worker's record"
  rc=0
  out=$(spawn_ship "$case_dir" task-d) || rc=$?
  expect_code 0 "$rc" "cleanup did not free a place: $out"
  pass "a recorded PR handoff or a cleanup each frees exactly one place"
}

# Only workers on the same project identity hold places: a secondmate record, a
# record for another project, and a scout on another project are ignored, while
# a scout and a legacy record without kind= on this project count.
test_occupancy_counts_only_this_projects_workers() {
  local case_dir home out rc=0
  case_dir=$(make_case occupancy task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 3"
  write_live "$home" scout-a "$case_dir/project"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$home/state/scout-a.meta" && rm -f "$home/state/scout-a.meta.bak"
  fm_write_meta "$home/state/legacy-b.meta" "window=firstmate:fm-legacy-b" "project=$case_dir/project"
  write_live "$home" other-c "$case_dir/other-project"
  fm_write_meta "$home/state/mate-d.meta" "window=remote:mate-d" "project=$case_dir/project" "kind=secondmate"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "records outside this project's workers took a place: $out"
  rc=0
  write_brief "$home" task-e
  add_item "$home" task-e
  out=$(spawn_ship "$case_dir" task-e "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the third worker on the project was not counted: $out"
  assert_contains "$out" "3 already hold a place (legacy-b, scout-a, task-c)" \
    "occupancy counted the wrong records"
  pass "only this project's ship and scout records hold places"
}

# Capacity belongs to the machine: a local secondmate home's workers on a
# separate clone of the same origin count, the declaration comes from the root
# home even when the secondmate spawns, and a remote home's workers never count.
test_capacity_is_shared_by_every_local_home() {
  local case_dir root mate out rc=0 mate_project
  case_dir=$(make_case machine)
  root="$case_dir/home"
  mate="$case_dir/mate"
  make_home "$mate" task-m
  mate_project="$mate/projects/project"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$mate_project"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" \
    > "$root/data/secondmates.md"
  printf -- '- far - a remote mate (host: far.example; root: /srv/fm; home: %s/remote-home; scope: other; projects: project; added 2026-09-01)\n' "$case_dir" \
    >> "$root/data/secondmates.md"
  mkdir -p "$case_dir/remote-home/state"
  fm_write_meta "$case_dir/remote-home/state/far-x.meta" "window=w" "project=$case_dir/project" "kind=ship"
  declare_capacity "$root" "project 1"
  write_live "$root" live-a "$case_dir/project"
  git -C "$mate_project" worktree add --quiet -b wt-m "$case_dir/wt-m"
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-m" task-m "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a local secondmate launched past the machine's capacity: $out"
  assert_contains "$out" "admits 1 worker(s) at once on this machine ($root/config/project-capacity) and 1 already hold a place (live-a in $root)" \
    "the secondmate did not count the root home's worker against the root's declaration"
  assert_absent "$mate/state/task-m.meta" "the deferred secondmate spawn published a record"
  printf 'pr=%s\n' "https://github.com/o/r/pull/8" >> "$root/state/live-a.meta"
  rc=0
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-m" task-m "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "the remote home's worker, or a handed-off one, took the machine's place: $out"
  pass "every local home shares one declared capacity per project origin, and remote homes do not count"
}

# A local home's state directory or task record that cannot be read could hide a
# holder, so admission refuses instead of counting without it.
test_unreadable_holders_refuse_admission() {
  local case_dir root mate out rc=0
  if [ "$(id -u)" = 0 ]; then
    printf 'ok - skipped the unreadable-holder case (root reads files regardless of mode)\n'
    return 0
  fi
  case_dir=$(make_case unreadable-holders task-c)
  root="$case_dir/home"
  mate="$case_dir/mate"
  make_home "$mate"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" \
    > "$root/data/secondmates.md"
  declare_capacity "$root" "project 2"

  write_live "$root" live-a "$case_dir/project"
  chmod 000 "$root/state/live-a.meta"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  chmod 600 "$root/state/live-a.meta"
  expect_code 1 "$rc" "an unreadable task record did not refuse admission: $out"
  assert_contains "$out" "task record $root/state/live-a.meta cannot be read" \
    "the refusal did not name the unreadable task record"
  assert_absent "$root/state/task-c.meta" "a spawn published past an unreadable task record"

  chmod 000 "$mate/state"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  chmod 755 "$mate/state"
  expect_code 1 "$rc" "an unreadable local state directory did not refuse admission: $out"
  assert_contains "$out" "local Firstmate state directory $mate/state cannot be read" \
    "the refusal did not name the unreadable state directory"
  assert_absent "$root/state/task-c.meta" "a spawn published past an unreadable state directory"

  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a readable machine did not admit the worker: $out"
  pass "an unreadable state directory or task record refuses admission rather than undercounting"
}

# Two spawns racing for the last place: the one holding the project lock
# publishes, the other cannot publish while it waits and is deferred afterwards.
test_concurrent_spawns_cannot_both_take_the_last_place() {
  local case_dir home out rc=0 hold i wt
  case_dir=$(make_case concurrent task-a task-b)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  hold="$case_dir/hold"
  wt=$(new_worktree "$case_dir" task-a)
  FM_FAKE_HOLD="$hold" spawn_ship "$case_dir" task-a "$wt" > "$case_dir/a.out" 2>&1 &
  i=0
  while [ ! -f "$hold.reached" ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "the first spawn never reached its launch: $(cat "$case_dir/a.out")"
    sleep 0.05
  done
  out=$(spawn_ship "$case_dir" task-b "$case_dir/unused") || rc=$?
  [ "$rc" -ne 0 ] || fail "a concurrent spawn launched while the last place was being taken: $out"
  assert_absent "$home/state/task-b.meta" "a concurrent spawn published past the last place"
  : > "$hold.release"
  wait || true
  assert_contains "$(cat "$case_dir/a.out")" "spawned task-a" "the lock-holding spawn did not finish"
  rc=0
  out=$(spawn_ship "$case_dir" task-b "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the retried spawn was not deferred once the place was taken: $out"
  assert_absent "$home/state/task-b.meta" "the retried spawn published past capacity"
  pass "concurrent spawns can never both take the last place"
}

# A spawn that fails after admission removes nothing it did not create and
# leaves no record, so it holds no place afterwards.
test_failed_spawn_after_admission_holds_no_place() {
  local case_dir home out rc=0
  case_dir=$(make_case failed task-a task-b)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  printf '%s\n' '# Task' "## Captain's intent" '{TASK}' '' '## Firstmate spec' 'x' > "$home/data/task-a/brief.md"
  out=$(spawn_ship "$case_dir" task-a "$case_dir/unused") || rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne "$DEFER_EXIT" ] || fail "an invalid brief did not fail after admission (exit $rc): $out"
  assert_contains "$out" "still contains {TASK}" "the spawn did not fail where expected"
  assert_absent "$home/state/task-a.meta" "the failed spawn left a record"
  rc=0
  out=$(spawn_ship "$case_dir" task-b) || rc=$?
  expect_code 0 "$rc" "a failed spawn kept holding the only place: $out"
  pass "a spawn that fails after admission leaves no record and holds no place"
}

test_unreadable_declaration_refuses_every_spawn() {
  local case_dir home out rc label body before worktrees
  case_dir=$(make_case unreadable task-c)
  home="$case_dir/home"
  while IFS='|' read -r label body; do
    [ -n "$label" ] || continue
    printf '%b' "$body" > "$home/config/project-capacity"
    before=$(call_count "$case_dir")
    worktrees=$(worktree_list "$case_dir")
    rc=0
    out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
    expect_code 1 "$rc" "$label: an unreadable declaration did not refuse: $out"
    assert_contains "$out" "the project capacity declaration is unreadable" "$label: the refusal did not name the declaration"
    assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  done <<'ROWS'
missing capacity|project\n
zero capacity|project 0\n
non-numeric capacity|other-project two\n
trailing text|project 2 # suite\n
named twice|project 2\nproject 3\n
ROWS
  rm -f "$home/config/project-capacity"
  mkdir "$home/config/project-capacity"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code 1 "$rc" "a declaration that is not a file did not refuse: $out"
  pass "an unreadable declaration refuses every fresh spawn rather than guessing the limit"
}

test_batch_reports_a_deferred_pair() {
  local case_dir home out rc=0
  case_dir=$(make_case batch task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" "task-c=$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a batch whose only pair was deferred did not exit with the deferral status: $out"
  assert_contains "$out" "batch: DEFERRED task-c ($case_dir/project) - a capacity gate" \
    "the batch did not report the deferral"
  assert_contains "$out" "deferred: project" "the child's own deferred line did not name the project cause"
  assert_not_contains "$out" "batch: FAILED" "the batch reported a deferral as a failure"
  pass "a batch reports a capacity deferral as deferred, not failed"
}

# Orca owns its own worktrees and never takes the Treehouse allocation lock, so
# a declared capacity is what makes an Orca spawn take the shared project lock,
# even from an uncapped clone of a capped origin whose worker would still hold a
# place: it refuses while another holder has it, and defers at capacity before
# asking Orca for anything but its runtime status.
test_orca_spawn_is_admitted_under_the_shared_project_lock() {
  local case_dir home out out2 rc=0 rc2 holder i
  command -v node >/dev/null 2>&1 || {
    printf 'ok - skipped the Orca capacity case (node, which the Orca status check needs, is not installed)\n'
    return 0
  }
  case_dir=$(make_case orca task-o)
  home="$case_dir/home"
  cat > "$case_dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = status ]; then
  printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'
  exit 0
fi
printf 'orca %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 1
SH
  chmod +x "$case_dir/fakebin/orca"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$case_dir/project-2"
  declare_capacity "$home" "project 1"

  # shellcheck disable=SC2016 # expanded by the holder's own shell
  FM_HOME="$home" FM_STATE_OVERRIDE='' bash -c '
    . "$1/bin/fm-wake-lib.sh"
    lock=$(fm_treehouse_project_lock_path "$2") || exit 1
    fm_lock_try_acquire "$lock" || exit 1
    : > "$3.held"
    while [ ! -f "$3.release" ]; do sleep 0.05; done
    fm_lock_release "$lock"
  ' _ "$ROOT" "$case_dir/project" "$case_dir/holder" &
  holder=$!
  i=0
  while [ ! -f "$case_dir/holder.held" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || fail "the lock holder never took the project lock"
    sleep 0.05
  done
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-o "$case_dir/project" \
    --backend orca --mode no-mistakes --yolo off) || rc=$?
  rc2=0
  out2=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-o "$case_dir/project-2" \
    --backend orca --mode no-mistakes --yolo off) || rc2=$?
  : > "$case_dir/holder.release"
  wait "$holder" || true
  expect_code 1 "$rc" "an Orca spawn ignored a held project lock: $out"
  assert_contains "$out" "another spawn or cleanup holds the shared project lock for $case_dir/project; refusing to race its capacity admission" \
    "the Orca spawn did not refuse on the shared project lock"
  expect_code 1 "$rc2" "an Orca spawn from an uncapped same-origin clone ignored the held project lock: $out2"
  assert_contains "$out2" "another spawn or cleanup holds the shared project lock for $case_dir/project-2" \
    "the uncapped same-origin clone's Orca spawn did not refuse on the shared project lock"
  assert_absent "$home/state/task-o.meta" "the uncapped clone's Orca spawn published a record while the lock was held"
  assert_no_grep "orca " "$case_dir/calls.log" "the Orca spawn asked Orca for more than its runtime status"

  write_live "$home" live-a "$case_dir/project"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-o "$case_dir/project" \
    --backend orca --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "an Orca spawn beyond capacity was not deferred: $out"
  assert_absent "$home/state/task-o.meta" "the deferred Orca spawn published a record"
  assert_no_grep "orca " "$case_dir/calls.log" "the deferred Orca spawn created an Orca worktree"
  pass "an Orca spawn takes the shared project lock whenever a same-origin clone is capped and defers before creating anything"
}

test_lane_capacity_defers_spawn_past_home_cap() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case lane-cap task-c)
  home="$case_dir/home"
  printf '1\n' > "$home/config/lane-capacity"
  write_live "$home" live-a "$case_dir/project"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn past the lane cap was not deferred: $out"
  assert_contains "$out" "deferred: lane capacity" "the lane deferral did not name lane capacity"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" "task-c=$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a batch past the lane cap was not deferred: $out"
  assert_contains "$out" "batch: DEFERRED task-c ($case_dir/project) - a capacity gate" "the batch did not report the lane deferral"
  assert_contains "$out" "deferred: lane capacity" "the batch hid the child's lane-capacity cause"
  assert_not_contains "$out" "its project is at capacity" "the batch summary blamed project capacity for a lane deferral"
  pass "a spawn past the home lane cap is deferred with exit 75 and creates nothing"
}

# stub_load <case-dir> <load1>: Darwin probes reporting <load1> on 16 cores.
# uname answers Darwin only inside bin/fm-capacity.sh, so the rest of a spawn
# keeps the real platform on a Linux runner.
stub_load() {
  cat > "$1/fakebin/sysctl" <<SH
#!/usr/bin/env bash
case "\${2:-}" in
  vm.loadavg) echo "{ $2 1.00 1.00 }" ;;
  hw.logicalcpu) echo 16 ;;
  *) exec /usr/bin/sysctl "\$@" ;;
esac
SH
  cat > "$1/fakebin/uname" <<'SH'
#!/usr/bin/env bash
case "$(ps -o args= -p "$PPID" 2>/dev/null)" in
  *fm-capacity.sh*) echo Darwin ;;
  *) PATH=/usr/bin:/bin exec uname "$@" ;;
esac
SH
  chmod +x "$1/fakebin/sysctl" "$1/fakebin/uname"
}

test_lane_load_ceiling_defers_spawn_with_stubbed_load() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case lane-load task-c)
  home="$case_dir/home"
  printf '9\nmax-load1 20\n' > "$home/config/lane-capacity"
  stub_load "$case_dir" 200.00
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn under a stubbed load of 200 was not deferred: $out"
  assert_contains "$out" "deferred: lane capacity" "the load deferral did not name lane capacity"
  assert_contains "$out" "load: 200.00 at or over its ceiling 20 (max-load1)" "the load deferral did not name the load cause"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  pass "a spawn under a stubbed load over max-load1 is deferred with exit 75 and creates nothing"
}

test_max_load1_raises_spawn_ceiling_over_cores() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case lane-load-raised task-c)
  home="$case_dir/home"
  printf '9\nmax-load1 40\n' > "$home/config/lane-capacity"
  stub_load "$case_dir" 41.00
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn at load 41 over max-load1 40 was not deferred: $out"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  stub_load "$case_dir" 24.00
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a spawn at load 24 on 16 cores under max-load1 40 was refused: $out"
  assert_contains "$out" "spawned task-c" "a spawn under max-load1 did not launch"
  assert_not_contains "$out" "deferred:" "a spawn under max-load1 was deferred by the core count"
  pass "max-load1 40 on 16 cores admits a spawn at load 24 and defers one at load 41"
}

# An explicit priority is admitted past the lane-cap and host-load deferral
# that holds ordinary work in the same home, without stopping the live lane.
test_prioritized_spawn_passes_lane_and_load_deferral() {
  local case_dir home pane out rc=0 before worktrees
  case_dir=$(make_case priority-lane task-c task-p0)
  home="$case_dir/home"
  printf '1\nmax-load1 20\n' > "$home/config/lane-capacity"
  stub_load "$case_dir" 200.00
  write_live "$home" live-a "$case_dir/project"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "an ordinary spawn past the lane cap under load 200 was not deferred: $out"
  assert_contains "$out" "deferred: lane capacity" "the ordinary deferral did not name lane capacity"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    tasks-axi update task-p0 --priority 0 --file "$home/data/backlog.md" >/dev/null
  fi
  pane=$(new_worktree "$case_dir" task-p0)
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$pane" task-p0 "$case_dir/project" \
    --mode no-mistakes --yolo off --priority 0) || rc=$?
  expect_code 0 "$rc" "a P0 spawn waited behind the lane cap and host load: $out"
  assert_contains "$out" "spawned task-p0" "the P0 did not receive its dedicated worker"
  case "$out" in
    *deferred:*) fail "the admitted P0 spawn still printed a deferral line: $out" ;;
  esac
  assert_equals 0 "$(sed -n 's/^priority=//p' "$home/state/task-p0.meta")" \
    "the dedicated worker did not retain its P0 identity"
  assert_present "$home/state/live-a.meta" "priority admission stopped the existing lane"
  pass "an explicit priority is admitted past the lane cap and load ceiling that defer ordinary work"
}

# An unreadable lane-capacity file is an unknown limit, not permission: a
# prioritized spawn still refuses with exit 1 and creates nothing.
test_prioritized_spawn_still_refuses_unreadable_lane_config() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case priority-lane-bad task-p0)
  home="$case_dir/home"
  printf '1\nbogus 1\n' > "$home/config/lane-capacity"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    tasks-axi update task-p0 --priority 0 --file "$home/data/backlog.md" >/dev/null
  fi
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-p0 "$case_dir/project" \
    --mode no-mistakes --yolo off --priority 0) || rc=$?
  expect_code 1 "$rc" "a P0 spawn under an unreadable lane-capacity file was not refused: $out"
  assert_contains "$out" "lane capacity admission failed" "the refusal did not name the lane admission failure"
  assert_nothing_created "$case_dir" "$home" task-p0 "$before" "$worktrees"
  pass "a prioritized spawn still refuses when the lane-capacity file cannot be read"
}

# A backlog priority that changes while the endpoint starts is adopted at the
# dispatch commit: the already-launched worker keeps its record, so supervision
# never loses it, and that record carries the row's current priority.
assert_race_kept_worker() {  # <case-dir> <home> <id> <out> <rc> <want-priority>
  local case_dir=$1 home=$2 id=$3 out=$4 rc=$5 want=$6
  expect_code 0 "$rc" "a spawn whose row priority changed mid-launch was not committed: $out"
  assert_contains "$out" "warning: backlog item $id priority changed" "the commit did not warn about the priority change"
  assert_present "$home/state/$id.meta" "the launched worker for $id lost its task record"
  assert_equals "$want" "$(sed -n 's/^priority=//p' "$home/state/$id.meta")" \
    "the record for $id did not take the row's current priority"
  [ "$(row_state "$home" "$id")" = in_flight ] ||
    fail "the committed spawn did not move $id's backlog item In flight: $(row_state "$home" "$id")"
  grep -Fqx -- "fm-$id" "$case_dir/calls.log.window" ||
    fail "the launched endpoint for $id was not left running"
}
test_priority_change_during_startup_keeps_worker_with_current_priority() {
  local case_dir home pane out rc=0
  case_dir=$(make_case priority-race task-r task-q)
  home="$case_dir/home"
  if [ "$HAVE_TASKS_AXI" != 1 ]; then
    pass "skipped: tasks-axi is not installed, so no backlog priority can change mid-launch"
    return 0
  fi
  pane=$(new_worktree "$case_dir" task-r)
  out=$(FM_FAKE_ON_NEW_WINDOW="tasks-axi update task-r --priority 0 --file '$home/data/backlog.md' >/dev/null" \
    run_spawn "$case_dir" "$home" "$pane" task-r "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  assert_race_kept_worker "$case_dir" "$home" task-r "$out" "$rc" 0

  tasks-axi update task-q --priority 1 --file "$home/data/backlog.md" >/dev/null
  pane=$(new_worktree "$case_dir" task-q)
  rc=0
  out=$(FM_FAKE_ON_NEW_WINDOW="tasks-axi update task-q --priority 3 --file '$home/data/backlog.md' >/dev/null" \
    run_spawn "$case_dir" "$home" "$pane" task-q "$case_dir/project" \
      --mode no-mistakes --yolo off --priority 1) || rc=$?
  assert_race_kept_worker "$case_dir" "$home" task-q "$out" "$rc" 3
  pass "a backlog priority that changes during endpoint startup keeps the worker and records the row's priority"
}

# A priority rewrite that fails at the dispatch commit is best effort: the
# already-launched worker keeps its record and its In-flight item, and the
# warning names the row priority, the recorded one, and the manual fix.
test_failed_priority_rewrite_keeps_the_launched_worker() {
  local case_dir home pane out rc=0 real
  case_dir=$(make_case priority-rewrite-fails task-w)
  home="$case_dir/home"
  if [ "$HAVE_TASKS_AXI" != 1 ]; then
    pass "skipped: tasks-axi is not installed, so no backlog priority can change mid-launch"
    return 0
  fi
  real=$(command -v mktemp)
  cat > "$case_dir/fakebin/mktemp" <<SH
#!/usr/bin/env bash
case "\$*" in *.priority.*) exit 1 ;; esac
exec "$real" "\$@"
SH
  chmod +x "$case_dir/fakebin/mktemp"
  pane=$(new_worktree "$case_dir" task-w)
  out=$(FM_FAKE_ON_NEW_WINDOW="tasks-axi update task-w --priority 0 --file '$home/data/backlog.md' >/dev/null" \
    run_spawn "$case_dir" "$home" "$pane" task-w "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a failed priority rewrite rolled back the launched worker: $out"
  assert_contains "$out" "warning: backlog item task-w priority changed while its worker started" \
    "the kept worker's warning did not name the priority change"
  assert_contains "$out" "set priority=0" "the warning did not give the manual fix"
  assert_present "$home/state/task-w.meta" "the launched worker lost its task record"
  assert_equals "" "$(sed -n 's/^priority=//p' "$home/state/task-w.meta")" \
    "the task record changed although its priority rewrite failed"
  [ "$(row_state "$home" task-w)" = in_flight ] ||
    fail "the kept worker's backlog item was not moved In flight: $(row_state "$home" task-w)"
  grep -Fqx -- "fm-task-w" "$case_dir/calls.log.window" ||
    fail "the launched endpoint for task-w was not left running"
  pass "a failed priority rewrite at the dispatch commit keeps the launched worker and warns with the manual fix"
}

# Every explicit priority 1-4, not only P0, gets its worker past a full
# project and records that priority for supervision.
test_priorities_one_to_four_are_admitted_past_full_capacity() {
  local case_dir home pane out rc p
  case_dir=$(make_case priority-levels task-p1 task-p2 task-p3 task-p4)
  home="$case_dir/home"
  if [ "$HAVE_TASKS_AXI" != 1 ]; then
    pass "skipped: tasks-axi is not installed, so no backlog row carries a priority"
    return 0
  fi
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  for p in 1 2 3 4; do
    tasks-axi update "task-p$p" --priority "$p" --file "$home/data/backlog.md" >/dev/null
    pane=$(new_worktree "$case_dir" "task-p$p")
    rc=0
    out=$(run_spawn "$case_dir" "$home" "$pane" "task-p$p" "$case_dir/project" \
      --mode no-mistakes --yolo off --priority "$p") || rc=$?
    expect_code 0 "$rc" "a priority $p spawn waited behind a full project: $out"
    assert_contains "$out" "spawned task-p$p" "the priority $p item did not receive its worker"
    assert_equals "$p" "$(sed -n 's/^priority=//p' "$home/state/task-p$p.meta")" \
      "the priority $p worker did not record its priority"
    [ "$(row_state "$home" "task-p$p")" = in_flight ] ||
      fail "the priority $p spawn did not move its item In flight"
  done
  assert_present "$home/state/live-a.meta" "priority admission stopped the existing lane"
  pass "explicit priorities 1-4 are admitted past a full project and recorded"
}

# A priority refusal comes before the launch brief is rendered and before any
# record, endpoint, worktree, or backlog move exists.
assert_priority_refusal_launched_nothing() {  # <case-dir> <home> <id> <calls-before> <worktrees-before>
  local case_dir=$1 home=$2 id=$3 before=$4 worktrees=$5 after
  assert_absent "$home/state/$id.meta" "a refused spawn published a task record for $id"
  after=$(call_count "$case_dir")
  [ "$after" -eq "$before" ] ||
    fail "a refused spawn touched the terminal or worktree pool for $id: $(tail -n +"$((before + 1))" "$case_dir/calls.log")"
  assert_equals "$worktrees" "$(worktree_list "$case_dir")" "a refused spawn left a git worktree for $id"
  [ "$(row_state "$home" "$id")" = queued ] ||
    fail "a refused spawn moved $id's backlog item: $(row_state "$home" "$id")"
}
# A prioritized row spawned without --priority, or with a different one, is
# refused before any record, endpoint, worktree, or backlog move.
test_missing_or_mismatched_priority_refuses_before_anything_exists() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case priority-match task-m task-x)
  home="$case_dir/home"
  if [ "$HAVE_TASKS_AXI" != 1 ]; then
    pass "skipped: tasks-axi is not installed, so no backlog row carries a priority"
    return 0
  fi
  tasks-axi update task-m --priority 2 --file "$home/data/backlog.md" >/dev/null
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-m "$case_dir/project" \
    --mode no-mistakes --yolo off) || rc=$?
  expect_code 1 "$rc" "a priority 2 row spawned without --priority was not refused: $out"
  assert_contains "$out" "pass --priority 2" "the refusal did not name the missing priority"
  assert_priority_refusal_launched_nothing "$case_dir" "$home" task-m "$before" "$worktrees"

  tasks-axi update task-x --priority 1 --file "$home/data/backlog.md" >/dev/null
  before=$(call_count "$case_dir")
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-x "$case_dir/project" \
    --mode no-mistakes --yolo off --priority 0) || rc=$?
  expect_code 1 "$rc" "a priority 1 row spawned with --priority 0 was not refused: $out"
  assert_contains "$out" "priority mismatch" "the refusal did not name the mismatch"
  assert_priority_refusal_launched_nothing "$case_dir" "$home" task-x "$before" "$worktrees"
  pass "a missing or mismatched --priority is refused before any record, endpoint, worktree, or backlog move"
}
# Priority is validated before capacity admission, so a prioritized row spawned
# without --priority on a full project names the missing argument instead of
# deferring as if it were ordinary queued work.
test_missing_priority_is_reported_before_capacity_deferral() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case priority-before-capacity task-m)
  home="$case_dir/home"
  if [ "$HAVE_TASKS_AXI" != 1 ]; then
    pass "skipped: tasks-axi is not installed, so no backlog row carries a priority"
    return 0
  fi
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  tasks-axi update task-m --priority 2 --file "$home/data/backlog.md" >/dev/null
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-m "$case_dir/project" \
    --mode no-mistakes --yolo off) || rc=$?
  expect_code 1 "$rc" "a priority 2 row without --priority on a full project was deferred instead of refused: $out"
  assert_contains "$out" "pass --priority 2" "the refusal did not name the missing priority"
  case "$out" in
    *deferred:*) fail "the missing-priority refusal was masked by a capacity deferral: $out" ;;
  esac
  assert_priority_refusal_launched_nothing "$case_dir" "$home" task-m "$before" "$worktrees"
  pass "a missing --priority is reported before a full project's capacity deferral"
}
test_undeclared_capacity_keeps_dispatch_uncapped
test_available_capacity_admits_the_worker
test_lane_capacity_defers_spawn_past_home_cap
test_lane_load_ceiling_defers_spawn_with_stubbed_load
test_max_load1_raises_spawn_ceiling_over_cores
test_exhausted_capacity_defers_without_leaving_anything_behind
test_finished_occupants_release_their_place
test_prioritized_spawn_preempts_capacity_without_stopping_other_lanes
test_prioritized_spawn_passes_lane_and_load_deferral
test_prioritized_spawn_still_refuses_unreadable_lane_config
test_priority_change_during_startup_keeps_worker_with_current_priority
test_failed_priority_rewrite_keeps_the_launched_worker
test_priorities_one_to_four_are_admitted_past_full_capacity
test_missing_or_mismatched_priority_refuses_before_anything_exists
test_missing_priority_is_reported_before_capacity_deferral
test_spaced_project_name_is_declared
test_hash_prefixed_project_name_is_declared
test_symlinked_home_counts_each_worker_once
test_release_frees_a_place
test_restart_does_not_count_its_own_record
test_occupancy_counts_only_this_projects_workers
test_capacity_is_shared_by_every_local_home
test_unreadable_holders_refuse_admission
test_concurrent_spawns_cannot_both_take_the_last_place
test_failed_spawn_after_admission_holds_no_place
test_unreadable_declaration_refuses_every_spawn
test_batch_reports_a_deferred_pair
test_orca_spawn_is_admitted_under_the_shared_project_lock
