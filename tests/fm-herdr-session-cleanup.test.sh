#!/usr/bin/env bash
# Focused safety tests for bin/fm-herdr-session-cleanup.sh.
# Covers one exact cleanup on the journal and unjournaled paths, every
# title/journal/claim/ownership/topology/agent/process refusal, locked revalidation races,
# focus refusal, read errors, and repeat idempotence.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-herdr-session-cleanup)
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT")
trap fm_test_cleanup EXIT

export FM_HOME="$TMP_ROOT/home"
export FM_STATE_OVERRIDE="$FM_HOME/state"
export FM_CONFIG_OVERRIDE="$FM_HOME/config"
mkdir -p "$FM_STATE_OVERRIDE" "$FM_CONFIG_OVERRIDE"
touch "$FM_CONFIG_OVERRIDE/herdr-presentation-spaces"
printf '%s\n' herdr > "$FM_CONFIG_OVERRIDE/backend"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
fm_fake_exit0 "$FAKEBIN" herdr
export PATH="$FAKEBIN:$PATH"
export FM_HERDR_SESSION_CLEANUP_SOURCE_ONLY=1
# shellcheck source=/dev/null
. "$ROOT/bin/fm-herdr-session-cleanup.sh"
unset FM_HERDR_SESSION_CLEANUP_SOURCE_ONLY

# The idle-shell proof now lives in the backend as
# fm_backend_herdr_pane_idle_shell_pid; prove it still reads Linux argv
# arrays (no argv0 field) and rejects malformed executable identities.
FAKE_PS="$TMP_ROOT/fake-ps"
cat > "$FAKE_PS" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "-axo pid=,ppid=") printf '1 0\n67 1\n' ;;
  "-p 67 -o stat=") printf 'Ss\n' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$FAKE_PS"
LINUX_PROCESS_INFO='{"result":{"type":"pane_process_info","process_info":{"pane_id":"w2:p1","shell_pid":67,"foreground_process_group_id":67,"foreground_processes":[{"argv":["/bin/sh"],"name":"sh","pid":67}]}}}'
argv_pid=$(
  # shellcheck disable=SC2329 # invoked indirectly by the idle-shell proof.
  fm_backend_herdr_cli() { printf '%s\n' "$LINUX_PROCESS_INFO"; }
  FM_HERDR_PS_BIN="$FAKE_PS" fm_backend_herdr_pane_idle_shell_pid test w2:p1
) || fail "Linux Herdr process argv array was not accepted"
[ "$argv_pid" = 67 ] || fail "idle-shell proof printed the wrong shell pid: $argv_pid"
if (
  # shellcheck disable=SC2329 # invoked indirectly by the idle-shell proof.
  fm_backend_herdr_cli() { printf '%s\n' '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w2:p1","shell_pid":67,"foreground_process_group_id":67,"foreground_processes":[{"argv":[67],"name":"sh","pid":67}]}}}'; }
  FM_HERDR_PS_BIN="$FAKE_PS" FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    fm_backend_herdr_pane_idle_shell_pid test w2:p1
) >/dev/null 2>&1; then
  fail "non-string Herdr process argv was accepted"
fi
pass "process proof reads Linux Herdr argv arrays and rejects malformed executable identities"

TOKEN=AbCdEfGhIjKlMnOpQrStUv
ID=task
WS=w2
TAB=w2:t1
PANE=w2:p1
TITLE="└ task · p:$TOKEN"
FIXTURE_DIR="$TMP_ROOT/fixture"
LOCK_LOG="$TMP_ROOT/locks.log"
CLOSE_LOG="$TMP_ROOT/closes.log"
mkdir -p "$FIXTURE_DIR"

fm_backend_name() { printf herdr; }
fm_backend_herdr_session() { printf test; }
fm_backend_herdr_presentation_session_lock_path() { printf '%s/presentation.lock' "$TMP_ROOT"; }
fm_lock_try_acquire() {
  printf '%s\n' "$1" >> "$LOCK_LOG"
  mkdir "$1" 2>/dev/null
}
fm_lock_release() { rm -rf -- "$1"; }
fm_backend_herdr_pane_idle_shell_pid() { [ ! -e "$FIXTURE_DIR/process-unsafe" ] && printf '67\n'; }
fm_backend_herdr_projection_focus_snapshot() {
  [ ! -e "$FIXTURE_DIR/focus-unreadable" ] || return 1
  printf 'w1\t%s' "$(cat "$FIXTURE_DIR/active-tab")"
}

fixture_workspace_json() {
  local title=$1 tabs=$2 panes=$3 focused=false active=$TAB
  [ "$(cat "$FIXTURE_DIR/active-tab")" = "$TAB" ] && focused=true
  printf '{"workspace_id":"%s","label":"%s","focused":%s,"active_tab_id":"%s","tab_count":%s,"pane_count":%s}' \
    "$WS" "$title" "$focused" "$active" "$tabs" "$panes"
}

fixture_workspaces() {
  local title tabs panes
  title=$(cat "$FIXTURE_DIR/title")
  tabs=$(cat "$FIXTURE_DIR/tabs")
  panes=$(cat "$FIXTURE_DIR/panes")
  printf '[{"workspace_id":"w1","label":"firstmate","focused":%s,"active_tab_id":"w1:t1","tab_count":1,"pane_count":1},' \
    "$( [ "$(cat "$FIXTURE_DIR/active-tab")" = w1:t1 ] && printf true || printf false )"
  fixture_workspace_json "$title" "$tabs" "$panes"
  if [ -e "$FIXTURE_DIR/duplicate-token" ]; then
    printf ',{"workspace_id":"w3","label":"└ copy · p:%s","focused":false,"active_tab_id":"w3:t1","tab_count":1,"pane_count":1}' "$TOKEN"
  fi
  printf ']'
}

fixture_tabs() {
  local count i
  count=$(cat "$FIXTURE_DIR/tabs")
  printf '['
  i=1
  while [ "$i" -le "$count" ]; do
    [ "$i" -eq 1 ] || printf ','
    printf '{"tab_id":"%s:t%s","workspace_id":"%s","focused":false,"label":"fm-task"}' "$WS" "$i" "$WS"
    i=$((i + 1))
  done
  printf ']'
}

fixture_panes() {
  local count i
  count=$(cat "$FIXTURE_DIR/panes")
  printf '['
  i=1
  while [ "$i" -le "$count" ]; do
    [ "$i" -eq 1 ] || printf ','
    printf '{"pane_id":"%s:p%s","tab_id":"%s:t%s","workspace_id":"%s","agent_status":"unknown"}' \
      "$WS" "$i" "$WS" "$i" "$WS"
    i=$((i + 1))
  done
  printf ']'
}

fm_backend_herdr_cli() {
  local _session=$1 first=${2:-} second=${3:-} title tabs panes
  shift
  [ ! -e "$FIXTURE_DIR/error-${first}-${second}" ] || return 1
  if [ -e "$FIXTURE_DIR/closed" ]; then
    case "$first $second" in
      "pane get") printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2; return 1 ;;
      "workspace list") printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w1","label":"firstmate","focused":true,"active_tab_id":"w1:t1","tab_count":1,"pane_count":1}]}}'; return 0 ;;
    esac
  fi
  if [ -e "$FIXTURE_DIR/race" ] && [ -e "$FIXTURE_DIR/snapshotted" ] && [ "$first $second" = "workspace list" ]; then
    printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w1","label":"firstmate","focused":true,"active_tab_id":"w1:t1","tab_count":1,"pane_count":1},{"workspace_id":"w2","label":"renamed","focused":false,"active_tab_id":"w2:t1","tab_count":1,"pane_count":1}]}}'
    return 0
  fi
  title=$(cat "$FIXTURE_DIR/title")
  tabs=$(cat "$FIXTURE_DIR/tabs")
  panes=$(cat "$FIXTURE_DIR/panes")
  case "$first $second" in
    "workspace list")
      printf '{"result":{"workspaces":'; fixture_workspaces; printf '}}\n'
      ;;
    "workspace get")
      printf '{"result":{"workspace":'; fixture_workspace_json "$title" "$tabs" "$panes"; printf '}}\n'
      ;;
    "tab list")
      printf '{"result":{"tabs":'; fixture_tabs; printf '}}\n'
      ;;
    "pane list")
      printf '{"result":{"panes":'; fixture_panes; printf '}}\n'
      ;;
    "pane get")
      jq -cn --arg pane "$PANE" --arg tab "$TAB" --arg ws "$WS" --rawfile cwd "$FIXTURE_DIR/cwd" \
        '{result: {pane: {pane_id: $pane, tab_id: $tab, workspace_id: $ws,
          cwd: ($cwd | rtrimstr("\n")), foreground_cwd: ($cwd | rtrimstr("\n"))}}}'
      ;;
    "agent get")
      case "$(cat "$FIXTURE_DIR/agent")" in
        absent) printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2; return 1 ;;
        live) printf '%s\n' '{"result":{"agent":{"agent_status":"idle"}}}' ;;
        unknown) printf '%s\n' '{"error":{"code":"internal_error"}}' >&2; return 1 ;;
      esac
      ;;
    "api snapshot")
      : > "$FIXTURE_DIR/snapshotted"
      if [ -e "$FIXTURE_DIR/journal-race" ]; then
        write_v1 fm-task
      fi
      printf '{"result":{"snapshot":{"focused_workspace_id":"w1","focused_tab_id":"%s","focused_pane_id":"w1:p1","workspaces":' "$(cat "$FIXTURE_DIR/active-tab")"
      fixture_workspaces
      printf ',"tabs":'; fixture_tabs
      printf ',"panes":'; fixture_panes
      printf '}}}\n'
      ;;
    "session list")
      printf '%s\n' '{"sessions":[{"name":"test","running":true,"socket_path":"/tmp/fake.sock"}]}'
      ;;
    "pane close")
      : > "$FIXTURE_DIR/closed"
      ;;
    *) return 1 ;;
  esac
}

fm_backend_herdr_projection_close_pane_focus_preserving() {
  [ ! -e "$FIXTURE_DIR/focus-refuse" ] || return 1
  [ "${3:-}" = no-agent ] || return 1
  printf '%s\n' "$*" >> "$CLOSE_LOG"
  : > "$FIXTURE_DIR/closed"
}

write_v1() { # <id> [token]
  local id=$1 token=${2:-$TOKEN}
  {
    printf 'version=1\n'
    printf 'task_id=%s\n' "$id"
    printf 'projection_id=%s\n' "$token"
  } > "$FM_STATE_OVERRIDE/$id.herdr-presentation"
}

write_v2() { # <home> <workspace> <tab> <pane>
  local home=$1 workspace=$2 tab=$3 pane=$4
  {
    printf 'version=2\n'
    printf 'task_id=%s\n' "$ID"
    printf 'projection_id=%s\n' "$TOKEN"
    printf 'home=%s\n' "$home"
    printf 'session=test\nworkspace_id=%s\ntab_id=%s\npane_id=%s\n' "$workspace" "$tab" "$pane"
    printf 'parent_workspace_id=w1\nparent_label=firstmate\nworkspace_label=%s\ntask_label=fm-%s\n' "$TITLE" "$ID"
  } > "$FM_STATE_OVERRIDE/$ID.herdr-presentation"
}

write_cross_home_v2() {
  mkdir -p "$TMP_ROOT/other-home"
  write_v2 "$TMP_ROOT/other-home" "$WS" "$TAB" "$PANE"
}

# An owned pool worktree: a linked worktree of a project clone under this
# home's projects/, outside the home directory itself.
OWNED_PROJECT="$FM_HOME/projects/proj"
OWNED_WORKTREE="$TMP_ROOT/pool/slot1/proj"
FOREIGN_WORKTREE="$TMP_ROOT/other-home-pool/slot1/proj"
git init -q "$OWNED_PROJECT"
git -C "$OWNED_PROJECT" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
mkdir -p "$(dirname "$OWNED_WORKTREE")" "$FOREIGN_WORKTREE"
git -C "$OWNED_PROJECT" worktree add -q --detach "$OWNED_WORKTREE"

reset_fixture() {
  rm -rf "$FIXTURE_DIR" "$TMP_ROOT"/*.lock "${FM_STATE_OVERRIDE:?}/"* "$FM_HOME/data" "$TMP_ROOT/sm-home"
  mkdir -p "$FIXTURE_DIR"
  printf '%s\n' "$OWNED_WORKTREE" > "$FIXTURE_DIR/cwd"
  : > "$LOCK_LOG"; : > "$CLOSE_LOG"
  printf '%s\n' "$TITLE" > "$FIXTURE_DIR/title"
  printf '1\n' > "$FIXTURE_DIR/tabs"
  printf '1\n' > "$FIXTURE_DIR/panes"
  printf 'w1:t1\n' > "$FIXTURE_DIR/active-tab"
  printf 'absent\n' > "$FIXTURE_DIR/agent"
  write_v1 "$ID"
}

assert_preserved() { # <case>
  local name=$1 had_journal=0
  [ -f "$FM_STATE_OVERRIDE/$ID.herdr-presentation" ] && had_journal=1
  fm_herdr_session_cleanup >/dev/null 2>&1
  if [ "$had_journal" -eq 1 ]; then
    [ -f "$FM_STATE_OVERRIDE/$ID.herdr-presentation" ] || fail "$name retired the journal"
  fi
  [ ! -s "$CLOSE_LOG" ] || fail "$name closed the pane"
  pass "$name preserves the candidate"
}

reset_fixture
fm_herdr_session_cleanup >/dev/null 2>&1
[ ! -e "$FM_STATE_OVERRIDE/$ID.herdr-presentation" ] || fail "positive cleanup kept the journal"
[ "$(wc -l < "$CLOSE_LOG" | tr -d ' ')" = 1 ] || fail "positive cleanup did not close exactly once"
[ "$(sed -n '1p' "$LOCK_LOG")" = "$FM_STATE_OVERRIDE/.spawn-$ID.lock" ] || fail "task lock was not acquired first"
[ "$(sed -n '2p' "$LOCK_LOG")" = "$TMP_ROOT/presentation.lock" ] || fail "presentation lock was not acquired second"
pass "exact stale projection closes one exact pane under task then presentation locks"
fm_herdr_session_cleanup >/dev/null 2>&1
[ "$(wc -l < "$CLOSE_LOG" | tr -d ' ')" = 1 ] || fail "repeat cleanup closed again"
pass "successful cleanup is idempotent on repeat"

reset_fixture; printf '%s\n' '└ malformed p:AbCdEfGhIjKlMnOpQrStUv' > "$FIXTURE_DIR/title"; assert_preserved "malformed title"
reset_fixture; printf '%s\n' '└ missing-token' > "$FIXTURE_DIR/title"; assert_preserved "missing token"
reset_fixture; printf 'version=1\ntask_id=%s\nprojection_id=short\n' "$ID" > "$FM_STATE_OVERRIDE/$ID.herdr-presentation"; assert_preserved "malformed journal"
reset_fixture; : > "$FIXTURE_DIR/duplicate-token"; assert_preserved "duplicate token"
reset_fixture; printf '%s\n' "└ task · p:$TOKEN p:$TOKEN" > "$FIXTURE_DIR/title"; assert_preserved "duplicate title token"
reset_fixture; write_v1 fm-task; assert_preserved "multiple journal matches"
reset_fixture; : > "$FIXTURE_DIR/journal-race"; assert_preserved "second matching journal appearing during locked snapshot"
reset_fixture; write_v1 "$ID" ZbCdEfGhIjKlMnOpQrStUv; assert_preserved "exact concise label with a different journal token"
reset_fixture; rm -f "$FM_STATE_OVERRIDE/$ID.herdr-presentation"; write_cross_home_v2; assert_preserved "cross-home journal"

# Both task and fm-task have the same concise label. Only the exact token and
# validated journal can match; unrelated journal files must remain untouched.
reset_fixture
rm -f "$FM_STATE_OVERRIDE/$ID.herdr-presentation"
write_v1 fm-task
write_v1 "$ID" ZbCdEfGhIjKlMnOpQrStUv
write_v1 other-task
fm_herdr_session_cleanup >/dev/null 2>&1
[ ! -e "$FM_STATE_OVERRIDE/fm-task.herdr-presentation" ] || fail "prefixed task journal survived exact match"
[ -f "$FM_STATE_OVERRIDE/$ID.herdr-presentation" ] && [ -f "$FM_STATE_OVERRIDE/other-task.herdr-presentation" ] || fail "unrelated journals were retired"
[ "$(wc -l < "$CLOSE_LOG" | tr -d ' ')" = 1 ] || fail "prefixed task cleanup did not close exactly once"
pass "prefixed task matches despite another concise alias with a different token and another title with the same token"
reset_fixture; write_v2 "$FM_HOME" w9 "$TAB" "$PANE"; assert_preserved "v2 workspace binding mismatch"
reset_fixture; write_v2 "$FM_HOME" "$WS" w9:t1 "$PANE"; assert_preserved "v2 tab binding mismatch"
reset_fixture; write_v2 "$FM_HOME" "$WS" "$TAB" w9:p1; assert_preserved "v2 pane binding mismatch"
reset_fixture; write_v2 "$FM_HOME" "$WS" "$TAB" "$PANE"
fm_herdr_session_cleanup >/dev/null 2>&1
[ ! -e "$FM_STATE_OVERRIDE/$ID.herdr-presentation" ] || fail "matching v2 cleanup kept the journal"
[ "$(wc -l < "$CLOSE_LOG" | tr -d ' ')" = 1 ] || fail "matching v2 cleanup did not close exactly once"
pass "v2 cleanup requires and accepts the exact journal endpoint binding"
reset_fixture; : > "$FM_STATE_OVERRIDE/$ID.meta"; assert_preserved "current task metadata"
reset_fixture; printf 'live\n' > "$FIXTURE_DIR/agent"; assert_preserved "registered agent"
reset_fixture; printf 'unknown\n' > "$FIXTURE_DIR/agent"; assert_preserved "unknown agent"
reset_fixture; printf '2\n' > "$FIXTURE_DIR/tabs"; printf '2\n' > "$FIXTURE_DIR/panes"; assert_preserved "multiple tabs"
reset_fixture; printf '2\n' > "$FIXTURE_DIR/panes"; assert_preserved "multiple panes"
reset_fixture; : > "$FIXTURE_DIR/process-unsafe"; assert_preserved "non-idle shell"
reset_fixture; : > "$FIXTURE_DIR/process-unsafe"; assert_preserved "child process or shell job"
reset_fixture; : > "$FIXTURE_DIR/error-api-snapshot"; assert_preserved "unreadable snapshot"
reset_fixture; : > "$FIXTURE_DIR/error-workspace-get"; assert_preserved "unreadable topology check"
reset_fixture; : > "$FIXTURE_DIR/race"; assert_preserved "revalidation race"
reset_fixture; printf '%s\n' "$TAB" > "$FIXTURE_DIR/active-tab"; assert_preserved "active target"
reset_fixture; : > "$FIXTURE_DIR/focus-refuse"; assert_preserved "focus refusal"

# Unjournaled leftovers: a restored task workspace whose journal and task
# record were already cleaned up. Only the shared presentation lock serializes
# it, and every claim in any local Firstmate home preserves it.
reset_unjournaled() {
  reset_fixture
  rm -f "$FM_STATE_OVERRIDE/$ID.herdr-presentation"
}

register_secondmate_home() {
  mkdir -p "$FM_HOME/data" "$TMP_ROOT/sm-home/state"
  printf -- '- sm1 - test secondmate (home: %s; scope: tests; projects: none; added 2026-11-04)\n' \
    "$TMP_ROOT/sm-home" > "$FM_HOME/data/secondmates.md"
}

reset_unjournaled
fm_herdr_session_cleanup >/dev/null 2>&1
[ "$(wc -l < "$CLOSE_LOG" | tr -d ' ')" = 1 ] || fail "unjournaled leftover did not close exactly once"
[ "$(cat "$LOCK_LOG")" = "$TMP_ROOT/presentation.lock" ] \
  || fail "unjournaled leftover did not serialize on exactly the shared presentation lock"
pass "unjournaled restored leftover closes one exact pane under the shared presentation lock"
fm_herdr_session_cleanup >/dev/null 2>&1
[ "$(wc -l < "$CLOSE_LOG" | tr -d ' ')" = 1 ] || fail "repeat unjournaled cleanup closed again"
pass "unjournaled cleanup is idempotent on repeat"

reset_unjournaled; register_secondmate_home
fm_herdr_session_cleanup >/dev/null 2>&1
[ "$(wc -l < "$CLOSE_LOG" | tr -d ' ')" = 1 ] || fail "an unclaimed leftover beside a registered secondmate home was not closed"
pass "unjournaled cleanup reads registered secondmate homes and closes an unclaimed leftover"

reset_unjournaled; register_secondmate_home
mkdir -p "$TMP_ROOT/sm-home/work"
printf '%s\n' "$TMP_ROOT/sm-home/work" > "$FIXTURE_DIR/cwd"
fm_herdr_session_cleanup >/dev/null 2>&1
[ "$(wc -l < "$CLOSE_LOG" | tr -d ' ')" = 1 ] || fail "an unclaimed leftover inside a registered secondmate home was not closed"
pass "unjournaled cleanup accepts a pane cwd inside a registered secondmate home"

reset_unjournaled; printf '%s\n' "$FOREIGN_WORKTREE" > "$FIXTURE_DIR/cwd"
warning=$(fm_herdr_session_cleanup 2>&1 >/dev/null)
[ ! -s "$CLOSE_LOG" ] || fail "an idle leftover whose cwd is outside every local home was closed"
case "$warning" in
  *"not proven to be inside a local Firstmate home"*) ;;
  *) fail "an unowned leftover was preserved without an ownership warning: $warning" ;;
esac
pass "an idle task-label leftover from an unknown home is preserved with a warning"

# A foreign home that is another worktree of this home's project repository:
# git lists it, but its home markers show it belongs to another home.
FOREIGN_HOME="$TMP_ROOT/foreign-home"
git -C "$OWNED_PROJECT" worktree add -q --detach "$FOREIGN_HOME"
mkdir -p "$FOREIGN_HOME/state" "$FOREIGN_HOME/work"
reset_unjournaled; printf '%s\n' "$FOREIGN_HOME/work" > "$FIXTURE_DIR/cwd"
warning=$(fm_herdr_session_cleanup 2>&1 >/dev/null)
[ ! -s "$CLOSE_LOG" ] || fail "an idle leftover inside a foreign home worktree of the same repo was closed"
case "$warning" in
  *"not proven to be inside a local Firstmate home"*) ;;
  *) fail "a foreign-home leftover was preserved without an ownership warning: $warning" ;;
esac
pass "an idle task-label leftover inside a foreign home worktree of the same repo is preserved with a warning"
reset_unjournaled; printf '%s\n' "$TMP_ROOT/missing-dir" > "$FIXTURE_DIR/cwd"
assert_preserved "unjournaled leftover whose cwd no longer exists"
reset_unjournaled; : > "$FIXTURE_DIR/cwd"
assert_preserved "unjournaled leftover with no reported cwd"
reset_unjournaled; : > "$FIXTURE_DIR/error-pane-get"
assert_preserved "unjournaled leftover with an unreadable pane cwd"

reset_unjournaled
(
  fm_backend_name() { printf tmux; }
  fm_herdr_session_cleanup >/dev/null 2>&1
)
[ ! -s "$CLOSE_LOG" ] || fail "a non-Herdr home closed an unjournaled leftover"
pass "a home whose backend is not herdr never retires unjournaled leftovers"

reset_unjournaled; printf 'herdr_workspace_id=%s\n' "$WS" > "$FM_STATE_OVERRIDE/other.meta"
assert_preserved "unjournaled leftover named by a task record workspace"
reset_unjournaled; printf 'window=test:%s\n' "$PANE" > "$FM_STATE_OVERRIDE/other.meta"
assert_preserved "unjournaled leftover named by a task record window"
reset_unjournaled; printf 'herdr_tab_id=%s\n' "$TAB" > "$FM_STATE_OVERRIDE/other.meta"
assert_preserved "unjournaled leftover named by a task record tab"
reset_unjournaled; : > "$FM_STATE_OVERRIDE/$ID.meta"
assert_preserved "unjournaled leftover whose task still has a record"
reset_unjournaled; : > "$FM_STATE_OVERRIDE/fm-$ID.meta"
assert_preserved "unjournaled leftover whose concise label matches a live task"
reset_unjournaled; printf 'version=1\ntask_id=other\nprojection_id=%s\n' "$TOKEN" > "$FM_STATE_OVERRIDE/other.herdr-presentation"
assert_preserved "unjournaled leftover whose token another journal names"
reset_unjournaled; register_secondmate_home
printf 'herdr_pane_id=%s\n' "$PANE" > "$TMP_ROOT/sm-home/state/child.meta"
assert_preserved "unjournaled leftover named by a secondmate task record"
reset_unjournaled; register_secondmate_home
printf 'version=1\ntask_id=child\nprojection_id=%s\n' "$TOKEN" > "$TMP_ROOT/sm-home/state/child.herdr-presentation"
assert_preserved "unjournaled leftover whose token a secondmate journal names"
reset_unjournaled; mkdir -p "$FM_HOME/data"; printf -- '- broken registry line\n' > "$FM_HOME/data/secondmates.md"
assert_preserved "unjournaled leftover with an unreadable local home registry"
reset_unjournaled; register_secondmate_home; chmod 000 "$TMP_ROOT/sm-home/state"
if [ -r "$TMP_ROOT/sm-home/state" ]; then
  chmod 755 "$TMP_ROOT/sm-home/state"
  pass "unreadable secondmate state cannot be simulated as this user; skipped"
else
  assert_preserved "unjournaled leftover with an unreadable secondmate state"
  chmod 755 "$TMP_ROOT/sm-home/state"
fi

reset_unjournaled
(
  fm_lock_try_acquire() {
    printf '%s\n' "$1" >> "$LOCK_LOG"
    printf 'herdr_workspace_id=%s\n' "$WS" > "$FM_STATE_OVERRIDE/late.meta"
    mkdir "$1" 2>/dev/null
  }
  fm_herdr_session_cleanup >/dev/null 2>&1
)
[ ! -s "$CLOSE_LOG" ] || fail "a claim published while waiting for the presentation lock did not stop the close"
pass "the unjournaled claim check repeats under the presentation lock"

reset_unjournaled; mkdir "$TMP_ROOT/presentation.lock"
assert_preserved "unjournaled leftover behind a busy presentation lock"
reset_unjournaled; printf 'live\n' > "$FIXTURE_DIR/agent"; assert_preserved "unjournaled registered agent"
reset_unjournaled; printf 'unknown\n' > "$FIXTURE_DIR/agent"; assert_preserved "unjournaled unknown agent"
reset_unjournaled; printf '2\n' > "$FIXTURE_DIR/tabs"; printf '2\n' > "$FIXTURE_DIR/panes"; assert_preserved "unjournaled multiple tabs"
reset_unjournaled; printf '2\n' > "$FIXTURE_DIR/panes"; assert_preserved "unjournaled multiple panes"
reset_unjournaled; : > "$FIXTURE_DIR/process-unsafe"; assert_preserved "unjournaled non-idle shell or child process"
reset_unjournaled; : > "$FIXTURE_DIR/duplicate-token"; assert_preserved "unjournaled duplicate token"
reset_unjournaled; printf '%s\n' '└ task · p:short' > "$FIXTURE_DIR/title"; assert_preserved "unjournaled malformed token"
reset_unjournaled; printf '%s\n' 'captain-notes' > "$FIXTURE_DIR/title"; assert_preserved "captain workspace outside the task grammar"
reset_unjournaled; printf '%s\n' '2ndmate-sm1' > "$FIXTURE_DIR/title"; assert_preserved "secondmate home workspace outside the task grammar"
reset_unjournaled; : > "$FIXTURE_DIR/error-api-snapshot"; assert_preserved "unjournaled unreadable snapshot"
reset_unjournaled; : > "$FIXTURE_DIR/error-workspace-get"; assert_preserved "unjournaled unreadable topology check"
reset_unjournaled; : > "$FIXTURE_DIR/race"; assert_preserved "unjournaled revalidation race"
reset_unjournaled; printf '%s\n' "$TAB" > "$FIXTURE_DIR/active-tab"; assert_preserved "unjournaled active target"
reset_unjournaled; : > "$FIXTURE_DIR/focus-refuse"; assert_preserved "unjournaled focus refusal"

INTEGRATION_ROOT="$TMP_ROOT/bootstrap-integration"
mkdir -p "$INTEGRATION_ROOT/home/state" "$INTEGRATION_ROOT/home/data" "$INTEGRATION_ROOT/home/config"
cp -R "$ROOT/bin" "$INTEGRATION_ROOT/bin"
TRACE="$INTEGRATION_ROOT/cleanup.trace"
cat > "$INTEGRATION_ROOT/bin/fm-herdr-session-cleanup.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_HOME:?}" >> "${FM_HERDR_CLEANUP_TRACE:?}"
SH
chmod +x "$INTEGRATION_ROOT/bin/fm-herdr-session-cleanup.sh"
printf '%s\n' manual > "$INTEGRATION_ROOT/home/config/backlog-backend"
FM_HOME="$INTEGRATION_ROOT/home" FM_HERDR_CLEANUP_TRACE="$TRACE" FM_BOOTSTRAP_DETECT_ONLY=1 \
  "$INTEGRATION_ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1
[ ! -e "$TRACE" ] || fail "detect-only bootstrap ran stale projection cleanup"
FM_HOME="$INTEGRATION_ROOT/home" FM_HERDR_CLEANUP_TRACE="$TRACE" \
  "$INTEGRATION_ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1
[ ! -e "$TRACE" ] || fail "standalone bootstrap ran lock-owned stale projection cleanup"
pass "standalone bootstrap cannot run lock-owned stale projection cleanup"

cat > "$INTEGRATION_ROOT/bin/fm-lock.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 'lock acquired'
SH
chmod +x "$INTEGRATION_ROOT/bin/fm-lock.sh"
FM_HOME="$INTEGRATION_ROOT/home" FM_ROOT_OVERRIDE="$INTEGRATION_ROOT" \
  FM_HERDR_CLEANUP_TRACE="$TRACE" \
  "$INTEGRATION_ROOT/bin/fm-session-start.sh" >/dev/null 2>&1 \
  || fail "lock-owning session start failed"
[ "$(cat "$TRACE")" = "$INTEGRATION_ROOT/home" ] \
  || fail "lock-owning session start did not run cleanup for its exact home"

: > "$TRACE"
cat > "$INTEGRATION_ROOT/bin/fm-lock.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 'error: another live firstmate session holds the lock' >&2
exit 1
SH
chmod +x "$INTEGRATION_ROOT/bin/fm-lock.sh"
FM_HOME="$INTEGRATION_ROOT/home" FM_ROOT_OVERRIDE="$INTEGRATION_ROOT" \
  FM_HERDR_CLEANUP_TRACE="$TRACE" \
  "$INTEGRATION_ROOT/bin/fm-session-start.sh" >/dev/null 2>&1 \
  || fail "read-only session start failed"
[ ! -s "$TRACE" ] || fail "read-only session start ran stale projection cleanup"
pass "session start runs cleanup only after acquiring its home lock"

printf 'all fm-herdr-session-cleanup tests passed\n'
