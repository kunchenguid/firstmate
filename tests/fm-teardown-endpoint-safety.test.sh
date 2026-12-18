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

test_legacy_t3_record_refuses_cleanup_without_creation_server() {
  local dir id=legacy-t3-task rc=0 thread=mcp:8c9d0e1f-2a3b-4c5d-8e6f-7a8b9c0d1e2f
  command -v node >/dev/null 2>&1 || { printf 'note: %s skipped: node absent\n' "${FUNCNAME[0]}"; return 0; }
  dir=$(make_case legacy-t3-server)
  t3_fake_start "$dir/t3-server"
  t3_fake_case "$dir/t3-case" '{}'
  t3_fake_credential "$dir/home/config/t3code-token"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout" \
    backend=t3code "t3_thread_id=$thread" t3_project_id=proj-1 harness=codex

  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" "$id" > "$dir/stdout" 2> "$dir/stderr" || rc=$?

  [ "$rc" -ne 0 ] || fail "teardown adopted the selected T3 credential for a legacy record"
  assert_present "$dir/home/state/$id.meta" "legacy T3 refusal removed the task record"
  assert_present "$dir/worktree/sentinel" "legacy T3 refusal removed the worktree"
  [ ! -s "$dir/runtime.log" ] || fail "legacy T3 refusal invoked a runtime command"
  assert_contains "$(cat "$dir/stderr")" 'creation server identity is missing' \
    "legacy T3 refusal did not explain the missing server evidence"
  rc=0
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" || rc=$?
  t3_fake_stop
  [ "$rc" -eq 0 ] || fail "forced legacy T3 cleanup refused: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "forced legacy T3 cleanup retained the task record"
  assert_contains "$(cat "$dir/runtime.log")" treehouse "forced legacy T3 cleanup did not return its worktree"
  assert_contains "$(cat "$dir/stderr")" '--force authorizes cleanup' "forced cleanup omitted the origin-risk diagnostic"
  pass "fm-teardown: legacy T3 origin refuses ordinary cleanup and permits explicit force"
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
    backend=t3code "t3_server=$(node -e 'const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.stdout.write(JSON.stringify([c.origin,c.environment_id]))' "$dir/home/config/t3code-token")" "t3_thread_id=$thread" t3_project_id=proj-1 harness=codex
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

# write_empty_lsof_shim: the close-failure cases need their recorded window to
# still be there when the close fails. teardown reaps leaked worktree processes
# before closing, and on a host with NO lsof it falls back to signalling the
# recorded pane's whole process group (bin/fm-teardown.sh
# reap_task_backend_process_group): that kills the fixture pane's own shell, and
# tmux then removes the window through that exit instead of through the close
# under test, so the failure those cases assert could never be observed. Nothing
# in these fixtures roots a process under its task directories, so the
# host-with-lsof branch - the branch CI hosts take, and the only one under test
# here - scans and finds nothing. This stub supplies exactly that branch by
# answering the bounded cwd scan with a successful, empty inventory. A host that
# already has lsof keeps using the real one.
write_empty_lsof_shim() {  # <dir>
  command -v lsof >/dev/null 2>&1 && return 0
  cat > "$1/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
# lsof -a -d cwd -Fpn: the scan ran and matched nothing.
exit 0
SH
  chmod +x "$1/fakebin/lsof"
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
  write_empty_lsof_shim "$dir"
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
  write_empty_lsof_shim "$dir"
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
  write_empty_lsof_shim "$dir"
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
  write_empty_lsof_shim "$dir"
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

test_retirement_reuses_only_empty_staging() {
  local shape dir mate stage rc force
  for shape in ordinary forced nonempty linked evidence; do
    dir=$(make_case "retire-stage-$shape")
    mate="$dir/mate"
    stage="$mate.retiring.g1"
    mkdir -p "$mate/state" "$mate/data" "$mate/config"
    printf 'mate\n' >"$mate/.fm-secondmate-home"
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/home" >"$mate/.fm-secondmate-parent"
    printf 'manual\n' >"$dir/home/config/backlog-backend"
    fm_write_meta "$dir/home/state/mate.meta" \
      "window=isolated:fm-mate" "endpoint_task_id=mate" "backend=tmux" \
      "kind=secondmate" "home=$mate" "worktree=$mate" "project=$dir/project" "spawn_gen=g1"
    cat >"$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *has-session*) exit 1 ;; esac
exit 0
SH
    mkdir "$stage"
    case "$shape" in
      nonempty) printf keep >"$stage/sentinel" ;;
      linked) rmdir "$stage"; mkdir "$dir/outside"; ln -s "$dir/outside" "$stage" ;;
    esac
    mkdir -p "$mate/state/procevent" "$mate/bin"
    printf 'registration\n' >"$mate/state/procevent/wait.source"
    cat >"$mate/bin/fm-procevent.sh" <<'SH'
#!/usr/bin/env bash
case "$1" in
  sweep-home) [ "${2:-}" = --preflight ] || rm -f "$FM_HOME/state/procevent/"*.source ;;
  reconcile) exit 0 ;;
esac
SH
    chmod +x "$mate/bin/fm-procevent.sh"
    if [ "$shape" = evidence ]; then
      cat >"$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case "${!#}" in *.home-removal) exit 1 ;; esac
exec "$FM_TEST_REAL_MV" "$@"
SH
      chmod +x "$dir/fakebin/mv"
    fi
    force=''
    [ "$shape" != forced ] || force=--force
    rc=0
    env FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_REMOTE_RETIRE_STAGE="$( [ "$shape" = evidence ] || printf '%s' "$stage" )" FM_TEST_REAL_MV="$(command -v mv)" \
      FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
      "$TEARDOWN" mate ${force:+"$force"} >"$dir/out" 2>"$dir/err" || rc=$?
    case "$shape" in
      ordinary|forced)
        expect_code 0 "$rc" "empty retirement staging retry: $(cat "$dir/err")"
        assert_absent "$mate" "staging retry retained the home"
        assert_absent "$stage" "staging retry retained the staging directory" ;;
      *)
        [ "$rc" -ne 0 ] || fail "unsafe staging was accepted: $shape"
        assert_present "$mate" "unsafe staging refusal removed the home"
        assert_grep registration "$mate/state/procevent/wait.source" "staging failure swept registrations"
        assert_present "$stage" "unsafe staging refusal removed the stage" ;;
    esac
  done
  pass "retirement adopts empty staging after normal checks and refuses nonempty or linked staging"
}

test_local_retirement_resumes_recorded_staging() {
  local shape dir mate child stage meta rc real_rm
  real_rm=$(command -v rm)
  for shape in top descendant successor reseeded; do
    dir=$(make_case "local-retire-resume-$shape")
    mate="$dir/mate"
    child="$mate/child"
    mkdir -p "$mate/state" "$mate/data" "$mate/config"
    printf 'mate\n' >"$mate/.fm-secondmate-home"
    printf 'manual\n' >"$dir/home/config/backlog-backend"
    fm_write_meta "$dir/home/state/mate.meta" \
      "window=isolated:fm-mate" "endpoint_task_id=mate" "backend=tmux" \
      "kind=secondmate" "home=$mate" "worktree=$mate" "project=$dir/project" "spawn_gen=g1"
    meta="$dir/home/state/mate.meta"
    if [ "$shape" = descendant ]; then
      mkdir -p "$child/state" "$child/data" "$child/config"
      printf 'child\n' >"$child/.fm-secondmate-home"
      printf 'manual\n' >"$mate/config/backlog-backend"
      fm_write_meta "$mate/state/child.meta" \
        "window=isolated:fm-child" "endpoint_task_id=child" "backend=tmux" \
        "kind=secondmate" "home=$child" "worktree=$child" "project=$dir/project" "spawn_gen=g1"
      meta="$mate/state/child.meta"
    fi
    cat >"$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *has-session*) exit 1 ;; esac
exit 0
SH
    local event_home="$mate"
    [ "$shape" != descendant ] || event_home="$child"
    mkdir -p "$event_home/state/procevent" "$event_home/bin"
    printf 'registration\n' >"$event_home/state/procevent/wait.source"
    cat >"$event_home/bin/fm-procevent.sh" <<'SH'
#!/usr/bin/env bash
case "$1" in
  sweep-home) [ "${2:-}" = --preflight ] || rm -f "$FM_HOME/state/procevent/"*.source ;;
  reconcile) exit 0 ;;
esac
SH
    chmod +x "$event_home/bin/fm-procevent.sh"
    jq -n --arg h "$mate" '{schema:"fm-remote-retirement-pending.v1",task:"mate",home:$h,generation:"g1",target:"isolated:fm-mate",backend:"tmux",phase:"pending",destroyed:false,exit_code:null}' >"$dir/pending.json"
    cat >"$dir/fakebin/rm" <<'SH'
#!/usr/bin/env bash
last=${!#}
case "$last" in
  *.retiring.*/*) ;;
  *.retiring.*)
    if [ -e "$FM_TEST_DELETE_FAIL" ]; then
      "$FM_TEST_REAL_RM" -f "$last/home/.fm-secondmate-home"
      exit 1
    fi ;;
esac
exec "$FM_TEST_REAL_RM" "$@"
SH
    chmod +x "$dir/fakebin/rm"
    touch "$dir/delete-fail"
    rc=0
    FM_REMOTE_RETIRE_PENDING="$dir/pending.json" FM_TEST_REAL_RM="$real_rm" FM_TEST_DELETE_FAIL="$dir/delete-fail" \
      run_case "$dir" mate >"$dir/first.out" 2>"$dir/first.err" || rc=$?
    [ "$rc" -ne 0 ] || fail "injected staging deletion failure was ignored"
    if [ "$shape" != descendant ]; then
      jq -e '.exit_code == 0' "$dir/pending.json" >/dev/null || fail "home removal did not retain outcome before interruption"
    fi
    stage=$(sed -n 's/^home_removal_stage=//p' "${meta%.meta}.home-removal")
    [ -n "$stage" ] && [ -d "$stage/home" ] || fail "failed deletion lost its recorded staging: $(cat "$dir/first.err")"
    local backup
    for backup in "$event_home"/../.fm-procevent-restore.* "$stage/home"/.fm-procevent-restore.*; do
      assert_absent "$backup" "committed rename leaked registration backup"
    done
    rm "$dir/delete-fail"
    if [ "$shape" = successor ]; then
      sed 's/^spawn_gen=.*/spawn_gen=g2/' "$meta" >"$dir/replacement.meta"
      mv "$dir/replacement.meta" "$meta"
    fi
    if [ "$shape" = reseeded ]; then
      mkdir -p "$mate/state" "$mate/data" "$mate/config"
      printf 'mate\n' >"$mate/.fm-secondmate-home"
      printf 'replacement data\n' >"$mate/sentinel"
    fi
    rc=0
    FM_REMOTE_RETIRE_PENDING="$dir/pending.json" FM_TEST_REAL_RM="$real_rm" FM_TEST_DELETE_FAIL="$dir/delete-fail" \
      run_case "$dir" mate >"$dir/retry.out" 2>"$dir/retry.err" || rc=$?
    if [ "$shape" = reseeded ]; then
      [ "$rc" -ne 0 ] || fail "retry deleted a reseeded home"
      assert_grep 'replacement data' "$mate/sentinel" "retry removed replacement data"
      assert_present "$stage/home" "refusal destroyed owned staging"
    elif [ "$shape" = successor ]; then
      [ "$rc" -ne 0 ] || fail "successor consumed predecessor staging"
      assert_present "$stage/home" "generation mismatch destroyed staged private data"
    else
      expect_code 0 "$rc" "staged deletion retry: $(cat "$dir/retry.err")"
      assert_absent "$stage" "successful retry orphaned staged private data"
      assert_absent "${meta%.meta}.home-removal" "successful retry retained removal evidence"
      assert_absent "$mate" "successful retry retained the home"
      assert_absent "$dir/home/state/mate.meta" "successful retry retained metadata"
    fi
  done
  pass "local retirement resumes top-level and descendant staged deletion and fences successors"
}

test_retirement_rollback_rearms_on_failure() {
  local mode dir mate stage rc
  for mode in rename sweep signal evidence partial-rename; do
    dir=$(make_case "retire-rollback-$mode")
    mate="$dir/mate"
    stage="$mate.retiring.g1"
    mkdir -p "$mate/state/procevent" "$mate/data" "$mate/config" "$mate/bin"
    printf 'mate\n' >"$mate/.fm-secondmate-home"
    printf 'manual\n' >"$dir/home/config/backlog-backend"
    printf 'registration\n' >"$mate/state/procevent/wait.source"
    fm_write_meta "$dir/home/state/mate.meta" \
      window=isolated:fm-mate endpoint_task_id=mate backend=tmux kind=secondmate \
      "home=$mate" "worktree=$mate" "project=$dir/project" spawn_gen=g1
    cat >"$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *has-session*) exit 1 ;; esac
exit 0
SH
    cat >"$mate/bin/fm-procevent.sh" <<'SH'
#!/usr/bin/env bash
case "$1" in
  sweep-home)
    [ "${2:-}" != --preflight ] || exit 0
    rm -f "$FM_HOME/state/procevent/wait.source"
    case "$FM_TEST_ROLLBACK" in
      sweep|evidence) exit 1 ;;
      signal) kill -TERM "$PPID"; exit 1 ;;
    esac ;;
  reconcile) touch "$FM_TEST_REARMED" ;;
esac
SH
    cat >"$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ "$FM_TEST_ROLLBACK" = partial-rename ]; then
  case "${!#}" in
    */home)
      # Model an interrupt landing between the copy and the committed flag: the
      # staged home is already there while the shell still reads the rename as
      # unfinished.
      src_index=$(($# - 1))
      cp -a "${!src_index}" "${!#}" 2>/dev/null
      exit 1 ;;
  esac
fi
[ "${!#}" != "$FM_TEST_STAGE/home" ] || exit 1
exec "$FM_TEST_REAL_MV" "$@"
SH
    chmod +x "$mate/bin/fm-procevent.sh" "$dir/fakebin/mv"
    rc=0
    FM_TEST_REAL_MV="$(command -v mv)" FM_TEST_STAGE="$stage" \
      FM_REMOTE_RETIRE_STAGE="$( [ "$mode" = evidence ] || [ "$mode" = partial-rename ] || printf '%s' "$stage" )" \
      FM_TEST_ROLLBACK="$mode" FM_TEST_REARMED="$dir/rearmed" \
      run_case "$dir" mate >"$dir/out" 2>"$dir/err" || rc=$?
    [ "$rc" -ne 0 ] || fail "rollback injection succeeded: $mode"
    assert_grep registration "$mate/state/procevent/wait.source" "rollback lost registrations: $mode"
    assert_present "$dir/rearmed" "rollback did not rearm: $mode"
    if [ "$mode" = partial-rename ]; then
      # The staged home exists, so the retry contract must survive even though
      # the shell never reached the committed flag.
      assert_present "$dir/home/state/mate.home-removal" "partial rename withdrew its retry evidence"
      staged=$(sed -n 's/^home_removal_stage=//p' "$dir/home/state/mate.home-removal")
      assert_present "$staged/home" "partial rename lost its staged copy"
    elif [ "$mode" = evidence ]; then
      # This attempt published its own evidence before the failing step; a
      # rollback that restores the home must withdraw it, or every later
      # teardown refuses a home that still exists.
      assert_absent "$dir/home/state/mate.home-removal" "rollback stranded its own removal evidence"
    else
      assert_absent "$stage" "rollback retained empty stage: $mode"
    fi
  done
  pass "retirement restores registrations and rearms after sweep, rename, and signal failures"
}

# A SIGKILL or host shutdown cannot run the EXIT trap, so the evidence and an
# empty staging directory survive beside the still-present home. The record
# names that exact home and generation, so the retry must roll the leftover
# back and remove the home rather than refuse it forever.
test_uncatchable_interruption_still_retries() {
  local dir mate stage rc
  dir=$(make_case retire-sigkill)
  mate="$dir/mate"
  stage="$mate.retiring.g1"
  mkdir -p "$mate/state" "$mate/data" "$mate/config" "$dir/home/state"
  printf 'mate\n' >"$mate/.fm-secondmate-home"
  printf 'manual\n' >"$dir/home/config/backlog-backend"
  fm_write_meta "$dir/home/state/mate.meta" \
    window=isolated:fm-mate endpoint_task_id=mate backend=tmux kind=secondmate \
    "home=$mate" "worktree=$mate" "project=$dir/project" spawn_gen=g1
  cat >"$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *has-session*) exit 1 ;; esac
exit 0
SH
  chmod +x "$dir/fakebin/tmux"
  # Exactly what an uncatchable interruption leaves behind: the evidence is
  # published with this home and generation, its staging directory is empty,
  # and the home itself was never renamed.
  mkdir -m 700 "$stage"
  printf 'home_removal_source=%s\nhome_removal_generation=g1\nhome_removal_stage=%s\n' \
    "$mate" "$stage" >"$dir/home/state/mate.home-removal"
  rc=0
  run_case "$dir" mate >"$dir/retry.out" 2>&1 || rc=$?
  expect_code 0 "$rc" "a retry after an uncatchable interruption: $(cat "$dir/retry.out")"
  assert_absent "$mate" "the retry did not remove the home"
  assert_absent "$dir/home/state/mate.home-removal" "the retry retained its evidence"
  pass "an uncatchable interruption before the rename is rolled back and retried"
}

test_retirement_retains_child_loss_before_metadata_removal() {
  local depth dir mate owner nested child_meta rc real_rm
  real_rm=$(command -v rm)
  for depth in direct recursive; do
    dir=$(make_case "retire-child-loss-$depth")
    mark_case_as_treehouse_pool "$dir"
    mate="$dir/mate"
    owner="$mate"
    mkdir -p "$mate/state" "$mate/data" "$mate/config"
    printf 'mate\n' >"$mate/.fm-secondmate-home"
    printf 'manual\n' >"$dir/home/config/backlog-backend"
    fm_write_meta "$dir/home/state/mate.meta" \
      window=isolated:fm-mate endpoint_task_id=mate backend=tmux kind=secondmate \
      "home=$mate" "worktree=$mate" "project=$dir/project" spawn_gen=g1
    if [ "$depth" = recursive ]; then
      nested="$mate/nested"
      mkdir -p "$nested/state" "$nested/data" "$nested/config"
      printf 'nested\n' >"$nested/.fm-secondmate-home"
      fm_write_meta "$mate/state/nested.meta" \
        window=isolated:fm-nested endpoint_task_id=nested backend=tmux kind=secondmate \
        "home=$nested" "worktree=$nested" "project=$dir/project" spawn_gen=g-nested
      owner="$nested"
    fi
    child_meta="$owner/state/scout.meta"
    fm_write_meta "$child_meta" \
      window=isolated:fm-scout endpoint_task_id=scout backend=tmux kind=scout \
      "worktree=$dir/pool/1/project" "project=$dir/project" spawn_gen=g-child
    jq -n --arg h "$mate" '{schema:"fm-remote-retirement-pending.v1",task:"mate",home:$h,generation:"g1",target:"isolated:fm-mate",backend:"tmux",phase:"pending",destroyed:false,exit_code:null}' >"$dir/pending.json"
    cat >"$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *has-session*) exit 1 ;; esac
exit 0
SH
    cat >"$dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
for wt in "$@"; do :; done
printf 'lost residue\n' >"$wt/residue"
exit 0
SH
    cat >"$dir/fakebin/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "$FM_TEST_CHILD_META" ] && [ -e "$FM_TEST_INTERRUPT" ]; then
    "$FM_TEST_REAL_RM" "$@" || exit 1
    exit 1
  fi
done
exec "$FM_TEST_REAL_RM" "$@"
SH
    chmod +x "$dir/fakebin/rm"
    touch "$dir/interrupt"
    rc=0
    FM_REMOTE_RETIRE_PENDING="$dir/pending.json" FM_TEST_REAL_RM="$real_rm" \
      FM_TEST_CHILD_META="$child_meta" FM_TEST_INTERRUPT="$dir/interrupt" \
      run_case "$dir" mate >"$dir/first.out" 2>"$dir/first.err" || rc=$?
    [ "$rc" -ne 0 ] || fail "child-removal interruption was ignored: $depth"
    assert_absent "$child_meta" "interruption did not reach child removal: $(cat "$dir/first.err")"
    assert_present "$mate" "interruption removed parent home"
    jq -e '.exit_code == 4' "$dir/pending.json" >/dev/null || fail "child removal lost known outcome: $depth"
    rm "$dir/interrupt"
    rc=0
    FM_REMOTE_RETIRE_PENDING="$dir/pending.json" FM_TEST_REAL_RM="$real_rm" \
      FM_TEST_CHILD_META="$child_meta" FM_TEST_INTERRUPT="$dir/interrupt" \
      run_case "$dir" mate >"$dir/retry.out" 2>"$dir/retry.err" || rc=$?
    expect_code 0 "$rc" "retained child outcome retry: $(cat "$dir/retry.err")"
    assert_absent "$mate" "retry retained home"
    jq -e '.exit_code == 4' "$dir/pending.json" >/dev/null || fail "retry lowered known outcome: $depth"
  done
  pass "direct and recursive retirement retain lost-slot outcomes before child evidence disappears"
}

test_local_retirement_registry_failure_preserves_retry() {
  local dir mate rc
  dir=$(make_case local-retire-registry-failure)
  mate="$dir/mate"
  mkdir -p "$mate/state" "$mate/data" "$mate/config"
  printf 'mate\n' > "$mate/.fm-secondmate-home"
  printf 'manual\n' > "$dir/home/config/backlog-backend"
  printf -- '- mate - Test mate. (home: %s; scope: tests; projects: ; added 2026-10-28)\n' "$mate" > "$dir/home/data/secondmates.md"
  fm_write_meta "$dir/home/state/mate.meta" \
    "window=isolated:fm-mate" "endpoint_task_id=mate" "backend=tmux" \
    "kind=secondmate" "home=$mate" "worktree=$mate" "project=$dir/project" "spawn_gen=g1"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *has-session*) exit 1 ;; esac
exit 0
SH
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
[ "$last" != "$FM_TEST_REGISTRY" ] || exit 1
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  rc=0
  FM_TEST_REAL_MV="$(command -v mv)" FM_TEST_REGISTRY="$dir/home/data/secondmates.md" \
    run_case "$dir" mate > "$dir/first.out" 2> "$dir/first.err" || rc=$?
  expect_code 1 "$rc" "registry publication failure must fail retirement: $(cat "$dir/first.err")"
  assert_absent "$mate" "failure did not reach final registry publication"
  assert_present "$dir/home/state/mate.meta" "registry failure lost retry identity"
  assert_grep '- mate ' "$dir/home/data/secondmates.md" "failed publication lost registry entry"
  rm "$dir/fakebin/mv"
  rc=0
  run_case "$dir" mate > "$dir/retry.out" 2> "$dir/retry.err" || rc=$?
  expect_code 0 "$rc" "registry publication retry: $(cat "$dir/retry.err")"
  assert_absent "$dir/home/state/mate.meta" "successful retry retained metadata"
  assert_no_grep '- mate ' "$dir/home/data/secondmates.md" "successful retry retained registry entry"
  pass "local retirement retains retry identity until registry publication succeeds"
}


test_pending_record_for_another_backend_is_not_consumed() {
  local dir mate rc
  dir=$(make_case backend-mismatch)
  mate="$dir/mate"
  mkdir -p "$mate/state" "$mate/data" "$mate/config" "$mate/bin"
  printf 'mate\n' >"$mate/.fm-secondmate-home"
  printf 'manual\n' >"$dir/home/config/backlog-backend"
  fm_write_meta "$dir/home/state/mate.meta" \
    "window=isolated:fm-mate" "endpoint_task_id=mate" "backend=tmux" \
    "kind=secondmate" "home=$mate" "worktree=$mate" "project=$dir/project" "spawn_gen=g1"
  cat >"$mate/bin/fm-procevent.sh" <<'SH'
#!/usr/bin/env bash
case "$1" in
  sweep-home) [ "${2:-}" = --preflight ] || rm -f "$FM_HOME/state/procevent/"*.source ;;
  reconcile) exit 0 ;;
esac
SH
  chmod +x "$mate/bin/fm-procevent.sh"
  mkdir -p "$mate/state/procevent"
  printf 'registration\n' >"$mate/state/procevent/wait.source"
  # The pending record belongs to a task teardown is not running: it names the
  # herdr backend while this task recorded tmux. Retention must not write this
  # launch's outcome into another backend's record.
  jq -n --arg h "$mate" '{schema:"fm-remote-retirement-pending.v1",task:"mate",home:$h,generation:"g1",target:"isolated:fm-mate",backend:"herdr",phase:"pending",destroyed:false,exit_code:null}' >"$dir/pending.json"
  rc=0
  FM_REMOTE_RETIRE_PENDING="$dir/pending.json" run_case "$dir" mate >"$dir/out" 2>"$dir/err" || rc=$?
  [ "$rc" -eq 1 ] || fail "a pending record for another backend did not stop teardown (exit $rc): $(cat "$dir/err")"
  jq -e '.exit_code == null' "$dir/pending.json" >/dev/null \
    || fail "teardown stored this launch's outcome in another backend's pending record"
  pass "retention refuses a pending record written for another backend"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit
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
test_legacy_t3_record_refuses_cleanup_without_creation_server
test_reassigned_pool_slot_keeps_claimant_codex_overlay_on_t3
test_stale_record_on_claimed_slot_retires_then_claimant_tears_down
test_own_and_absent_slot_claims_still_tear_down
test_recorded_endpoint_that_changed_directory_still_tears_down
test_project_lock_anchors_at_the_local_root_across_home_layouts
test_remote_seeded_home_returns_its_uncontested_slot
test_remote_seeded_home_still_refuses_a_slot_its_child_holds
test_remote_layout_homes_serialize_on_one_project_lock


test_retirement_reuses_only_empty_staging

test_local_retirement_resumes_recorded_staging

test_retirement_rollback_rearms_on_failure
test_uncatchable_interruption_still_retries
test_retirement_retains_child_loss_before_metadata_removal
test_pending_record_for_another_backend_is_not_consumed
test_local_retirement_registry_failure_preserves_retry
