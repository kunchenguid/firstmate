#!/usr/bin/env bash
# Regression tests for cleanup endpoint and worktree-slot identity validation.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/t3-fake-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/t3-fake-lib.sh"

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-endpoint-safety)
REAL_TMUX=$(command -v tmux || true)

make_case() {  # <name>
  local dir=$1
  mkdir -p "$TMP_ROOT/$dir/home/state" "$TMP_ROOT/$dir/home/data" \
    "$TMP_ROOT/$dir/home/config" "$TMP_ROOT/$dir/fakebin" \
    "$TMP_ROOT/$dir/worktree" "$TMP_ROOT/$dir/project"
  git init -q "$TMP_ROOT/$dir/project"
  : > "$TMP_ROOT/$dir/worktree/sentinel"
  : > "$TMP_ROOT/$dir/runtime.log"
  cat > "$TMP_ROOT/$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf 'tmux' >> "${FM_RUNTIME_LOG:?}"
printf ' <%s>' "$@" >> "${FM_RUNTIME_LOG:?}"
printf '\n' >> "${FM_RUNTIME_LOG:?}"
exit 0
SH
  cat > "$TMP_ROOT/$dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse' >> "${FM_RUNTIME_LOG:?}"
printf ' <%s>' "$@" >> "${FM_RUNTIME_LOG:?}"
printf '\n' >> "${FM_RUNTIME_LOG:?}"
exit 0
SH
  chmod +x "$TMP_ROOT/$dir/fakebin/tmux" "$TMP_ROOT/$dir/fakebin/treehouse"
  printf '%s\n' "$TMP_ROOT/$dir"
}

mark_case_as_treehouse_pool() {  # <case>
  local dir=$1
  rm -rf "$dir/worktree"
  mkdir -p "$dir/pool/1"
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid \
    commit --allow-empty -qm pool-fixture
  git -C "$dir/project" worktree add -q --detach "$dir/pool/1/project"
  ln -s "pool/1/project" "$dir/worktree"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' \
    "$dir/pool/1/project" > "$dir/pool/treehouse-state.json"
  : > "$dir/worktree/sentinel"
}

claim_pool_slot() {  # <case> <task-id> [home]
  local dir=$1 id=$2 home=${3:-$1/home}
  printf 'task=%s\nhome=%s\n' "$id" "$home" > "$dir/pool/1/.fm-slot-owner"
}

run_case() {  # <case> <id>
  local dir=$1 id=$2
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" "$id" --force
}

assert_refused_without_mutation() {  # <case> <id> <description>
  local dir=$1 id=$2 description=$3 rc
  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "$description: teardown unexpectedly succeeded"
  assert_present "$dir/home/state/$id.meta" "$description: metadata changed before refusal"
  assert_present "$dir/worktree/sentinel" "$description: worktree changed before refusal"
  [ ! -s "$dir/runtime.log" ] || fail "$description: runtime command ran before refusal: $(cat "$dir/runtime.log")"
}

test_invalid_endpoint_records_refuse_before_mutation() {
  local dir id=endpoint-a

  dir=$(make_case missing)
  fm_write_meta "$dir/home/state/$id.meta" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "missing endpoint"

  dir=$(make_case empty)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=" "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "empty endpoint"

  dir=$(make_case malformed)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=ambient-current-window" "worktree=$dir/worktree" \
    "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "malformed endpoint"

  dir=$(make_case mismatched)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-other-task" "endpoint_task_id=other-task" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "task-mismatched endpoint"

  dir=$(make_case empty-binding)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "empty task binding"

  dir=$(make_case duplicate-binding)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "duplicate task binding"

  pass "fm-teardown: missing, empty, malformed, ambiguous, and task-mismatched endpoints refuse before every mutation or runtime call"
}

# A record whose worktree identity is unusable refuses, and that refusal has to
# leave the operator somewhere: a message that only says what is missing sends
# the next reader hunting for a cause instead of restoring the line, and the
# refusal is unconditional, so no flag gets them out of it either.
# The refusal itself does not change: it still names what is wrong first, still
# preserves the record, and still refuses under --force.
test_worktree_identity_refusal_names_the_repair_path() {
  local dir id=repair-hint err printed shape

  dir=$(make_case repair-hint)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" \
    "project=$dir/project" "branch=fm/$id" "kind=ship"
  printf 'worktree=%s\n' "$dir/worktree" > "$dir/home/state/$id.control-relaunch.meta-prior"
  assert_refused_without_mutation "$dir" "$id" "worktree identity without a repair path"

  err=$(cat "$dir/stderr")
  assert_contains "$err" "REFUSED: task $id has a missing, empty, or ambiguous worktree identity; preserving task state." \
    "the refusal must still name what is wrong and that the record is kept"
  assert_contains "$err" "exactly one worktree= line" \
    "the repair must name the end state all three refused shapes share"
  assert_contains "$err" "add it, fill it in, or keep only the right one of several" \
    "the repair must cover a line that is missing, empty, or duplicated, not only a missing one"
  assert_contains "$err" "git -C $dir/project worktree list" \
    "the repair path must name the listing that maps the recorded branch back to its copy"
  assert_contains "$err" "recorded branch fm/$id" \
    "the repair path must name the branch to look for"
  assert_contains "$err" "$dir/home/state/$id.control-relaunch.meta-prior" \
    "the repair path must name the preserved pre-relaunch record when one exists"
  assert_contains "$err" ".fm-slot-owner" \
    "the repair path must say how a reassigned pool slot is proved and why restoring stays safe"

  # Exercise the other two unusable shapes through the public teardown CLI.
  # In each case the refusal must preserve the exact hand-edited record and
  # explain how to reduce it to one correct worktree identity.
  for shape in empty duplicate; do
    dir=$(make_case "repair-hint-$shape")
    if [ "$shape" = empty ]; then
      fm_write_meta "$dir/home/state/$id.meta" \
        "window=isolated:fm-$id" "endpoint_task_id=$id" \
        "worktree=" "project=$dir/project" "branch=fm/$id" "kind=ship"
    else
      fm_write_meta "$dir/home/state/$id.meta" \
        "window=isolated:fm-$id" "endpoint_task_id=$id" \
        "worktree=$dir/worktree" "worktree=$dir/other-worktree" \
        "project=$dir/project" "branch=fm/$id" "kind=ship"
    fi
    cp "$dir/home/state/$id.meta" "$dir/meta.before"
    assert_refused_without_mutation "$dir" "$id" "$shape worktree identity"
    cmp -s "$dir/meta.before" "$dir/home/state/$id.meta" \
      || fail "$shape worktree refusal changed the record"
    err=$(cat "$dir/stderr")
    assert_contains "$err" "REFUSED: task $id has a missing, empty, or ambiguous worktree identity; preserving task state." \
      "$shape worktree refusal must stay unchanged"
    assert_contains "$err" "exactly one worktree= line" \
      "$shape worktree repair must name the required end state"
    assert_contains "$err" "add it, fill it in, or keep only the right one of several" \
      "$shape worktree repair must explain how to fix this shape"
    assert_contains "$err" "git -C $dir/project worktree list" \
      "$shape worktree repair must identify the listing to inspect"
    assert_contains "$err" "recorded branch fm/$id" \
      "$shape worktree repair must identify the recorded branch"
    assert_contains "$err" ".fm-slot-owner" \
      "$shape worktree repair must explain reassigned-slot safety"
  done

  # The listing is only useful if it can be copied and run as printed, which a
  # project path with a space breaks unless the command is quoted. Prove it by
  # running exactly what the refusal printed, against exactly such a path.
  dir=$(make_case repair-hint-spaced)
  mv "$dir/project" "$dir/project dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" \
    "project=$dir/project dir" "branch=fm/$id" "kind=ship"
  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  set -e
  printed=$(sed -n '/^git -C .* worktree list$/p' "$dir/stderr")
  [ "$(printf '%s\n' "$printed" | wc -l | tr -d ' ')" = 1 ] \
    || fail "the refusal did not print exactly one standalone worktree listing: $(cat "$dir/stderr")"
  eval "$printed" > "$dir/listing" 2> "$dir/listing-err" \
    || fail "the printed listing did not run as printed: $printed"$'\n'"$(cat "$dir/listing-err")"
  assert_contains "$(cat "$dir/listing")" "$dir/project dir" \
    "the printed listing must inspect the project the record names"
  pass "fm-teardown: an unusable worktree identity refuses as before and names a repair path that runs as printed"
}

test_control_lock_contention_refuses_before_mutation() {
  local dir id=locked-task lock holder i=0 rc
  dir=$(make_case control-lock)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  lock="$dir/home/state/.control-$id.lock"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "could not stage a held lifecycle lock"
  }
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=other-task" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown unexpectedly succeeded under lifecycle lock contention"
  assert_present "$dir/home/state/$id.meta" "contended teardown removed task metadata"
  assert_present "$dir/worktree/sentinel" "contended teardown changed the worktree"
  assert_present "$lock" "contended teardown removed another action's lock"
  [ ! -s "$dir/runtime.log" ] \
    || fail "contended teardown reached the runtime: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "another lifecycle action is already running" \
    "contended teardown should serialize before reading mutable task metadata"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "fm-teardown: a concurrent lifecycle action refuses before mutation"
}

test_non_pool_teardown_ignores_task_set_lock() {
  local dir id=non-pool-task lock ready holder i=0
  dir=$(make_case non-pool-task-set-lock)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/missing-worktree" "project=$dir/project" "kind=scout"
  lock="$dir/home/state/.task-set.lock"
  ready="$dir/task-set-lock-ready"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    trap 'fm_lock_release "$lock"' EXIT
    : > "$ready"
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$ready" ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "could not stage an in-progress task publication"
  }

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "non-pool teardown was blocked by an unrelated task publication: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "non-pool teardown left task metadata"
  assert_present "$lock" "non-pool teardown removed the publisher's lock"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "fm-teardown: non-pool cleanup ignores unrelated task publication locks"
}

test_metadata_lock_serializes_destructive_cleanup() {
  local dir id=metadata-locked-task lock ready release holder teardown_pid i=0 rc
  dir=$(make_case metadata-lock)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  lock="$dir/home/state/.meta-$id.lock"
  ready="$dir/meta-lock-ready"
  release="$dir/meta-lock-release"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    trap 'fm_lock_release "$lock"' EXIT
    : > "$ready"
    while [ ! -e "$release" ]; do
      sleep 0.01
    done
  ) &
  holder=$!
  while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$ready" ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "could not stage a held metadata lock"
  }

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" &
  teardown_pid=$!
  sleep 0.2
  if ! kill -0 "$teardown_pid" 2>/dev/null; then
    : > "$release"
    wait "$holder" 2>/dev/null || true
    wait "$teardown_pid" 2>/dev/null || true
    fail "teardown did not wait for the shared metadata writer lock"
  fi
  assert_present "$dir/home/state/$id.meta" "metadata-lock contention removed task metadata"
  assert_present "$dir/worktree/sentinel" "metadata-lock contention changed the worktree"
  [ ! -s "$dir/runtime.log" ] \
    || fail "metadata-lock contention reached the runtime: $(cat "$dir/runtime.log")"

  : > "$release"
  wait "$holder" || fail "metadata lock holder failed"
  wait "$teardown_pid"; rc=$?
  expect_code 0 "$rc" "teardown should complete after the metadata writer releases"
  assert_absent "$dir/home/state/$id.meta" \
    "serialized teardown left a task record that a completed writer could resurrect"
  pass "fm-teardown: destructive cleanup serializes with metadata writers"
}

test_supported_backend_endpoint_records_validate() {
  local dir id backend target
  dir=$(make_case valid-backends)
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backend.sh"

  id=tmux-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$dir/worktree" "project=$dir/project"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid tmux endpoint refused"
  [ "$FM_BACKEND_VALIDATED_BACKEND:$FM_BACKEND_VALIDATED_TARGET" = "tmux:firstmate:fm-$id" ] || fail "tmux endpoint validation returned wrong identity"

  id=tmux-spaced-session
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=team work:fm-$id" "worktree=$dir/worktree" "project=$dir/project"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid tmux endpoint with a spaced session name refused"
  [ "$FM_BACKEND_VALIDATED_TARGET" = "team work:fm-$id" ] || fail "tmux validation changed the spaced session identity"

  id=herdr-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=lab:w1:p2" "endpoint_task_id=$id" "worktree=$dir/worktree" "project=$dir/project" \
    "backend=herdr" "herdr_session=lab" "herdr_workspace_id=w1" "herdr_tab_id=w1:t2" "herdr_pane_id=w1:p2"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid Herdr endpoint refused"

  id=zellij-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=lab:7" "endpoint_task_id=$id" "worktree=$dir/worktree" "project=$dir/project" \
    "backend=zellij" "zellij_session=lab" "zellij_tab_id=3" "zellij_pane_id=7"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid Zellij endpoint refused"

  id=orca-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-7" \
    "worktree=$dir/worktree" "project=$dir/project" "backend=orca" "orca_worktree_id=worktree-9::/orca/worktree-9"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid Orca endpoint refused"
  [ "$FM_BACKEND_VALIDATED_TARGET" = term-7 ] || fail "Orca validation did not select its terminal"

  id=cmux-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=workspace-1:surface-2" "endpoint_task_id=$id" "worktree=$dir/worktree" "project=$dir/project" \
    "backend=cmux" "cmux_workspace_id=workspace-1" "cmux_surface_id=surface-2"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid cmux endpoint refused"

  id=paseo-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=terminal-1:wks_1" "endpoint_task_id=$id" "worktree=$dir/worktree" "project=$dir/project" \
    "backend=paseo" "paseo_terminal_id=terminal-1" "paseo_workspace_id=wks_1"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid paseo endpoint refused"

  id=rex-task
  rex_meta() {  # <window> <session-id> <window-id> <block-id> <server>
    fm_write_meta "$dir/home/state/$id.meta" \
      "window=$1" "endpoint_task_id=$id" "worktree=$dir/worktree" "project=$dir/project" \
      "backend=rex" "rex_server=$5" "rex_session_id=$2" "rex_window_id=$3" "rex_block_id=$4"
  }
  rex_meta "01a161f8-ca97-7d13-9f71-de705f5dc343:01a161fb-16e2-7124-835e-e6c8a35bbf9e" \
    session:01a161f8-ca97-7d13-9f71-de705f5dc343 window:01a161fb-16ed-782d-a616-6a21af27ebe8 \
    block:01a161fb-16e2-7124-835e-e6c8a35bbf9e "unix:///tmp/rex%20server.sock"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid rex endpoint refused"
  [ "$FM_BACKEND_VALIDATED_BACKEND:$FM_BACKEND_VALIDATED_TARGET" = \
    "rex:01a161f8-ca97-7d13-9f71-de705f5dc343:01a161fb-16e2-7124-835e-e6c8a35bbf9e" ] \
    || fail "rex endpoint validation returned wrong identity"
  rex_meta "01a161f8-ca97-7d13-9f71-de705f5dc343:01a161fb-16e2-7124-835e-e6c8a35bbf9e" \
    session:01a161f8-ca97-7d13-9f71-de705f5dc343 window:01a161fb-16ed-782d-a616-6a21af27ebe8 \
    block:01a10000-0000-7000-8000-000000000000 "unix:///tmp/rex.sock"
  if fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" 2>/dev/null; then
    fail "a rex window= that names a different block than rex_block_id must refuse"
  fi
  rex_meta "session:01a161f8-ca97-7d13-9f71-de705f5dc343:block:01a161fb-16e2-7124-835e-e6c8a35bbf9e" \
    session:01a161f8-ca97-7d13-9f71-de705f5dc343 window:01a161fb-16ed-782d-a616-6a21af27ebe8 \
    block:01a161fb-16e2-7124-835e-e6c8a35bbf9e "unix:///tmp/rex.sock"
  if fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" 2>/dev/null; then
    fail "a rex window= that keeps the colon-carrying id prefixes must refuse"
  fi
  rex_meta "01a161f8-ca97-7d13-9f71-de705f5dc343:01a161fb-16e2-7124-835e-e6c8a35bbf9e" \
    session:01a161f8-ca97-7d13-9f71-de705f5dc343 window:01a161fb-16ed-782d-a616-6a21af27ebe8 \
    block:01a161fb-16e2-7124-835e-e6c8a35bbf9e ""
  if fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" 2>/dev/null; then
    fail "a rex record with no rex_server must refuse"
  fi

  id=tern-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=9007199254740993:9223372036854775807" "endpoint_task_id=$id" "worktree=$dir/worktree" "project=$dir/project" \
    "backend=tern" "tern_session_id=9007199254740993" "tern_tab_id=9007199254740995" "tern_block_id=9223372036854775807"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid tern endpoint refused"
  [ "$FM_BACKEND_VALIDATED_TARGET" = "9007199254740993:9223372036854775807" ] || fail "tern endpoint validation changed the 64-bit ids"

  for backend in tmux herdr zellij orca cmux paseo rex tern; do
    set +e
    fm_backend_kill "$backend" "" >/dev/null 2>&1
    target=$?
    set -e
    [ "$target" -ne 0 ] || fail "$backend generic kill accepted an empty target"
  done
  pass "cleanup identity: valid tmux, Herdr, Zellij, Orca, cmux, Paseo, Rex, and tern records validate, inconsistent Rex records refuse, and every empty backend target refuses"
}

test_orca_composite_worktree_id_validates() {
  local dir id real
  dir=$(make_case orca-composite-worktree-id)
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backend.sh"

  real="411226f7-dc91-4d37-975d-32d412bf97a2::/Users/fleet/orca/workspaces/proj/fm-task"
  fm_backend_orca_worktree_id_valid "$real" \
    || fail "the composite worktree id Orca really returns was rejected"
  if fm_backend_orca_worktree_id_valid "$(printf 'wt-a::/orca/wt\na')"; then
    fail "a worktree id carrying a newline was accepted"
  fi
  if fm_backend_orca_worktree_id_valid "wt-atom"; then
    fail "a worktree id with no :: separator was accepted"
  fi

  id=orca-composite-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-11" \
    "worktree=$dir/worktree" "project=$dir/project" "backend=orca" \
    "orca_worktree_id=411226f7-dc91-4d37-975d-32d412bf97a2::$dir/worktree"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" \
    || fail "an Orca record carrying its real composite worktree id was refused"
  [ "$FM_BACKEND_VALIDATED_TARGET" = term-11 ] \
    || fail "Orca validation did not select its terminal"
  pass "cleanup identity: an Orca record's real composite worktree id validates while a separatorless or newline-carrying id refuses"
}

test_tmux_empty_target_refuses_without_invocation() {
  local dir rc
  dir=$(make_case direct-empty)
  set +e
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    bash -c '. "$1/bin/fm-backend.sh"; fm_backend_source tmux; fm_backend_tmux_kill ""' _ "$ROOT" \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct empty tmux target unexpectedly succeeded"
  [ ! -s "$dir/runtime.log" ] || fail "direct empty tmux target invoked tmux"
  pass "tmux backend: direct empty target returns nonzero without invoking tmux"
}

test_recorded_process_identity_cleanup_is_exact() {
  local dir target_pid control_pid target_record control_record live_command
  dir=$(make_case recorded-process)
  sleep 30 &
  control_pid=$!
  sleep 30 &
  target_pid=$!
  printf '%s\n' "$control_pid" > "$dir/control.pid"
  printf '%s\n' "$target_pid" > "$dir/target.pid"
  target_record=$(cat "$dir/target.pid")
  control_record=$(cat "$dir/control.pid")
  [ "$target_record" = "$target_pid" ] && [ "$control_record" = "$control_pid" ] \
    || fail "recorded process identity changed before cleanup"
  live_command=$(ps -p "$target_record" -o comm= 2>/dev/null | tr -d '[:space:]')
  case "$live_command" in sleep) ;; *) fail "recorded target pid no longer belongs to the expected child" ;; esac
  kill -TERM "$target_record"
  wait "$target_record" 2>/dev/null || true
  kill -0 "$target_record" 2>/dev/null && fail "exact target pid survived cleanup"
  kill -0 "$control_record" 2>/dev/null || fail "independent control process was disturbed"
  kill -TERM "$control_record"
  wait "$control_record" 2>/dev/null || true
  pass "process cleanup: creation-time PID identity removes only the exact child and preserves the control child"
}

isolated_tmux_window_exists() {  # <dir> <socket> <session> <window>
  ( cd "$1" && "$REAL_TMUX" -S "$2" list-windows -t "$3" -F '#{window_name}' 2>/dev/null ) \
    | grep -Fqx "$4"
}

test_isolated_tmux_invalid_and_valid_cleanup() {
  local dir socket socket_id session='endpoint safety' target_id=target control=control target=fm-target
  local prefix_target=fm-prefix prefix_survivor=fm-prefix2 rc
  [ -n "$REAL_TMUX" ] || { echo "skip - tmux not installed"; return 0; }
  dir=$(make_case isolated-real)
  socket=dedicated.sock
  socket_id="$dir/$socket"
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-session -d -s "$session" -n "$control" )
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-window -d -t "$session:" -n "$target" )
  printf '%s\n' "$socket_id" > "$dir/socket.identity"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
set -eu
[ -z "\${TMUX:-}" ] && [ -z "\${TMUX_PANE:-}" ] || exit 91
[ "\${FM_TEST_TMUX_SOCKET:-}" = '$socket_id' ] || exit 92
[ "\$(cat '$dir/socket.identity')" = '$socket_id' ] || exit 93
printf 'tmux' >> "\${FM_RUNTIME_LOG:?}"
printf ' <%s>' "\$@" >> "\${FM_RUNTIME_LOG:?}"
printf '\n' >> "\${FM_RUNTIME_LOG:?}"
cd '$dir'
exec '$REAL_TMUX' -S '$socket' "\$@"
SH
  chmod +x "$dir/fakebin/tmux"

  fm_write_meta "$dir/home/state/invalid.meta" \
    "window=" "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  set +e
  env -u TMUX -u TMUX_PANE FM_TEST_TMUX_SOCKET="$socket_id" \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" invalid --force \
    > "$dir/invalid.out" 2> "$dir/invalid.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "isolated invalid endpoint unexpectedly succeeded"
  [ ! -s "$dir/runtime.log" ] || fail "isolated invalid endpoint reached tmux"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$control" || fail "invalid cleanup removed control window"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" || fail "invalid cleanup removed target window"

  set +e
  # shellcheck disable=SC2016 # $1 expands inside the isolated child shell.
  env -u TMUX -u TMUX_PANE FM_TEST_TMUX_SOCKET="$socket_id" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" bash -c \
    '. "$1/bin/fm-backend.sh"; fm_backend_source tmux; fm_backend_tmux_kill ""' _ "$ROOT" \
    > "$dir/empty.out" 2> "$dir/empty.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "isolated direct empty target unexpectedly succeeded"
  [ ! -s "$dir/runtime.log" ] || fail "isolated direct empty target reached tmux"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$control" || fail "direct empty cleanup removed control window"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" || fail "direct empty cleanup removed target window"

  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-window -d -t "=$session:" -n "$prefix_survivor" )
  # shellcheck disable=SC2016 # $1 and $2 expand inside the isolated child shell.
  env -u TMUX -u TMUX_PANE FM_TEST_TMUX_SOCKET="$socket_id" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" bash -c \
    '. "$1/bin/fm-backend.sh"; fm_backend_source tmux; fm_backend_tmux_kill "$2"' _ "$ROOT" "$session:$prefix_target"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$prefix_survivor" \
    || fail "missing exact target cleanup removed its prefix-matched neighbor"

  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "endpoint_task_id=$target_id" \
    "worktree=$dir/nonexistent-worktree" "project=$dir/nonexistent-project" \
    "kind=scout" "mode=no-mistakes"
  env -u TMUX -u TMUX_PANE FM_TEST_TMUX_SOCKET="$socket_id" \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$target_id" --force \
    > "$dir/valid.out" 2> "$dir/valid.err" \
    || fail "isolated valid endpoint teardown failed: $(cat "$dir/valid.err")"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
    && fail "valid cleanup did not remove the exact target window"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$control" \
    || fail "valid cleanup removed the independent control window"
  grep -Fqx "tmux <kill-window> <-t> <=$session:=$target>" "$dir/runtime.log" \
    || fail "valid cleanup did not invoke exactly the recorded target: $(cat "$dir/runtime.log")"

  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" kill-server 2>/dev/null ) || true
  pass "fm-teardown: exact tmux cleanup preserves invalid and prefix-matched neighbors while removing only the recorded target"
}

test_bare_relative_origin_shares_project_lock_with_clone() {
  local dir second_project primary_lock clone_lock
  dir=$(make_case bare-relative-origin-lock)
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid \
    commit --allow-empty -qm lock-fixture
  mkdir -p "$dir/project/remotes"
  git clone -q --bare "$dir/project" "$dir/project/remotes/origin.git"
  git -C "$dir/project" remote add origin remotes/origin.git
  second_project="$dir/second-project"
  git clone -q "$dir/project/remotes/origin.git" "$second_project"

  primary_lock=$(FM_HOME="$dir/home" bash -c \
    '. "$1"; fm_treehouse_project_lock_path "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$dir/project") \
    || fail "could not resolve the primary project's bare-origin lock"
  clone_lock=$(FM_HOME="$dir/home" bash -c \
    '. "$1"; fm_treehouse_project_lock_path "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$second_project") \
    || fail "could not resolve the clone project's absolute-origin lock"
  [ "$primary_lock" = "$clone_lock" ] \
    || fail "bare and absolute forms of the same local origin resolved different project locks"

  pass "Treehouse locking resolves a bare local origin against its source project, matching the provisioned clone"
}

test_reused_pool_slot_refuses_before_touching_the_other_task() {
  local dir id=stale-task other=live-task worker rc

  dir=$(make_case slot-reuse)
  mark_case_as_treehouse_pool "$dir"
  # The reuse collision: the pool slot recorded for a finished task has already
  # been handed to another task, whose worker is live in it right now.
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  # Staged in this shell, not a command substitution: a background child of a
  # $(...) subshell does not outlive it, and the point of this worker is to be
  # alive in the slot while teardown runs.
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e

  [ "$rc" -ne 0 ] || fail "teardown returned a pool slot a second task record still holds"
  kill -0 "$worker" 2>/dev/null || fail "teardown killed the worker holding the reused pool slot"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot a second task record still holds"
  assert_present "$dir/home/state/$other.meta" "teardown removed the live task's record"
  assert_present "$dir/home/state/$id.meta" "teardown removed the stale task's record before refusing"
  [ ! -s "$dir/runtime.log" ] \
    || fail "teardown reached the runtime on a contested pool slot: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "$other" \
    "refusal should name the other task holding the slot"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  # The same collision recorded on a secondmate home field rather than a task
  # worktree is the same slot, and refuses the same way.
  dir=$(make_case slot-reuse-home)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "home=$dir/worktree" \
    "project=$dir/project" "kind=secondmate"
  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown returned a pool slot a secondmate home record still holds"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot a secondmate home record still holds"
  assert_present "$dir/home/state/$other.meta" "teardown removed the secondmate record"
  [ ! -s "$dir/runtime.log" ] \
    || fail "teardown reached the runtime on a slot held by a secondmate home: $(cat "$dir/runtime.log")"

  # A second task record that is a hardlink of this one is still a second
  # claim on the slot, not this record reached through another spelling.
  dir=$(make_case slot-reuse-hardlink)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  ln "$dir/home/state/$id.meta" "$dir/home/state/$other.meta"
  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown returned a pool slot a hardlinked second task record still holds"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot a hardlinked second task record still holds"
  assert_contains "$(cat "$dir/stderr")" "$other" \
    "hardlink refusal should name the other task record"

  pass "fm-teardown: a pool slot named by a second task record is never returned, killed, or reset"
}

test_cross_home_pool_slot_collision_refuses() {
  local dir id=stale-task other=secondmate-task second_home second_project rc
  dir=$(make_case slot-reuse-cross-home)
  mark_case_as_treehouse_pool "$dir"
  printf 'fixture\n' > "$dir/project/tracked"
  git -C "$dir/project" add tracked
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
  second_home="$dir/secondmate-home"
  second_project="$second_home/projects/project"
  mkdir -p "$second_home/projects" "$second_home/state" "$second_home/data"
  git clone -q "$dir/project" "$second_project"
  printf '%s\n' "- mate - fixture (home: $second_home; scope: test; projects: project; added 2026-01-01)" \
    > "$dir/home/data/secondmates.md"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$second_home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$second_project" "kind=scout"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown returned a pool slot held by another firstmate home"
  assert_present "$dir/home/state/$id.meta" "cross-home collision removed stale metadata"
  assert_present "$second_home/state/$other.meta" "cross-home collision removed live metadata"
  assert_present "$dir/worktree/sentinel" "cross-home collision reset the shared slot"
  [ ! -s "$dir/runtime.log" ] \
    || fail "cross-home collision reached the runtime: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "$other" \
    "cross-home refusal should name the task holding the slot"
  pass "fm-teardown: a pool slot held by another firstmate home is never returned"
}

test_sole_slot_record_still_tears_down() {
  local dir id=sole-task worker

  dir=$(make_case slot-sole)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  # A neighbouring task on its OWN slot must not look like a collision.
  mkdir -p "$dir/other-worktree"
  fm_write_meta "$dir/home/state/neighbour.meta" \
    "window=firstmate:fm-neighbour" "endpoint_task_id=neighbour" \
    "worktree=$dir/other-worktree" "project=$dir/project" "kind=scout"
  ( cd "$dir/other-worktree" && exec sleep 30 ) &
  worker=$!

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "teardown of a task that solely holds its slot failed: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "uncontested teardown left the task record"
  assert_present "$dir/home/state/neighbour.meta" "uncontested teardown removed the neighbour's record"
  kill -0 "$worker" 2>/dev/null || fail "uncontested teardown killed a worker in a different slot"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "uncontested teardown did not return its own pool slot: $(cat "$dir/runtime.log")"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true
  pass "fm-teardown: a task that solely holds its slot still returns it"
}

test_recorded_endpoint_that_changed_directory_still_tears_down() {
  local dir id=moved-task

  dir=$(make_case slot-endpoint-moved)
  mark_case_as_treehouse_pool "$dir"
  mkdir -p "$dir/other-directory"
  # The exact recorded worker may legitimately cd outside its worktree. Its
  # endpoint identity still owns the lifecycle; cwd alone must not brick it.
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = display-message ]; then
  printf '%s\n' '$dir/other-directory'
  exit 0
fi
printf 'tmux' >> "\${FM_RUNTIME_LOG:?}"
printf ' <%s>' "\$@" >> "\${FM_RUNTIME_LOG:?}"
printf '\n' >> "\${FM_RUNTIME_LOG:?}"
exit 0
SH
  chmod +x "$dir/fakebin/tmux"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "teardown refused its recorded endpoint after it changed directory: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "moved-endpoint teardown left the task record"
  grep -Fq "tmux <kill-window> <-t> <=firstmate:=fm-$id>" "$dir/runtime.log" \
    || fail "moved-endpoint teardown did not stop the exact recorded worker: $(cat "$dir/runtime.log")"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "moved-endpoint teardown did not return its uncontested pool slot: $(cat "$dir/runtime.log")"

  pass "fm-teardown: an exact recorded endpoint still tears down after changing cwd outside its worktree"
}

# --- Treehouse project-lock anchoring across home layouts --------------------
#
# The lock is anchored at the local root home, so every home on this machine
# that can reach the same pool must derive the identical file. A remote parent
# binding terminates that walk at the home holding it: its parent is on another
# machine and can neither hold nor observe a lock taken here.

write_local_parent_record() {  # <home> <parent-home>
  cat > "$1/.fm-secondmate-parent" <<REC
schema=fm-secondmate-parent.v1
route=local
parent_home=$2
REC
}

write_remote_parent_record() {  # <home>
  cat > "$1/.fm-secondmate-parent" <<'REC'
schema=fm-secondmate-parent.v1
route=remote
parent_host=machine-a
REC
}

make_home() {  # <path>
  mkdir -p "$1/state" "$1/data" "$1/config" "$1/projects"
}

resolve_project_lock() {  # <home> <project>
  FM_HOME="$1" bash -c '. "$1"; fm_treehouse_project_lock_path "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$2"
}

test_project_lock_anchors_at_the_local_root_across_home_layouts() {
  local dir main_home main_project local_mate remote_mate remote_child
  local main_lock mate_lock remote_lock child_lock orphan_lock rc
  dir=$(make_case project-lock-anchoring)
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid \
    commit --allow-empty -qm anchor-fixture

  # Main-home layout: a root home and a local secondmate beneath it.
  main_home="$dir/home"
  main_project="$main_home/projects/project"
  make_home "$main_home"
  git clone -q "$dir/project" "$main_project"
  local_mate="$dir/local-mate"
  make_home "$local_mate"
  write_local_parent_record "$local_mate" "$main_home"
  git clone -q "$dir/project" "$local_mate/projects/project"

  # Remote layout: a home seeded from another machine, plus its own local child.
  remote_mate="$dir/remote-mate"
  make_home "$remote_mate"
  write_remote_parent_record "$remote_mate"
  git clone -q "$dir/project" "$remote_mate/projects/project"
  remote_child="$dir/remote-mate-child"
  make_home "$remote_child"
  write_local_parent_record "$remote_child" "$remote_mate"
  git clone -q "$dir/project" "$remote_child/projects/project"

  main_lock=$(resolve_project_lock "$main_home" "$main_project") \
    || fail "the root home could not resolve its project lock"
  mate_lock=$(resolve_project_lock "$local_mate" "$local_mate/projects/project") \
    || fail "a local secondmate home could not resolve its project lock"
  remote_lock=$(resolve_project_lock "$remote_mate" "$remote_mate/projects/project") \
    || fail "a remote-seeded secondmate home could not resolve its project lock"
  child_lock=$(resolve_project_lock "$remote_child" "$remote_child/projects/project") \
    || fail "a local child of a remote-seeded home could not resolve its project lock"

  [ "$main_lock" = "$mate_lock" ] \
    || fail "the root home and its local secondmate derived different project locks"
  [ "$remote_lock" = "$child_lock" ] \
    || fail "a remote-seeded home and its local child derived different project locks"
  case "$remote_lock" in
    "$remote_mate/state/"*) ;;
    *) fail "a remote-seeded home anchored its project lock outside its own state: $remote_lock" ;;
  esac

  # An origin-less local-only project still resolves, keyed on its worktree top.
  git init -q "$remote_mate/projects/local-only"
  orphan_lock=$(resolve_project_lock "$remote_mate" "$remote_mate/projects/local-only") \
    || fail "an origin-less local-only project could not resolve its lock in a remote-seeded home"
  [ "$orphan_lock" != "$remote_lock" ] \
    || fail "an origin-less project shared the lock identity of an unrelated origin"

  # Everything other than a remote route still fails closed.
  printf 'schema=fm-secondmate-parent.v1\nroute=sideways\n' \
    > "$remote_child/.fm-secondmate-parent"
  set +e
  resolve_project_lock "$remote_child" "$remote_child/projects/project" >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "an unsupported parent route resolved a project lock instead of refusing"

  pass "Treehouse project locking anchors at the local root for main-home, local-secondmate, and remote-seeded layouts"
}

test_remote_seeded_home_returns_its_uncontested_slot() {
  local dir id=remote-task rc
  dir=$(make_case remote-home-teardown)
  mark_case_as_treehouse_pool "$dir"
  write_remote_parent_record "$dir/home"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "teardown in a remote-seeded home refused its own uncontested slot: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "remote-seeded teardown left the task record"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "remote-seeded teardown did not return its own pool slot: $(cat "$dir/runtime.log")"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# remote-seeded Treehouse teardown command\n'
    printf '$ FM_HOME=%s bin/fm-teardown.sh %s --force\n' "$dir/home" "$id"
    printf 'stdout:\n'; cat "$dir/stdout"
    printf 'stderr:\n'; cat "$dir/stderr"
    printf 'exit=%s\nruntime calls:\n' "$rc"; cat "$dir/runtime.log"
    printf 'task metadata=%s\nslot sentinel=%s\n' \
      "$([ -e "$dir/home/state/$id.meta" ] && printf present || printf removed)" \
      "$([ -e "$dir/worktree/sentinel" ] && printf present || printf removed)"
  fi

  pass "fm-teardown: a remote-seeded secondmate home returns its own uncontested pool slot"
}

test_remote_seeded_home_still_refuses_a_slot_its_child_holds() {
  local dir id=remote-stale other=child-task child_home child_project rc
  dir=$(make_case remote-home-collision)
  mark_case_as_treehouse_pool "$dir"
  write_remote_parent_record "$dir/home"
  printf 'fixture\n' > "$dir/project/tracked"
  git -C "$dir/project" add tracked
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
  child_home="$dir/child-home"
  child_project="$child_home/projects/project"
  make_home "$child_home"
  write_local_parent_record "$child_home" "$dir/home"
  git clone -q "$dir/project" "$child_project"
  printf '%s\n' "- mate - fixture (home: $child_home; scope: test; projects: project; added 2026-01-01)" \
    > "$dir/home/data/secondmates.md"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$child_home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$child_project" "kind=scout"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || fail "a remote-seeded home returned a pool slot its own local child still holds"
  assert_present "$dir/home/state/$id.meta" "remote-layout collision removed stale metadata"
  assert_present "$child_home/state/$other.meta" "remote-layout collision removed live metadata"
  assert_present "$dir/worktree/sentinel" "remote-layout collision reset the shared slot"
  assert_contains "$(cat "$dir/stderr")" "$other" \
    "remote-layout refusal should name the task holding the slot"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# remote-seeded cross-home collision command\n'
    printf '$ FM_HOME=%s bin/fm-teardown.sh %s --force\n' "$dir/home" "$id"
    printf 'stderr:\n'; cat "$dir/stderr"
    printf 'exit=%s\nruntime calls=%s\n' "$rc" \
      "$([ -s "$dir/runtime.log" ] && cat "$dir/runtime.log" || printf none)"
    printf 'remote metadata=%s\nchild metadata=%s\nslot sentinel=%s\n' \
      "$([ -e "$dir/home/state/$id.meta" ] && printf preserved || printf removed)" \
      "$([ -e "$child_home/state/$other.meta" ] && printf preserved || printf removed)" \
      "$([ -e "$dir/worktree/sentinel" ] && printf preserved || printf removed)"
  fi

  pass "fm-teardown: slot ownership across a remote-seeded home and its local child still refuses"
}

test_remote_layout_homes_serialize_on_one_project_lock() {
  local dir id=remote-serialize child_home child_project lock holder rc waited=0
  dir=$(make_case remote-lock-exclusion)
  mark_case_as_treehouse_pool "$dir"
  write_remote_parent_record "$dir/home"
  printf 'fixture\n' > "$dir/project/tracked"
  git -C "$dir/project" add tracked
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
  child_home="$dir/child-home"
  child_project="$child_home/projects/project"
  make_home "$child_home"
  write_local_parent_record "$child_home" "$dir/home"
  git clone -q "$dir/project" "$child_project"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  # The local child takes the lock its own home derives and stays alive holding
  # it, standing in for a slot allocation running in that home right now.
  lock=$(resolve_project_lock "$child_home" "$child_project") \
    || fail "the local child could not resolve the shared project lock"
  FM_HOME="$child_home" bash -c \
    '. "$1"; fm_lock_try_acquire "$2" || exit 1; : > "$3"; exec sleep 30' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$lock" "$dir/lock-held" &
  holder=$!
  while [ ! -e "$dir/lock-held" ] && [ "$waited" -lt 100 ]; do
    kill -0 "$holder" 2>/dev/null || break
    sleep 0.1
    waited=$((waited + 1))
  done
  [ -e "$dir/lock-held" ] || fail "the local child never took the shared project lock"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  [ "$rc" -ne 0 ] \
    || fail "a remote-seeded home returned a pool slot while its local child held the shared lock"
  assert_present "$dir/home/state/$id.meta" "contended remote-layout teardown removed the task record"
  assert_present "$dir/worktree/sentinel" "contended remote-layout teardown reset the slot"
  [ ! -s "$dir/runtime.log" ] \
    || fail "contended remote-layout teardown reached the runtime: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "another Treehouse slot allocation or return is in progress" \
    "the refusal should name the shared project lock, not some unrelated check"

  pass "Treehouse project locking still serializes two homes across the remote-seeded boundary"
}

# The slot-reuse sequence with only ONE discoverable record: the finished task's
# worker exited, its slot was granted to another task, and that task leaves no
# record this home can enumerate. Nothing in the record scan contradicts the
# stale worktree= line, so the slot's own owner claim is the only evidence that
# it was reassigned. The slot is no longer this task's, so teardown finishes the
# task's own cleanup and leaves the slot - its worker, its copy, its claim -
# exactly as it found it.
assert_reassigned_slot_left_alone() {  # <case> <id> <other> <description>
  local dir=$1 id=$2 other=$3 description=$4
  assert_absent "$dir/home/state/$id.meta" "$description: the stale task's own record was not removed"
  assert_present "$dir/pool/1/.fm-slot-owner" "$description: another task's slot claim was removed"
  assert_contains "$(cat "$dir/pool/1/.fm-slot-owner")" "task=$other" \
    "$description: another task's slot claim was rewritten"
  assert_present "$dir/pool/1/project/.git" "$description: the reassigned slot's checkout was removed"
  ! grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "$description: the reassigned slot was returned to the pool: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "$other" \
    "$description: the warning should name the task the slot was reassigned to"
  assert_contains "$(cat "$dir/stderr")" "reassigned" \
    "$description: the warning should name the reassignment as the cause"
}

# The tracked Codex overlay bin/fm-t3code-codex-env.sh installs needs a Python
# with tomllib (3.11+); without one the T3 overlay case is reported skipped.
tomllib_python_available() {
  local candidate
  for candidate in python3 python3.14 python3.13 python3.12 python3.11; do
    command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import tomllib' >/dev/null 2>&1 && return 0
  done
  return 1
}

test_reassigned_pool_slot_finishes_own_cleanup_without_touching_the_slot() {
  local dir id=stale-task other=reassigned-task worker rc

  # Dirty slot, --force, and a live worker inside it: --force authorizes
  # discarding this task's unlanded work, which is already gone with the slot,
  # never the other task's live work.
  dir=$(make_case slot-reassigned)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$other" "$dir/other-home"
  # Staged in this shell, not a command substitution: a background child of a
  # $(...) subshell does not outlive it, and the point of this worker is to be
  # alive in the slot while teardown runs.
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e

  [ "$rc" -eq 0 ] || fail "teardown of a task whose slot was reassigned failed: $(cat "$dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail "teardown killed the worker holding the reassigned pool slot"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot another task had claimed"
  assert_reassigned_slot_left_alone "$dir" "$id" "$other" "dirty reassigned slot with --force"
  assert_contains "$(cat "$dir/stderr")" "$dir/other-home" \
    "the warning should name the claimant's home"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  # The same reassignment on a CLEAN slot: a landed ship task torn down without
  # --force, which is the shape of the real incident. A clean, fully landed copy
  # passes every unlanded-work check, so only the ownership determination can
  # keep this slot out of the pool; a guard keyed off dirtiness would return it
  # and destroy the live task's copy.
  dir=$(make_case slot-reassigned-clean)
  mark_case_as_treehouse_pool "$dir"
  rm -f "$dir/worktree/sentinel"
  [ -z "$(git -C "$dir/worktree" status --porcelain)" ] \
    || fail "clean-slot fixture is not clean: $(git -C "$dir/worktree" status --porcelain)"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=ship"
  claim_pool_slot "$dir" "$other" "$dir/other-home"
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "teardown of a clean ship task whose slot was reassigned failed: $(cat "$dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail "teardown killed the worker holding the clean reassigned pool slot"
  assert_reassigned_slot_left_alone "$dir" "$id" "$other" "clean reassigned slot without --force"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  # A claim that exists but cannot be read as a claim proves nothing either way,
  # so it refuses rather than guessing the slot is still this task's.
  dir=$(make_case slot-claim-unreadable)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  printf 'not-a-claim\n' > "$dir/pool/1/.fm-slot-owner"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown returned a pool slot whose claim could not be read"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot whose claim could not be read"
  assert_present "$dir/pool/1/.fm-slot-owner" "teardown removed an unreadable slot claim"
  assert_present "$dir/home/state/$id.meta" "teardown removed the task record on an unreadable claim"
  [ ! -s "$dir/runtime.log" ] \
    || fail "teardown reached the runtime on an unreadable slot claim: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "$dir/pool/1/.fm-slot-owner" \
    "unreadable-claim refusal should name the claim file to inspect"

  pass "fm-teardown: a pool slot claimed by another task is left alone while the task's own cleanup finishes"
}

# A T3 task whose pool slot was reassigned still archives its own thread, but
# T3's slot cleanup undoes a tracked Codex overlay, so only the slot's
# ownership keeps it off the claimant's overlay.
test_reassigned_pool_slot_keeps_claimant_codex_overlay_on_t3() {
  local dir id=stale-t3-task other=reassigned-task rc=0 mutations
  local thread=mcp:8c9d0e1f-2a3b-4c5d-8e6f-7a8b9c0d1e2f
  command -v node >/dev/null 2>&1 || { printf 'note: %s skipped: node absent\n' "${FUNCNAME[0]}"; return 0; }
  tomllib_python_available || { printf 'note: %s skipped: no Python 3.11+ (tomllib) interpreter on PATH\n' "${FUNCNAME[0]}"; return 0; }

  dir=$(make_case slot-reassigned-t3)
  mark_case_as_treehouse_pool "$dir"
  mkdir -p "$dir/worktree/.codex"
  printf 'model = "gpt-5.6-sol"\n' > "$dir/worktree/.codex/config.toml"
  git -C "$dir/worktree" add .codex/config.toml
  git -C "$dir/worktree" -c user.name=t -c user.email=t@example.invalid commit -qm "project Codex config"
  "$ROOT/bin/fm-t3code-codex-env.sh" install "$dir/worktree" "FM_TASK_ID=$other" || fail "install reassigned task's overlay"
  cp "$dir/worktree/.codex/config.toml" "$dir/other-overlay.toml"
  t3_fake_start "$dir/t3-server"
  t3_fake_case "$dir/t3-case" "{\"threads\":{\"$thread\":{\"threadId\":\"$thread\",\"projectId\":\"proj-1\",\"status\":\"completed\",\"activeRunId\":null,\"archived\":false,\"worktreePath\":\"$dir/worktree\",\"pendingRequestCount\":0,\"items\":[],\"runs\":[]}}}"
  t3_fake_credential "$dir/home/config/t3code-token"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout" \
    backend=t3code "t3_thread_id=$thread" t3_project_id=proj-1 harness=codex
  claim_pool_slot "$dir" "$other" "$dir/other-home"

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" || rc=$?
  mutations=$(t3_fake_mutations)
  t3_fake_stop

  [ "$rc" -eq 0 ] || fail "teardown of a T3 task whose slot was reassigned failed: $(cat "$dir/stderr")"
  [ "$mutations" = "t3_thread_organize" ] || fail "teardown must still archive the stale task's own T3 thread, got '$mutations'"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot another task had claimed"
  cmp -s "$dir/other-overlay.toml" "$dir/worktree/.codex/config.toml" || fail "teardown changed the other task's Codex overlay"
  [ "$(git -C "$dir/worktree" ls-files -v -- .codex/config.toml)" = "S .codex/config.toml" ] || fail "teardown cleared the other task's overlay protection"
  assert_reassigned_slot_left_alone "$dir" "$id" "$other" "T3 task on a reassigned slot with --force"
  pass "fm-teardown backend=t3code: a reassigned pool slot keeps its claimant's Codex overlay while the task's own thread is archived"
}

# The reuse collision where BOTH records survive: the stale task's record still
# names the slot the pool handed on, and the claimant's own record names it too.
# The claim proves the stale record's teardown is records-only, so the record
# scan must not refuse it; once it is gone, the claimant tears down normally.
test_stale_record_on_claimed_slot_retires_then_claimant_tears_down() {
  local dir id=stale-task other=live-task rc

  dir=$(make_case slot-reassigned-both-records)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$other"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "records-only teardown of a stale record on a claimed slot failed: $(cat "$dir/stderr")"
  assert_reassigned_slot_left_alone "$dir" "$id" "$other" "stale record beside the claimant's record"
  assert_present "$dir/worktree/sentinel" "records-only teardown reset the claimant's slot"
  assert_present "$dir/home/state/$other.meta" "records-only teardown removed the claimant's record"

  : > "$dir/runtime.log"
  run_case "$dir" "$other" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "claimant teardown failed after the stale record retired: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$other.meta" "claimant teardown left its record"
  assert_absent "$dir/pool/1/.fm-slot-owner" "claimant teardown left its spent slot claim behind"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "claimant teardown did not return its pool slot: $(cat "$dir/runtime.log")"

  pass "fm-teardown: a stale record on a claimed slot retires, then the claimant tears down"
}

# The two states that must never become a false refusal: the task's own claim,
# and no claim at all (a slot taken before claims existed, or already returned).
test_own_and_absent_slot_claims_still_tear_down() {
  local dir id=owned-task

  dir=$(make_case slot-claim-own)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$id"

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "teardown of a task holding its own slot claim failed: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "own-claim teardown left the task record"
  assert_absent "$dir/pool/1/.fm-slot-owner" "own-claim teardown left its spent slot claim behind"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "own-claim teardown did not return its own pool slot: $(cat "$dir/runtime.log")"

  dir=$(make_case slot-claim-absent)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "teardown of an unclaimed slot failed: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "unclaimed-slot teardown left the task record"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "unclaimed-slot teardown did not return its pool slot: $(cat "$dir/runtime.log")"

  pass "fm-teardown: a task's own slot claim, and an unclaimed slot, both still tear down"
}

# The tmux shim used by the endpoint-close tests below: every subcommand
# reaches the real isolated server, so presence is always read from real tmux.
# When FM_TEST_BLOCK_KILL is set, `kill-window` alone fails without forwarding,
# which is a close that genuinely could not do its job - the recorded window is
# demonstrably still there afterwards. Real tmux cannot be made to accept a
# kill-window and leave the window alive, so blocking the call is the only way
# to reach that state against a real endpoint.
# When FM_TEST_UNREADABLE_LIST is set, `list-windows` fails with a response
# that is NOT one of tmux's definitive missing-session/server answers, which is
# the transient-server and tmux-absent-from-PATH shape: the read never happened,
# so it proves nothing about whether the window survived.
# The socket stays a RELATIVE name reached from <dir>, matching the isolated
# case above: this fixture's absolute path is longer than a unix socket path
# may be on macOS.
write_close_failing_tmux_shim() {  # <dir> <socket-name> <real-tmux>
  local dir=$1 socket=$2 real=$3
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
printf 'tmux' >> "\${FM_RUNTIME_LOG:?}"
printf ' <%s>' "\$@" >> "\${FM_RUNTIME_LOG:?}"
printf '\n' >> "\${FM_RUNTIME_LOG:?}"
if [ -n "\${FM_TEST_BLOCK_KILL:-}" ] && [ "\${1:-}" = kill-window ]; then
  echo "can't find window" >&2
  exit 1
fi
if [ -n "\${FM_TEST_UNREADABLE_LIST:-}" ] && [ "\${1:-}" = list-windows ]; then
  echo "lost server" >&2
  exit 1
fi
cd '$dir'
exec '$real' -S '$socket' "\$@"
SH
  chmod +x "$dir/fakebin/tmux"
}

# write_endpoint_close_meta: a task record whose worktree and project do not
# exist, which keeps the cases below on the endpoint close itself - the pool
# return and its own refusals are covered elsewhere in this file.
write_endpoint_close_meta() {  # <case-dir> <id> <window>
  fm_write_meta "$1/home/state/$2.meta" \
    "window=$3" "endpoint_task_id=$2" \
    "worktree=$1/nonexistent-worktree" "project=$1/nonexistent-project" \
    "kind=ship" "mode=no-mistakes"
}

test_failed_endpoint_close_refuses_before_removing_the_record() {
  local dir socket session='close failure' id=strand-task rc
  [ -n "$REAL_TMUX" ] || { echo "skip - tmux not installed"; return 0; }
  dir=$(make_case close-failure)
  socket=dedicated.sock
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-session -d -s "$session" -n control )
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-window -d -t "=$session:" -n "fm-$id" )
  write_close_failing_tmux_shim "$dir" "$socket" "$REAL_TMUX"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "fm-$id" \
    || fail "fixture did not create the task window"

  write_endpoint_close_meta "$dir" "$id" "$session:fm-$id"

  set +e
  env -u TMUX -u TMUX_PANE FM_TEST_BLOCK_KILL=1 \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$id" \
    > "$dir/failed.out" 2> "$dir/failed.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown reported success after a close that failed: $(cat "$dir/failed.err")"
  assert_no_grep "teardown $id complete" "$dir/failed.out" \
    "teardown announced a completed cleanup after a close that failed"
  assert_grep "kill-window" "$dir/runtime.log" "teardown never attempted the recorded close"
  assert_grep "is still present after its close" "$dir/failed.err" \
    "the backend's own close failure was swallowed instead of reported"
  assert_grep "could not be closed" "$dir/failed.err" \
    "teardown did not refuse on the reported close failure"
  # The refusal exists so the endpoint is not STRANDED: the record is the only
  # thing naming what survived, so it has to outlive the refusal.
  assert_present "$dir/home/state/$id.meta" \
    "teardown deleted the only durable record naming an endpoint it could not close"
  # That retention is this run's, not a durable one - a task carrying a backlog
  # transition has the next session's pending-close replay remove the retained
  # record - so the refusal has to say so instead of sending the operator away
  # trusting it.
  assert_grep "not durable across a session start" "$dir/failed.err" \
    "the refusal promised a retention teardown does not own"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "fm-$id" \
    || fail "the surviving endpoint disappeared, so this case no longer proves the hazard"
  isolated_tmux_window_exists "$dir" "$socket" "$session" control \
    || fail "the refused cleanup removed an independent window"

  # Same task, same records, with the close working again: the retained record
  # is what lets the rerun finish, so the refusal is recoverable, not terminal.
  env -u TMUX -u TMUX_PANE \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$id" \
    > "$dir/rerun.out" 2> "$dir/rerun.err" \
    || fail "the rerun after a recovered close still failed: $(cat "$dir/rerun.err")"
  assert_absent "$dir/home/state/$id.meta" "the recovered rerun left the task record behind"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "fm-$id" \
    && fail "the recovered rerun did not close the recorded endpoint"
  isolated_tmux_window_exists "$dir" "$socket" "$session" control \
    || fail "the recovered rerun removed an independent window"

  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" kill-server 2>/dev/null ) || true
  pass "fm-teardown: a close that genuinely failed refuses and keeps the record naming the surviving endpoint, and the same teardown finishes once the close works"
}

test_forced_teardown_continues_past_a_close_it_could_not_make() {
  local dir socket session='forced close failure' id=forced-task rc
  [ -n "$REAL_TMUX" ] || { echo "skip - tmux not installed"; return 0; }
  dir=$(make_case forced-close-failure)
  socket=dedicated.sock
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-session -d -s "$session" -n control )
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-window -d -t "=$session:" -n "fm-$id" )
  write_close_failing_tmux_shim "$dir" "$socket" "$REAL_TMUX"
  write_endpoint_close_meta "$dir" "$id" "$session:fm-$id"

  # Exactly the same case run twice, so the only difference is the operator's
  # explicit authority. Unforced it still refuses, which is what makes --force
  # an override rather than the absence of a gate.
  set +e
  env -u TMUX -u TMUX_PANE FM_TEST_BLOCK_KILL=1 \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$id" \
    > "$dir/unforced.out" 2> "$dir/unforced.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the unforced run did not refuse a close that failed: $(cat "$dir/unforced.err")"
  assert_present "$dir/home/state/$id.meta" "the unforced refusal removed the task record"
  grep -qF -- "--force" "$dir/unforced.err" \
    || fail "the refusal did not name the override that lets an operator through"

  env -u TMUX -u TMUX_PANE FM_TEST_BLOCK_KILL=1 \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$id" --force \
    > "$dir/forced.out" 2> "$dir/forced.err" \
    || fail "--force did not get past a close that failed: $(cat "$dir/forced.err")"
  assert_grep "teardown $id complete" "$dir/forced.out" "the forced cleanup did not finish"
  assert_absent "$dir/home/state/$id.meta" "the forced cleanup kept the task record"
  # Forced cleanup is the case that leaves nothing on disk naming the endpoint,
  # so the operator who forced it has to be told exactly what may survive.
  assert_grep "tmux" "$dir/forced.err" "the forced run did not name the backend it could not close"
  assert_grep "$session:fm-$id" "$dir/forced.err" \
    "the forced run did not name the endpoint it could not close"
  assert_grep "could not be closed" "$dir/forced.err" \
    "the forced run hid the close failure it continued past"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "fm-$id" \
    || fail "the forced run closed the window after all, so this case no longer proves the override"
  isolated_tmux_window_exists "$dir" "$socket" "$session" control \
    || fail "the forced cleanup removed an independent window"

  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" kill-server 2>/dev/null ) || true
  pass "fm-teardown: --force continues past a close it could not make while still reporting it, and the same case refuses without --force"
}

test_unreadable_close_read_refuses_while_a_definitive_absence_completes() {
  local dir socket='dedicated.sock' session='unreadable read' id=unreadable-task rc
  [ -n "$REAL_TMUX" ] || { echo "skip - tmux not installed"; return 0; }

  # A close that failed, followed by an inventory read that could not run at
  # all. Nothing here shows the window absent, so treating it as closed would
  # strand exactly the endpoint the refusal exists to keep named.
  dir=$(make_case unreadable-close-read)
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-session -d -s "$session" -n control )
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-window -d -t "=$session:" -n "fm-$id" )
  write_close_failing_tmux_shim "$dir" "$socket" "$REAL_TMUX"
  write_endpoint_close_meta "$dir" "$id" "$session:fm-$id"

  set +e
  env -u TMUX -u TMUX_PANE FM_TEST_BLOCK_KILL=1 FM_TEST_UNREADABLE_LIST=1 \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$id" \
    > "$dir/unreadable.out" 2> "$dir/unreadable.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "an unreadable inventory passed for proof the window closed: $(cat "$dir/unreadable.err")"
  assert_grep "could not be read after its close" "$dir/unreadable.err" \
    "the refusal did not come from the close re-read that could not run"
  assert_no_grep "teardown $id complete" "$dir/unreadable.out" \
    "teardown announced a cleanup it never verified"
  assert_present "$dir/home/state/$id.meta" \
    "teardown deleted the only durable record naming an endpoint it never saw close"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "fm-$id" \
    || fail "the unread endpoint disappeared, so this case no longer proves the hazard"
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" kill-server 2>/dev/null ) || true

  # The other direction, twice: tmux answering DEFINITIVELY that the session,
  # or its whole server, is absent is proof the window is gone, so an endpoint
  # that outlived its session is still ordinary silent cleanup.
  dir=$(make_case missing-session-close-read)
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-session -d -s survivor -n control )
  write_close_failing_tmux_shim "$dir" "$socket" "$REAL_TMUX"
  write_endpoint_close_meta "$dir" "$id" "gone session:fm-$id"
  env -u TMUX -u TMUX_PANE FM_TEST_BLOCK_KILL=1 \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$id" \
    > "$dir/missing-session.out" 2> "$dir/missing-session.err" \
    || fail "a definitively absent session refused its own cleanup: $(cat "$dir/missing-session.err")"
  assert_grep "teardown $id complete" "$dir/missing-session.out" \
    "an endpoint whose session is definitively gone did not complete cleanup"
  assert_no_grep "could not be closed" "$dir/missing-session.err" \
    "an endpoint whose session is definitively gone produced a close refusal"
  assert_absent "$dir/home/state/$id.meta" \
    "an endpoint whose session is definitively gone left its task record behind"
  isolated_tmux_window_exists "$dir" "$socket" survivor control \
    || fail "cleaning up an absent session disturbed a live one"
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" kill-server 2>/dev/null ) || true

  dir=$(make_case missing-server-close-read)
  write_close_failing_tmux_shim "$dir" "$socket" "$REAL_TMUX"
  write_endpoint_close_meta "$dir" "$id" "$session:fm-$id"
  env -u TMUX -u TMUX_PANE FM_TEST_BLOCK_KILL=1 \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$id" \
    > "$dir/missing-server.out" 2> "$dir/missing-server.err" \
    || fail "a definitively absent server refused its own cleanup: $(cat "$dir/missing-server.err")"
  assert_grep "teardown $id complete" "$dir/missing-server.out" \
    "an endpoint whose server is definitively gone did not complete cleanup"
  assert_no_grep "could not be closed" "$dir/missing-server.err" \
    "an endpoint whose server is definitively gone produced a close refusal"
  assert_absent "$dir/home/state/$id.meta" \
    "an endpoint whose server is definitively gone left its task record behind"

  pass "fm-teardown: a close re-read that could not run refuses, while a definitively absent session or server still completes silently"
}

test_forced_secondmate_child_close_failure_still_refuses() {
  local dir socket='dedicated.sock' session='child close failure' mate parent=mate-task child=child-task rc
  [ -n "$REAL_TMUX" ] || { echo "skip - tmux not installed"; return 0; }
  dir=$(make_case secondmate-child-close-failure)
  mate="$dir/mate"
  mkdir -p "$mate/state" "$mate/data" "$mate/config"
  printf '%s' "$parent" > "$mate/.fm-secondmate-home"
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-session -d -s "$session" -n control )
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-window -d -t "=$session:" -n "fm-$child" )
  write_close_failing_tmux_shim "$dir" "$socket" "$REAL_TMUX"
  fm_write_meta "$dir/home/state/$parent.meta" \
    "window=$session:fm-$parent" "endpoint_task_id=$parent" \
    "worktree=$mate" "project=$mate" "home=$mate" \
    "kind=secondmate" "mode=secondmate" "harness=echo" "yolo=off" "projects=alpha"
  fm_write_meta "$mate/state/$child.meta" \
    "window=$session:fm-$child" "endpoint_task_id=$child" \
    "worktree=$dir/nonexistent-worktree" "project=$dir/nonexistent-project" \
    "kind=ship" "harness=echo"

  # Forced secondmate cleanup is the ONLY way into the child close path, so
  # --force cannot also be the way past it: honoring force here would delete
  # the refusal rather than override it, and discard a child home whose
  # endpoint is still live.
  set +e
  env -u TMUX -u TMUX_PANE FM_TEST_BLOCK_KILL=1 \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$parent" --force \
    > "$dir/child.out" 2> "$dir/child.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "forced secondmate cleanup continued past a child close that failed: $(cat "$dir/child.err")"
  assert_grep "child $child" "$dir/child.err" \
    "the refusal did not name the child whose endpoint could not be closed"
  assert_grep "could not be closed" "$dir/child.err" \
    "forced secondmate cleanup swallowed the child close failure"
  assert_no_grep "teardown $parent complete" "$dir/child.out" \
    "forced secondmate cleanup reported a cleanup it stopped short of"
  assert_present "$mate/state/$child.meta" \
    "forced secondmate cleanup removed the record naming a child endpoint it could not close"
  assert_present "$dir/home/state/$parent.meta" \
    "forced secondmate cleanup removed the secondmate's own record after refusing"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "fm-$child" \
    || fail "the surviving child endpoint disappeared, so this case no longer proves the hazard"

  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" kill-server 2>/dev/null ) || true
  pass "fm-teardown: forced secondmate cleanup still refuses on a child endpoint close that failed"
}

test_orca_close_failure_refuses_even_under_force() {
  local dir orca_free id=orca-strand rc
  dir=$(make_case orca-close-failure)
  orca_free=$(fm_test_base_path_sans "$PATH" orca)
  ! PATH="$dir/fakebin:$orca_free" command -v orca >/dev/null 2>&1 \
    || fail "the orca-free search path still resolved orca"
  # The Orca arm reports a close its missing CLI never attempted, and the step
  # right after this close removes the Orca worktree through that same CLI, so
  # a forced continue could only die there having removed nothing. --force
  # therefore changes nothing at this site.
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-7" \
    "worktree=$dir/nonexistent-worktree" "project=$dir/nonexistent-project" \
    "backend=orca" "orca_worktree_id=worktree-9::/orca/worktree-9" "kind=ship" "mode=no-mistakes"

  set +e
  env -u TMUX -u TMUX_PANE \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$orca_free" "$TEARDOWN" "$id" --force \
    > "$dir/orca-forced.out" 2> "$dir/orca-forced.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a forced Orca cleanup continued past a close that never happened: $(cat "$dir/orca-forced.err")"
  assert_grep "could not be closed" "$dir/orca-forced.err" \
    "the forced Orca run did not report the close it could not make"
  assert_no_grep "--force authorizes continuing" "$dir/orca-forced.err" \
    "the forced Orca run announced a continue it cannot carry out"
  assert_no_grep "teardown $id complete" "$dir/orca-forced.out" \
    "the forced Orca run reported a completed cleanup"
  assert_present "$dir/home/state/$id.meta" \
    "the forced Orca refusal removed the only durable record naming the terminal"
  # Unforced is not the interesting direction here: an Orca record whose CLI is
  # gone never reaches this close without --force, because the worktree
  # preflight above already refuses. --force is the only way in, and it still
  # stops - unlike the generic site, where
  # test_forced_teardown_continues_past_a_close_it_could_not_make proves the
  # same operator authority does get through.
  set +e
  env -u TMUX -u TMUX_PANE \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$orca_free" "$TEARDOWN" "$id" \
    > "$dir/orca-unforced.out" 2> "$dir/orca-unforced.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "an unforced Orca cleanup completed with no CLI to close its terminal: $(cat "$dir/orca-unforced.err")"
  assert_present "$dir/home/state/$id.meta" \
    "the unforced Orca refusal removed the only durable record naming the terminal"

  pass "fm-teardown: an Orca close its missing CLI never attempted refuses even under --force, keeping the record naming the terminal"
}

test_kept_hc_label_mismatch_preserves_worktree_process() (
  local dir id=kept-task worker hometag rc=0
  command -v lsof >/dev/null 2>&1 || { pass "skip: lsof is required to exercise the worktree reaper"; return 0; }
  dir=$(make_case kept-hc-label-mismatch)
  mark_case_as_treehouse_pool "$dir"
  claim_pool_slot "$dir" "$id"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=lab:t1" "endpoint_task_id=$id" "backend=hc" \
    "hc_session=lab" "hc_terminal=t1" "hc_keep=1" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  hometag=$(FM_HOME="$dir/home" FM_ROOT="$ROOT" bash -c \
    '. "$1"; fm_backend_hometag' _ "$ROOT/bin/fm-backend-hometag-lib.sh")

  # Model a terminal relabeled to another task. The process is real so an
  # early worktree reap cannot hide behind a simulated terminal response.
  cat > "$dir/fakebin/hc" <<'SH'
#!/usr/bin/env bash
case "$1" in
  --version) echo 'hc 0.1.15' ;;
  get) printf '{"state":"live","labels":{"firstmate.task":"fm-other-task","firstmate.home":"%s"}}\n' "$FM_TEST_HC_HOME" ;;
  *) printf 'hc <%s>\n' "$*" >> "${FM_RUNTIME_LOG:?}"; exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/hc"
  ( cd "$dir/worktree" && exec sleep 120 ) &
  worker=$!
  trap 'kill "$worker" 2>/dev/null || true; wait "$worker" 2>/dev/null || true' EXIT
  kill -0 "$worker" 2>/dev/null || fail "kept terminal fixture process did not start"

  FM_HC_BIN="$dir/fakebin/hc" FM_TEST_HC_HOME="$hometag" \
    run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" || rc=$?
  expect_code 1 "$rc" "forced teardown must refuse a kept terminal with a mismatched task label"
  assert_grep "does not carry this task's labels" "$dir/stderr" \
    "forced teardown must reach the hc label guard: $(cat "$dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail "label refusal killed the worktree process: $(cat "$dir/stderr")"
  assert_present "$dir/home/state/$id.meta" "label refusal removed the task record"
  assert_present "$dir/pool/1/.fm-slot-owner" "label refusal removed the slot claim"
  [ ! -s "$dir/runtime.log" ] || fail "label refusal attempted endpoint or slot cleanup: $(cat "$dir/runtime.log")"
  pass "fm-teardown: forced teardown of a mismatched kept hc terminal preserves its process and slot"
)

test_already_gone_endpoint_still_completes_without_a_refusal() {
  local dir socket session='already gone' id=gone-task
  [ -n "$REAL_TMUX" ] || { echo "skip - tmux not installed"; return 0; }
  dir=$(make_case already-gone)
  socket=dedicated.sock
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" new-session -d -s "$session" -n control )
  write_close_failing_tmux_shim "$dir" "$socket" "$REAL_TMUX"
  # The whole point of this case: the recorded window has already exited, so
  # its close cannot succeed and must still be the ordinary silent cleanup.
  isolated_tmux_window_exists "$dir" "$socket" "$session" "fm-$id" \
    && fail "the already-gone fixture unexpectedly has its task window"

  write_endpoint_close_meta "$dir" "$id" "$session:fm-$id"

  env -u TMUX -u TMUX_PANE \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" "$id" \
    > "$dir/gone.out" 2> "$dir/gone.err" \
    || fail "an already-exited endpoint refused cleanup: $(cat "$dir/gone.err")"
  assert_grep "teardown $id complete" "$dir/gone.out" \
    "an already-exited endpoint did not report a completed cleanup"
  assert_no_grep "could not be closed" "$dir/gone.err" \
    "an already-exited endpoint produced a close refusal"
  assert_no_grep "is still present after its close" "$dir/gone.err" \
    "an already-exited endpoint was reported as a surviving endpoint"
  assert_absent "$dir/home/state/$id.meta" \
    "an already-exited endpoint left its task record behind"

  # A server that is already gone entirely is the same ordinary case, and the
  # adapter is driven directly so no other teardown refusal can stand in for it.
  ( cd "$dir" && env -u TMUX -u TMUX_PANE "$REAL_TMUX" -S "$socket" kill-server 2>/dev/null ) || true
  # shellcheck disable=SC2016 # $1 and $2 expand inside the isolated child shell.
  env -u TMUX -u TMUX_PANE FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    bash -c '. "$1/bin/fm-backend.sh"; fm_backend_kill tmux "$2"' _ "$ROOT" "$session:fm-$id" \
    > "$dir/deadserver.out" 2> "$dir/deadserver.err" \
    || fail "closing an endpoint whose whole server is gone reported a failure: $(cat "$dir/deadserver.err")"
  [ ! -s "$dir/deadserver.err" ] \
    || fail "closing an endpoint whose whole server is gone was not silent: $(cat "$dir/deadserver.err")"

  pass "fm-teardown: an already-exited endpoint, and a server that is already gone, still complete cleanup silently"
}

# Standalone repositories model a pool without allocating any real pool slots.
make_gnhf_case() {  # <name>
  local dir id=history-scout
  dir=$(make_case "$1")
  # Keep removable homes outside the code root even with an in-repo TMPDIR.
  mkdir -p "$dir/code"
  ln -s "$ROOT/bin" "$dir/code/bin"
  mkdir -p "$dir/pool/1"
  mv "$dir/worktree" "$dir/pool/1/repo"
  ln -s pool/1/repo "$dir/worktree"
  fm_git_init_commit "$dir/worktree"
  rm -rf "$dir/project"
  ln -s "$dir/worktree" "$dir/project"
  printf '{"worktrees":[{"name":"1","path":"%s","lease_holder":"%s"}]}\n' \
    "$dir/pool/1/repo" "$id" > "$dir/pool/treehouse-state.json"
  claim_pool_slot "$dir" "$id"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" "spawn_gen=synthetic-history" \
    "kind=scout" "mode=no-mistakes" "decisions_reviewed=1" \
    "worktree=$dir/worktree" "project=$dir/project"
  mkdir -p "$dir/home/data/$id"
  printf 'Synthetic report.\n' > "$dir/home/data/$id/report.md"
  printf 'manual\n' > "$dir/home/config/backlog-backend"
  cp "$dir/worktree/README.md" "$dir/source.before"
  cp "$dir/home/state/$id.meta" "$dir/meta.before"
  cp "$dir/pool/treehouse-state.json" "$dir/pool.before"
  cp "$dir/pool/1/.fm-slot-owner" "$dir/owner.before"
  cat > "$dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_RUNTIME_LOG"
if [ "${1:-}" = return ]; then
  for wt in "$@"; do :; done
  git -C "$wt" clean -fdq
fi
SH
  # No real pipeline or process inventory is consulted by these fixtures.
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/fakebin/no-mistakes"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/fakebin/lsof"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/fakebin/ps"
  chmod +x "$dir/fakebin/treehouse" "$dir/fakebin/no-mistakes" "$dir/fakebin/lsof" "$dir/fakebin/ps"
  printf '%s\n' "$dir"
}

run_gnhf_case() {  # <case> [teardown flags]
  local dir=$1; shift
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" FM_TEARDOWN_GUARD_DONE=1 \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    bash "$TEARDOWN" history-scout "$@"
}

test_gnhf_history_refuses_before_mutation() {
  local dir shape history rc before
  for shape in run ignored nested empty symlink dangling file fifo scan-error forced; do
    dir=$(make_gnhf_case "gnhf-$shape")
    history="$dir/worktree/.gnhf"
    case "$shape" in
      nested) history="$dir/worktree/scratch-clone/.gnhf"; git init -q "$dir/worktree/scratch-clone" ;;
      ignored) printf '.gnhf/\n' >> "$dir/worktree/.git/info/exclude" ;;
    esac
    case "$shape" in
      empty) mkdir -p "$history" ;;
      symlink|dangling)
        mkdir -p "$dir/external-history"
        printf 'public synthetic history\n' > "$dir/external-history/marker"
        if [ "$shape" = symlink ]; then
          ln -s "$dir/external-history" "$history"
        else
          ln -s "$dir/missing-history" "$history"
        fi ;;
      file) printf 'public synthetic history\n' > "$history" ;;
      fifo) mkfifo "$history" ;;
      *)
        mkdir -p "$history/runs/synthetic"
        printf 'public synthetic history\n' > "$history/runs/synthetic/marker"
        cp "$history/runs/synthetic/marker" "$dir/history.before" ;;
    esac
    if [ "$shape" = scan-error ]; then
      cat > "$dir/fakebin/find" <<'SH'
#!/usr/bin/env bash
printf 'synthetic directory scan failure\n' >&2
exit 1
SH
      chmod +x "$dir/fakebin/find"
    fi
    before=$(git -C "$dir/worktree" rev-parse HEAD)
    rc=0
    if [ "$shape" = forced ]; then
      run_gnhf_case "$dir" --force > "$dir/stdout" 2> "$dir/stderr" || rc=$?
    else
      run_gnhf_case "$dir" > "$dir/stdout" 2> "$dir/stderr" || rc=$?
    fi
    [ "$rc" -eq 1 ] || fail "GNHF $shape: teardown must refuse, got $rc"
    assert_grep 'REFUSED:' "$dir/stderr" "GNHF $shape: missing refusal"
    assert_grep 'GNHF history' "$dir/stderr" "GNHF $shape: refusal must name protected history"
    [ -e "$history" ] || [ -L "$history" ] || fail "GNHF $shape: history removed"
    [ ! -f "$dir/history.before" ] || cmp -s "$dir/history.before" "$history/runs/synthetic/marker" \
      || fail "GNHF $shape: history bytes changed"
    cmp -s "$dir/meta.before" "$dir/home/state/history-scout.meta" || fail "GNHF $shape: task record changed"
    cmp -s "$dir/pool.before" "$dir/pool/treehouse-state.json" || fail "GNHF $shape: lease changed"
    cmp -s "$dir/owner.before" "$dir/pool/1/.fm-slot-owner" || fail "GNHF $shape: slot claim changed"
    [ "$before" = "$(git -C "$dir/worktree" rev-parse HEAD)" ] || fail "GNHF $shape: source HEAD changed"
    cmp -s "$dir/source.before" "$dir/worktree/README.md" || fail "GNHF $shape: source bytes changed"
    assert_present "$dir/worktree/sentinel" "GNHF $shape: source scratch removed"
    assert_present "$dir/home/data/history-scout/report.md" "GNHF $shape: report removed"
    [ ! -s "$dir/runtime.log" ] || fail "GNHF $shape: backend changed before refusal"
  done
  pass "GNHF history and ambiguous or unreadable histories refuse before source, lease, task or backend changes"
}

test_gnhf_absent_scout_still_returns_clean() {
  local dir rc=0
  dir=$(make_gnhf_case gnhf-absent)
  git init -q "$dir/worktree/scratch-clone"
  printf 'disposable\n' > "$dir/worktree/scratch-clone/scratch"
  run_gnhf_case "$dir" > "$dir/stdout" 2> "$dir/stderr" || rc=$?
  [ "$rc" -eq 0 ] || fail "history-free scout cleanup failed: $(cat "$dir/stderr")"
  assert_absent "$dir/worktree/sentinel" "history-free scout scratch survived"
  assert_absent "$dir/worktree/scratch-clone" "history-free nested scratch survived"
  assert_absent "$dir/home/state/history-scout.meta" "history-free task record survived"
  assert_absent "$dir/pool/1/.fm-slot-owner" "history-free slot claim survived"
  assert_grep 'treehouse return' "$dir/runtime.log" "history-free pool return missing"
  assert_grep 'tmux <kill-window>' "$dir/runtime.log" "history-free backend close missing"
  pass "history-free disposable scout still closes and returns clean"
}

test_gnhf_secondmate_and_child_history_refuse_before_mutation() {
  local dir home shape rc
  for shape in home child; do
    dir=$(make_gnhf_case "gnhf-secondmate-$shape")
    home="$dir/secondmate-home"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
    printf 'history-scout\n' > "$home/.fm-secondmate-home"
    fm_write_meta "$dir/home/state/history-scout.meta" \
      "window=isolated:fm-history-scout" "endpoint_task_id=history-scout" \
      "spawn_gen=synthetic-history" "kind=secondmate" "mode=local-only" \
      "home=$home" "worktree=$home" "project=$dir/project"
    if [ "$shape" = home ]; then
      mkdir -p "$home/.gnhf/runs/synthetic"
      printf 'public synthetic history\n' > "$home/.gnhf/runs/synthetic/marker"
    else
      mkdir -p "$dir/worktree/.gnhf/runs/synthetic"
      printf 'public synthetic history\n' > "$dir/worktree/.gnhf/runs/synthetic/marker"
      claim_pool_slot "$dir" child "$home"
      fm_write_meta "$home/state/child.meta" \
        "window=isolated:fm-child" "endpoint_task_id=child" "kind=scout" \
        "worktree=$dir/worktree" "project=$dir/project" "mode=local-only"
      cp "$home/state/child.meta" "$dir/child.before"
      cp "$dir/pool/1/.fm-slot-owner" "$dir/owner.before"
    fi
    cp "$dir/home/state/history-scout.meta" "$dir/meta.before"
    rc=0
    run_gnhf_case "$dir" --force > "$dir/stdout" 2> "$dir/stderr" || rc=$?
    [ "$rc" -eq 1 ] || fail "GNHF secondmate $shape: expected refusal, got $rc"
    assert_grep 'REFUSED:' "$dir/stderr" "GNHF secondmate $shape: missing refusal"
    assert_grep 'GNHF history' "$dir/stderr" "GNHF secondmate $shape: missing history refusal"
    cmp -s "$dir/meta.before" "$dir/home/state/history-scout.meta" || fail "GNHF secondmate $shape: parent changed"
    cmp -s "$dir/pool.before" "$dir/pool/treehouse-state.json" || fail "GNHF secondmate $shape: lease changed"
    cmp -s "$dir/owner.before" "$dir/pool/1/.fm-slot-owner" || fail "GNHF secondmate $shape: claim changed"
    if [ "$shape" = home ]; then
      assert_present "$home/.gnhf/runs/synthetic/marker" "secondmate history removed"
    else
      assert_present "$dir/worktree/.gnhf/runs/synthetic/marker" "child history removed"
      cmp -s "$dir/child.before" "$home/state/child.meta" || fail "GNHF child record changed"
    fi
    [ ! -s "$dir/runtime.log" ] || fail "GNHF secondmate $shape: backend changed before refusal"
  done
  pass "forced secondmate retirement preserves home and external child GNHF histories before any destructive step"
}

test_gnhf_child_slot_ownership_controls_removal_preflight() {
  local dir home shape rc
  for shape in reassigned unclaimed ambiguous collision; do
    dir=$(make_gnhf_case "gnhf-child-slot-$shape")
    home="$dir/secondmate-home"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
    printf 'history-scout\n' > "$home/.fm-secondmate-home"
    fm_write_meta "$dir/home/state/history-scout.meta" \
      "window=isolated:fm-history-scout" "endpoint_task_id=history-scout" \
      "kind=secondmate" "mode=local-only" "home=$home" \
      "worktree=$home" "project=$dir/project"
    fm_write_meta "$home/state/child.meta" \
      "window=isolated:fm-child" "endpoint_task_id=child" "kind=scout" \
      "worktree=$dir/worktree" "project=$dir/project" "mode=local-only"
    printf 'synthetic child status\n' > "$home/state/child.status"
    cp "$home/state/child.status" "$dir/status.before"
    : > "$dir/home/config/status-archive"
    mkdir -p "$dir/worktree/.gnhf/runs/synthetic"
    printf 'public synthetic history\n' > "$dir/worktree/.gnhf/runs/synthetic/marker"
    cp "$dir/worktree/.gnhf/runs/synthetic/marker" "$dir/history.before"
    claim_pool_slot "$dir" child "$home"
    case "$shape" in
      reassigned|collision)
        fm_write_meta "$dir/home/state/current-owner.meta" \
          "window=isolated:fm-current-owner" "endpoint_task_id=current-owner" \
          "kind=scout" "worktree=$dir/worktree" "project=$dir/project"
        cp "$dir/home/state/current-owner.meta" "$dir/current-owner.before"
        if [ "$shape" = reassigned ]; then
          claim_pool_slot "$dir" current-owner
        else
          rm -rf "$dir/worktree/.gnhf"
        fi ;;
      unclaimed) rm "$dir/pool/1/.fm-slot-owner" ;;
      ambiguous) printf 'home=%s\n' "$home" > "$dir/pool/1/.fm-slot-owner" ;;
    esac
    cp "$dir/home/state/history-scout.meta" "$dir/meta.before"
    cp "$home/state/child.meta" "$dir/child.before"
    [ "$shape" = unclaimed ] || cp "$dir/pool/1/.fm-slot-owner" "$dir/owner.before"
    rc=0
    run_gnhf_case "$dir" --force > "$dir/stdout" 2> "$dir/stderr" || rc=$?
    if [ "$shape" = reassigned ]; then
      [ "$rc" -eq 0 ] || fail "reassigned child retirement failed: $(cat "$dir/stderr")"
      assert_absent "$home" "reassigned child's stale home survived retirement"
      assert_absent "$dir/home/state/history-scout.meta" "reassigned child's parent record survived"
      cmp -s "$dir/status.before" "$dir/home/data/history-scout/children/child/status.log" \
        || fail "reassigned child's status was not retired to its archive"
      assert_no_grep 'fm-current-owner' "$dir/runtime.log" "current owner's backend was touched"
      assert_no_grep 'treehouse' "$dir/runtime.log" "reassigned slot was returned"
    else
      [ "$rc" -eq 1 ] || fail "$shape child slot must refuse, got $rc"
      case "$shape" in
        unclaimed) assert_grep 'GNHF history' "$dir/stderr" "unclaimed history did not refuse" ;;
        ambiguous) assert_grep 'slot-owner claim' "$dir/stderr" "ambiguous ownership did not refuse" ;;
        collision) assert_grep 'also task current-owner' "$dir/stderr" "slot exclusivity did not refuse" ;;
      esac
      cmp -s "$dir/meta.before" "$dir/home/state/history-scout.meta" || fail "$shape parent record changed"
      cmp -s "$dir/child.before" "$home/state/child.meta" || fail "$shape child record changed"
      cmp -s "$dir/status.before" "$home/state/child.status" || fail "$shape child status changed"
      [ ! -s "$dir/runtime.log" ] || fail "$shape backend changed before refusal"
    fi
    if [ "$shape" != collision ]; then
      cmp -s "$dir/history.before" "$dir/worktree/.gnhf/runs/synthetic/marker" || fail "$shape history changed"
    fi
    if [ "$shape" = unclaimed ]; then
      assert_absent "$dir/pool/1/.fm-slot-owner" "unclaimed slot acquired a claim"
    else
      cmp -s "$dir/owner.before" "$dir/pool/1/.fm-slot-owner" || fail "$shape slot claim changed"
    fi
    if [ -f "$dir/current-owner.before" ]; then
      cmp -s "$dir/current-owner.before" "$dir/home/state/current-owner.meta" || fail "$shape current owner record changed"
    fi
    cmp -s "$dir/pool.before" "$dir/pool/treehouse-state.json" || fail "$shape slot lease changed"
    cmp -s "$dir/source.before" "$dir/worktree/README.md" || fail "$shape source bytes changed"
    assert_present "$dir/worktree/sentinel" "$shape slot scratch removed"
  done
  pass "child removal skips only proven reassigned slots and preserves ownership and exclusivity refusals"
}

test_gnhf_shutdown_history_survives_direct_removal() {
  local dir shape late target rc real_node
  real_node=$(command -v node)
  for shape in orca-reap orca-close t3-home tmux-home; do
    for late in yes no; do
      dir=$(make_gnhf_case "gnhf-shutdown-$shape-$late")
      if [ "$shape" = t3-home ]; then
        target="$dir/secondmate-home"
        mkdir -p "$target/state" "$target/data" "$target/config" "$target/projects"
        printf 'history-scout\n' > "$target/.fm-secondmate-home"
        cp "$dir/source.before" "$target/source"
        fm_write_meta "$dir/home/state/history-scout.meta" \
          "window=fm-history-scout" "backend=t3code" "t3_thread_id=synthetic-thread" "endpoint_task_id=history-scout" \
          "kind=secondmate" "mode=local-only" "home=$target" \
          "worktree=$target" "project=$dir/project"
        cat > "$dir/fakebin/node" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  */fm-t3-mcp.mjs)
    printf 't3 %s\n' "$2" >> "$FM_RUNTIME_LOG"
    case "$2" in
      status) printf '{"ok":true}\n' ;;
      state) printf '{"ok":true,"exists":true,"archived":false}\n' ;;
      archive) printf '{"ok":true,"closed":true}\n' ;;
      *) exit 1 ;;
    esac
    exit 0 ;;
esac
exec "$FM_GNHF_REAL_NODE" "$@"
SH
        chmod +x "$dir/fakebin/node"
      elif [ "$shape" = tmux-home ]; then
        target="$dir/secondmate-home"
        mkdir -p "$target/state" "$target/data" "$target/config" "$target/projects"
        printf 'history-scout\n' > "$target/.fm-secondmate-home"
        cp "$dir/source.before" "$target/source"
        fm_write_meta "$dir/home/state/history-scout.meta" \
          "window=isolated:fm-history-scout" "endpoint_task_id=history-scout" \
          "kind=secondmate" "mode=local-only" "home=$target" \
          "worktree=$target" "project=$dir/project"
      else
        target="$dir/pool/1/repo"
        fm_write_meta "$dir/home/state/history-scout.meta" \
          "window=fm-history-scout" "backend=orca" "terminal=synthetic-terminal" "endpoint_task_id=history-scout" \
          "orca_worktree_id=synthetic-worktree::$target" "kind=scout" "mode=local-only" \
          "worktree=$target" "project=$dir/project"
        cat > "$dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
printf 'orca %s\n' "$*" >> "$FM_RUNTIME_LOG"
case "$1 $2" in
  'worktree show') printf '{"ok":true,"result":{"path":"%s"}}\n' "$FM_GNHF_LATE_TARGET" ;;
  'terminal close')
    if [ "$FM_GNHF_LATE" = yes ] && [ "$FM_GNHF_SHUTDOWN" = orca-close ]; then
      mkdir -p "$FM_GNHF_LATE_TARGET/.gnhf/runs/synthetic"
      printf 'public synthetic shutdown history\n' > "$FM_GNHF_LATE_TARGET/.gnhf/runs/synthetic/marker"
    fi ;;
  'worktree rm') rm -rf -- "$FM_GNHF_LATE_TARGET" ;;
  *) exit 1 ;;
esac
SH
        chmod +x "$dir/fakebin/orca"
      fi
      cat > "$dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
printf 'synthetic shutdown scan\n' >> "$FM_RUNTIME_LOG"
if [ "$FM_GNHF_LATE" = yes ] && [ "$FM_GNHF_SHUTDOWN" != orca-close ]; then
  mkdir -p "$FM_GNHF_LATE_TARGET/.gnhf/runs/synthetic"
  printf 'public synthetic shutdown history\n' > "$FM_GNHF_LATE_TARGET/.gnhf/runs/synthetic/marker"
fi
exit 0
SH
      cp "$dir/home/state/history-scout.meta" "$dir/meta.before"
      rc=0
      FM_GNHF_REAL_NODE="$real_node" FM_GNHF_LATE_TARGET="$target" \
      FM_GNHF_LATE="$late" FM_GNHF_SHUTDOWN="$shape" \
        run_gnhf_case "$dir" --force > "$dir/stdout" 2> "$dir/stderr" || rc=$?
      assert_grep 'synthetic shutdown scan' "$dir/runtime.log" "$shape: shutdown barrier not reached: $(cat "$dir/stderr")"
      if [ "$shape" = t3-home ]; then
        assert_grep 't3 archive' "$dir/runtime.log" "$shape: thread was not archived"
      elif [ "$shape" = tmux-home ]; then
        assert_grep 'tmux <kill-window>' "$dir/runtime.log" "$shape: endpoint close not reached"
      else
        assert_grep 'orca terminal close' "$dir/runtime.log" "$shape: endpoint close not reached"
      fi
      if [ "$late" = yes ]; then
        [ "$rc" -eq 1 ] || fail "$shape: late history must refuse removal, got $rc"
        assert_grep 'REFUSED: protected GNHF history' "$dir/stderr" "$shape: missing late-history refusal"
        assert_equals 'public synthetic shutdown history' \
          "$(cat "$target/.gnhf/runs/synthetic/marker")" "$shape: shutdown history changed"
        cmp -s "$dir/meta.before" "$dir/home/state/history-scout.meta" || fail "$shape: task record changed"
        cmp -s "$dir/pool.before" "$dir/pool/treehouse-state.json" || fail "$shape: lease changed"
        cmp -s "$dir/owner.before" "$dir/pool/1/.fm-slot-owner" || fail "$shape: claim changed"
        if [ "$shape" = t3-home ] || [ "$shape" = tmux-home ]; then
          cmp -s "$dir/source.before" "$target/source" || fail "$shape: home source changed"
        else
          cmp -s "$dir/source.before" "$target/README.md" || fail "$shape: worktree source changed"
          assert_no_grep 'orca worktree rm' "$dir/runtime.log" "$shape: worktree removal was invoked"
        fi
      else
        [ "$rc" -eq 0 ] || fail "$shape: history-free direct removal failed: $(cat "$dir/stderr")"
        assert_absent "$target" "$shape: history-free target survived removal"
        assert_absent "$dir/home/state/history-scout.meta" "$shape: history-free task record survived"
      fi
    done
  done
  pass "synthetic CLI cleanup preserves shutdown-created history at Orca and nonpooled home removal boundaries"
}

test_gnhf_forced_child_shutdown_and_fallback_refusals() {
  local dir home shape rc real_rm no_treehouse_path case_path
  real_rm=$(command -v rm)
  no_treehouse_path=$(fm_test_base_path_sans "$PATH" treehouse)
  for shape in shutdown orca-shutdown scan-error return-failure direct-fallback clean; do
    dir=$(make_gnhf_case "gnhf-child-$shape")
    home="$dir/secondmate-home"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
    printf 'history-scout\n' > "$home/.fm-secondmate-home"
    fm_write_meta "$dir/home/state/history-scout.meta" \
      "window=isolated:fm-history-scout" "endpoint_task_id=history-scout" \
      "kind=secondmate" "mode=local-only" "home=$home" \
      "worktree=$home" "project=$dir/project"
    fm_write_meta "$home/state/child.meta" \
      "window=isolated:fm-child" "endpoint_task_id=child" "kind=scout" \
      "worktree=$dir/worktree" "project=$dir/project" "mode=local-only"
    printf 'synthetic child status\n' > "$home/state/child.status"
    cp "$dir/home/state/history-scout.meta" "$dir/meta.before"
    cp "$home/state/child.meta" "$dir/child.before"
    cp "$home/state/child.status" "$dir/status.before"
    claim_pool_slot "$dir" child "$home"
    cp "$dir/pool/1/.fm-slot-owner" "$dir/owner.before"
    if [ "$shape" = orca-shutdown ]; then
      fm_write_meta "$home/state/child.meta" \
        "window=fm-child" "endpoint_task_id=child" "backend=orca" \
        "terminal=synthetic-child" "orca_worktree_id=synthetic-child::$dir/worktree" \
        "kind=scout" "worktree=$dir/worktree" "project=$dir/project" "mode=local-only"
      cp "$home/state/child.meta" "$dir/child.before"
      cat > "$dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
printf 'orca %s\n' "$*" >> "$FM_RUNTIME_LOG"
case "$1 $2" in
  'worktree show') printf '{"ok":true,"result":{"path":"%s"}}\n' "$FM_GNHF_CHILD_TARGET" ;;
  'terminal close') exit 0 ;;
  'worktree rm') rm -rf -- "$FM_GNHF_CHILD_TARGET" ;;
  *) exit 1 ;;
esac
SH
      chmod +x "$dir/fakebin/orca"
    fi
    cat > "$dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
printf 'synthetic child shutdown scan\n' >> "$FM_RUNTIME_LOG"
case "$FM_GNHF_CHILD_CASE" in
  shutdown|orca-shutdown)
    mkdir -p "$FM_GNHF_CHILD_TARGET/.gnhf/runs/synthetic"
    printf 'public synthetic child history\n' > "$FM_GNHF_CHILD_TARGET/.gnhf/runs/synthetic/marker" ;;
  scan-error) exit 1 ;;
esac
exit 0
SH
    case_path=$PATH
    case "$shape" in
      return-failure)
        cat > "$dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_RUNTIME_LOG"
[ "${1:-}" = return ] || exit 1
mkdir -p "$FM_GNHF_CHILD_TARGET/.gnhf/runs/synthetic"
printf 'public synthetic child history\n' > "$FM_GNHF_CHILD_TARGET/.gnhf/runs/synthetic/marker"
printf 'synthetic return failure\n' >&2
exit 1
SH
        ;;
      direct-fallback)
        rm "$dir/fakebin/treehouse"
        case_path=$no_treehouse_path
        cat > "$dir/fakebin/rm" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -f ] && [ "${2:-}" = "$FM_GNHF_CHILD_TARGET/.claude/settings.local.json" ]; then
  printf 'synthetic late child write\n' >> "$FM_RUNTIME_LOG"
  mkdir -p "$FM_GNHF_CHILD_TARGET/.gnhf/runs/synthetic"
  printf 'public synthetic child history\n' > "$FM_GNHF_CHILD_TARGET/.gnhf/runs/synthetic/marker"
fi
exec "$FM_GNHF_REAL_RM" "$@"
SH
        chmod +x "$dir/fakebin/rm"
        ;;
    esac
    rc=0
    FM_GNHF_REAL_RM="$real_rm" FM_GNHF_CHILD_TARGET="$dir/worktree" \
    FM_GNHF_CHILD_CASE="$shape" PATH="$dir/fakebin:$case_path" \
      run_gnhf_case "$dir" --force > "$dir/stdout" 2> "$dir/stderr" || rc=$?
    if [ "$shape" = orca-shutdown ]; then
      assert_grep 'orca terminal close' "$dir/runtime.log" "$shape: child endpoint close missing"
      assert_no_grep 'orca worktree rm' "$dir/runtime.log" "$shape: child worktree was removed"
    else
      assert_grep 'tmux <kill-window> <-t> <=isolated:=fm-child>' "$dir/runtime.log" "$shape: child endpoint close missing: $(cat "$dir/stderr")"
    fi
    assert_grep 'synthetic child shutdown scan' "$dir/runtime.log" "$shape: shutdown barrier missing: $(cat "$dir/stderr")"
    if [ "$shape" = clean ]; then
      [ "$rc" -eq 0 ] || fail "history-free forced child cleanup failed: $(cat "$dir/stderr")"
      assert_absent "$home" "history-free child home survived"
      assert_absent "$dir/home/state/history-scout.meta" "history-free parent record survived"
      assert_absent "$dir/pool/1/.fm-slot-owner" "history-free child claim survived"
      assert_absent "$dir/worktree/sentinel" "history-free child scratch survived"
      assert_grep 'treehouse return' "$dir/runtime.log" "history-free child return missing"
      continue
    fi
    [ "$rc" -eq 1 ] || fail "$shape: child cleanup must refuse, got $rc: $(cat "$dir/stderr")"
    if [ "$shape" = scan-error ]; then
      assert_grep 'lsof failed' "$dir/stderr" "failed child scan did not refuse"
    else
      assert_grep 'REFUSED: protected GNHF history' "$dir/stderr" "$shape: missing history refusal"
      assert_equals 'public synthetic child history' \
        "$(cat "$dir/worktree/.gnhf/runs/synthetic/marker")" "$shape: child history changed"
    fi
    case "$shape" in
      shutdown|orca-shutdown|scan-error) assert_no_grep 'treehouse' "$dir/runtime.log" "$shape: pool was touched" ;;
      return-failure) assert_grep 'synthetic return failure' "$dir/stderr" "failed-return fallback not reached" ;;
      direct-fallback) assert_grep 'synthetic late child write' "$dir/runtime.log" "direct fallback not reached" ;;
    esac
    cmp -s "$dir/meta.before" "$dir/home/state/history-scout.meta" || fail "$shape: parent record changed"
    cmp -s "$dir/child.before" "$home/state/child.meta" || fail "$shape: child record changed"
    cmp -s "$dir/status.before" "$home/state/child.status" || fail "$shape: child status changed"
    cmp -s "$dir/pool.before" "$dir/pool/treehouse-state.json" || fail "$shape: child lease changed"
    cmp -s "$dir/owner.before" "$dir/pool/1/.fm-slot-owner" || fail "$shape: child claim changed"
    cmp -s "$dir/source.before" "$dir/worktree/README.md" || fail "$shape: child source changed"
    assert_no_grep 'teardown history-scout complete' "$dir/stdout" "$shape: refusal reported success"
  done
  pass "forced child cleanup quiesces before history checks and preserves records after either fallback refusal"
}

test_gnhf_history_refuses_before_mutation
test_gnhf_absent_scout_still_returns_clean
test_gnhf_shutdown_history_survives_direct_removal
test_gnhf_forced_child_shutdown_and_fallback_refusals
test_gnhf_secondmate_and_child_history_refuse_before_mutation
test_gnhf_child_slot_ownership_controls_removal_preflight
if [ "${1:-}" = --gnhf-only ]; then
  exit 0
fi
test_invalid_endpoint_records_refuse_before_mutation
test_worktree_identity_refusal_names_the_repair_path
test_control_lock_contention_refuses_before_mutation
test_non_pool_teardown_ignores_task_set_lock
test_metadata_lock_serializes_destructive_cleanup
test_supported_backend_endpoint_records_validate
test_orca_composite_worktree_id_validates
test_tmux_empty_target_refuses_without_invocation
test_recorded_process_identity_cleanup_is_exact
test_isolated_tmux_invalid_and_valid_cleanup
test_failed_endpoint_close_refuses_before_removing_the_record
test_forced_teardown_continues_past_a_close_it_could_not_make
test_unreadable_close_read_refuses_while_a_definitive_absence_completes
test_forced_secondmate_child_close_failure_still_refuses
test_orca_close_failure_refuses_even_under_force
test_kept_hc_label_mismatch_preserves_worktree_process
test_already_gone_endpoint_still_completes_without_a_refusal
test_bare_relative_origin_shares_project_lock_with_clone
test_reused_pool_slot_refuses_before_touching_the_other_task
test_cross_home_pool_slot_collision_refuses
test_sole_slot_record_still_tears_down
test_reassigned_pool_slot_finishes_own_cleanup_without_touching_the_slot
test_reassigned_pool_slot_keeps_claimant_codex_overlay_on_t3
test_stale_record_on_claimed_slot_retires_then_claimant_tears_down
test_own_and_absent_slot_claims_still_tear_down
test_recorded_endpoint_that_changed_directory_still_tears_down
test_project_lock_anchors_at_the_local_root_across_home_layouts
test_remote_seeded_home_returns_its_uncontested_slot
test_remote_seeded_home_still_refuses_a_slot_its_child_holds
test_remote_layout_homes_serialize_on_one_project_lock
