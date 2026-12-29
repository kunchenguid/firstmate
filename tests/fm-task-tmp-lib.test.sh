#!/usr/bin/env bash
# Behavior tests for the base of the per-task temporary paths (fm-task-tmp).
#
# bin/fm-task-tmp-lib.sh owns the base under which a task's temp root and the
# staged launch directory live: the host's system temporary root when it is
# usable, the host's own temporary directory (TMPDIR) when it is not, and a
# private per-user directory under $HOME when neither is. A host without a
# usable /tmp - a Termux phone on Android has none, and exports
# TMPDIR=<prefix>/tmp instead - must still be able to launch a task, and the
# teardown that later removes those paths must resolve the same base.
#
# A base is usable only when it also protects the names of the per-task
# directories inside it, and it is always an absolute path: another local
# user who can write in the base may replace a staged launch directory, and
# the pane that sources it and the teardown that removes it run in another
# directory.
#
# These tests drive the shared helper's public interface and a real fm-teardown
# subprocess against a fixture home, so the base both callers use is proven, not
# restated.
#
# This suite does not source tests/lib.sh, so exempt its teardown subprocess
# from the gate-lifecycle refusal (bin/fm-gate-refuse-lib.sh) the way lib.sh
# does for the rest of the suite: the no-mistakes gate runs this suite from a
# gate worktree, which the guard would otherwise refuse.
export FM_GATE_REFUSE_BYPASS=1

# Pin the fixture umask, the way tests/lib.sh does for the rest of the suite:
# this suite does not source that library, so it does not inherit its pin.
# The base candidates below stand in for a host's temporary directory, and a
# candidate nobody else may write in is the only one the base owner accepts,
# so a permissive ambient umask (e.g. 0002) would make every `mkdir` fixture
# group-writable and refuse the very base these cases are about.
umask 022

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=bin/fm-task-tmp-lib.sh
. "$ROOT/bin/fm-task-tmp-lib.sh"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

assert_equals() {  # <expected> <actual> <label>
  [ "$1" = "$2" ] || fail "$3 (expected '$1', got '$2')"
}

assert_contains() {  # <haystack> <needle> <label>
  case "$1" in
  *"$2"*) : ;;
  *) fail "$3 (missing: '$2')" ;;
  esac
}

assert_not_contains() {  # <haystack> <needle> <label>
  case "$1" in
  *"$2"*) fail "$3 (unexpected: '$2')" ;;
  *) : ;;
  esac
}

assert_present() {  # <path> <label>
  [ -e "$1" ] || fail "$2"
}

assert_absent() {  # <path> <label>
  [ ! -e "$1" ] || fail "$2"
}

# Every env -i child shell below runs bash --norc: with SHLVL unset and a
# socket on stdin, bash takes itself for a remote shell and reads the system
# startup file, which may replace the PATH the case set.

TMP_ROOT=

cleanup() {
  [ -n "${TMP_ROOT:-}" ] && rm -rf "$TMP_ROOT"
  return 0
}
trap cleanup EXIT

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-task-tmp-tests.XXXXXX") || fail "cannot create the fixture temp root"

# The base resolver the scrubbed-environment case below drives: it sources the
# base owner and points its system temporary root at the path it is given,
# which is how a host without a usable /tmp is simulated.
cat > "$TMP_ROOT/base-resolver.sh" <<'SH'
. "$1"
fm_task_tmp_system_root() { printf '%s' "$2"; }
fm_task_tmp_base
SH

# A directory that stands in for a host's own temporary directory: the place a
# host without a usable /tmp keeps its temporary files.
HOST_TMP="$TMP_ROOT/host-tmp"
mkdir -p "$HOST_TMP" || fail "cannot create the host temp fixture"

dir_mode() {  # <path>
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

test_base_prefers_the_first_usable_candidate() {
  local base
  base=$(fm_task_tmp_base_pick "$HOST_TMP" "$TMP_ROOT/never-used") \
    || fail "the usable candidate was not selected"
  assert_equals "$HOST_TMP" "$base" "the first usable candidate was not the one selected"
  pass "the first usable candidate is the base"
}

test_base_falls_back_to_the_host_temp_directory_without_a_usable_tmp() {
  # A host without a usable /tmp: the primary candidate does not exist, so the
  # host's own temporary directory is used instead.
  local base
  base=$(fm_task_tmp_base_pick "$TMP_ROOT/no-such-tmp" "$HOST_TMP") \
    || fail "the host temp directory was not used when the primary candidate was missing"
  assert_equals "$HOST_TMP" "$base" "the host temp directory was not selected"

  # A primary candidate that is not a directory is not usable either.
  printf 'not a directory\n' > "$TMP_ROOT/not-a-dir"
  base=$(fm_task_tmp_base_pick "$TMP_ROOT/not-a-dir" "$HOST_TMP") \
    || fail "the host temp directory was not used when the primary candidate was not a directory"
  assert_equals "$HOST_TMP" "$base" "a non-directory candidate was selected as the base"
  pass "a host without a usable /tmp resolves the host temp directory as the base"
}

test_base_refuses_when_no_candidate_is_usable() {
  local base rc=0
  base=$(fm_task_tmp_base_pick "$TMP_ROOT/no-such-tmp" "" 2>/dev/null) || rc=$?
  [ "$rc" -ne 0 ] || fail "a base was selected although no candidate was usable"
  assert_equals "" "$base" "a base was printed although no candidate was usable"
  pass "no usable candidate refuses instead of naming a base"
}

test_base_refuses_a_shared_directory_that_cannot_protect_the_staged_names() {
  # Another local user who can write in the base may move a directory
  # Firstmate created there and put their own in its place, and the pane
  # sources the launch file that path names. A base therefore has to keep
  # other users out of it, or be sticky, where only the owner of an entry may
  # remove it. A shared directory without that protection is no base: the
  # private per-user directory is used instead.
  local home="$TMP_ROOT/shared-home" shared="$TMP_ROOT/shared-tmp" base
  mkdir -p "$home" "$shared" || fail "cannot create the shared-directory fixture"
  chmod 0777 "$shared" || fail "cannot make the shared fixture writable by others"
  base=$(env -i HOME="$home" TMPDIR="$shared" PATH="$PATH" bash --norc "$TMP_ROOT/base-resolver.sh" \
    "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root") \
    || fail "the base owner refused every base"
  assert_equals "$home/.cache/firstmate/tmp" "$base" \
    "a shared directory without sticky protection was selected as the base"
  # The same directory with the sticky bit set protects the names of the
  # entries in it: only the owner of an entry may remove it.
  chmod 1777 "$shared" || fail "cannot make the shared fixture sticky"
  base=$(env -i HOME="$home" TMPDIR="$shared" PATH="$PATH" bash --norc "$TMP_ROOT/base-resolver.sh" \
    "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root") \
    || fail "the base owner refused a sticky base"
  assert_equals "$shared" "$base" "a sticky base was not selected"
  # A private directory of this user keeps every other user out of it.
  chmod 0700 "$shared" || fail "cannot make the shared fixture private"
  base=$(env -i HOME="$home" TMPDIR="$shared" PATH="$PATH" bash --norc "$TMP_ROOT/base-resolver.sh" \
    "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root") \
    || fail "the base owner refused a private base"
  assert_equals "$shared" "$base" "a private base was not selected"
  pass "a base that cannot protect the staged names is refused in favour of the private one"
}

test_base_refuses_a_private_directory_under_an_ancestor_others_can_rename_in() {
  # Renaming a directory takes write access to its parent only, so a private
  # base under a world-writable, non-sticky ancestor can be replaced as a whole.
  # A group-writable ancestor is trusted: group membership is admin controlled.
  local home="$TMP_ROOT/ancestor-home" scratch="$TMP_ROOT/scratch" mode base
  mkdir -p "$home" "$scratch/alice" || fail "cannot create the ancestor fixture"
  chmod 0700 "$scratch/alice" || fail "cannot make the candidate private"
  chmod 0777 "$scratch" || fail "cannot make the ancestor world-writable"
  base=$(env -i HOME="$home" TMPDIR="$scratch/alice" PATH="$PATH" bash --norc \
    "$TMP_ROOT/base-resolver.sh" "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root") \
    || fail "the base owner refused every base"
  assert_equals "$home/.cache/firstmate/tmp" "$base" \
    "a private directory under a world-writable ancestor was selected as the base"
  for mode in 0770 1777; do
    chmod "$mode" "$scratch" || fail "cannot set mode $mode on the ancestor"
    base=$(env -i HOME="$home" TMPDIR="$scratch/alice" PATH="$PATH" bash --norc \
      "$TMP_ROOT/base-resolver.sh" "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root") \
      || fail "the base owner refused a base under a mode $mode ancestor"
    assert_equals "$scratch/alice" "$base" "a base under a mode $mode ancestor was not selected"
  done
  # The private per-user directory is held to the same ancestor rule.
  chmod 0777 "$home" || fail "cannot make the home fixture world-writable"
  if base=$(env -i HOME="$home" PATH="$PATH" bash --norc "$TMP_ROOT/base-resolver.sh" \
    "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root"); then
    fail "a per-user base under a world-writable ancestor was selected: $base"
  fi
  chmod 0700 "$home"
  pass "a base whose ancestors let other users rename entries is refused"
}

test_base_accepts_the_termux_directory_layout() {
  # Android's layout above Termux's $PREFIX/tmp: group-writable directories,
  # two of them owned by the system account (uid 1000). That ownership cannot
  # be created here, so the mode and owner lookup is stubbed for the fixture.
  local device="$TMP_ROOT/termux" files base want tmpdir
  mkdir -p "$device/data/data/com.termux/files/usr/tmp" "$device/data/data/com.termux/files/home" \
    || fail "cannot create the Termux fixture"
  device=$(cd "$device" && pwd -P)
  files="$device/data/data/com.termux/files"
  chmod 0700 "$files/usr/tmp" || fail "cannot make the Termux temp directory private"
  for tmpdir in "$files/usr/tmp" ""; do
    want=${tmpdir:-$files/home/.cache/firstmate/tmp}
    # shellcheck disable=SC2016 # Expanded by the child shell.
    base=$(env -i HOME="$files/home" TMPDIR="$tmpdir" PATH="$PATH" bash --norc -c '
      . "$1/bin/fm-task-tmp-lib.sh"
      device=$2
      eval "real_$(declare -f fm_task_tmp_dir_mode_uid)"
      fm_task_tmp_dir_mode_uid() {
        case "$1" in
        "$device") echo "755 0" ;;
        "$device/data" | "$device/data/data") echo "771 1000" ;;
        "$device/data/data/com.termux/files") echo "771 $UID" ;;
        "$device/data/data/com.termux" | "$device/data/data/com.termux/files/usr"*) echo "700 $UID" ;;
        *) real_fm_task_tmp_dir_mode_uid "$1" ;;
        esac
      }
      fm_task_tmp_system_root() { printf "%s" "$device/no-tmp"; }
      fm_task_tmp_base
    ' _ "$ROOT" "$device") || fail "the Termux layout was refused (TMPDIR='$tmpdir')"
    assert_equals "$want" "$base" "the Termux layout did not resolve the expected base"
  done
  pass "the Termux directory layout is accepted"
}

test_base_resolves_a_relative_candidate_to_an_absolute_path() {
  # The pane that sources the staged launch file and the teardown that
  # removes it run in another directory, so the base has to be an absolute
  # path: a relative one names a different directory there.
  local dir="$TMP_ROOT/relative-host" home="$TMP_ROOT/relative-home" base expected root
  mkdir -p "$dir/host-tmp" "$home" || fail "cannot create the relative-candidate fixture"
  base=$(cd "$dir" && env HOME="$home" TMPDIR=./host-tmp PATH="$PATH" bash "$TMP_ROOT/base-resolver.sh" \
    "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root") \
    || fail "the base owner refused a relative candidate"
  case "$base" in
  /*) : ;;
  *) fail "the base for a relative candidate is not an absolute path: $base" ;;
  esac
  expected=$(cd "$dir/host-tmp" && pwd -P)
  assert_equals "$expected" "$base" "the relative candidate did not resolve to its own directory"
  # The path the spawn records names the same directory from anywhere.
  root=$(fm_task_tmp_root "$base" "relative-task")
  rm -rf "$root"
  fm_task_tmp_private_dir "$root" "task temp root" \
    || fail "the per-task temp root could not be created under the resolved base"
  (cd / && [ -d "$root" ]) \
    || fail "the resolved base does not name the same directory from another working directory"
  rm -rf "$root"
  # A relative candidate that cannot be resolved is refused rather than
  # returned: a path that names no directory here would name a different one
  # where it is used.
  base=$(cd "$dir" && env HOME="$home" TMPDIR=./no-such-dir PATH="$PATH" bash "$TMP_ROOT/base-resolver.sh" \
    "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root") \
    || fail "the base owner refused every base"
  assert_equals "$home/.cache/firstmate/tmp" "$base" \
    "a relative candidate that cannot be resolved was selected as the base"
  pass "a relative candidate is resolved to an absolute path"
}

test_base_resolves_the_per_user_directory_in_a_scrubbed_environment() {
  # The transport that starts a phone's second mate runs the spawn under
  # `env -i` with HOME and nothing else (bin/fm-remote-job-worker.sh), so a
  # host whose system temporary root is unusable and whose TMPDIR is unset
  # still needs a base: the private per-user directory under HOME. The
  # resolver fixture points the system temporary root at a path that does not
  # exist, which is what a host without /tmp looks like to the base owner.
  local home="$TMP_ROOT/scrubbed-home" base mode root
  mkdir -p "$home" || fail "cannot create the scrubbed home fixture"
  base=$(env -i HOME="$home" PATH="$PATH" bash --norc "$TMP_ROOT/base-resolver.sh" \
    "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root") \
    || fail "the base owner refused a base under a scrubbed environment"
  assert_equals "$home/.cache/firstmate/tmp" "$base" \
    "a scrubbed environment did not resolve the per-user base"
  assert_present "$base" "the per-user base was not created"
  mode=$(dir_mode "$base")
  assert_equals "700" "$mode" "the per-user base is not mode 700"
  fm_task_tmp_usable "$base" || fail "the per-user base is not usable: $base"
  # The spawn creates the per-task temp root under the base, so the base has
  # to hold one.
  root=$(fm_task_tmp_root "$base" "scrubbed-task")
  rm -rf "$root"
  fm_task_tmp_private_dir "$root" "task temp root" \
    || fail "the per-task temp root could not be created under the per-user base"
  assert_present "$root" "the per-task temp root was not created under the per-user base"
  mode=$(dir_mode "$root")
  assert_equals "700" "$mode" "the per-task temp root under the per-user base is not mode 700"
  rm -rf "$root"
  # An existing base of this user is tightened to the privacy a fresh one gets.
  chmod 770 "$base"
  base=$(env -i HOME="$home" PATH="$PATH" bash --norc "$TMP_ROOT/base-resolver.sh" \
    "$ROOT/bin/fm-task-tmp-lib.sh" "$TMP_ROOT/no-such-system-root") \
    || fail "an existing per-user base was refused"
  mode=$(dir_mode "$base")
  assert_equals "700" "$mode" "an existing per-user base was not tightened to mode 700"
  pass "a scrubbed environment resolves the private per-user base"
}

test_registry_validation_stages_without_a_usable_tmp() {
  # Termux has no /tmp, and the remote transport passes no TMPDIR. Every second
  # mate spawn validates the registry first, so that staging has to follow the
  # same base. The mktemp stub is the /tmp-less host: nothing can be made there.
  local dir="$TMP_ROOT/registry-scrubbed" real out
  real=$(command -v mktemp) || fail "no mktemp on PATH"
  mkdir -p "$dir/bin" "$dir/user" "$dir/mate" || fail "cannot create the registry fixture"
  cat > "$dir/bin/mktemp" <<STUB
#!/bin/sh
for arg in "\$@"; do
  case "\$arg" in /tmp/fm-secondmate-registry.*) echo "mktemp: no /tmp on this host" >&2; exit 1 ;; esac
done
exec "$real" "\$@"
STUB
  chmod +x "$dir/bin/mktemp"
  printf -- '- phone-mate - phone (home: %s; scope: phone; projects: ; added 2026-01-01)\n' \
    "$dir/mate" > "$dir/secondmates.md"
  # shellcheck disable=SC2016 # Expanded by the child shell.
  out=$(env -i HOME="$dir/user" PATH="$dir/bin:$PATH" bash --norc -c '
    . "$1/bin/fm-secondmate-registry-lib.sh"
    no_tmp="$2/no-tmp"
    fm_task_tmp_system_root() { printf "%s" "$no_tmp"; }
    secondmate_registry_validate_bindings "$2/secondmates.md" secondmate_registry_path_key \
      phone-mate "$2/mate" || { echo "$SECONDMATE_REGISTRY_ERROR"; exit 1; }
  ' _ "$ROOT" "$dir" 2>&1) || fail "registry validation failed without a usable /tmp: $out"
  pass "registry validation stages under the resolved base without a usable /tmp"
}

test_registry_validation_does_not_stage_in_a_shared_tmpdir() {
  # The registry validation stages its state under the base the base owner
  # resolves, never under a raw TMPDIR: a directory another local user can
  # write in lets that user replace the staged file the validation reads.
  # The mktemp stub records the template it was handed, and that template
  # names the directory the state lands in.
  local dir="$TMP_ROOT/registry-shared" real shared home template out
  real=$(command -v mktemp) || fail "no mktemp on PATH"
  shared="$dir/shared-tmp"
  home="$dir/user"
  template="$dir/staged-template"
  mkdir -p "$dir/bin" "$shared" "$home" "$dir/mate" \
    || fail "cannot create the shared TMPDIR fixture"
  chmod 0777 "$shared" || fail "cannot make the shared fixture writable by others"
  cat > "$dir/bin/mktemp" <<STUB
#!/bin/sh
for arg in "\$@"; do printf '%s\n' "\$arg" >> "$template"; done
exec "$real" "\$@"
STUB
  chmod +x "$dir/bin/mktemp"
  printf -- '- phone-mate - phone (home: %s; scope: phone; projects: ; added 2026-01-01)\n' \
    "$dir/mate" > "$dir/secondmates.md"
  # shellcheck disable=SC2016 # Expanded by the child shell.
  out=$(env -i HOME="$home" TMPDIR="$shared" PATH="$dir/bin:$PATH" bash --norc -c '
    . "$1/bin/fm-secondmate-registry-lib.sh"
    no_tmp="$2/no-tmp"
    fm_task_tmp_system_root() { printf "%s" "$no_tmp"; }
    secondmate_registry_validate_bindings "$2/secondmates.md" secondmate_registry_path_key \
      phone-mate "$2/mate" || { echo "$SECONDMATE_REGISTRY_ERROR"; exit 1; }
  ' _ "$ROOT" "$dir" 2>&1) || fail "registry validation failed with a shared TMPDIR: $out"
  assert_present "$template" "the registry validation staged nothing"
  assert_not_contains "$(cat "$template")" "$shared/" \
    "the registry validation staged its state in a shared TMPDIR"
  pass "the registry validation stages under the resolved base, not a shared TMPDIR"
}

test_herdr_presentation_lock_resolves_without_a_usable_system_root() {
  # A host without /tmp still gets a presentation lock, and every login
  # context of one account gets the same one whether or not it has TMPDIR.
  local dir="$TMP_ROOT/herdr-lock" want tmpdir lock
  mkdir -p "$dir/user" "$dir/tmpdir" || fail "cannot create the lock fixture"
  want="$dir/user/.cache/firstmate/tmp/firstmate-herdr-presentation-$(id -u)"
  for tmpdir in "" "$dir/tmpdir"; do
    # shellcheck disable=SC2016 # Expanded by the child shell.
    lock=$(env -i HOME="$dir/user" TMPDIR="$tmpdir" PATH="$PATH" bash --norc -c '
      . "$1/bin/backends/herdr.sh"
      no_tmp="$2/no-tmp"
      fm_task_tmp_system_root() { printf "%s" "$no_tmp"; }
      fm_backend_herdr_presentation_session_socket_path() { printf "%s/s.sock" "$2"; }
      fm_backend_herdr_presentation_session_lock_path fmtest
    ' _ "$ROOT" "$dir" 2>&1) || fail "no presentation lock without a usable /tmp: $lock"
    case "$lock" in
    "$want"/order-*.lock) ;;
    *) fail "the presentation lock is not in the per-user namespace (TMPDIR='$tmpdir'): $lock" ;;
    esac
    assert_present "$want" "the presentation lock namespace was not created"
  done
  pass "the herdr presentation lock resolves without a usable /tmp, whatever TMPDIR is"
}

test_base_reads_modes_with_the_stock_system_stat() {
  # The stock tools alone (no GNU stat on PATH, as on macOS) must report every
  # permission bit and the sticky bit the protection check reads.
  local dir="$TMP_ROOT/stat-modes" want info
  mkdir "$dir" || fail "cannot create the mode fixture"
  for want in 700 755 775 1777 750; do
    chmod "$want" "$dir" || fail "cannot set mode $want on the fixture"
    # shellcheck disable=SC2016 # expanded by the inner shell
    info=$(env -i PATH=/usr/bin:/bin bash --norc -c '. "$1"; fm_task_tmp_dir_mode_uid "$2"' \
      _ "$ROOT/bin/fm-task-tmp-lib.sh" "$dir") || fail "the stock stat could not read mode $want"
    assert_equals "$((8#$want))" "$((8#${info%% *}))" "the stock stat misread mode $want"
    assert_equals "$(id -u)" "${info##* }" "the stock stat misread the owner of mode $want"
  done
  chmod 700 "$dir"
  pass "the stock system stat reports permission and sticky bits"
}

test_base_on_this_host_is_usable() {
  local base
  base=$(fm_task_tmp_base) || fail "this host has no usable temporary directory"
  [ -n "$base" ] || fail "this host resolved an empty temporary directory base"
  fm_task_tmp_usable "$base" || fail "this host resolved a base that is not usable: $base"
  # /tmp stays the base on a host that has one, so the existing per-task paths
  # do not move.
  if fm_task_tmp_usable /tmp; then
    assert_equals "/tmp" "$base" "/tmp is usable on this host but was not selected as the base"
  fi
  pass "this host resolves a usable base for the per-task temporary paths"
}

test_task_temp_root_is_created_private() {
  local root mode
  root=$(fm_task_tmp_root "$HOST_TMP" "tmp-lib-private")
  rm -rf "$root"
  fm_task_tmp_private_dir "$root" "task temp root" \
    || fail "the private task temp root was not created"
  assert_present "$root" "the private task temp root was not created"
  mode=$(dir_mode "$root")
  assert_equals "700" "$mode" "the private task temp root is not mode 700"
  assert_equals "1" "${FM_TASK_TMP_PRIVATE_DIR_CREATED:-}" \
    "a freshly created task temp root was not reported as created"
  pass "the per-task temp root is created as a private directory"
}

test_task_temp_root_refuses_an_existing_directory_that_is_not_private() {
  local root out rc=0
  root="$HOST_TMP/fm-tmp-lib-unsafe"
  rm -rf "$root"
  mkdir -p "$root"
  chmod 770 "$root"
  out=$(fm_task_tmp_private_dir "$root" "task temp root" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a group-writable task temp root was accepted"
  assert_contains "$out" "already exists and is not a private directory owned by this user" \
    "the refusal for an existing unsafe directory did not name that case"
  assert_not_contains "$out" "could not create" \
    "the refusal for an existing unsafe directory claimed it could not be created"
  pass "an existing task temp root that is not private is refused as such"
}

test_task_temp_root_refuses_when_it_cannot_be_created() {
  # The parent is a regular file, so the directory can never exist there.
  local parent out rc=0
  parent="$TMP_ROOT/not-a-parent-dir"
  printf 'not a directory\n' > "$parent"
  out=$(fm_task_tmp_private_dir "$parent/fm-tmp-lib-nope" "task temp root" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a task temp root under an unusable parent was accepted"
  assert_contains "$out" "could not create the task temp root" \
    "the refusal for a path that cannot be created did not name that case"
  assert_not_contains "$out" "already exists" \
    "the refusal for a path that cannot be created claimed the path already exists"
  # The refusal names the causes a mkdir can have instead of one of them: a
  # full filesystem fails the same way as a parent that refuses the creation.
  assert_not_contains "$out" "its parent directory does not allow creating it" \
    "the refusal attributed the failure to the parent directory alone"
  assert_contains "$out" "free space" \
    "the refusal did not name the other cause a mkdir can have"
  pass "a task temp root that cannot be created is refused as such"
}

# Build a fixture home whose bin/ is the real tree, so every library teardown
# sources is present, and stub the three helpers that would reach a live host.
make_fixture_home() {  # <id>
  local id=$1 fake="$TMP_ROOT/$1-home" f base s
  mkdir -p "$fake/bin/backends" "$fake/state" "$fake/data" "$fake/config"
  for f in "$ROOT"/bin/*; do
    base=$(basename "$f")
    if [ -d "$f" ]; then
      mkdir -p "$fake/bin/$base"
      for s in "$f"/*; do
        ln -s "$s" "$fake/bin/$base/$(basename "$s")"
      done
    else
      ln -s "$f" "$fake/bin/$base"
    fi
  done
  rm -f "$fake/bin/fm-guard.sh" "$fake/bin/fm-fleet-sync.sh" "$fake/bin/fm-tasks-axi-lib.sh"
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
  # fm-backend.sh is real, while its tmux adapter is stubbed so this test
  # cannot depend on or mutate a host tmux server.
  rm -f "$fake/bin/backends/tmux.sh"
  cat > "$fake/bin/backends/tmux.sh" <<'SH'
fm_backend_tmux_kill() { return 0; }
SH
  printf '%s' "$fake"
}

test_teardown_removes_the_task_temp_root_and_the_staged_launch_directory() {
  # The task's temporary paths live under a base that is not /tmp, the shape a
  # host without a usable /tmp produces. Teardown must remove both the temp
  # root spawn recorded and the staged launch directory beside it.
  local id=tmp-lib-teardown
  local fake root launch token
  fake=$(make_fixture_home "$id")
  root="$HOST_TMP/fm-$id"
  token=$(printf '%s' "$(cd "$fake" && pwd -P)" | shasum -a 256 | awk '{print $1}')
  launch="$HOST_TMP/fm-$id+$token"
  mkdir -p "$root/gotmp" "$launch" || fail "cannot create the fixture temp paths"
  printf 'leftover\n' > "$root/gotmp/build-artifact"
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-worktree-$id
project=$TMP_ROOT/nonexistent-project-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
tasktmp=$root
META
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero with a recorded task temp root"
  assert_absent "$root" "teardown did not remove the recorded task temp root"
  assert_absent "$launch" "teardown did not remove the staged launch directory"
  pass "teardown removes the task temp root and the staged launch directory under one base"
}

printf '1..17\n'
test_base_prefers_the_first_usable_candidate
test_base_falls_back_to_the_host_temp_directory_without_a_usable_tmp
test_base_refuses_when_no_candidate_is_usable
test_base_refuses_a_shared_directory_that_cannot_protect_the_staged_names
test_base_refuses_a_private_directory_under_an_ancestor_others_can_rename_in
test_base_accepts_the_termux_directory_layout
test_base_resolves_a_relative_candidate_to_an_absolute_path
test_base_resolves_the_per_user_directory_in_a_scrubbed_environment
test_registry_validation_stages_without_a_usable_tmp
test_registry_validation_does_not_stage_in_a_shared_tmpdir
test_herdr_presentation_lock_resolves_without_a_usable_system_root
test_base_reads_modes_with_the_stock_system_stat
test_base_on_this_host_is_usable
test_task_temp_root_is_created_private
test_task_temp_root_refuses_an_existing_directory_that_is_not_private
test_task_temp_root_refuses_when_it_cannot_be_created
test_teardown_removes_the_task_temp_root_and_the_staged_launch_directory
printf 'FM_TEST_COMPLETE\n'
