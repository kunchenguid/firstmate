#!/usr/bin/env bash
# Behavior tests for bin/fm-meta-lib.sh: the single-pass meta reader must be
# value-identical to the per-field fm_meta_get it replaces (fm-backend.sh) for
# stored keys - last value wins, values keep '=', spaces, quotes, leading
# tildes and $(...) literally,
# missing files/keys read empty without erroring, a reload replaces the
# previous record wholesale, and the backend/target derivations mirror
# fm_backend_of_meta / fm_backend_target_of_meta for every backend shape.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=bin/fm-backend.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/fm-meta-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-meta-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-meta-lib)

# A record exercising every awkward-but-legal meta shape: duplicate keys,
# '=' and spaces inside values, quotes, an injection-shaped value, a line
# without '=', an empty key, and a final line with no trailing newline.
rich_meta() {
  local file=$1
  {
    printf 'kind=ship\n'
    printf 'window=firstmate:fm-task-9\n'
    printf 'backend=tmux\n'
    printf 'title=fix the = sign and spaces\n'
    printf 'note=it'\''s a "quoted" value\n'
    printf 'dup=first\n'
    printf 'dup=second\n'
    # shellcheck disable=SC2016 # the $(...) must stay literal in the fixture
    printf 'boom=$(touch %s/PWNED)\n' "$TMP_ROOT"
    printf 'not-a-pair-line\n'
    printf '=orphan-value\n'
    printf 'bad-key=unreadable\n'
    printf 'emptyval=\n'
    printf 'home=~/worktree\n'
    printf 'tilde=~-\n'
    printf 'colon=a:~root\n'
    printf 'lastfield=tail' # no trailing newline on purpose
  } > "$file"
}

test_fields_match_fm_meta_get() {
  local meta="$TMP_ROOT/rich.meta" key expected
  rich_meta "$meta"
  fm_meta_load "$meta"
  assert_equals 1 "$FM_META_LOADED" "load marks the record loaded"
  for key in kind window backend title note dup boom emptyval home tilde colon lastfield absent_key; do
    fm_meta_field "$key"
    expected=$(fm_meta_get "$meta" "$key")
    assert_equals "$expected" "$FM_META_VALUE" "field $key matches fm_meta_get"
  done
  pass "fm_meta_field matches fm_meta_get on every field of a rich record (last wins, '=' and quotes preserved)"
}

test_injection_value_stays_literal() {
  local meta="$TMP_ROOT/rich.meta"
  rich_meta "$meta"
  fm_meta_load "$meta"
  fm_meta_field boom
  assert_absent "$TMP_ROOT/PWNED" "loading must never execute a value"
  assert_equals "\$(touch $TMP_ROOT/PWNED)" "$FM_META_VALUE" "injection-shaped value reads back literally"
  pass "a \$(...) value is stored and read back literally, never executed"
}

test_unsafe_key_reads_empty() {
  local meta="$TMP_ROOT/rich.meta"
  rich_meta "$meta"
  fm_meta_load "$meta"
  fm_meta_field bad-key
  assert_equals "" "$FM_META_VALUE" "an out-of-alphabet key reads empty by design (not stored; fm_meta_get can read such keys but no writer emits them)"
  fm_meta_field ""
  assert_equals "" "$FM_META_VALUE" "an empty key reads empty"
  pass "keys outside [A-Za-z0-9_] read empty instead of reaching the variable namespace"
}

test_missing_file_loads_empty_without_error() {
  fm_meta_load "$TMP_ROOT/does-not-exist.meta"
  assert_equals 0 "$FM_META_LOADED" "a missing file leaves the loaded flag clear"
  fm_meta_field kind
  assert_equals "" "$FM_META_VALUE" "a missing file yields empty fields"
  fm_meta_loaded_backend
  assert_equals tmux "$FM_META_VALUE" "a missing file still defaults the backend to tmux"
  pass "a missing meta file loads as empty and never errors"
}

test_reload_replaces_previous_record() {
  local a="$TMP_ROOT/a.meta" b="$TMP_ROOT/b.meta"
  printf 'only_a=alpha\nshared=from-a\n' > "$a"
  printf 'shared=from-b\n' > "$b"
  fm_meta_load "$a"
  fm_meta_field only_a
  assert_equals alpha "$FM_META_VALUE" "first record field reads back"
  fm_meta_load "$b"
  fm_meta_field only_a
  assert_equals "" "$FM_META_VALUE" "a reload drops keys the new record does not carry"
  fm_meta_field shared
  assert_equals from-b "$FM_META_VALUE" "a reload serves the new record's values"
  case " $FM_META_KEYS " in
    *" only_a "*) fail "FM_META_KEYS still lists a dropped key after reload" ;;
  esac
  pass "loading a new record replaces the previous one wholesale (keys and values)"
}

test_backend_and_target_mirror_fm_backend() {
  local meta="$TMP_ROOT/shape.meta"
  # Legacy record: no backend= line at all -> tmux + window.
  printf 'window=firstmate:fm-legacy\n' > "$meta"
  fm_meta_load "$meta"
  fm_meta_loaded_backend
  assert_equals "$(fm_backend_of_meta "$meta")" "$FM_META_VALUE" "legacy record backend"
  fm_meta_loaded_target
  assert_equals "$(fm_backend_target_of_meta "$meta")" "$FM_META_VALUE" "legacy record target"

  # Explicit tmux: target is the window.
  printf 'backend=tmux\nwindow=firstmate:fm-tmux\n' > "$meta"
  fm_meta_load "$meta"
  fm_meta_loaded_target
  assert_equals firstmate:fm-tmux "$FM_META_VALUE" "tmux target is the window"

  # orca: terminal id wins, window is the fallback.
  printf 'backend=orca\nwindow=firstmate:fm-orca\nterminal=term-42\n' > "$meta"
  fm_meta_load "$meta"
  fm_meta_loaded_backend
  assert_equals orca "$FM_META_VALUE" "orca backend"
  fm_meta_loaded_target
  assert_equals term-42 "$FM_META_VALUE" "orca target prefers terminal"
  printf 'backend=orca\nwindow=firstmate:fm-orca2\n' > "$meta"
  fm_meta_load "$meta"
  fm_meta_loaded_target
  assert_equals firstmate:fm-orca2 "$FM_META_VALUE" "orca target falls back to window"

  # t3code: t3_thread_id wins, window is the fallback.
  printf 'backend=t3code\nwindow=firstmate:fm-t3\nt3_thread_id=thread-7\n' > "$meta"
  fm_meta_load "$meta"
  fm_meta_loaded_target
  assert_equals thread-7 "$FM_META_VALUE" "t3code target prefers t3_thread_id"

  # Any other backend addresses the window.
  printf 'backend=herdr\nwindow=firstmate:fm-herdr\n' > "$meta"
  fm_meta_load "$meta"
  fm_meta_loaded_target
  assert_equals firstmate:fm-herdr "$FM_META_VALUE" "herdr target is the window"
  pass "fm_meta_loaded_backend/target mirror fm_backend_of_meta/target_of_meta for tmux, orca, t3code, herdr and legacy records"
}

fm_test_run \
  test_fields_match_fm_meta_get \
  test_injection_value_stays_literal \
  test_unsafe_key_reads_empty \
  test_missing_file_loads_empty_without_error \
  test_reload_replaces_previous_record \
  test_backend_and_target_mirror_fm_backend
