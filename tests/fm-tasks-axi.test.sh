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

# Reproduces the 6 Dec wipe: reading a multi-line note with `show <id> --json`
# fails (show has no JSON output), leaving an empty file; appending only new
# lines and running `update <id> --body-file <file>` must be refused with exit 2
# and leave the backlog byte-identical.
test_note_overwrite_refuses_failed_read_shortening() {
  local dir out rc line_count old_len new_len
  dir=$(make_split note-wipe-repro)
  wrapper_from_code "$dir" add wipe-1 "protect long task notes" >/dev/null \
    || fail "add wipe-1 failed"
  cat > "$dir/code/initial-note.md" <<'EOF'
Owner decision from 5 Dec: keep this task queued until the wrapper safeguard lands.
Investigation found two separate note wipes caused by running show --json before update.
Context link: data/owner-words-2026-12-06/notes-wipe-guard.md.

Next steps:
- Archive the superseded body automatically on every replacement.
- Refuse replacements much shorter than the current note unless deliberate.
EOF
  old_len=$(($(wc -c < "$dir/code/initial-note.md" | tr -d ' ') - 1))
  wrapper_from_code "$dir" update wipe-1 --body-file initial-note.md >/dev/null \
    || fail "initial note seed failed"
  cp "$dir/home/data/backlog.md" "$dir/backlog.before"

  # Simulate the 6 Dec failed read (`show --json` fails with exit 2 because
  # show has no JSON output, leaving an empty extracted note file) followed by
  # appending only the new lines.
  out=$(wrapper_from_code "$dir" show wipe-1 --json 2>&1)
  rc=$?
  expect_code 2 "$rc" "show --json must fail (reproducing the 6 Dec failed read)"
  : > "$dir/code/failed-read.md"
  printf '2026-12-06: owner approved smaller wrapper fix.\n' >> "$dir/code/failed-read.md"
  new_len=$(($(wc -c < "$dir/code/failed-read.md" | tr -d ' ') - 1))

  out=$(wrapper_from_code "$dir" update wipe-1 --body-file failed-read.md 2>&1)
  rc=$?
  expect_code 2 "$rc" "refuse failed-read shortening via --body-file"
  line_count=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
  assert_equals "1" "$line_count" "shortening refusal must be a single line"
  assert_contains "$out" "$new_len bytes" "shortening refusal did not name new size"
  assert_contains "$out" "$old_len bytes" "shortening refusal did not name old size"
  assert_contains "$out" "--deliberate-shorten" "shortening refusal did not name the opt-out"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" \
    || fail "a refused --body-file replacement modified backlog.md"
  assert_absent "$dir/home/data/note-archive.md" \
    "a refused replacement must not create note-archive.md"

  # Verify --body-file=, --body, --body=, and the `edit` alias all enforce the guard.
  out=$(wrapper_from_code "$dir" update wipe-1 --body-file=failed-read.md 2>&1)
  rc=$?
  expect_code 2 "$rc" "refuse shortening via --body-file="
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" \
    || fail "refused --body-file= modified backlog.md"

  out=$(wrapper_from_code "$dir" update wipe-1 --body "only one short line" 2>&1)
  rc=$?
  expect_code 2 "$rc" "refuse shortening via --body"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" \
    || fail "refused --body modified backlog.md"

  out=$(wrapper_from_code "$dir" edit wipe-1 --body="only one short line" 2>&1)
  rc=$?
  expect_code 2 "$rc" "refuse shortening via edit --body="
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" \
    || fail "refused edit --body= modified backlog.md"

  # Empty or whitespace-only replacement is refused even when the current note
  # is below the 80-byte shortening floor.
  wrapper_from_code "$dir" add short-1 "short note task" >/dev/null || fail "add short-1 failed"
  wrapper_from_code "$dir" update short-1 --body "Short existing note under floor." >/dev/null \
    || fail "seed short-1 failed"
  cp "$dir/home/data/backlog.md" "$dir/backlog.short.before"
  printf '   \n\n' > "$dir/code/blank.md"
  out=$(wrapper_from_code "$dir" update short-1 --body-file blank.md 2>&1)
  rc=$?
  expect_code 2 "$rc" "refuse whitespace-only replacement"
  assert_contains "$out" "0 bytes" "empty replacement refusal did not name 0 bytes"
  assert_contains "$out" "32 bytes" "empty replacement refusal did not name old size"
  assert_contains "$out" "--deliberate-shorten" "empty replacement refusal did not name opt-out"
  cmp -s "$dir/backlog.short.before" "$dir/home/data/backlog.md" \
    || fail "refused whitespace-only replacement modified backlog.md"

  out=$(wrapper_from_code "$dir" update short-1 --body="" 2>&1)
  rc=$?
  expect_code 2 "$rc" "refuse empty --body="
  cmp -s "$dir/backlog.short.before" "$dir/home/data/backlog.md" \
    || fail "refused empty --body= modified backlog.md"

  # Invalid combinations fail closed without touching the backlog.
  out=$(wrapper_from_code "$dir" update wipe-1 --body "x" --body-file failed-read.md 2>&1)
  rc=$?
  expect_code 2 "$rc" "refuse both --body and --body-file"
  cmp -s "$dir/backlog.short.before" "$dir/home/data/backlog.md" \
    || fail "refused --body + --body-file modified backlog.md"

  out=$(wrapper_from_code "$dir" update wipe-1 --body 2>&1)
  rc=$?
  expect_code 2 "$rc" "refuse missing --body value"
  cmp -s "$dir/backlog.short.before" "$dir/home/data/backlog.md" \
    || fail "refused missing --body value modified backlog.md"

  pass "fm-tasks-axi.sh refuses failed-read and empty note replacements without modifying the backlog"
}

test_note_overwrite_archives_normal_boundary_and_deliberate() {
  local dir out rc note200 note99 note100
  dir=$(make_split note-archive-flow)

  # 1. Normal replacement of similar length succeeds and archives old note.
  wrapper_from_code "$dir" add norm-1 "normal replacement" >/dev/null || fail "add norm-1 failed"
  cat > "$dir/code/old-norm.md" <<'EOF'
Original multi-line note for norm-1 before routine editing.
Carries enough text to cross the 80-byte floor cleanly.
OLD-NORM-SENTINEL-LINE
EOF
  wrapper_from_code "$dir" update norm-1 --body-file old-norm.md >/dev/null \
    || fail "seed norm-1 failed"
  cat > "$dir/code/new-norm.md" <<'EOF'
Updated multi-line note for norm-1 with a routine prose revision.
Still carries comparable length and adds a new line at the end.
NEW-NORM-SENTINEL-LINE
EOF
  wrapper_from_code "$dir" update norm-1 --body-file new-norm.md >/dev/null \
    || fail "normal replacement failed"
  assert_grep "NEW-NORM-SENTINEL-LINE" "$dir/home/data/backlog.md" \
    "normal replacement did not write new note"
  assert_no_grep "OLD-NORM-SENTINEL-LINE" "$dir/home/data/backlog.md" \
    "old note remained in backlog.md after replacement"
  assert_present "$dir/home/data/note-archive.md" \
    "normal replacement did not archive old note to note-archive.md"
  assert_grep "OLD-NORM-SENTINEL-LINE" "$dir/home/data/note-archive.md" \
    "archived old note missing from home note-archive.md"
  assert_absent "$dir/code/data/note-archive.md" \
    "note-archive.md leaked into the code root"

  # 2. Explicit --archive-body is not duplicated (tasks-axi 0.2.6 rejects duplicates).
  cat > "$dir/code/new-norm-2.md" <<'EOF'
Second updated multi-line note for norm-1 with caller-supplied --archive-body.
Still carries comparable length so the shortening guard lets it through.
SECOND-NORM-SENTINEL-LINE
EOF
  wrapper_from_code "$dir" update norm-1 --body-file new-norm-2.md --archive-body >/dev/null \
    || fail "update with caller-supplied --archive-body failed (likely duplicated)"
  assert_grep "SECOND-NORM-SENTINEL-LINE" "$dir/home/data/backlog.md" \
    "update with explicit --archive-body did not write new note"
  assert_grep "NEW-NORM-SENTINEL-LINE" "$dir/home/data/note-archive.md" \
    "update with explicit --archive-body did not archive previous note"

  # 3. Deliberate opt-out lets a short replacement through and still archives old note.
  wrapper_from_code "$dir" update norm-1 --deliberate-shorten --body "Short final summary." >/dev/null \
    || fail "deliberate shortening with --deliberate-shorten failed"
  assert_grep "Short final summary." "$dir/home/data/backlog.md" \
    "deliberate shortening did not write short note"
  assert_grep "SECOND-NORM-SENTINEL-LINE" "$dir/home/data/note-archive.md" \
    "deliberate shortening did not archive superseded note"

  # Also works via `edit` alias with caller-supplied --archive-body + --deliberate-shorten.
  wrapper_from_code "$dir" update norm-1 --body-file old-norm.md --deliberate-shorten >/dev/null \
    || fail "re-seed norm-1 failed"
  wrapper_from_code "$dir" edit norm-1 --body="Concise note." --archive-body --deliberate-shorten >/dev/null \
    || fail "edit with --archive-body and --deliberate-shorten failed"
  assert_grep "Concise note." "$dir/home/data/backlog.md" \
    "edit with --deliberate-shorten did not update note"

  # 4. Exact 50% threshold boundary: 200-byte note refuses 99 bytes and allows 100 bytes.
  note200=$(perl -e 'print "A" x 200')
  note99=$(perl -e 'print "B" x 99')
  note100=$(perl -e 'print "C" x 100')
  wrapper_from_code "$dir" add bound-1 "boundary test" >/dev/null || fail "add bound-1 failed"
  wrapper_from_code "$dir" update bound-1 --body "$note200" >/dev/null || fail "seed bound-1 failed"
  cp "$dir/home/data/backlog.md" "$dir/backlog.bound.before"
  out=$(wrapper_from_code "$dir" update bound-1 --body "$note99" 2>&1)
  rc=$?
  expect_code 2 "$rc" "99-byte replacement of 200-byte note must be refused"
  assert_contains "$out" "99 bytes" "boundary refusal missing new byte count"
  assert_contains "$out" "200 bytes" "boundary refusal missing old byte count"
  cmp -s "$dir/backlog.bound.before" "$dir/home/data/backlog.md" \
    || fail "refused 99-byte boundary write changed backlog.md"
  wrapper_from_code "$dir" update bound-1 --body "$note100" >/dev/null \
    || fail "100-byte replacement of 200-byte note (exactly 50%) must succeed"
  assert_grep "$note100" "$dir/home/data/backlog.md" "100-byte replacement did not land"
  assert_grep "$note200" "$dir/home/data/note-archive.md" "200-byte note was not archived"

  # 5. Notes below the 80-byte floor can be shortened freely to a non-empty note
  # while still archiving.
  wrapper_from_code "$dir" add floor-1 "below floor test" >/dev/null || fail "add floor-1 failed"
  wrapper_from_code "$dir" update floor-1 --body "Short 50-byte placeholder note before small edits." >/dev/null \
    || fail "seed floor-1 failed"
  wrapper_from_code "$dir" update floor-1 --body "Tiny note." >/dev/null \
    || fail "replacing a sub-80-byte note with a non-empty short note should succeed"
  assert_grep "Tiny note." "$dir/home/data/backlog.md" "sub-floor replacement did not land"
  assert_grep "Short 50-byte placeholder note before small edits." "$dir/home/data/note-archive.md" \
    "sub-floor replacement did not archive old note"

  # 6. Guard also protects tasks in In flight and Done sections, and non-body
  # updates (--title) and --help stay unaffected.
  wrapper_from_code "$dir" add done-1 "done section guard" >/dev/null || fail "add done-1 failed"
  wrapper_from_code "$dir" update done-1 --body "$note200" >/dev/null || fail "seed done-1 failed"
  wrapper_from_code "$dir" start done-1 >/dev/null || fail "start done-1 failed"
  out=$(wrapper_from_code "$dir" update done-1 --body "short in flight" 2>&1)
  rc=$?
  expect_code 2 "$rc" "in-flight task note shortening must be refused"
  wrapper_from_code "$dir" "done" done-1 >/dev/null || fail "done done-1 failed"
  out=$(wrapper_from_code "$dir" update done-1 --body "short done" 2>&1)
  rc=$?
  expect_code 2 "$rc" "done task note shortening must be refused"
  wrapper_from_code "$dir" update done-1 --title "renamed done task" >/dev/null \
    || fail "non-body update --title must pass through"
  wrapper_from_code "$dir" update --help >/dev/null || fail "update --help must pass through"

  pass "fm-tasks-axi.sh auto-archives, enforces the 80-byte/50% threshold, honors --deliberate-shorten, and avoids duplicating --archive-body"
}

# Verify fail-closed behavior on non-markdown backends, exact argv passed to
# tasks-axi (no duplicate --archive-body, no leakage to other subcommands), and
# that the wrapper reads backlog.md directly without ever invoking `tasks-axi show`.
test_note_overwrite_non_markdown_and_direct_read() {
  local dir stub_bin log out rc
  dir="$TMP_ROOT/note-stub"
  stub_bin="$dir/stub-bin"
  log="$dir/stub.log"
  mkdir -p "$stub_bin" "$dir/md/data" "$dir/gh/data"
  empty_backlog "$dir/md/data/backlog.md"
  cat > "$dir/md/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] direct-1 - verify direct markdown read
  This note has well over eighty bytes stored directly in backlog.md so the
  wrapper must measure it from disk without ever calling tasks-axi show.

## Done
EOF
  printf 'backend = "github"\n' > "$dir/gh/.tasks.toml"

  cat > "$stub_bin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = show ]; then
  echo "ERROR: wrapper must not call tasks-axi show" >&2
  exit 99
fi
printf '%s\n' "$*" >> "${STUB_LOG:?}"
exit 0
EOF
  chmod +x "$stub_bin/tasks-axi"

  # 1. Markdown shortening check reads backlog.md directly, never calls `show`.
  : > "$log"
  out=$(cd "$dir" && PATH="$stub_bin:$BASE_PATH" STUB_LOG="$log" FM_HOME="$dir/md" \
    "$WRAPPER" update direct-1 --body "too short" 2>&1)
  rc=$?
  expect_code 2 "$rc" "markdown guard must refuse without calling show"
  assert_equals "" "$(cat "$log")" "refused markdown update must not invoke tasks-axi"

  # Similar-length replacement succeeds without calling `show` and injects --archive-body once.
  : > "$log"
  (cd "$dir" && PATH="$stub_bin:$BASE_PATH" STUB_LOG="$log" FM_HOME="$dir/md" \
    "$WRAPPER" update direct-1 --body "Replacement note that is clearly long enough to exceed half the existing note in backlog.md." >/dev/null) \
    || fail "direct-read normal update failed against stub"
  assert_equals "update direct-1 --body Replacement note that is clearly long enough to exceed half the existing note in backlog.md. --archive-body" \
    "$(cat "$log")" "normal update did not pass expected args with single --archive-body"

  # 2. Non-markdown backend fails closed on body replacement unless --deliberate-shorten.
  : > "$log"
  out=$(cd "$dir" && PATH="$stub_bin:$BASE_PATH" STUB_LOG="$log" FM_HOME="$dir/gh" \
    "$WRAPPER" update gh-1 --body "replacement body" 2>&1)
  rc=$?
  expect_code 2 "$rc" "non-markdown backend body replacement must fail closed"
  assert_contains "$out" "non-markdown backend 'github'" \
    "non-markdown refusal did not name the backend"
  assert_contains "$out" "--deliberate-shorten" \
    "non-markdown refusal did not name the opt-out"
  assert_equals "" "$(cat "$log")" "refused non-markdown update must not invoke tasks-axi"

  # Explicit CLI --backend=github on a markdown home also fails closed.
  out=$(cd "$dir" && PATH="$stub_bin:$BASE_PATH" STUB_LOG="$log" FM_HOME="$dir/md" \
    "$WRAPPER" update direct-1 --backend=github --body "replacement body" 2>&1)
  rc=$?
  expect_code 2 "$rc" "CLI --backend=github body replacement must fail closed"
  assert_contains "$out" "non-markdown backend 'github'" \
    "CLI --backend refusal did not name the override backend"
  assert_equals "" "$(cat "$log")" "refused CLI --backend update must not invoke tasks-axi"

  # Non-markdown backend with --deliberate-shorten strips opt-out and adds --archive-body once.
  : > "$log"
  (cd "$dir" && PATH="$stub_bin:$BASE_PATH" STUB_LOG="$log" FM_HOME="$dir/gh" \
    "$WRAPPER" update gh-1 --body "replacement body" --deliberate-shorten >/dev/null) \
    || fail "non-markdown update with --deliberate-shorten failed"
  assert_equals "update gh-1 --body replacement body --archive-body" "$(cat "$log")" \
    "non-markdown opt-out did not strip --deliberate-shorten and inject --archive-body"

  # Already-supplied --archive-body is not duplicated.
  : > "$log"
  (cd "$dir" && PATH="$stub_bin:$BASE_PATH" STUB_LOG="$log" FM_HOME="$dir/gh" \
    "$WRAPPER" update gh-1 --body "replacement body" --archive-body --deliberate-shorten >/dev/null) \
    || fail "non-markdown update with explicit --archive-body failed"
  assert_equals "update gh-1 --body replacement body --archive-body" "$(cat "$log")" \
    "explicit --archive-body was duplicated"

  # Non-body update and non-update subcommands stay untouched.
  : > "$log"
  (cd "$dir" && PATH="$stub_bin:$BASE_PATH" STUB_LOG="$log" FM_HOME="$dir/gh" \
    "$WRAPPER" update gh-1 --title "only title" >/dev/null) \
    || fail "non-body update on non-markdown backend failed"
  assert_equals "update gh-1 --title only title" "$(cat "$log")" \
    "non-body update must not receive --archive-body"

  : > "$log"
  (cd "$dir" && PATH="$stub_bin:$BASE_PATH" STUB_LOG="$log" FM_HOME="$dir/md" \
    "$WRAPPER" add other-1 "other task" --body "initial note" >/dev/null) \
    || fail "non-update subcommand failed"
  assert_equals "add other-1 other task --body initial note" "$(cat "$log")" \
    "non-update subcommand must not be altered"

  # Unreadable markdown backlog fails closed unless --deliberate-shorten.
  if [ "$(id -u)" -ne 0 ]; then
    : > "$log"
    chmod 000 "$dir/md/data/backlog.md"
    out=$(cd "$dir" && PATH="$stub_bin:$BASE_PATH" STUB_LOG="$log" FM_HOME="$dir/md" \
      "$WRAPPER" update direct-1 --body "replacement body" 2>&1)
    rc=$?
    chmod 600 "$dir/md/data/backlog.md"
    expect_code 2 "$rc" "unreadable markdown backlog must fail closed"
    assert_contains "$out" "--deliberate-shorten" \
      "unreadable backlog refusal did not name the opt-out"
    assert_equals "" "$(cat "$log")" "unreadable backlog refusal must not invoke tasks-axi"
  fi

  pass "fm-tasks-axi.sh reads markdown directly without show, fails closed on non-markdown backends, and leaves other subcommands untouched"
}

test_guard_reports_regular_code_root_backlog
test_guard_reports_foreign_link_and_archive
test_guard_silent_for_single_home
test_note_overwrite_non_markdown_and_direct_read
if [ "$HAVE_TASKS_AXI" = 1 ]; then
  test_bare_tasks_axi_fork_is_detected
  test_wrapper_writes_through_to_home
  test_transitions_never_write_code_root_data
  test_wrapper_overrides_ambient_file
  test_wrapper_refusals
  test_wrapper_refuses_add_start
  test_wrapper_single_home
  test_note_overwrite_refuses_failed_read_shortening
  test_note_overwrite_archives_normal_boundary_and_deliberate
else
  echo "skip: tasks-axi not found; home-addressing cases not run"
fi
