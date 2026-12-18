#!/usr/bin/env bash
# tests/fm-secondmate-liveness.test.sh - the session-start secondmate liveness
# guarantee owned by bin/fm-backend.sh's detailed fm_backend_agent_state and
# bin/fm-bootstrap.sh's secondmate_liveness_sweep that acts on it.
#
# The gap under test (AGENTS.md "Session start"; evidence 2026-07-07): a
# secondmate agent that has exited leaves its backend endpoint alive as a bare
# shell. fm_backend_target_exists only checks pane PRESENCE, so it reports
# that shell "alive"; recovery only respawns endpoints reported dead, and the
# watcher deliberately exempts secondmates from stale-pane detection (an idle
# secondmate pane is healthy by design). A dead-shell secondmate was therefore
# invisible to every existing check and sat dead indefinitely.
#
# The guarantees under test:
#   - fm_backend_agent_state is the detailed owner that distinguishes alive,
#     dead, missing, ambiguous, unreadable, and unverified.
#   - The tmux classifier returns missing only after a readable session
#     inventory omits the exact window, regardless of display-message fallback.
#   - The Herdr classifier preserves the proven husk mapping while separating a
#     missing pane from an existing agent-less pane.
#   - fm_backend_agent_alive preserves the older three-state compatibility view.
#   - bin/fm-bootstrap.sh's secondmate_liveness_sweep recovers only dead or
#     missing endpoints, keeps successful recovery and already-live results
#     silent by default, and reports ambiguous and unreadable targets distinctly.
#   - The sweep converges: once a secondmate reads alive, a later run never
#     re-touches it (idempotent by construction, not by remembering what it
#     already did).
#   - The sweep is skipped entirely under FM_BOOTSTRAP_DETECT_ONLY=1 (the
#     read-only session path), matching the other mutating sweeps.
#   - The sweep is naturally scoped to the primary: with no kind=secondmate
#     meta present (a secondmate's own state/ never holds one, since
#     secondmates never spawn secondmates), it is a silent no-op.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
fm_git_identity fmtest fmtest@example.com

TMP_ROOT=$(fm_test_tmproot fm-secondmate-liveness)

# --- unit level: fm_backend_tmux_agent_state --------------------------------

# make_probe_tmux <dir> <pane_current_command>: a fake tmux whose
# #{pane_current_command} display-message query answers with the fixed value;
# every other subcommand is a silent no-op success.
make_probe_tmux() {
  local dir=$1 comm=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
case "\${1:-}" in
  display-message)
    for a in "\$@"; do case "\$a" in *pane_current_command*) printf '%s\n' '$comm'; exit 0 ;; esac; done
    exit 0 ;;
  list-windows) printf '%s\n' win; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# make_failed_probe_tmux <dir> <inventory>: missing and present fail the pane
# read, while unreadable returns a misleading fallback node process but fails
# the inventory that must be authoritative.
make_failed_probe_tmux() {
  local dir=$1 inventory=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
case "\${1:-}" in
  display-message)
    [ '$inventory' = unreadable ] && { printf '%s\n' node; exit 0; }
    exit 1
    ;;
  list-windows)
    case '$inventory' in
      missing) printf '%s\n' main ; exit 0 ;;
      missing-session) printf '%s\n' "can't find session: sess" >&2; exit 1 ;;
      missing-server) printf '%s\n' "no server running on /tmp/tmux-test/default" >&2; exit 1 ;;
      missing-socket) printf '%s\n' "error connecting to /tmp/tmux-test/default (No such file or directory)" >&2; exit 1 ;;
      present) printf '%s\n' fm-sm1 ; exit 0 ;;
      *) printf '%s\n' "permission denied" >&2; exit 1 ;;
    esac
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

test_tmux_agent_state_classifies() {
  local fb out

  for harness in claude codex opencode grok kimi pi pi-signed pi-launcher Pi; do
    fb=$(make_probe_tmux "$TMP_ROOT/tmux-$harness" "$harness")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
    [ "$out" = alive ] || fail "a live $harness foreground process should classify as alive, got '$out'"
  done

  for shell in zsh bash -zsh; do
    fb=$(make_probe_tmux "$TMP_ROOT/tmux-${shell#-}" "$shell")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
    [ "$out" = dead ] || fail "a bare $shell foreground process should classify as dead, got '$out'"
  done

  fb=$(make_probe_tmux "$TMP_ROOT/tmux-node" node)
  out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
  [ "$out" = ambiguous ] || fail "an existing node process should classify as ambiguous, got '$out'"
  [ "$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_alive tmux sess:win' "$ROOT")" = unknown ] \
    || fail "the compatibility view must keep an existing node process unknown"

  fb=$(make_failed_probe_tmux "$TMP_ROOT/tmux-missing" missing)
  out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:fm-sm1' "$ROOT")
  [ "$out" = missing ] || fail "a readable inventory omitting the target should classify as missing, got '$out'"
  [ "$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_alive tmux sess:fm-sm1' "$ROOT")" = dead ] \
    || fail "the compatibility view should treat an authoritatively missing target as dead"

  for inventory in present unreadable; do
    fb=$(make_failed_probe_tmux "$TMP_ROOT/tmux-$inventory" "$inventory")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:fm-sm1' "$ROOT")
    [ "$out" = unreadable ] || fail "a $inventory inventory case should stay unreadable, got '$out'"
  done

  for inventory in missing-session missing-server missing-socket; do
    fb=$(make_failed_probe_tmux "$TMP_ROOT/tmux-$inventory" "$inventory")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:fm-sm1' "$ROOT")
    [ "$out" = missing ] || fail "a confirmed $inventory inventory failure should classify as missing, got '$out'"
  done

  pass "fm_backend_tmux_agent_state: separates live, dead, missing, ambiguous, and unreadable"
}

test_tmux_agent_state_rejects_malformed_targets_before_probe() {
  local fakebin marker target out
  fakebin=$(fm_fakebin "$TMP_ROOT/tmux-malformed")
  marker="$TMP_ROOT/tmux-malformed-called"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf 'called\n' > "$FM_TEST_TMUX_MARKER"
printf 'bash\n'
SH
  chmod +x "$fakebin/tmux"

  for target in sess sess: :win sess:win:extra; do
    out=$(PATH="$fakebin:$BASE_PATH" FM_TEST_TMUX_MARKER="$marker" \
      bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux "$1"' "$ROOT" "$target")
    [ "$out" = unreadable ] || fail "malformed tmux target '$target' should classify as unreadable, got '$out'"
    [ ! -e "$marker" ] || fail "malformed tmux target '$target' invoked tmux"
  done

  pass "fm_backend_tmux_agent_state: rejects malformed targets before probing tmux"
}

# --- unit level: fm_backend_herdr_agent_state -------------------------------

test_herdr_agent_state_preserves_husk_classifier() {
  local pane_state expected out

  # Pin the session server as running so an installed herdr on the host
  # cannot turn the unknown row into a stopped-server `missing`.
  for row in 'dead missing' 'no-agent dead' 'live alive' 'unknown unreadable'; do
    pane_state=${row%% *}
    expected=${row#* }
    out=$(FM_TEST_PANE_STATE="$pane_state" bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_pane_agent_state() { printf "%s" "$FM_TEST_PANE_STATE"; }; fm_backend_herdr_server_running_state() { printf running; }; fm_backend_herdr_agent_state "sess:p1"' "$ROOT")
    [ "$out" = "$expected" ] || fail "Herdr pane state $pane_state should map to $expected, got '$out'"
  done

  out=$(bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_agent_state "no-colon-target"' "$ROOT")
  [ "$out" = unreadable ] || fail "an unparseable Herdr target should classify as unreadable, got '$out'"

  out=$(bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_pane_agent_state() { printf "no-agent"; }; fm_backend_herdr_agent_alive "sess:p1"' "$ROOT")
  [ "$out" = dead ] || fail "the Herdr compatibility view should keep a no-agent husk dead, got '$out'"

  pass "fm_backend_herdr_agent_state: preserves missing/no-agent/live/unknown husk behavior"
}

# --- unit level: the generic dispatchers ------------------------------------

test_agent_state_dispatcher_and_compatibility() {
  local fb out

  fb=$(make_probe_tmux "$TMP_ROOT/dispatch-tmux" claude)
  out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
  [ "$out" = alive ] || fail "detailed dispatcher should route tmux, got '$out'"

  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source herdr; fm_backend_herdr_pane_agent_state() { printf "live"; }; fm_backend_agent_state herdr sess:p1' "$ROOT")
  [ "$out" = alive ] || fail "detailed dispatcher should route Herdr, got '$out'"

  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state zellij sess:7' "$ROOT")
  [ "$out" = unverified ] || fail "Zellij should remain unverified, got '$out'"
  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_alive zellij sess:7' "$ROOT")
  [ "$out" = unknown ] || fail "the compatibility dispatcher should map unverified to unknown, got '$out'"

  pass "fm_backend_agent_state: routes tmux/Herdr and keeps Zellij unverified"
}

# --- sweep level: bin/fm-bootstrap.sh's secondmate_liveness_sweep -----------

# make_toolchain <dir>: the fixed set of stubs bin/fm-bootstrap.sh's read-only
# diagnostics need to stay quiet (mirrors tests/fm-secondmate-sync.test.sh's
# make_fake_toolchain), MINUS tmux - callers add their own controllable tmux.
make_toolchain() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" node chrome-devtools-axi pi-signed
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.80
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' "${FM_FAKE_TREEHOUSE_VERSION:-treehouse version v3.1.8 (fake)}"
  exit 0
fi
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease] [--root <dir>]'
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake)'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "--version ") printf '%s\n' '0.2.6' ;;
  "update --help") printf '%s\n' 'usage: tasks-axi update <id> [flags]' '  --archive-body' ;;
  "mv --help") printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>' ;;
esac
exit 0
SH
  chmod +x "$fakebin/tasks-axi"
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.51'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/quota-axi"
  printf '%s\n' "$fakebin"
}

# make_liveness_tmux <dir>: a controllable tmux stub. FM_TEST_PANE_CMD may be
# a foreground command, `missing` (readable inventory omits the window), or
# `unreadable` (both pane and inventory reads fail).
make_liveness_tmux() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
mode=${FM_TEST_PANE_CMD:-zsh}
windows="${FM_TMUX_CALL_LOG:?}.windows"
case "${1:-}" in
  send-keys)
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      for arg in "$@"; do
        case "$arg" in
          ". '"*"'") staged=${arg#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || cat "$staged" >> "$FM_FAKE_LAUNCH_LOG" ;;
          *'encode launch-brief'*|*'Firstmate operational input waiting: read'*) printf '%s\n' "$arg" >> "$FM_FAKE_LAUNCH_LOG" ;;
        esac
      done
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *pane_current_command*)
          case "$mode" in
            missing) printf '%s\n' node; exit 0 ;;
            unreadable) exit 1 ;;
            *) printf '%s\n' "$mode"; exit 0 ;;
          esac
          ;;
      esac
    done
    exit 0
    ;;
  list-windows)
    case "$mode" in
      missing)
        printf '%s\n' main
        [ ! -s "$windows" ] || cat "$windows"
        exit 0 ;;
      unreadable) exit 1 ;;
      *)
        [ -e "${FM_TMUX_CALL_LOG:?}.killed" ] || printf '%s\n' fm-sm1
        [ ! -s "$windows" ] || cat "$windows"
        exit 0 ;;
    esac
    ;;
  new-window|kill-window)
    printf '%s\n' "$*" >> "${FM_TMUX_CALL_LOG:?}"
    [ "${FM_TEST_FAIL_KILL:-0}" = 1 ] && [ "${1:-}" = kill-window ] && exit 1
    if [ "${1:-}" = new-window ] && [ -n "${FM_TEST_NEW_WINDOW_PAUSE:-}" ]; then
      sleep "$FM_TEST_NEW_WINDOW_PAUSE"
    fi
    if [ "${1:-}" = new-window ]; then
      name=
      previous=
      for arg in "$@"; do
        [ "$previous" = -n ] && name=$arg
        previous=$arg
      done
      grep -Fqx -- "$name" "$windows" 2>/dev/null || printf '%s\n' "$name" >> "$windows"
    fi
    [ "${1:-}" = kill-window ] && : > "${FM_TMUX_CALL_LOG}.killed"
    [ "${FM_TEST_FAIL_NEW_WINDOW:-0}" = 1 ] && [ "${1:-}" = new-window ] && exit 1
    [ "${1:-}" = new-window ] && rm -f "${FM_TMUX_CALL_LOG}.killed"
    exit 0
    ;;
  has-session) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# new_world <name>: a scratch firstmate HOME (state/, watcher beacon, pinned
# harness) with no kind=secondmate meta yet. FM_ROOT is left to resolve
# naturally to the real checkout under test ($ROOT), exactly as production
# always has it - this sweep's own fm-spawn.sh invocation resolves the
# secondmate harness through $FM_ROOT/bin/fm-harness.sh, which only exists in
# the real tree. The harness is pinned because ambient own-harness detection is
# environment-dependent: interactive harness sessions expose markers or parent
# process names, while a plain pipeline shell can fall through to "unknown",
# which has no fm-spawn.sh launch template.
new_world() {
  local name=$1 w
  w="$TMP_ROOT/$name"
  mkdir -p "$w/home/state" "$w/home/config"
  touch "$w/home/state/.last-watcher-beat"
  printf 'codex\n' > "$w/home/config/crew-harness"
  printf '%s\n' "$w"
}

# add_sm_home <w> <id> <window>: a plain (non-git) secondmate home - the
# probe/respawn machinery under test never requires the home to be a real
# worktree; a non-git home just makes the unrelated fast-forward sweep log a
# harmless "not a git repo" skip.
add_sm_home() {
  local w=$1 id=$2 window=$3 harness=${4:-claude}
  local home="$w/$id"
  mkdir -p "$home/bin" "$home/data" "$home/state" "$home/config" "$home/projects"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf 'charter\n' > "$home/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$home/.gitignore"
  git -C "$home" init -q -b main
  {
    printf 'window=%s\n' "$window"
    printf 'kind=secondmate\n'
    printf 'harness=%s\n' "$harness"
    printf 'home=%s\n' "$home"
  } > "$w/home/state/$id.meta"
}

run_bootstrap() {  # <fakebin> <home> <pane-cmd> <call-log> [extra env...] -> stdout
  local fb=$1 home=$2 cmd=$3 log=$4; shift 4
  PATH="$fb:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$home" \
    FM_TEST_PANE_CMD="$cmd" FM_TMUX_CALL_LOG="$log" \
    env "$@" "$ROOT/bin/fm-bootstrap.sh" 2>&1
}

test_sweep_respawns_confirmed_dead_secondmate() {
  local w fb tmuxfb log out
  w=$(new_world sweep-dead)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: respawned" \
    "a successfully respawned secondmate should be handled silently"
  assert_contains "$(cat "$log")" "kill-window -t =firstmate:=fm-sm1" \
    "the stale endpoint must be killed before respawn (tmux refuses a same-named window over a live one)"
  assert_contains "$(cat "$log")" "new-window" \
    "a confirmed-dead secondmate should actually be relaunched"
  assert_grep 'relaunched' "$w/home/state/.secondmate-relaunch-sm1" \
    "the shared library did not leave the durable per-mate relaunch record"
  pass "sweep: a confirmed-dead secondmate endpoint is killed and respawned"
}

test_sweep_respawns_on_the_recorded_backend() {
  local w fb tmuxfb log out
  w=$(new_world sweep-pinned-backend)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  # The home now selects hc for new spawns; the dead mate is recorded on tmux.
  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log" FM_BACKEND=hc)

  assert_not_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1:" \
    "the respawn should succeed on the recorded backend: $out"
  assert_contains "$(cat "$log")" "new-window" \
    "the respawn must land on the backend the mate is recorded on, not the configured default"
  assert_no_grep 'backend=hc' "$w/home/state/sm1.meta" \
    "the respawned record must stay on its recorded backend"
  pass "sweep: a dead secondmate respawns on its recorded backend, not a changed default"
}

test_sweep_recovers_the_durable_secondmate_account() {
  local w fb tmuxfb log out
  w=$(new_world sweep-account)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  mkdir -p "$w/home/config/secondmate-accounts/sm1" "$w/mate-account" "$w/primary-account" "$w/user-home"
  printf 'claude\n' > "$w/home/config/secondmate-harness"
  printf '%s\n' "$w/primary-account" > "$w/home/config/claude-account"
  printf '%s\n' "$w/mate-account" > "$w/home/config/secondmate-accounts/sm1/claude-account"
  : > "$w/mate-account/.credentials.json"
  cat > "$fb/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && [ "${2:-}" = status ] || exit 0
[ -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" ]
SH
  chmod +x "$fb/claude"
  log="$w/calls.log"; : > "$log"
  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log" \
    HOME="$w/user-home" CLAUDE_CONFIG_DIR="$w/ambient-account" FM_FAKE_LAUNCH_LOG="$w/launch.log")
  assert_not_contains "$out" 'SECONDMATE_LIVENESS: secondmate sm1:' "account recovery should succeed: $out"
  assert_grep 'relaunched' "$w/home/state/.secondmate-relaunch-sm1" "recovery must finish"
  assert_grep "account=$w/mate-account" "$w/home/state/sm1.meta" "recovery must record the configured mate account"
  assert_grep "CLAUDE_CONFIG_DIR='$w/mate-account'" "$w/launch.log" "recovery must launch on the durable mate pin, not the ambient account"
  pass "sweep: secondmate recovery resolves its durable account despite a different ambient login"
}

test_sweep_serializes_distinct_secondmate_relaunches() {
  local w fb tmuxfb log out id
  w=$(new_world sweep-concurrent-relaunch)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  add_sm_home "$w" sm2 firstmate:fm-sm2
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  # Keep the first fresh spawn inside new-window with its task-set lock held.
  # A parallel sweep races the second spawn into that lock and loses it.
  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" FM_TEST_NEW_WINDOW_PAUSE=2)

  assert_not_contains "$out" 'SECONDMATE_LIVENESS: secondmate sm' \
    "both distinct mates should relaunch without task-set contention"
  for id in sm1 sm2; do
    assert_grep 'relaunched' "$w/home/state/.secondmate-relaunch-$id" \
      "$id did not complete its relaunch"
  done
  [ "$(grep -c '^new-window ' "$log")" -eq 2 ] \
    || fail "both mates should reach a fresh spawn: $(cat "$log")"
  pass "sweep: distinct secondmate relaunches serialize across the task-set lock"
}

# The T3-only close refusal (fm_secondmate_liveness_relaunch) must leave every
# other backend on its existing best-effort kill: a tmux close that fails is
# still followed by the guarded spawn, exactly as before.
test_sweep_keeps_tmux_best_effort_kill_when_close_fails() {
  local w fb tmuxfb log out
  w=$(new_world sweep-dead-close-fails)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log" FM_TEST_FAIL_KILL=1)

  assert_contains "$(cat "$log")" "kill-window -t =firstmate:=fm-sm1" "the close is attempted"
  assert_not_contains "$out" "could not prove the old" "a non-T3 close failure must not take the T3-only refusal path"
  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: respawn failed after confirmed agent absence on existing endpoint" \
    "the guarded spawn still runs after a failed tmux close, as before"
  pass "sweep: a tmux secondmate whose close fails keeps the existing best-effort kill and guarded spawn"
}

test_sweep_skips_mate_whose_liveness_lock_is_held() {
  local w fb tmuxfb log out holder i=0
  w=$(new_world sweep-lock-held)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  # A concurrent liveness episode (the watcher's tick) owns the per-mate lock;
  # the sweep must skip rather than probe or relaunch a moving target.
  ( STATE="$w/home/state" bash -c \
      '. "$1" && fm_lock_acquire_wait "$2" && sleep 30' \
      _ "$ROOT/bin/fm-wake-lib.sh" "$w/home/state/.secondmate-liveness-sm1.lock" ) &
  holder=$!
  while [ ! -d "$w/home/state/.secondmate-liveness-sm1.lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -d "$w/home/state/.secondmate-liveness-sm1.lock" ] || fail "the fixture never acquired the liveness lock"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: another liveness check is already in progress" \
    "a mate under an active liveness lock should be skipped, not probed"
  [ ! -s "$log" ] || fail "a locked mate must never be killed or respawned: $(cat "$log")"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "sweep: a mate mid-episode under the shared liveness lock is skipped entirely"
}

test_relaunch_waits_for_other_mates_relaunch_lock() {
  local w fb tmuxfb log out holder i=0 lock
  w=$(new_world sweep-relaunch-lock-held)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"
  lock="$w/home/state/.secondmate-relaunch.lock"

  ( STATE="$w/home/state" bash -c \
      '. "$1" && fm_lock_try_acquire "$2" && trap '\''fm_lock_release "$2"'\'' EXIT && sleep 5' \
      _ "$ROOT/bin/fm-wake-lib.sh" "$lock" ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$lock" ] || fail "the fixture never acquired the per-home relaunch lock"

  out=$(PATH="$tmuxfb:$fb:$BASE_PATH" FM_HOME="$w/home" FM_BACKEND=tmux \
    FM_ROOT="$ROOT" FM_TEST_PANE_CMD=zsh FM_TMUX_CALL_LOG="$log" \
    STATE="$w/home/state" bash -c '
      . "$1/bin/fm-secondmate-liveness-lib.sh"
      fm_secondmate_liveness_probe "$2" sm1 poll
      rc=0
      fm_secondmate_liveness_relaunch "$2" sm1 1 || rc=$?
      printf "rc=%s status=%s reason=%s\n" "$rc" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_REASON"
    ' _ "$ROOT" "$w/home/state/sm1.meta")
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  assert_contains "$out" "rc=1 status=skipped" \
    "a relaunch blocked on another mate must return a skipped failure"
  assert_contains "$out" "another secondmate relaunch still owns the per-home relaunch lock after 1s" \
    "a liveness relaunch must bound its lock wait by the spawn timeout"
  [ ! -e "$w/home/state/.secondmate-relaunch-sm1" ] \
    || fail "a relaunch blocked on another mate was counted as an attempt"
  [ ! -s "$log" ] || fail "a blocked relaunch touched the endpoint: $(cat "$log")"
  pass "relaunch: the spawn timeout bounds the lock wait before touching the endpoint"
}

test_sweep_refuses_relaunch_on_ledger_errors() {
  local w fb tmuxfb log out mode ledger word
  if [ "$(id -u)" -eq 0 ]; then
    pass "sweep: ledger permission errors skipped (root ignores file modes)"
    return 0
  fi
  for mode in 200 444; do
    case "$mode" in 200) word=unreadable ;; *) word=unwritable ;; esac
    w=$(new_world "sweep-ledger-$mode")
    add_sm_home "$w" sm1 firstmate:fm-sm1
    fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
    log="$w/calls.log"; : > "$log"
    ledger="$w/home/state/.secondmate-relaunch-sm1"
    : > "$ledger"
    chmod "$mode" "$ledger"

    out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")
    chmod 644 "$ledger"

    assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: relaunch ledger $ledger is $word" \
      "a mode-$mode relaunch ledger should skip the relaunch with its reason"
    [ ! -s "$log" ] || fail "a mode-$mode relaunch ledger still killed or spawned: $(cat "$log")"
    [ ! -s "$ledger" ] || fail "a mode-$mode ledger gained rows: $(cat "$ledger")"
  done
  pass "sweep: an unreadable or unwritable relaunch ledger refuses to kill or spawn"
}

test_sweep_leaves_alive_secondmate_untouched() {
  local w fb tmuxfb log out
  w=$(new_world sweep-alive)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" claude "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: already-live" \
    "an already-live secondmate should be handled silently"
  [ ! -s "$log" ] || fail "an already-live secondmate must never be killed or respawned: $(cat "$log")"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" claude "$log" FM_BOOTSTRAP_VERBOSE_FACTS=1)
  assert_contains "$out" "BOOTSTRAP_INFO: secondmate sm1 already live (backend=tmux)" \
    "verbose diagnostics should identify the already-live outcome"
  [ ! -s "$log" ] || fail "verbose reporting must not touch an already-live secondmate: $(cat "$log")"
  pass "sweep: an already-live secondmate is untouched and distinguishable in verbose diagnostics"
}

test_sweep_respawns_authoritatively_missing_pi_secondmate() {
  local w fb tmuxfb log out
  w=$(new_world sweep-missing-pi)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS:" "a successful missing-window recovery should stay silent by default"
  assert_contains "$(cat "$log")" "new-window" "an authoritatively missing Pi secondmate should be relaunched"
  assert_not_contains "$(cat "$log")" "kill-window" "an absent window should not need a destructive pre-kill"
  pass "sweep: an authoritatively missing Pi secondmate window is relaunched"
}

test_sweep_respawns_authoritatively_missing_pi_signed_secondmate() {
  local w fb tmuxfb log out
  w=$(new_world sweep-missing-pi-signed)
  printf '%s\n' pi-signed > "$w/home/config/secondmate-harness"
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi-signed
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log")

  assert_not_contains "$out" "unverified for recovery" \
    "a recorded pi-signed secondmate should be verified for recovery"
  assert_contains "$(cat "$log")" "new-window" \
    "an authoritatively missing pi-signed secondmate should be relaunched"
  assert_not_contains "$(cat "$log")" "kill-window" \
    "an absent pi-signed window should not need a destructive pre-kill"
  pass "sweep: an authoritatively missing pi-signed secondmate window is relaunched"
}

test_sweep_never_acts_on_ambiguous_existing_process() {
  local w fb tmuxfb log out
  w=$(new_world sweep-ambiguous)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" node "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: existing endpoint has ambiguous agent process" \
    "an existing Pi-shaped node process should be reported as ambiguous"
  [ ! -s "$log" ] || fail "an ambiguous existing process must never trigger kill or relaunch: $(cat "$log")"
  pass "sweep: an existing ambiguous Pi process prevents duplicate recovery"
}

test_sweep_never_acts_on_transient_unreadability() {
  local w fb tmuxfb log out
  w=$(new_world sweep-unreadable)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" unreadable "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: endpoint probe unreadable" \
    "a transiently unreadable target should be distinguished from an absent one"
  [ ! -s "$log" ] || fail "an unreadable target must never trigger kill or relaunch: $(cat "$log")"
  pass "sweep: transient target unreadability never licenses recovery"
}

test_sweep_reports_missing_endpoint_relaunch_failure() {
  local w fb tmuxfb log out
  w=$(new_world sweep-missing-failure)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" FM_TEST_FAIL_NEW_WINDOW=1)

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: respawn failed after recorded endpoint confidently missing" \
    "a failed missing-endpoint relaunch should retain its authorizing cause"
  pass "sweep: failed relaunch diagnostics distinguish a confidently missing endpoint"
}

test_sweep_never_acts_on_unverified_harness_dead_reading() {
  local w fb tmuxfb log out
  w=$(new_world sweep-unverified-harness)
  add_sm_home "$w" sm1 firstmate:fm-sm1 custom-agent
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: recorded harness 'custom-agent' is unverified for recovery" \
    "an unverified harness should not let a dead endpoint become actionable"
  [ ! -s "$log" ] || fail "an unverified harness must never trigger kill or relaunch: $(cat "$log")"
  pass "sweep: an unverified harness blocks recovery with a concrete diagnostic"
}

test_sweep_converges_no_retouch_once_alive() {
  local w fb tmuxfb log out1 out2
  w=$(new_world sweep-idempotent)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  # Round 1: dead -> respawned silently (kill + new-window logged).
  out1=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")
  assert_not_contains "$out1" "SECONDMATE_LIVENESS: secondmate sm1: respawned" "round 1 should handle the successful respawn silently"
  [ -s "$log" ] || fail "round 1 should have logged the kill+respawn window operations"

  # Round 2: the (now-respawned) secondmate is genuinely alive - a second
  # sweep must converge to a pure no-op, not respawn again.
  : > "$log"
  out2=$(run_bootstrap "$tmuxfb:$fb" "$w/home" claude "$log")
  assert_not_contains "$out2" "SECONDMATE_LIVENESS: secondmate sm1: already-live" "round 2 should handle the already-live secondmate silently"
  [ ! -s "$log" ] || fail "round 2 must not re-kill or re-respawn an already-live secondmate: $(cat "$log")"
  pass "sweep: idempotent by construction - a live secondmate is never re-touched on a later run"
}

test_sweep_skipped_under_detect_only() {
  local w fb tmuxfb log out
  w=$(new_world sweep-detect-only)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  mkdir -p "$w/home/config"
  printf 'codex\n' > "$w/home/config/crew-harness"
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log" FM_BOOTSTRAP_DETECT_ONLY=1)

  assert_not_contains "$out" "CREW_HARNESS_OVERRIDE:" \
    "detect-only should keep routine harness facts silent"
  assert_not_contains "$out" "SECONDMATE_LIVENESS:" \
    "the read-only detect-only path must never run the mutating liveness sweep"
  [ ! -s "$log" ] || fail "detect-only must never touch any endpoint: $(cat "$log")"
  pass "sweep: skipped entirely under FM_BOOTSTRAP_DETECT_ONLY=1, exactly like the other mutating sweeps"
}

test_sweep_noop_with_no_secondmate_meta() {
  local w fb tmuxfb log out
  w=$(new_world sweep-no-secondmates)
  # No add_sm_home call: this state/ dir looks exactly like what a
  # secondmate's OWN home always has (secondmates never spawn secondmates),
  # proving the sweep's primary-only scoping falls out naturally.
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS:" \
    "with no kind=secondmate meta present, the sweep must print nothing"
  [ ! -s "$log" ] || fail "with no secondmate meta, no endpoint should ever be touched: $(cat "$log")"
  pass "sweep: a silent no-op with no kind=secondmate meta present (a secondmate home's own natural scoping)"
}

# --- library level: the watcher's poll-mode remote probe ---------------------
# bin/fm-secondmate-liveness-lib.sh's `poll` mode is the read-only probe the
# watcher tick runs per cadence: exactly one remote `state` call, `dead` and
# `missing` alone authorize relaunch, and transport failure (ssh exit 255) is
# never evidence of death. Full-mode remote readiness repair and route
# revalidation remain the startup sweep's own behavior, covered by the sweep
# tests above and tests/fm-remote-secondmate-lifecycle-e2e.test.sh.

# make_remote_probe_world <name>: a parent home carrying one remote-route
# secondmate meta plus a fake ssh that logs every call and answers with
# FM_FAKE_REMOTE_REPLY on FM_FAKE_REMOTE_RC.
make_remote_probe_world() {
  local name=$1 w fakebin
  w="$TMP_ROOT/$name"
  fakebin=$(fm_fakebin "$w")
  mkdir -p "$w/home/state" "$w/home/data" "$w/home/config"
  cat > "$w/home/state/rsm1.meta" <<EOF
window=remote:rsm1
kind=secondmate
harness=claude
remote_host=lab-host
remote_backend=herdr
remote_herdr_session=fm-remote
remote_target=fm-remote:w1:p1
home=/remote/rsm1-home
EOF
  cat > "$w/home/data/secondmates.md" <<EOF
- rsm1 - Remote mate (host: lab-host; root: /remote/root; home: /remote/rsm1-home; scope: remote work; projects: alpha; added 2026-01-01)
EOF
  cat > "$fakebin/ssh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_SSH_LOG:?}"
[ -z "${FM_FAKE_REMOTE_REPLY:-}" ] || printf '%s\n' "$FM_FAKE_REMOTE_REPLY"
exit "${FM_FAKE_REMOTE_RC:-0}"
SH
  chmod +x "$fakebin/ssh"
  printf '%s\n' "$w"
}

# probe_remote <w> <mode> [env...] -> "<status>|<state>|<kill>|<cause>|<where>|<reason>"
probe_remote() {
  local w=$1 mode=$2; shift 2
  # shellcheck disable=SC2016 # positional params expand in the child shell.
  env STATE="$w/home/state" FM_HOME="$w/home" FM_DATA_OVERRIDE="$w/home/data" \
    FM_SSH_BIN="$w/fakebin/ssh" FM_FAKE_SSH_LOG="$w/ssh.log" "$@" \
    bash -c '
      . "$0/bin/fm-secondmate-liveness-lib.sh"
      fm_secondmate_liveness_probe "$1" rsm1 "$2"
      printf "%s|%s|%s|%s|%s|%s\n" \
        "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_STATE" "$FM_SM_LIVE_KILL" \
        "$FM_SM_LIVE_CAUSE" "$FM_SM_LIVE_WHERE" "$FM_SM_LIVE_REASON"
    ' "$ROOT" "$w/home/state/rsm1.meta" "$mode"
}

test_remote_poll_probe_maps_states() {
  local w out
  w=$(make_remote_probe_world probe-states)

  out=$(probe_remote "$w" poll FM_FAKE_REMOTE_REPLY=dead)
  [ "$out" = 'relaunchable|dead|0|remote endpoint dead on its configured host|host=lab-host|' ] \
    || fail "a dead remote reply should authorize relaunch on its own host, got: $out"

  out=$(probe_remote "$w" poll FM_FAKE_REMOTE_REPLY=missing)
  [ "$out" = 'relaunchable|missing|0|remote endpoint missing on its configured host|host=lab-host|' ] \
    || fail "a missing remote reply should authorize relaunch on its own host, got: $out"

  out=$(probe_remote "$w" poll FM_FAKE_REMOTE_REPLY=alive)
  [ "$out" = 'alive|alive|0|||' ] || fail "an alive remote reply should be a quiet no-op, got: $out"

  out=$(probe_remote "$w" poll FM_FAKE_REMOTE_REPLY=ambiguous)
  [ "$out" = 'skipped|ambiguous|0|||remote endpoint state is ambiguous on lab-host' ] \
    || fail "an ambiguous remote reply must preserve the endpoint, got: $out"

  out=$(probe_remote "$w" poll FM_FAKE_REMOTE_REPLY=unverified)
  [ "$out" = 'skipped|unverified|0|||remote endpoint state is unverified on lab-host' ] \
    || fail "an unverified remote reply must preserve the endpoint, got: $out"

  out=$(probe_remote "$w" poll FM_FAKE_REMOTE_REPLY=bogus)
  [ "$out" = 'skipped|bogus|0|||remote endpoint returned an invalid state' ] \
    || fail "an invalid remote reply must preserve the endpoint, got: $out"

  [ "$(wc -l < "$w/ssh.log" | tr -d ' ')" -eq 6 ] \
    || fail "each poll-mode probe should spend exactly one remote state call: $(cat "$w/ssh.log")"
  pass "poll probe: remote states map to the same contract as local, one call each"
}

test_remote_poll_probe_unreachable_preserves_route() {
  local w out
  w=$(make_remote_probe_world probe-unreachable)

  out=$(probe_remote "$w" poll FM_FAKE_REMOTE_RC=255)
  [ "$out" = 'skipped|unknown|0|||remote host unavailable or endpoint state unknown; route preserved on lab-host' ] \
    || fail "ssh exit 255 must never read as a dead endpoint, got: $out"

  out=$(probe_remote "$w" poll FM_FAKE_REMOTE_RC=1)
  [ "$out" = 'skipped|unknown|0|||remote endpoint probe unreadable on lab-host' ] \
    || fail "a non-transport remote probe failure must stay inconclusive, got: $out"
  pass "poll probe: unreachable or inconclusive remote reads preserve the route"
}

# make_remote_probe_world_rex <name>: the same remote probe world on a rex
# route, whose fake ssh answers the doctor, the state verb, and the route verb
# separately so a full-mode probe exercises readiness plus the route re-check.
make_remote_probe_world_rex() {
  local name=$1 w fakebin
  w="$TMP_ROOT/$name"
  fakebin=$(fm_fakebin "$w")
  mkdir -p "$w/home/state" "$w/home/data" "$w/home/config"
  cat > "$w/home/state/rsm1.meta" <<EOF
window=remote:rsm1
kind=secondmate
harness=claude
remote_host=lab-host
remote_backend=rex
remote_rex_session_id=session:00000001-0000-7000-8000-000000000002
remote_rex_server=unix:///remote/rex.sock
remote_target=00000001-0000-7000-8000-000000000002:00000003-0000-7000-8000-000000000004
home=/remote/rsm1-home
EOF
  cat > "$w/home/data/secondmates.md" <<EOF
- rsm1 - Remote mate (host: lab-host; root: /remote/root; home: /remote/rsm1-home; scope: remote work; projects: alpha; added 2026-01-01)
EOF
  cat > "$fakebin/ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
host=$1
entry=$2
shift 2
[ "$host" = lab-host ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
argv_b64=$4
command_fields=$(perl -MMIME::Base64=decode_base64 -e '
  my $data=decode_base64($ARGV[0]);
  my @args=split(/\0/, $data);
  print join("\t", map { defined $_ ? $_ : "" } @args[0..2]);
' "$argv_b64")
IFS=$'\t' read -r command_name _command_action command_rel <<EOF
$command_fields
EOF
printf '%s %s %s\n' "$command_name" "$_command_action" "$command_rel" >> "${FM_FAKE_SSH_LOG:?}"
case "$command_name:$_command_action" in
  fm-remote-doctor.sh:*)
    [ -z "${FM_FAKE_DOCTOR_OUT:-}" ] || printf '%s\n' "$FM_FAKE_DOCTOR_OUT"
    exit "${FM_FAKE_DOCTOR_RC:-0}"
    ;;
  fm-remote-secondmate-control.sh:route)
    [ "${FM_FAKE_REMOTE_RC:-0}" -eq 0 ] || exit "$FM_FAKE_REMOTE_RC"
    printf 'schema=fm-remote-secondmate-control.v1\n'
    printf 'backend=%s\n' "${FM_FAKE_ROUTE_BACKEND:-rex}"
    printf 'target=%s\n' "${FM_FAKE_ROUTE_TARGET:-00000001-0000-7000-8000-000000000002:00000003-0000-7000-8000-000000000004}"
    printf 'rex_session_id=session:00000001-0000-7000-8000-000000000002\n'
    printf 'rex_server=unix:///remote/rex.sock\n'
    printf 'harness=claude\n'
    exit 0
    ;;
  fm-remote-secondmate-control.sh:state)
    printf '%s\n' "${FM_FAKE_REMOTE_REPLY:-alive}"
    exit "${FM_FAKE_REMOTE_RC:-0}"
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/ssh"
  printf '%s\n' "$w"
}

test_remote_full_probe_rex_route() {
  local w out
  w=$(make_remote_probe_world_rex probe-rex)

  # A green readiness gate, an alive rex endpoint, and a matching route keep
  # the recorded rex backend live.
  out=$(probe_remote "$w" full)
  [ "$out" = 'alive|alive|0|||' ] || fail "a live rex route should stay a quiet no-op, got: $out"
  grep -q -- '--backend rex' "$w/ssh.log" \
    || fail "the readiness gate did not ask the remote doctor about rex: $(cat "$w/ssh.log")"
  pass "full probe: a live rex route stays alive through the rex readiness gate"
}

test_remote_full_probe_rex_backend_drift() {
  local w out
  w=$(make_remote_probe_world_rex probe-rex-drift)

  # The remote reports a different backend than this home recorded: a skip,
  # never a silent migration.
  out=$(probe_remote "$w" full FM_FAKE_ROUTE_BACKEND=herdr)
  [ "$out" = "skipped|alive|0|||alive remote endpoint runs on backend 'herdr', but this home recorded 'rex'; migrate or retire it explicitly" ] \
    || fail "a herdr route under a rex record must be reported, got: $out"

  out=$(probe_remote "$w" full FM_FAKE_ROUTE_BACKEND=tmux)
  [ "$out" = "skipped|alive|0|||alive remote endpoint is recorded on backend 'tmux'; migrate or retire it explicitly" ] \
    || fail "an unsupported remote backend must be reported, got: $out"
  pass "full probe: remote backend drift is reported, never migrated"
}

test_remote_full_probe_rex_readiness_verdicts() {
  local w out
  w=$(make_remote_probe_world_rex probe-rex-readiness)

  out=$(probe_remote "$w" full FM_FAKE_DOCTOR_RC=1 \
    FM_FAKE_DOCTOR_OUT='check rex-server=fixable: no persistent rex server answers')
  case "$out" in
    'skipped|unknown|0|||remote readiness failed on lab-host: check rex-server=fixable:'*) : ;;
    *) fail "a rex readiness gap must be reported, got: $out" ;;
  esac

  out=$(probe_remote "$w" full FM_FAKE_DOCTOR_RC=255)
  [ "$out" = 'skipped|unknown|0|||remote host unavailable or endpoint state unknown; route preserved on lab-host' ] \
    || fail "an unreachable rex readiness probe must preserve the route, got: $out"
  pass "full probe: rex readiness gaps and unreachable hosts stay explicit"
}

test_remote_full_probe_readiness_reason_ignores_notes() {
  local w out doctor_out
  w=$(make_remote_probe_world probe-readiness-note)

  # bin/fm-remote-doctor.sh's line protocol: a note never blocks readiness, so
  # a failed gate whose only blocker is a missing required tool must name that
  # tool, never the note's operator action.
  doctor_out=$(printf '%s\n' \
    'mode=check' \
    'required tasks-axi=OUTDATED (incompatible)' \
    'check herdr-server=ok: session fm-remote is running' \
    "check herdr-detached=note: session fm-remote's server does not lead its own session (detached_server_daemon=false)" \
    'action: herdr-detached: only to save this host in herdr, replace the server by live handoff' \
    'error: required tools do not resolve on the remote runtime PATH: tasks-axi' \
    'error: this host is not ready for a remote second mate')
  out=$(probe_remote "$w" full FM_FAKE_REMOTE_RC=1 FM_FAKE_REMOTE_REPLY="$doctor_out")
  [ "$out" = 'skipped|unknown|0|||remote readiness failed on lab-host: error: required tools do not resolve on the remote runtime PATH: tasks-axi' ] \
    || fail "a readiness failure must name its blocking cause, not a note's action, got: $out"
  pass "full probe: a non-blocking doctor note never becomes the readiness failure reason"
}

test_remote_full_probe_legacy_record_defaults_herdr() {
  local w out
  w=$(make_remote_probe_world_rex probe-legacy)

  # A record written before rex existed carries no remote_backend; it is a
  # herdr route, so the gate asks the doctor about herdr and a herdr route
  # reply keeps it alive.
  sed -i.bak '/^remote_backend=/d;/^remote_rex_/d' "$w/home/state/rsm1.meta"
  rm -f "$w/home/state/rsm1.meta.bak"
  printf 'remote_herdr_session=fm-remote\nremote_target=fm-remote:w1:p1\n' >> "$w/home/state/rsm1.meta"
  out=$(probe_remote "$w" full FM_FAKE_ROUTE_BACKEND=herdr)
  [ "$out" = 'alive|alive|0|||' ] || fail "a legacy route should stay alive on herdr, got: $out"
  grep -q -- '--backend herdr' "$w/ssh.log" \
    || fail "a legacy record did not ask the remote doctor about herdr: $(cat "$w/ssh.log")"
  pass "full probe: a record without remote_backend stays a herdr route"
}

# --- library level: generation-fenced recovery of a pooled supervisor --------
# Recovery binds its verdict to the probed generation, re-probes under the same
# episode before acting, and asks the fleet seat owner to reclaim exactly that
# generation; a submitted launch that never confirmed startup stays counted and
# is never replaced. bin/fm-fleet-seats.sh owns the transitions.

# make_pooled_world <name>: a pooled primary with one local secondmate record,
# a fake tmux endpoint (<w>/endpoint/{windows,command}), and a stub launch owner
# that records the lifecycle carrier it inherits. Sets W.
make_pooled_world() {
  local w="$TMP_ROOT/$1" fakebin
  mkdir -p "$w/home/state" "$w/home/config" "$w/home/data" "$w/mate/state" "$w/endpoint" "$w/root/bin"
  printf '{"pools":[{"name":"shared","capacity":1,"models":["pool-model-a"]}]}\n' > "$w/home/config/fleet-seats"
  printf 'fm-sm1\n' > "$w/endpoint/windows"
  printf 'bash\n' > "$w/endpoint/command"
  fakebin=$(fm_fakebin "$w")
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
D="$w/endpoint"
[ ! -f "\$D/require-socket" ] || [ "\${TMUX:-}" = "\$D/socket,0,0" ] || { printf 'wrong socket\\n' >> "\$D/wrong-socket"; exit 1; }
case "\$1" in
  list-windows) [ ! -f "\$D/inventory-broken" ] || { echo 'lost server' >&2; exit 1; }; cat "\$D/windows" ;;
  display-message) case "\$*" in *socket_path*) printf '%s\\n' "\$D/socket" ;; *pane_current_command*) cat "\$D/command" ;; *) printf 'fakepane\\n' ;; esac ;;
  kill-window) : > "\$D/windows" ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$w/root/bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_SUPERVISOR_LIFECYCLE_CARRIER:-none}" >> "$FM_TEST_SPAWN_LOG"
exit 0
SH
  chmod +x "$w/root/bin/fm-spawn.sh"
  W=$w
}

pooled_meta() {  # <generation>
  cat > "$W/home/state/sm1.meta" <<EOF
window=firstmate:fm-sm1
endpoint_task_id=sm1
worktree=$W/mate
project=$W/mate
harness=claude
kind=secondmate
model=pool-model-a
home=$W/mate
spawn_gen=$1
EOF
}

pooled_seats() {
  env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_ROOT_OVERRIDE \
    PATH="$W/fakebin:$PATH" FM_HOME="$W/home" "$ROOT/bin/fm-fleet-seats.sh" "$@"
}

# pooled_dispatch <generation>: a launch owner reserves and dispatches that
# generation to the recorded endpoint, then exits (its spawner is gone).
pooled_dispatch() {
  # shellcheck disable=SC2016 # the child shell or fixture expands these.
  env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_ROOT_OVERRIDE \
    PATH="$W/fakebin:$PATH" FM_HOME="$W/home" SEATS="$ROOT/bin/fm-fleet-seats.sh" bash -c '
      "$SEATS" reserve sm1 --generation "$1" --kind secondmate --harness claude --model pool-model-a --holder-pid "$$" >/dev/null || exit 1
      route=$(mktemp "${TMPDIR:-/tmp}/route.XXXXXX")
      printf "{\"placement\":\"local\",\"backend\":\"tmux\",\"target\":\"firstmate:fm-sm1\",\"home\":null,\"host\":null,\"remote_root\":null,\"spawn_gen\":\"%s\",\"operation\":null}\n" "$1" > "$route"
      "$SEATS" dispatch sm1 --generation "$1" --route-file "$route" >/dev/null; rc=$?
      rm -f "$route"
      exit "$rc"
    ' _ "$1" || fail "the launch owner could not reserve and dispatch $1"
}

pooled_lifecycle() {  # <generation>
  pooled_seats show sm1 | jq -r --arg g "$1" '.incarnations[] | select(.generation == $g) | .lifecycle'
}

# pooled_recover [before-relaunch-shell]: one watcher-shaped episode; prints
# "<rc>|<status>|<reason>".
pooled_recover() {
  # shellcheck disable=SC2016 # the child shell or fixture expands these.
  env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE \
    PATH="$W/fakebin:$PATH" FM_HOME="$W/home" FM_ROOT="$W/root" FM_ROOT_OVERRIDE="$W/root" \
    STATE="$W/home/state" CONFIG="$W/home/config" DATA="$W/home/data" \
    FM_TEST_SPAWN_LOG="$W/spawn.log" FM_TEST_BEFORE="${1:-}" FM_TEST_RECOVERY_TIMEOUT="${2:-}" bash -c '
      . "$0/bin/fm-secondmate-liveness-lib.sh"
      fm_secondmate_liveness_lock sm1 || { echo "lock|busy|"; exit 0; }
      fm_secondmate_liveness_probe "$STATE/sm1.meta" sm1 poll
      [ "$FM_SM_LIVE_STATUS" = relaunchable ] || { echo "probe|$FM_SM_LIVE_STATUS|$FM_SM_LIVE_REASON"; exit 0; }
      [ -z "$FM_TEST_BEFORE" ] || eval "$FM_TEST_BEFORE"
      rc=0
      fm_secondmate_liveness_relaunch "$STATE/sm1.meta" sm1 "$FM_TEST_RECOVERY_TIMEOUT" || rc=$?
      printf "%s|%s|%s\n" "$rc" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_REASON"
      fm_secondmate_liveness_unlock sm1
    ' "$ROOT" 2>&1
}

test_recovery_leaves_an_unconfirmed_launch_counted() {
  local out
  make_pooled_world pooled-pending
  pooled_meta g1
  pooled_dispatch g1
  out=$(pooled_recover)
  case "$out" in
    1\|skipped\|*"was not reclaimed"*) ;;
    *) fail "recovery acted on a shell-only submitted launch: $out" ;;
  esac
  assert_absent "$W/spawn.log" "recovery spawned beside an unconfirmed launch"
  assert_equals reserved "$(pooled_lifecycle g1)" "recovery freed the unconfirmed launch's seat"
  pass "recovery treats a shell-only submitted launch as pending startup, not death"
}

test_recovery_reclaims_exactly_the_probed_dead_generation() {
  local out
  make_pooled_world pooled-dead
  pooled_meta g1
  pooled_dispatch g1
  printf 'claude\n' > "$W/endpoint/command"
  pooled_seats confirm sm1 --generation g1 >/dev/null || fail "confirming the started generation failed"
  printf 'bash\n' > "$W/endpoint/command"
  out=$(pooled_recover)
  case "$out" in 0\|*) ;; *) fail "recovery of a dead confirmed supervisor failed: $out" ;; esac
  assert_equals reclaimed "$(pooled_lifecycle g1)" "the dead generation's seat was not reclaimed"
  grep -q "/.secondmate-liveness-sm1.lock|" "$W/spawn.log" \
    || fail "the replacement launch did not inherit the episode carrier: $(cat "$W/spawn.log")"
  pass "recovery reclaims exactly the probed dead generation and relaunches inside its episode"
}

test_recovery_uses_the_recorded_socket() {
  local out
  make_pooled_world pooled-owning-socket
  pooled_meta g1
  pooled_dispatch g1
  printf 'claude\n' > "$W/endpoint/command"
  pooled_seats confirm sm1 --generation g1 >/dev/null || fail "confirming g1"
  printf 'bash\n' > "$W/endpoint/command"
  : > "$W/endpoint/require-socket"
  out=$(TMUX="$W/unrelated/socket,0,0" pooled_recover)
  assert_equals '0|relaunchable|' "$out" "owning socket recovery failed"
  assert_absent "$W/endpoint/wrong-socket" "recovery touched the ambient server"
  assert_equals '' "$(cat "$W/endpoint/windows")" "the owned dead endpoint survived"
  pass "recovery probes and closes only the generation's owning socket"
}

test_recovery_retries_terminal_generation_after_home_lock_timeout() {
  local out holder lock i file
  make_pooled_world pooled-terminal-retry
  pooled_meta g1
  pooled_dispatch g1
  printf 'claude\n' > "$W/endpoint/command"
  pooled_seats confirm sm1 --generation g1 >/dev/null || fail "confirming g1"
  printf 'bash\n' > "$W/endpoint/command"
  : > "$W/endpoint/require-socket"
  lock="$W/home/state/.secondmate-relaunch.lock"
  STATE="$W/home/state" bash -c '. "$1" && fm_lock_try_acquire "$2" && exec sleep 600' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$lock" &
  holder=$!
  for i in $(seq 1 100); do
    [ ! -f "$lock/pid" ] || break
    sleep 0.05
  done
  [ -f "$lock/pid" ] || { kill "$holder"; wait "$holder" 2>/dev/null; fail "home lock was not acquired"; }
  out=$(TMUX="$W/unrelated/socket,0,0" pooled_recover '' 1)
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_contains "$out" '1|skipped|another secondmate relaunch still owns' "home lock did not block recovery"
  assert_equals reclaimed "$(pooled_lifecycle g1)" "timeout did not leave a terminal generation"
  assert_equals fm-sm1 "$(cat "$W/endpoint/windows")" "timeout closed the endpoint"
  assert_absent "$W/spawn.log" "timeout launched a replacement"
  out=$(TMUX="$W/unrelated/socket,0,0" pooled_recover)
  assert_equals '0|relaunchable|' "$out" "terminal-generation retry lost the recorded socket"
  assert_absent "$W/endpoint/wrong-socket" "terminal retry probed the ambient server"
  assert_equals '' "$(cat "$W/endpoint/windows")" "terminal retry left its dead endpoint"
  assert_present "$W/spawn.log" "terminal retry did not launch"
  for file in "$W/home/state/fleet-seats/holders/"*.json; do
    jq '(.incarnations[] | select(.generation == "g1") | .route.socket_path) = null' "$file" > "$file.new"
    mv "$file.new" "$file"
  done
  out=$(TMUX="$W/unrelated/socket,0,0" pooled_recover)
  assert_contains "$out" 'probe|skipped|the recorded tmux socket is unverified' "terminal route without a socket authorized recovery"
  assert_absent "$W/endpoint/wrong-socket" "unverified terminal route probed the ambient server"
  pass "home-lock timeout retries retain terminal socket ownership and refuse missing identity"
}

test_recovery_refuses_unknown_or_changed_tracked_routes() {
  local out file route
  for route in missing relative unknown changed absent-generation; do
    make_pooled_world "pooled-route-$route"
    pooled_meta g1
    pooled_dispatch g1
    printf 'claude\n' > "$W/endpoint/command"
    pooled_seats confirm sm1 --generation g1 >/dev/null || fail "confirming g1"
    printf 'bash\n' > "$W/endpoint/command"
    : > "$W/endpoint/require-socket"
    for file in "$W/home/state/fleet-seats/holders/"*.json; do
      case "$route" in
        missing) jq '(.incarnations[] | select(.generation == "g1") | .route.socket_path) = null' "$file" > "$file.new" ;;
        relative) jq '(.incarnations[] | select(.generation == "g1") | .route.socket_path) = "relative/socket"' "$file" > "$file.new" ;;
        unknown) jq --arg s "$W/unknown/socket" '(.incarnations[] | select(.generation == "g1") | .route.socket_path) = $s' "$file" > "$file.new" ;;
        absent-generation) jq '.incarnations = []' "$file" > "$file.new" ;;
        changed) continue ;;
      esac
      mv "$file.new" "$file"
    done
    if [ "$route" = changed ]; then
      # shellcheck disable=SC2016 # pooled_recover expands this program in its child shell.
      out=$(pooled_recover 'for file in "$STATE/fleet-seats/holders/"*.json; do jq '\''(.incarnations[] | select(.generation == "g1") | .route.socket_path) = "relative/socket"'\'' "$file" > "$file.new"; mv "$file.new" "$file"; done')
      assert_contains "$out" '1|skipped|' "changed socket authorized a stale verdict"
    else
      out=$(TMUX="$W/unrelated/socket,0,0" pooled_recover)
      assert_contains "$out" 'probe|skipped|' "unverified tracked route authorized recovery: $route"
    fi
    assert_equals fm-sm1 "$(cat "$W/endpoint/windows")" "denied route closed the endpoint: $route"
    assert_absent "$W/spawn.log" "denied route launched a replacement: $route"
    if [ "$route" != absent-generation ]; then
      assert_equals confirmed "$(pooled_lifecycle g1)" "denied route changed the generation: $route"
    fi
  done
  pass "unknown and stale tracked routes refuse recovery before endpoint or ledger mutation"
}

test_recovery_abandons_a_verdict_whose_generation_changed() {
  local out
  make_pooled_world pooled-changed
  pooled_meta g1
  pooled_dispatch g1
  printf 'claude\n' > "$W/endpoint/command"
  pooled_seats confirm sm1 --generation g1 >/dev/null || fail "confirming the started generation failed"
  printf 'bash\n' > "$W/endpoint/command"
  # Between the probe and the mutation the record names another incarnation.
  out=$(pooled_recover "\"$ROOT/bin/fm-fleet-seats.sh\" reserve sm1 --generation g2 --previous-generation g1 --kind secondmate --harness claude --model pool-model-a --holder-pid \"\$\$\" >/dev/null; sed -i.bak 's/^spawn_gen=.*/spawn_gen=g2/' \"\$STATE/sm1.meta\"")
  case "$out" in
    1\|skipped\|*"changed since it was probed"*) ;;
    *) fail "recovery acted on a stale verdict: $out" ;;
  esac
  assert_absent "$W/spawn.log" "a stale verdict launched a replacement"
  assert_equals confirmed "$(pooled_lifecycle g1)" "a stale verdict changed the seat"
  pass "recovery abandons a death verdict once the recorded generation changed"
}

test_recovery_adopts_current_ledger_generation() {
  local out
  make_pooled_world pooled-stale-parent
  pooled_meta g1
  pooled_dispatch g1
  printf 'claude\n' > "$W/endpoint/command"
  pooled_seats confirm sm1 --generation g1 >/dev/null || fail "confirming g1"
  printf 'bash\n' > "$W/endpoint/command"
  pooled_seats reclaim sm1 --generation g1 >/dev/null || fail "reclaiming g1"
  pooled_dispatch g2
  printf 'claude\n' > "$W/endpoint/command"
  pooled_seats confirm sm1 --generation g2 >/dev/null || fail "confirming g2"
  printf 'bash\n' > "$W/endpoint/command"
  out=$(pooled_recover)
  assert_equals '0|relaunchable|' "$out" "stale parent did not reconcile the current ledger generation"
  assert_equals reclaimed "$(pooled_lifecycle g2)" "the authoritative generation remained counted"
  assert_present "$W/spawn.log" "recovery did not launch after exact-generation reclamation"
  pass "recovery adopts the current ledger generation when the parent names a terminal predecessor"
}

test_recovery_distinguishes_missing_and_unreadable_endpoints() {
  local out evidence
  for evidence in missing unreadable; do
    make_pooled_world "pooled-confirmed-$evidence"
    pooled_meta g1
    pooled_dispatch g1
    printf 'claude\n' > "$W/endpoint/command"
    pooled_seats confirm sm1 --generation g1 >/dev/null || fail "confirming g1"
    if [ "$evidence" = missing ]; then
      : > "$W/endpoint/windows"
      out=$(pooled_recover)
      assert_equals '0|relaunchable|' "$out" "proven owning-socket absence did not permit recovery"
      assert_equals reclaimed "$(pooled_lifecycle g1)" "proven destruction retained capacity"
      assert_present "$W/spawn.log" "proven destruction did not launch a replacement"
    else
      : > "$W/endpoint/inventory-broken"
      out=$(pooled_recover)
      assert_contains "$out" 'probe|skipped|endpoint probe unreadable' "unreadable endpoint did not stop recovery: $out"
      assert_equals confirmed "$(pooled_lifecycle g1)" "unreadable endpoint freed capacity"
      assert_absent "$W/spawn.log" "unreadable endpoint launched a replacement"
    fi
  done
  pass "liveness recovery distinguishes proven destruction from unreadable endpoint evidence"
}

test_recovery_does_not_kill_a_late_confirmed_start() {
  local out
  make_pooled_world pooled-late-start
  pooled_meta g1
  pooled_dispatch g1
  cat > "$W/fakebin/tmux" <<SH
#!/usr/bin/env bash
D="$W/endpoint"
case "\$1" in
  list-windows) [ ! -f "\$D/inventory-broken" ] || { echo 'lost server' >&2; exit 1; }; cat "\$D/windows" ;;
  display-message)
    case "\$*" in
      *socket_path*) printf '%s\n' "\$D/socket" ;;
      *pane_current_command*)
        n=0
        [ ! -f "\$D/reads" ] || n=\$(cat "\$D/reads")
        n=\$((n + 1))
        printf '%s\n' "\$n" > "\$D/reads"
        [ "\$n" -lt 3 ] || printf 'claude\n' > "\$D/command"
        cat "\$D/command"
        ;;
      *) printf 'fakepane\n' ;;
    esac
    ;;
  kill-window) : > "\$D/killed"; : > "\$D/windows" ;;
esac
SH
  chmod +x "$W/fakebin/tmux"
  out=$(pooled_recover)
  assert_contains "$out" '1|skipped|' "late startup confirmation authorized recovery: $out"
  assert_equals confirmed "$(pooled_lifecycle g1)" "the fresh alive observation was not recorded"
  assert_absent "$W/endpoint/killed" "recovery killed the newly confirmed endpoint"
  assert_absent "$W/spawn.log" "recovery launched after confirmation rather than reclamation"
  pass "a late startup confirmation never authorizes destructive recovery"
}

if [ "$#" -gt 0 ]; then
  for focused_test in "$@"; do
    case "$focused_test" in
      test_recovery_uses_the_recorded_socket|test_recovery_retries_terminal_generation_after_home_lock_timeout|test_recovery_refuses_unknown_or_changed_tracked_routes|test_recovery_leaves_an_unconfirmed_launch_counted|test_recovery_reclaims_exactly_the_probed_dead_generation|test_recovery_abandons_a_verdict_whose_generation_changed|test_recovery_adopts_current_ledger_generation|test_recovery_distinguishes_missing_and_unreadable_endpoints|test_recovery_does_not_kill_a_late_confirmed_start) "$focused_test" ;;
      *) fail "unknown focused test: $focused_test" ;;
    esac
  done
  exit 0
fi

test_tmux_agent_state_classifies
test_tmux_agent_state_rejects_malformed_targets_before_probe
test_herdr_agent_state_preserves_husk_classifier
test_agent_state_dispatcher_and_compatibility
test_sweep_respawns_confirmed_dead_secondmate
test_sweep_respawns_on_the_recorded_backend
test_sweep_recovers_the_durable_secondmate_account
test_sweep_serializes_distinct_secondmate_relaunches
test_sweep_keeps_tmux_best_effort_kill_when_close_fails
test_sweep_leaves_alive_secondmate_untouched
test_sweep_respawns_authoritatively_missing_pi_secondmate
test_sweep_respawns_authoritatively_missing_pi_signed_secondmate
test_sweep_never_acts_on_ambiguous_existing_process
test_sweep_never_acts_on_transient_unreadability
test_sweep_reports_missing_endpoint_relaunch_failure
test_sweep_never_acts_on_unverified_harness_dead_reading
test_sweep_converges_no_retouch_once_alive
test_sweep_skipped_under_detect_only
test_sweep_noop_with_no_secondmate_meta
test_sweep_skips_mate_whose_liveness_lock_is_held
test_relaunch_waits_for_other_mates_relaunch_lock
test_sweep_refuses_relaunch_on_ledger_errors
test_remote_poll_probe_maps_states
test_remote_poll_probe_unreachable_preserves_route
test_remote_full_probe_rex_route
test_remote_full_probe_rex_backend_drift
test_remote_full_probe_rex_readiness_verdicts
test_remote_full_probe_readiness_reason_ignores_notes
test_remote_full_probe_legacy_record_defaults_herdr
test_recovery_leaves_an_unconfirmed_launch_counted
test_recovery_reclaims_exactly_the_probed_dead_generation
test_recovery_abandons_a_verdict_whose_generation_changed

echo "# all fm-secondmate-liveness tests passed"

test_recovery_adopts_current_ledger_generation
test_recovery_distinguishes_missing_and_unreadable_endpoints

test_recovery_does_not_kill_a_late_confirmed_start

test_recovery_uses_the_recorded_socket
test_recovery_retries_terminal_generation_after_home_lock_timeout
test_recovery_refuses_unknown_or_changed_tracked_routes
