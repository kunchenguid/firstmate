#!/usr/bin/env bash
# Behavior tests for bin/fm-project-write-pretool-check.sh, the PreToolUse deny
# that keeps a primary firstmate session's file tools out of the home's
# projects/ directory (AGENTS.md hard rule 1).
#
# Every case pipes a Claude-shaped PreToolUse payload into the real script in a
# primary-shaped fixture and checks the exit/output contract from its header:
# deny is exit 2 with empty stdout and a deny object on stderr, allow and every
# fail-open path are exit 0 with no output. Live evidence on the Abacus AI CLI
# primary lives in docs/verification/abacusai-primary.md.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-project-write-pretool)

install_scripts() {  # <dir>
  mkdir -p "$1/bin"
  cp "$ROOT/bin/fm-project-write-pretool-check.sh" "$ROOT/bin/fm-primary-scope-lib.sh" "$1/bin/"
  chmod +x "$1/bin/fm-project-write-pretool-check.sh"
}

make_primary() {  # <dir>
  git init -q "$1"
  git -C "$1" commit -q --allow-empty -m init
  : > "$1/AGENTS.md"
  install_scripts "$1"
  mkdir -p "$1/projects/demo" "$1/data"
  printf 'demo\n' > "$1/projects/demo/README.md"
}

PRIMARY="$TMP_ROOT/primary"
make_primary "$PRIMARY"
CHECK="$PRIMARY/bin/fm-project-write-pretool-check.sh"

payload() {  # <tool> <path-key> <path> [cwd]
  jq -cn --arg tool "$1" --arg key "$2" --arg path "$3" --arg cwd "${4:-$PRIMARY}" \
    '{hook_event_name: "PreToolUse", tool_name: $tool, cwd: $cwd, tool_input: {($key): $path, content: "x"}}'
}

# run_check <payload> [env assignments...]: sets OUT, ERR, CODE.
run_check() {
  local input=$1
  shift
  OUT=$(printf '%s' "$input" | env -u FM_TASK_ID -u FM_HOME -u FM_ALLOW_PROJECT_WRITE "$@" "$BASH" "$CHECK" 2>"$TMP_ROOT/err")
  CODE=$?
  ERR=$(cat "$TMP_ROOT/err")
}

expect_deny() {  # <label> <payload> [env assignments...]
  local label=$1 input=$2
  shift 2
  run_check "$input" "$@"
  [ "$CODE" -eq 2 ] || fail "$label: expected exit 2, got $CODE (stderr: $ERR)"
  [ -z "$OUT" ] || fail "$label: deny must keep stdout empty, got: $OUT"
  [ "$(printf '%s' "$ERR" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] \
    || fail "$label: stderr is not a deny object: $ERR"
  case "$(printf '%s' "$ERR" | jq -r '.systemMessage')" in
    '[project-write] '*'AGENTS.md hard rule 1'*) ;;
    *) fail "$label: deny reason missing the rule: $ERR" ;;
  esac
}

expect_allow() {  # <label> <payload> [env assignments...]
  local label=$1 input=$2
  shift 2
  run_check "$input" "$@"
  [ "$CODE" -eq 0 ] || fail "$label: expected exit 0, got $CODE (stderr: $ERR)"
  [ -z "$OUT$ERR" ] || fail "$label: allow must print nothing, got stdout=$OUT stderr=$ERR"
}

test_denies_every_file_tool_inside_projects() {
  expect_deny 'Write absolute' "$(payload Write file_path "$PRIMARY/projects/demo/NEW.md")"
  expect_deny 'Edit relative to cwd' "$(payload Edit file_path projects/demo/README.md)"
  expect_deny 'MultiEdit' "$(payload MultiEdit file_path "$PRIMARY/projects/demo/README.md")"
  expect_deny 'NotebookEdit' "$(payload NotebookEdit notebook_path "$PRIMARY/projects/demo/n.ipynb")"
  expect_deny 'path key' "$(payload Write path "$PRIMARY/projects/demo/NEW.md")"
  expect_deny 'the projects directory itself' "$(payload Write file_path "$PRIMARY/projects")"
  expect_deny 'a not-yet-existing clone' "$(payload Write file_path "$PRIMARY/projects/new/deep/file.txt")"
  expect_deny 'relative to a nested cwd' "$(payload Write file_path ../projects/demo/x "$PRIMARY/data")"
  pass 'Write, Edit, MultiEdit, and NotebookEdit into projects/ are denied with exit 2 and a stderr deny object'
}

test_denies_dot_dot_and_symlink_escapes() {
  expect_deny 'dot-dot' "$(payload Write file_path "$PRIMARY/data/../projects/demo/x")"
  expect_deny 'repeated slashes and dot' "$(payload Write file_path "$PRIMARY//./projects//demo/x")"
  ln -s "$PRIMARY/projects/demo" "$PRIMARY/data/demo-link"
  expect_deny 'symlink inside the home' "$(payload Write file_path "$PRIMARY/data/demo-link/x")"
  ln -s "$PRIMARY/projects" "$TMP_ROOT/outside-link"
  expect_deny 'symlink outside the home' "$(payload Write file_path "$TMP_ROOT/outside-link/demo/x")"
  ln -s ../projects/demo/README.md "$PRIMARY/data/note-link.md"
  expect_deny 'file symlink to a project file' "$(payload Edit file_path "$PRIMARY/data/note-link.md")"
  ln -s note-link.md "$PRIMARY/data/note-link-2.md"
  expect_deny 'chained file symlink' "$(payload Write file_path data/note-link-2.md)"
  ln -s ../projects/demo/NOT-YET.md "$PRIMARY/data/dangling-link.md"
  expect_deny 'dangling symlink into a project' "$(payload Write file_path "$PRIMARY/data/dangling-link.md")"
  ln -s note.md "$PRIMARY/data/local-link.md"
  expect_allow 'file symlink that stays outside projects' "$(payload Write file_path "$PRIMARY/data/local-link.md")"
  mkdir -p "$PRIMARY/projects/demo/subdir" "$PRIMARY/data/sub"
  ln -s "$PRIMARY/projects/demo/subdir" "$TMP_ROOT/alias"
  expect_deny 'dot-dot after a directory symlink' "$(payload Write file_path "$TMP_ROOT/alias/../README.md")"
  ln -s "$TMP_ROOT/alias/../README.md" "$PRIMARY/data/alias-note.md"
  expect_deny 'file symlink whose target has dot-dot after a directory symlink' \
    "$(payload Edit file_path "$PRIMARY/data/alias-note.md")"
  ln -s "$PRIMARY/data/sub" "$TMP_ROOT/data-alias"
  expect_allow 'dot-dot after a directory symlink that stays outside projects' \
    "$(payload Write file_path "$TMP_ROOT/data-alias/../note.md")"
  # shellcheck disable=SC2088 # the payload carries a literal ~ for the guard to expand.
  expect_deny 'home-relative path' "$(payload Write file_path '~/projects/demo/x')" HOME="$PRIMARY"
  pass 'dot-dot, repeated slashes, directory and file symlinks, and a ~/ path cannot slip a write into projects/'
}

test_allows_writes_and_tools_outside_its_scope() {
  expect_allow 'Write in data' "$(payload Write file_path "$PRIMARY/data/note.md")"
  expect_allow 'Write in state' "$(payload Write file_path state/x.status)"
  expect_allow 'a sibling sharing the prefix' "$(payload Write file_path "$PRIMARY/projects-old/x")"
  expect_allow 'Read is not a write' "$(payload Read file_path "$PRIMARY/projects/demo/README.md")"
  expect_allow 'Bash is not a file tool' "$(jq -cn --arg cwd "$PRIMARY" '{tool_name: "Bash", cwd: $cwd, tool_input: {command: "echo hi > projects/demo/x"}}')"
  pass 'writes outside projects/, a prefix-sharing sibling, Read, and Bash are allowed'
}

test_follows_fm_home() {
  local home="$TMP_ROOT/other-home"
  mkdir -p "$home/projects/app"
  expect_deny 'FM_HOME projects' "$(payload Write file_path "$home/projects/app/x")" FM_HOME="$home"
  expect_allow 'checkout projects under another home' "$(payload Write file_path "$PRIMARY/projects/demo/x")" FM_HOME="$home"
  pass 'the guarded directory is the active home projects/, from FM_HOME'
}

test_escape_hatch_is_exactly_one() {
  local input
  input=$(payload Write file_path "$PRIMARY/projects/demo/x")
  expect_allow 'FM_ALLOW_PROJECT_WRITE=1' "$input" FM_ALLOW_PROJECT_WRITE=1
  expect_deny 'FM_ALLOW_PROJECT_WRITE=0' "$input" FM_ALLOW_PROJECT_WRITE=0
  expect_deny 'FM_ALLOW_PROJECT_WRITE empty' "$input" FM_ALLOW_PROJECT_WRITE=
  expect_deny 'FM_ALLOW_PROJECT_WRITE=true' "$input" FM_ALLOW_PROJECT_WRITE=true
  pass 'only FM_ALLOW_PROJECT_WRITE=1 allows a project write'
}

test_scope_stands_down_for_workers() {
  local wt="$TMP_ROOT/wt" sm="$TMP_ROOT/sm"
  expect_allow 'task worker' "$(payload Write file_path "$PRIMARY/projects/demo/x")" FM_TASK_ID=task-1
  fm_git_worktree "$TMP_ROOT/wt-base" "$wt" fm/project-write-test
  : > "$wt/AGENTS.md"
  install_scripts "$wt"
  mkdir -p "$wt/projects/demo"
  CHECK="$wt/bin/fm-project-write-pretool-check.sh"
  expect_allow 'linked task worktree' "$(payload Write file_path "$wt/projects/demo/x" "$wt")"
  fm_git_worktree "$TMP_ROOT/sm-base" "$sm" fm/project-write-sm
  : > "$sm/AGENTS.md"
  install_scripts "$sm"
  printf 'sm-1\n' > "$sm/.fm-secondmate-home"
  mkdir -p "$sm/projects/demo"
  CHECK="$sm/bin/fm-project-write-pretool-check.sh"
  expect_deny 'marked secondmate home' "$(payload Write file_path "$sm/projects/demo/x" "$sm")"
  CHECK="$PRIMARY/bin/fm-project-write-pretool-check.sh"
  pass 'a task worker and a linked task worktree stand down; a marked secondmate home is guarded'
}

test_fails_open_on_unusable_input() {
  local nojq="$TMP_ROOT/nojq"
  expect_allow 'empty stdin' ''
  expect_allow 'malformed JSON' '{not json'
  expect_allow 'non-object' '["Write"]'
  expect_allow 'no path' '{"tool_name":"Write","tool_input":{}}'
  expect_allow 'non-string path' '{"tool_name":"Write","tool_input":{"file_path":7}}'
  mkdir -p "$nojq"
  ln -s "$(command -v cat)" "$nojq/cat"
  expect_allow 'missing jq' "$(payload Write file_path "$PRIMARY/projects/demo/x")" PATH="$nojq"
  pass 'empty, malformed, pathless, and jq-less input fails open'
}

test_cli_contract() {
  local out code
  out=$("$BASH" "$CHECK" --help) || fail '--help should exit 0'
  case "$out" in *'FM_ALLOW_PROJECT_WRITE=1'*) ;; *) fail "--help does not describe the escape hatch: $out" ;; esac
  "$BASH" "$CHECK" --bogus </dev/null >/dev/null 2>&1
  code=$?
  [ "$code" -eq 2 ] || fail "an unknown argument should exit 2, got $code"
  pass '--help prints the contract and an unknown argument exits 2'
}

fm_test_run \
  test_denies_every_file_tool_inside_projects \
  test_denies_dot_dot_and_symlink_escapes \
  test_allows_writes_and_tools_outside_its_scope \
  test_follows_fm_home \
  test_escape_hatch_is_exactly_one \
  test_scope_stands_down_for_workers \
  test_fails_open_on_unusable_input \
  test_cli_contract
