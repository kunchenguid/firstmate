#!/usr/bin/env bash
# fm-control.sh relaunch: the transactional replace-the-agent verb.
#
# Relaunch is the only control verb that changes durable records, so these
# tests pin the transaction itself, hermetically (stubbed session provider, no
# real agent):
#   1. A same-harness relaunch keeps every identity axis and reuses the SAME
#      endpoint and worktree - it replaces an agent, it never forks a task.
#   2. A harness switch is one ordinary relaunch: the record follows, the
#      previous harness's per-task wiring is cleared, and profile axes chosen
#      for the old harness do not silently carry to the new one.
#   3. The progress note is required where the replacement needs it, lands in
#      the instructions the replacement reads, and never rewrites a charter.
#   4. A refusal before the agent is stopped changes nothing.
#   5. A launch failure after the agent is stopped keeps the prior record,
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
SPAWN="$ROOT/bin/fm-spawn.sh"
PROMOTE="$ROOT/bin/fm-promote.sh"
BRIEF="$ROOT/bin/fm-brief.sh"
X_LINK="$ROOT/bin/fm-x-link.sh"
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
    if [ "${FM_FAKE_INTERRUPT_SEND_FAIL:-0}" = 1 ] && { [ "$payload" = C-c ] || [ "$payload" = Escape ]; }; then
      printf '%s\n' "$payload" >> "$D/keys"
      exit 1
    fi
    if [ "${FM_FAKE_EXIT_SEND_FAIL:-0}" = 1 ] && [ "$literal:$payload" = 1:/exit ]; then
      printf '/exit\n' >> "$D/literal"
      exit 1
    fi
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
        *socket_path*) printf '%s/socket\n' "$D"; exit 0 ;;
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

run_spawn() {  # <case-dir> <args...>
  local dir=$1; shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), so it runs against a throwaway HOME;
  # without it this suite would write the developer's real ~/.claude.json.
  mkdir -p "$dir/user-home"
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    "$SPAWN" "$@" 2>&1
}

meta_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.meta" | tail -1 | cut -d= -f2-
}

journal_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.control-relaunch" | tail -1 | cut -d= -f2-
}

make_git_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/git" <<'SH'
#!/usr/bin/env bash
case "${FM_FAKE_GIT_FAILURE:-}:$*" in
  head:*' rev-parse --verify HEAD'|head:*' symbolic-ref -q HEAD') exit 128 ;;
  status:*' status --porcelain') exit 128 ;;
esac
exec "$FM_REAL_GIT" "$@"
SH
  chmod +x "$1/fakebin/git"
}

make_mv_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_FAKE_PRESTOP_PHASE:-}" ]; then
  for path in "$@"; do
    if [ -f "$path" ] && grep -Fxq "phase=$FM_FAKE_PRESTOP_PHASE" "$path"; then
      if [ "${FM_FAKE_PRESTOP_INTERRUPT:-0}" = 1 ]; then kill -TERM "$PPID"; exit 143; fi
      exit 1
    fi
  done
fi
if [ -n "${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" ]; then
  for path in "$@"; do
    if [ -f "$path" ] && grep -Fqx 'phase=complete' "$path"; then
      exit 1
    fi
  done
fi
if [ -n "${FM_FAKE_META_PUBLISH_MV_FAIL:-}" ]; then
  for path in "$@"; do
    [ "$path" != "$FM_FAKE_META_PUBLISH_MV_FAIL" ] || exit 1
  done
fi
source_path=
target_path=
for path in "$@"; do
  source_path=$target_path
  target_path=$path
done
if [ -n "${FM_FAKE_META_WRITER_TARGET:-}" ] \
   && [ "$target_path" = "$FM_FAKE_META_WRITER_TARGET" ] \
   && grep -q '^x_request=' "$source_path" 2>/dev/null; then
  : > "$FM_FAKE_META_WRITER_READY"
  while [ ! -e "$FM_FAKE_META_WRITER_RELEASE" ]; do /bin/sleep 0.01; done
fi
exec "$FM_REAL_MV" "$@"
SH
  chmod +x "$1/fakebin/mv"
}

make_rm_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ -n "${FM_FAKE_RM_FAIL_PATH:-}" ] && [ "$arg" = "$FM_FAKE_RM_FAIL_PATH" ]; then
    exit 1
  fi
done
exec "$FM_REAL_RM" "$@"
SH
  chmod +x "$1/fakebin/rm"
}

# Give a case home a real backlog carrying <id>, so the relaunch path's paired
# backlog transition (bin/fm-backlog-transition-lib.sh) is live rather than
# skipped for want of a backlog file.
seed_backlog() {  # <case-dir> <id> <queued|in_flight>
  local dir=$1 id=$2 want=$3 file="$1/home/data/backlog.md"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$file"
  tasks-axi add "$id" "relaunch fixture task" --kind ship --file "$file" >/dev/null
  [ "$want" != in_flight ] || tasks-axi start "$id" --file "$file" >/dev/null
}

backlog_state() {  # <case-dir> <id>
  tasks-axi show "$2" --file "$1/home/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

# Shadow tasks-axi so every `start` fails and every other verb is real. A
# relaunch that re-reads the row before acting never calls it; one that assumes
# it must re-run the transition trips over it.
break_tasks_axi_start() {  # <case-dir>
  local dir=$1 real
  real=$(command -v tasks-axi)
  cat > "$dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = start ]; then
  echo 'error: "start refused"' >&2
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$dir/fakebin/tasks-axi"
}

# --- 1. same-harness relaunch -----------------------------------------------

test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint() {
  local dir out rc gen_before gen_after
  dir=$(new_case same rl1)
  add_ship_task "$dir" rl1 claude
  gen_before=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" rl1)
  printf 'busy_gen=%s\n' "$gen_before" >> "$dir/home/state/rl1.meta"
  printf 'claude_session_id=0a1b2c3d-1111-4222-8333-444455556666\n' >> "$dir/home/state/rl1.meta"
  out=$(run_control "$dir" rl1 relaunch --note "stopped mid-refactor"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched rl1 harness=claude from=claude" "the outcome should name the transition"
  [ "$(meta_field "$dir" rl1 window)" = "fmses:fm-rl1" ] \
    || fail "the endpoint must be reused, not recreated"
  [ "$(meta_field "$dir" rl1 worktree)" = "$dir/wt" ] \
    || fail "the worktree must be reused, not reallocated"
  [ "$(meta_field "$dir" rl1 kind)" = ship ] || fail "kind must survive the relaunch"
  [ "$(meta_field "$dir" rl1 project)" = "$dir/proj" ] || fail "project must survive the relaunch"
  gen_after=$(meta_field "$dir" rl1 busy_gen)
  [ -n "$gen_after" ] && [ "$gen_after" != "$gen_before" ] \
    || fail "a relaunch must arm a fresh busy generation, got '$gen_after'"
  [ -z "$(meta_field "$dir" rl1 claude_session_id)" ] \
    || fail "a relaunch must not carry a recorded claude session id forward"
  [ "$(journal_field "$dir" rl1 phase)" = complete ] \
    || fail "the transaction journal should end complete"
  assert_grep "/exit" "$dir/fake/literal" "the previous agent should have been exited"
  assert_grep "cd -- '$dir/wt'" "$dir/fake/keys" "the replacement launch must enter the recorded worktree"
  assert_grep "Firstmate operational input waiting: read" "$dir/fake/literal" "the replacement should have been launched"
  pass "fm-control relaunch: a same-harness relaunch replaces the agent in the same endpoint and worktree"
}

# A lane relaunched after its PR was recorded keeps that PR as its record's
# tail, so the armed merge poll still validates against it.
test_relaunch_keeps_a_recorded_pr_valid_for_the_merge_poll() {
  local dir out rc url=https://github.com/example/repo/pull/7 check
  dir=$(new_case keeps-pr rl44)
  add_ship_task "$dir" rl44 claude
  cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *headRefOid*) printf '%s\n' 0123456789abcdef0123456789abcdef01234567 ;;
  *isDraft*) printf '%s\n' '{"isDraft":false}' ;;
  *state*) printf '%s\n' MERGED ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$dir/fakebin/gh"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-pr-check.sh" rl44 "$url" 2>&1); rc=$?
  expect_code 0 "$rc" "the executable merge-poll registration should succeed"$'\n'"$out"
  check="$dir/home/state/rl44.check.sh"
  [ -f "$check" ] || fail "fm-pr-check did not arm the merge poll: $out"

  out=$(run_control "$dir" rl44 relaunch --note "address review"); rc=$?
  expect_code 0 "$rc" "a relaunch of a lane with a recorded PR should succeed"$'\\n'"$out"
  [ -n "$(meta_field "$dir" rl44 control_relaunch_tx)" ] || fail "the relaunch transaction id was not recorded"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" bash "$check")
  [ "$out" = merged ] || fail "the armed merge poll stopped accepting the relaunched record: '$out'"
  pass "fm-control relaunch: a recorded PR stays valid to the armed merge poll"
}

test_relaunch_drops_the_park_record() {
  local dir out rc
  dir=$(new_case unpark rl50)
  add_ship_task "$dir" rl50 claude
  printf 'parked_at=1 outcome=stopped\n' > "$dir/home/state/rl50.control-parked"
  out=$(run_control "$dir" rl50 relaunch --note "resuming after a park"); rc=$?
  expect_code 0 "$rc" "relaunching a parked worker should succeed"$'\n'"$out"
  [ ! -e "$dir/home/state/rl50.control-parked" ] \
    || fail "a relaunched worker must not stay parked"
  pass "fm-control relaunch: the replacement agent is not left parked"
}

test_direct_spawn_relaunch_drops_the_park_record() {
  local dir out rc
  dir=$(new_case unpark-direct rl51)
  add_ship_task "$dir" rl51 claude
  printf 'parked_at=1 outcome=stopped\n' > "$dir/home/state/rl51.control-parked"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl51 --relaunch); rc=$?
  expect_code 0 "$rc" "a direct fm-spawn --relaunch of a parked worker should succeed"$'\n'"$out"
  [ ! -e "$dir/home/state/rl51.control-parked" ] \
    || fail "a worker relaunched directly through fm-spawn must not stay parked"
  pass "fm-spawn --relaunch: the replacement agent is not left parked"
}

test_relaunch_refuses_before_exit_when_the_composer_holds_pending_text() {
  local dir out rc
  dir=$(new_case pending-exit rl43)
  add_ship_task "$dir" rl43 claude
  printf 'i' > "$dir/fake/composer"

  out=$(run_control "$dir" rl43 relaunch --note "preserve the pending draft"); rc=$?

  expect_code 1 "$rc" "a relaunch must refuse before typing an exit command into pending composer text"
  assert_contains "$out" "composer visibly holds pending text" \
    "the refusal should name the pending composer text"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a pending composer refusal must leave the old agent running"
  assert_no_grep "/exit" "$dir/fake/literal" \
    "the exit command must not be concatenated onto pending composer text"
  pass "fm-control relaunch: pending composer text refuses before the exit command is typed"
}

# A worker whose session died mid-typing leaves text that is not work in its
# composer, and every lifecycle path refused on it. --discard-composer is the
# explicit way past that refusal: it names the text, clears it with the
# adapter's verified key, and only then types the exit command.
test_discard_composer_clears_pending_text_before_exit() {
  local dir out rc
  dir=$(new_case discard-exit rl53)
  add_ship_task "$dir" rl53 claude
  printf 'i' > "$dir/fake/composer"

  out=$(run_control "$dir" rl53 exit --discard-composer); rc=$?
  expect_code 0 "$rc" "exit --discard-composer should stop the agent"$'\n'"$out"
  assert_contains "$out" "discarding rl53's pending composer text: i" \
    "the discarded text should be named"
  assert_contains "$out" "stopped rl53" "the agent should be reported stopped"
  assert_grep "C-u" "$dir/fake/keys" "the composer should be cleared with Ctrl+U"
  [ "$(grep -c '' "$dir/fake/literal")" = 1 ] \
    || fail "only the exit command should be typed: $(cat "$dir/fake/literal")"
  assert_grep "/exit" "$dir/fake/literal" "the exit command should be typed once, alone"

  dir=$(new_case discard-relaunch rl54)
  add_ship_task "$dir" rl54 claude
  printf 'i' > "$dir/fake/composer"
  out=$(run_control "$dir" rl54 relaunch --discard-composer --note "session died mid-typing"); rc=$?
  expect_code 0 "$rc" "relaunch --discard-composer should replace the agent"$'\n'"$out"
  assert_contains "$out" "relaunched rl54" "the replacement should come up"
  pass "fm-control --discard-composer: names and clears pending text, then exits or relaunches"
}

test_discard_composer_refuses_what_it_cannot_clear() {
  local dir out rc
  dir=$(new_case discard-stuck rl55)
  add_ship_task "$dir" rl55 claude
  printf 'i' > "$dir/fake/composer"
  out=$(FM_FAKE_CLEAR_KEEPS_TEXT=1 FM_CONTROL_DISCARD_PRESSES=3 FM_CONTROL_SETTLE_WAIT=0.05 \
    run_control "$dir" rl55 exit --discard-composer); rc=$?
  expect_code 1 "$rc" "a composer that stays pending must refuse"
  assert_contains "$out" "still reads 'pending' after 3 presses" "the refusal should say the clear did not take"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a failed discard must leave the agent running"
  assert_no_grep "/exit" "$dir/fake/literal" "no exit command may be typed onto what remains"

  dir=$(new_case discard-unverified rl56)
  add_ship_task "$dir" rl56 codex
  printf 'codex' > "$dir/fake/command"
  printf 'i' > "$dir/fake/composer"
  out=$(run_control "$dir" rl56 exit --discard-composer); rc=$?
  expect_code 1 "$rc" "a harness with no verified composer clear must refuse"
  assert_contains "$out" "no composer clear is verified for codex" "the refusal should name the harness"
  [ ! -s "$dir/fake/keys" ] || ! grep -qx 'C-u' "$dir/fake/keys" \
    || fail "no clear key may reach an unverified harness"
  pass "fm-control --discard-composer: refuses a clear that does not take or is not verified"
}

# The clear key returns before the agent redraws, so a press must wait for the
# composer to settle rather than spend the press budget on stale reads, and a
# read that turns unreadable stops the presses outright.
test_discard_composer_waits_for_redraw_and_stops_on_unreadable() {
  local dir out rc
  dir=$(new_case discard-slow-redraw rl57)
  add_ship_task "$dir" rl57 claude
  printf 'i' > "$dir/fake/composer"
  out=$(FM_FAKE_CLEAR_REDRAW_READS=3 FM_CONTROL_DISCARD_PRESSES=1 \
    run_control "$dir" rl57 exit --discard-composer); rc=$?
  expect_code 0 "$rc" "a delayed redraw should still clear on one press"$'\n'"$out"
  [ "$(grep -cx 'C-u' "$dir/fake/keys")" = 1 ] \
    || fail "a delayed redraw should not cost another press: $(cat "$dir/fake/keys")"
  assert_grep "/exit" "$dir/fake/literal" "the exit command should follow the settled clear"

  dir=$(new_case discard-read-breaks rl58)
  add_ship_task "$dir" rl58 claude
  printf 'i' > "$dir/fake/composer"
  out=$(FM_FAKE_CLEAR_BREAKS_READ=1 run_control "$dir" rl58 exit --discard-composer); rc=$?
  expect_code 1 "$rc" "an unreadable composer after a press must refuse"
  assert_contains "$out" "after 1 press(es)" "the refusal should stop at the first unreadable read"
  [ "$(grep -cx 'C-u' "$dir/fake/keys")" = 1 ] \
    || fail "no further press may follow an unreadable read: $(cat "$dir/fake/keys")"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the agent must be left running"
  assert_no_grep "/exit" "$dir/fake/literal" "no exit command may be typed after an unreadable read"
  pass "fm-control --discard-composer: waits for the redraw and stops on an unreadable composer"
}

test_discard_composer_refuses_text_it_cannot_name() {
  local dir out rc
  dir=$(new_case discard-unnamed rl59)
  add_ship_task "$dir" rl59 claude
  printf 'i' > "$dir/fake/composer"
  out=$(FM_FAKE_TEXT_CAPTURE_FAIL=1 run_control "$dir" rl59 exit --discard-composer); rc=$?
  expect_code 1 "$rc" "pending text that cannot be named must refuse"
  assert_contains "$out" "could not be captured to name it" "the refusal should say the text was not named"
  ! grep -qx 'C-u' "$dir/fake/keys" || fail "no clear key may be sent for unnamed text"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the agent must be left running"
  assert_no_grep "/exit" "$dir/fake/literal" "no exit command may be typed"
  [ "$(cat "$dir/fake/composer")" = i ] || fail "the composer text must be left untouched"
  pass "fm-control --discard-composer: refuses pending text it cannot capture and name"
}

test_relaunch_refuses_before_exit_when_the_composer_state_is_unproven() {
  local dir out rc
  dir=$(new_case unproven-exit rl44)
  add_ship_task "$dir" rl44 claude

  out=$(FM_FAKE_COMPOSER_READ_FAIL=1 \
    run_control "$dir" rl44 relaunch --note "preserve on an unreadable composer"); rc=$?

  expect_code 1 "$rc" "a relaunch must refuse before typing an exit command when the composer state cannot be proven empty"
  assert_contains "$out" "not proven empty" \
    "the refusal should name the unproven composer state, not claim pending text"
  assert_not_contains "$out" "visibly holds pending text" \
    "an unreadable composer is not the same claim as observed pending text"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "an unproven composer refusal must leave the old agent running"
  assert_no_grep "/exit" "$dir/fake/literal" \
    "the exit command must not be typed when the composer state is not proven empty"
  pass "fm-control relaunch: an unreadable composer fails safe before the exit command is typed"
}

test_relaunch_from_linked_home_preserves_recorded_worktree() {
  local dir out rc head fetch_head
  dir=$(new_case linked-home rl42)
  add_ship_task "$dir" rl42 claude
  git -C "$dir/proj" worktree add --quiet --detach "$dir/secondmate" HEAD
  sed "s|^project=.*|project=$dir/secondmate|" "$dir/home/state/rl42.meta" > "$dir/linked.meta"
  mv "$dir/linked.meta" "$dir/home/state/rl42.meta"
  printf 'committed task work\n' > "$dir/wt/task.txt"
  git -C "$dir/wt" add task.txt
  git -C "$dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm task-work
  head=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'unfinished task work\n' >> "$dir/wt/task.txt"
  fetch_head=$(git -C "$dir/wt" rev-parse --git-path FETCH_HEAD)

  out=$(run_control "$dir" rl42 relaunch --note "continue from linked home"); rc=$?
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# evidence begin: linked-home relaunch\n'
    printf '$ bin/fm-control.sh rl42 relaunch --note "continue from linked home"\n%s\nexit=%s\n' "$out" "$rc"
    printf 'worker HEAD before=%s after=%s\n' "$head" "$(git -C "$dir/wt" rev-parse HEAD)"
    printf 'saved task metadata:\n'; cat "$dir/home/state/rl42.meta"
    printf 'worker status:\n'; git -C "$dir/wt" status --short
    printf 'preserved task.txt:\n'; cat "$dir/wt/task.txt"
    if [ -e "$fetch_head" ]; then
      printf 'worker FETCH_HEAD:\n'; cat "$fetch_head"
    else
      printf 'worker FETCH_HEAD absent\n'
    fi
    printf '# evidence end\n'
  fi
  expect_code 0 "$rc" "a linked spawning home should relaunch its recorded copy"$'\n'"$out"
  [ "$(meta_field "$dir" rl42 worktree)" = "$dir/wt" ] || fail "relaunch replaced the recorded copy"
  [ "$(meta_field "$dir" rl42 project)" = "$dir/secondmate" ] || fail "relaunch replaced the linked spawning home"
  [ "$(git -C "$dir/wt" rev-parse HEAD)" = "$head" ] || fail "relaunch reset committed task work"
  assert_grep 'unfinished task work' "$dir/wt/task.txt" "relaunch discarded unfinished task work"
  [ ! -e "$fetch_head" ] || fail "relaunch fetched instead of preserving the recorded copy"
  pass "fm-control relaunch: a linked spawning home preserves committed and unfinished work in the recorded copy"
}

# A standalone clone is a legitimate task copy: fresh spawn's isolation check
# (spawn_worktree_isolated) accepts it because its git dir is not the recorded
# project's common git dir, even though its own --git-dir and --git-common-dir
# are equal. The relaunch isolation check must draw the same boundary, or every
# clone-layout task starts once and can never be restarted. The fixture drives
# a codex task because Claude's own launch-time trust pre-registration refuses
# any path that is not a linked worktree of the project (bin/fm-claude-trust.sh).
test_relaunch_accepts_a_standalone_clone_worktree() {
  local dir out rc
  dir=$(new_case clone-wt rl45)
  add_ship_task "$dir" rl45 codex
  printf 'codex' > "$dir/fake/command"
  printf 'codex' > "$dir/fake/becomes"
  git -C "$dir/proj" worktree remove --force "$dir/wt"
  git clone -q "$dir/proj" "$dir/wt"
  [ "$(git -C "$dir/wt" rev-parse --path-format=absolute --git-dir --git-common-dir | sort -u | wc -l | tr -d ' ')" = 1 ] \
    || fail "fixture broken: the clone's git-dir and git-common-dir must be equal"
  [ "$(git -C "$dir/wt" rev-parse --path-format=absolute --git-common-dir)" != \
    "$(git -C "$dir/proj" rev-parse --path-format=absolute --git-common-dir)" ] \
    || fail "fixture broken: the clone must not share the recorded project's common git dir"

  out=$(run_control "$dir" rl45 relaunch --note "continue in the clone"); rc=$?
  expect_code 0 "$rc" "a standalone clone worktree should relaunch"$'\n'"$out"
  assert_contains "$out" "relaunched rl45 harness=codex" "the outcome should name the transition"
  [ "$(meta_field "$dir" rl45 worktree)" = "$dir/wt" ] \
    || fail "the recorded copy must be reused, not reallocated"
  [ "$(meta_field "$dir" rl45 window)" = "fmses:fm-rl45" ] \
    || fail "the endpoint must be reused, not recreated"
  [ "$(journal_field "$dir" rl45 phase)" = complete ] \
    || fail "the transaction journal should end complete"
  assert_grep "/quit" "$dir/fake/literal" "the previous agent should have been exited"
  assert_grep "encode launch-brief" "$dir/fake/literal" "the replacement should have been launched"
  pass "fm-control relaunch: a recorded worktree that is a standalone clone relaunches"
}

# The remaining refused case still stops the old agent first: the isolation
# check lives only in the launch owner, so on the `relaunch` verb a refusal
# ends as a failed launch with no replacement running.
test_relaunch_refusal_of_the_project_primary_checkout_still_leaves_no_replacement() {
  local dir out rc
  dir=$(new_case projwt-stop rl46)
  add_ship_task "$dir" rl46 claude
  sed -i.bak "s#^worktree=.*#worktree=$dir/proj#" "$dir/home/state/rl46.meta"
  printf '%s' "$dir/proj" > "$dir/fake/cwd"

  out=$(run_control "$dir" rl46 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "a worktree that is the project primary checkout should refuse"
  assert_contains "$out" "primary home or checkout" "the refusal should name the primary checkout"
  [ "$(cat "$dir/fake/command")" = zsh ] \
    || fail "the launch-owner refusal fires after the old agent has stopped"
  assert_no_grep "Firstmate operational input waiting: read" "$dir/fake/literal" \
    "a refused relaunch must leave no replacement launched"
  [ "$(journal_field "$dir" rl46 phase)" = "failed:launching" ] \
    || fail "the journal should record the failed launch, got '$(journal_field "$dir" rl46 phase)'"
  pass "fm-control relaunch: the project primary checkout is refused after stop, leaving no replacement"
}

test_relaunch_preserves_durable_task_metadata() {
  local dir out rc
  dir=$(new_case durable-meta rl19)
  add_ship_task "$dir" rl19 claude
  {
    printf '%s\n' 'x_request=request-19'
    printf '%s\n' 'decisions_reviewed=1'
    printf '%s\n' 'pr=https://github.com/example/repo/pull/19'
    printf '%s\n' 'pr_head=0123456789012345678901234567890123456789'
  } >> "$dir/home/state/rl19.meta"
  fm_pr_poll_prepare "$dir/home/state" rl19 github \
    https://github.com/example/repo/pull/19 github.com example/repo 19 \
    "$ROOT/bin/fm-pr-poll.sh" \
    || fail "could not prepare the PR poll fixture for relaunch"
  fm_pr_poll_publish_prepared \
    || fail "could not publish the PR poll fixture for relaunch"
  fm_pr_poll_artifacts_valid "$dir/home/state" rl19 "$ROOT/bin/fm-pr-poll.sh" \
    || fail "the PR poll fixture did not authenticate before relaunch"

  out=$(run_control "$dir" rl19 relaunch --note "continuing review work"); rc=$?
  expect_code 0 "$rc" "relaunch should preserve durable metadata"$'\n'"$out"
  [ "$(meta_field "$dir" rl19 pr)" = "https://github.com/example/repo/pull/19" ] \
    || fail "the task PR must survive relaunch"
  [ "$(meta_field "$dir" rl19 pr_head)" = "0123456789012345678901234567890123456789" ] \
    || fail "the task PR head must survive relaunch"
  [ "$(meta_field "$dir" rl19 x_request)" = "request-19" ] \
    || fail "the task X request must survive relaunch"
  [ "$(meta_field "$dir" rl19 decisions_reviewed)" = 1 ] \
    || fail "the task decision state must survive relaunch"
  fm_pr_poll_artifacts_valid "$dir/home/state" rl19 "$ROOT/bin/fm-pr-poll.sh" \
    || fail "relaunch must keep an armed PR poll authenticated"
  pass "fm-control relaunch: an armed PR poll survives replacement launch publication"
}

test_traced_relaunch_keeps_an_armed_pr_poll_authenticated() {
  local dir out rc
  dir=$(new_case traced-pr-poll rl52)
  add_ship_task "$dir" rl52 claude
  {
    printf '%s\n' 'pr=https://github.com/example/repo/pull/52'
    printf '%s\n' 'pr_head=0123456789012345678901234567890123456789'
    printf '%s\n' 'x_request=request-52'
  } >> "$dir/home/state/rl52.meta"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s on\n' "$$" > "$dir/home/state/.trace-context-effective"
  fm_pr_poll_prepare "$dir/home/state" rl52 github \
    https://github.com/example/repo/pull/52 github.com example/repo 52 \
    "$ROOT/bin/fm-pr-poll.sh" \
    || fail "could not prepare the PR poll fixture for traced relaunch"
  fm_pr_poll_publish_prepared \
    || fail "could not publish the PR poll fixture for traced relaunch"
  fm_pr_poll_artifacts_valid "$dir/home/state" rl52 "$ROOT/bin/fm-pr-poll.sh" \
    || fail "the PR poll fixture did not authenticate before traced relaunch"

  out=$(run_control "$dir" rl52 relaunch --note "continuing traced review"); rc=$?
  expect_code 0 "$rc" "traced relaunch should succeed"$'\n'"$out"
  fm_trace_context_valid "$(meta_field "$dir" rl52 traceparent)" \
    || fail "traced relaunch must record the replacement trace carrier"
  [ "$(grep -c '^traceparent=' "$dir/home/state/rl52.meta")" = 1 ] \
    || fail "traced relaunch must leave exactly one trace carrier"
  [ "$(meta_field "$dir" rl52 x_request)" = request-52 ] \
    || fail "traced relaunch must keep the X request"
  fm_pr_poll_artifacts_valid "$dir/home/state" rl52 "$ROOT/bin/fm-pr-poll.sh" \
    || fail "traced relaunch must keep an armed PR poll authenticated"
  pass "fm-control relaunch: a traced replacement keeps an armed PR poll authenticated"
}

test_relaunch_serializes_concurrent_durable_metadata_publication() {
  local dir control_pid link_pid rc i=0 traceparent prepare launch_release waiting ready release
  dir=$(new_case metadata-race rl28)
  add_ship_task "$dir" rl28 claude
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s on\n' "$$" > "$dir/home/state/.trace-context-effective"
  make_mv_failure_stub "$dir"
  prepare="$dir/trace-prepare"
  launch_release="$dir/trace-release"
  waiting="$dir/meta-writer-waiting"
  ready="$dir/meta-writer-ready"
  release="$dir/meta-writer-release"
  FM_REAL_MV=$(command -v mv) \
    FM_FAKE_TRACE_PREPARE="$prepare" \
    FM_FAKE_TRACE_RELEASE="$launch_release" \
    run_control "$dir" rl28 relaunch --note "continue after publication" > "$dir/control.out" &
  control_pid=$!
  while [ ! -e "$prepare" ] && [ "$i" -lt 500 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$prepare" ] || {
    kill "$control_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch did not reach trace delivery"
  }
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_REAL_MV="$(command -v mv)" \
    FM_FAKE_LOCK_WAITING="$waiting" \
    FM_FAKE_META_WRITER_TARGET="$dir/home/state/rl28.meta" \
    FM_FAKE_META_WRITER_READY="$ready" \
    FM_FAKE_META_WRITER_RELEASE="$release" \
    "$X_LINK" rl28 request-28 --carry-count 1 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 > "$dir/link.out" 2>&1 &
  link_pid=$!
  i=0
  while [ ! -e "$waiting" ] && [ "$i" -lt 500 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$waiting" ] && [ ! -e "$ready" ] || {
    : > "$launch_release"
    : > "$release"
    wait "$link_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "a durable metadata writer was not blocked during relaunch delivery"
  }
  : > "$launch_release"
  i=0
  while [ ! -e "$ready" ] && [ "$i" -lt 500 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$ready" ] || {
    kill "$link_pid" "$control_pid" 2>/dev/null || true
    wait "$link_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "durable metadata writer did not resume after relaunch delivery committed"
  }
  : > "$release"
  wait "$link_pid"; rc=$?
  expect_code 0 "$rc" "concurrent X metadata publication should serialize"$'\n'"$(cat "$dir/link.out")"
  wait "$control_pid"; rc=$?
  expect_code 0 "$rc" "relaunch should complete before serialized metadata publication"$'\n'"$(cat "$dir/control.out")"
  [ "$(meta_field "$dir" rl28 x_request)" = request-28 ] \
    || fail "relaunch erased metadata published concurrently through the X interface"
  [ "$(meta_field "$dir" rl28 x_followups)" = 1 ] \
    || fail "relaunch erased the concurrent follow-up count"
  traceparent=$(meta_field "$dir" rl28 traceparent)
  fm_trace_context_valid "$traceparent" \
    || fail "concurrent metadata publication erased the replacement's trace carrier"
  pass "fm-control relaunch: delivery and concurrent task metadata publication serialize"
}

test_disabled_relaunch_clears_prior_trace_context() {
  local dir out rc
  dir=$(new_case trace-off rl33)
  add_ship_task "$dir" rl33 claude
  printf '%s\n' 'traceparent=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-bbbbbbbbbbbbbbbb-01' \
    >> "$dir/home/state/rl33.meta"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s off\n' "$$" > "$dir/home/state/.trace-context-effective"

  out=$(run_control "$dir" rl33 relaunch --note "crossing trace boundary"); rc=$?
  expect_code 0 "$rc" "disabled relaunch should succeed"$'\n'"$out"
  [ -z "$(meta_field "$dir" rl33 traceparent)" ] \
    || fail "disabled relaunch must remove the prior trace carrier from metadata"
  grep -q '^unset TRACEPARENT; .*claude' "$dir/fake/literal" \
    || fail "disabled relaunch must clear the pane carrier before replacement launch"
  ! grep -q '^export TRACEPARENT=' "$dir/fake/literal" \
    || fail "disabled relaunch must not export a replacement trace carrier"
  pass "fm-control relaunch: disabling tracing clears metadata and pane context"
}

test_relaunch_appends_the_progress_note_to_the_instructions() {
  local dir out rc brief launch_brief first_line role_line task_line
  dir=$(new_case note rl2)
  add_ship_task "$dir" rl2 claude
  cp "$ROOT/AGENTS.md" "$dir/wt/AGENTS.md"
  out=$(run_control "$dir" rl2 relaunch --note "reproduced the crash in parser.go"); rc=$?
  expect_code 0 "$rc" "relaunch should succeed"$'\n'"$out"
  brief="$dir/home/data/rl2/brief.md"
  assert_grep "Exercise relaunch behavior for rl2." "$brief" "the original instructions must survive"
  assert_grep "## Progress note" "$brief" "the note should be a dated section in the instructions"
  assert_grep "reproduced the crash in parser.go" "$brief" "the note text should reach the replacement"
  assert_grep "reproduced the crash in parser.go" "$dir/home/state/rl2.control-relaunch.note" \
    "the note should also be preserved beside the transaction record"
  launch_brief="$dir/home/data/rl2/launch-brief.md"
  first_line=$(sed -n '1p' "$launch_brief")
  [ "$first_line" = '# Current worker role contract' ] ||
    fail "a Firstmate-worktree relaunch did not establish the crewmate identity first"
  role_line=$(grep -n '^# Current worker role contract$' "$launch_brief" | cut -d: -f1)
  task_line=$(grep -n '^# Task$' "$launch_brief" | head -1 | cut -d: -f1)
  [ "$role_line" -lt "$task_line" ] || fail "the relaunched worker identity followed its task content"
  assert_grep "$dir/home/state/rl2.inbox" "$launch_brief" \
    "the Firstmate-worktree relaunch omitted the worker's exact steering inbox"
  assert_grep 'do not reject it as another home' "$launch_brief" \
    "the Firstmate-worktree relaunch did not distinguish its inbox from cross-home state"
  pass "fm-control relaunch: progress and the Firstmate-worktree worker identity reach the replacement"
}

test_relaunch_note_inbox_listing_is_safe_on_empty_inbox() {
  local dir out rc brief cmd inbox shell_name status
  dir=$(new_case notelist rl2b)
  add_ship_task "$dir" rl2b claude
  out=$(run_control "$dir" rl2b relaunch --note "resume"); rc=$?
  expect_code 0 "$rc" "relaunch should succeed"$'\n'"$out"
  brief="$dir/home/data/rl2b/brief.md"
  # shellcheck disable=SC2016
  cmd=$(sed -n 's/^`\(find [^`]*\)`.*/\1/p' "$brief" | head -1)
  [ -n "$cmd" ] || fail "the progress note does not give a find-based inbox listing command"
  inbox="$dir/home/state/rl2b.inbox"
  for shell_name in bash zsh; do
    command -v "$shell_name" >/dev/null 2>&1 || continue
    rm -rf "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: absent inbox listing was not silent success (exit $status): $out"
    mkdir -p "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: empty inbox listing was not silent success (exit $status): $out"
    : > "$inbox/1000.msg"
    : > "$inbox/999.msg"
    out=$("$shell_name" -c "$cmd" 2>&1 | sed 's#.*/##' | tr '\n' ' ')
    [ "$out" = "999.msg 1000.msg " ] || fail "$shell_name: messages not listed in numeric order: $out"
  done
  pass "fm-control relaunch: the progress note's inbox listing is silent on an empty inbox"
}

test_relaunch_requires_a_note_for_a_ship_task() {
  local dir out rc before
  dir=$(new_case nonote rl3)
  add_ship_task "$dir" rl3 claude
  before=$(cat "$dir/home/data/rl3/brief.md")
  out=$(run_control "$dir" rl3 relaunch); rc=$?
  expect_code 1 "$rc" "a ship relaunch without a note should refuse"
  assert_contains "$out" "requires --note" "the refusal should name the missing note"
  [ "$(cat "$dir/home/data/rl3/brief.md")" = "$before" ] \
    || fail "a refused relaunch must not touch the instructions"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a ship task refuses without the progress note its replacement needs"
}

# --- 2. harness switch -------------------------------------------------------

test_harness_switch_moves_the_record_and_clears_prior_wiring() {
  local dir out rc
  dir=$(new_case switch rl4)
  add_ship_task "$dir" rl4 claude
  # Wiring the previous claude incarnation left in the worktree.
  mkdir -p "$dir/wt/.claude"
  printf '{"hooks":{}}\n' > "$dir/wt/.claude/settings.local.json"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl4 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  assert_contains "$out" "harness=codex from=claude" "the outcome should name both harnesses"
  [ "$(meta_field "$dir" rl4 harness)" = codex ] || fail "the record should follow the switch"
  [ ! -e "$dir/wt/.claude/settings.local.json" ] \
    || fail "the previous harness's per-task wiring must be cleared on a switch"
  assert_grep "codex" "$dir/fake/literal" "the replacement launch should be the new harness"
  [ "$(journal_field "$dir" rl4 from_harness)" = claude ] || fail "the journal should record the origin harness"
  [ "$(journal_field "$dir" rl4 to_harness)" = codex ] || fail "the journal should record the target harness"
  pass "fm-control relaunch: switching harness is one ordinary relaunch, and the old wiring goes with the old agent"
}

test_refused_relaunch_onto_polytoken_keeps_the_project_hook_layer() {
  local dir out rc
  dir=$(new_case polytokenownhooks rl45)
  add_ship_task "$dir" rl45 claude
  # The project's own polytoken hook layer and a same-named facet, neither
  # generated by firstmate; the refused arm and its abort cleanup must keep both.
  mkdir -p "$dir/wt/.polytoken/facets"
  printf '[{"name":"project-own","event":"stop","handler":{"bash":"/bin/true"}}]\n' \
    > "$dir/wt/.polytoken/hooks.json"
  printf -- '---\nname: firstmate-worker\n---\nproject facet\n' \
    > "$dir/wt/.polytoken/facets/firstmate-worker.md"
  printf 'polytoken' > "$dir/fake/becomes"
  # Profile validation precedes the hook-layer refusal, so the fixture must
  # advertise its explicit pin without requiring a real Polytoken installation.
  cat > "$dir/fakebin/polytoken" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'print models') printf '%s\n' 'zai/glm-5.3-flash' 'zai/glm-5.3-flash(low)' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/polytoken"
  out=$(run_control "$dir" rl45 relaunch --harness polytoken \
    --model zai/glm-5.3-flash --effort low --note "switching runtime"); rc=$?
  [ "$rc" -ne 0 ] || fail "a relaunch onto polytoken over a project hook layer must refuse"$'\n'"$out"
  assert_contains "$out" "not firstmate's to clobber" \
    "the refusal must come from the polytoken arm"$'\n'"$out"
  assert_contains "$(cat "$dir/wt/.polytoken/hooks.json" 2>/dev/null)" "project-own" \
    "an aborted relaunch must leave the project's own hook layer in place"
  assert_contains "$(cat "$dir/wt/.polytoken/facets/firstmate-worker.md" 2>/dev/null)" "project facet" \
    "an aborted relaunch must leave a facet it did not generate in place"
  [ "$(meta_field "$dir" rl45 harness)" = claude ] \
    || fail "a refused relaunch must keep the prior record"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch onto polytoken must send nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch onto polytoken must not stop the agent"
  pass "fm-control relaunch: a refused relaunch onto polytoken keeps the project's own hook layer and the running agent"
}

test_refused_polytoken_profile_leaves_the_running_agent() {
  local dir out rc
  dir=$(new_case polytokenprofile rl47)
  add_ship_task "$dir" rl47 claude
  printf 'polytoken' > "$dir/fake/becomes"
  cat > "$dir/fakebin/polytoken" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'print models') printf '%s\n' 'zai/glm-5.3-flash' 'zai/glm-5.3-flash(low)' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/polytoken"
  out=$(run_control "$dir" rl47 relaunch --harness polytoken --note "switching runtime"); rc=$?
  [ "$rc" -ne 0 ] || fail "a switch onto polytoken with default axes must refuse"$'\n'"$out"
  assert_contains "$out" "requires concrete --model and --effort" \
    "the refusal must name the missing worker profile"$'\n'"$out"
  out=$(run_control "$dir" rl47 relaunch --harness polytoken \
    --model zai/unlisted --effort low --note "switching runtime"); rc=$?
  [ "$rc" -ne 0 ] || fail "a switch onto an unlisted polytoken model must refuse"$'\n'"$out"
  assert_contains "$out" "is not listed by 'polytoken print models'" \
    "the refusal must come from the polytoken catalog"$'\n'"$out"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused polytoken profile must send nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused polytoken profile must not stop the agent"
  [ "$(meta_field "$dir" rl47 harness)" = claude ] || fail "a refused polytoken profile must keep the prior record"
  [ ! -e "$dir/wt/.polytoken" ] || fail "a refused polytoken profile must write no wiring"
  pass "fm-control relaunch: a refused polytoken profile leaves the running agent untouched"
}

test_relaunch_off_opencode_removes_tracked_wiring() {
  local dir out
  dir=$(new_case opencodetracked rl78)
  add_ship_task "$dir" rl78 opencode
  mkdir -p "$dir/wt/.opencode/plugins"
  printf 'prior busy plugin\n' > "$dir/wt/.opencode/plugins/fm-busy-state.js"
  git -C "$dir/wt" add .opencode/plugins/fm-busy-state.js
  git -C "$dir/wt" -c user.email=t@t -c user.name=t commit -q -m "tracked prior wiring"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl78 --relaunch --harness claude)
  assert_contains "$out" "spawned rl78 harness=claude" "the relaunch off opencode should complete"
  [ ! -e "$dir/wt/.opencode/plugins/fm-busy-state.js" ] \
    || fail "retiring opencode wiring must still remove tracked files as on main"
  pass "fm-spawn --relaunch: tracked opencode wiring is retired as on main"
}

test_relaunch_from_a_raw_polytoken_launch_keeps_the_project_layers() {
  local dir out
  dir=$(new_case polytokenrawprior rl46)
  add_ship_task "$dir" rl46 polytoken
  # A raw-launched polytoken task never had firstmate wiring, so the tracked
  # project hook layer and an untracked facet it did not generate both belong
  # to the project and must outlive the prior-wiring retirement.
  mkdir -p "$dir/wt/.polytoken/facets"
  printf '[{"name":"project-own","event":"stop","handler":{"bash":"/bin/true"}}]\n' \
    > "$dir/wt/.polytoken/hooks.json"
  git -C "$dir/wt" add .polytoken/hooks.json
  git -C "$dir/wt" -c user.email=t@t -c user.name=t commit -q -m "project hook layer"
  printf -- '---\nname: firstmate-worker\n---\nproject facet\n' \
    > "$dir/wt/.polytoken/facets/firstmate-worker.md"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl46 --relaunch --harness claude)
  assert_contains "$out" "spawned rl46 harness=claude" "the relaunch off polytoken should complete"
  assert_contains "$(cat "$dir/wt/.polytoken/hooks.json" 2>/dev/null)" "project-own" \
    "retiring the prior polytoken wiring must keep the project's tracked hook layer"
  assert_contains "$(cat "$dir/wt/.polytoken/facets/firstmate-worker.md" 2>/dev/null)" "project facet" \
    "retiring the prior polytoken wiring must keep a facet firstmate did not generate"
  [ -z "$(git -C "$dir/wt" status --porcelain -- .polytoken/hooks.json)" ] \
    || fail "the tracked project hook layer must be left unmodified"
  pass "fm-spawn --relaunch: retiring a raw polytoken launch's wiring keeps the project's own layers"
}

test_harness_switch_does_not_carry_the_old_profile_axes() {
  local dir out rc
  dir=$(new_case profile rl5)
  add_ship_task "$dir" rl5 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=xhigh/' \
    "$dir/home/state/rl5.meta" > "$dir/home/state/rl5.meta.tmp"
  mv "$dir/home/state/rl5.meta.tmp" "$dir/home/state/rl5.meta"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl5 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl5 model)" = default ] \
    || fail "a model chosen for the old harness must not carry to a different one"
  [ "$(meta_field "$dir" rl5 effort)" = default ] \
    || fail "an effort chosen for the old harness must not carry to a different one"
  pass "fm-control relaunch: a harness switch resets model and effort unless they are named too"
}

test_harness_switch_resolves_a_prefixed_recorded_harness() {
  local dir out rc auth
  dir=$(new_case prefixcontrol rl32)
  add_ship_task "$dir" rl32 grok-2
  printf 'grok-2' > "$dir/fake/command"
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl32.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl32.turn-ended" > "$auth"
  printf 'token=fm.abcdefabcdef\n' > "$dir/wt/.fm-grok-turnend"

  out=$(run_control "$dir" rl32 relaunch --harness claude --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "relaunch should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(sed -n '1p' "$dir/fake/literal")" = /exit ] \
    || fail "relaunch should stop a grok-prefixed task with grok's exit command"
  [ "$(meta_field "$dir" rl32 harness)" = claude ] \
    || fail "relaunch should publish the explicitly selected replacement harness"
  [ "$(journal_field "$dir" rl32 from_harness)" = grok-2 ] \
    || fail "relaunch should retain the recorded harness basename in its provenance"
  assert_contains "$out" "harness=claude from=grok-2" \
    "relaunch should report the recorded-to-selected harness transition"
  [ ! -e "$auth" ] && [ ! -e "$dir/home/state/rl32.grok-turnend-token" ] \
    && [ ! -e "$dir/wt/.fm-grok-turnend" ] \
    || fail "relaunch should retire wiring owned by the prefixed prior harness"
  pass "fm-control relaunch: a prefixed recorded harness can switch adapters transactionally"
}

test_prefixed_recorded_harness_requires_explicit_replacement() {
  local dir out rc meta brief
  dir=$(new_case prefixrefuse rl34)
  add_ship_task "$dir" rl34 grok-2
  printf 'grok-2' > "$dir/fake/command"
  meta="$dir/home/state/rl34.meta"
  brief="$dir/home/data/rl34/brief.md"
  cp "$meta" "$dir/meta.before"
  cp "$brief" "$dir/brief.before"

  out=$(run_control "$dir" rl34 relaunch --note "continue safely"); rc=$?
  expect_code 1 "$rc" "implicit relaunch from a prefixed command should refuse"
  assert_contains "$out" "original launch command cannot be reconstructed from its recorded basename" \
    "the refusal should name the missing launch identity"
  assert_contains "$out" "would substitute the canonical adapter 'grok'" \
    "the refusal should name the unsafe substitution"
  assert_contains "$out" "Pass an explicit --harness" \
    "the refusal should name the deliberate replacement path"
  cmp -s "$meta" "$dir/meta.before" \
    || fail "a refused prefixed relaunch must leave metadata byte-identical"
  cmp -s "$brief" "$dir/brief.before" \
    || fail "a refused prefixed relaunch must leave instructions byte-identical"
  [ "$(cat "$dir/fake/command")" = grok-2 ] \
    || fail "a refused prefixed relaunch must leave the original agent alive"
  [ -z "$(cat "$dir/fake/literal")" ] && [ -z "$(cat "$dir/fake/keys")" ] \
    || fail "a refused prefixed relaunch must deliver no lifecycle input"
  [ ! -e "$dir/home/state/rl34.control-relaunch" ] \
    || fail "a refused prefixed relaunch must not create a durable journal"
  pass "fm-control relaunch: a prefixed command requires an explicit replacement harness"
}

test_same_harness_relaunch_keeps_the_profile_axes() {
  local dir out rc
  dir=$(new_case keepprofile rl6)
  add_ship_task "$dir" rl6 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=high/' \
    "$dir/home/state/rl6.meta" > "$dir/home/state/rl6.meta.tmp"
  mv "$dir/home/state/rl6.meta.tmp" "$dir/home/state/rl6.meta"
  out=$(run_control "$dir" rl6 relaunch --note "same runtime"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl6 model)" = opus ] || fail "the model should carry across a same-harness relaunch"
  [ "$(meta_field "$dir" rl6 effort)" = high ] || fail "the effort should carry across a same-harness relaunch"
  pass "fm-control relaunch: a same-harness relaunch keeps the profile axes it was running with"
}

test_native_ultra_relaunch_preserves_profile_and_rejects_before_stop() {
  local dir out rc id=rl-ultra
  dir=$(new_case native-ultra "$id")
  add_ship_task "$dir" "$id" pi
  printf pi > "$dir/fake/command"
  printf pi > "$dir/fake/becomes"
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  sed 's|^model=default$|model=codex-native/gpt-6-astra|; s/^effort=default$/effort=ultra/' \
    "$dir/home/state/$id.meta" > "$dir/home/state/$id.meta.tmp"
  mv "$dir/home/state/$id.meta.tmp" "$dir/home/state/$id.meta"
  out=$(run_control "$dir" "$id" relaunch --model openai-codex/gpt-6-astra --note "invalid native effort transfer"); rc=$?
  expect_code 1 "$rc" "Ultra transferred to ordinary Pi"
  assert_contains "$out" "ultra effort requires pi or pi-signed" "model-aware relaunch refusal missing"
  [ "$(cat "$dir/fake/command")" = pi ] || fail "invalid Ultra relaunch stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "invalid Ultra relaunch sent lifecycle input"
  out=$(run_control "$dir" "$id" relaunch --note "preserve explicit native effort"); rc=$?
  expect_code 0 "$rc" "native Ultra relaunch failed: $out"
  [ "$(meta_field "$dir" "$id" effort)" = ultra ] || fail "relaunch lost Ultra metadata"
  [ "$(meta_field "$dir" "$id" model)" = codex-native/gpt-6-astra ] || fail "relaunch lost native model"
  assert_contains "$(cat "$dir/fake/literal")" "--codex-effort 'ultra'" "relaunch lost native flag"
  assert_not_contains "$(cat "$dir/fake/literal")" "--thinking 'ultra'" "relaunch used an invalid Pi level"
  pass "native Ultra relaunch preserves its profile and rejects an unsupported model before stopping"
}

# A fake claude that answers `claude auth status` the way the real runner
# does: signed in only when the selected config root holds a stored login.
make_claude_auth_stub() {  # <case-dir>
  cat > "$1/fakebin/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && [ "${2:-}" = status ] || exit 0
[ -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" ]
SH
  chmod +x "$1/fakebin/claude"
}

test_signed_out_worker_account_pin_refuses_before_stop() {
  local dir out rc id=rl-acct-out
  dir=$(new_case acct-out "$id")
  add_ship_task "$dir" "$id" claude
  make_claude_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/work"
  printf '%s\n' "$dir/work" > "$dir/home/config/claude-account"
  cp "$dir/home/state/$id.meta" "$dir/meta-before"
  out=$(run_control "$dir" "$id" relaunch --note "account signed out"); rc=$?
  expect_code 1 "$rc" "a relaunch under a signed-out account pin must refuse"
  assert_contains "$out" "config/claude-account pins Claude workers to $dir/work, which is not signed in" \
    "the refusal should name the pin and the signed-out root"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a signed-out pin must refuse before the running agent stops"
  [ ! -s "$dir/fake/literal" ] || fail "a signed-out pin must refuse before any lifecycle input is sent"
  cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "a refused relaunch must leave the task record untouched"
  pass "fm-control relaunch: a signed-out worker account pin refuses before the old agent stops"
}

test_worker_account_pin_follows_the_relaunch() {
  local dir out rc id=rl-acct
  dir=$(new_case acct "$id")
  add_ship_task "$dir" "$id" claude
  make_claude_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/work"
  : > "$dir/work/.credentials.json"
  printf '%s\n' "$dir/work" > "$dir/home/config/claude-account"
  out=$(run_control "$dir" "$id" relaunch --note "pinned account"); rc=$?
  expect_code 0 "$rc" "a relaunch under a signed-in account pin should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/work" ] || fail "the relaunched record should carry the pinned account"
  assert_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR='$dir/work'" \
    "the replacement should launch under the pinned root"
  rm "$dir/home/config/claude-account"
  : > "$dir/fake/literal"
  out=$(run_control "$dir" "$id" relaunch --note "pin removed"); rc=$?
  expect_code 0 "$rc" "a relaunch after the pin is removed should succeed"$'\n'"$out"
  assert_no_grep "account=" "$dir/home/state/$id.meta" "a relaunch without a pin must drop the previous account from the record"
  assert_not_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR=" \
    "an unpinned replacement must launch exactly as before"
  pass "fm-control relaunch: the replacement follows the home's current worker account pin"
}

# add_listed_task <case-dir> <id> <recorded-account>: a live Claude ship
# recorded on <recorded-account> in a home declaring two signed-in accounts,
# first and second, plus a signed-out one.
add_listed_task() {
  local dir=$1 id=$2 recorded=$3
  add_ship_task "$dir" "$id" claude
  make_claude_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/first" "$dir/second" "$dir/signed-out"
  : > "$dir/first/.credentials.json"
  : > "$dir/second/.credentials.json"
  printf '%s\n' "$dir/first" "$dir/second" "$dir/signed-out" > "$dir/home/config/claude-accounts"
  [ -z "$recorded" ] || echo "account=$recorded" >> "$dir/home/state/$id.meta"
}

test_account_list_relaunch_reuses_the_recorded_account() {
  local dir out rc id=rl-list
  dir=$(new_case list-reuse "$id")
  add_listed_task "$dir" "$id" "$dir/first"
  out=$(run_control "$dir" "$id" relaunch --note "same account"); rc=$?
  expect_code 0 "$rc" "a relaunch under a list should reuse the recorded account"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/first" ] || fail "the relaunched record should keep the recorded account"
  assert_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR='$dir/first'" \
    "the replacement should launch under the recorded account"
  : > "$dir/fake/literal"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" "$id" --relaunch); rc=$?
  expect_code 0 "$rc" "a direct fm-spawn --relaunch under a list should reuse the recorded account"$'\n'"$out"
  assert_contains "$out" "account=$dir/first" "the direct relaunch should report the recorded account"
  pass "fm-control relaunch: a declared account list keeps the account the task records"
}

test_account_list_relaunch_moves_only_on_explicit_account() {
  local dir out rc id=rl-list-move
  dir=$(new_case list-move "$id")
  add_listed_task "$dir" "$id" "$dir/first"
  out=$(run_control "$dir" "$id" relaunch --account "$dir/second" --note "first is exhausted"); rc=$?
  expect_code 0 "$rc" "an explicit --account relaunch should move the task"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/second" ] || fail "the relaunched record should name the new account"
  assert_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR='$dir/second'" \
    "the replacement should launch under the explicitly chosen account"
  : > "$dir/fake/literal"
  out=$(run_control "$dir" "$id" relaunch --note "stay"); rc=$?
  expect_code 0 "$rc" "a later plain relaunch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/second" ] || fail "a later relaunch should keep the moved account"
  pass "fm-control relaunch: only an explicit --account moves a task to another declared account"
}

test_account_list_relaunch_refusals_happen_before_stop() {
  local dir out rc id=rl-list-refuse case_name recorded flag needle
  for case_name in undeclared newline signed-out unrecorded removed wrong-harness; do
    dir=$(new_case "list-refuse-$case_name" "$id")
    recorded="$dir/first"
    flag=()
    case "$case_name" in
      undeclared)
        flag=(--account "$dir/elsewhere")
        needle="account '$dir/elsewhere' is not declared in config/claude-accounts" ;;
      newline)
        flag=(--account "$dir/elsewhere"$'\n'"$dir/second")
        needle="--account must name one config/claude-accounts entry exactly, with no control characters" ;;
      signed-out)
        flag=(--account "$dir/signed-out")
        needle="config/claude-accounts pins Claude workers to $dir/signed-out, which is not signed in" ;;
      unrecorded)
        recorded=
        needle="must name one with --account" ;;
      removed)
        recorded="$dir/retired"
        needle="account '$dir/retired' is not declared in config/claude-accounts" ;;
      wrong-harness)
        flag=(--harness codex --account "$dir/second")
        needle="needs config/codex-accounts, which this home does not declare" ;;
    esac
    add_listed_task "$dir" "$id" "$recorded"
    cp "$dir/home/state/$id.meta" "$dir/meta-before"
    out=$(run_control "$dir" "$id" relaunch ${flag[@]+"${flag[@]}"} --note "refuse $case_name"); rc=$?
    expect_code 1 "$rc" "the $case_name relaunch must refuse"$'\n'"$out"
    assert_contains "$out" "$needle" "the $case_name refusal should say why"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "the $case_name refusal must happen before the running agent stops"
    [ ! -s "$dir/fake/literal" ] || fail "the $case_name refusal must send no lifecycle input"
    cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "the $case_name refusal must leave the task record untouched"
  done
  pass "fm-control relaunch: undeclared, newline-split, signed-out, unrecorded, retired, and wrong-runner accounts refuse before the old agent stops"
}

make_codex_auth_stub() {  # <case-dir>
  cat > "$1/fakebin/codex" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = login ] && [ "${2:-}" = status ] || exit 0
[ -f "${CODEX_HOME:-$HOME/.codex}/auth.json" ]
SH
  chmod +x "$1/fakebin/codex"
}

test_codex_account_list_relaunch_keeps_or_moves_the_recorded_account() {
  local dir out rc id=rl-codex-list
  dir=$(new_case codex-list "$id")
  add_ship_task "$dir" "$id" codex
  printf 'codex' > "$dir/fake/command"
  printf 'codex' > "$dir/fake/becomes"
  make_codex_auth_stub "$dir"
  mkdir -p "$dir/home/config" "$dir/first" "$dir/second" "$dir/signed-out"
  : > "$dir/first/auth.json"
  : > "$dir/second/auth.json"
  printf '%s\n' "$dir/first" "$dir/second" "$dir/signed-out" > "$dir/home/config/codex-accounts"
  echo "account=$dir/first" >> "$dir/home/state/$id.meta"
  out=$(run_control "$dir" "$id" relaunch --note "same account"); rc=$?
  expect_code 0 "$rc" "a Codex relaunch under a list should reuse the recorded account"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/first" ] || fail "the relaunched record should keep the recorded Codex account"
  assert_contains "$(cat "$dir/fake/literal")" "CODEX_HOME='$dir/first'" \
    "the replacement should launch under the recorded Codex home"
  : > "$dir/fake/literal"
  cp "$dir/home/state/$id.meta" "$dir/meta-before"
  out=$(run_control "$dir" "$id" relaunch --account "$dir/signed-out" --note "refuse"); rc=$?
  expect_code 1 "$rc" "a signed-out Codex account must refuse"$'\n'"$out"
  assert_contains "$out" "config/codex-accounts pins Codex workers to $dir/signed-out, which is not signed in" "the refusal should say why"
  [ "$(cat "$dir/fake/command")" = codex ] || fail "the refusal must happen before the running agent stops"
  cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "the refusal must leave the task record untouched"
  out=$(run_control "$dir" "$id" relaunch --account "$dir/second" --note "first is exhausted"); rc=$?
  expect_code 0 "$rc" "an explicit --account relaunch should move the Codex task"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" account)" = "$dir/second" ] || fail "the relaunched record should name the new Codex account"
  assert_contains "$(cat "$dir/fake/literal")" "CODEX_HOME='$dir/second'" \
    "the replacement should launch under the explicitly chosen Codex home"
  pass "fm-control relaunch: a Codex task keeps its recorded account, refuses a signed-out one before stopping, and moves only on --account"
}

test_secondmate_account_pin_follows_relaunch_and_refuses_before_stop() {
  local dir out rc id=rl-sm-acct harness file variable pin
  for harness in claude pi; do
    dir=$(new_case "sm-account-$harness" "$id")
    add_ship_task "$dir" "$id" "$harness"
    make_claude_auth_stub "$dir"
    cat > "$dir/fakebin/pi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --help) printf 'Options: --tui-mode\n' ;;
  auth)
    if grep -qx "$4" "$PI_CODING_AGENT_DIR/signed-in" 2>/dev/null; then
      printf '{"status":"ready"}\n'
    else
      printf '{"status":"not_ready","reason":"credentials_not_configured"}\n'
      exit 1
    fi ;;
esac
SH
    chmod +x "$dir/fakebin/pi"
    file=claude-account; variable=CLAUDE_CONFIG_DIR
    if [ "$harness" = pi ]; then file=pi-account; variable=PI_CODING_AGENT_DIR; fi
    printf '%s' "$harness" > "$dir/fake/command"
    printf '%s' "$harness" > "$dir/fake/becomes"
    mkdir -p "$dir/wt/state" "$dir/wt/data" "$dir/wt/bin" \
      "$dir/home/config/secondmate-accounts/$id" "$dir/primary" "$dir/mate" "$dir/new-mate"
    printf '%s\n' "$id" > "$dir/wt/.fm-secondmate-home"
    printf '# agents\n' > "$dir/wt/AGENTS.md"
    printf '# charter\n' > "$dir/wt/data/charter.md"
    printf '%s openai-codex/gpt-5.5\n' "$harness" > "$dir/home/config/secondmate-harness"
    {
      printf 'window=fmses:fm-%s\nendpoint_task_id=%s\n' "$id" "$id"
      printf 'worktree=%s\nproject=%s\nhome=%s\n' "$dir/wt" "$dir/wt" "$dir/wt"
      printf 'harness=%s\nkind=secondmate\nmode=secondmate\nyolo=off\nmodel=default\neffort=default\n' "$harness"
    } > "$dir/home/state/$id.meta"
    : > "$dir/primary/.credentials.json"
    : > "$dir/mate/.credentials.json"
    : > "$dir/new-mate/.credentials.json"
    printf 'openai-codex\n' > "$dir/primary/signed-in"
    printf 'openai-codex\n' > "$dir/mate/signed-in"
    printf 'openai-codex\n' > "$dir/new-mate/signed-in"
    printf '%s\n' "$dir/primary" > "$dir/home/config/$file"
    [ "$harness" = claude ] || printf 'openai-codex\n' >> "$dir/home/config/$file"
    pin="$dir/home/config/secondmate-accounts/$id/$file"
    printf '%s\n' "$dir/mate" > "$pin"
    [ "$harness" = claude ] || printf 'openai-codex\n' >> "$pin"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 0 "$rc" "the secondmate should relaunch on its $harness pin: $out"
    assert_contains "$(cat "$dir/fake/literal")" "$variable='$dir/mate'" "the replacement must use the mate's pin"
    [ "$(meta_field "$dir" "$id" account)" = "$dir/mate" ] || fail "the record must name the mate's account"
    printf '%s\n' "$dir/new-mate" > "$pin"
    [ "$harness" = claude ] || printf 'openai-codex\n' >> "$pin"
    : > "$dir/fake/literal"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 0 "$rc" "a changed durable pin should govern relaunch: $out"
    assert_contains "$(cat "$dir/fake/literal")" "$variable='$dir/new-mate'" "relaunch must not reuse the old recorded account"
    rm "$dir/new-mate/.credentials.json" "$dir/new-mate/signed-in"
    cp "$dir/home/state/$id.meta" "$dir/meta-before"
    : > "$dir/fake/literal"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 1 "$rc" "a signed-out mate account must refuse before stop"
    assert_contains "$out" "$pin" "the refusal must name the mate setting"
    assert_contains "$out" 'not signed in' "the refusal must name the reason"
    [ "$(cat "$dir/fake/command")" = "$harness" ] || fail "the running mate must remain alive"
    [ ! -s "$dir/fake/literal" ] || fail "the refused relaunch must send no lifecycle input"
    cmp -s "$dir/meta-before" "$dir/home/state/$id.meta" || fail "the refused relaunch must preserve metadata"
    rm "$pin"
    out=$(run_control "$dir" "$id" relaunch); rc=$?
    expect_code 0 "$rc" "removing the mate pin should restore the primary's pin: $out"
    assert_contains "$(cat "$dir/fake/literal")" "$variable='$dir/primary'" "an absent mate setting must restore the primary's pin"
  done
  pass "fm-control relaunch: mate pins are re-read for Claude and Pi, and unusable pins refuse before stopping the agent"
}

test_pi_exclude_tools_follow_the_relaunch() {
  local dir out rc id=rl-pi-excl
  dir=$(new_case pi-exclude "$id")
  add_ship_task "$dir" "$id" pi
  printf pi > "$dir/fake/command"
  printf pi > "$dir/fake/becomes"
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  mkdir -p "$dir/home/config"
  printf '%s\n' '# hide writes' 'mcp__srv__writeTool' 'mcp__srv__adminTool' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --note "keep exclusions"); rc=$?
  expect_code 0 "$rc" "a Pi relaunch with exclusions should succeed"$'\n'"$out"
  assert_contains "$(cat "$dir/fake/literal")" "--exclude-tools 'mcp__srv__writeTool,mcp__srv__adminTool'" \
    "the relaunched Pi worker must keep the home's tool exclusions"
  rm "$dir/home/config/crew-exclude-tools"
  : > "$dir/fake/literal"
  printf pi > "$dir/fake/command"
  out=$(run_control "$dir" "$id" relaunch --note "exclusions removed"); rc=$?
  expect_code 0 "$rc" "a Pi relaunch after the file is removed should succeed"$'\n'"$out"
  assert_not_contains "$(cat "$dir/fake/literal")" "--exclude-tools" \
    "a relaunch without the file must launch with no exclusions"
  pass "fm-control relaunch: a Pi replacement keeps the home's tool exclusions"
}

test_claude_exclude_tools_follow_the_relaunch() {
  local dir out rc id=rl-claude-excl
  dir=$(new_case claude-exclude "$id")
  add_ship_task "$dir" "$id" claude
  printf claude > "$dir/fake/command"
  printf claude > "$dir/fake/becomes"
  mkdir -p "$dir/home/config"
  printf '%s\n' '# hide unused schemas' 'Workflow' 'mcp__srv' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --note "keep exclusions"); rc=$?
  expect_code 0 "$rc" "a Claude relaunch with exclusions should succeed"$'\n'"$out"
  assert_contains "$(cat "$dir/fake/literal")" "--disallowedTools 'Workflow,mcp__srv' --append-system-prompt " \
    "the relaunched Claude worker must keep the home's tool exclusions"
  rm "$dir/home/config/crew-exclude-tools"
  : > "$dir/fake/literal"
  printf claude > "$dir/fake/command"
  out=$(run_control "$dir" "$id" relaunch --note "exclusions removed"); rc=$?
  expect_code 0 "$rc" "a Claude relaunch after the file is removed should succeed"$'\n'"$out"
  assert_not_contains "$(cat "$dir/fake/literal")" "--disallowedTools" \
    "a relaunch without the file must launch with no exclusions"
  pass "fm-control relaunch: a Claude replacement keeps the home's tool exclusions"
}

test_exclude_tools_refusals_happen_before_the_agent_stops() {
  local dir out rc id=rl-excl-refuse
  dir=$(new_case excl-refuse "$id")
  add_ship_task "$dir" "$id" pi
  printf pi > "$dir/fake/command"
  printf pi > "$dir/fake/becomes"
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  mkdir -p "$dir/home/config"
  printf '%s\n' 'two words' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --note "bad list"); rc=$?
  expect_code 1 "$rc" "a malformed exclusion list must refuse the relaunch"
  assert_contains "$out" "config/crew-exclude-tools has a malformed entry" "refusal must name the entry"
  [ "$(cat "$dir/fake/command")" = pi ] || fail "a malformed exclusion list stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch sent lifecycle input"
  printf '%s\n' 'mcp__srv__writeTool' > "$dir/home/config/crew-exclude-tools"
  out=$(run_control "$dir" "$id" relaunch --harness codex --note "switch runtime"); rc=$?
  expect_code 1 "$rc" "relaunching onto a runtime that cannot hide tools must refuse"
  assert_contains "$out" "config/crew-exclude-tools" "refusal must name the config file"
  [ "$(cat "$dir/fake/command")" = pi ] || fail "an unhonorable exclusion list stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch sent lifecycle input"
  pass "fm-control relaunch: exclusion-list refusals happen before the running agent stops"
}

test_explicit_model_wins_over_the_recorded_one() {
  local dir out rc
  dir=$(new_case explicit rl7)
  add_ship_task "$dir" rl7 claude
  out=$(run_control "$dir" rl7 relaunch --model sonnet --effort low --note "dialling down"); rc=$?
  expect_code 0 "$rc" "relaunch with explicit axes should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl7 model)" = sonnet ] || fail "an explicit model should be recorded"
  [ "$(meta_field "$dir" rl7 effort)" = low ] || fail "an explicit effort should be recorded"
  pass "fm-control relaunch: explicit model and effort win over the recorded ones"
}

test_relaunch_onto_an_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case badharness rl8)
  add_ship_task "$dir" rl8 claude
  out=$(run_control "$dir" rl8 relaunch --harness someagent --note "x"); rc=$?
  expect_code 1 "$rc" "an unverified target harness should refuse"
  assert_contains "$out" "not a verified harness" "the refusal should name the unverified adapter"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: refuses to relaunch onto an adapter with no verified mechanics"
}

test_prior_harness_turnend_registry_entry_is_cleared() {
  local dir auth
  dir=$(new_case grokauth rl9)
  add_ship_task "$dir" rl9 grok
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl9.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl9.turn-ended" > "$auth"
  printf 'grok' > "$dir/fake/command"
  printf 'grok' > "$dir/fake/becomes"
  run_control "$dir" rl9 relaunch --note "restart on the same runtime" >/dev/null
  [ ! -e "$auth" ] \
    || fail "the previous incarnation's turn-end registry entry must not outlive it"
  pass "fm-control relaunch: the retired incarnation's global turn-end token is revoked"
}

test_wiring_removal_failure_refuses_before_replacement_arm() {
  local dir hook out rc real_rm
  dir=$(new_case wiring-failure rl29)
  add_ship_task "$dir" rl29 claude
  hook="$dir/wt/.claude/settings.local.json"
  mkdir -p "${hook%/*}"
  printf '{}\n' > "$hook"
  real_rm=$(command -v rm)
  make_rm_failure_stub "$dir"
  out=$(FM_REAL_RM="$real_rm" FM_FAKE_RM_FAIL_PATH="$hook" \
    run_control "$dir" rl29 relaunch --note "retry after wiring cleanup"); rc=$?
  expect_code 1 "$rc" "an undeletable prior hook must fail closed"$'\n'"$out"
  assert_contains "$out" "could not retire claude wiring" \
    "the failure should identify prior wiring cleanup"
  [ -e "$hook" ] || fail "the fixture should retain the undeletable prior hook"
  assert_no_grep "Firstmate operational input waiting: read" "$dir/fake/literal" \
    "replacement launch must not be armed after wiring cleanup fails"
  [ "$(journal_field "$dir" rl29 phase)" = failed:launching ] \
    || fail "the transaction should record the partial launch failure"
  [ "$(journal_field "$dir" rl29 rollback)" = prior-record-kept ] \
    || fail "unpublished rollback should retain the live durable record"
  pass "fm-control relaunch: wiring cleanup failure refuses replacement arming"
}

test_turnend_auth_paths_are_owned_by_the_control_adapter() {
  local dir state grok_path kimi_path token_path
  dir=$(fm_test_tmproot fm-control-auth)
  state="$dir/state"
  mkdir -p "$state"
  printf 'fm.111111111111\n' > "$state/x.grok-turnend-token"
  printf 'fm.222222222222\n' > "$state/x.kimi-turnend-token"
  token_path=$(fm_control_harness_turnend_token_path grok "$state" x)
  [ "$token_path" = "$state/x.grok-turnend-token" ] \
    || fail "the grok token path should be computed without reading it"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok fm.111111111111)
  [ "$grok_path" = "$dir/gh/hooks/fm-turn-end.d/fm.111111111111" ] \
    || fail "grok's registry path should resolve under GROK_HOME, got '$grok_path'"
  kimi_path=$(HOME="$dir/kh" fm_control_harness_turnend_auth_path kimi fm.222222222222)
  [ "$kimi_path" = "$dir/kh/.kimi-code/fm-turn-end.d/fm.222222222222" ] \
    || fail "kimi's registry path should resolve under the home store, got '$kimi_path'"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok 'not a token/../..')
  [ -z "$grok_path" ] || fail "a malformed token must resolve to no path, got '$grok_path'"
  pass "fm-control-lib: one owner resolves each harness's turn-end registry entry, and refuses a malformed token"
}

test_secondmate_relaunch_picks_up_the_configured_harness_pin() {
  local dir home out rc
  dir=$(new_case smpin sm3)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'codex some-model high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm3"
  printf '# secondmate brief\n' > "$home/data/sm3/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm3\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm3"
    echo "endpoint_task_id=sm3"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm3.meta"
  printf '%s\n' "fm-sm3" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm3 relaunch); rc=$?
  expect_code 0 "$rc" "a configured secondmate harness should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm3 to_harness)" = codex ] \
    || fail "a secondmate relaunch should pick up the configured harness pin, got '$(journal_field "$dir" sm3 to_harness)'"
  [ "$(journal_field "$dir" sm3 to_model)" = some-model ] \
    || fail "the configured model token should come with the pin"
  [ "$(journal_field "$dir" sm3 to_effort)" = high ] \
    || fail "the configured effort token should come with the pin"
  assert_not_contains "$out" "not a verified harness" "codex is a verified harness"
  pass "fm-control relaunch: a secondmate relaunch re-resolves its durable configured harness pin"
}

# The relaunch half of the opt-in scope: a pin file that declares no
# "mate <id>:" line is read exactly as it was before that grammar existed, so a
# second default line and a fourth token must not stop the relaunch. The mate
# still lands on the first line's runtime.
test_secondmate_relaunch_with_a_legacy_pin_file_uses_the_first_line() {
  local dir home out rc
  dir=$(new_case smlegacy sml2)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sml2"
  printf 'codex some-model high extra\ngrok other-model low\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sml2/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sml2\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sml2"
    echo "endpoint_task_id=sml2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sml2.meta"
  printf '%s\n' "fm-sml2" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sml2 relaunch); rc=$?
  expect_code 0 "$rc" "a legacy pin file must not refuse a secondmate relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sml2 to_harness)" = codex ] \
    || fail "the relaunch should take the first line's harness, got '$(journal_field "$dir" sml2 to_harness)'"
  [ "$(journal_field "$dir" sml2 to_model)" = some-model ] \
    || fail "the relaunch should take the first line's model token, got '$(journal_field "$dir" sml2 to_model)'"
  [ "$(journal_field "$dir" sml2 to_effort)" = high ] \
    || fail "the relaunch should take the first line's effort token, got '$(journal_field "$dir" sml2 to_effort)'"
  pass "fm-control relaunch: a legacy secondmate pin file still relaunches the mate onto its first line"
}

test_secondmate_claude_relaunch_keeps_local_settings() {
  local dir home prior settings out rc
  dir=$(new_case smlocal sml)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sml"
  printf 'codex\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sml/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-local-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin" "$dir/smhome/.claude"
  printf 'sml\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  prior='{"permissions":{"allow":["Bash(echo hi)"]}}'
  printf '%s\n' "$prior" > "$dir/smhome/.claude/settings.local.json"
  printf '%s\n' '{"feedbackDrafts":"on"}' > "$home/state/sml.claude-settings.json"
  printf 'gen=retired\n' > "$dir/smhome/.fm-busy-stop"
  {
    echo "window=fmses:fm-sml"
    echo "endpoint_task_id=sml"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sml.meta"
  printf '%s\n' "fm-sml" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sml relaunch); rc=$?
  expect_code 0 "$rc" "a claude secondmate relaunch should retire wiring without touching local settings"$'\n'"$out"
  settings="$dir/smhome/.claude/settings.local.json"
  [ "$(cat "$settings")" = "$prior" ] \
    || fail "relaunch rewrote the mate home's settings.local.json"
  [ ! -e "$home/state/sml.claude-settings.json" ] \
    || fail "relaunch left the retired claude settings file in place"
  [ ! -e "$dir/smhome/.fm-busy-stop" ] \
    || fail "relaunch left the retired Stop pointer in the mate home"
  pass "fm-control relaunch: a claude secondmate keeps settings.local.json and retires the state settings file and the Stop pointer"
}

# The captain's per-mate override line must win at the relaunch decision, so a
# later change to the default pin cannot migrate a mate that has its own runtime
# ruling onto the default. Synthetic mate ids only - no real home's pin values.
test_secondmate_relaunch_lands_on_the_per_mate_pin() {
  local dir home out rc
  dir=$(new_case smpinmate smp1)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smp1"
  printf 'codex default-model high\nmate smp1: claude mate-model xhigh\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smp1/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'smp1\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smp1"
    echo "endpoint_task_id=smp1"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=codex"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smp1.meta"
  printf '%s\n' "fm-smp1" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'claude' > "$dir/fake/becomes"
  out=$(run_control "$dir" smp1 relaunch); rc=$?
  expect_code 0 "$rc" "a per-mate pin should relaunch that mate onto its own runtime"$'\n'"$out"
  [ "$(journal_field "$dir" smp1 to_harness)" = claude ] \
    || fail "the mate's own override should win over the default pin, got '$(journal_field "$dir" smp1 to_harness)'"
  [ "$(journal_field "$dir" smp1 to_model)" = mate-model ] \
    || fail "the override's model token should be used, got '$(journal_field "$dir" smp1 to_model)'"
  [ "$(journal_field "$dir" smp1 to_effort)" = xhigh ] \
    || fail "the override's effort token should be used, got '$(journal_field "$dir" smp1 to_effort)'"
  pass "fm-control relaunch: a mate with a per-mate override line lands on that override, not the default pin"
}

# A mate with no override line keeps resolving through the default line, so
# adding the override grammar cannot change any other mate's resolution.
test_secondmate_relaunch_uses_the_default_for_an_unpinned_mate() {
  local dir home out rc
  dir=$(new_case smdefault smp2)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smp2"
  printf 'codex default-model high\nmate some-other-mate: claude opus max\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smp2/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'smp2\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smp2"
    echo "endpoint_task_id=smp2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=codex"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smp2.meta"
  printf '%s\n' "fm-smp2" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" smp2 relaunch); rc=$?
  expect_code 0 "$rc" "an unpinned mate should relaunch onto the default pin"$'\n'"$out"
  [ "$(journal_field "$dir" smp2 to_harness)" = codex ] \
    || fail "a mate with no override must take the default harness, got '$(journal_field "$dir" smp2 to_harness)'"
  [ "$(journal_field "$dir" smp2 to_model)" = default-model ] \
    || fail "the default model token should be used, got '$(journal_field "$dir" smp2 to_model)'"
  [ "$(journal_field "$dir" smp2 to_effort)" = high ] \
    || fail "the default effort token should be used, got '$(journal_field "$dir" smp2 to_effort)'"
  pass "fm-control relaunch: a mate with no override line still resolves the default pin"
}

# A pin file this home cannot parse must stop the relaunch, because the
# alternative is launching the mate onto whatever it happened to run last time -
# the silent migration the override grammar exists to prevent.
test_secondmate_relaunch_refuses_an_unreadable_configured_pin_before_stop() {
  local dir home out rc
  dir=$(new_case smbadminpin smp3)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/smp3"
  printf 'codex default-model high\nmate smp3: claude mate-model xhigh\nmate smp3: grok other-model max\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/smp3/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'smp3\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-smp3"
    echo "endpoint_task_id=smp3"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/smp3.meta"
  printf '%s\n' "fm-smp3" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" smp3 relaunch); rc=$?
  expect_code 1 "$rc" "an unparseable configured pin must refuse the relaunch"$'\n'"$out"
  assert_contains "$out" "config/secondmate-harness" \
    "the refusal should name the pin file the mate cannot be resolved from"
  assert_contains "$out" "line 3" "the refusal should name the offending line"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a refused relaunch must not stop or replace the running agent"
  [ "$(meta_field "$dir" smp3 harness)" = claude ] \
    || fail "a refused relaunch must leave the durable record on the recorded harness"
  pass "fm-control relaunch: an unparseable secondmate pin refuses before anything is stopped"
}

test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop() {
  local dir home out rc
  dir=$(new_case invalid-effort sm6)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm6"
  printf 'codex some-model impossible\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sm6/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm6\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm6"
    echo "endpoint_task_id=sm6"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm6.meta"
  printf '%s\n' "fm-sm6" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm6 relaunch); rc=$?
  expect_code 0 "$rc" "an invalid configured effort should be ignored before stop"$'\n'"$out"
  assert_contains "$out" "effort token 'impossible'" \
    "relaunch should surface the same warning as a normal secondmate spawn"
  [ "$(journal_field "$dir" sm6 to_effort)" = default ] \
    || fail "invalid configured effort should normalize to default"
  pass "fm-control relaunch: invalid configured effort is ignored before stop"
}

# muse is a verified adapter, but only for crewmates and scouts: it has no
# primary supervision protocol, so bin/fm-spawn.sh refuses it for a secondmate.
# That refusal alone is not enough here, because the launch owner is reached
# only AFTER the running agent has been stopped - a secondmate would be left
# with no agent at all. The control plane asks the same capability question
# before it touches anything, so the refusal lands while the agent is still up.
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop() {
  local dir home out rc
  dir=$(new_case smkind sm7)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm7"
  printf '# secondmate brief\n' > "$home/data/sm7/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm7\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm7"
    echo "endpoint_task_id=sm7"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm7.meta"
  printf '%s\n' "fm-sm7" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm7 relaunch --harness muse); rc=$?
  expect_code 1 "$rc" "a crewmate-only adapter should refuse a secondmate relaunch"
  assert_contains "$out" "not verified to run a secondmate task" \
    "the refusal should name the kind the adapter cannot run"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "the refusal must land before the running agent is stopped"
  [ "$(meta_field "$dir" sm7 harness)" = claude ] \
    || fail "a refused relaunch must leave the durable record on the recorded harness"
  pass "fm-control relaunch: an adapter unverified for this task kind refuses before the agent is stopped"
}

test_explicit_secondmate_harness_ignores_configured_profile_axes() {
  local dir home out rc
  dir=$(new_case smexplicit sm4)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude opus high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm4"
  printf '# secondmate brief\n' > "$home/data/sm4/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm4\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm4"
    echo "endpoint_task_id=sm4"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=opus"
    echo "effort=high"
    echo "home=$dir/smhome"
  } > "$home/state/sm4.meta"
  printf '%s\n' "fm-sm4" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm4 relaunch --harness codex); rc=$?
  expect_code 0 "$rc" "an explicit secondmate harness should relaunch"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 model)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured model"
  [ "$(meta_field "$dir" sm4 effort)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured effort"
  printf 'claude opus high\nmate sm4: claude opus high\nmate sm4: codex other-model max\n' > "$home/config/secondmate-harness"
  out=$(run_control "$dir" sm4 relaunch --harness codex --model explicit-model --effort xhigh); rc=$?
  expect_code 0 "$rc" "an explicit profile must ignore an unreadable configured pin"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 harness)" = codex ] \
    || fail "the explicit harness must be published"
  [ "$(meta_field "$dir" sm4 model)" = explicit-model ] \
    || fail "the explicit model must be published"
  [ "$(meta_field "$dir" sm4 effort)" = xhigh ] \
    || fail "the explicit effort must be published"
  # The same explicit profile must succeed whatever the file holds, including a
  # legacy file whose later lines and fourth token the strict rules would have
  # rejected, and a file with no usable line at all.
  printf 'claude opus high extra\ngrok other-model low\n' > "$home/config/secondmate-harness"
  out=$(run_control "$dir" sm4 relaunch --harness codex --model explicit-model --effort xhigh); rc=$?
  expect_code 0 "$rc" "an explicit profile must ignore a legacy configured pin"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 harness)" = codex ] \
    || fail "the explicit harness must be published"
  [ "$(meta_field "$dir" sm4 model)" = explicit-model ] \
    || fail "the explicit model must be published"
  [ "$(meta_field "$dir" sm4 effort)" = xhigh ] \
    || fail "the explicit effort must be published"
  printf '# only a comment\n' > "$home/config/secondmate-harness"
  out=$(run_control "$dir" sm4 relaunch --harness codex --model explicit-model --effort xhigh); rc=$?
  expect_code 0 "$rc" "an explicit profile must ignore a configured pin with no usable line"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 harness)" = codex ] \
    || fail "the explicit harness must be published"
  [ "$(meta_field "$dir" sm4 model)" = explicit-model ] \
    || fail "the explicit model must be published"
  [ "$(meta_field "$dir" sm4 effort)" = xhigh ] \
    || fail "the explicit effort must be published"
  pass "fm-control relaunch: explicit secondmate harness resets unnamed profile axes"
}

test_ship_relaunch_ignores_the_crew_harness_config() {
  local dir out
  dir=$(new_case crewcfg rl20)
  add_ship_task "$dir" rl20 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  out=$(run_control "$dir" rl20 relaunch --note "same worker, same runtime")
  assert_contains "$out" "harness=claude from=claude" \
    "a ship relaunch must keep its recorded harness rather than re-reading crew config"
  [ "$(meta_field "$dir" rl20 harness)" = claude ] \
    || fail "a ship relaunch must not silently move onto the configured crew harness"
  pass "fm-control relaunch: a ship task keeps its recorded harness instead of re-reading crew config"
}

test_spawn_relaunch_without_a_harness_reuses_the_recorded_one() {
  local dir out
  dir=$(new_case spawnharness rl21)
  add_ship_task "$dir" rl21 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl21 --relaunch)
  [ "$(meta_field "$dir" rl21 harness)" = claude ] \
    || fail "fm-spawn --relaunch without --harness must reuse the recorded harness, got '$(meta_field "$dir" rl21 harness)'"
  assert_contains "$out" "spawned rl21 harness=claude" "the launch should report the recorded harness"
  pass "fm-spawn --relaunch: with no explicit harness it reuses the task's recorded one, never the crew default"
}

# A promoted scout records kind=ship and a custom ship branch in its meta, but
# its brief is the scout scaffold: it never gained a Ship branch line, and a
# relaunch cannot regenerate the brief (--branch-prefix is refused there). The
# recorded branch is authoritative, so the relaunch must proceed on it.
test_spawn_relaunch_of_promoted_scout_uses_the_recorded_branch() {
  local dir out
  dir=$(new_case promotebranch rl42)
  add_ship_task "$dir" rl42 claude
  printf 'branch=fix/rl42\n' >> "$dir/home/state/rl42.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl42 --relaunch)
  assert_contains "$out" "spawned rl42" "the relaunch should complete on the recorded branch"
  assert_contains "$out" "records no ship branch" "the brief gap should be reported, not silent"
  assert_contains "$out" "recorded branch fix/rl42" "the relaunch should name the branch it adopted"
  [ "$(meta_field "$dir" rl42 branch)" = "fix/rl42" ] \
    || fail "the recorded branch must survive the relaunch"
  pass "fm-spawn --relaunch: a promoted scout with a recorded custom branch relaunches on it instead of being refused"
}

test_promoted_scout_relaunch_receives_the_current_delivery_contract() {
  local dir home id brief launch out mode rule
  for mode in no-mistakes direct-PR local-only; do
    id="rl-promoted-${mode}"
    dir=$(new_case "promoted-scout-$mode" "$id")
    home="$dir/home"
    fm_git_worktree "$dir/proj" "$dir/wt" "task-$id"
    FM_HOME="$home" "$BRIEF" "$id" firstmate --scout >/dev/null \
      || fail "$mode: could not scaffold the scout brief"
    brief="$home/data/$id/brief.md"
    sed 's/{TASK}/Fix the promotion relaunch contract./; s/{FIRSTMATE_SPEC}/Preserve the current delivery mode./' \
      "$brief" > "$brief.filled"
    mv "$brief.filled" "$brief"
    {
      echo "window=fmses:fm-$id"
      echo "endpoint_task_id=$id"
      echo "worktree=$dir/wt"
      echo "project=$dir/proj"
      echo "harness=claude"
      echo "kind=scout"
      echo "tasktmp=/tmp/fm-$id"
      echo "model=default"
      echo "effort=default"
    } > "$home/state/$id.meta"
    printf '%s\n' "fm-$id" > "$dir/fake/windows"
    printf '%s' "$dir/wt" > "$dir/fake/cwd"

    out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      "$PROMOTE" "$id" --mode "$mode" --yolo off 2>&1) \
      || fail "$mode: scout promotion should succeed: $out"
    assert_grep 'This is a SCOUT task' "$brief" \
      "$mode: the reproduction fixture lost the original scout delivery text"
    assert_grep 'Never push to any remote and never open a PR' "$brief" \
      "$mode: the reproduction fixture lost the stale scout prohibition"

    printf 'zsh' > "$dir/fake/command"
    out=$(run_spawn "$dir" "$id" --relaunch) \
      || fail "$mode: promoted scout relaunch should succeed: $out"
    launch="$home/data/$id/launch-brief.md"
    assert_grep "This task is now kind=ship with mode=$mode" "$launch" \
      "$mode: the replacement launch did not receive the promoted task identity"
    assert_grep 'Any earlier "Never push" or scout-only delivery language in this file is superseded' "$launch" \
      "$mode: the replacement launch left the stale scout prohibition readable at face value"
    case "$mode" in
      direct-PR)
        rule="1. Never push to the default branch (push only your \`fm/$id\` branch). Never merge a PR." ;;
      local-only)
        rule="1. Never push to any remote and never open a PR. Work only on your \`fm/$id\` branch; firstmate handles the merge into local \`main\`." ;;
      *)
        rule='1. Never push to the default branch. Never merge a PR.' ;;
    esac
    assert_grep "$rule" "$launch" \
      "$mode: the replacement launch did not receive the current ship push and merge safety rule"
    assert_grep "git checkout -b fm/$id" "$launch" \
      "$mode: the replacement launch did not receive its promoted branch name"
    assert_grep 'Inventory this worktree' "$launch" \
      "$mode: the replacement launch did not receive the scratch-state inventory step"
    assert_grep 'Carry over only the intended fix changes' "$launch" \
      "$mode: the replacement launch did not receive the carry-over boundary"
    assert_grep "Delivery contract: mode=$mode" "$launch" \
      "$mode: the replacement launch did not receive the actual ship delivery mode"
  done
  pass "fm-promote/fm-spawn --relaunch: the current ship contract supersedes stale scout delivery text"
}

# fm-spawn arms per-task wiring on harness PREFIXES, because a task launched
# from a raw command records that command's basename rather than the exact
# adapter name. Retirement must resolve the same way, or a task recorded as
# `grok-2` would have its turn-end token and hook pointer armed and never
# retired - leaving a registry entry that outlives the agent that owned it.
test_prefixed_prior_harness_wiring_is_still_retired() {
  local dir auth
  dir=$(new_case prefixwiring rl30)
  add_ship_task "$dir" rl30 grok-2
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl30.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl30.turn-ended" > "$auth"
  printf 'token=fm.abcdefabcdef\n' > "$dir/wt/.fm-grok-turnend"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl30 --relaunch --harness claude >/dev/null
  [ ! -e "$auth" ] \
    || fail "a prefixed prior harness must still have its turn-end registry entry revoked"
  [ ! -e "$dir/home/state/rl30.grok-turnend-token" ] \
    || fail "a prefixed prior harness must still have its private token retired"
  [ ! -e "$dir/wt/.fm-grok-turnend" ] \
    || fail "a prefixed prior harness must still have its worktree hook pointer removed"
  pass "fm-spawn --relaunch: wiring armed under a prefixed harness name is still retired"
}

# muse installs no hook; its busy source is its own session event log, bound to
# the pane by two firstmate-owned sidecars. Relaunching AWAY from muse must
# retire that binding, or a retired incarnation's session pin outlives the agent
# that produced it.
test_muse_session_binding_is_retired_on_a_harness_switch() {
  local dir
  dir=$(new_case musewiring rl31)
  add_ship_task "$dir" rl31 muse
  printf 'sessions_root=/nonexistent\nworkspace_root=%s\nbinding_id=1.2.3\n' "$dir/wt" \
    > "$dir/home/state/rl31.muse-session"
  printf '/nonexistent/session.jsonl\n' > "$dir/home/state/rl31.muse-session-current"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl31 --relaunch --harness claude >/dev/null
  [ ! -e "$dir/home/state/rl31.muse-session" ] \
    || fail "the retired muse incarnation's session binding must not outlive it"
  [ ! -e "$dir/home/state/rl31.muse-session-current" ] \
    || fail "the retired muse incarnation's resolved session pin must not outlive it"
  pass "fm-spawn --relaunch: switching away from muse retires its session binding"
}

test_cursor_session_binding_is_retired_on_a_harness_switch() {
  local dir
  dir=$(new_case cursorwiring rl35)
  add_ship_task "$dir" rl35 cursor
  printf 'workspace=%s\nprior_conversation=old-conversation\n' "$dir/wt" \
    > "$dir/home/state/rl35.cursor-session"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl35 --relaunch --harness claude >/dev/null
  [ ! -e "$dir/home/state/rl35.cursor-session" ] \
    || fail "the retired cursor incarnation's session binding must not outlive it"
  pass "fm-spawn --relaunch: switching away from cursor retires its session binding"
}

# --- 3 and 4. refusals before the agent is touched ---------------------------

test_missing_worktree_refuses_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nowt rl10)
  add_ship_task "$dir" rl10 claude
  rm -rf "$dir/wt"
  out=$(run_control "$dir" rl10 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "a missing worktree should refuse"
  assert_contains "$out" "recorded worktree" "the refusal should name the missing local copy"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  pass "fm-control relaunch: an unaccountable local copy refuses before the agent is touched"
}

# A restart must never put a worker back in a primary home or a
# repository's primary checkout; the recorded worktree is the only launch cwd.
test_relaunch_refuses_a_recorded_worktree_that_is_the_primary_home() {
  local dir out rc
  dir=$(new_case homewt rl11)
  add_ship_task "$dir" rl11 claude
  sed -i.bak "s#^worktree=.*#worktree=$dir/home#" "$dir/home/state/rl11.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl11 --relaunch 2>&1); rc=$?
  expect_code 1 "$rc" "a worktree that is the primary home should refuse"
  assert_contains "$out" "primary home or checkout" "the refusal should name the primary home"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must launch nothing"
  pass "fm-spawn --relaunch: a recorded worktree that is the primary home refuses"
}

test_relaunch_refuses_a_recorded_worktree_that_is_the_project_primary_checkout() {
  local dir out rc
  dir=$(new_case projwt rl12)
  add_ship_task "$dir" rl12 claude
  sed -i.bak "s#^worktree=.*#worktree=$dir/proj#" "$dir/home/state/rl12.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl12 --relaunch 2>&1); rc=$?
  expect_code 1 "$rc" "a worktree that is the project primary checkout should refuse"
  assert_contains "$out" "primary home or checkout" "the refusal should name the primary checkout"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must launch nothing"
  pass "fm-spawn --relaunch: a recorded worktree that is the project primary checkout refuses"
}

# Inherited Git location overrides must not disguise the primary checkout:
# a linked worktree's GIT_DIR plus the primary checkout as GIT_WORK_TREE would
# make the git-dir and common-dir probes disagree.
test_relaunch_refuses_the_primary_checkout_under_inherited_git_overrides() {
  local dir out rc linked_gd
  dir=$(new_case projwtenv rl13)
  add_ship_task "$dir" rl13 claude
  linked_gd=$(git -C "$dir/wt" rev-parse --absolute-git-dir)
  sed -i.bak "s#^worktree=.*#worktree=$dir/proj#" "$dir/home/state/rl13.meta"
  printf 'zsh' > "$dir/fake/command"
  out=$(GIT_DIR="$linked_gd" GIT_WORK_TREE="$dir/proj" run_spawn "$dir" rl13 --relaunch 2>&1); rc=$?
  expect_code 1 "$rc" "the primary checkout should refuse even under inherited GIT_DIR/GIT_WORK_TREE"
  assert_contains "$out" "primary home or checkout" "the refusal should name the primary checkout"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must launch nothing"
  pass "fm-spawn --relaunch: inherited Git overrides do not hide the project primary checkout"
}

test_missing_instructions_refuse_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nobrief rl11)
  add_ship_task "$dir" rl11 claude
  rm -f "$dir/home/data/rl11/brief.md"
  out=$(run_control "$dir" rl11 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "missing instructions should refuse"
  assert_contains "$out" "no instructions" "the refusal should name the missing instructions"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a worker with nothing to work from is never launched"
}

test_checkpoint_refusal_leaves_the_record_byte_identical() {
  local dir before after out rc
  dir=$(new_case bytes rl12)
  add_ship_task "$dir" rl12 claude
  before=$(cat "$dir/home/state/rl12.meta")
  rm -rf "$dir/wt/.git"
  out=$(run_control "$dir" rl12 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "a checkpoint refusal"
  assert_contains "$out" "relaunch_failure=prelaunch" "checkpoint refusal did not classify the untouched agent"
  after=$(cat "$dir/home/state/rl12.meta")
  [ "$before" = "$after" ] || fail "a refused relaunch must leave the durable record byte-identical"
  pass "fm-control relaunch: a refusal before the agent is stopped leaves the durable record untouched"
}

test_checkpoint_refuses_uninspectable_head_and_status() {
  local dir out rc real_git
  real_git=$(command -v git)

  dir=$(new_case badhead rl22)
  add_ship_task "$dir" rl22 claude
  make_git_failure_stub "$dir"
  out=$(FM_REAL_GIT="$real_git" FM_FAKE_GIT_FAILURE=head \
    run_control "$dir" rl22 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable HEAD should refuse"
  assert_contains "$out" "relaunch_failure=prelaunch" "HEAD refusal did not classify prelaunch failure"
  assert_contains "$out" "HEAD cannot be inspected" "the refusal should name the failed HEAD proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "HEAD inspection failure must not stop the agent"

  dir=$(new_case badstatus rl23)
  add_ship_task "$dir" rl23 claude
  make_git_failure_stub "$dir"
  out=$(FM_REAL_GIT="$real_git" FM_FAKE_GIT_FAILURE=status \
    run_control "$dir" rl23 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable worktree status should refuse"
  assert_contains "$out" "relaunch_failure=prelaunch" "status refusal did not classify prelaunch failure"
  assert_contains "$out" "status cannot be inspected" "the refusal should name the failed dirty-state proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "status inspection failure must not stop the agent"
  pass "fm-control relaunch: checkpoint inspection failures refuse before stopping"
}

# --- 5. failure after the agent is stopped -----------------------------------

test_launch_failure_keeps_the_prior_record_and_reports_it() {
  local dir out rc before
  dir=$(new_case rollback rl13)
  add_ship_task "$dir" rl13 claude
  before=$(cat "$dir/home/state/rl13.meta")
  # The endpoint's shell is not in the recorded worktree, so the launch owner
  # refuses AFTER the previous agent has already been stopped.
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  out=$(run_control "$dir" rl13 relaunch --harness codex --note "carry this forward"); rc=$?
  expect_code 1 "$rc" "a failed launch should fail closed"$'\n'"$out"
  assert_contains "$out" "no agent is running" "the failure should say no agent is running"
  assert_contains "$out" "relaunch_failure=launch" "the stopped replacement failure lacked its confirmation"
  assert_contains "$out" "$dir/wt" "the failure should say where the work is preserved"
  [ "$(cat "$dir/home/state/rl13.meta")" = "$before" ] \
    || fail "a failed launch must keep the prior durable record"
  [ "$(journal_field "$dir" rl13 phase)" = "failed:launching" ] \
    || fail "the journal should record the failed phase, got '$(journal_field "$dir" rl13 phase)'"
  [ "$(journal_field "$dir" rl13 rollback)" = "prior-record-kept" ] \
    || fail "the journal should record what the rollback did"
  assert_grep "carry this forward" "$dir/home/data/rl13/brief.md" \
    "the progress note must survive so a later recovery still has it"
  pass "fm-control relaunch: a launch failure after the stop keeps the prior record and reports the real state"
}

test_prepublication_failure_keeps_concurrent_durable_metadata() {
  local dir control_pid link_out rc i=0
  dir=$(new_case rollback-race rl30)
  add_ship_task "$dir" rl30 claude
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  FM_FAKE_CWD_RACE_READY="$dir/cwd-race-ready" \
    run_control "$dir" rl30 relaunch --harness codex --note "preserve concurrent metadata" \
      > "$dir/control.out" &
  control_pid=$!
  while [ ! -e "$dir/cwd-race-ready" ] && [ "$i" -lt 200 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$dir/cwd-race-ready" ] || {
    kill "$control_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch did not reach its pre-publication endpoint check"
  }
  link_out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    "$X_LINK" rl30 request-30 --carry-count 2 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 2>&1); rc=$?
  expect_code 0 "$rc" "concurrent durable metadata publication should succeed"$'\n'"$link_out"
  wait "$control_pid"; rc=$?
  expect_code 1 "$rc" "the staged pre-publication launch failure should fail closed"
  [ "$(meta_field "$dir" rl30 x_request)" = request-30 ] \
    || fail "rollback erased the concurrent X request"
  [ "$(meta_field "$dir" rl30 x_followups)" = 2 ] \
    || fail "rollback erased the concurrent follow-up count"
  [ "$(journal_field "$dir" rl30 rollback)" = prior-record-kept ] \
    || fail "pre-publication rollback should leave the live record untouched"
  pass "fm-control relaunch: unpublished rollback keeps concurrent durable metadata"
}

test_post_publication_launch_failure_keeps_the_new_record() {
  local dir out rc
  dir=$(new_case published rl24)
  add_ship_task "$dir" rl24 claude
  printf 'codex' > "$dir/fake/becomes"
  out=$(FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START=1 \
    run_control "$dir" rl24 relaunch --harness codex --note "keep the published record"); rc=$?
  expect_code 1 "$rc" "a post-publication launch failure should fail closed"$'\n'"$out"
  assert_not_contains "$out" "relaunch_failure=launch" "an uncertain published replacement claimed confirmed failure"
  [ "$(meta_field "$dir" rl24 harness)" = codex ] \
    || fail "a published replacement record must not be rewritten to the prior harness"
  [ -n "$(meta_field "$dir" rl24 control_relaunch_tx)" ] \
    || fail "the published replacement record should identify its relaunch transaction"
  [ "$(journal_field "$dir" rl24 rollback)" = none-new-record-kept ] \
    || fail "the journal should record that the published replacement record was kept"
  pass "fm-control relaunch: post-publication failure keeps the new durable record"
}

test_stop_transport_failure_reconciles_a_dead_agent() {
  local dir out rc
  dir=$(new_case stopfail rl25)
  add_ship_task "$dir" rl25 claude
  out=$(FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP=1 \
    run_control "$dir" rl25 relaunch --note "preserve this after stop"); rc=$?
  expect_code 1 "$rc" "a stop transport failure should fail closed"$'\n'"$out"
  [ "$(cat "$dir/fake/command")" = zsh ] || fail "the fixture should stop the old agent before reporting transport failure"
  [ "$(journal_field "$dir" rl25 phase)" = failed:stopping ] \
    || fail "the journal should retain the pre-stop phase on a partial stop"
  [ "$(journal_field "$dir" rl25 rollback)" = prior-record-kept-agent-dead ] \
    || fail "rollback should reconcile the observed dead agent"
  assert_contains "$out" "relaunch_failure=launch" "a confirmed stopped agent was reported as a prelaunch refusal"
  assert_not_contains "$out" "relaunch_failure=prelaunch" "a confirmed stopped agent kept its old-seat signal"
  assert_contains "$out" "no agent is running" "the failure should report the reconciled dead state"
  assert_grep "preserve this after stop" "$dir/home/data/rl25/brief.md" \
    "the progress note should survive once the old agent has stopped"
  pass "fm-control relaunch: partial stop reconciles actual agent state"
}

test_complete_journal_failure_rolls_back_from_durable_phase() {
  local dir out rc real_mv
  dir=$(new_case completejournal rl27)
  add_ship_task "$dir" rl27 claude
  printf 'codex' > "$dir/fake/becomes"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL=1 \
    run_control "$dir" rl27 relaunch --harness codex --note "keep durable phase honest"); rc=$?
  expect_code 1 "$rc" "a failed complete journal replacement should fail closed"$'\n'"$out"
  [ "$(journal_field "$dir" rl27 phase)" = failed:launching ] \
    || fail "rollback should start from the last durable launching phase"
  [ "$(journal_field "$dir" rl27 rollback)" = none-new-agent-confirmed ] \
    || fail "rollback should retain the confirmed-running replacement"
  [ "$(meta_field "$dir" rl27 harness)" = codex ] \
    || fail "journal failure must not rewrite the published replacement record"
  assert_contains "$out" "replacement is running" \
    "journal failure should report the confirmed-running replacement"
  assert_not_contains "$out" "no running agent could be confirmed" \
    "journal failure should not contradict the confirmed agent state"
  pass "fm-control relaunch: failed journal replacement preserves durable phase"
}

test_prepublication_abort_retires_replacement_wiring_and_busy_state() {
  local dir out rc real_mv meta
  dir=$(new_case prepublishcleanup rl28)
  add_ship_task "$dir" rl28 claude
  meta="$dir/home/state/rl28.meta"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_META_PUBLISH_MV_FAIL="$meta" \
    run_control "$dir" rl28 relaunch --note "clean partial replacement state"); rc=$?
  expect_code 1 "$rc" "a failed metadata publication should fail closed"$'\n'"$out"
  [ "$(meta_field "$dir" rl28 harness)" = claude ] \
    || fail "a failed publication should retain the prior durable record"
  [ ! -e "$dir/wt/.claude/settings.local.json" ] \
    || fail "an aborted replacement should remove its harness wiring"
  [ ! -e "$dir/home/state/rl28.busy-gen" ] \
    || fail "an aborted replacement should retire its busy generation"
  [ ! -e "$dir/home/state/rl28.busy-state" ] \
    || fail "an aborted replacement should remove its seeded busy record"
  [ "$(journal_field "$dir" rl28 rollback)" = prior-record-kept ] \
    || fail "the journal should record the unpublished replacement rollback"
  pass "fm-spawn relaunch: prepublication abort removes replacement state"
}

test_journal_records_the_checkpoint_it_proved() {
  local dir head
  dir=$(new_case journal rl14)
  add_ship_task "$dir" rl14 claude
  printf 'scratch\n' > "$dir/wt/uncommitted.txt"
  head=$(git -C "$dir/wt" rev-parse HEAD)
  run_control "$dir" rl14 relaunch --note "keeping the scratch file" >/dev/null
  [ "$(journal_field "$dir" rl14 worktree_head)" = "$head" ] \
    || fail "the checkpoint should record the head it preserved"
  [ "$(journal_field "$dir" rl14 worktree_dirty)" = yes ] \
    || fail "the checkpoint should record that uncommitted work was present"
  [ -f "$dir/wt/uncommitted.txt" ] || fail "uncommitted work must survive a relaunch"
  pass "fm-control relaunch: the checkpoint records the exact unlanded work it preserved"
}

# --- secondmate child-work safety -------------------------------------------

test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter() {
  local dir home out rc
  dir=$(new_case sm sm1)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm1\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# charter\n' > "$dir/smhome/data/charter.md"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  printf 'window=x:fm-c1\n' > "$dir/smhome/state/c1.meta"
  printf 'window=x:fm-c2\n' > "$dir/smhome/state/c2.meta"
  {
    echo "window=fmses:fm-sm1"
    echo "endpoint_task_id=sm1"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
    echo "projects="
  } > "$home/state/sm1.meta"
  printf '%s\n' "fm-sm1" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  # No --note: a secondmate reconciles its own home's records at startup, so
  # the note is optional there.
  out=$(run_control "$dir" sm1 relaunch); rc=$?
  expect_code 0 "$rc" "a checkpointed secondmate should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm1 children)" = 2 ] \
    || fail "the checkpoint must account for the secondmate's child work, got '$(journal_field "$dir" sm1 children)'"
  assert_not_contains "$out" "requires --note" "a secondmate relaunch must not demand a progress note"
  [ "$(cat "$dir/smhome/data/charter.md")" = "# charter" ] \
    || fail "a secondmate's standing charter must never be rewritten by a relaunch"
  assert_present "$dir/smhome/state/c1.meta" "child records must survive the relaunch"
  assert_present "$dir/smhome/state/c2.meta" "child records must survive the relaunch"
  pass "fm-control relaunch: a secondmate's child work is accounted for and its charter is left alone"
}

test_secondmate_relaunch_refuses_an_unmarked_home() {
  local dir home out rc
  dir=$(new_case smbad sm2)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state"
  printf 'someone-else\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm2"
    echo "endpoint_task_id=sm2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
  } > "$home/state/sm2.meta"
  printf '%s\n' "fm-sm2" > "$dir/fake/windows"
  out=$(run_control "$dir" sm2 relaunch); rc=$?
  expect_code 1 "$rc" "a home marked for another secondmate should refuse"
  assert_contains "$out" "not marked as its own seeded secondmate home" \
    "the refusal should name the identity mismatch"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a secondmate home that is not this secondmate's is refused"
}

test_secondmate_checkpoint_refuses_unreadable_child_state() {
  local dir home out rc
  dir=$(new_case smchildren sm5)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state/bad.meta"
  printf 'sm5\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm5"
    echo "endpoint_task_id=sm5"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "home=$dir/smhome"
  } > "$home/state/sm5.meta"
  printf '%s\n' "fm-sm5" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  expect_code 1 "$rc" "a non-readable child record should refuse"
  assert_contains "$out" "not a readable regular file" "the refusal should name the unreadable child record"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "child record failure must not stop the secondmate"
  pass "fm-control relaunch: unreadable child records fail checkpoint"
  if [ "$(id -u)" = 0 ]; then
    pass "fm-control relaunch: unlistable state check skipped as root (mode 000 does not restrict root)"
    return 0
  fi
  rmdir "$dir/smhome/state/bad.meta"
  printf 'window=x:c1\n' > "$dir/smhome/state/c1.meta"
  chmod 000 "$dir/smhome/state"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  chmod 755 "$dir/smhome/state"
  expect_code 1 "$rc" "an unlistable state directory should refuse"
  assert_contains "$out" "no readable state directory" \
    "the refusal should name the unlistable home state directory"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "unlistable child state must not stop the secondmate"
  pass "fm-control relaunch: unlistable state fails checkpoint"
}

test_secondmate_checkpoint_ignores_a_vanished_scratch_find_walk() {
  local dir home out rc real_find
  dir=$(new_case smfindrace sm6)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm6\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# charter\n' > "$dir/smhome/data/charter.md"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  printf 'window=x:fm-c1\n' > "$dir/smhome/state/c1.meta"
  printf 'window=x:fm-c2\n' > "$dir/smhome/state/c2.meta"
  : > "$dir/smhome/state/.hash-0"
  : > "$dir/smhome/state/.count-0"
  : > "$dir/smhome/state/.last-0"
  {
    echo "window=fmses:fm-sm6"
    echo "endpoint_task_id=sm6"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
    echo "projects="
  } > "$home/state/sm6.meta"
  printf '%s\n' "fm-sm6" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  real_find=$(command -v find)
  cat > "$dir/fakebin/find" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "$dir/smhome/state" ]; then
    echo "find: \$arg/.hash-0: No such file or directory" >&2
    exit 1
  fi
done
exec "$real_find" "\$@"
SH
  chmod +x "$dir/fakebin/find"
  out=$(run_control "$dir" sm6 relaunch); rc=$?
  expect_code 0 "$rc" "a vanished watcher scratch file must not refuse relaunch"$'\n'"$out"
  assert_contains "$out" "relaunched sm6" "readable child metas must still allow the replacement launch"
  [ "$(journal_field "$dir" sm6 children)" = 2 ] \
    || fail "readable child metas must still be counted, got '$(journal_field "$dir" sm6 children)'"
  pass "fm-control relaunch: a vanished watcher scratch file does not fail the child-record checkpoint"
}

test_concurrent_relaunch_is_refused() {
  local dir out rc lock holder i
  dir=$(new_case lock rl19)
  add_ship_task "$dir" rl19 claude
  lock="$dir/home/state/.control-rl19.lock"
  # A live holder of this task's control lock, taken through the same lock
  # library fm-control uses.
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  i=0
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || { kill "$holder" 2>/dev/null; fail "could not stage a held control lock"; }
  printf 'held\n' > "$dir/home/state/rl19.composer-dialog"
  out=$(run_control "$dir" rl19 relaunch --note "concurrent"); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "a second concurrent control action should refuse"
  assert_contains "$out" "another lifecycle action is already running" \
    "the refusal should name the concurrent action"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a refused concurrent relaunch must not stop the agent"
  [ "$(cat "$dir/home/state/rl19.composer-dialog" 2>/dev/null)" = held ] \
    || fail "a refused concurrent relaunch must not remove the lock holder's dialog file"
  pass "fm-control relaunch: two control actions on one task serialize instead of interleaving"
}

test_direct_spawn_relaunch_participates_in_the_lifecycle_lock() {
  local dir out rc lock holder i=0
  dir=$(new_case spawnlock rl26)
  add_ship_task "$dir" rl26 claude
  printf 'zsh' > "$dir/fake/command"
  lock="$dir/home/state/.control-rl26.lock"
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
  [ -e "$lock" ] || fail "could not stage the lifecycle lock"
  out=$(run_spawn "$dir" rl26 --relaunch --harness claude); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "direct relaunch spawn should refuse a held lifecycle lock"
  assert_contains "$out" "another lifecycle action is already running" \
    "direct relaunch spawn should name lifecycle contention"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "contended direct relaunch spawn must deliver no launch bytes"
  pass "fm-spawn relaunch: direct entry participates in lifecycle serialization"
}

test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution() {
  local dir out rc lock holder i=0
  dir=$(new_case promotelock rl29)
  add_ship_task "$dir" rl29 claude
  lock="$dir/home/state/.control-rl29.lock"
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
  [ -e "$lock" ] || fail "could not stage the promotion lifecycle lock"
  out=$(FM_HOME="$dir/home" "$PROMOTE" rl29 --mode direct-PR --yolo on 2>&1); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "promotion should refuse a concurrent lifecycle action"
  assert_contains "$out" "another lifecycle action is already running" \
    "promotion should lock before interpreting the task metadata"
  [ "$(meta_field "$dir" rl29 kind)" = ship ] \
    || fail "a contended promotion must leave task metadata unchanged"
  pass "fm-promote: promotion participates in lifecycle serialization"
}

# --- 6. fm-spawn --relaunch's own refusals -----------------------------------

test_spawn_relaunch_refuses_a_live_agent() {
  local dir out rc
  dir=$(new_case live rl15)
  add_ship_task "$dir" rl15 claude
  out=$(run_spawn "$dir" rl15 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching into a live endpoint should refuse"
  assert_contains "$out" "positively agent-free endpoint" "the refusal should demand an agent-free endpoint"
  assert_contains "$out" "fm-control.sh rl15 exit" "the refusal should point at the way to stop it"
  pass "fm-spawn --relaunch: refuses to launch a second agent into a live endpoint"
}

test_spawn_relaunch_refuses_a_symlinked_task_record_before_inspection() {
  local dir meta target out rc
  dir=$(new_case symlink-meta rl37)
  add_ship_task "$dir" rl37 claude
  meta="$dir/home/state/rl37.meta"
  target="$dir/foreign-task-record"
  mv "$meta" "$target"
  ln -s "$target" "$meta"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux-real"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
: > "$dir/relaunch-endpoint-inspected"
exec "$dir/fakebin/tmux-real" "\$@"
SH
  chmod +x "$dir/fakebin/tmux"

  out=$(run_spawn "$dir" rl37 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching from symlinked metadata should refuse"
  assert_contains "$out" "task record resolves outside its authorized directory" \
    "relaunch did not identify the unsafe task record"
  [ -L "$meta" ] || fail "relaunch replaced or removed the symlinked record"
  assert_present "$target" "relaunch removed the foreign record target"
  assert_absent "$dir/relaunch-endpoint-inspected" \
    "relaunch inspected or acted on an endpoint from unsafe metadata"
  pass "fm-spawn --relaunch: symlinked records refuse before inspection"
}

test_spawn_relaunch_keeps_its_early_meta_lock_continuous() {
  local dir lock out rc
  dir=$(new_case continuous-meta-lock rl38)
  add_ship_task "$dir" rl38 claude
  printf 'zsh' > "$dir/fake/command"
  lock="$dir/home/state/.meta-rl38.lock"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux-real"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
if [ -d "$lock" ]; then
  if [ ! -e "$dir/lock-observation-started" ]; then
    : > "$dir/lock-observation-started"
    : > "$lock/continuity-sentinel"
  elif [ ! -e "$lock/continuity-sentinel" ]; then
    : > "$dir/meta-lock-was-recreated"
  fi
fi
exec "$dir/fakebin/tmux-real" "\$@"
SH
  chmod +x "$dir/fakebin/tmux"

  out=$(run_spawn "$dir" rl38 --relaunch --harness claude); rc=$?
  expect_code 0 "$rc" "relaunch with one continuous meta lock should succeed"$'\n'"$out"
  assert_present "$dir/lock-observation-started" \
    "test did not observe the relaunch-held meta lock"
  assert_absent "$dir/meta-lock-was-recreated" \
    "relaunch released or recreated its already-held meta lock"
  pass "fm-spawn --relaunch: keeps its early meta lock continuous"
}

test_spawn_relaunch_refuses_a_pending_authoritative_close() {
  local dir meta marker out rc
  dir=$(new_case pending-close rl36)
  add_ship_task "$dir" rl36 claude
  meta="$dir/home/state/rl36.meta"
  printf 'spawn_gen=spawn-pending\n' >> "$meta"
  cp "$meta" "$dir/meta.before"
  mkdir -p "$dir/wt/.claude"
  printf 'prior wiring\n' > "$dir/wt/.claude/settings.local.json"
  marker="$dir/home/state/rl36.backlog-close"
  printf 'id=rl36\ndata=%s\nspawn_gen=spawn-pending\narg=--note\narg=local%%20main\n' \
    "$dir/home/data" > "$marker"
  printf 'zsh' > "$dir/fake/command"

  out=$(run_spawn "$dir" rl36 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching over a pending close should refuse"
  assert_contains "$out" "pending authoritative backlog close" \
    "the refusal should identify the close that still owns the task"
  cmp -s "$dir/meta.before" "$meta" \
    || fail "pending-close refusal replaced the task incarnation"
  assert_grep 'prior wiring' "$dir/wt/.claude/settings.local.json" \
    "pending-close refusal cleared the prior worker wiring"
  assert_present "$marker" "pending-close refusal discarded the authoritative close"
  pass "fm-spawn --relaunch: pending closes refuse before replacement begins"
}

test_spawn_relaunch_refuses_contradicting_flags() {
  local dir out rc
  dir=$(new_case flags rl16)
  add_ship_task "$dir" rl16 claude
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl16 --relaunch --backend herdr); rc=$?
  expect_code 1 "$rc" "--backend should be refused alongside --relaunch"
  assert_contains "$out" "recorded backend" "the refusal should name the recorded backend rule"
  out=$(run_spawn "$dir" rl16 --relaunch --scout); rc=$?
  expect_code 1 "$rc" "--scout should be refused alongside --relaunch"
  assert_contains "$out" "recorded kind" "the refusal should name the recorded kind rule"
  out=$(run_spawn "$dir" rl16 "$dir/proj" --relaunch); rc=$?
  expect_code 1 "$rc" "a project positional should be refused alongside --relaunch"
  assert_contains "$out" "takes the task id only" "the refusal should name the positional rule"
  pass "fm-spawn --relaunch: every identity axis comes from the record, and a contradicting flag refuses"
}

test_spawn_relaunch_refuses_an_unrecorded_task() {
  local dir out rc
  dir=$(new_case norecord rl17)
  add_ship_task "$dir" rl17 claude
  out=$(run_spawn "$dir" nosuchtask --relaunch); rc=$?
  expect_code 1 "$rc" "an unrecorded task should refuse"
  assert_contains "$out" "needs an existing task record" "the refusal should name the missing record"
  pass "fm-spawn --relaunch: an unrecorded task is refused"
}

test_spawn_relaunch_refuses_a_pane_outside_the_worktree() {
  local dir out rc
  dir=$(new_case wrongcwd rl18)
  add_ship_task "$dir" rl18 claude
  printf 'zsh' > "$dir/fake/command"
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  out=$(run_spawn "$dir" rl18 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a pane outside the worktree should refuse"
  assert_contains "$out" "not its recorded worktree" "the refusal should name the wrong location"
  [ ! -s "$dir/fake/keys" ] || fail "a refused tmux relaunch must send nothing to the pane"
  pass "fm-spawn --relaunch: refuses to start a replacement outside the copy holding its work"
}

# --- 7. reclaiming a task whose endpoint is gone ----------------------------
#
# Before this, `missing` was a terminal state: fm-spawn --relaunch accepted only
# `dead` and told the caller to stop the agent first, while fm-control exit
# refused `missing` outright and told the caller to reconcile the task first -
# and there is no reconcile verb. Each command named the other as its
# prerequisite, so a task whose pane or workspace was destroyed could not be
# reclaimed by anything, and any no-mistakes approval it was parked on had no
# seat left to answer it.

# strand_endpoint <case-dir> <id>: make a tmux endpoint read `missing` the way
# a destroyed window does - a successful session inventory that omits the exact
# window.
strand_endpoint() {  # <case-dir> <id>
  : > "$1/fake/windows"
}

# Every tmux `missing` refuses on BOTH verbs, whatever produced it. tmux is the
# one verified backend whose absence cannot be proven from a task record: the
# record carries no socket identity for the endpoint, and any inventory
# describes only the server this process happens to address. So a window that
# is merely on a server this seat cannot reach is indistinguishable from one
# that was destroyed, and neither verb will guess.
assert_tmux_missing_refuses() {  # <case-dir> <id> <what-was-staged>
  local dir=$1 id=$2 what=$3 out rc brief_before

  out=$(run_spawn "$dir" "$id" --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunch must refuse a tmux endpoint whose absence cannot be proven ($what)"$'\n'"$out"
  assert_absent "$dir/fake/created-windows" "a refused relaunch must not create a window ($what)"
  assert_absent "$dir/fake/created-sessions" "a refused relaunch must not create a session ($what)"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch must send nothing into any pane ($what)"

  brief_before=$(cat "$dir/home/data/$id/brief.md")
  out=$(run_control "$dir" "$id" exit); rc=$?
  expect_code 1 "$rc" "exit must refuse a tmux endpoint whose absence cannot be proven ($what)"$'\n'"$out"
  assert_not_contains "$out" "endpoint-gone" \
    "exit must not report a stop it cannot see ($what)"
  [ ! -s "$dir/fake/literal" ] || fail "a refused exit must send nothing into any pane ($what)"

  out=$(run_control "$dir" "$id" relaunch --note "this note must never reach a live agent"); rc=$?
  expect_code 1 "$rc" "the relaunch transaction must fail closed ($what)"$'\n'"$out"
  [ "$(cat "$dir/home/data/$id/brief.md")" = "$brief_before" ] \
    || fail "a refused relaunch edited instructions an agent that may still be running is reading ($what)"
  assert_absent "$dir/fake/created-windows" "a refused transaction must not create a window ($what)"
  assert_absent "$dir/fake/created-sessions" "a refused transaction must not create a session ($what)"
  [ ! -s "$dir/fake/literal" ] || fail "a refused transaction must launch nothing ($what)"
}

test_tmux_refuses_a_window_missing_from_its_session() {
  local dir
  dir=$(new_case tmux-gone rl60)
  add_ship_task "$dir" rl60 claude
  strand_endpoint "$dir" rl60
  assert_tmux_missing_refuses "$dir" rl60 "window absent from a readable session inventory"
  pass "tmux: a window absent from its session refuses both verbs rather than being assumed gone"
}

test_tmux_refuses_a_session_that_cannot_be_found() {
  local dir
  dir=$(new_case tmux-nosession rl61)
  add_ship_task "$dir" rl61 claude
  # Real tmux's answer to a renamed session, and to a different
  # TMUX_TMPDIR/socket: definitive about the SESSION, silent about whether the
  # window and its agent survived elsewhere.
  : > "$dir/fake/session-missing"
  assert_tmux_missing_refuses "$dir" rl61 "recorded session not found"
  pass "tmux: an unfindable session refuses both verbs, so a live agent is never duplicated"
}

test_tmux_refuses_when_the_server_is_gone() {
  local dir
  dir=$(new_case tmux-noserver rl62)
  add_ship_task "$dir" rl62 claude
  # No server on the socket this process addresses. Another server may still be
  # running the task's window, and the record cannot say which socket is its.
  : > "$dir/fake/server-dead"
  assert_tmux_missing_refuses "$dir" rl62 "no tmux server on this socket"
  pass "tmux: a dead server on this socket refuses both verbs rather than proving absence"
}

test_reclaim_refuses_an_unreadable_endpoint() {
  local dir out rc
  dir=$(new_case gone-unreadable rl63)
  add_ship_task "$dir" rl63 claude
  # The inventory itself fails non-definitively. That is not evidence of
  # absence, and reading it as one is exactly how two agents end up in one
  # endpoint.
  : > "$dir/fake/inventory-broken"

  out=$(run_spawn "$dir" rl63 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "an unreadable endpoint must still refuse"
  assert_contains "$out" "positively agent-free endpoint" \
    "only a POSITIVELY proven agent-free endpoint may be relaunched into"
  assert_absent "$dir/fake/created-windows" \
    "a refused relaunch must not create an endpoint"
  [ ! -s "$dir/fake/literal" ] || fail "a refused relaunch must launch nothing"
  pass "reclaim: an unclassifiable endpoint is still refused, so two agents cannot share one"
}

# --- herdr: a stopped server is not a destroyed endpoint --------------------
#
# Stopping and restarting a named Herdr server preserves workspace, tab, pane
# and label ids; only the harness processes and their registrations die
# (docs/herdr-backend.md "Restart and liveness behavior"). The recovery-grade
# classifier still reads a stopped server as `missing`, so a reclaim that
# believed that verdict would abandon a pane that was about to come back and
# open a second tab beside it.
#
# Canned/stateful fake only - never a real herdr session.
make_herdr_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  # The herdr server-ensure poll must actually wait between reads, so this case
  # keeps the real sleep rather than the tmux cases' instant stub.
  rm -f "$fb/sleep"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
printf '%s\n' "$*" >> "$D/herdr-log"
if [ "${1:-}" = status ] && [ "${2:-}" = --json ]; then
  if [ -f "$D/herdr-stopped" ]; then
    printf '{"client":{"version":"0.9.0","protocol":22},"server":{"running":false}}\n'
  else
    printf '{"client":{"version":"0.9.0","protocol":22},"server":{"running":true}}\n'
  fi
  exit 0
fi
if [ "${1:-}" = server ]; then
  rm -f "$D/herdr-stopped"
  exit 0
fi
if [ -f "$D/herdr-stopped" ]; then
  # Every operational call against a stopped server fails at the transport,
  # with no JSON body to classify.
  echo 'error: could not connect to the herdr server' >&2
  exit 1
fi
case "${1:-} ${2:-}" in
  'pane get')
    if [ "${3:-}" = "$(cat "$D/herdr-pane")" ]; then
      printf '{"result":{"pane":{"pane_id":"%s","foreground_cwd":"%s"}}}\n' \
        "${3:-}" "$(cat "$D/cwd")"
    else
      # Only the pane this case says survived can be read back. Any other pane
      # id is structurally gone, which is herdr's `pane_not_found`.
      printf '{"error":{"code":"pane_not_found"}}\n'
    fi
    exit 0 ;;
  'pane read')
    [ -f "$D/herdr-screen" ] || exit 0
    cat "$D/herdr-screen"
    exit 0 ;;
  'agent get')
    if [ -f "$D/herdr-agent-registration" ]; then
      cat "$D/herdr-agent-registration"
    elif [ -f "$D/herdr-agent-live" ]; then
      # The agent came back with its server. Nothing here is reclaimable.
      printf '{"result":{"agent":{"agent_status":"idle"}}}\n'
    else
      # A pane that comes back holding no agent is the adoptable state.
      printf '{"error":{"code":"agent_not_found"}}\n'
    fi
    exit 0 ;;
  'pane process-info')
    # A retained registration with a shell-only pane models an exited agent
    # whose Herdr status authority still belongs to its previous session.
    if [ -f "$D/herdr-screen" ]; then
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[{"pid":4243,"name":"codex","argv":["codex"],"cmdline":"codex"}]}}}\n' \
        "$(cat "$D/herdr-pane")"
    elif [ -f "$D/herdr-agent-registration" ]; then
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[]}}}\n' \
        "$(cat "$D/herdr-pane")"
    else
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[{"pid":4243,"name":"claude","argv":["claude"],"cmdline":"claude"}]}}}\n' \
        "$(cat "$D/herdr-pane")"
    fi
    exit 0 ;;
  'pane send-text')
    # Mirrors the tmux fake's `becomes`: delivering the launch brief is what
    # makes an agent exist on this pane, so the control plane's alive-wait can
    # observe the replacement come up. A launch arrives as a short line sourcing
    # the staged launch file rather than the literal command, so read that file
    # back before deciding what was delivered - exactly as the tmux fake above
    # and tests/fixtures.sh do.
    payload=${4:-}
    case "$payload" in
      ". '"*"'") staged=${payload#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || payload=$(cat "$staged") ;;
    esac
    case "$payload" in
      *'encode launch-brief'* | *'Firstmate operational input waiting: read'*)
        printf '%s\n' "$payload" > "$D/launched-command"
        : > "$D/herdr-agent-live" ;;
    esac
    exit 0 ;;
  'workspace list')
    printf '{"result":{"workspaces":[]}}\n'
    exit 0 ;;
  'workspace create')
    if [ -f "$D/herdr-workspace-create-fails" ]; then
      echo 'error: workspace create failed' >&2
      exit 1
    fi
    printf '{"result":{"workspace":{"workspace_id":"wsnew"},"tab":{"tab_id":"seedtab"}}}\n'
    exit 0 ;;
  'tab list')
    printf '{"result":{"tabs":[]}}\n'
    exit 0 ;;
  'tab create')
    # The re-created endpoint. Recording it lets a case prove the pane the
    # record ends up naming is the one this call minted.
    printf '%s\n' "$*" >> "$D/herdr-created-tabs"
    printf '{"result":{"tab":{"tab_id":"tabnew"},"root_pane":{"pane_id":"%%9"}}}\n'
    # From here on the new pane is the one that reads back.
    printf '%s' '%9' > "$D/herdr-pane"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
  cat > "$fb/ps" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_FAKE_DIR/herdr-agent-registration" ]; then
  case "$*" in
    '-axo pid=,ppid=,comm=') printf '4242 1 bash\n' ;;
    '-p 4242 -o args=') printf 'bash\n' ;;
    *) exec /bin/ps "$@" ;;
  esac
else
  exec /bin/ps "$@"
fi
SH
  chmod +x "$fb/ps"
}

# add_herdr_ship_task <case-dir> <id> [session] [surviving-pane]: a ship task
# recorded on the herdr backend, with its server stopped so its endpoint
# classifies `missing`. <surviving-pane> is the pane id the fake will answer for
# once that server is back; default is the recorded one (it survived the
# restart). Pass a different id to model a pane that genuinely did not.
add_herdr_ship_task() {  # <case-dir> <id> [session] [surviving-pane]
  local dir=$1 id=$2 ses=${3:-fmlab} survivor=${4:-'%7'}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise a herdr reclaim safely.

## Firstmate spec
Keep the recorded endpoint when it outlives its server.
EOF
  {
    echo "window=$ses:%7"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=claude"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
    echo "backend=herdr"
    echo "herdr_session=$ses"
    echo "herdr_workspace_id=ws1"
    echo "herdr_tab_id=tab1"
    echo "herdr_pane_id=%7"
  } > "$home/state/$id.meta"
  printf '%s' "$wt" > "$dir/fake/cwd"
  printf '%s' "$survivor" > "$dir/fake/herdr-pane"
  : > "$dir/fake/herdr-log"
  : > "$dir/fake/herdr-stopped"
  TASK_TMPS+=("/tmp/fm-$id")
}

# Sets HERDR_CASE_DIR rather than echoing it, so callers invoke it as a plain
# statement. A `dir=$(herdr_case_or_skip ...)` would run add_herdr_ship_task in
# a command-substitution subshell, where its TASK_TMPS registration would
# mutate a discarded copy and the EXIT trap would never remove the
# out-of-tmproot /tmp/fm-<id> root the spawn creates.
HERDR_CASE_DIR=
herdr_case_or_skip() {  # <name> <id> [session] [surviving-pane]
  HERDR_CASE_DIR=
  command -v jq >/dev/null 2>&1 || return 1
  HERDR_CASE_DIR=$(new_case "$1" "$2")
  add_herdr_ship_task "$HERDR_CASE_DIR" "$2" "${3:-fmlab}" "${4:-%7}"
  make_herdr_stub "$HERDR_CASE_DIR"
  return 0
}

test_herdr_relaunch_refuses_codex_hook_dialogs_without_input() {
  local dir id=rl-codex-hooks view name out rc
  herdr_case_or_skip codex-hook-dialogs "$id" || return 0
  dir=$HERDR_CASE_DIR
  awk '{sub(/^harness=claude$/, "harness=codex"); print}' "$dir/home/state/$id.meta" > "$dir/codex-meta"
  mv "$dir/codex-meta" "$dir/home/state/$id.meta"
  rm "$dir/fake/herdr-stopped"
  printf '%s\n' '{"result":{"agent":{"agent":"codex","agent_status":"idle"}}}' > "$dir/fake/herdr-agent-registration"
  for view in picker browser; do
    case "$view" in
      picker) name='Codex hook review picker' ;;
      browser) name='Codex hook browser' ;;
    esac
    cp "$ROOT/tests/fixtures/codex-0.172.0-hooks/$view.txt" "$dir/fake/herdr-screen"
    : > "$dir/fake/herdr-log"
    out=$(run_control "$dir" "$id" relaunch --note 'preserve any hidden draft'); rc=$?
    expect_code 1 "$rc" "guarded relaunch must refuse at the Codex $view: $out"
    assert_contains "$out" "blocked on a prompt: $name" "the refusal must name the Codex dialog"
    assert_contains "$out" 'Resolve the dialog in Codex' "the refusal must leave the decision with the operator"
    # shellcheck disable=SC2016 # $1 expands in the child shell, not this test shell.
    out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
      bash -c '. "$1/bin/fm-backend.sh"; fm_backend_send_text_submit herdr fmlab:%7 "sample text" 2 0 0' \
      _ "$ROOT" 2>&1); rc=$?
    expect_code 1 "$rc" "a shared submit must also refuse at the Codex $view: $out"
    assert_contains "$out" "blocked on a prompt: $name" "the submit preflight must name the dialog"
    assert_no_regex '^pane send([ -]|$)' "$dir/fake/herdr-log" "no input may reach the blocked pane"
    [ ! -e "$dir/fake/launched-command" ] || fail 'the replacement agent must not launch'
  done
  pass 'fm-control relaunch and shared submit: the Codex picker and hook browser both stop before any input'
}

test_herdr_relaunch_resumes_only_the_registered_pi_session() {
  local dir out rc=0 command registered
  for registered in pi claude; do
    herdr_case_or_skip "resume-$registered" "resume-$registered" || {
      echo "skip - herdr relaunch needs jq (the herdr adapter parses JSON with it)"
      return 0
    }
    dir=$HERDR_CASE_DIR
    rm -f "$dir/fake/herdr-stopped"
    sed -i 's/^harness=claude$/harness=pi/' "$dir/home/state/resume-$registered.meta"
    # Keep the pane's status authority registered to an existing Pi session,
    # while process-info proves that its previous agent has exited.
    printf '{"result":{"agent":{"agent":"%s","agent_status":"idle","agent_session":{"kind":"path","value":"/tmp/pi-bound-session.jsonl"}}}}\n' \
      "$registered" > "$dir/fake/herdr-agent-registration"
    out=$(run_spawn "$dir" "resume-$registered" --relaunch --harness pi) || rc=$?
    expect_code 0 "$rc" "Herdr Pi relaunch should complete ($registered registration)"$'\n'"$out"
    command=$(cat "$dir/fake/launched-command")
    if [ "$registered" = pi ]; then
      assert_contains "$command" "--session '/tmp/pi-bound-session.jsonl'" \
        "the replacement Pi must resume the session that owns Herdr status authority"
    else
      assert_not_contains "$command" "--session" \
        "a Pi replacement must not resume a foreign adapter's conversation"
    fi
    rc=0
  done
  pass "fm-spawn --relaunch: resumes the bound Pi session only for a Pi registration"
}

test_herdr_reclaim_adopts_a_pane_that_outlived_its_server() {
  local dir out rc=0 log stray
  herdr_case_or_skip gone-herdr rl68 || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR

  out=$(run_spawn "$dir" rl68 --relaunch --harness claude) || rc=$?
  log=$(cat "$dir/fake/herdr-log")
  expect_code 0 "$rc" "a pane that outlived its stopped server is adoptable"$'\n'"$out"$'\n'"$log"

  assert_contains "$log" "server --session fmlab" \
    "the reclaim must bring the RECORDED session's server back before deciding anything"
  assert_contains "$log" "agent get %7 --session fmlab" \
    "the reclaim must re-read the recorded pane once its server is running"
  assert_not_contains "$log" "workspace create" \
    "adopting a preserved pane must not create a workspace"
  assert_not_contains "$log" "tab create" \
    "adopting a preserved pane must not open a second tab beside it"
  # Every call belongs to the session the record names. A rebind resolves its
  # container from the ambient session instead, which is how the preserved pane
  # ends up orphaned in a workspace nothing points at.
  stray=$(printf '%s\n' "$log" | grep -v -- '--session fmlab$' | grep -v '^status --json$' || true)
  [ -z "$stray" ] || fail "a herdr reclaim touched a session the record does not name: $stray"
  assert_contains "$out" "window=fmlab:%7" "the reclaim should report the adopted endpoint"
  [ "$(meta_field "$dir" rl68 herdr_pane_id)" = '%7' ] \
    || fail "the adopted record's pane id changed, got $(meta_field "$dir" rl68 herdr_pane_id)"
  [ "$(meta_field "$dir" rl68 herdr_tab_id)" = tab1 ] \
    || fail "the adopted record's tab id changed, got $(meta_field "$dir" rl68 herdr_tab_id)"
  [ "$(meta_field "$dir" rl68 window)" = 'fmlab:%7' ] \
    || fail "the adopted record's endpoint moved, got $(meta_field "$dir" rl68 window)"
  assert_contains "$log" "pane send-text %7 " \
    "the replacement's launch brief must be delivered into the adopted pane"
  pass "reclaim: a herdr pane that outlived its stopped server is adopted, never orphaned beside a new tab"
}

test_herdr_exit_reports_already_stopped_when_the_pane_outlived_its_server() {
  local dir out rc=0
  herdr_case_or_skip gone-herdr-exit rl72 || {
    echo "skip - herdr exit needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR

  out=$(run_control "$dir" rl72 exit) || rc=$?
  expect_code 0 "$rc" "a pane that outlived its stopped server holds no agent, which is success"$'\n'"$out"
  assert_contains "$out" "already-stopped" \
    "the endpoint is there and idle, which is the ordinary already-stopped outcome"
  assert_not_contains "$out" "endpoint-gone" \
    "a pane that survived its server's restart was never gone"
  [ "$(meta_field "$dir" rl72 window)" = 'fmlab:%7' ] \
    || fail "exit must leave the recorded endpoint exactly as it found it"
  pass "fm-control exit: a herdr pane that outlived its stopped server is already-stopped, not gone"
}

test_herdr_rebind_stays_in_the_recorded_session() {
  local dir out rc=0 log
  # The record names session `fmlab`; this seat has no ambient HERDR_SESSION, so
  # the adapter's own default is `default`. The recorded pane does NOT come back
  # with the server, so this reclaim really does rebind - and the rebind must
  # land in `fmlab`, never in `default`.
  herdr_case_or_skip gone-herdr-pin rl73 fmlab '%none' || {
    echo "skip - herdr rebind needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR

  out=$(run_spawn "$dir" rl73 --relaunch --harness claude) || rc=$?
  log=$(cat "$dir/fake/herdr-log")
  expect_code 0 "$rc" "a herdr pane that did not survive its server should be rebound"$'\n'"$out"$'\n'"$log"

  assert_contains "$log" "tab create" "a destroyed pane must be replaced by a fresh tab"
  [ -z "$(grep -v -- '--session fmlab$' <<<"$log" | grep -v '^status --json$' || true)" ] \
    || fail "the rebind used a herdr session the record does not name: $log"
  [ "$(meta_field "$dir" rl73 herdr_session)" = fmlab ] \
    || fail "the rebound record left its recorded herdr session, got $(meta_field "$dir" rl73 herdr_session)"
  [ "$(meta_field "$dir" rl73 window)" = 'fmlab:%9' ] \
    || fail "the rebound endpoint should be the new pane in the recorded session, got $(meta_field "$dir" rl73 window)"
  [ "$(meta_field "$dir" rl73 herdr_pane_id)" = '%9' ] \
    || fail "the rebound record should name the pane the reclaim minted, got $(meta_field "$dir" rl73 herdr_pane_id)"
  pass "reclaim: a herdr rebind is created in the session the record names, never the ambient one"
}

# A Rex Server stop discards the session, so the recorded block reads gone and
# the relaunch rebinds into a fresh block. Runs against the shared stateful rex
# fake (tests/rex-fake-fixture.sh); the real rex CLI is never called.
REX_CLAUDE_SESSION=0a1b2c3d-1111-4222-8333-444455556666
REX_CLAUDE_LIVE_SESSION=9f8e7d6c-5555-4444-8333-222211110000

rex_claude_case() {  # <name> <id> <recorded-harness> <recorded-claude-session-id|-> <transcript yes|no> <live-session-id|->
  local dir id=$2 harness=$3 recorded=$4 n uuid ids sess win blk
  dir=$(new_case "$1" "$id")
  make_rex_fake "$dir/rex"
  ids=$(fake_rex "$dir/rex" new fmlab)
  sess=$(jq -r '.session_id' <<<"$ids")
  win=$(jq -r '.initial_windows[0].window_id' <<<"$ids")
  blk=$(jq -r '.initial_windows[0].block_ids[0]' <<<"$ids")
  fm_git_worktree "$dir/proj" "$dir/wt" "task-$id"
  mkdir -p "$dir/home/data/$id"
  printf '# Task\n## Captain'"'"'s intent\nExercise rex claude relaunch.\n\n## Firstmate spec\nKeep the conversation.\n' > "$dir/home/data/$id/brief.md"
  {
    echo "window=${sess#session:}:${blk#block:}"
    echo "endpoint_task_id=$id"
    echo "worktree=$dir/wt"
    echo "project=$dir/proj"
    echo "harness=$harness"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
    echo "backend=rex"
    echo "rex_server=unix:///fake/rex.sock"
    echo "rex_session_id=$sess"
    echo "rex_window_id=$win"
    echo "rex_block_id=$blk"
    [ "$recorded" = - ] || echo "claude_session_id=$recorded"
  } > "$dir/home/state/$id.meta"
  TASK_TMPS+=("/tmp/fm-$id")
  mkdir -p "$dir/home/config"
  [ "${REX_CLAUDE_RESUME_KEY-on}" = absent ] || printf '%s\n' "${REX_CLAUDE_RESUME_KEY-on}" > "$dir/home/config/rex-claude-resume"
  if [ "$5" = yes ]; then
    mkdir -p "$dir/user-home/.claude/projects/p"
    : > "$dir/user-home/.claude/projects/p/$recorded.jsonl"
  fi
  # The replacement block gets the next ids the fake mints; its foreground
  # process is this test shell, which is alive.
  for n in 4 5 6 7 8 9 10 11 12; do
    uuid=$(printf '%08x-0000-7000-8000-%012x' "$n" "$n")
    printf '{"foreground":{"pid":%s,"name":"claude","path":"/usr/bin/claude","argv0":"claude","cwd":"%s"},"ancestors":[],"last_exit":null}\n' \
      "$$" "$dir/wt" > "$dir/rex/fake/process/$uuid.json"
  done
  if [ "$6" != - ]; then
    mkdir -p "$dir/user-home/.claude/sessions"
    printf '{"pid":%s,"cwd":"%s","sessionId":"%s"}\n' "$$" "$dir/wt" "$6" \
      > "$dir/user-home/.claude/sessions/$$.json"
  fi
  mv "$dir/rex/bin/rex" "$dir/rex/bin/rex-fake"
  cat > "$dir/rex/bin/rex" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    ". '"*"'") staged=${a#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || cat "$staged" >> "$FM_REX_FAKE_DIR/launched" ;;
  esac
done
exec "$(dirname "$0")/rex-fake" "$@"
SH
  chmod +x "$dir/rex/bin/rex"
  fake_rex "$dir/rex" server stop
  printf '%s' "$dir"
}

run_rex_spawn() {  # <case-dir> <args...>
  local dir=$1; shift
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u TERM_PROGRAM -u REX_SESSION -u REX_BLOCK -u REX_SERVER \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    REX_BIN_DIR="$dir/rex/bin" FM_REX_FAKE_DIR="$dir/rex/fake" FM_REX_FAKE_DEAD_PID=99999999 \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    "$SPAWN" "$@" 2>&1
}

test_rex_claude_relaunch_resumes_the_recorded_conversation() {
  local dir out rc=0 launched
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  dir=$(rex_claude_case rex-resume rx1 claude "$REX_CLAUDE_SESSION" yes "$REX_CLAUDE_LIVE_SESSION")
  out=$(run_rex_spawn "$dir" rx1 --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "a Rex claude relaunch should succeed"$'\n'"$out"$'\n'"$(cat "$dir/rex/fake/log")"
  launched=$(cat "$dir/rex/fake/launched")
  assert_contains "$launched" "claude --resume '$REX_CLAUDE_SESSION' --dangerously-skip-permissions" \
    "a claude worker whose conversation is on disk must reopen it, keeping the rest of the launch line"
  assert_contains "$launched" "--settings" "the resumed launch must keep its full flag set"
  [ "$(meta_field "$dir" rx1 claude_session_id)" = "$REX_CLAUDE_LIVE_SESSION" ] \
    || fail "the record must hold the session the replacement reports, got '$(meta_field "$dir" rx1 claude_session_id)'"
  pass "fm-spawn --relaunch: a Rex claude worker resumes its recorded conversation and records the live session"
}

test_rex_claude_relaunch_keeps_the_recorded_pr_identity() {
  local dir out rc=0 url=https://github.com/example/repo/pull/7
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  dir=$(rex_claude_case rex-pr rx5 claude "$REX_CLAUDE_SESSION" yes "$REX_CLAUDE_LIVE_SESSION")
  printf 'pr=%s\n' "$url" >> "$dir/home/state/rx5.meta"
  out=$(run_rex_spawn "$dir" rx5 --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "a Rex claude relaunch with a recorded PR should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rx5 claude_session_id)" = "$REX_CLAUDE_LIVE_SESSION" ] \
    || fail "the relaunch must record the live session"
  fm_pr_metadata_identity_parse "$dir/home/state/rx5.meta" \
    || fail "the relaunched record must keep a valid PR identity"$'\n'"$(cat "$dir/home/state/rx5.meta")"
  [ "$FM_PR_META_URL" = "$url" ] || fail "the PR identity changed to '$FM_PR_META_URL'"
  pass "fm-spawn --relaunch: a Rex claude relaunch keeps the recorded PR identity valid"
}

test_rex_pi_to_claude_relaunch_does_not_resume_an_old_claude_session() {
  local dir out rc=0 launched
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  dir=$(rex_claude_case rex-pi-claude rx2 pi "$REX_CLAUDE_SESSION" yes "$REX_CLAUDE_LIVE_SESSION")
  out=$(run_rex_spawn "$dir" rx2 --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "a pi to claude Rex relaunch should succeed"$'\n'"$out"$'\n'"$(cat "$dir/rex/fake/log")"
  launched=$(cat "$dir/rex/fake/launched")
  assert_contains "$launched" "claude --dangerously-skip-permissions" "the replacement claude must launch"
  assert_not_contains "$launched" "--resume" \
    "a claude session id left from before the pi work must not be reopened"
  pass "fm-spawn --relaunch: a pi to claude Rex relaunch starts a fresh claude session"
}

test_rex_claude_relaunch_without_a_live_session_file_drops_the_old_id() {
  local dir out rc=0
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  dir=$(rex_claude_case rex-no-record rx3 claude "$REX_CLAUDE_SESSION" yes -)
  out=$(run_rex_spawn "$dir" rx3 --relaunch --harness claude) || rc=$?
  expect_code 0 "$rc" "a Rex claude relaunch should succeed without a session file"$'\n'"$out"$'\n'"$(cat "$dir/rex/fake/log")"
  [ -z "$(meta_field "$dir" rx3 claude_session_id)" ] \
    || fail "a relaunch whose record step finds no session must not keep the old id, got '$(meta_field "$dir" rx3 claude_session_id)'"
  pass "fm-spawn --relaunch: a Rex claude relaunch that records no session leaves no stale id"
}

test_rex_claude_resume_is_off_unless_the_home_opts_in() {
  local dir out rc launched key
  command -v jq >/dev/null 2>&1 || { echo "skip - rex relaunch needs jq"; return 0; }
  for key in absent off; do
    rc=0
    dir=$(REX_CLAUDE_RESUME_KEY=$key rex_claude_case "rex-optout-$key" "rx4$key" claude "$REX_CLAUDE_SESSION" yes "$REX_CLAUDE_LIVE_SESSION")
    out=$(run_rex_spawn "$dir" "rx4$key" --relaunch --harness claude) || rc=$?
    expect_code 0 "$rc" "a Rex claude relaunch should succeed with the key $key"$'\n'"$out"
    assert_not_contains "$out" "rex-claude-resume" "with the key $key the opt-in read must print nothing"
    launched=$(cat "$dir/rex/fake/launched")
    assert_contains "$launched" "claude --dangerously-skip-permissions" "the replacement claude must launch"
    assert_not_contains "$launched" "--resume" "with the key $key a recorded conversation must not be reopened"
    [ -z "$(meta_field "$dir" "rx4$key" claude_session_id)" ] \
      || fail "with the key $key no session id may be recorded, got '$(meta_field "$dir" "rx4$key" claude_session_id)'"
  done
  pass "fm-spawn --relaunch: Rex claude resume stays off unless config/rex-claude-resume is on"
}

test_herdr_reclaim_refuses_an_agent_that_came_back() {
  local dir out rc log
  herdr_case_or_skip gone-herdr-alive rl74 || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  # The server was stopped, so the first read says `missing` - but starting it
  # brings the pane AND its agent back. A rebind here would put a second agent
  # in this task's worktree, which is the whole reason absence is re-proven.
  : > "$dir/fake/herdr-agent-live"

  out=$(run_spawn "$dir" rl74 --relaunch --harness claude); rc=$?
  log=$(cat "$dir/fake/herdr-log")
  expect_code 1 "$rc" "a returning agent must refuse, never be duplicated"$'\n'"$out"$'\n'"$log"
  assert_contains "$out" "alive" "the refusal should name the state it actually read"
  assert_not_contains "$log" "tab create" "a refused reclaim must not mint a second tab"
  assert_not_contains "$log" "workspace create" "a refused reclaim must not create a workspace"
  [ "$(meta_field "$dir" rl74 herdr_pane_id)" = '%7' ] \
    || fail "a refused reclaim rewrote the record's pane id"
  pass "reclaim: a herdr agent that came back with its server refuses, so one worktree keeps one agent"
}

test_herdr_reclaim_keeps_the_task_whole() {
  local dir out rc=0 head_before
  herdr_case_or_skip gone-herdr-work rl75 fmlab '%none' || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  printf 'landed on the branch\n' > "$dir/wt/committed.txt"
  git -C "$dir/wt" add committed.txt
  git -C "$dir/wt" -c user.email=t@example.com -c user.name=t commit -qm "work in progress"
  head_before=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'never committed\n' > "$dir/wt/dirty.txt"

  # A reclaim rebinds the ENDPOINT and nothing else. Everything that identifies
  # the task must come through untouched: a record row the reclaim does not
  # own, the armed watcher check and the private binding that authorizes it,
  # and the status log the supervisor reads.
  printf '%s\n' "pr=https://example.invalid/pr/7" >> "$dir/home/state/rl75.meta"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$dir/home/state/rl75.check.sh"
  chmod 0700 "$dir/home/state/rl75.check.sh"
  FM_HOME="$dir/home" "$ROOT/bin/fm-check-register.sh" rl75 >/dev/null \
    || fail "could not arm a custom check for the reclaim fixture"
  printf 'working: parked on an approval nobody can answer\n' >> "$dir/home/state/rl75.status"

  out=$(run_control "$dir" rl75 relaunch --note "the pane was destroyed; pick the work back up") || rc=$?
  expect_code 0 "$rc" "the owning seat should be able to reclaim a task whose pane is gone"$'\n'"$out"

  [ "$(git -C "$dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "a reclaim moved the worktree's HEAD"
  [ "$(git -C "$dir/wt" rev-parse --abbrev-ref HEAD)" = "task-rl75" ] \
    || fail "a reclaim changed the worktree's branch"
  assert_contains "$(cat "$dir/wt/dirty.txt")" "never committed" \
    "a reclaim destroyed or rewrote an uncommitted change"
  assert_present "$dir/wt/committed.txt" "a reclaim destroyed committed work"

  [ "$(meta_field "$dir" rl75 worktree)" = "$dir/wt" ] \
    || fail "a reclaim must keep the recorded worktree"
  [ "$(meta_field "$dir" rl75 pr)" = "https://example.invalid/pr/7" ] \
    || fail "a reclaim dropped a record row it does not own"
  assert_present "$dir/home/state/rl75.check.sh" "a reclaim retired the task's armed check"
  assert_present "$dir/home/state/rl75.check-trust" "a reclaim broke the armed check's registration"
  assert_contains "$(cat "$dir/home/state/rl75.status")" "parked on an approval nobody can answer" \
    "a reclaim truncated the status log"
  assert_contains "$(cat "$dir/home/data/rl75/brief.md")" "the pane was destroyed" \
    "the replacement must inherit the progress note"
  [ "$(journal_field "$dir" rl75 exit_result)" = endpoint-gone ] \
    || fail "the transaction should record that the endpoint was already gone"
  pass "reclaim: a herdr reclaim rebinds the endpoint and leaves the whole rest of the task alone"
}

test_herdr_rebind_failure_from_a_plain_shell_names_the_real_cause() {
  local dir out rc
  # No HERDR_* env at all, which is how an operator reclaims from ssh or cron.
  # The adapter's ambient session then reads `default` while the record names
  # `fmlab`, but the cross-session launcher guard was never consulted - this
  # seat claims no launcher pane, so placement fell back to the recorded
  # session's labeled container and the container failed for its own reason.
  herdr_case_or_skip gone-herdr-plain rl77 fmlab '%none' || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  : > "$dir/fake/herdr-workspace-create-fails"

  out=$(run_spawn "$dir" rl77 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a container that cannot be ensured must refuse"$'\n'"$out"
  assert_contains "$out" "fmlab" "the refusal should name the session the reclaim was targeting"
  assert_not_contains "$out" "this seat is running in herdr session" \
    "a seat with no launcher pane never hit the cross-session guard, so the refusal must not blame one"
  assert_not_contains "$out" "a reclaim never moves a task to another session" \
    "the operator must not be sent to re-run from another seat when that would not help"
  pass "reclaim: a rebind refused from a plain shell reports the real cause, not a fabricated session mismatch"
}

test_herdr_reclaim_of_a_secondmate_names_its_own_owner() {
  local dir out rc
  herdr_case_or_skip gone-herdr-secondmate rl76 fmlab '%none' || {
    echo "skip - herdr reclaim needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR
  printf '%s\n' "kind=secondmate" "home=$dir/wt" >> "$dir/home/state/rl76.meta"

  out=$(run_spawn "$dir" rl76 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a secondmate reclaim belongs to the secondmate respawn path"
  assert_contains "$out" "--secondmate" "the refusal should name the path that owns this recovery"
  assert_not_contains "$(cat "$dir/fake/herdr-log")" "tab create" \
    "the refusal must happen before any endpoint is created"
  pass "reclaim: a herdr secondmate whose endpoint is gone is sent to its own respawn owner"
}

test_relaunch_reverifies_an_already_in_flight_item_instead_of_rewriting_it() {
  local dir out rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }
  dir=$(new_case reverify rl40)
  add_ship_task "$dir" rl40 claude
  seed_backlog "$dir" rl40 in_flight
  break_tasks_axi_start "$dir"

  out=$(run_control "$dir" rl40 relaunch --note "picking the work back up") || rc=$?
  expect_code 0 "$rc" "a relaunch must not re-run a transition the row already reflects"$'\n'"$out"
  [ "$(backlog_state "$dir" rl40)" = in_flight ] \
    || fail "a relaunch changed an already In-flight item to $(backlog_state "$dir" rl40)"
  pass "relaunch re-reads the backlog item instead of blindly re-running the transition"
}

test_relaunch_moves_a_drifted_item_back_in_flight() {
  local dir out rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }
  dir=$(new_case drifted rl41)
  add_ship_task "$dir" rl41 claude
  seed_backlog "$dir" rl41 queued

  out=$(run_control "$dir" rl41 relaunch --note "picking the work back up") || rc=$?
  expect_code 0 "$rc" "a relaunch onto a drifted item should succeed"$'\n'"$out"
  [ "$(backlog_state "$dir" rl41)" = in_flight ] \
    || fail "a relaunch left its item at $(backlog_state "$dir" rl41)"
  pass "relaunch heals an item that drifted out of In flight while the task stayed live"
}

test_away_branch_relaunch_accepts_existing_dispatchable_items() {
  local dir id out rc state
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  fm_tasks_axi_compatible || {
    pass "skipped: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so dispatch refuses automatic backlog transitions"
    return 0
  }

  for state in in_flight queued; do
    id="rl-away-$state"
    dir=$(new_case "away-$state" "$id")
    add_ship_task "$dir" "$id" claude
    seed_backlog "$dir" "$id" "$state"
    FM_HOME="$dir/home" "$ROOT/bin/fm-afk-contract.sh" enter --spend 1 >/dev/null \
      || fail "away entry failed for a $state relaunch"

    rc=0
    out=$(FM_SUPERVISION_ACTOR=branch run_control "$dir" "$id" relaunch \
      --note "continue the existing task under away supervision") || rc=$?
    expect_code 0 "$rc" "the away branch must relaunch an existing $state item"$'\n'"$out"
    assert_contains "$out" "relaunched $id" \
      "the away branch did not complete the existing $state task's relaunch"
    [ "$(backlog_state "$dir" "$id")" = in_flight ] \
      || fail "the away branch left a relaunched $state item at $(backlog_state "$dir" "$id")"
  done
  pass "away supervision relaunches existing In-flight and queued items under the saturated fresh-spawn spend cap"
}

test_exit_and_relaunch_remove_the_dialog_file() {
  local dir out rc
  dir=$(new_case dialog-file-exit rl70)
  add_ship_task "$dir" rl70 claude
  out=$(run_control "$dir" rl70 exit); rc=$?
  expect_code 0 "$rc" "exit should stop the agent"$'\n'"$out"
  [ ! -e "$dir/home/state/rl70.composer-dialog" ] \
    || fail "exit should remove the dialog file"

  dir=$(new_case dialog-file-relaunch rl71)
  add_ship_task "$dir" rl71 claude
  out=$(run_control "$dir" rl71 relaunch --note "replace the agent"); rc=$?
  expect_code 0 "$rc" "relaunch should replace the agent"$'\n'"$out"
  [ ! -e "$dir/home/state/rl71.composer-dialog" ] \
    || fail "relaunch should remove the dialog file"
  pass "fm-control removes the dialog file after exit and after relaunch"
}

# The lock release removes paths at or under the control lock with rm, so a
# recording rm sees the state directory at the moment of release without a
# second overlapping command.
test_exit_removes_the_dialog_file_before_releasing_the_lock() {
  local dir out rc lock sink trace
  dir=$(new_case dialog-file-order rl72)
  add_ship_task "$dir" rl72 claude
  lock="$dir/home/state/.control-rl72.lock"
  sink="$dir/home/state/rl72.composer-dialog"
  trace="$dir/fake/rm-trace"
  cat > "$dir/fakebin/rm" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    "$lock"|"$lock"/*)
      if [ -e "$sink" ]; then echo present; else echo absent; fi >> "$trace"
      break
      ;;
  esac
done
exec "$(command -v rm)" "\$@"
SH
  chmod +x "$dir/fakebin/rm"
  out=$(run_control "$dir" rl72 exit); rc=$?
  expect_code 0 "$rc" "exit should stop the agent"$'\n'"$out"
  [ ! -e "$lock" ] || fail "exit should release the control lock"
  [ "$(tail -n 1 "$trace" 2>/dev/null)" = absent ] \
    || fail "the dialog file must be gone when the control lock is released, got: $(cat "$trace" 2>/dev/null)"
  pass "fm-control exit removes the dialog file before it releases the control lock"
}

if [ "$#" -eq 0 ]; then
  test_relaunch_off_opencode_removes_tracked_wiring
  test_exit_and_relaunch_remove_the_dialog_file
  test_exit_removes_the_dialog_file_before_releasing_the_lock
fi
# --- fleet seats across the relaunch transaction ----------------------------
# bin/fm-fleet-seats.sh owns the transitions; these drive them through the
# real control plane and launch owner.

pool_case() {  # <case-dir> <id>: two one-seat pools and a pooled ship record
  printf '{"pools":[{"name":"one","capacity":1,"models":["pool-model-a"]},{"name":"two","capacity":1,"models":["pool-model-b"]}]}\n' \
    > "$1/home/config/fleet-seats"
  perl -pi -e 's/^model=.*/model=pool-model-a/' "$1/home/state/$2.meta"
  printf 'spawn_gen=g-old\n' >> "$1/home/state/$2.meta"
}

case_seats() {  # <case-dir> <args...>
  local dir=$1; shift
  # A case that installed the failing-mv stub must still let the seat ledger's
  # own atomic renames through, so the stub always has a real binary to exec.
  env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_ROOT_OVERRIDE \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_REAL_MV="${FM_REAL_MV:-$(command -v mv)}" "$ROOT/bin/fm-fleet-seats.sh" "$@"
}

probe_seat() {  # <case-dir> <model>: another holder's reservation, given back
  local out rc gen
  gen="probe$(date +%s)$RANDOM$RANDOM"
  out=$(case_seats "$1" reserve probe --generation "$gen" --harness pi --model "$2" --holder-pid "$$" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || case_seats "$1" release probe --generation "$gen" --reason prelaunch >/dev/null 2>&1
  printf '%s\n' "$out"
  return "$rc"
}

test_pooled_relaunch_reserves_its_destination_before_stopping() {
  local dir out rc
  dir=$(new_case pooldest rl50)
  mkdir -p "$dir/home/config"
  add_ship_task "$dir" rl50 claude
  pool_case "$dir" rl50
  printf 'kind=ship\nmodel=pool-model-b\nharness=pi\n' > "$dir/home/state/busy.meta"
  out=$(run_control "$dir" rl50 relaunch --model pool-model-b --note "move pools"); rc=$?
  expect_code 1 "$rc" "a cross-pool relaunch into a full pool"$'\n'"$out"
  assert_contains "$out" "pool two is full" "the destination seat was not checked first"
  assert_contains "$out" "relaunch_failure=prelaunch" "the refusal did not classify the untouched agent"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a full destination pool stopped the agent"
  assert_no_grep "/exit" "$dir/fake/literal" "a full destination pool sent the exit command"
  [ "$(meta_field "$dir" rl50 model)" = pool-model-a ] || fail "a refused relaunch changed the record"
  pass "fm-control relaunch: a full destination pool refuses before the old agent is touched"
}

test_same_pool_relaunch_keeps_one_seat_through_the_handoff() {
  local dir out rc gen
  dir=$(new_case poolsame rl51)
  mkdir -p "$dir/home/config"
  add_ship_task "$dir" rl51 claude
  pool_case "$dir" rl51
  out=$(run_control "$dir" rl51 relaunch --model pool-model-a --note "same pool"); rc=$?
  expect_code 0 "$rc" "a same-pool relaunch at full capacity"$'\n'"$out"
  gen=$(meta_field "$dir" rl51 spawn_gen)
  assert_equals "$dir/fake/socket" "$(case_seats "$dir" show rl51 | jq -r --arg g "$gen" '.incarnations[] | select(.generation == $g) | .route.socket_path')" "replacement did not record the fixture's owning socket"
  [ "$(journal_field "$dir" rl51 seat_generation)" = "$gen" ] \
    || fail "the journal did not record the replacement's seat generation"
  [ "$(journal_field "$dir" rl51 seat_previous_generation)" = g-old ] \
    || fail "the journal did not record the replaced generation"
  [ "$(case_seats "$dir" show rl51 | jq -r --arg g "$gen" '.incarnations[] | select(.generation == $g) | .launch_phase')" = started ] \
    || fail "the replacement's seat was not confirmed with its endpoint"
  out=$(probe_seat "$dir" pool-model-a); rc=$?
  expect_code 4 "$rc" "another holder after the same-pool relaunch: $out"
  pass "fm-control relaunch: a same-pool replacement keeps exactly one counted seat"
}

test_relaunch_rollback_releases_only_an_undelivered_candidate() {
  local dir out rc real_mv meta gen
  dir=$(new_case poolrollback rl52)
  mkdir -p "$dir/home/config"
  add_ship_task "$dir" rl52 claude
  pool_case "$dir" rl52
  meta="$dir/home/state/rl52.meta"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_META_PUBLISH_MV_FAIL="$meta" \
    run_control "$dir" rl52 relaunch --model pool-model-a --note "rollback"); rc=$?
  expect_code 1 "$rc" "a failed publication before delivery"$'\n'"$out"
  gen=$(journal_field "$dir" rl52 seat_generation)
  [ "$(case_seats "$dir" show rl52 | jq -r --arg g "$gen" '.incarnations[] | select(.generation == $g) | .lifecycle')" = released ] \
    || fail "a candidate that never reached delivery kept its seat"
  out=$(probe_seat "$dir" pool-model-a); rc=$?
  expect_code 4 "$rc" "the stopped task's record still counts until recovery or cleanup: $out"

  dir=$(new_case pooldelivered rl53)
  mkdir -p "$dir/home/config"
  add_ship_task "$dir" rl53 claude
  pool_case "$dir" rl53
  out=$(FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START=1 \
    run_control "$dir" rl53 relaunch --model pool-model-a --note "delivered"); rc=$?
  expect_code 1 "$rc" "a failure after launch delivery"$'\n'"$out"
  gen=$(journal_field "$dir" rl53 seat_generation)
  [ "$(case_seats "$dir" show rl53 | jq -r --arg g "$gen" '.incarnations[] | select(.generation == $g) | .lifecycle')" = reserved ] \
    || fail "a delivered candidate lost its seat on rollback"
  pass "fm-control relaunch: rollback releases an undelivered candidate and keeps a delivered one counted"
}

sm_case() {  # <case-dir> <id>: a local secondmate record on a pooled model
  local dir=$1 id=$2 home="$1/home"
  mkdir -p "$home/config" "$home/data/$id"
  printf 'claude\n' > "$home/config/secondmate-harness"
  printf '{"pools":[{"name":"one","capacity":1,"models":["pool-model-a"]}]}\n' > "$home/config/fleet-seats"
  printf '# secondmate brief\n' > "$home/data/$id/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf '%s\n' "$id" > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=pool-model-a"
    echo "effort=default"
    echo "home=$dir/smhome"
    echo "spawn_gen=g-sm-old"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
}

test_secondmate_relaunch_confirms_its_seat_inside_one_episode() {
  local dir out rc gen blocker
  dir=$(new_case smseat sm50)
  sm_case "$dir" sm50
  bash -c '. "$1/bin/fm-secondmate-liveness-lib.sh" && fm_supervisor_lifecycle_acquire "$2" sm50 0 && : > "$3" && exec sleep 600' \
    _ "$ROOT" "$dir/home/state" "$dir/episode-held" &
  blocker=$!
  for _ in $(seq 1 50); do [ -e "$dir/episode-held" ] && break; sleep 0.1; done
  out=$(run_control "$dir" sm50 relaunch --model pool-model-a); rc=$?
  kill "$blocker"
  wait "$blocker" 2>/dev/null
  expect_code 1 "$rc" "a relaunch during another lifecycle episode"$'\n'"$out"
  assert_contains "$out" "another lifecycle episode" "the episode refusal was not named"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a relaunch during another episode stopped the agent"

  out=$(run_control "$dir" sm50 relaunch --model pool-model-a --expect-generation g-other); rc=$?
  expect_code 6 "$rc" "a relaunch whose expected generation is stale"$'\n'"$out"
  assert_contains "$out" "generation-mismatch" "the stale generation was not named"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a stale expected generation stopped the agent"

  out=$(run_control "$dir" sm50 relaunch --model pool-model-a --expect-generation g-sm-old); rc=$?
  expect_code 0 "$rc" "a pooled secondmate relaunch"$'\n'"$out"
  gen=$(meta_field "$dir" sm50 spawn_gen)
  [ "$(case_seats "$dir" show sm50 | jq -r --arg g "$gen" '.incarnations[] | select(.generation == $g) | .lifecycle')" = confirmed ] \
    || fail "the started secondmate's seat was not confirmed: $(case_seats "$dir" show sm50)"
  out=$(probe_seat "$dir" pool-model-a); rc=$?
  expect_code 4 "$rc" "another holder beside the relaunched supervisor: $out"
  pass "fm-control relaunch: a secondmate relaunch runs in one episode, honors its expected generation, and confirms its seat"
}

test_host_relaunch_records_terminal_predecessor() {
  local dir out rc
  dir=$(new_case host-receipt sm62)
  sm_case "$dir" sm62
  for gen in g-sm-old s.test.new; do
    printf 'schema=fm-remote-seat-receipt.v1\noperation=%s\nrequested_generation=%s\nphase=started\n' "$gen" "$gen" > "$dir/home/state/sm62.seat-operation.$gen"
  done
  out=$(FM_REMOTE_SEAT_OPERATION=s.test.new FM_SPAWN_SEAT_GENERATION=s.test.new run_control "$dir" sm62 relaunch --model pool-model-a); rc=$?
  expect_code 0 "$rc" "host relaunch with retained predecessor receipt: $out"
  assert_equals dead-after-start "$(sed -n 's/^phase=//p' "$dir/home/state/sm62.seat-operation.g-sm-old")" "the host forgot its predecessor's terminal outcome"
  assert_equals s.test.new "$(meta_field "$dir" sm62 spawn_gen)" "host relaunch did not publish the replacement"
  assert_equals started "$(sed -n 's/^phase=//p' "$dir/home/state/sm62.seat-operation.s.test.new")" "fractional host startup wait did not confirm its receipt"
  pass "host relaunch persists the predecessor's terminal outcome before endpoint reuse"
}

test_unpooled_supervisor_spawn_keeps_prior_success_semantics() {
  local dir out rc
  dir=$(new_case unpooled-supervisor sm60)
  sm_case "$dir" sm60
  printf '{"pools":[{"name":"unrelated","capacity":1,"models":["another-model"]}]}\n' > "$dir/home/config/fleet-seats"
  printf 'bash' > "$dir/fake/command"
  printf 'bash' > "$dir/fake/becomes"
  out=$(FM_CONTROL_LAUNCH_WAIT=0 run_spawn "$dir" sm60 --relaunch --harness claude --model pool-model-a); rc=$?
  expect_code 0 "$rc" "unpooled supervisor spawn with a shell-only endpoint: $out"
  [ "$(meta_field "$dir" sm60 spawn_gen)" != g-sm-old ] || fail "unpooled launch did not publish its generation"
  pass "unpooled local supervisors preserve ordinary spawn success semantics"
}

replacement_launch_delivered() {  # <case-dir>: either supported launch carrier
  grep -Eq 'encode launch-brief|Firstmate operational input waiting: read' "$1/fake/literal"
}

test_unconfirmed_predecessor_prevents_control_launch() {
  local dir out rc
  dir=$(new_case launch-carrier-control sm69)
  sm_case "$dir" sm69
  out=$(run_control "$dir" sm69 relaunch --model pool-model-a); rc=$?
  expect_code 0 "$rc" "a successful Claude relaunch must calibrate the delivery detector: $out"
  replacement_launch_delivered "$dir" || fail "the delivery detector missed a successful Claude launch"
  assert_equals claude "$(cat "$dir/fake/command")" "the calibration did not start Claude"

  dir=$(new_case unconfirmed-control sm61)
  sm_case "$dir" sm61
  printf 'bash' > "$dir/fake/command"
  # shellcheck disable=SC2016 # Variables expand in the child shell.
  env PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir/fake" FM_HOME="$dir/home" SEATS="$ROOT/bin/fm-fleet-seats.sh" bash -c '
    "$SEATS" reserve sm61 --generation g-sm-old --kind secondmate --harness claude --model pool-model-a --holder-pid "$$" >/dev/null || exit 1
    route="$FM_HOME/state/submitted-route"
    (umask 077 && printf "{\"placement\":\"local\",\"backend\":\"tmux\",\"target\":\"fmses:fm-sm61\",\"home\":null,\"host\":null,\"remote_root\":null,\"spawn_gen\":\"g-sm-old\"}\n" > "$route")
    "$SEATS" dispatch sm61 --generation g-sm-old --route-file "$route" >/dev/null
  ' || fail "submitting the predecessor"
  out=$(run_control "$dir" sm61 relaunch --model pool-model-a); rc=$?
  expect_code 1 "$rc" "a manual relaunch beside an executable buffered predecessor: $out"
  assert_contains "$out" "no replacement was launched" "control did not stop at the predecessor-release refusal"
  assert_equals reserved "$(case_seats "$dir" show sm61 | jq -r '.incarnations[] | select(.generation=="g-sm-old") | .lifecycle')" "control released the buffered predecessor"
  if replacement_launch_delivered "$dir"; then
    fail "control delivered a replacement over the buffered predecessor"
  fi
  assert_equals bash "$(cat "$dir/fake/command")" "control started a replacement over the buffered predecessor"
  out=$(run_spawn "$dir" sm61 --relaunch --harness claude --model pool-model-a); rc=$?
  expect_code 1 "$rc" "standalone relaunch beside an executable buffered predecessor: $out"
  assert_contains "$out" "no replacement was launched" "standalone spawn ignored predecessor uncertainty"
  assert_equals reserved "$(case_seats "$dir" show sm61 | jq -r '.incarnations[] | select(.generation=="g-sm-old") | .lifecycle')" "standalone spawn freed the buffered predecessor"
  if replacement_launch_delivered "$dir"; then
    fail "standalone spawn delivered over the buffered predecessor"
  fi
  assert_equals bash "$(cat "$dir/fake/command")" "standalone spawn started a replacement over the buffered predecessor"
  pass "manual and standalone relaunches retain an executable buffered predecessor"
}

test_observed_predecessors_and_opt_out_successors() {
  local dir kind out rc gen old home route
  for kind in ship scout secondmate optout; do
    dir=$(new_case "observed-$kind" rl63)
    mkdir -p "$dir/home/config"
    if [ "$kind" = secondmate ]; then
      sm_case "$dir" rl63
      old=g-sm-old
      printf '{"pools":[{"name":"unrelated","capacity":1,"models":["another-model"]}]}\n' > "$dir/home/config/fleet-seats"
    else
      add_ship_task "$dir" rl63 claude
      pool_case "$dir" rl63
      old=g-old
      [ "$kind" != scout ] || perl -pi -e 's/^kind=ship/kind=scout/' "$dir/home/state/rl63.meta"
    fi
    home="$dir/home"
    route="$home/state/predecessor-route"
    # shellcheck disable=SC2016
    env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_ROOT_OVERRIDE \
      PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir/fake" \
      FM_HOME="$home" SEATS="$ROOT/bin/fm-fleet-seats.sh" bash -c '
        "$SEATS" reserve rl63 --generation "$1" --kind "$2" --harness claude --model pool-model-a --holder-pid "$$" >/dev/null || exit 1
        (umask 077 && printf "{\"placement\":\"local\",\"backend\":\"tmux\",\"target\":\"fmses:fm-rl63\",\"home\":null,\"host\":null,\"remote_root\":null,\"spawn_gen\":\"%s\"}\n" "$1" > "$3")
        "$SEATS" dispatch rl63 --generation "$1" --route-file "$3" >/dev/null
      ' _ "$old" "${kind/optout/ship}" "$route" || fail "could not dispatch the predecessor for $kind"
    assert_equals "$dir/fake/socket" "$(case_seats "$dir" show rl63 | jq -r --arg g "$old" '.incarnations[] | select(.generation == $g) | .route.socket_path')" "$kind predecessor dispatch used a socket outside the fixture"
    assert_equals reserved "$(case_seats "$dir" show rl63 | jq -r --arg g "$old" '.incarnations[] | select(.generation == $g) | .lifecycle')" "the fixture predecessor was already confirmed"
    if [ "$kind" = optout ]; then
      cp "$home/config/fleet-seats" "$dir/policy"
      rm "$home/config/fleet-seats"
    fi
    out=$(run_control "$dir" rl63 exit); rc=$?
    expect_code 0 "$rc" "exit observing $kind predecessor: $out"
    assert_equals true "$(case_seats "$dir" show rl63 | jq -r --arg g "$old" '.incarnations[] | select(.generation == $g) | .startup_confirmed')" "exit lost the observed startup for $kind"
    out=$(run_control "$dir" rl63 relaunch --model pool-model-a --note "observed predecessor"); rc=$?
    expect_code 0 "$rc" "observed $kind predecessor: $out"
    gen=$(meta_field "$dir" rl63 spawn_gen)
    assert_equals released "$(case_seats "$dir" show rl63 | jq -r --arg g "$old" '.incarnations[] | select(.generation == $g) | .lifecycle')" "the observed predecessor stayed counted"
    assert_equals confirmed "$(case_seats "$dir" show rl63 | jq -r --arg g "$gen" '.incarnations[] | select(.generation == $g) | .lifecycle')" "the successor did not confirm"
    [ "$kind" != optout ] || cp "$dir/policy" "$home/config/fleet-seats"
    out=$(run_control "$dir" rl63 relaunch --model pool-model-a --note "ordinary next relaunch"); rc=$?
    expect_code 0 "$rc" "next $kind relaunch: $out"
  done
  pass "observed worker and unpooled supervisor predecessors confirm before stop, including policy opt-out handoffs"
}

test_standalone_relaunch_completes_the_predecessor_handoff() {
  local dir kind old gen model out rc route
  for kind in ship scout secondmate; do
    dir=$(new_case "standalone-$kind" rl64)
    if [ "$kind" = secondmate ]; then
      sm_case "$dir" rl64
      old=g-sm-old
    else
      add_ship_task "$dir" rl64 claude
      old=g-old
      [ "$kind" != scout ] || perl -pi -e 's/^kind=ship/kind=scout/' "$dir/home/state/rl64.meta"
    fi
    mkdir -p "$dir/home/config"
    pool_case "$dir" rl64 || fail "standalone pool fixture"
    perl -pi -e "s/^spawn_gen=.*/spawn_gen=$old/" "$dir/home/state/rl64.meta"
    route="$dir/home/state/old-route"
    # shellcheck disable=SC2016 # Variables expand in the child shell.
    env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_ROOT_OVERRIDE \
      PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir/fake" FM_HOME="$dir/home" SEATS="$ROOT/bin/fm-fleet-seats.sh" bash -c '
      "$SEATS" reserve rl64 --generation "$1" --kind "$2" --harness claude --model pool-model-a --holder-pid "$$" >/dev/null || exit 1
      (umask 077 && printf "{\"placement\":\"local\",\"backend\":\"tmux\",\"target\":\"fmses:fm-rl64\",\"spawn_gen\":\"%s\"}\n" "$1" > "$3")
      "$SEATS" dispatch rl64 --generation "$1" --route-file "$3" >/dev/null
    ' _ "$old" "$kind" "$route" || fail "could not dispatch the standalone predecessor"
    for model in pool-model-b pool-model-a; do
      out=$(run_control "$dir" rl64 exit); rc=$?
      expect_code 0 "$rc" "stop before standalone $kind relaunch: $out"
      out=$(FM_CONTROL_LAUNCH_WAIT=0.1 run_spawn "$dir" rl64 --relaunch --harness claude --model "$model"); rc=$?
      expect_code 0 "$rc" "standalone $kind handoff: $out"
      gen=$(meta_field "$dir" rl64 spawn_gen)
      assert_equals released "$(case_seats "$dir" show rl64 | jq -r --arg g "$old" '.incarnations[] | select(.generation == $g) | .lifecycle')" "standalone spawn stranded its predecessor"
      assert_equals 1 "$(case_seats "$dir" show rl64 | jq '[.incarnations[] | select(.lifecycle == "reserved" or .lifecycle == "confirmed")] | length')" "standalone spawn left multiple generations counted"
      if [ "$model" = pool-model-b ]; then
        out=$(probe_seat "$dir" pool-model-a); rc=$?
        expect_code 0 "$rc" "the old pool stayed occupied: $out"
      fi
      out=$(probe_seat "$dir" "$model"); rc=$?
      expect_code 4 "$rc" "standalone replacement lost its seat: $out"
      if [ "$kind" = secondmate ]; then
        assert_equals true "$(case_seats "$dir" show rl64 | jq -r --arg g "$gen" '.incarnations[] | select(.generation == $g) | .startup_confirmed')" "fractional startup wait did not confirm the supervisor"
      fi
      old=$gen
    done
  done
  pass "standalone worker and supervisor relaunches release exact predecessors before replacement delivery"
}

test_fractional_supervisor_startup_timeout_retains_the_launch() {
  local dir out rc gen
  dir=$(new_case fractional-timeout sm65)
  sm_case "$dir" sm65
  printf 'bash' > "$dir/fake/command"
  printf 'bash' > "$dir/fake/becomes"
  out=$(FM_CONTROL_LAUNCH_WAIT=0.05 FM_CONTROL_POLL=0.01 run_spawn "$dir" sm65 --relaunch --harness claude --model pool-model-a); rc=$?
  expect_code 1 "$rc" "fractional startup timeout: $out"
  assert_contains "$out" "startup was not confirmed" "the fractional wait failed outside startup polling"
  gen=$(meta_field "$dir" sm65 spawn_gen)
  assert_equals true "$(case_seats "$dir" show sm65 | jq --arg g "$gen" 'any(.incarnations[]; .generation == $g and .lifecycle == "reserved" and .startup_confirmed == false and .launch_phase == "dispatching" and .route.spawn_gen == $g)')" "timeout lost its dispatched generation or route"
  out=$(probe_seat "$dir" pool-model-a); rc=$?
  expect_code 4 "$rc" "a fractional timeout freed its submitted seat: $out"
  pass "fractional supervisor startup timeouts retain the exact submitted generation and route"
}

test_existing_host_generations_recover_through_observing_operations() {
  local dir home st verb out rc disp receipt generation
  . "$ROOT/tests/remote-herdr-fixture.sh"
  for verb in launch relaunch; do
    generation="replacement.$RANDOM.$RANDOM"
    dir=$(new_case "host-existing-$verb" sm67)
    sm_case "$dir" sm67
    home="$dir/smhome"
    st="$home/state/parent-route"
    mkdir -p "$st" "$home/config" "$dir/user-home"
    mkdir -p "$home/data/.parent-route/sm67"
    cp "$dir/home/data/sm67/brief.md" "$home/data/.parent-route/sm67/brief.md"
    cp "$dir/home/config/fleet-seats" "$home/config/fleet-seats"
    install_remote_herdr_fixture "$dir/herdr" "$dir/herdr-state" "$dir/herdr-log" "$dir/herdr-fail" "$TMP_ROOT/hr.sock"
    jq -n --arg h "$home" '{next:3,workspaces:[{workspace_id:"w1",label:"2ndmate-sm67",cwd:$h}],tabs:[{tab_id:"w1:t2",label:"1",workspace_id:"w1",pane_id:"w1:p2",cwd:$h}],typed:{"w1:p2":true},working:{}}' > "$dir/herdr-state"
    fm_write_meta "$st/sm67.meta" kind=secondmate mode=secondmate harness=claude model=pool-model-a effort=medium \
      backend=herdr window=fm-remote:w1:p2 endpoint_task_id=sm67 herdr_session=fm-remote \
      herdr_workspace_id=w1 herdr_tab_id=w1:t2 herdr_pane_id=w1:p2 \
      "worktree=$home" "project=$home" "home=$home" spawn_gen=actual.old
    out=$(run_existing_host "$dir" launch sm67 claude pool-model-a medium herdr --operation observing.old); rc=$?
    expect_code 0 "$rc" "host import of the running generation: $out"
    disp=$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | tail -1)
    assert_present "$dir/host-root/state/remote-secondmate-history/sm67.operation.observing.old" "host did not retain operation history in its disposable root"
    assert_equals 'existing actual.old' "$(printf '%s\n' "$disp" | jq -r '.disposition + " " + .actual_generation')" "host did not persist its existing-generation binding"
    assert_absent "$st/sm67.seat-operation.actual.old" "import invented a generation-named receipt"
    receipt="$st/sm67.seat-operation.observing.old"
    cp "$receipt" "$dir/observing-receipt"
    jq '.typed={} | .working={}' "$dir/herdr-state" > "$dir/herdr-dead"
    mv "$dir/herdr-dead" "$dir/herdr-state"
    rm "$receipt"
    printf 'schema=fm-remote-seat-receipt.v1\noperation=foreign\nrequested_generation=wrong\nactual_generation=actual.old\nphase=started\n' > "$st/sm67.seat-operation.foreign"
    out=$(run_existing_host "$dir" launch sm67 claude pool-model-a medium herdr --operation refused.missing); rc=$?
    expect_code 1 "$rc" "missing or foreign predecessor evidence: $out"
    assert_contains "$out" 'no confirmed startup or proven endpoint destruction' "host accepted a foreign generation binding"
    assert_equals actual.old "$(sed -n 's/^spawn_gen=//p' "$st/sm67.meta")" "a refused recovery changed the predecessor"
    cp "$dir/observing-receipt" "$receipt"
    if [ "$verb" = launch ]; then
      out=$(run_existing_host "$dir" disposition sm67 --operation observing.old)
      disp=$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | tail -1)
      assert_equals 'dead-after-start actual.old' "$(printf '%s\n' "$disp" | jq -r '.disposition + " " + .actual_generation')" "host could not reconcile its imported generation before recovery"
      out=$(run_existing_host "$dir" launch sm67 claude pool-model-a medium herdr --operation "$generation" --previous actual.old); rc=$?
    else
      out=$(run_existing_host "$dir" relaunch sm67 claude pool-model-a medium --operation "$generation" --previous actual.old); rc=$?
    fi
    expect_code 0 "$rc" "host $verb after an imported generation died: $out"
    assert_equals "$generation" "$(sed -n 's/^spawn_gen=//p' "$st/sm67.meta")" "host recovery did not publish the replacement"
    assert_equals dead-after-start "$(sed -n 's/^phase=//p' "$receipt")" "host recovery left the observing receipt nonterminal"
    assert_equals observing.old "$(sed -n 's/^requested_generation=//p' "$receipt")" "terminalization rewrote the request generation"
    assert_equals actual.old "$(sed -n 's/^actual_generation=//p' "$receipt")" "terminalization lost the actual generation"
    out=$(run_existing_host "$dir" disposition sm67 --operation observing.old)
    disp=$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | tail -1)
    assert_equals 'dead-after-start actual.old' "$(printf '%s\n' "$disp" | jq -r '.disposition + " " + .actual_generation')" "endpoint reuse revived the observing operation"
    disp=$(run_existing_host "$dir" disposition sm67 --operation "$generation" | sed -n 's/^seat_disposition=//p' | tail -1)
    assert_equals started "$(printf '%s\n' "$disp" | jq -r .disposition)" "the ordinary replacement did not confirm startup"
    # Lose or replace the delivered operation's receipt, then retry the exact
    # relaunch token against a real fixture endpoint. Neither case may stop it.
    cp "$st/sm67.meta" "$dir/before-damaged-retry.meta"
    cp "$dir/herdr-log" "$dir/before-damaged-retry.log"
    receipt="$st/sm67.seat-operation.$generation"
    if [ "$verb" = launch ]; then
      rm "$receipt"
    else
      perl -pi -e 's/^operation=.*/operation=foreign.operation/' "$receipt"
      cp "$receipt" "$dir/foreign-receipt"
    fi
    out=$(run_existing_host "$dir" relaunch sm67 claude pool-model-a medium --operation "$generation" --previous actual.old); rc=$?
    expect_code 1 "$rc" "retrying a delivered token after receipt damage: $out"
    cmp -s "$dir/before-damaged-retry.meta" "$st/sm67.meta" || fail "a damaged receipt retry changed its live generation"
    cmp -s "$dir/before-damaged-retry.log" "$dir/herdr-log" || fail "a damaged receipt retry touched its live endpoint"
    if [ "$verb" = launch ]; then
      assert_absent "$receipt" "a delivered token recreated its lost receipt"
    else
      cmp -s "$receipt" "$dir/foreign-receipt" || fail "a delivered token overwrote its foreign receipt"
    fi
    disp=$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | tail -1)
    assert_equals unknown "$(printf '%s\n' "$disp" | jq -r .disposition)" "receipt damage was reported as a settled outcome"
  done
  pass "host launch and relaunch recover imported generations and refuse damaged-receipt retries without endpoint effects"
}

run_existing_host() {
  local dir=$1 operation='' previous=- arg prior='' record='' link
  shift
  mkdir -p "$dir/host-root"
  for link in bin .agents skills AGENTS.md; do
    [ -e "$dir/host-root/$link" ] || ln -s "$ROOT/$link" "$dir/host-root/$link"
  done
  case "$1" in
    launch|relaunch)
      for arg in "$@"; do
        case "$prior" in --operation) operation=$arg ;; --previous) previous=$arg ;; esac
        prior=$arg
      done
      record=$(jq -cn --arg t "$2" --arg g "$operation" --arg p "$previous" \
        --arg m "$4" --arg home "$dir/smhome" --arg state "$dir/home/state" '
        {schema:"fm-fleet-seat-holder.v2", state_dir:$state, task:$t, revision:2,
         incarnations:[{generation:$g, previous_generation:(if $p == "-" then null else $p end),
           kind:"secondmate", model:$m, lifecycle:"reserved", launch_phase:"dispatching",
           route:{placement:"remote", operation:$g, home:$home}}]}')
      ;;
  esac
  env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_ROOT_OVERRIDE \
    -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    PATH="$dir/herdr/bin:$dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$dir/host-root" FM_HOME="$dir/smhome" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_LAUNCH_WAIT=0.05 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_POLL=0.01 \
    "$ROOT/bin/fm-remote-secondmate-control.sh" "$@" <<< "$record" 2>&1
}

test_host_prelaunch_refusal_releases_candidate_for_corrected_launch() {
  local dir out rc receipt
  . "$ROOT/tests/remote-herdr-fixture.sh"
  dir=$(new_case host-prelaunch-retry sm69)
  sm_case "$dir" sm69
  mkdir -p "$dir/smhome/data/.parent-route/sm69" "$dir/smhome/config"
  cp "$dir/home/data/sm69/brief.md" "$dir/smhome/data/.parent-route/sm69/brief.md"
  cp "$dir/home/config/fleet-seats" "$dir/smhome/config/fleet-seats"
  install_remote_herdr_fixture "$dir/herdr" "$dir/herdr-state" "$dir/herdr-log" "$dir/herdr-fail" "$TMP_ROOT/prelaunch-retry.sock"
  out=$(run_existing_host "$dir" launch sm69 invalid-harness pool-model-a medium herdr --operation rejected.op); rc=$?
  expect_code 1 "$rc" "unverified host harness refusal: $out"
  receipt="$dir/smhome/state/parent-route/sm69.seat-operation.rejected.op"
  assert_equals prelaunch "$(sed -n 's/^phase=//p' "$receipt")" "definitive harness refusal was not persisted as prelaunch"
  out=$(run_existing_host "$dir" disposition sm69 --operation rejected.op)
  assert_equals prelaunch "$(printf '%s\n' "$out" | sed -n 's/.*\"disposition\":\"\([^\"]*\)\".*/\1/p' | tail -1)" \
    "later disposition did not preserve the prelaunch refusal"
  printf '%s\n' invalid > "$dir/smhome/config/codex-permission-mode"
  out=$(run_existing_host "$dir" launch sm69 claude pool-model-a medium herdr --operation rejected.config); rc=$?
  expect_code 1 "$rc" "host spawn configuration refusal: $out"
  assert_equals prelaunch "$(sed -n 's/^phase=//p' "$dir/smhome/state/parent-route/sm69.seat-operation.rejected.config")" "spawn preflight refusal was not persisted"
  out=$(run_existing_host "$dir" disposition sm69 --operation rejected.config)
  assert_equals prelaunch "$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | jq -r .disposition)" "spawn refusal replay became unknown"
  [ ! -e "$dir/smhome/state/parent-route/sm69.meta" ] || fail "refused spawn published endpoint metadata"
  printf '%s\n' bypass > "$dir/smhome/config/codex-permission-mode"
  cat > "$dir/fakebin/cursor-agent" <<'SH'
#!/usr/bin/env bash
case "$1" in
  --help) printf '%s\n' 'Cursor Agent CLI' ;;
  --list-models) printf '%s\n' 'different-model' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/cursor-agent"
  out=$(run_existing_host "$dir" launch sm69 cursor pool-model-a medium herdr --operation rejected.cursor); rc=$?
  expect_code 1 "$rc" "later host spawn model refusal: $out"
  assert_contains "$out" "Cursor model 'pool-model-a' is not available" "fixture did not reach later spawn validation"
  assert_equals prelaunch "$(sed -n 's/^phase=//p' "$dir/smhome/state/parent-route/sm69.seat-operation.rejected.cursor")" "later spawn refusal was not persisted"
  out=$(run_existing_host "$dir" disposition sm69 --operation rejected.cursor)
  assert_equals prelaunch "$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | jq -r .disposition)" "later spawn refusal replay became unknown"
  [ ! -e "$dir/smhome/state/parent-route/sm69.meta" ] || fail "later refused spawn published endpoint metadata"
  out=$(run_existing_host "$dir" launch sm69 claude pool-model-a medium herdr --operation corrected.op); rc=$?
  expect_code 0 "$rc" "corrected host launch after prelaunch refusal: $out"
  assert_equals corrected.op "$(sed -n 's/^spawn_gen=//p' "$dir/smhome/state/parent-route/sm69.meta")" \
    "corrected launch did not publish its generation"
  out=$(run_existing_host "$dir" relaunch sm69 claude pool-model-a invalid-effort --operation rejected.effort --previous corrected.op); rc=$?
  expect_code 1 "$rc" "host effort refusal: $out"
  assert_equals prelaunch "$(sed -n 's/^phase=//p' "$dir/smhome/state/parent-route/sm69.seat-operation.rejected.effort")" "effort refusal was not persisted"
  jq '.typed={} | .working={}' "$dir/herdr-state" > "$dir/herdr-dead"
  mv "$dir/herdr-dead" "$dir/herdr-state"
  out=$(run_existing_host "$dir" relaunch sm69 claude pool-model-a medium --operation corrected.relaunch --previous corrected.op); rc=$?
  expect_code 0 "$rc" "corrected host relaunch after effort refusal: $out"
  assert_equals corrected.relaunch "$(sed -n 's/^spawn_gen=//p' "$dir/smhome/state/parent-route/sm69.meta")" "corrected relaunch did not publish its generation"
  jq '.typed={} | .working={}' "$dir/herdr-state" > "$dir/herdr-dead"
  mv "$dir/herdr-dead" "$dir/herdr-state"
  printf '%s\n' invalid > "$dir/smhome/config/codex-permission-mode"
  out=$(run_existing_host "$dir" launch sm69 claude pool-model-a medium herdr --operation rejected.recovery --previous corrected.relaunch); rc=$?
  expect_code 1 "$rc" "dead predecessor recovery spawn refusal: $out"
  receipt="$dir/smhome/state/parent-route/sm69.seat-operation.rejected.recovery"
  assert_equals prelaunch "$(sed -n 's/^phase=//p' "$receipt")" "recovery refusal was not persisted"
  assert_equals true "$(sed -n 's/^old_destroyed=//p' "$receipt")" "recovery lost predecessor destruction evidence"
  out=$(run_existing_host "$dir" disposition sm69 --operation rejected.recovery)
  assert_equals prelaunch "$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | jq -r .disposition)" "recovery refusal replay became unknown"
  assert_equals true "$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | jq -r .old_destroyed)" "replay lost predecessor destruction evidence"
  printf '%s\n' bypass > "$dir/smhome/config/codex-permission-mode"
  out=$(run_existing_host "$dir" launch sm69 claude pool-model-a medium herdr --operation corrected.recovery --previous corrected.relaunch); rc=$?
  expect_code 0 "$rc" "corrected recovery launch after prelaunch refusal: $out"
  assert_equals corrected.recovery "$(sed -n 's/^spawn_gen=//p' "$dir/smhome/state/parent-route/sm69.meta")" "corrected recovery did not publish its generation"
  pass "a definitive host-side prelaunch refusal releases its candidate and accepts a corrected launch"
}

test_host_prestop_journal_refusal_persists_prelaunch() {
  local phase mode dir out rc receipt expected real_mv effect
  . "$ROOT/tests/remote-herdr-fixture.sh"
  real_mv=$(command -v mv)
  for phase in noted stopping; do
    for mode in refusal interrupted; do
      dir=$(new_case "prestop-$phase-$mode" sm70)
      sm_case "$dir" sm70
      mkdir -p "$dir/smhome/data/.parent-route/sm70" "$dir/smhome/config"
      cp "$dir/home/data/sm70/brief.md" "$dir/smhome/data/.parent-route/sm70/brief.md"
      cp "$dir/home/config/fleet-seats" "$dir/smhome/config/fleet-seats"
      install_remote_herdr_fixture "$dir/herdr" "$dir/herdr-state" "$dir/herdr-log" "$dir/herdr-fail" "$TMP_ROOT/prestop-$phase-$mode.sock"
      out=$(run_existing_host "$dir" launch sm70 claude pool-model-a medium herdr --operation original); rc=$?
      expect_code 0 "$rc" "initial host launch: $out"
      cp "$dir/smhome/state/parent-route/sm70.meta" "$dir/before.meta"
      cp "$dir/herdr-log" "$dir/before.log"
      cp "$dir/smhome/data/.parent-route/sm70/brief.md" "$dir/before.brief"
      make_mv_failure_stub "$dir"
      expected=prelaunch
      [ "$mode" != interrupted ] || expected=unknown
      rc=0
      out=$(FM_REAL_MV="$real_mv" FM_FAKE_PRESTOP_PHASE="$phase" FM_FAKE_PRESTOP_INTERRUPT="$( [ "$mode" = interrupted ] && echo 1 || echo 0 )" \
        run_existing_host "$dir" relaunch sm70 claude pool-model-a medium --operation refused --previous original); rc=$?
      [ "$rc" -ne 0 ] || fail "journal failure succeeded: $phase/$mode"
      receipt="$dir/smhome/state/parent-route/sm70.seat-operation.refused"
      if [ "$mode" = refusal ]; then
        expect_code 1 "$rc" "definitive journal refusal: $out"
        assert_equals prelaunch "$(sed -n 's/^phase=//p' "$receipt")" "pre-stop rollback did not persist prelaunch"
      else
        assert_equals received "$(sed -n 's/^phase=//p' "$receipt")" "interruption was reclassified as a refusal"
      fi
      cmp -s "$dir/before.meta" "$dir/smhome/state/parent-route/sm70.meta" || fail "pre-stop failure changed predecessor"
      out=$(FM_REAL_MV="$real_mv" run_existing_host "$dir" disposition sm70 --operation refused)
      assert_equals "$expected" "$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | jq -r .disposition)" "journal outcome did not replay ($phase/$mode): $out"
      tail -n +"$(( $(wc -l < "$dir/before.log") + 1 ))" "$dir/herdr-log" >"$dir/effects.log"
      for effect in 'pane send' 'pane write' 'workspace close' 'tab close'; do
        assert_no_grep "$effect" "$dir/effects.log" "pre-stop rollback touched endpoint lifecycle"
      done
      cmp -s "$dir/before.brief" "$dir/smhome/data/.parent-route/sm70/brief.md" || fail "pre-stop rollback did not restore instructions"
      if [ "$mode" = refusal ]; then
        jq '.typed={} | .working={}' "$dir/herdr-state" >"$dir/dead"
        mv "$dir/dead" "$dir/herdr-state"
        out=$(FM_REAL_MV="$real_mv" run_existing_host "$dir" relaunch sm70 claude pool-model-a medium --operation corrected --previous original); rc=$?
        expect_code 0 "$rc" "corrected relaunch after journal refusal: $out"
      fi
    done
  done
  pass "pre-stop journal refusals persist prelaunch while interrupted operations stay unknown"
}

test_verified_do_exit_refusals_persist_only_before_delivery() {
  local mode dir out rc expected gen receipt home
  for mode in pending unknown unclassified interrupt send; do
    dir=$(new_case "exit-refusal-$mode" sm71)
    sm_case "$dir" sm71
    home="$dir/home"
    receipt="$home/state/sm71.seat-operation.candidate"
    printf 'schema=fm-remote-seat-receipt.v1\noperation=candidate\nverb=relaunch\nrequested_generation=candidate\nprevious_generation=g-sm-old\nphase=received\n' >"$receipt"
    expected=prelaunch
    case "$mode" in
      pending) printf draft >"$dir/fake/composer" ;;
      unclassified) printf some-unrelated-process >"$dir/fake/command" ;;
      interrupt)
        expected=received
        gen=$("$ROOT/bin/fm-busy-event.sh" arm "$home/state" sm71)
        printf 'busy_gen=%s\n' "$gen" >>"$home/state/sm71.meta"
        "$ROOT/bin/fm-busy-event.sh" apply "$home/state" sm71 busy --gen "$gen" --source claude-hook --event user-prompt-submit >/dev/null
        ;;
      send) expected=received ;;
    esac
    out=$(FM_REMOTE_SEAT_FRESH=1 FM_REMOTE_SEAT_OPERATION=candidate FM_SPAWN_SEAT_GENERATION=candidate \
      FM_FAKE_COMPOSER_READ_FAIL="$( [ "$mode" = unknown ] && echo 1 )" \
      FM_FAKE_INTERRUPT_SEND_FAIL="$( [ "$mode" = interrupt ] && echo 1 || echo 0 )" \
      FM_FAKE_EXIT_SEND_FAIL="$( [ "$mode" = send ] && echo 1 || echo 0 )" \
      run_control "$dir" sm71 relaunch --harness claude --model pool-model-a); rc=$?
    expect_code 1 "$rc" "$mode exit refusal: $out"
    assert_equals "$expected" "$(sed -n 's/^phase=//p' "$receipt")" "$mode classified delivery incorrectly"
    assert_grep 'spawn_gen=g-sm-old' "$home/state/sm71.meta" "$mode changed predecessor generation"
    if [ "$expected" = prelaunch ]; then
      assert_no_grep /exit "$dir/fake/literal" "pre-delivery refusal attempted exit"
      assert_no_grep C-c "$dir/fake/keys" "pre-delivery refusal attempted interrupt"
      assert_no_grep Escape "$dir/fake/keys" "pre-delivery refusal attempted interrupt"
      mkdir -p "$dir/smhome/state/parent-route"
      cp "$receipt" "$dir/smhome/state/parent-route/sm71.seat-operation.candidate"
      cp "$home/state/sm71.control-relaunch" "$dir/smhome/state/parent-route/sm71.control-relaunch"
      out=$(run_existing_host "$dir" disposition sm71 --operation candidate)
      assert_equals prelaunch "$(printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | jq -r .disposition)" "$mode journal demoted explicit refusal"
      : >"$dir/fake/composer"
      printf claude >"$dir/fake/command"
      out=$(run_control "$dir" sm71 relaunch --harness claude --model pool-model-a); rc=$?
      expect_code 0 "$rc" "corrected relaunch after $mode refusal: $out"
    elif [ "$mode" = interrupt ]; then
      assert_grep Escape "$dir/fake/keys" "interrupt case did not attempt delivery"
    else
      assert_grep /exit "$dir/fake/literal" "send case did not attempt delivery"
    fi
  done
  pass "verified do_exit refusals persist prelaunch before delivery and preserve unknown after interrupt or send attempts"
}

test_control_terminalizes_all_observing_predecessor_receipts() {
  local dir out rc op receipt
  dir=$(new_case host-alias-stop sm68)
  sm_case "$dir" sm68
  for op in observing.one observing.two; do
    printf 'schema=fm-remote-seat-receipt.v1\noperation=%s\nrequested_generation=%s\nactual_generation=g-sm-old\nphase=existing\n' "$op" "$op" > "$dir/home/state/sm68.seat-operation.$op"
  done
  printf 'schema=fm-remote-seat-receipt.v1\noperation=replacement.new\nrequested_generation=replacement.new\nphase=received\n' > "$dir/home/state/sm68.seat-operation.replacement.new"
  printf 'schema=fm-remote-seat-receipt.v1\noperation=foreign\nrequested_generation=foreign\nactual_generation=other-generation\nphase=existing\n' > "$dir/home/state/sm68.seat-operation.foreign"
  out=$(FM_REMOTE_SEAT_OPERATION=replacement.new FM_SPAWN_SEAT_GENERATION=replacement.new run_control "$dir" sm68 relaunch --model pool-model-a); rc=$?
  expect_code 0 "$rc" "control stopping a live imported predecessor: $out"
  for op in observing.one observing.two; do
    receipt="$dir/home/state/sm68.seat-operation.$op"
    assert_equals dead-after-start "$(sed -n 's/^phase=//p' "$receipt")" "control stranded an observing predecessor receipt"
    assert_equals "$op" "$(sed -n 's/^requested_generation=//p' "$receipt")" "control lost an observing operation's requested generation"
  done
  assert_equals existing "$(sed -n 's/^phase=//p' "$dir/home/state/sm68.seat-operation.foreign")" "control terminalized another generation's receipt"
  assert_absent "$dir/home/state/sm68.seat-operation.g-sm-old" "control invented a generation-named receipt"
  pass "control terminalizes every matching observing receipt and leaves foreign generations alone"
}


if [ "$#" -gt 0 ]; then
  for focused_test in "$@"; do
    case "$focused_test" in
      test_fractional_supervisor_startup_timeout_retains_the_launch|test_unpooled_supervisor_spawn_keeps_prior_success_semantics|test_existing_host_generations_recover_through_observing_operations|test_control_terminalizes_all_observing_predecessor_receipts|test_host_prelaunch_refusal_releases_candidate_for_corrected_launch|test_host_prestop_journal_refusal_persists_prelaunch|test_verified_do_exit_refusals_persist_only_before_delivery|test_unconfirmed_predecessor_prevents_control_launch|test_same_pool_relaunch_keeps_one_seat_through_the_handoff|test_secondmate_relaunch_confirms_its_seat_inside_one_episode|test_observed_predecessors_and_opt_out_successors|test_standalone_relaunch_completes_the_predecessor_handoff) "$focused_test" ;;
      *) fail "unknown focused test: $focused_test" ;;
    esac
  done
  exit 0
fi

test_pooled_relaunch_reserves_its_destination_before_stopping
test_same_pool_relaunch_keeps_one_seat_through_the_handoff
test_relaunch_rollback_releases_only_an_undelivered_candidate
test_secondmate_relaunch_confirms_its_seat_inside_one_episode
test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint
test_relaunch_keeps_a_recorded_pr_valid_for_the_merge_poll
test_relaunch_drops_the_park_record
test_direct_spawn_relaunch_drops_the_park_record
test_relaunch_refuses_before_exit_when_the_composer_holds_pending_text
test_discard_composer_clears_pending_text_before_exit
test_discard_composer_refuses_what_it_cannot_clear
test_discard_composer_waits_for_redraw_and_stops_on_unreadable
test_discard_composer_refuses_text_it_cannot_name
test_relaunch_refuses_before_exit_when_the_composer_state_is_unproven
test_relaunch_from_linked_home_preserves_recorded_worktree
test_relaunch_accepts_a_standalone_clone_worktree
test_relaunch_refusal_of_the_project_primary_checkout_still_leaves_no_replacement
test_relaunch_preserves_durable_task_metadata
test_traced_relaunch_keeps_an_armed_pr_poll_authenticated
test_relaunch_serializes_concurrent_durable_metadata_publication
test_disabled_relaunch_clears_prior_trace_context
test_relaunch_appends_the_progress_note_to_the_instructions
test_relaunch_note_inbox_listing_is_safe_on_empty_inbox
test_relaunch_requires_a_note_for_a_ship_task
test_harness_switch_moves_the_record_and_clears_prior_wiring
test_refused_relaunch_onto_polytoken_keeps_the_project_hook_layer
test_refused_polytoken_profile_leaves_the_running_agent
test_relaunch_from_a_raw_polytoken_launch_keeps_the_project_layers
test_harness_switch_does_not_carry_the_old_profile_axes
test_harness_switch_resolves_a_prefixed_recorded_harness
test_prefixed_recorded_harness_requires_explicit_replacement
test_same_harness_relaunch_keeps_the_profile_axes
test_native_ultra_relaunch_preserves_profile_and_rejects_before_stop
test_signed_out_worker_account_pin_refuses_before_stop
test_worker_account_pin_follows_the_relaunch
test_account_list_relaunch_reuses_the_recorded_account
test_account_list_relaunch_moves_only_on_explicit_account
test_account_list_relaunch_refusals_happen_before_stop
test_codex_account_list_relaunch_keeps_or_moves_the_recorded_account
test_secondmate_account_pin_follows_relaunch_and_refuses_before_stop
test_pi_exclude_tools_follow_the_relaunch
test_claude_exclude_tools_follow_the_relaunch
test_exclude_tools_refusals_happen_before_the_agent_stops
test_explicit_model_wins_over_the_recorded_one
test_relaunch_onto_an_unverified_harness_is_refused
test_prior_harness_turnend_registry_entry_is_cleared
test_wiring_removal_failure_refuses_before_replacement_arm
test_turnend_auth_paths_are_owned_by_the_control_adapter
test_secondmate_relaunch_picks_up_the_configured_harness_pin
test_secondmate_claude_relaunch_keeps_local_settings
test_secondmate_relaunch_lands_on_the_per_mate_pin
test_secondmate_relaunch_uses_the_default_for_an_unpinned_mate
test_secondmate_relaunch_with_a_legacy_pin_file_uses_the_first_line
test_secondmate_relaunch_refuses_an_unreadable_configured_pin_before_stop
test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop
test_explicit_secondmate_harness_ignores_configured_profile_axes
test_ship_relaunch_ignores_the_crew_harness_config
test_spawn_relaunch_without_a_harness_reuses_the_recorded_one
test_spawn_relaunch_of_promoted_scout_uses_the_recorded_branch
test_promoted_scout_relaunch_receives_the_current_delivery_contract
test_prefixed_prior_harness_wiring_is_still_retired
test_muse_session_binding_is_retired_on_a_harness_switch
test_cursor_session_binding_is_retired_on_a_harness_switch
test_missing_worktree_refuses_before_stopping_anything
test_relaunch_refuses_a_recorded_worktree_that_is_the_primary_home
test_relaunch_refuses_a_recorded_worktree_that_is_the_project_primary_checkout
test_relaunch_refuses_the_primary_checkout_under_inherited_git_overrides
test_missing_instructions_refuse_before_stopping_anything
test_checkpoint_refusal_leaves_the_record_byte_identical
test_checkpoint_refuses_uninspectable_head_and_status
test_launch_failure_keeps_the_prior_record_and_reports_it
test_prepublication_failure_keeps_concurrent_durable_metadata
test_post_publication_launch_failure_keeps_the_new_record
test_stop_transport_failure_reconciles_a_dead_agent
test_complete_journal_failure_rolls_back_from_durable_phase
test_prepublication_abort_retires_replacement_wiring_and_busy_state
test_journal_records_the_checkpoint_it_proved
test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter
test_secondmate_relaunch_refuses_an_unmarked_home
test_secondmate_checkpoint_refuses_unreadable_child_state
test_secondmate_checkpoint_ignores_a_vanished_scratch_find_walk
test_concurrent_relaunch_is_refused
test_direct_spawn_relaunch_participates_in_the_lifecycle_lock
test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution
test_spawn_relaunch_refuses_a_live_agent
test_spawn_relaunch_refuses_a_symlinked_task_record_before_inspection
test_spawn_relaunch_keeps_its_early_meta_lock_continuous
test_spawn_relaunch_refuses_a_pending_authoritative_close
test_spawn_relaunch_refuses_contradicting_flags
test_spawn_relaunch_refuses_an_unrecorded_task
test_spawn_relaunch_refuses_a_pane_outside_the_worktree
test_tmux_refuses_a_window_missing_from_its_session
test_tmux_refuses_a_session_that_cannot_be_found
test_tmux_refuses_when_the_server_is_gone
test_reclaim_refuses_an_unreadable_endpoint
test_herdr_relaunch_refuses_codex_hook_dialogs_without_input
test_herdr_relaunch_resumes_only_the_registered_pi_session
test_herdr_reclaim_adopts_a_pane_that_outlived_its_server
test_herdr_exit_reports_already_stopped_when_the_pane_outlived_its_server
test_herdr_rebind_stays_in_the_recorded_session
test_herdr_reclaim_refuses_an_agent_that_came_back
test_rex_claude_relaunch_resumes_the_recorded_conversation
test_rex_claude_relaunch_keeps_the_recorded_pr_identity
test_rex_pi_to_claude_relaunch_does_not_resume_an_old_claude_session
test_rex_claude_relaunch_without_a_live_session_file_drops_the_old_id
test_rex_claude_resume_is_off_unless_the_home_opts_in
test_herdr_reclaim_keeps_the_task_whole
test_herdr_reclaim_of_a_secondmate_names_its_own_owner
test_herdr_rebind_failure_from_a_plain_shell_names_the_real_cause
test_relaunch_reverifies_an_already_in_flight_item_instead_of_rewriting_it
test_relaunch_moves_a_drifted_item_back_in_flight
test_away_branch_relaunch_accepts_existing_dispatchable_items

test_unpooled_supervisor_spawn_keeps_prior_success_semantics
test_unconfirmed_predecessor_prevents_control_launch

test_host_relaunch_records_terminal_predecessor

test_observed_predecessors_and_opt_out_successors

test_standalone_relaunch_completes_the_predecessor_handoff

test_fractional_supervisor_startup_timeout_retains_the_launch

test_existing_host_generations_recover_through_observing_operations
test_host_prelaunch_refusal_releases_candidate_for_corrected_launch
test_control_terminalizes_all_observing_predecessor_receipts

test_host_prestop_journal_refusal_persists_prelaunch

test_verified_do_exit_refusals_persist_only_before_delivery
