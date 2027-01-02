#!/usr/bin/env bash
# Behavior tests for bin/fm-tasks-axi.sh home addressing and bootstrap's
# shadow-backlog check, over the split layout where the operational home lives
# outside the code root that carries the tracked .tasks.toml.
#
# The fork these guard against: .tasks.toml names data/backlog.md relative to
# the caller's working directory, and tasks-axi writes by renaming a temp file
# over its target, so a bare tasks-axi run from the code root turns a code-root
# symlink into the home's backlog into a private regular copy. The suite proves
# that every write through bin/fm-tasks-axi.sh lands in $FM_HOME/data from the
# code root (including archiving and relative --body-file arguments),
# that the command refuses addressing it cannot keep correct, and that bootstrap
# reports any code-root copy that is not this home's own file while staying
# silent for a link into the home, an absent copy, and the single-home layout.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WRAPPER="$ROOT/bin/fm-tasks-axi.sh"
BOOTSTRAP="$ROOT/bin/fm-bootstrap.sh"
TMP_ROOT=$(fm_test_tmproot fm-tasks-axi)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

# The developer shell may pin any of these; each case states its own layout.
unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

empty_backlog() {  # <path>
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1"
}

# A code root carrying the tracked .tasks.toml and an operational home beside
# it, with the code-root backlog linked into the home the way an operator
# would try to keep the two in sync.
make_split() {  # <name>; prints the case directory
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/code/data" "$dir/home/data" "$dir/home/state" "$dir/home/config"
  fm_test_tasks_toml "$dir/code/.tasks.toml"
  empty_backlog "$dir/home/data/backlog.md"
  ln -s "$dir/home/data/backlog.md" "$dir/code/data/backlog.md"
  printf '%s\n' "$dir"
}

# Run the wrapper from the code root, as firstmate does.
wrapper_from_code() {  # <case-dir> <tasks-axi args...>
  local dir=$1
  shift
  (cd "$dir/code" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$WRAPPER" "$@")
}

# Only the shadow-backlog lines matter here; the rest of a detect-only local
# bootstrap pass reports this host's toolchain, which is not under test, so it
# runs on the bare base PATH where every tool probe is a fast miss.
bootstrap_backlog_lines() {  # <code-root> [<home>]
  local code=$1 home=${2:-}
  if [ -n "$home" ]; then
    PATH="$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  else
    PATH="$BASE_PATH" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  fi
}

test_guard_reports_regular_code_root_backlog() {
  local dir out
  dir=$(make_split guard-regular)
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_equals "" "$out" "a code-root link into this home must stay silent"

  rm "$dir/code/data/backlog.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_equals "" "$out" "an absent code-root backlog must stay silent"

  printf '## In flight\n\n## Queued\n\n- [ ] stray: written from the code root\n\n## Done\n' \
    > "$dir/code/data/backlog.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_contains "$out" "BACKLOG_RECONCILE: code-root $dir/code/data/backlog.md is not this home's $dir/home/data/backlog.md" \
    "a regular code-root backlog beside a separate home was not reported"
  assert_not_contains "$out" "done-archive.md" "an absent code-root archive was reported"
  pass "bootstrap reports a regular code-root backlog and stays silent for a link into the home or no copy"
}

test_guard_reports_foreign_link_and_archive() {
  local dir out
  dir=$(make_split guard-foreign)
  empty_backlog "$dir/elsewhere.md"
  rm "$dir/code/data/backlog.md"
  ln -s "$dir/elsewhere.md" "$dir/code/data/backlog.md"
  printf '## Done\n' > "$dir/code/data/done-archive.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_contains "$out" "code-root $dir/code/data/backlog.md is not this home's" \
    "a code-root backlog linked outside this home was not reported"
  assert_contains "$out" "code-root $dir/code/data/done-archive.md is not this home's $dir/home/data/done-archive.md" \
    "a regular code-root archive beside a separate home was not reported"
  pass "bootstrap reports a code-root backlog linked elsewhere and a forked archive"
}

test_guard_silent_for_single_home() {
  local dir out
  dir="$TMP_ROOT/single-guard"
  mkdir -p "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  empty_backlog "$dir/data/backlog.md"
  printf '## Done\n' > "$dir/data/done-archive.md"
  out=$(bootstrap_backlog_lines "$dir")
  assert_equals "" "$out" "the single-home layout's own backlog was reported as a fork"
  out=$(bootstrap_backlog_lines "$dir" "$dir")
  assert_equals "" "$out" "FM_HOME naming the code root was reported as a fork"
  pass "bootstrap stays silent when the code root is the home"
}

# The end-to-end fork: a bare tasks-axi write from the code root. Whatever the
# installed tasks-axi does to the link, bootstrap must agree with the result:
# a replaced link is reported, a written-through link is not.
test_bare_tasks_axi_fork_is_detected() {
  local dir out
  dir=$(make_split bare-fork)
  (cd "$dir/code" && tasks-axi add bare-1 "written from the code root" >/dev/null 2>&1) \
    || fail "bare tasks-axi add failed in the code root"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  if [ -L "$dir/code/data/backlog.md" ]; then
    assert_grep "bare-1" "$dir/home/data/backlog.md" "a written-through link lost the row"
    assert_equals "" "$out" "a written-through link was reported as a fork"
    pass "bare tasks-axi wrote through the code-root link and bootstrap stayed silent"
  else
    assert_no_grep "bare-1" "$dir/home/data/backlog.md" "the replaced link still reached the home"
    assert_contains "$out" "code-root $dir/code/data/backlog.md is not this home's" \
      "bootstrap missed the fork a bare tasks-axi write left behind"
    pass "bare tasks-axi replaced the code-root link and bootstrap reported the fork"
  fi
}

test_wrapper_writes_through_to_home() {
  local dir i
  dir=$(make_split wrapper-home)
  for i in 1 2; do
    wrapper_from_code "$dir" add "ship-$i" "ship $i" >/dev/null || fail "add ship-$i failed"
    wrapper_from_code "$dir" start "ship-$i" >/dev/null || fail "start ship-$i failed"
    wrapper_from_code "$dir" "done" "ship-$i" >/dev/null || fail "done ship-$i failed"
  done
  wrapper_from_code "$dir" add call-1 "captain call" >/dev/null || fail "add call-1 failed"
  wrapper_from_code "$dir" hold call-1 --reason "awaiting the captain" --kind captain >/dev/null \
    || fail "hold call-1 failed"
  printf 'RELATIVE-BODY-MARKER\n' > "$dir/code/body.md"
  wrapper_from_code "$dir" update call-1 --body-file body.md >/dev/null \
    || fail "update with a caller-relative --body-file failed"
  wrapper_from_code "$dir" prune --keep 1 >/dev/null || fail "prune failed"

  [ -L "$dir/code/data/backlog.md" ] || fail "a wrapper write replaced the code-root link"
  [ "$dir/code/data/backlog.md" -ef "$dir/home/data/backlog.md" ] \
    || fail "the code-root link no longer names the home's backlog"
  assert_grep "call-1" "$dir/home/data/backlog.md" "the held row did not land in the home"
  assert_grep "RELATIVE-BODY-MARKER" "$dir/home/data/backlog.md" \
    "a caller-relative --body-file was not read from the caller's directory"
  assert_present "$dir/home/data/done-archive.md" "archiving did not reach the home"
  assert_grep "ship-1" "$dir/home/data/done-archive.md" "the oldest closed row was not archived in the home"
  assert_absent "$dir/code/data/done-archive.md" "archiving wrote a code-root archive"
  assert_equals "" "$(bootstrap_backlog_lines "$dir/code" "$dir/home")" \
    "bootstrap reported a fork after only wrapper writes"
  pass "fm-tasks-axi.sh writes, holds, archives, and reads relative body files through to the home from the code root"
}

# The split layout with the code root carrying the REAL committed .tasks.toml
# (read from HEAD, so an operator's local edit cannot leak in) and no code-root
# backlog link, so anything written under the code root's data/ is a leak.
# Lifecycle transitions (what spawn and teardown call) and a direct write that
# names the home's backlog with --file from the code root as its working
# directory must leave that data/ empty: the tracked config used to pin the
# archive to a cwd-relative data/done-archive.md, which sent the archive of a
# foreign --file backlog into the code root.
test_transitions_never_write_code_root_data() {
  local dir home status
  dir="$TMP_ROOT/transition-leak"
  home="$dir/home"
  mkdir -p "$dir/code/data" "$home/data" "$home/state" "$home/config"
  git -C "$ROOT" show HEAD:.tasks.toml > "$dir/code/.tasks.toml" \
    || fail "could not read the committed .tasks.toml"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 1\n' > "$home/.tasks.toml"
  empty_backlog "$home/data/backlog.md"
  wrapper_from_code "$dir" add tl-1 "first" >/dev/null || fail "add tl-1 failed"
  wrapper_from_code "$dir" add tl-2 "second" >/dev/null || fail "add tl-2 failed"
  status=$(cd "$dir/code" && FM_HOME="$home" FM_ROOT_OVERRIDE="$dir/code" bash -c '
    . "$1/bin/fm-tasks-axi-lib.sh"
    . "$1/bin/fm-backlog-transition-lib.sh"
    for id in tl-1 tl-2; do
      fm_backlog_start "$2/data" "$id" || { echo "start $id: $FM_BACKLOG_TRANSITION_ERROR"; exit 1; }
      fm_backlog_done "$2/data" "$id" --note "closed" || { echo "done $id: $FM_BACKLOG_TRANSITION_ERROR"; exit 1; }
    done
  ' _ "$ROOT" "$home" 2>&1) || fail "lifecycle transitions failed: $status"
  assert_grep "tl-1" "$home/data/done-archive.md" "the transition archive did not land beside the home's backlog"
  assert_equals "" "$(ls -A "$dir/code/data")" "a lifecycle transition wrote under the code root's data/"

  # A direct --file write whose working directory is the code root.
  wrapper_from_code "$dir" add tl-3 "third" >/dev/null || fail "add tl-3 failed"
  wrapper_from_code "$dir" add tl-4 "fourth" >/dev/null || fail "add tl-4 failed"
  (cd "$dir/code" && tasks-axi "done" tl-3 --file "$home/data/backlog.md" --keep 0 >/dev/null 2>&1 \
    && tasks-axi "done" tl-4 --file "$home/data/backlog.md" --keep 0 >/dev/null 2>&1) \
    || fail "direct done with --file failed"
  assert_grep "tl-3" "$home/data/done-archive.md" "the direct --file archive did not land beside the home's backlog"
  assert_equals "" "$(ls -A "$dir/code/data")" "a direct --file write wrote under the code root's data/"
  pass "lifecycle transitions and --file writes from the code root leave the code root's data/ empty"
}

test_wrapper_overrides_ambient_file() {
  local dir
  dir=$(make_split wrapper-ambient)
  empty_backlog "$dir/decoy.md"
  (cd "$dir/code" && TASKS_AXI_FILE="$dir/decoy.md" FM_HOME="$dir/home" "$WRAPPER" add amb-1 "ambient" >/dev/null) \
    || fail "add under an ambient TASKS_AXI_FILE failed"
  assert_grep "amb-1" "$dir/home/data/backlog.md" "an ambient TASKS_AXI_FILE diverted the write from the home"
  assert_no_grep "amb-1" "$dir/decoy.md" "an ambient TASKS_AXI_FILE received the write"
  wrapper_from_code "$dir" >/dev/null || fail "the no-command dashboard failed"
  pass "fm-tasks-axi.sh pins the home's backlog over an ambient TASKS_AXI_FILE and serves the dashboard"
}

test_wrapper_refusals() {
  local dir out rc before
  dir=$(make_split wrapper-refuse)
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" add r-1 "explicit" --file "$dir/home/data/backlog.md" 2>&1)
  rc=$?
  expect_code 2 "$rc" "--file"
  assert_contains "$out" "drop --file" "--file refusal did not explain itself"
  out=$(wrapper_from_code "$dir" list --file="$dir/home/data/backlog.md" 2>&1)
  rc=$?
  expect_code 2 "$rc" "--file="

  mv "$dir/home/data/backlog.md" "$dir/home/real-backlog.md"
  ln -s "$dir/home/real-backlog.md" "$dir/home/data/backlog.md"
  out=$(wrapper_from_code "$dir" add r-2 "through a link" 2>&1)
  rc=$?
  expect_code 2 "$rc" "symlinked home backlog"
  assert_contains "$out" "is a symlink" "the symlinked home backlog refusal did not name the link"
  [ -L "$dir/home/data/backlog.md" ] || fail "a refused call still replaced the home link"
  assert_equals "$before" "$(cat "$dir/home/real-backlog.md")" "a refused call changed the backlog"

  out=$(cd "$dir/code" && FM_HOME="$dir/missing-home" "$WRAPPER" list 2>&1)
  rc=$?
  expect_code 2 "$rc" "missing data directory"
  pass "fm-tasks-axi.sh refuses caller --file, a symlinked home backlog, and an unresolvable home"
}

# Dispatch alone moves a row to In flight, because only bin/fm-spawn.sh
# creates the task record, status file, and inbox that go with it; a row
# hand-placed there through `add --start` would count as live work nobody runs.
test_wrapper_refuses_add_start() {
  local dir out rc before
  dir=$(make_split wrapper-add-start)
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" add hs-1 "hand-started" --start 2>&1)
  rc=$?
  expect_code 2 "$rc" "add --start"
  assert_contains "$out" "bin/fm-spawn.sh" "the add --start refusal did not name the dispatch path"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused add --start still wrote a row"
  out=$(wrapper_from_code "$dir" create hs-c "hand-started via alias" --start 2>&1)
  rc=$?
  expect_code 2 "$rc" "create --start"
  assert_contains "$out" "bin/fm-spawn.sh" "the create --start refusal did not name the dispatch path"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused create --start still wrote a row"
  wrapper_from_code "$dir" add hs-2 "queued" >/dev/null || fail "plain add was refused"
  assert_grep "hs-2" "$dir/home/data/backlog.md" "plain add did not write its row"
  wrapper_from_code "$dir" start hs-2 >/dev/null || fail "start <id> was refused"
  pass "fm-tasks-axi.sh refuses add --start while plain add and start <id> pass through"
}

test_wrapper_single_home() {
  local dir
  dir="$TMP_ROOT/single-wrapper"
  mkdir -p "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  empty_backlog "$dir/data/backlog.md"
  (cd "$dir" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" add solo-1 "single home" >/dev/null) \
    || fail "add in the single-home layout failed"
  assert_grep "solo-1" "$dir/data/backlog.md" "the single-home layout lost its own backlog write"
  pass "fm-tasks-axi.sh keeps the single-home layout addressing its own code-root backlog"
}


# A single home whose backlog archives after <keep> done rows, for the closure
# counting contract docs/configuration.md "Counting closures" documents.
make_counting_home() {  # <name> <keep>; prints the home directory
  local dir="$TMP_ROOT/$1" keep=$2
  mkdir -p "$dir/data"
  cat > "$dir/.tasks.toml" <<EOF
backend = "markdown"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
done_keep = $keep
EOF
  empty_backlog "$dir/data/backlog.md"
  printf '%s\n' "$dir"
}

# Close one row the way a lifecycle close does, through the wrapper.
close_row() {  # <home> <id> [flag value]
  local dir=$1 id=$2
  shift 2
  (cd "$dir" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" add "$id" "item $id" >/dev/null) \
    || fail "add $id failed"
  (cd "$dir" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" start "$id" >/dev/null) \
    || fail "start $id failed"
  (cd "$dir" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" 'done' "$id" "$@" >/dev/null) \
    || fail "done $id failed"
}

# The documented closure query, over both files; prints its answer for one date.
count_closures_on() {  # <home> <iso-date>
  FM_ROOT_OVERRIDE="$1" "$ROOT/bin/fm-fleet-snapshot.sh" --closures "$2" \
    | sed -n "s/^$2 //p"
}

# Every close stamps a date, under the label the row's links select. The three
# labels are one field, so a closure count must accept all three; a count that
# reads only `(done ...)` silently drops PR-linked and report-linked closures.
test_close_stamps_a_dated_label() {
  local dir today
  dir=$(make_counting_home close-labels 10)
  today=$(date +%Y-%m-%d)
  close_row "$dir" plain-1
  close_row "$dir" pr-1 --pr https://github.com/o/r/pull/1
  close_row "$dir" report-1 --report data/report-1/report.md
  assert_grep "(done $today)" "$dir/data/backlog.md" \
    "a plain close did not stamp (done <date>)"
  assert_grep "(merged $today)" "$dir/data/backlog.md" \
    "a --pr close did not stamp (merged <date>)"
  assert_grep "(reported $today)" "$dir/data/backlog.md" \
    "a --report close did not stamp (reported <date>)"
  [ "$(count_closures_on "$dir" "$today")" = 3 ] \
    || fail "the documented closure count did not see all three close labels"
  pass "every close stamps a dated label the documented closure count reads"
}

# The claim the whole counting contract rests on: done_keep truncates the Done
# SECTION, and the close date survives into the archive. If archiving ever drops
# it, closure history silently collapses to the most recent done_keep rows.
test_close_date_survives_archiving() {
  local dir today archived
  dir=$(make_counting_home close-archive 2)
  today=$(date +%Y-%m-%d)
  close_row "$dir" keep-a
  close_row "$dir" keep-b
  close_row "$dir" keep-c
  close_row "$dir" keep-d
  assert_present "$dir/data/done-archive.md" \
    "closing past done_keep did not archive anything"
  # The oldest rows left the Done section entirely.
  assert_no_grep "keep-a" "$dir/data/backlog.md" \
    "done_keep did not truncate the Done section"
  # ...and kept their close date on the way out.
  assert_grep "keep-a" "$dir/data/done-archive.md" \
    "the truncated row did not reach the archive"
  assert_grep "(done $today)" "$dir/data/done-archive.md" \
    "archiving dropped the close date, so closure history cannot be counted"
  archived=$(grep -cE "^- \\[x\\].*\\(done $today\\)" "$dir/data/done-archive.md")
  [ "$archived" -ge 1 ] \
    || fail "no dated closed row in the archive"
  # Every closure is still counted across both files, none lost to truncation.
  [ "$(count_closures_on "$dir" "$today")" = 4 ] \
    || fail "closures were lost across the truncation boundary: got $(count_closures_on "$dir" "$today") of 4"
  pass "the close date survives archiving so closures stay countable past done_keep"
}

# A date before the closure origin must answer "not recorded", never a count
# that reads as zero; a recorded date with no closures must still answer 0.
test_closure_query_before_origin_is_not_recorded() {
  local dir today
  dir=$(make_counting_home close-origin 10)
  today=$(date +%Y-%m-%d)
  [ "$(count_closures_on "$dir" 2000-01-01)" = "not recorded" ] \
    || fail "a home with no dated close answered a count instead of not recorded"
  close_row "$dir" origin-1
  [ "$(count_closures_on "$dir" 2000-01-01)" = "not recorded" ] \
    || fail "a date before the derived origin answered a count instead of not recorded"
  [ "$(count_closures_on "$dir" 2999-01-01)" = 0 ] \
    || fail "a date after the origin with no closures did not answer 0"
  [ "$(count_closures_on "$dir" "$today")" = 1 ] \
    || fail "the origin day did not count its closure"
  printf '2999-01-01\n' > "$dir/data/closure-origin"
  [ "$(count_closures_on "$dir" "$today")" = "not recorded" ] \
    || fail "data/closure-origin did not override the derived origin"
  [ "$(count_closures_on "$dir" 2999-01-01)" = 0 ] \
    || fail "the declared origin day with no closures did not answer 0"
  pass "a closure query before the origin answers not recorded, not zero"
}

test_guard_reports_regular_code_root_backlog
test_guard_reports_foreign_link_and_archive
test_guard_silent_for_single_home
if [ "$HAVE_TASKS_AXI" = 1 ]; then
  test_bare_tasks_axi_fork_is_detected
  test_wrapper_writes_through_to_home
  test_transitions_never_write_code_root_data
  test_wrapper_overrides_ambient_file
  test_wrapper_refusals
  test_wrapper_refuses_add_start
  test_wrapper_single_home
  test_close_stamps_a_dated_label
  test_close_date_survives_archiving
  test_closure_query_before_origin_is_not_recorded
else
  echo "skip: tasks-axi not found; home-addressing cases not run"
fi
