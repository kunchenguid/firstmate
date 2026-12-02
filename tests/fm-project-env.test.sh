#!/usr/bin/env bash
# tests/fm-project-env.test.sh - a project's declared forge environment
# (config/project-env/<project>) reaches its workers and the forge reads
# Firstmate performs for it, and its values never land in a task record, a
# status file, a launch command, or command output.
#
# Every fixture is disposable: a temporary home, a fake gh whose only stored
# login answers a fake token, a fake direnv, and dotenv files written here. The
# ambient GH_TOKEN is a different fake value, so a read that used the default
# account instead of the project's is visible as the wrong token.
# The spawn cases drive the real bin/fm-spawn.sh against a fake pane, then
# EXECUTE the launch command the pane received with the harness replaced by a
# probe that prints what the agent would have seen.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-project-env)
CLI="$ROOT/bin/fm-project-env.sh"
PROJECT_TOKEN=fake-project-token-0001
AMBIENT_TOKEN=fake-ambient-token-0002
DOTENV_SECRET=fake-dotenv-secret-0003
DIRENV_SECRET=fake-direnv-secret-0004

# A fake gh: `auth token` answers PROJECT_TOKEN for the one stored login,
# example-bot on github.com, and refuses when an ambient token would have
# shadowed the stored login; `pr view` reports MERGED only to a caller holding
# the project's token, so a read made with any other account sees OPEN.
make_fake_tools() {  # <fakebin>
  local fakebin=$1
  cat > "$fakebin/gh" <<SH
#!/bin/sh
if [ "\$1 \$2" = "auth token" ]; then
  [ -z "\${GH_TOKEN:-}" ] || { echo "ambient token reached the stored-login lookup" >&2; exit 9; }
  [ "\$3 \$4 \$5 \$6" = "--hostname github.com --user example-bot" ] || exit 1
  printf '%s\n' '$PROJECT_TOKEN'
  exit 0
fi
if [ "\$1 \$2" = "pr view" ]; then
  if [ "\${GH_TOKEN:-}" = '$PROJECT_TOKEN' ]; then echo MERGED; else echo OPEN; fi
  exit 0
fi
exit 0
SH
  # direnv exec <dir> <command...>: load <dir>/.envrc only when it is marked
  # allowed, then run the command, as the real tool does for an allowed file.
  cat > "$fakebin/direnv" <<'SH'
#!/bin/sh
[ "$1" = exec ] || exit 2
dir=$2
shift 2
if [ -f "$dir/.envrc" ] && [ -f "$dir/.envrc-allowed" ]; then
  . "$dir/.envrc"
else
  echo "direnv: error $dir/.envrc is blocked" >&2
fi
exec "$@"
SH
  chmod +x "$fakebin/gh" "$fakebin/direnv"
}

# A home with one registered clone, myapp, and the fake tools on PATH.
make_home() {  # <name> -> case dir
  local case_dir="$TMP_ROOT/$1"
  mkdir -p "$case_dir/home/config/project-env" "$case_dir/home/state" "$case_dir/home/projects/myapp" "$case_dir/bin"
  make_fake_tools "$case_dir/bin"
  printf '%s\n' "$case_dir"
}

cli() {  # <case-dir> <args...>
  local case_dir=$1
  shift
  FM_HOME="$case_dir/home" FM_CONFIG_OVERRIDE='' FM_STATE_OVERRIDE='' FM_PROJECTS_OVERRIDE='' \
    GH_TOKEN="$AMBIENT_TOKEN" PATH="$case_dir/bin:$PATH" bash "$CLI" "$@"
}

# Run a command the way a worker's shell does: evaluate the project's exports
# over a shell that already holds the ambient token.
run_in_project_env() {  # <case-dir> <project> <command...>
  local case_dir=$1 project=$2 exports
  shift 2
  exports=$(cli "$case_dir" exports "$project") || return 1
  (export GH_TOKEN="$AMBIENT_TOKEN"; eval "$exports"; "$@")
}

test_undeclared_project_keeps_the_ambient_environment() {
  local case_dir out status
  case_dir=$(make_home undeclared)
  out=$(cli "$case_dir" resolve myapp 2>&1)
  status=$?
  expect_code 0 "$status" "resolve of an undeclared project"
  assert_equals "" "$out" "an undeclared project should list no entries"
  # shellcheck disable=SC2016  # expanded by the command's own shell
  out=$(run_in_project_env "$case_dir" myapp sh -c 'printf %s "$GH_TOKEN"')
  assert_equals "$AMBIENT_TOKEN" "$out" "an undeclared project must run with the ambient account"

  # A dot-named clone such as an org's .github repository declares nothing
  # either, and its task's forge reads run on the ambient account.
  mkdir -p "$case_dir/home/projects/.github"
  out=$(cli "$case_dir" resolve .github 2>&1)
  status=$?
  expect_code 0 "$status" "resolve of an undeclared dot-named project: $out"
  fm_write_meta "$case_dir/home/state/task-d1.meta" "kind=ship" "project=$case_dir/home/projects/.github"
  # shellcheck disable=SC2016  # expanded by the command's own shell
  out=$(cli "$case_dir" exec-task task-d1 -- sh -c 'printf %s "$GH_TOKEN"' 2>&1)
  assert_equals "$AMBIENT_TOKEN" "$out" "an undeclared dot-named project's task must run with the ambient account"
  pass "a project with no declaration keeps the ambient environment"
}

test_every_source_resolves_and_values_stay_out_of_output() {
  local case_dir out status
  case_dir=$(make_home sources)
  cat > "$case_dir/home/config/project-env/myapp" <<'EOF'
# the project's own account and identity
GIT_AUTHOR_NAME=Example Bot
GH_TOKEN from gh-account github.com example-bot
API_KEY from dotenv
DEPLOY_KEY from direnv
EOF
  printf 'export API_KEY="%s"\nOTHER=unrelated\n' "$DOTENV_SECRET" > "$case_dir/home/projects/myapp/.env"
  printf 'export DEPLOY_KEY=%s\n' "$DIRENV_SECRET" > "$case_dir/home/projects/myapp/.envrc"
  : > "$case_dir/home/projects/myapp/.envrc-allowed"

  out=$(cli "$case_dir" resolve myapp 2>&1)
  status=$?
  expect_code 0 "$status" "resolve of a valid declaration: $out"
  assert_equals $'GIT_AUTHOR_NAME literal\nGH_TOKEN gh-account\nAPI_KEY dotenv\nDEPLOY_KEY direnv' "$out" \
    "resolve should list each name and source"
  for secret in "$PROJECT_TOKEN" "$DOTENV_SECRET" "$DIRENV_SECRET"; do
    assert_not_contains "$out" "$secret" "resolve must never print a value"
  done

  # shellcheck disable=SC2016  # expanded by the command's own shell
  out=$(run_in_project_env "$case_dir" myapp sh -c 'printf "%s|%s|%s|%s" "$GH_TOKEN" "$GIT_AUTHOR_NAME" "$API_KEY" "$DEPLOY_KEY"')
  assert_equals "$PROJECT_TOKEN|Example Bot|$DOTENV_SECRET|$DIRENV_SECRET" "$out" \
    "the exports should carry every resolved value, the stored login's token replacing the ambient one"
  pass "literal, gh-account, dotenv, and direnv entries resolve at use time without printing a value"
}

test_an_envrc_reading_stdin_does_not_drop_later_entries() {
  local case_dir out
  case_dir=$(make_home envrc-stdin)
  printf '%s\n' 'DEPLOY_KEY from direnv' 'GH_TOKEN from gh-account github.com example-bot' \
    > "$case_dir/home/config/project-env/myapp"
  printf 'cat >/dev/null\nexport DEPLOY_KEY=%s\n' "$DIRENV_SECRET" > "$case_dir/home/projects/myapp/.envrc"
  : > "$case_dir/home/projects/myapp/.envrc-allowed"
  # shellcheck disable=SC2016  # expanded by the command's own shell
  out=$(run_in_project_env "$case_dir" myapp sh -c 'printf "%s|%s" "$DEPLOY_KEY" "$GH_TOKEN"')
  assert_equals "$DIRENV_SECRET|$PROJECT_TOKEN" "$out" \
    "an .envrc that reads stdin must not swallow the declaration's later entries"
  pass "a resolver reading stdin cannot consume the rest of the declaration"
}

test_exports_round_trip_through_posix_sh() {
  local case_dir out
  case_dir=$(make_home exports)
  # shellcheck disable=SC2016  # the literal $HOME must reach the file unexpanded
  printf '%s\n' 'ODD_VALUE=it'"'"'s $HOME `x` "q"  ' > "$case_dir/home/config/project-env/myapp"
  # shellcheck disable=SC2016  # expanded by the command's own shell
  out=$(cli "$case_dir" exports myapp | { exports=$(cat); env -i /bin/sh -c "$exports"'
printf "[%s]" "$ODD_VALUE"'; })
  # shellcheck disable=SC2016
  assert_equals '[it'"'"'s $HOME `x` "q"  ]' "$out" "a literal value must survive eval in POSIX sh byte for byte"
  pass "exports quotes literal values so POSIX sh evaluates them unchanged"
}

test_malformed_or_unresolvable_declarations_refuse() {
  local case_dir out status decl label
  case_dir=$(make_home refusals)
  printf 'API_KEY=%s\n' "$DOTENV_SECRET" > "$case_dir/home/projects/myapp/.env"
  while IFS='|' read -r label decl; do
    rm -rf "$case_dir/home/config/project-env/myapp"
    printf '%b' "$decl" > "$case_dir/home/config/project-env/myapp"
    out=$(run_in_project_env "$case_dir" myapp sh -c 'echo RAN' 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: exports should refuse, got: $out"
    assert_not_contains "$out" RAN "$label: the command must not run on a refused declaration"
    assert_not_contains "$out" "$PROJECT_TOKEN" "$label: a refusal must not print a value"
    assert_not_contains "$out" "$DOTENV_SECRET" "$label: a refusal must not print a value"
    assert_contains "$out" "myapp" "$label: the refusal should name the declaration"
  done <<'EOF'
reserved PATH|PATH=/tmp\n
reserved FM_ name|FM_HOME=/tmp\n
reserved GIT_CONFIG name|GIT_CONFIG_COUNT=1\n
duplicate name|GH_TOKEN=a\nGH_TOKEN=b\n
unknown source|GH_TOKEN from vault item\n
empty literal|GH_TOKEN=\n
no stored login|GH_TOKEN from gh-account github.com someone-else\n
malformed gh-account|GH_TOKEN from gh-account github.com\n
dotenv names another file|API_KEY from dotenv ../.env\n
dotenv lacks the name|MISSING from dotenv\n
blocked envrc|GH_TOKEN from direnv\n
EOF
  rm -f "$case_dir/home/config/project-env/myapp"
  mkdir "$case_dir/home/config/project-env/myapp"
  out=$(run_in_project_env "$case_dir" myapp sh -c 'echo RAN' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a declaration that is a directory should refuse, got: $out"
  rmdir "$case_dir/home/config/project-env/myapp"
  printf 'GH_TOKEN=a\n' > "$case_dir/real-declaration"
  ln -s "$case_dir/real-declaration" "$case_dir/home/config/project-env/myapp"
  out=$(run_in_project_env "$case_dir" myapp sh -c 'echo RAN' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a symlinked declaration should refuse, got: $out"
  assert_not_contains "$out" RAN "a symlinked declaration must not run the command"
  pass "a malformed, unusable, or unresolvable declaration refuses instead of using the default account"
}

test_merge_watch_reads_with_the_project_account() {
  local case_dir out url=https://github.com/example-org/myapp/pull/7
  case_dir=$(make_home merge-watch)
  printf 'GH_TOKEN from gh-account github.com example-bot\n' > "$case_dir/home/config/project-env/myapp"
  fm_write_meta "$case_dir/home/state/task-a1.meta" "kind=ship" "project=$case_dir/home/projects/myapp"
  fm_write_meta "$case_dir/home/state/task-b1.meta" "kind=ship" "project=$case_dir/home/projects/other"
  # The watcher's merge poll command for one task (bin/fm-watch.sh).
  out=$(cli "$case_dir" exec-task task-a1 -- bash "$ROOT/bin/fm-pr-poll.sh" --validated \
    github "$url" github.com example-org/myapp 7)
  assert_equals merged "$out" "the merge watch for a declared project must read with the project's account"
  out=$(cli "$case_dir" exec-task task-b1 -- bash "$ROOT/bin/fm-pr-poll.sh" --validated \
    github "${url%/myapp/pull/7}/other/pull/7" github.com example-org/other 7)
  assert_equals "" "$out" "an undeclared project's merge watch keeps the ambient account"
  printf 'GH_TOKEN from gh-account github.com someone-else\n' > "$case_dir/home/config/project-env/myapp"
  out=$(cli "$case_dir" exec-task task-a1 -- bash "$ROOT/bin/fm-pr-poll.sh" --validated \
    github "$url" github.com example-org/myapp 7 2>/dev/null)
  assert_equals "" "$out" "an unresolvable declaration must not run the read with the default account"
  pass "the merge watch reads a declared project's PR with that project's account"
}

# --- worker launch --------------------------------------------------------

make_spawn_case() {  # <name> <id> -> sets CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG PANE_LOG
  CASE_DIR="$TMP_ROOT/$1"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/myapp"
  WT_DIR="$CASE_DIR/wt"
  LAUNCH_LOG="$CASE_DIR/launch.log"
  PANE_LOG="$CASE_DIR/pane.log"
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$CASE_DIR/fake")
  make_fake_tools "$FAKEBIN_DIR"
  fm_test_spawn_home "$HOME_DIR" codex
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$1"
  fm_test_spawn_brief "$HOME_DIR" "$2"
  mkdir -p "$HOME_DIR/config/project-env"
  printf '%s\n' 'GH_TOKEN from gh-account github.com example-bot' 'GIT_AUTHOR_NAME=Example Bot' \
    > "$HOME_DIR/config/project-env/myapp"
}

run_spawn() {
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
  GH_TOKEN="$AMBIENT_TOKEN" FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_PANE_LOG="$PANE_LOG" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

# Execute the launch the pane received, in a synthetic pane holding the
# ambient token, with codex replaced by a probe printing the agent's view.
launched_agent_view() {
  cat > "$FAKEBIN_DIR/codex" <<'SH'
#!/bin/sh
printf '%s|%s\n' "${GH_TOKEN-unset}" "${GIT_AUTHOR_NAME-unset}"
SH
  chmod +x "$FAKEBIN_DIR/codex"
  env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm TMUX=synthetic-pane \
    GH_TOKEN="$AMBIENT_TOKEN" /bin/sh -c "$(grep '^export ' "$PANE_LOG")
$(cat "$LAUNCH_LOG")"
}

assert_token_recorded_nowhere() {  # <label> <spawn-output>
  local label=$1 out=$2 hit
  assert_not_contains "$out" "$PROJECT_TOKEN" "$label: spawn output carried the token"
  hit=$(grep -rlF -- "$PROJECT_TOKEN" "$HOME_DIR/state" "$HOME_DIR/data" "$LAUNCH_LOG" "$PANE_LOG" 2>/dev/null || true)
  assert_equals "" "$hit" "$label: the token was written into a record, the brief, or the launch command"
}

test_worker_starts_with_the_project_account() {
  local out status seen
  make_spawn_case worker-open task-w1
  out=$(run_spawn task-w1 "$PROJ_DIR" --mode direct-PR --yolo off)
  status=$?
  expect_code 0 "$status" "a ship spawn for a declared project should succeed: $out"
  seen=$(launched_agent_view) || fail "the emitted launch failed to run"
  assert_equals "$PROJECT_TOKEN|Example Bot" "$seen" \
    "the worker must start with the project's account and identity, not the pane's"
  assert_token_recorded_nowhere "ambient launch" "$out"

  make_spawn_case worker-filtered task-w2
  : > "$HOME_DIR/config/launch-env-allowlist"
  out=$(run_spawn task-w2 "$PROJ_DIR" --mode direct-PR --yolo off)
  status=$?
  expect_code 0 "$status" "a ship spawn under an empty allowlist should succeed: $out"
  seen=$(launched_agent_view) || fail "the emitted filtered launch failed to run"
  assert_equals "$PROJECT_TOKEN|Example Bot" "$seen" \
    "the project environment must survive the launch-env-allowlist cleared environment"
  assert_token_recorded_nowhere "filtered launch" "$out"
  pass "a worker for a declared project starts with its account, and the token is recorded nowhere"
}

test_spawn_refuses_before_creating_anything() {
  local out status
  make_spawn_case refuse-login task-r1
  printf 'GH_TOKEN from gh-account github.com someone-else\n' > "$HOME_DIR/config/project-env/myapp"
  out=$(run_spawn task-r1 "$PROJ_DIR" --mode direct-PR --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "a spawn whose declaration does not resolve should refuse: $out"
  assert_contains "$out" "project environment" "the refusal should name the project environment"
  assert_absent "$HOME_DIR/state/task-r1.meta" "a refused spawn must not record the task"
  [ ! -s "$LAUNCH_LOG" ] || fail "a refused spawn must not launch a worker"

  make_spawn_case refuse-pipeline task-r2
  out=$(run_spawn task-r2 "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "a no-mistakes ship for a declared project not registered pr=manual should refuse: $out"
  assert_contains "$out" "pr=manual" "the refusal should name the registration that fixes it"
  assert_absent "$HOME_DIR/state/task-r2.meta" "a refused spawn must not record the task"
  pass "spawn refuses an unresolvable declaration, and a pipeline ship that would publish with the default account"
}

# A declared GITHUB_TOKEN must be the token gh uses even when the caller holds
# an ambient GH_TOKEN, which gh would otherwise prefer (gh's documented order:
# GH_TOKEN before GITHUB_TOKEN). The oracle is that precedence, not this code.
test_declared_token_displaces_competing_ambient_tokens() {
  local case_dir out
  case_dir=$(make_home token-precedence)
  printf 'GITHUB_TOKEN=%s\n' "$PROJECT_TOKEN" > "$case_dir/home/config/project-env/myapp"
  # shellcheck disable=SC2016  # expanded by the command's own shell
  out=$(run_in_project_env "$case_dir" myapp sh -c 'printf "%s|%s" "${GH_TOKEN-unset}" "${GITHUB_TOKEN-unset}"')
  assert_equals "unset|$PROJECT_TOKEN" "$out" "the exports must clear an ambient GH_TOKEN that would shadow the declared GITHUB_TOKEN"
  fm_write_meta "$case_dir/home/state/task-t1.meta" "kind=ship" "project=$case_dir/home/projects/myapp"
  # shellcheck disable=SC2016  # expanded by the command's own shell
  out=$(cli "$case_dir" exec-task task-t1 -- sh -c 'printf "%s|%s" "${GH_TOKEN-unset}" "${GITHUB_TOKEN-unset}"')
  assert_equals "unset|$PROJECT_TOKEN" "$out" "an in-process apply must clear an ambient GH_TOKEN that would shadow the declared GITHUB_TOKEN"
  printf 'GIT_AUTHOR_NAME=Example Bot\n' > "$case_dir/home/config/project-env/myapp"
  # shellcheck disable=SC2016  # expanded by the command's own shell
  out=$(cli "$case_dir" exec-task task-t1 -- sh -c 'printf "%s" "${GH_TOKEN-unset}"')
  assert_equals "$AMBIENT_TOKEN" "$out" "a declaration that sets no token name must leave the ambient token alone"
  pass "a declared GitHub token clears the competing ambient token names gh would prefer"
}

# Promoting a scout to a no-mistakes ship is the other way to start a pipeline
# ship, so it carries spawn's pr=manual refusal for a declared project.
test_promotion_refuses_a_pipeline_ship_that_would_publish_with_the_default_account() {
  local case_dir home id=task-p1 out status content
  case_dir=$(make_home promote)
  home="$case_dir/home"
  printf 'GH_TOKEN from gh-account github.com example-bot\n' > "$home/config/project-env/myapp"
  promote_case() {  # <registry-line>
    rm -rf "$home/data/$id"
    printf '%s\n' "$1" > "$home/data/projects.md"
    printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\nproject=%s\n' "$id" "$home/projects/myapp" > "$home/state/$id.meta"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" myapp --scout >/dev/null 2>&1 || fail "scout brief generation should succeed"
    content=$(cat "$home/data/$id/brief.md")
    content=${content//'{TASK}'/Fix it.}
    content=${content//'{FIRSTMATE_SPEC}'/Carry over only the fix.}
    printf '%s\n' "$content" > "$home/data/$id/brief.md"
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$case_dir/bin:$PATH" \
      "$ROOT/bin/fm-promote.sh" "$id" --mode no-mistakes --yolo off 2>&1
  }
  mkdir -p "$home/data"
  out=$(promote_case '- myapp [no-mistakes] - fixture (added 2026-01-01)')
  status=$?
  [ "$status" -ne 0 ] || fail "a no-mistakes promotion for a declared project registered pr=auto should refuse: $out"
  assert_contains "$out" "pr=manual" "the refusal should name the registration that fixes it"
  assert_grep 'kind=scout' "$home/state/$id.meta" "a refused promotion must leave the task a scout"
  out=$(promote_case '- myapp [no-mistakes pr=manual] - fixture (added 2026-01-01)')
  expect_code 0 "$?" "a no-mistakes promotion for a declared project registered pr=manual should succeed: $out"
  rm "$home/config/project-env/myapp"
  out=$(promote_case '- myapp [no-mistakes] - fixture (added 2026-01-01)')
  expect_code 0 "$?" "an undeclared project's no-mistakes promotion is unchanged: $out"
  pass "promotion refuses a no-mistakes ship for a declared project unless it is registered pr=manual"
}

test_undeclared_project_keeps_the_ambient_environment
test_every_source_resolves_and_values_stay_out_of_output
test_an_envrc_reading_stdin_does_not_drop_later_entries
test_exports_round_trip_through_posix_sh
test_malformed_or_unresolvable_declarations_refuse
test_merge_watch_reads_with_the_project_account
test_worker_starts_with_the_project_account
test_spawn_refuses_before_creating_anything
test_declared_token_displaces_competing_ambient_tokens
test_promotion_refuses_a_pipeline_ship_that_would_publish_with_the_default_account
