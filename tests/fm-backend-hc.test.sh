#!/usr/bin/env bash
# tests/fm-backend-hc.test.sh - fake-hc-CLI unit tests for the herdr-core
# session-provider adapter (bin/backends/hc.sh) and its dispatcher arms in
# bin/fm-backend.sh. tests/fm-backend-hc-smoke.test.sh drives a real isolated
# hc core; this suite pins selection, identity, keys, liveness, and close
# behavior with a stub so it runs everywhere.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-backend-hc-tests)

# The stub answers `get` from <dir>/<address>.json (exit from <address>.exit,
# 3 = not_found when no file exists), `ls` from <dir>/ls.json, `run` with
# <dir>/run.json, and removes <address>.json on `rm` unless <dir>/rm-sticks
# exists. Every call is logged with its HC_SESSION and HC_SOCKET.
make_hc_fakebin() {  # <dir> -> echoes fakebin dir
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
{
  printf 'HC_SESSION=%s HC_SOCKET=%s' "${HC_SESSION:-}" "${HC_SOCKET:-}"
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$D/log"
cmd=${1:-}
last=""
for a in "$@"; do last=$a; done
case "$cmd" in
  --version) printf 'hc %s\n' "${FAKE_HC_VERSION:-0.1.14}" ;;
  server) printf '{"live":0}\n' ;;
  connect)
    IFS= read -r _req || true
    printf '{"jsonrpc":"2.0","id":1,"result":{"generation":%s}}\n' "${FAKE_HC_GENERATION:-1}"
    ;;
  ls) cat "$D/ls.json" 2>/dev/null || printf '{"terminals":[]}\n' ;;
  run) cat "$D/run.json" ;;
  get)
    [ -f "$D/$last.exit" ] && exit "$(cat "$D/$last.exit")"
    [ -f "$D/$last.json" ] || { printf '{"error":{"kind":"not_found"}}\n' >&2; exit 3; }
    cat "$D/$last.json"
    ;;
  rm) [ -e "$D/rm-sticks" ] || rm -f "$D/$last.json"; printf '{}\n' ;;
  read) cat "$D/screen.txt" 2>/dev/null || printf 'screen of %s\n' "$last" ;;
  send)
    if [ -f "$D/send.exit" ]; then
      printf '{"error":{"kind":"%s"}}\n' "$(cat "$D/send.kind" 2>/dev/null || echo blocked)" >&2
      exit "$(cat "$D/send.exit")"
    fi
    cat "$D/send.json" 2>/dev/null || printf '{"started":true,"wait":{"status":"working"}}\n'
    ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$fb/hc"
  printf '%s\n' "$fb"
}

# Each case runs in its own shell with a fresh stub directory and home.
setup_case() {  # <name> -> sets D, FB, HOMEDIR
  D="$TMP_ROOT/$1"
  mkdir -p "$D"
  FB=$(make_hc_fakebin "$D")
  HOMEDIR="$D/home"
  mkdir -p "$HOMEDIR"
}

# hc_shell <script>: run <script> in bash with the adapter sourced against the
# stub. FM_HC_BIN pins the stub so an inherited FM_HC_BIN or an installed
# herdr-core never wins; CASE_HC_BIN overrides it for binary-resolution cases,
# and CASE_PATH_PREFIX puts stub tools such as a platform `uname` first on PATH.
# HOMETAG is exported so the script can build matching labels.
hc_shell() {  # <script>
  FAKE_HC_DIR=$D PATH="${CASE_PATH_PREFIX:+$CASE_PATH_PREFIX:}$FB:$PATH" FM_HC_BIN=${CASE_HC_BIN:-$FB/hc} \
    FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    HC_SESSION=fmtest FM_HC_KEEP_TASKS=${CASE_HC_KEEP_TASKS:-0} bash -c '
      . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
      fm_backend_source hc || { echo "source failed" >&2; exit 90; }
      HOMETAG=$(fm_backend_hometag)
      '"$1"
}

# terminal_json <address> <state> <task-label> <home> <fg-name> <fg-argv0>
write_terminal() {
  jq -n --arg a "$2" --arg s "$3" --arg t "$4" --arg h "$5" --arg n "$6" --arg v "$7" '
    {address: $a, state: $s, labels: {"firstmate.task": $t, "firstmate.home": $h},
     cwd: "/start", foreground: (if $n == "" then null else {name: $n, argv: [$v], cwd: "/live", pid: 1} end)}' \
    > "$1/$2.json"
}

hometag_of() {
  FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_source hc; fm_backend_hometag'
}

# expect_refused <cmd...>: the command must exit nonzero.
expect_refused() {
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "expected a refusal from: ${*: -1}"
}

FM_TEST_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

test_hc_is_spawn_capable_and_needs_app_signals() {
  local out
  # HC_TERMINAL_ID alone is never a selection: it reaches every process an hc
  # terminal starts. This env lacks the app-terminal claim defined in
  # docs/hc-backend.md "Runtime auto-detection"; an open window is irrelevant.
  out=$(bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_validate_spawn hc && echo spawn-ok
    unset TMUX HERDR_ENV CMUX_WORKSPACE_ID TERM_PROGRAM REX_BLOCK __CFBundleIdentifier HC_TERMINAL_SOCKET
    HC_TERMINAL_ID=t7 HC_SESSION=x HERDR_APP_HOME="'"$TMP_ROOT"'/no-app-home" fm_backend_detect >/dev/null && echo detected || echo not-detected
    fm_backend_required_tools hc' 2>&1)
  assert_contains "$out" spawn-ok "hc must be spawn-capable"
  assert_contains "$out" not-detected "bare HC_TERMINAL_* markers without an app signal must not select hc"
  assert_contains "$out" "hc jq treehouse" "hc needs hc, jq and treehouse"
  pass "hc: spawn-capable, detects only on the Herdr app signals, with its tool set"
}

test_create_task_is_independent_labeled_and_refuses_duplicates() {
  local out tag
  setup_case create
  printf '{"address":"t9"}\n' > "$D/run.json"
  out=$(hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj')
  assert_equals "$out" t9 "create_task prints the new address"
  tag=$(hometag_of)
  out=$(grep $'\x1frun\x1f' "$D/log")
  assert_not_contains "$out" --keep "default task terminals must not be kept"
  for want in HC_SESSION=fmtest --no-parent --outlive-parent --no-notify $'--cwd\x1f/proj' \
    "firstmate.task=fm-a1" "firstmate.home=$tag" "herdr.space=fm-$tag" "herdr.tab=$tag-fm-a1"; do
    assert_contains "$out" "$want" "hc run must carry $want"
  done
  printf '{"terminals":[{"address":"t9"}]}\n' > "$D/ls.json"
  : > "$D/log"
  expect_refused hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj'
  assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "a live duplicate must not start a second terminal"
  pass "hc: create_task starts an independent labeled terminal and refuses a duplicate"
}

test_create_task_keeps_terminal_only_when_requested() {
  setup_case keep
  printf '{"address":"t9"}\n' > "$D/run.json"
  CASE_HC_KEEP_TASKS=1 hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /worktree /proj' \
    >/dev/null || fail "opted-in create_task must succeed"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" $'\x1f--keep\x1f' "an opted-in terminal must pass --keep to hc run"
  pass "hc: create_task passes --keep on opt-in"
}

# expected_hash <sha256-prefix> <cksum-crc-hex>: the suffix this host yields,
# the leading SHA-256 hex where shasum or sha256sum exists, else the POSIX
# cksum CRC in hex. Both constants are precomputed from the exact name.
expected_hash() {
  if command -v shasum >/dev/null 2>&1 || command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1"
  else
    printf '%s' "$2"
  fi
}

# config/hc-spaces picks the Herdr.app space: absent keeps one space per
# home, `project` gives one per home and project directory (expected hashes
# come from expected_hash on the exact directory name), FM_HC_SPACE pins
# one id over both, comments are ignored, and an unknown or doubled value
# refuses before hc run.
test_create_task_space_follows_hc_spaces() {
  local tag out demo
  setup_case spaces
  printf '{"address":"t9"}\n' > "$D/run.json"
  tag=$(hometag_of)
  demo="fm-$tag-demo-$(expected_hash 2a97516c cbe1a486)"
  mkdir -p "$HOMEDIR/config"
  printf 'project\n' > "$HOMEDIR/config/hc-spaces"
  hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt/1/demo "/x/projects/My Proj"' >/dev/null \
    || fail "a project-space create_task must succeed"
  out=$(grep $'\x1frun\x1f' "$D/log")
  assert_contains "$out" "herdr.space=fm-$tag-My-Proj-$(expected_hash 87f66ddd ac82c9c1)"$'\x1f' "project mode must name the space after the sanitized project directory plus a hash of its exact name"
  assert_contains "$out" $'--cwd\x1f/wt/1/demo' "the project argument must not change the terminal cwd"
  : > "$D/log"
  hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt/2 /x/projects/My-Proj' >/dev/null || fail "a second project-space create_task must succeed"
  out=$(grep $'\x1frun\x1f' "$D/log")
  assert_contains "$out" "herdr.space=fm-$tag-My-Proj-$(expected_hash e0b656d0 024a9a99)"$'\x1f' "names that sanitize alike must get different spaces"
  : > "$D/log"
  printf 'home\n' > "$HOMEDIR/config/hc-spaces"
  hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo' >/dev/null || fail "home mode must succeed"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" "herdr.space=fm-$tag"$'\x1f' "home mode keeps the one home space"
  : > "$D/log"
  printf 'project\n' > "$HOMEDIR/config/hc-spaces"
  FM_HC_SPACE=pinned hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo' >/dev/null || fail "a pinned space must succeed"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" "herdr.space=pinned"$'\x1f' "FM_HC_SPACE must win over config/hc-spaces"
  : > "$D/log"
  printf '# group by project\n\n  project  # one space each\n' > "$HOMEDIR/config/hc-spaces"
  hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo' >/dev/null || fail "a commented value must succeed"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" "herdr.space=$demo"$'\x1f' "comments, blank lines, and surrounding whitespace must be ignored"
  : > "$D/log"
  printf 'per-project\n' > "$HOMEDIR/config/hc-spaces"
  expect_refused hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo'
  assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "an unknown config/hc-spaces value must not start a terminal"
  printf 'home\nproject\n' > "$HOMEDIR/config/hc-spaces"
  expect_refused hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo'
  assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "two config/hc-spaces values must not start a terminal"
  pass "hc: config/hc-spaces selects one space per home or per project, FM_HC_SPACE pins it, and a bad value refuses"
}

# make_platform_fakebin <dir>: a `uname` that reports FAKE_UNAME (or fails
# when FAKE_UNAME_FAIL is set) and a `cygpath` that logs its arguments and,
# per FAKE_CYGPATH (ok|fail|empty), prints a Windows bash path, fails, or
# prints nothing. Prepended to PATH, it stands in for the host platform.
make_platform_fakebin() {  # <dir> -> echoes fakebin dir
  local pb="$1/platformbin"
  mkdir -p "$pb"
  cat > "$pb/uname" <<'SH'
#!/usr/bin/env bash
[ -z "${FAKE_UNAME_FAIL:-}" ] || exit 1
printf '%s\n' "${FAKE_UNAME:?}"
SH
  cat > "$pb/cygpath" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_HC_DIR:?}/cygpath.log"
case "${FAKE_CYGPATH:-ok}" in
  ok) printf '%s\n' 'C:\Git\usr\bin\bash.exe' ;;
  empty) : ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$pb/uname" "$pb/cygpath"
  printf '%s\n' "$pb"
}

# expected_run_line <hometag> [program...]: the exact logged `hc run` call for
# task fm-a1 in /proj, with any program appended after the labels.
expected_run_line() {  # <hometag> [program...]
  local tag=$1 a
  shift
  printf 'HC_SESSION=fmtest HC_SOCKET='
  for a in run --bg --json --no-parent --outlive-parent --no-notify --cwd /proj \
    --label firstmate.task=fm-a1 --label "firstmate.home=$tag" \
    --label "herdr.space=fm-$tag" --label "herdr.tab=$tag-fm-a1" "$@"; do
    printf '\x1f%s' "$a"
  done
  printf '\n'
}

# Workers must start in the shell fm-spawn types into: on a native-Windows bash
# (uname MINGW*, MSYS*, CYGWIN*) hc run gets Git Bash as a login shell, while
# every other platform keeps hc's default shell with unchanged arguments.
test_create_task_shell_follows_the_host_platform() {
  local tag pb os want out
  setup_case platform
  printf '{"address":"t9"}\n' > "$D/run.json"
  pb=$(make_platform_fakebin "$D")
  tag=$(hometag_of)
  for os in MINGW64_NT-10.0-26100 MINGW32_NT-10.0 MSYS_NT-10.0-26100 CYGWIN_NT-10.0-26100 \
    Linux Darwin FreeBSD; do
    : > "$D/log"
    rm -f "$D/cygpath.log"
    case "$os" in
      MINGW*|MSYS*|CYGWIN*) want=$(expected_run_line "$tag" 'C:\Git\usr\bin\bash.exe' -l) ;;
      *) want=$(expected_run_line "$tag") ;;
    esac
    out=$(FAKE_UNAME=$os CASE_PATH_PREFIX=$pb hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj')
    assert_equals t9 "$out" "create_task on $os prints the new address"
    assert_equals "$want" "$(grep $'\x1frun\x1f' "$D/log")" "hc run arguments on $os"
    case "$os" in
      MINGW*|MSYS*|CYGWIN*)
        assert_equals "-w /usr/bin/bash" "$(cat "$D/cygpath.log")" "$os resolves Git Bash as a Windows path" ;;
      *) [ ! -e "$D/cygpath.log" ] || fail "$os must not consult cygpath" ;;
    esac
  done
  : > "$D/log"
  out=$(FAKE_UNAME_FAIL=1 CASE_PATH_PREFIX=$pb hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj')
  assert_equals t9 "$out" "create_task without a readable platform prints the new address"
  assert_equals "$(expected_run_line "$tag")" "$(grep $'\x1frun\x1f' "$D/log")" \
    "an unreadable platform keeps hc's default shell"
  pass "hc: create_task starts Git Bash on native-Windows bash and the default shell elsewhere"
}

# A Windows host whose Git Bash path cannot be resolved must refuse before any
# hc call instead of starting hc's default shell or an empty program.
test_create_task_refuses_an_unresolved_git_bash() {
  local pb mode err rc
  setup_case nobash
  printf '{"address":"t9"}\n' > "$D/run.json"
  pb=$(make_platform_fakebin "$D")
  for mode in fail empty; do
    : > "$D/log"
    rc=0
    err=$(FAKE_UNAME=MINGW64_NT-10.0 FAKE_CYGPATH=$mode CASE_PATH_PREFIX=$pb \
      hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj' 2>&1 >/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || fail "an unresolved Git Bash ($mode) must refuse"
    assert_contains "$err" "Git Bash" "the refusal ($mode) names Git Bash"
    assert_equals "" "$(cat "$D/log")" "an unresolved Git Bash ($mode) must not reach hc"
  done
  pass "hc: create_task refuses when Git Bash cannot be resolved on Windows"
}

test_control_interrupt_delivers_the_harness_keys() {
  local tag out rc=0 id=hcint1
  setup_case interrupt
  tag=$(hometag_of)
  write_terminal "$D" t2 live "fm-$id" "$tag" 2.1.312 claude
  mkdir -p "$HOMEDIR/state" "$HOMEDIR/data"
  printf 'window=fmtest:t2\nendpoint_task_id=%s\nworktree=%s\nproject=%s\nharness=claude\nkind=scout\nbackend=hc\nhc_session=fmtest\nhc_terminal=t2\n' \
    "$id" "$D" "$D" > "$HOMEDIR/state/$id.meta"
  out=$(FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    FM_STATE_OVERRIDE="$HOMEDIR/state" FM_DATA_OVERRIDE="$HOMEDIR/data" FM_CONTROL_POLL=0.05 \
    "$FM_TEST_ROOT/bin/fm-control.sh" "$id" interrupt 2>&1) || rc=$?
  expect_code 0 "$rc" "interrupt on an hc task should succeed"$'\n'"$out"
  assert_contains "$(grep $'\x1fkeys\x1f' "$D/log")" $'keys\x1f--json\x1ft2\x1f--\x1fesc' "interrupt must press Escape on the recorded terminal"
  pass "hc: fm-control interrupt delivers the harness's interrupt key"
}

test_foreign_or_unlabeled_terminal_gets_no_input_and_no_close() {
  local tag
  setup_case foreign
  tag=$(hometag_of)
  write_terminal "$D" t3 live fm-other "$tag" zsh /bin/zsh
  write_terminal "$D" t4 live fm-a1 other-home zsh /bin/zsh
  write_terminal "$D" t5 live "" "" zsh /bin/zsh
  expect_refused hc_shell 'fm_backend_send_key hc fmtest:t3 Enter fm-a1'
  expect_refused hc_shell 'fm_backend_send_key hc fmtest:t4 Enter fm-a1'
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t5'
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t4'
  assert_not_contains "$(cat "$D/log")" $'\x1fkeys\x1f' "no key may reach a foreign terminal"
  assert_not_contains "$(cat "$D/log")" $'\x1fkill\x1f' "no foreign terminal may be closed"
  pass "hc: another task's, another home's, or an unlabeled terminal gets no input and no close"
}

test_invalid_session_never_reaches_hc() {
  setup_case session
  expect_refused hc_shell 'fm_backend_hc_cli "" ls'
  expect_refused hc_shell 'fm_backend_send_key hc :t2 Enter'
  assert_equals "$(cat "$D/log" 2>/dev/null)" "" "an empty or malformed session must not call hc"
  pass "hc: an empty session never falls through to the ambient core"
}

# hc 0.1.14 lets an exported HC_SOCKET win over HC_SESSION, so an inherited one
# would send every call to another core.
test_inherited_socket_never_overrides_the_session() {
  setup_case socket
  HC_SOCKET=/elsewhere/other.sock hc_shell 'fm_backend_hc_cli fmtest ls' >/dev/null
  assert_contains "$(cat "$D/log")" "HC_SESSION=fmtest HC_SOCKET="$'\x1f'"ls" "hc must run with HC_SOCKET unset"
  pass "hc: an inherited HC_SOCKET never overrides the session pin"
}

test_agent_state_classifies_foreground_and_absence() {
  local tag out
  setup_case state
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" 2.1.312 claude
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  write_terminal "$D" t3 finished fm-a1 "$tag" "" ""
  write_terminal "$D" t4 live fm-a1 "$tag" node node
  write_terminal "$D" t5 live fm-a1 "$tag" "" ""
  printf '1\n' > "$D/t6.exit"
  # shellcheck disable=SC2016 # the inner shell expands it
  out=$(hc_shell 'for a in t1 t2 t3 t4 t5 t6 t7; do printf "%s=%s " $a "$(fm_backend_agent_state hc fmtest:$a)"; done')
  assert_equals "$out" "t1=alive t2=dead t3=missing t4=ambiguous t5=unreadable t6=unreadable t7=missing " \
    "agent_state over claude, shell, finished, other, no foreground, core error, not found"
  pass "hc: agent_state maps foreground, finished, not_found and core errors onto the shared vocabulary"
}

test_agent_state_reads_a_shell_wrappers_group() {
  local tag out wrapper
  setup_case wrapper
  tag=$(hometag_of)
  # A shell wrapper in its own process group, waiting on a harness child.
  set -m
  bash -c '(exec -a claude sleep 30); :' &
  wrapper=$!
  set +m
  write_terminal "$D" t9 live fm-a1 "$tag" bash bash
  jq --argjson p "$wrapper" '.foreground.pid = $p' "$D/t9.json" > "$D/t9.tmp" && mv "$D/t9.tmp" "$D/t9.json"
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -g "$wrapper" -f '^claude' >/dev/null && break; sleep 0.1; done
  out=$(hc_shell 'fm_backend_agent_state hc fmtest:t9')
  kill -- "-$wrapper" 2>/dev/null || true
  wait "$wrapper" 2>/dev/null || true
  assert_equals "$out" alive "a shell wrapper running a harness child is alive"
  pass "hc: agent_state reads a shell wrapper's process group before calling it dead"
}

test_kill_proves_the_terminal_is_gone() {
  local tag
  setup_case kill
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  hc_shell 'fm_backend_kill hc fmtest:t1' || fail "closing a live own terminal must succeed"
  assert_contains "$(cat "$D/log")" $'\x1fkill\x1f--json\x1ft1' "kill must end the program"
  assert_contains "$(cat "$D/log")" $'\x1frm\x1f--json\x1ft1' "kill must remove the terminal"
  hc_shell 'fm_backend_kill hc fmtest:t1' || fail "an already-gone terminal is a silent success"
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  touch "$D/rm-sticks"
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t2'
  pass "hc: kill ends and removes the terminal and refuses when it survives"
}

test_kill_refuses_another_tasks_terminal() {
  local tag
  setup_case kill-label
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-other "$tag" zsh /bin/zsh
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t1 "" fm-a1'
  [ -f "$D/t1.json" ] || fail "another task's terminal must stay alive"
  assert_not_contains "$(cat "$D/log")" $'\x1fkill\x1f' "another task's terminal must not be closed"
  hc_shell 'fm_backend_kill hc fmtest:t2 "" fm-a1' || fail "closing the task's own labeled terminal must succeed"
  [ ! -f "$D/t2.json" ] || fail "the task's own terminal must be removed"
  pass "hc: teardown's expected label refuses another task's terminal and closes the matching one"
}

test_capture_and_current_path_read_the_recorded_terminal() {
  local tag out
  setup_case read
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  out=$(hc_shell 'fm_backend_capture hc fmtest:t1 40 fm-a1; fm_backend_visible_capture hc fmtest:t1 fm-a1; fm_backend_hc_current_path fmtest:t1 fm-a1')
  assert_contains "$out" "screen of t1" "capture reads the recorded terminal"
  assert_contains "$out" "/live" "current_path prefers the foreground cwd"
  assert_contains "$(cat "$D/log")" $'read\x1f--lines\x1f40\x1ft1' "capture asks for the requested history"
  assert_contains "$(cat "$D/log")" $'read\x1f--lines\x1f0\x1ft1' "visible capture reads the screen only"
  pass "hc: capture, visible capture, and current path read the recorded terminal"
}

test_endpoint_validation_binds_hc_meta() {
  local meta out
  setup_case meta
  meta="$D/a1.meta"
  printf 'window=fmtest:t4\nendpoint_task_id=a1\nworktree=/wt\nproject=/p\nbackend=hc\nhc_session=fmtest\nhc_terminal=t4\n' > "$meta"
  out=$(bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "'"$meta"'" a1 && echo "$FM_BACKEND_VALIDATED_BACKEND $FM_BACKEND_VALIDATED_TARGET"')
  assert_equals "$out" "hc fmtest:t4" "a consistent hc record validates to its target"
  printf 'window=fmtest:t5\nendpoint_task_id=a1\nworktree=/wt\nproject=/p\nbackend=hc\nhc_session=fmtest\nhc_terminal=t4\n' > "$meta"
  expect_refused bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "'"$meta"'" a1 2>/dev/null'
  pass "hc: endpoint validation requires window to equal hc_session:hc_terminal"
}

test_container_ensure_gates_binary_version_and_generation() {
  local out
  setup_case gate
  out=$(hc_shell 'fm_backend_hc_container_ensure')
  assert_equals "$out" fmtest "container_ensure prints the session after every gate passes"
  : > "$D/log"
  FAKE_HC_VERSION=0.1.9 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  FAKE_HC_VERSION=bogus expect_refused hc_shell 'fm_backend_hc_container_ensure'
  CASE_HC_KEEP_TASKS=1 FAKE_HC_VERSION=0.1.14 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  CASE_HC_KEEP_TASKS=1 FAKE_HC_VERSION=0.1.15 hc_shell 'fm_backend_hc_container_ensure' >/dev/null \
    || fail "hc 0.1.15 must accept kept tasks"
  FAKE_HC_GENERATION=2 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  FAKE_HC_GENERATION=1 hc_shell 'fm_backend_hc_container_ensure' >/dev/null \
    || fail "generation 1 must be accepted"
  assert_contains "$(cat "$D/log")" $'\x1fconnect\x1f' "container_ensure must run the hello handshake"
  pass "hc: container_ensure refuses a misnamed, old, or wrong-generation binary"
}

test_send_text_submit_confirms_through_send_wait() {
  local tag out log
  setup_case submit
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" empty "a started turn confirms the submit"
  log=$(grep $'\x1fsend\x1f' "$D/log")
  assert_contains "$log" $'--wait\x1f--timeout\x1f' "submit must confirm through send --wait"
  assert_contains "$log" $'\x1f--\x1fdeploy now' "the text must arrive after the -- delimiter"
  printf '9\n' > "$D/send.exit"
  printf 'blocked\n' > "$D/send.kind"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1' 2>&1)
  assert_contains "$out" unknown "a blocked terminal is unknown, never forced"
  assert_contains "$out" blocked "the refusal must name the blocked cause"
  printf '11\n' > "$D/send.exit"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" send-failed "a finished terminal is send-failed"
  printf '3\n' > "$D/send.exit"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" send-failed "a missing terminal is send-failed"
  rm -f "$D/send.exit" "$D/send.kind"
  printf '{"started":null,"wait":{"status":"idle","timed_out":true}}\n' > "$D/send.json"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" unknown "a silent program falls back to the composer screen, which cannot prove empty on a plain pane"
  # Recorded from real hc 0.1.14: a send to a terminal already `working` that
  # starts no turn still answers started:true with a still-working wait.
  printf '{"started":true,"status":"working","turn":0,"wait":{"ended":false,"reason":"timeout","status":"working","turn":0}}\n' > "$D/send.json"
  printf 'transcript\n────────────────────────\n❯ deploy now\n────────────────────────\n' > "$D/screen.txt"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 1 0.1 0 fm-a1')
  assert_equals "$out" unknown "text still in the composer of an already working terminal is not confirmed"
  printf 'transcript\n────────────────────────\n❯\xc2\xa0\n────────────────────────\n  bypass permissions\n' > "$D/screen.txt"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 1 0.1 0 fm-a1')
  assert_equals "$out" empty "an emptied composer proves the submit on an already working terminal"
  pass "hc: send_text_submit proves the turn through send --wait and never forces a blocked terminal"
}

test_send_delimiters_and_binary_socket_pins() {
  local tag out
  setup_case pins
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  hc_shell 'fm_backend_hc_send_text_line fmtest:t1 "-rf / --force" fm-a1' \
    || fail "send_text_line must accept flag-looking text"
  assert_contains "$(cat "$D/log")" $'send\x1f--json\x1ft1\x1f--\x1f-rf / --force' \
    "flag-looking text must arrive after the -- delimiter"
  out=$(FM_HC_SOCKET=/tmp/pinned.sock hc_shell 'fm_backend_hc_cli fmtest ls'; cat "$D/log")
  assert_contains "$out" "HC_SOCKET=/tmp/pinned.sock" "FM_HC_SOCKET must pin the socket for the call"
  CASE_HC_BIN=/nonexistent/hc expect_refused hc_shell 'fm_backend_hc_cli fmtest ls'
  mkdir -p "$D/pinned"
  cp "$FB/hc" "$D/pinned/hc"
  out=$(CASE_HC_BIN="$D/pinned/hc" hc_shell 'fm_backend_hc_bin')
  assert_equals "$out" "$D/pinned/hc" "FM_HC_BIN must win over an hc on PATH"
  pass "hc: send text is -- delimited, and FM_HC_BIN/FM_HC_SOCKET pin the call"
}

test_required_tool_check_uses_the_adapter_resolver() {
  local out
  setup_case tools
  mkdir -p "$D/core-only" "$D/none"
  cp "$FB/hc" "$D/core-only/herdr-core"
  out=$(env -u FM_HC_BIN PATH="$D/core-only:/usr/bin:/bin" "$BASH" -c '
    . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_required_tool_available hc hc && echo core-only-ok' 2>&1)
  assert_contains "$out" core-only-ok "a herdr-core-only install must satisfy the hc tool check"
  out=$(FM_HC_BIN="$FB/hc" PATH="$D/none:/usr/bin:/bin" "$BASH" -c '
    . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_required_tool_available hc hc && echo pinned-ok' 2>&1)
  assert_contains "$out" pinned-ok "an FM_HC_BIN-only install must satisfy the hc tool check"
  out=$(FM_HC_BIN=/nonexistent/hc PATH="$FB:/usr/bin:/bin" "$BASH" -c '
    . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_required_tool_available hc hc && echo found || echo missing' 2>&1)
  assert_contains "$out" missing "an unusable FM_HC_BIN must report hc missing even with hc on PATH"
  pass "hc: the bootstrap tool check resolves hc exactly as the adapter does"
}

test_relaunch_scopes_unreadable_processes() {
  [ "$(uname -s)" = Linux ] || return 0
  python3 - "$FM_TEST_ROOT/bin/fm-hc-relaunch.py" <<'PY' || fail "hc relaunch misclassified an unreadable process"
import atexit
import contextlib
import errno
import io
import json
import os
import runpy
import subprocess
import shutil
import sys
import tempfile
from pathlib import Path
from unittest.mock import MagicMock, patch

probe = sys.argv[1]
uid = os.geteuid()
terminal, worker, parent = 200, 300, 400
socket_path = "/fixture/core.sock"
inbox = "/fixture/test.inbox"
worktree = "/fixture/slots/my task"
markers = b"HC_TERMINAL_ID=t1\0HC_TERMINAL_SOCKET=/fixture/core.sock\0"
idle = dict(address="t1", state="live", pid=terminal, foreground={"pid": terminal},
            labels={"firstmate.task": "fm-test", "firstmate.home": "fixture"})
finished = dict(idle, state="finished", foreground=None, finished_ms=1)

# The slot binds the checkout from a separate host filesystem and has its own root.
root_mount = b"20 1 8:1 / / rw - ext4 /dev/root rw\n"
checkout_fs = b"23 20 8:2 /projects /fixture/slots rw - ext4 /dev/work rw\n"
container_root = b"40 1 0:42 / / rw - overlay overlay rw\n"
checkout_bind = rb"41 40 8:2 /projects/my\040task /workspaces/task rw - ext4 /dev/work rw" + b"\n"


def verdict(record=idle, *, parent_pid=1, session=worker,
            mounts=root_mount + checkout_fs, environment=None, recorded_worktree=worktree,
            worker_uid=uid, probe_socket=socket_path, terminal_markers=markers):
    rows = f"0 1 0 S\n{uid} {os.getpid()} 1 S\n{worker_uid} {worker} {parent} S\n{uid} {parent} {parent_pid} S\n"
    if record["state"] == "live":
        rows += f"{uid} {terminal} 1 S\n"

    def read_proc(path):
        if path == Path(f"/proc/{worker}/environ"):
            if environment is None:
                raise PermissionError(errno.EACCES, os.strerror(errno.EACCES))
            return environment
        if path == Path(f"/proc/{worker}/stat"):
            return f"{worker} (sshd-session) S {parent}".encode()
        if path == Path("/proc/self/mountinfo"):
            return root_mount + checkout_fs
        if path == Path(f"/proc/{worker}/mountinfo"):
            if mounts is None:
                raise PermissionError(errno.EACCES, os.strerror(errno.EACCES))
            return mounts
        if path == Path(f"/proc/{terminal}/environ"):
            return terminal_markers
        if path == Path(f"/proc/{terminal}/cmdline"):
            return b"/bin/sh\0"
        return b""

    replies = [{"id": 1, "result": {"generation": 1}}, {"id": 2, "result": record}]
    client = MagicMock()
    client.__enter__.return_value = client
    client.makefile.return_value = io.BytesIO(b"".join(json.dumps(r).encode() + b"\n" for r in replies))
    args = [probe, probe_socket, "t1", "fixture", "test", inbox, "probe", recorded_worktree, "0"]
    stdout = io.StringIO()
    with patch.object(sys, "argv", args), patch.object(subprocess, "check_output", return_value=rows.encode()), \
         patch("socket.socket", return_value=client), patch.object(Path, "read_bytes", read_proc), \
         patch.object(os, "getsid", side_effect=lambda pid: session if pid == worker else pid), \
         patch.object(os, "getpgid", return_value=terminal), patch.object(os, "readlink", return_value=b"/bin/sh"), \
         contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(io.StringIO()):
        runpy.run_path(probe, run_name="__main__")
    return stdout.getvalue().strip()


# The core's socket reached through a symlink is the same core.
sockets = tempfile.mkdtemp()
atexit.register(shutil.rmtree, sockets, True)
real_socket, alias_socket = os.path.join(sockets, "core.sock"), os.path.join(sockets, "alias.sock")
Path(real_socket).touch()
os.symlink(real_socket, alias_socket)
real_markers = b"HC_TERMINAL_ID=t1\0HC_TERMINAL_SOCKET=" + real_socket.encode() + b"\0"
via_alias = dict(probe_socket=alias_socket, terminal_markers=real_markers)

for record, ready in ((idle, "idle"), (finished, "finished")):
    for reason, expected, params in (
        ("unreadable SSH client outside the task tree and slot", ready, {}),
        ("unreadable process in another slot", ready,
         dict(mounts=container_root + checkout_bind.replace(rb"my\040task", b"another-task"))),
        ("unreadable process in the task slot", "unreadable", dict(mounts=container_root + checkout_bind)),
        ("unreadable foreign-UID process in the task slot", "unreadable",
         dict(worker_uid=uid + 1, mounts=container_root + checkout_bind)),
        ("unreadable foreign-UID host process", ready, dict(worker_uid=uid + 1)),
        ("foreign-UID process with unavailable mounts", ready, dict(worker_uid=uid + 1, mounts=None)),
        ("unreadable process in the task terminal session", "occupied", dict(session=terminal)),
        ("unreadable task subprocess in a new session", "occupied", dict(parent_pid=terminal)),
        ("detached process with the task's exact inbox", "occupied", dict(environment=b"FM_TASK_INBOX=" + inbox.encode())),
        ("detached process with a matching terminal and core socket", "occupied", dict(environment=markers)),
        ("same task ID in another home", ready, dict(environment=b"FM_TASK_INBOX=/another/test.inbox")),
        ("detached worker identified by exact task ID and slot", "occupied",
         dict(environment=b"FM_TASK_ID=test", mounts=container_root + checkout_bind)),
        ("same task ID in another slot", ready,
         dict(environment=b"FM_TASK_ID=test",
              mounts=container_root + checkout_bind.replace(rb"my\040task", b"another-task"))),
        ("same task ID on the host", ready, dict(environment=b"FM_TASK_ID=test")),
        ("different task ID in the same slot", ready,
         dict(environment=b"FM_TASK_ID=another", mounts=container_root + checkout_bind)),
        ("same terminal address on another core", ready,
         dict(environment=markers.replace(b"/fixture/core.sock", b"/another/core.sock"))),
        ("host without a recorded slot", ready, dict(recorded_worktree="")),
        ("relaunch reaching the core through a socket symlink", ready, via_alias),
        ("detached process naming the core's real socket path while relaunch uses a symlink", "occupied",
         dict(via_alias, environment=real_markers)),
    ):
        actual = verdict(record, **params)
        if actual != expected:
            raise SystemExit(f'{record["state"]}: {reason}: expected {expected}, got {actual}')
PY
  pass "hc: relaunch refuses surviving task processes and ignores unreadable processes outside the task"

}

test_relaunch_accepts_only_posix_shells_and_keeps_reply_time() {
  [ "$(uname -s)" = Linux ] || return 0
  python3 - "$FM_TEST_ROOT/bin/fm-hc-relaunch.py" <<'PY' || fail "hc relaunch accepted a non-POSIX shell or sent input it could not confirm"
import atexit
import contextlib
import io
import json
import os
import runpy
import struct
import subprocess
import shutil
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import MagicMock, patch

probe = sys.argv[1]
uid = os.geteuid()
terminal, channel = 200, 5
socket_path = "/fixture/core.sock"
markers = b"HC_TERMINAL_ID=t1\0HC_TERMINAL_SOCKET=/fixture/core.sock\0"
record = dict(address="t1", state="live", pid=terminal, foreground={"pid": terminal}, keep=False,
              cols=80, rows=24, labels={"firstmate.task": "fm-test", "firstmate.home": "fixture"})
frame = struct.Struct("<IBI")
line = b"echo launched"


def framed(number, result):
    payload = json.dumps({"id": number, "result": result}).encode()
    return frame.pack(0, 0, len(payload)) + payload


def run(shell, *, submit=False, scan_seconds=0, exe=None, probe_socket=socket_path, shell_markers=markers):
    clock = [0.0]

    def ps(cmd, **_):
        # Each process scan costs scan_seconds of the helper's 15-second budget.
        clock[0] += scan_seconds
        return f"{uid} {os.getpid()} 1 S\n{uid} {terminal} 1 S\n".encode()

    def read_proc(path):
        if path == Path(f"/proc/{terminal}/environ"):
            return shell_markers
        if path == Path(f"/proc/{terminal}/cmdline"):
            return os.path.basename(shell).encode() + b"\0"
        return b""

    replies = json.dumps({"id": 1, "result": {"generation": 1}}).encode() + b"\n"
    if submit:
        replies += framed(2, record) + framed(3, {"terminal": record, "channel": channel})
        replies += frame.pack(channel, 2, 0)
    else:
        replies += json.dumps({"id": 2, "result": record}).encode() + b"\n"
    client = MagicMock()
    client.__enter__.return_value = client
    client.makefile.return_value = io.BytesIO(replies)
    args = [probe, probe_socket, "t1", "fixture", "test", "/fixture/test.inbox",
            "submit" if submit else "probe", "", "0"]
    stdout = io.StringIO()
    with patch.object(sys, "argv", args), patch.object(sys, "stdin", io.TextIOWrapper(io.BytesIO(line))), \
         patch.object(subprocess, "check_output", side_effect=ps), patch.object(time, "monotonic", lambda: clock[0]), \
         patch("socket.socket", return_value=client), patch.object(Path, "read_bytes", read_proc), \
         patch.object(os, "getsid", side_effect=lambda pid: pid), patch.object(os, "getpgid", side_effect=lambda pid: pid), \
         patch.object(os, "readlink", return_value=(exe or shell).encode()), \
         contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(io.StringIO()):
        runpy.run_path(probe, run_name="__main__")
    sent = b"".join(call.args[0] for call in client.sendall.call_args_list)
    return stdout.getvalue().strip(), frame.pack(channel, 0, 0)[:5] in sent and line in sent


for shell in ("/bin/sh", "/usr/bin/bash", "/usr/bin/zsh"):
    verdict = run(shell)[0]
    if verdict != "idle":
        raise SystemExit(f"POSIX shell {shell}: expected idle, got {verdict}")
for shell in ("/bin/csh", "/usr/bin/tcsh", "/usr/bin/fish"):
    verdict = run(shell)[0]
    if verdict != "occupied":
        raise SystemExit(f"non-POSIX shell {shell}: expected occupied, got {verdict}")
# A package upgrade leaves the running shell's executable reading "<path> (deleted)".
verdict = run("/usr/bin/bash", exe="/usr/bin/bash (deleted)")[0]
if verdict != "idle":
    raise SystemExit(f"upgraded bash: expected idle, got {verdict}")
for exe in ("/usr/bin/fish (deleted)", "/usr/bin/bash(deleted)"):
    verdict = run("/usr/bin/bash", exe=exe)[0]
    if verdict != "occupied":
        raise SystemExit(f"executable {exe}: expected occupied, got {verdict}")
# The shell names the core's real socket path while relaunch reaches it through a symlink.
sockets = tempfile.mkdtemp()
atexit.register(shutil.rmtree, sockets, True)
real_socket, alias_socket, other_socket = (os.path.join(sockets, name) for name in ("core.sock", "alias.sock", "other.sock"))
Path(real_socket).touch()
Path(other_socket).touch()
os.symlink(real_socket, alias_socket)
real_markers = b"HC_TERMINAL_ID=t1\0HC_TERMINAL_SOCKET=" + real_socket.encode() + b"\0"
verdict = run("/bin/sh", probe_socket=alias_socket, shell_markers=real_markers)[0]
if verdict != "idle":
    raise SystemExit(f"socket alias: expected idle, got {verdict}")
verdict = run("/bin/sh", probe_socket=other_socket, shell_markers=real_markers)[0]
if verdict != "unreadable":
    raise SystemExit(f"another socket: expected unreadable, got {verdict}")

verdict, sent = run("/bin/sh", submit=True)
if (verdict, sent) != ("submitted", True):
    raise SystemExit(f"timely submit: expected the line to be submitted, got {verdict} (sent={sent})")
# Two scans of eight seconds leave less than the reply reserve of the budget.
verdict, sent = run("/bin/sh", submit=True, scan_seconds=8)
if (verdict, sent) != ("unreadable", False):
    raise SystemExit(f"late submit: expected unreadable with no launch input, got {verdict} (sent={sent})")
PY
  pass "hc: relaunch accepts only POSIX shells and sends no launch line it lacks time to confirm"
}

test_relaunch_input_replaces_a_shell_draft() {
  [ "$(uname -s)" = Linux ] || return 0
  command -v bash >/dev/null 2>&1 || { echo "skip: bash not found"; return 0; }
  local dir
  dir=$(mktemp -d "$TMP_ROOT/draft.XXXXXX")
  python3 - "$FM_TEST_ROOT/bin/fm-hc-relaunch.py" "$dir" "$(command -v bash)" <<'PY' || fail "hc relaunch input ran with a shell draft"
# A fake core relays the attach channel into a real interactive Bash, so the
# helper's own process checks and input bytes meet a real line editor.
import json
import os
import pty
import select
import socket
import struct
import subprocess
import sys
import threading
import time

probe, scratch, bash = sys.argv[1:]
sock_path = os.path.join(scratch, "core.sock")
log = os.path.join(scratch, "ran")
frame = struct.Struct("<IBI")
pid, master = pty.fork()
if pid == 0:
    os.chdir(scratch)
    os.execve(bash, ["bash", "-i"], {"PATH": os.environ["PATH"], "HOME": scratch, "INPUTRC": "/dev/null",
                                     "TERM": "xterm", "PS1": "$ ", "HC_TERMINAL_ID": "t1",
                                     "HC_TERMINAL_SOCKET": sock_path})


def drain(seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if select.select([master], [], [], 0.05)[0]:
            try:
                os.read(master, 65536)
            except OSError:
                return


def wait_for(condition, seconds=10):
    end = time.monotonic() + seconds
    while time.monotonic() < end and not condition():
        drain(0.1)
    return condition()


record = dict(address="t1", state="live", pid=pid, foreground={"pid": pid}, keep=False, cols=80, rows=24,
              labels={"firstmate.task": "fm-test", "firstmate.home": "fixture"})


def serve(server):
    conn, _ = server.accept()
    stream = conn.makefile("rb")
    stream.readline()
    conn.sendall(json.dumps({"id": 1, "result": {"generation": 1}}).encode() + b"\n")
    while True:
        header = stream.read(frame.size)
        if len(header) < frame.size:
            return
        channel, kind, size = frame.unpack(header)
        payload = stream.read(size)
        if channel == 7:
            if kind == 2:
                conn.sendall(frame.pack(7, 2, 0))
                return
            os.write(master, payload)
            continue
        request = json.loads(payload)
        result = record if request["method"] == "terminal.get" else {"terminal": record, "channel": 7}
        reply = json.dumps({"id": request["id"], "result": result}).encode()
        conn.sendall(frame.pack(0, 0, len(reply)) + reply)


try:
    drain(1)
    # The operator typed a draft and moved the cursor back to the line start.
    os.write(master, b" ; echo draft >> ran\x01")
    drain(0.5)
    server = socket.socket(socket.AF_UNIX)
    server.bind(sock_path)
    server.listen(1)
    threading.Thread(target=serve, args=(server,), daemon=True).start()
    result = subprocess.run(
        [sys.executable, probe, sock_path, "t1", "fixture", "test", os.path.join(scratch, "test.inbox"),
         "submit", "", "0"], input=b"echo launched >> ran", capture_output=True, timeout=30)
    verdict = result.stdout.decode().strip()
    if verdict != "submitted":
        raise SystemExit(f"expected submitted, got {verdict}: {result.stderr.decode()}")
    if not wait_for(lambda: os.path.exists(log)):
        raise SystemExit("the submitted line never ran")
    drain(0.5)
    with open(log) as ran:
        executed = ran.read()
    if executed != "launched\n":
        raise SystemExit(f"the shell ran {executed!r}, not only the launch line")
finally:
    os.kill(pid, 9)
    os.waitpid(pid, 0)
PY
  pass "hc: relaunch input replaces a Bash draft even with the cursor at the line start"
}

fm_test_run \
  test_hc_is_spawn_capable_and_needs_app_signals \
  test_required_tool_check_uses_the_adapter_resolver \
  test_create_task_is_independent_labeled_and_refuses_duplicates \
  test_create_task_keeps_terminal_only_when_requested \
  test_create_task_space_follows_hc_spaces \
  test_create_task_shell_follows_the_host_platform \
  test_create_task_refuses_an_unresolved_git_bash \
  test_control_interrupt_delivers_the_harness_keys \
  test_foreign_or_unlabeled_terminal_gets_no_input_and_no_close \
  test_invalid_session_never_reaches_hc \
  test_inherited_socket_never_overrides_the_session \
  test_agent_state_classifies_foreground_and_absence \
  test_agent_state_reads_a_shell_wrappers_group \
  test_kill_proves_the_terminal_is_gone \
  test_kill_refuses_another_tasks_terminal \
  test_capture_and_current_path_read_the_recorded_terminal \
  test_endpoint_validation_binds_hc_meta \
  test_container_ensure_gates_binary_version_and_generation \
  test_send_text_submit_confirms_through_send_wait \
  test_send_delimiters_and_binary_socket_pins \
  test_relaunch_scopes_unreadable_processes \
  test_relaunch_accepts_only_posix_shells_and_keeps_reply_time \
  test_relaunch_input_replaces_a_shell_draft
