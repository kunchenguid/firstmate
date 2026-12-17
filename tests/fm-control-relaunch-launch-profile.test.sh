#!/usr/bin/env bash
# fm-control.sh relaunch: launch-profile behavior (config/crew-launch-profile).
# Split out of fm-control-relaunch.test.sh; same hermetic tmux stub.
#      reports the concrete state, and preserves the work.
#   6. fm-spawn --relaunch refuses on its own: a live agent, a contradicting
#      flag, an extra positional, or a backend that cannot prove the previous
#      agent exited.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-pr-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-trace-context-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-tasks-axi-lib.sh"
# shellcheck source=tests/rex-fake-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/rex-fake-fixture.sh"

CONTROL="$ROOT/bin/fm-control.sh"
# fm_test_tmproot's own cleanup trap fires when its command substitution exits,
# so recreate the root before resolving it and clean it up from this file's trap.
TMP_ROOT=$(fm_test_tmproot fm-control-relaunch)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
TASK_TMPS=()

relaunch_cleanup() {
  local d
  for d in "${TASK_TMPS[@]:-}"; do
    [ -n "$d" ] && fm_test_remove_tree "$d"
  done
  fm_test_cleanup
}
trap relaunch_cleanup EXIT

# The same lifecycle-modelling tmux stub as tests/fm-control.test.sh: the
# harness's exit command stops the agent, and a launch-brief literal starts the
# harness named in `becomes`.
make_tmux_stub() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'") staged=${payload#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || payload=$(cat "$staged") ;;
      esac
      printf '%s\n' "$payload" >> "$D/literal"
      case "$payload" in
        /exit|/quit)
          printf 'zsh' > "$D/command"
          [ -z "${FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP:-}" ] || exit 1
          ;;
        *'encode launch-brief'* | *'Firstmate operational input waiting: read'*)
          cat "$D/becomes" > "$D/command"
          [ -z "${FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START:-}" ] || exit 1
          ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
      case "$payload" in
        C-u)
          # A composer clear empties the modelled composer unless the test
          # models one whose text survives the key.
          # FM_FAKE_CLEAR_REDRAW_READS delays the redraw by that many composer
          # reads; FM_FAKE_CLEAR_BREAKS_READ makes every later read fail.
          if [ -n "${FM_FAKE_CLEAR_BREAKS_READ:-}" ]; then
            : > "$D/read-broken"
          elif [ -n "${FM_FAKE_CLEAR_REDRAW_READS:-}" ]; then
            printf '%s' "$FM_FAKE_CLEAR_REDRAW_READS" > "$D/redraw-reads"
          elif [ -z "${FM_FAKE_CLEAR_KEEPS_TEXT:-}" ]; then
            : > "$D/composer"
          fi
          ;;
        'export GOTMPDIR='*)
          if [ -n "${FM_FAKE_TRACE_PREPARE:-}" ]; then
            : > "$FM_FAKE_TRACE_PREPARE"
            while [ ! -e "$FM_FAKE_TRACE_RELEASE" ]; do /bin/sleep 0.01; done
          fi
          ;;
        'export TRACEPARENT='*)
          [ -z "${FM_FAKE_TRACE_EXPORTED:-}" ] || : > "$FM_FAKE_TRACE_EXPORTED"
          ;;
      esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*)
          if [ -n "${FM_FAKE_CWD_RACE_READY:-}" ]; then
            : > "$FM_FAKE_CWD_RACE_READY"
            /bin/sleep 1
          fi
          cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    [ -z "${FM_FAKE_COMPOSER_READ_FAIL:-}" ] || exit 1
    [ ! -f "$D/read-broken" ] || exit 1
    # The plain-text capture (no -e) is what names the composer's text.
    if [ -n "${FM_FAKE_TEXT_CAPTURE_FAIL:-}" ]; then
      case " $* " in *' -e '*) ;; *) exit 1 ;; esac
    fi
    if [ -f "$D/redraw-reads" ]; then
      left=$(cat "$D/redraw-reads")
      if [ "$left" -le 0 ]; then
        rm -f "$D/redraw-reads"; : > "$D/composer"
      else
        printf '%s' "$((left - 1))" > "$D/redraw-reads"
      fi
    fi
    if [ -s "$D/composer" ]; then
      printf '╭────╮\n│ %s  │\n╰────╯\n' "$(cat "$D/composer")"
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows)
    # The three shapes real tmux answers a per-session inventory with. The
    # first two are DEFINITIVE and classify `missing`; the third is not and
    # classifies `unreadable`.
    if [ -f "$D/server-dead" ]; then
      echo 'no server running on /tmp/tmux-1000/default' >&2
      exit 1
    fi
    if [ -f "$D/session-missing" ]; then
      echo "can't find session: $(cat "$D/session-name")" >&2
      exit 1
    fi
    if [ -f "$D/inventory-broken" ]; then
      echo 'lost server' >&2
      exit 1
    fi
    [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
  new-session)
    # Nothing in the relaunch path may ever create a session; recording the
    # call is how a refusal test proves that.
    shift
    ses=
    while [ $# -gt 0 ]; do
      case "$1" in
        -s) ses=${2:-}; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "$ses" >> "$D/created-sessions"
    exit 0 ;;
  new-window)
    # Model the one thing an endpoint re-creation depends on: the window now
    # appears in the session inventory, so the very next agent-state read stops
    # answering `missing`. Echo a stable window id the way the real -P -F does.
    shift
    name=
    while [ $# -gt 0 ]; do
      case "$1" in
        -n) name=${2:-}; shift 2 ;;
        -c|-t) shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "$name" >> "$D/windows"
    printf '%s\n' "$name" >> "$D/created-windows"
    printf '@9\n'
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_LOCK_WAITING:-}" ] || : > "$FM_FAKE_LOCK_WAITING"
exit 0
SH
  chmod +x "$fb/sleep"
}

# new_case <name> [id] -> echoes a case dir with a live claude ship task.
new_case() {
  local id=${2:-t1} dir="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'claude' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' fmses > "$dir/fake/session-name"
  make_tmux_stub "$dir"
  printf '%s\n' "$dir"
}

# add_ship_task <case-dir> <id> [harness] [session]
add_ship_task() {
  local dir=$1 id=$2 harness=${3:-claude} ses=${4:-fmses}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise relaunch behavior for $id.

## Firstmate spec
Preserve the task while replacing its agent process.
EOF
  {
    echo "window=$ses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$harness"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$ses" > "$dir/fake/session-name"
  printf '%s' "$wt" > "$dir/fake/cwd"
  TASK_TMPS+=("/tmp/fm-$id")
}

run_control() {  # <case-dir> <args...>
  local dir=$1; shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), and a relaunch reaches it through fm-control.sh, so this runs against a throwaway HOME;
  # without it this suite would write the developer's real ~/.claude.json.
  mkdir -p "$dir/user-home"
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_REAL_GIT="${FM_REAL_GIT:-}" FM_FAKE_GIT_FAILURE="${FM_FAKE_GIT_FAILURE:-}" \
    FM_REAL_MV="${FM_REAL_MV:-}" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL="${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" \
    FM_FAKE_META_PUBLISH_MV_FAIL="${FM_FAKE_META_PUBLISH_MV_FAIL:-}" \
    FM_FAKE_TRACE_PREPARE="${FM_FAKE_TRACE_PREPARE:-}" \
    FM_FAKE_TRACE_RELEASE="${FM_FAKE_TRACE_RELEASE:-}" \
    FM_FAKE_META_WRITER_READY="${FM_FAKE_META_WRITER_READY:-}" \
    FM_FAKE_TRACE_EXPORTED="${FM_FAKE_TRACE_EXPORTED:-}" \
    "$CONTROL" "$@" 2>&1
}

test_claude_launch_profile_follows_the_relaunch() {
  local dir out rc id=rl-claude-profile
  dir=$(new_case claude-profile "$id")
  add_ship_task "$dir" "$id" claude
  printf claude > "$dir/fake/command"
  printf claude > "$dir/fake/becomes"
  mkdir -p "$dir/home/config"
  printf '%s\n' 'Read' 'Edit' > "$dir/home/config/crew-launch-profile"
  out=$(run_control "$dir" "$id" relaunch --note "keep launch profile"); rc=$?
  expect_code 0 "$rc" "a Claude relaunch with an active launch profile should succeed"$'\n'"$out"
  assert_contains "$(cat "$dir/fake/literal")" "--setting-sources '' --strict-mcp-config --mcp-config '{\"mcpServers\":{}}' --tools 'Read,Edit' --allowedTools 'Read,Edit'" \
    "the relaunched Claude worker must keep the home's launch profile"
  [ -s "$dir/home/state/$id.claude-settings.json" ] \
    || fail "a profile relaunch must write state/$id.claude-settings.json"
  rm "$dir/home/config/crew-launch-profile"
  : > "$dir/fake/literal"
  printf claude > "$dir/fake/command"
  out=$(run_control "$dir" "$id" relaunch --note "profile removed"); rc=$?
  expect_code 0 "$rc" "a Claude relaunch after the file is removed should succeed"$'\n'"$out"
  assert_not_contains "$(cat "$dir/fake/literal")" "--setting-sources" \
    "a relaunch without the file must launch with no launch profile"
  [ ! -e "$dir/home/state/$id.claude-settings.json" ] \
    || fail "a relaunch that dropped the profile must remove state/$id.claude-settings.json"
  pass "fm-control relaunch: a Claude replacement keeps the home's launch profile"
}

test_launch_profile_refusals_happen_before_the_agent_stops() {
  local dir out rc id=rl-profile-refuse
  dir=$(new_case profile-refuse "$id")
  add_ship_task "$dir" "$id" pi
  printf pi > "$dir/fake/command"
  printf pi > "$dir/fake/becomes"
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  mkdir -p "$dir/home/config"
  printf '%s\n' 'Read' > "$dir/home/config/crew-launch-profile"
  out=$(run_control "$dir" "$id" relaunch --note "wrong runtime"); rc=$?
  expect_code 1 "$rc" "relaunching an active launch profile onto a non-claude runtime must refuse"
  assert_contains "$out" "config/crew-launch-profile is active" "refusal must name the config file"
  [ "$(cat "$dir/fake/command")" = pi ] || fail "an unhonorable launch profile stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch sent lifecycle input"
  printf '%s\n' '# nothing yet' '' > "$dir/home/config/crew-launch-profile"
  out=$(run_control "$dir" "$id" relaunch --harness claude --note "empty list"); rc=$?
  expect_code 1 "$rc" "relaunching with an empty launch profile must refuse"
  assert_contains "$out" "config/crew-launch-profile is present but lists no tools" "refusal must name the entry"
  [ "$(cat "$dir/fake/command")" = pi ] || fail "an empty launch profile stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch sent lifecycle input"
  pass "fm-control relaunch: launch-profile refusals happen before the running agent stops"
}

test_aborted_profile_replacement_removes_state_settings() {
  local dir out rc id=rl-profile-abort meta
  dir=$(new_case profile-abort "$id")
  add_ship_task "$dir" "$id" claude
  mkdir -p "$dir/home/config"
  printf '%s\n' 'Read' > "$dir/home/config/crew-launch-profile"
  meta="$dir/home/state/$id.meta"
  # Fail only the publication of the replacement's metadata, as the aborted
  # replacement case in fm-control-relaunch.test.sh does.
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
for path in "$@"; do
  [ "$path" != "$FM_FAKE_META_PUBLISH_MV_FAIL" ] || exit 1
done
exec "$FM_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  out=$(FM_REAL_MV=$(command -v mv) FM_FAKE_META_PUBLISH_MV_FAIL="$meta" \
    run_control "$dir" "$id" relaunch --note "abort with profile"); rc=$?
  expect_code 1 "$rc" "a failed metadata publication should fail closed"$'\n'"$out"
  [ ! -e "$dir/home/state/$id.claude-settings.json" ] \
    || fail "an aborted profile replacement must remove state/$id.claude-settings.json"
  pass "fm-control relaunch: an aborted profile replacement removes its state settings file"
}

test_claude_launch_profile_follows_the_relaunch
test_aborted_profile_replacement_removes_state_settings
test_launch_profile_refusals_happen_before_the_agent_stops

# all fm-control-relaunch-launch-profile tests passed
