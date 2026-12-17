#!/usr/bin/env bash
# Behavior tests for bin/fm-herdr-lab.sh using a stateful fake Herdr client.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_HERDR_LAB_FLEET_SESSION
export HOME=/home/test
unset XDG_CONFIG_HOME

TMP_ROOT=$(fm_test_tmproot fm-herdr-lab)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
FAKE_STATE="$TMP_ROOT/herdr-state"
FAKE_LOG="$TMP_ROOT/herdr.log"
TRIPWIRES="$TMP_ROOT/tripwires"
REAL_SLEEP=$(command -v sleep)
mkdir -p "$FAKE_STATE"
# Short socket directories live under /tmp, outside TMP_ROOT, so a failed test
# must still remove each one its provisioning recorded.
cleanup_short_dirs() {
  local record dir
  for record in "$TRIPWIRES"/*.socket-dir; do
    [ -f "$record" ] || continue
    dir=$(cat "$record")
    case "$dir" in /tmp/fmh.??????) rm -rf -- "$dir" ;; esac
  done
  fm_test_cleanup
}
trap cleanup_short_dirs EXIT
printf '%s\n' '/home/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"
: > "$FAKE_LOG"

cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$FM_FAKE_HERDR_LOG"
state=$FM_FAKE_HERDR_STATE
for var in HERDR_SOCKET_PATH HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID; do
  [ -z "${!var+x}" ] || printf '%s %s\n' "$var" "$*" >> "$state/leaked-env"
done
# Herdr reads --session only as an option, so it must end the arguments or
# sit immediately before the first -- delimiter.
last=
for arg in "$@"; do
  [ "$arg" != -- ] || break
  previous=$last
  last=$arg
done
[ "${previous:-}" = --session ] || { echo "fake herdr: missing --session before any -- delimiter" >&2; exit 90; }
session=$last
default_socket=$(cat "$state/default-socket")
# A custom-named fleet runs in a non-default session, leaving the literal
# default session stopped.
fleet_rows='[{default:true,name:"default",running:true,socket_path:$socket}]'
if [ -n "${FM_FAKE_HERDR_FLEET:-}" ]; then
  fleet_rows='[{default:true,name:"default",running:false,socket_path:"/home/test/.config/herdr/default.sock"},{default:false,name:$fleet,running:true,socket_path:$socket}]'
fi
lab_state=absent
[ ! -f "$state/$session" ] || lab_state=$(cat "$state/$session")

case "$1 ${2:-}" in
  "session list")
    if [ "$lab_state" = absent ] || [ "$lab_state" = deleted ]; then
      jq -nc --arg socket "$default_socket" --arg fleet "${FM_FAKE_HERDR_FLEET:-}" "{sessions:$fleet_rows}"
    else
      running=false
      [ "$lab_state" = running ] && running=true
      jq -nc --arg socket "$default_socket" --arg fleet "${FM_FAKE_HERDR_FLEET:-}" --arg name "$session" --argjson running "$running" \
        "{sessions:($fleet_rows + [{default:false,name:\$name,running:\$running,socket_path:(\"/tmp/\" + \$name + \".sock\")}])}"
    fi
    ;;
  "server --session")
    if [ -n "${FM_FAKE_HERDR_REAL_SESSION_DIR:-}" ]; then
      printf '%s\n' "$XDG_CONFIG_HOME" > "$state/$session.config-root"
      session_dir="${XDG_CONFIG_HOME}/herdr/sessions/$session"
      [ ! -L "$session_dir" ] || exit 95
      mkdir -p "$session_dir"
    fi
    if [ -n "${FM_FAKE_HERDR_SERVER_NOISE:-}" ]; then
      head -c "$FM_FAKE_HERDR_SERVER_NOISE" /dev/zero | tr '\0' x >&2
      exit 1
    fi
    if [ -n "${FM_FAKE_HERDR_SERVER_FAIL:-}" ]; then
      printf '%s\n' "$FM_FAKE_HERDR_SERVER_FAIL" >&2
      exit 1
    fi
    if [ -n "${FM_FAKE_HERDR_SERVER_GATE:-}" ]; then
      # Hold the launch on a FIFO no writer opens, so only cancellation ends it.
      printf '%s\n' "$$" > "$state/$session.gated"
      read -r _ < "$FM_FAKE_HERDR_SERVER_GATE"
    fi
    printf '%s\n' running > "$state/$session"
    if [ -n "${FM_FAKE_HERDR_SERVER_STAY:-}" ]; then
      # Stay alive after reporting running, like a real server.
      printf '%s\n' "$$" > "$state/$session.pid"
      exec "$FM_FAKE_HERDR_REAL_SLEEP" "$FM_FAKE_HERDR_SERVER_STAY"
    fi
    ;;
  "status --json")
    [ -z "${FM_FAKE_HERDR_REAL_SESSION_DIR:-}" ] || printf '%s\n' "$XDG_CONFIG_HOME" > "$state/$session.status-config-root"
    if [ "$lab_state" = running ]; then
      printf '%s\n' '{"server":{"running":true}}'
    else
      printf '%s\n' '{"server":{"running":false}}'
    fi
    ;;
  "session stop")
    [ "$3" = "$session" ] || exit 91
    printf '%s\n' stopped > "$state/$session"
    ;;
  "session delete")
    [ "$3" = "$session" ] || exit 92
    [ "${FM_FAKE_HERDR_DELETE_FAIL:-}" != 1 ] || exit 93
    printf '%s\n' deleted > "$state/$session"
    ;;
  "terminal title")
    [ "${FM_FAKE_HERDR_TITLE_FAIL:-}" != 1 ] || exit 94
    reason=no_foreground_client
    [ ! -f "$state/$session.foreground" ] || reason=$(cat "$state/$session.foreground")
    jq -nc --arg reason "$reason" '{result:{reason:$reason,type:"client_window_title"}}'
    ;;
  *)
    printf '%s\n' '{"ok":true}'
    ;;
esac
SH
chmod +x "$FAKEBIN/herdr"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-herdr-lab.sh"

run_with_fake() {
  PATH="$FAKEBIN:$PATH" \
    FM_FAKE_HERDR_STATE="$FAKE_STATE" \
    FM_FAKE_HERDR_LOG="$FAKE_LOG" \
    FM_FAKE_HERDR_REAL_SLEEP="$REAL_SLEEP" \
    FM_FAKE_HERDR_FAST_POLL="${FM_FAKE_HERDR_FAST_POLL:-}" \
    FM_FAKE_HERDR_DELETE_FAIL="${FM_FAKE_HERDR_DELETE_FAIL:-}" \
    FM_FAKE_HERDR_TITLE_FAIL="${FM_FAKE_HERDR_TITLE_FAIL:-}" \
    FM_FAKE_HERDR_FLEET="${FM_FAKE_HERDR_FLEET:-}" \
    FM_FAKE_HERDR_SERVER_FAIL="${FM_FAKE_HERDR_SERVER_FAIL:-}" \
    FM_FAKE_HERDR_SERVER_STAY="${FM_FAKE_HERDR_SERVER_STAY:-}" \
    FM_FAKE_HERDR_REAL_SESSION_DIR="${FM_FAKE_HERDR_REAL_SESSION_DIR:-}" \
    FM_HERDR_LAB_STATE_DIR="$TRIPWIRES" \
    "$@"
}

test_refuses_unsafe_names() {
  local status=0 generated
  fm_herdr_lab_validate_name default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "literal default must be refused"
  status=0
  fm_herdr_lab_validate_name arbitrary-session >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "non-lab prefix must be refused"
  fm_herdr_lab_validate_name fm-lab-safe-123 || fail "valid lab session name was refused"
  generated=$(fm_herdr_lab_name fm-autodetect-smoke-concurrency-h3)
  fm_herdr_lab_validate_name "$generated" || fail "generated lab session name was refused"
  [ "${#generated}" -le 40 ] || fail "generated lab session name is too long for Herdr socket paths: $generated"
  pass "fm-herdr-lab: names fail closed and require the lab prefix"
}

test_refuses_names_over_the_socket_path_limit() {
  local err="$TMP_ROOT/sun-path.err" status=0 name fixed
  fixed="$HOME/.config/herdr/sessions//herdr-client.sock"
  name=fm-lab-$(printf 'a%.0s' $(seq 1 $((103 - ${#fixed} - 7))))
  fm_herdr_lab_check_socket_path "$name" || fail "a name exactly at the sun_path limit was refused"
  fm_herdr_lab_check_socket_path "${name}a" 2>"$err" && fail "a name over the sun_path limit was accepted"
  assert_contains "$(cat "$err")" "103-byte sun_path limit" "the refusal must name the limit"
  HOME=/home/test/$(printf 'c%.0s' $(seq 1 90)) fm_herdr_lab_name long-label >/dev/null \
    || fail "name should allow a relocatable socket path"
  # Multibyte config root: fewer than 103 characters but more than 103 bytes.
  local wide chars
  wide=/home/test/$(printf 'é%.0s' $(seq 1 30))
  chars=$(LC_ALL=C.UTF-8 bash -c 'p=$1/.config/herdr/sessions/fm-lab-x/herdr-client.sock; echo ${#p}' _ "$wide")
  [ "$chars" -lt 103 ] || fail "multibyte fixture is not under 103 characters: $chars"
  HOME=$wide fm_herdr_lab_check_socket_path fm-lab-x 2>/dev/null \
    && fail "a path under 103 characters but over 103 bytes was accepted"
  # XDG_CONFIG_HOME relocates the config root: long HOME + short XDG is accepted,
  # short HOME + long XDG is refused.
  HOME=/home/test/$(printf 'c%.0s' $(seq 1 90)) XDG_CONFIG_HOME=/x fm_herdr_lab_check_socket_path fm-lab-x 2>/dev/null \
    || fail "a short XDG_CONFIG_HOME was refused because of a long HOME"
  XDG_CONFIG_HOME=/x/$(printf 'c%.0s' $(seq 1 90)) fm_herdr_lab_check_socket_path fm-lab-x 2>/dev/null \
    && fail "a long XDG_CONFIG_HOME was accepted"
  name=fm-lab-$(printf 'a%.0s' $(seq 1 100))
  run_with_fake fm_herdr_lab_provision "$name" > /dev/null 2>"$err" && fail "unrelocatable name accepted"
  assert_contains "$(cat "$err")" "103-byte sun_path limit" "unrelocatable name must retain diagnostic"
  pass "fm-herdr-lab: only unrelocatable socket paths are refused"
}

test_long_config_relocates_and_cleans_up() {
  local name="fm-lab-long-$$" long dir
  long="$TMP_ROOT/$(printf 'x%.0s' $(seq 1 90))"
  mkdir -p "$long/herdr/sessions" "$long/other"
  printf 'x\n' > "$long/other/config.yaml"
  XDG_CONFIG_HOME="$long" FM_FAKE_HERDR_REAL_SESSION_DIR=1 run_with_fake "$ROOT/bin/fm-herdr-lab.sh" provision "$name" || fail "long config provision failed"
  dir=$(cat "$TRIPWIRES/$name.socket-dir")
  [ "$(stat -c '%a %u' "$dir" 2>/dev/null || stat -f '%Lp %u' "$dir")" = "700 $(id -u)" ] || fail "short directory is not private"
  [ -L "$dir/other" ] && [ ! -e "$dir/herdr/herdr" ] || fail "mirroring touched the config"
  [ -d "$long/herdr/sessions/$name" ] && [ ! -L "$long/herdr/sessions/$name" ] || fail "session directory is not discoverable"
  [ "$(readlink "$dir/herdr")" = "$long/herdr" ] || fail "short directory does not reach Herdr config"
  [ -f "$dir/other/config.yaml" ] || fail "short directory hides the caller's other configuration"
  mkdir "$dir/pane-made" && printf 'x\n' > "$dir/pane-made/f"
  printf 'x\n' > "$long/.hidden"
  [ "$(cat "$FAKE_STATE/$name.config-root")" = "$dir" ] || fail "server did not use the short path"
  XDG_CONFIG_HOME="$long" FM_FAKE_HERDR_REAL_SESSION_DIR=1 run_with_fake "$ROOT/bin/fm-herdr-lab.sh" run "$name" status --json >/dev/null || fail "run failed"
  [ "$(cat "$FAKE_STATE/$name.status-config-root")" = "$dir" ] || fail "run did not use the short path"
  printf '%s\n' '/changed/fleet.sock' > "$FAKE_STATE/default-socket"
  XDG_CONFIG_HOME="$long" run_with_fake "$ROOT/bin/fm-herdr-lab.sh" teardown "$name" >/dev/null 2>&1 && fail "relocation hid a fleet change"
  printf '%s\n' '/home/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"
  XDG_CONFIG_HOME="$long" run_with_fake "$ROOT/bin/fm-herdr-lab.sh" teardown "$name" || fail "teardown failed"
  [ ! -e "$dir" ] && [ ! -e "$TRIPWIRES/$name.socket-dir" ] || fail "short directory was not removed"
  pass "fm-herdr-lab: long config uses and removes a private short directory"
}

test_equivalent_config_spellings_reach_the_short_directory() {
  local name="fm-lab-spell-$$" long alias
  long="$TMP_ROOT/$(printf 's%.0s' $(seq 1 90))"
  alias="$TMP_ROOT/spell-alias"
  mkdir -p "$long/herdr/sessions"
  ln -s "$long" "$alias"
  XDG_CONFIG_HOME="$long" FM_FAKE_HERDR_REAL_SESSION_DIR=1 run_with_fake "$ROOT/bin/fm-herdr-lab.sh" provision "$name" || fail "spelling provision failed"
  XDG_CONFIG_HOME="$alias" FM_FAKE_HERDR_REAL_SESSION_DIR=1 run_with_fake "$ROOT/bin/fm-herdr-lab.sh" run "$name" status --json >/dev/null || fail "symlink spelling of the config was refused"
  XDG_CONFIG_HOME="$long/" FM_FAKE_HERDR_REAL_SESSION_DIR=1 run_with_fake "$ROOT/bin/fm-herdr-lab.sh" run "$name" status --json >/dev/null || fail "trailing-slash spelling of the config was refused"
  XDG_CONFIG_HOME="$alias" run_with_fake "$ROOT/bin/fm-herdr-lab.sh" teardown "$name" || fail "teardown through a symlink spelling failed"
  pass "fm-herdr-lab: equivalent spellings of the config directory reach the short directory"
}

test_lab_pane_can_call_the_helper() {
  local name="fm-lab-pane-$$" long dir
  long="$TMP_ROOT/$(printf 'p%.0s' $(seq 1 90))"
  mkdir -p "$long/herdr/sessions"
  XDG_CONFIG_HOME="$long" FM_FAKE_HERDR_REAL_SESSION_DIR=1 run_with_fake "$ROOT/bin/fm-herdr-lab.sh" provision "$name" || fail "pane provision failed"
  dir=$(cat "$TRIPWIRES/$name.socket-dir")
  # Inside a lab pane XDG_CONFIG_HOME is the short directory itself.
  XDG_CONFIG_HOME="$dir" FM_FAKE_HERDR_REAL_SESSION_DIR=1 run_with_fake "$ROOT/bin/fm-herdr-lab.sh" run "$name" status --json >/dev/null || fail "helper run from inside a lab pane was rejected"
  XDG_CONFIG_HOME="$long" run_with_fake "$ROOT/bin/fm-herdr-lab.sh" teardown "$name" || fail "teardown from outside the pane failed"
  [ ! -e "$dir" ] || fail "pane teardown left the short directory"
  pass "fm-herdr-lab: a lab pane can run the helper through the inherited short root"
}

test_symlinked_config_root_keeps_other_config() {
  local name="fm-lab-link-$$" real link dir
  real="$TMP_ROOT/real-config"
  link="$TMP_ROOT/$(printf 'y%.0s' $(seq 1 90))"
  mkdir -p "$real/herdr/sessions" "$real/other"
  printf 'x\n' > "$real/other/config.yaml"
  ln -s "$real" "$link"
  XDG_CONFIG_HOME="$link" FM_FAKE_HERDR_REAL_SESSION_DIR=1 run_with_fake "$ROOT/bin/fm-herdr-lab.sh" provision "$name" || fail "symlinked config provision failed"
  dir=$(cat "$TRIPWIRES/$name.socket-dir")
  [ -f "$dir/other/config.yaml" ] || fail "symlinked config root hid the caller's other configuration"
  XDG_CONFIG_HOME="$link" run_with_fake "$ROOT/bin/fm-herdr-lab.sh" teardown "$name" || fail "symlinked config teardown failed"
  pass "fm-herdr-lab: symlinked config root keeps other configuration reachable"
}

test_noisy_server_log_is_bounded() {
  local name="fm-lab-server-noisy-$$" size
  FM_FAKE_HERDR_SERVER_NOISE=300000 \
    run_with_fake fm_herdr_lab_provision "$name" >/dev/null 2>&1 || true
  size=$(wc -c < "$TRIPWIRES/$name.server.log" | tr -d ' ')
  [ "$size" -le 4096 ] || fail "server log grew to $size bytes, over the 4096-byte cap"
  [ "$size" -gt 0 ] || fail "server output was not captured"
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || true
  pass "fm-herdr-lab: a noisy server leaves a bounded log"
}

test_captured_provision_returns_promptly() {
  local name="fm-lab-captured-$$" started elapsed pid
  started=$(date +%s)
  # The server outlives provision. Command substitution waits for every
  # holder of the pipe to close it, so a collector that kept the caller's
  # stdout open would block until the server exits.
  : "$(FM_FAKE_HERDR_SERVER_STAY=20 run_with_fake fm_herdr_lab_provision "$name" 2>&1)"
  elapsed=$(($(date +%s) - started))
  pid=$(cat "$FAKE_STATE/$name.pid" 2>/dev/null || true)
  [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
  [ "$elapsed" -lt 10 ] || fail "captured provision held its output pipe open for ${elapsed}s"
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || true
  pass "fm-herdr-lab: provision does not hold a captured output pipe open"
}

test_failed_server_start_reports_its_error_quickly() {
  local name="fm-lab-server-fails-$$" err="$TMP_ROOT/server-fail.err" status=0 started elapsed
  started=$(date +%s)
  FM_FAKE_HERDR_SERVER_FAIL="Error: local socket name length exceeds capacity" \
    run_with_fake fm_herdr_lab_provision "$name" >/dev/null 2>"$err" || status=$?
  elapsed=$(($(date +%s) - started))
  expect_code 1 "$status" "provision must fail when the server exits"
  [ "$elapsed" -lt 10 ] || fail "provision waited ${elapsed}s for a server that had already exited"
  assert_contains "$(cat "$err")" "exited before reporting running" "the failure must say the server exited"
  assert_contains "$(cat "$err")" "local socket name length exceeds capacity" "the failure must show the server's own error"
  assert_present "$TRIPWIRES/$name.server.log" "the server output was not kept in the state directory"
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || true
  pass "fm-herdr-lab: a server that fails at startup reports its error without the full wait"
}

test_provision_run_and_guarded_teardown() {
  local name='' line_count status=0 stop_line delete_line
  name="fm-lab-behavior-$$"
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "provision failed"
  [ "$(cat "$FAKE_STATE/$name")" = running ] || fail "provision did not start the named lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "provision did not record the fleet-state tripwire"

  run_with_fake fm_herdr_lab_cli "$name" workspace list >/dev/null || fail "safe run command failed"
  run_with_fake fm_herdr_lab_cli "$name" server >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "bare server start outside provision must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" server stop >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "server-global stop must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" session delete "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "direct session delete must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" status --session default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "caller-supplied session flag must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" status --session=default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "caller-supplied equals-form session flag must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" --handoff server stop >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading option shifting server stop past the guard must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" --no-session session delete "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading option shifting session delete past the guard must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" --remote host workspace list >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading option subverting session isolation must be refused"

  run_with_fake fm_herdr_lab_teardown "$name" || fail "guarded teardown failed"
  [ "$(cat "$FAKE_STATE/$name")" = deleted ] || fail "teardown did not delete the lab session"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" "successful teardown left its tripwire behind"

  while IFS= read -r line; do
    case "$line" in
      *"--session $name") : ;;
      *) fail "Herdr call lacks a trailing lab session: $line" ;;
    esac
  done < "$FAKE_LOG"
  line_count=$(wc -l < "$FAKE_LOG" | tr -d ' ')
  stop_line=$(grep -n "^session stop $name --json --session $name$" "$FAKE_LOG" | cut -d: -f1)
  delete_line=$(grep -n "^session delete $name --json --session $name$" "$FAKE_LOG" | cut -d: -f1)
  if [ -z "$stop_line" ] || [ -z "$delete_line" ] || [ "$line_count" -le "$delete_line" ]; then
    fail "teardown did not emit explicit stop/delete followed by the after tripwire"
  fi
  sed -n "$((stop_line - 1))p" "$FAKE_LOG" | grep -F "session list --json --session $name" >/dev/null \
    || fail "stop was not immediately preceded by a fresh refuse-default session list"
  sed -n "$((delete_line - 1))p" "$FAKE_LOG" | grep -F "session list --json --session $name" >/dev/null \
    || fail "delete was not immediately preceded by a fresh refuse-default session list"
  pass "fm-herdr-lab: provisioning, scoped calls, guarded teardown, and fleet tripwire are deterministic"
}

test_run_scopes_session_before_double_dash() {
  local name="fm-lab-double-dash-$$" status=0 before after
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "double-dash fixture provision failed"

  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_cli "$name" agent start probe --kind pi --pane w1:p1 >/dev/null \
    || fail "run without a -- delimiter failed"
  run_with_fake fm_herdr_lab_cli "$name" agent start probe --kind pi --pane w1:p1 \
    -- --no-session -- --version >/dev/null || fail "run with a -- delimiter failed"
  grep -Fx -- "agent start probe --kind pi --pane w1:p1 --session $name" "$FAKE_LOG" >/dev/null \
    || fail "run without a -- delimiter did not append a trailing lab session"
  grep -Fx -- "agent start probe --kind pi --pane w1:p1 --session $name -- --no-session -- --version" "$FAKE_LOG" >/dev/null \
    || fail "run did not place the lab session before the first -- delimiter"

  before=$(wc -l < "$FAKE_LOG")
  run_with_fake fm_herdr_lab_cli "$name" agent start probe --kind pi --pane w1:p1 \
    -- --session default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a caller --session after the -- delimiter must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" agent start probe --kind pi --pane w1:p1 \
    --session=default -- --version >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a caller --session before the -- delimiter must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" -- agent start probe --kind pi --pane w1:p1 >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading -- delimiter must be refused"
  after=$(wc -l < "$FAKE_LOG")
  [ "$before" = "$after" ] || fail "a refused double-dash run reached Herdr"

  run_with_fake fm_herdr_lab_teardown "$name" || fail "double-dash fixture teardown failed"
  pass "fm-herdr-lab: run keeps the lab session a Herdr option before any -- delimiter"
}

test_missing_tripwire_blocks_destruction() {
  local name="fm-lab-no-tripwire-$$" status=0 before after
  printf '%s\n' running > "$FAKE_STATE/$name"
  : > "$FAKE_LOG"
  before=$(wc -l < "$FAKE_LOG")
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "missing tripwire must refuse teardown"
  after=$(wc -l < "$FAKE_LOG")
  [ "$before" = "$after" ] || fail "missing tripwire reached Herdr instead of refusing before destructive calls"
  pass "fm-herdr-lab: missing tripwire refuses teardown before any Herdr call"
}

test_changed_default_trips_after_teardown() {
  local name="fm-lab-tripwire-change-$$" status=0
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "tripwire fixture provision failed"
  printf '%s\n' '/changed/default.sock' > "$FAKE_STATE/default-socket"
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "changed default fleet state must fail teardown"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "failed tripwire should retain evidence"
  printf '%s\n' '/home/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"
  rm -f "$TRIPWIRES/$name.fleet-state.json"
  pass "fm-herdr-lab: changed default fleet state is a hard failure"
}

test_default_fleet_session_is_recorded() {
  local name="fm-lab-default-fleet-$$"
  : > "$FAKE_LOG"
  FM_HERDR_LAB_FLEET_SESSION=default run_with_fake fm_herdr_lab_provision "$name" \
    || fail "an explicit default fleet session failed to provision"
  jq -e '.name == "default" and .default == true and .running == true' \
    "$TRIPWIRES/$name.fleet-state.json" >/dev/null \
    || fail "the default fleet tripwire did not record the running default session"
  FM_HERDR_LAB_FLEET_SESSION=default run_with_fake fm_herdr_lab_teardown "$name" \
    || fail "an explicit default fleet session failed teardown"
  pass "fm-herdr-lab: the default fleet session stays the recorded tripwire"
}

test_custom_fleet_session_tripwire() {
  local name="fm-lab-custom-fleet-$$" status=0 err="$TMP_ROOT/custom-fleet.err"
  : > "$FAKE_LOG"
  FM_FAKE_HERDR_FLEET=fleet-main run_with_fake fm_herdr_lab_provision "$name" 2>"$err" || status=$?
  expect_code 1 "$status" "a custom-named fleet must not satisfy the default tripwire"
  grep -F "exactly one running default session" "$err" >/dev/null \
    || fail "the default tripwire refusal did not name the default session"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" "a refused tripwire left a record behind"
  assert_absent "$FAKE_STATE/$name" "a refused tripwire still started the lab session"

  FM_HERDR_LAB_FLEET_SESSION=fleet-main FM_FAKE_HERDR_FLEET=fleet-main \
    run_with_fake fm_herdr_lab_provision "$name" || fail "a custom fleet session failed to provision"
  jq -e '.name == "fleet-main" and .default == false and .running == true and .socket_path == "/home/test/.config/herdr/herdr.sock"' \
    "$TRIPWIRES/$name.fleet-state.json" >/dev/null \
    || fail "the custom fleet tripwire did not record the running fleet session"
  FM_HERDR_LAB_FLEET_SESSION=fleet-main FM_FAKE_HERDR_FLEET=fleet-main \
    run_with_fake fm_herdr_lab_teardown "$name" || fail "a custom fleet session failed teardown"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" "custom fleet teardown left its tripwire behind"

  name="fm-lab-custom-change-$$"
  status=0
  FM_HERDR_LAB_FLEET_SESSION=fleet-main FM_FAKE_HERDR_FLEET=fleet-main \
    run_with_fake fm_herdr_lab_provision "$name" || fail "custom fleet change fixture failed to provision"
  printf '%s\n' '/changed/fleet.sock' > "$FAKE_STATE/default-socket"
  FM_HERDR_LAB_FLEET_SESSION=fleet-main FM_FAKE_HERDR_FLEET=fleet-main \
    run_with_fake fm_herdr_lab_teardown "$name" 2>"$err" || status=$?
  expect_code 1 "$status" "a changed custom fleet session must fail teardown"
  grep -F "FLEET-STATE TRIPWIRE FAILED: fleet-main session changed" "$err" >/dev/null \
    || fail "the tripwire failure did not name the custom fleet session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "failed custom tripwire should retain evidence"
  printf '%s\n' '/home/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"
  FM_HERDR_LAB_FLEET_SESSION=fleet-main FM_FAKE_HERDR_FLEET=fleet-main \
    run_with_fake fm_herdr_lab_teardown "$name" || fail "custom fleet change fixture cleanup failed"
  pass "fm-herdr-lab: a custom fleet session is recorded and compared like the default session"
}

test_refuses_unsafe_fleet_session_names() {
  local name="fm-lab-bad-fleet-$$" fleet status err="$TMP_ROOT/bad-fleet.err"
  for fleet in fm-lab-other 'bad name' -leading other-fleet; do
    status=0
    : > "$FAKE_LOG"
    FM_HERDR_LAB_FLEET_SESSION=$fleet FM_FAKE_HERDR_FLEET=fleet-main \
      run_with_fake fm_herdr_lab_provision "$name" 2>"$err" || status=$?
    expect_code 1 "$status" "fleet session '$fleet' must be refused"
    assert_absent "$TRIPWIRES/$name.fleet-state.json" "refused fleet session '$fleet' left a tripwire"
    assert_absent "$FAKE_STATE/$name" "refused fleet session '$fleet' still started the lab session"
  done
  grep -F "exactly one running other-fleet session" "$err" >/dev/null \
    || fail "an absent custom fleet session was not named in the refusal"
  for fleet in fm-lab-other 'bad name'; do
    status=0
    FM_HERDR_LAB_FLEET_SESSION=$fleet fm_herdr_lab_fleet_session >/dev/null 2>"$err" || status=$?
    expect_code 1 "$status" "fleet session '$fleet' must fail validation"
    grep -F "never a lab session" "$err" >/dev/null || fail "fleet session '$fleet' refusal lacked its reason"
  done
  pass "fm-herdr-lab: the fleet session can never be a lab or malformed session"
}

test_clears_inherited_herdr_pane_env() {
  local name="fm-lab-pane-env-$$"
  rm -f "$FAKE_STATE/leaked-env"
  : > "$FAKE_LOG"
  # shellcheck disable=SC2016 # the single-quoted script expands in the child shell
  HERDR_SOCKET_PATH=/live/herdr.sock HERDR_PANE_ID=live-pane HERDR_TAB_ID=live-tab HERDR_WORKSPACE_ID=live-ws \
    run_with_fake bash -c '. "$1"; fm_herdr_lab_provision "$2" && fm_herdr_lab_cli "$2" workspace list >/dev/null && fm_herdr_lab_teardown "$2"' \
    _ "$ROOT/bin/fm-herdr-lab.sh" "$name" || fail "lab lifecycle failed under an inherited pane environment"
  [ -s "$FAKE_LOG" ] || fail "the inherited pane environment fixture reached no Herdr call"
  if [ -e "$FAKE_STATE/leaked-env" ]; then
    fail "inherited Herdr pane variables reached a Herdr call: $(cat "$FAKE_STATE/leaked-env")"
  fi
  pass "fm-herdr-lab: Herdr calls never inherit the live pane's socket or pane identity"
}

test_stopped_owned_lab_can_reprovision() {
  local name="fm-lab-reprovision-$$"
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "initial provision failed"
  run_with_fake fm_herdr_lab_stop "$name" || fail "guarded stop failed"
  [ "$(cat "$FAKE_STATE/$name")" = stopped ] || fail "guarded stop did not stop the lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "stop removed the lab ownership tripwire"
  run_with_fake fm_herdr_lab_provision "$name" || fail "re-provision after guarded stop failed"
  [ "$(cat "$FAKE_STATE/$name")" = running ] || fail "re-provision did not restart the stopped lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "re-provision removed the lab ownership tripwire"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after re-provision failed"
  pass "fm-herdr-lab: an owned stopped lab can re-provision safely"
}

test_failed_delete_retains_tripwire() {
  local name="fm-lab-delete-failure-$$" status=0
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "delete-failure fixture provision failed"
  FM_FAKE_HERDR_DELETE_FAIL=1 run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "failed delete must fail teardown"
  [ "$(cat "$FAKE_STATE/$name")" = stopped ] || fail "failed delete unexpectedly removed the lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "failed delete removed the ownership tripwire"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "retry after failed delete did not clean up the lab session"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" "successful retry left the ownership tripwire behind"
  pass "fm-herdr-lab: failed deletion retains ownership until absence is confirmed"
}

test_timed_out_provision_cancels_late_launch() {
  local name="fm-lab-late-launch-$$" status=0 launch_pid
  cat > "$FAKEBIN/sleep" <<'SH'
#!/usr/bin/env bash
if [ "${FM_FAKE_HERDR_FAST_POLL:-}" = 1 ]; then
  while [ -n "${FM_FAKE_HERDR_WAIT_MARKER:-}" ] && [ ! -f "$FM_FAKE_HERDR_WAIT_MARKER" ]; do
    "$FM_FAKE_HERDR_REAL_SLEEP" 0.01
  done
  exit 0
fi
exec "$FM_FAKE_HERDR_REAL_SLEEP" "$@"
SH
  chmod +x "$FAKEBIN/sleep"
  : > "$FAKE_LOG"
  mkfifo "$TMP_ROOT/late-launch.gate"
  # The status polls wait until the gated launch has recorded its own pid,
  # so the timeout always cancels a launch that is already running.
  FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_HERDR_SERVER_GATE="$TMP_ROOT/late-launch.gate" \
    FM_FAKE_HERDR_WAIT_MARKER="$FAKE_STATE/$name.gated" \
    run_with_fake fm_herdr_lab_provision "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "timed-out provision must fail"
  assert_present "$FAKE_STATE/$name.gated" "timed-out provision never launched its server"
  launch_pid=$(cat "$FAKE_STATE/$name.gated")
  if kill -0 "$launch_pid" 2>/dev/null; then
    kill -KILL "$launch_pid" 2>/dev/null || true
    fail "timed-out provision returned with its herdr server launch (pid $launch_pid) still running"
  fi
  assert_present "$TRIPWIRES/$name.fleet-state.json" \
    "timed-out provision must retain its tripwire until teardown"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after timed-out provision failed"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" \
    "teardown after timed-out provision did not remove its tripwire"
  if [ -f "$FAKE_STATE/$name" ] && [ "$(cat "$FAKE_STATE/$name")" = running ]; then
    fail "timed-out provision left a late-starting lab session after teardown"
  fi
  # The gate never opens, so the launch cannot reach running; reap it if it outlived the cancel.
  kill -KILL "$(cat "$FAKE_STATE/$name.gated")" 2>/dev/null || true
  pass "fm-herdr-lab: timed-out provisioning cancels the launch before teardown"
}


# The pty attachment itself needs a real Herdr client, so the live guard
# tests/fm-herdr-attached-viewer-live-e2e.test.sh owns that proof. What is
# portable is who the helper will ever attach to, and who it will signal.
test_viewer_refuses_unowned_sessions() {
  local name="fm-lab-viewer-guard-$$" status=0 out
  : > "$FAKE_LOG"
  out=$(run_with_fake fm_herdr_lab_viewer_start "$name" 2>&1) || status=$?
  expect_code 1 "$status" "a session without an ownership tripwire must not be attached to"
  assert_contains "$out" "does not own" \
    "the viewer refusal did not name the missing ownership record"
  [ ! -s "$FAKE_LOG" ] \
    || fail "the unowned-session refusal reached Herdr instead of refusing first"

  status=0
  run_with_fake fm_herdr_lab_viewer_start default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "the default session must never be attached to"
  pass "fm-herdr-lab: the viewer attaches only to a session this lab owns"
}

start_viewer_fixture() {
  local pair=$1
  (
    "$REAL_SLEEP" 20 &
    printf '%s\n' "$!" > "$pair"
    wait
  ) &
  FIXTURE_LAUNCHER_PID=$!
  while [ ! -s "$pair" ]; do
    "$REAL_SLEEP" 0.01
  done
  FIXTURE_VIEWER_PID=$(cat "$pair")
}

write_viewer_record() {
  local record=$1 launcher_pid=$2 viewer_pid=$3 launcher_start viewer_start
  launcher_start=$(fm_herdr_lab_process_start "$launcher_pid") || fail "could not identify launcher fixture process"
  viewer_start=$(fm_herdr_lab_process_start "$viewer_pid") || fail "could not identify viewer fixture process"
  printf 'launcher_pid=%s\nlauncher_start=%s\nviewer_pid=%s\nviewer_start=%s\n' \
    "$launcher_pid" "$launcher_start" "$viewer_pid" "$viewer_start" > "$record"
}

test_viewer_start_cancels_an_unrecorded_launcher() {
  local name="fm-lab-viewer-late-$$" out status=0 launcher_pid
  local started="$TMP_ROOT/viewer-launcher-started"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-late fixture provision failed"
  cat > "$FAKEBIN/python3" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_FAKE_VIEWER_STARTED"
exec "$FM_FAKE_HERDR_REAL_SLEEP" 20
SH
  chmod +x "$FAKEBIN/python3"
  out=$(FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_HERDR_WAIT_MARKER="$started" \
    FM_FAKE_VIEWER_STARTED="$started" run_with_fake fm_herdr_lab_viewer_start "$name" 2>&1) || status=$?
  rm -f "$FAKEBIN/python3"
  expect_code 1 "$status" "an unrecorded launcher must not outlive viewer start"
  assert_present "$started" "delayed viewer launcher did not start"
  launcher_pid=$(cat "$started")
  kill -0 "$launcher_pid" 2>/dev/null && fail "timed-out viewer launcher remained alive"
  assert_contains "$out" "did not become the foreground client" "launcher timeout was unclear"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-late fixture teardown failed"
  pass "fm-herdr-lab: timed-out viewer startup cancels its exact launcher"
}

test_viewer_timeout_allows_launcher_escalation() {
  local launcher_pid started="$TMP_ROOT/viewer-grace-started"
  local terminating="$TMP_ROOT/viewer-grace-terminating" completed="$TMP_ROOT/viewer-grace-completed"
  cat > "$FAKEBIN/viewer-launcher" <<'SH'
#!/usr/bin/env bash
trap 'printf "" > "$FM_FAKE_VIEWER_TERMINATING"; "$FM_FAKE_HERDR_REAL_SLEEP" 1.2; printf "" > "$FM_FAKE_VIEWER_COMPLETED"; exit 0' TERM
printf '' > "$FM_FAKE_VIEWER_STARTED"
while :; do
  "$FM_FAKE_HERDR_REAL_SLEEP" 0.1
done
SH
  chmod +x "$FAKEBIN/viewer-launcher"
  FM_FAKE_HERDR_REAL_SLEEP="$REAL_SLEEP" FM_FAKE_VIEWER_STARTED="$started" \
    FM_FAKE_VIEWER_TERMINATING="$terminating" FM_FAKE_VIEWER_COMPLETED="$completed" \
    "$FAKEBIN/viewer-launcher" &
  launcher_pid=$!
  while [ ! -f "$started" ]; do
    "$REAL_SLEEP" 0.01
  done
  run_with_fake fm_herdr_lab_cancel_viewer_launcher "$launcher_pid"
  assert_present "$terminating" "timed-out viewer launcher did not receive TERM"
  assert_present "$completed" "viewer launcher was killed before completing child escalation"
  pass "fm-herdr-lab: startup timeout allows launcher child escalation"
}

test_viewer_start_requires_its_owned_process() {
  local name="fm-lab-viewer-ownership-$$" out status=0 marker="$TMP_ROOT/viewer-launched"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-ownership fixture provision failed"
  printf '%s\n' cleared > "$FAKE_STATE/$name.foreground"
  cat > "$FAKEBIN/python3" <<'SH'
#!/usr/bin/env bash
: > "$FM_FAKE_VIEWER_MARKER"
exit 0
SH
  chmod +x "$FAKEBIN/python3"
  out=$(FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_VIEWER_MARKER="$marker" \
    run_with_fake fm_herdr_lab_viewer_start "$name" 2>&1) || status=$?
  rm -f "$FAKEBIN/python3"
  expect_code 1 "$status" "a foreign foreground client must not satisfy viewer start"
  assert_present "$marker" "viewer ownership fixture did not launch"
  assert_contains "$out" "did not become the foreground client" "ownership failure did not time out clearly"
  assert_not_contains "$out" "viewer attached" "start claimed a foreign foreground client as its own"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-ownership fixture teardown failed"
  pass "fm-herdr-lab: viewer start requires an identity-matched owned process"
}

test_viewer_stop_only_signals_owned_processes() {
  local name="fm-lab-viewer-stop-$$" record status=0 holder_pid pair="$TMP_ROOT/viewer-stop-pair"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-stop fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")

  # No record: a client attached by someone else is not ours to kill.
  printf '%s\n' cleared > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_viewer_stop "$name" \
    || fail "stopping with no recorded viewer must succeed without touching a foreign client"
  [ "$(cat "$FAKE_STATE/$name.foreground")" = cleared ] \
    || fail "an unrecorded foreground client was detached by the lab helper"

  # A recorded viewer is signalled until it exits and the session reports no
  # foreground client again.
  start_viewer_fixture "$pair"
  write_viewer_record "$record" "$FIXTURE_LAUNCHER_PID" "$FIXTURE_VIEWER_PID"
  status=0
  FM_FAKE_HERDR_FAST_POLL=1 run_with_fake fm_herdr_lab_viewer_stop "$name" \
    >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "stop must fail while the session still reports a foreground client"
  wait "$FIXTURE_LAUNCHER_PID" 2>/dev/null || true
  kill -0 "$FIXTURE_VIEWER_PID" 2>/dev/null && fail "stop left the recorded viewer process running"
  assert_present "$record" "a failed detach discarded the viewer record it still needs"

  sleep 20 &
  holder_pid=$!
  printf 'launcher_pid=%s\nlauncher_start=not-this-process\nviewer_pid=%s\nviewer_start=not-this-process\n' \
    "$holder_pid" "$holder_pid" > "$record"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_viewer_stop "$name" || fail "stop rejected a stale process record"
  kill -0 "$holder_pid" 2>/dev/null || fail "stop signalled a PID whose recorded identity did not match"
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  run_with_fake fm_herdr_lab_viewer_stop "$name" || fail "stop failed once the client had detached"
  assert_absent "$record" "a confirmed detach left the viewer record behind"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after viewer stop failed"
  pass "fm-herdr-lab: viewer stop signals only recorded processes and confirms the detach"
}

test_viewer_stop_requires_the_recorded_parent() {
  local name="fm-lab-viewer-parent-$$" record launcher_pid viewer_pid
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-parent fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")
  sleep 20 &
  launcher_pid=$!
  sleep 20 &
  viewer_pid=$!
  write_viewer_record "$record" "$launcher_pid" "$viewer_pid"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_viewer_stop "$name" || fail "parent-mismatch stop failed"
  kill -0 "$launcher_pid" 2>/dev/null || fail "stop signalled a launcher without its recorded child"
  kill -0 "$viewer_pid" 2>/dev/null || fail "stop signalled a viewer outside the recorded launcher"
  kill "$launcher_pid" "$viewer_pid" 2>/dev/null || true
  wait "$launcher_pid" 2>/dev/null || true
  wait "$viewer_pid" 2>/dev/null || true
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-parent fixture teardown failed"
  pass "fm-herdr-lab: viewer ownership requires the recorded parent"
}

test_interrupted_viewer_start_cancels_launcher() {
  local name="fm-lab-viewer-interrupt-$$" command_pid launcher_pid status=0
  local started="$TMP_ROOT/viewer-interrupt-started" attached="$TMP_ROOT/viewer-interrupt-attached"
  local gate="$TMP_ROOT/viewer-interrupt-gate"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-interrupt fixture provision failed"
  # FIFOs, not sleeps: the launcher reports its pid through one, then holds its
  # attach on a gate no writer opens, so only cancellation ends it.
  mkfifo "$started" "$gate"
  cat > "$FAKEBIN/python3" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_FAKE_VIEWER_STARTED"
read -r _ < "$FM_FAKE_VIEWER_GATE"
: > "$FM_FAKE_VIEWER_ATTACHED"
printf '%s\n' cleared > "$FM_FAKE_HERDR_STATE/$FM_FAKE_VIEWER_SESSION.foreground"
exec "$FM_FAKE_HERDR_REAL_SLEEP" 20
SH
  chmod +x "$FAKEBIN/python3"
  FM_FAKE_VIEWER_STARTED="$started" FM_FAKE_VIEWER_ATTACHED="$attached" FM_FAKE_VIEWER_GATE="$gate" \
    FM_FAKE_VIEWER_SESSION="$name" run_with_fake exec "$ROOT/bin/fm-herdr-lab.sh" \
    viewer start "$name" >/dev/null 2>&1 &
  command_pid=$!
  read -r launcher_pid < "$started"
  kill -TERM "$command_pid"
  wait "$command_pid" || status=$?
  rm -f "$FAKEBIN/python3"
  [ "$status" -ne 0 ] || fail "interrupted viewer start unexpectedly succeeded"
  if kill -0 "$launcher_pid" 2>/dev/null; then
    kill -KILL "$launcher_pid" 2>/dev/null || true
    fail "interrupted viewer start left its launcher running"
  fi
  assert_absent "$attached" "interrupted viewer start attached after its command exited"
  [ ! -f "$FAKE_STATE/$name.foreground" ] || fail "interrupted viewer start left a foreground client"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-interrupt fixture teardown failed"
  pass "fm-herdr-lab: interrupted viewer start cancels its launcher"
}

test_teardown_refuses_while_viewer_attached() {
  local name="fm-lab-viewer-teardown-$$" record status=0 pair="$TMP_ROOT/viewer-teardown-pair"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-teardown fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")
  printf '%s\n' cleared > "$FAKE_STATE/$name.foreground"
  start_viewer_fixture "$pair"
  write_viewer_record "$record" "$FIXTURE_LAUNCHER_PID" "$FIXTURE_VIEWER_PID"
  : > "$FAKE_LOG"
  FM_FAKE_HERDR_FAST_POLL=1 run_with_fake fm_herdr_lab_teardown "$name" \
    >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "teardown must refuse while an owned viewer is still attached"
  [ "$(cat "$FAKE_STATE/$name")" = running ] \
    || fail "the refused teardown stopped the lab session anyway"
  assert_no_grep "session delete $name" "$FAKE_LOG" \
    "the refused teardown still reached the destructive delete"

  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after the viewer detached failed"
  pass "fm-herdr-lab: teardown refuses to destroy a session an attached viewer still holds"
}

test_viewer_stop_retains_record_when_detach_is_unreadable() {
  local name="fm-lab-viewer-unreadable-$$" record status=0
  run_with_fake fm_herdr_lab_provision "$name" || fail "unreadable-detach fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")
  printf 'launcher_pid=99999999\nlauncher_start=stale\nviewer_pid=99999999\nviewer_start=stale\n' > "$record"
  FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_HERDR_TITLE_FAIL=1 \
    run_with_fake fm_herdr_lab_viewer_stop "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "an unreadable detach result on a running session must fail closed"
  assert_present "$record" "an unreadable detach result discarded the ownership record"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after a confirmed detach failed"
  pass "fm-herdr-lab: unreadable detach results fail closed on running sessions"
}

test_viewer_launcher_refuses_unsafe_arguments() {
  local launcher="$ROOT/bin/fm-herdr-lab-viewer.py" status=0
  command -v python3 >/dev/null 2>&1 || { pass "fm-herdr-lab: viewer launcher argument guard (skipped, no python3)"; return; }
  python3 "$launcher" default "$TMP_ROOT/pid" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "the launcher must refuse the default session"
  status=0
  python3 "$launcher" arbitrary-session "$TMP_ROOT/pid" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "the launcher must refuse a non-lab session name"
  status=0
  python3 "$launcher" fm-lab-args relative-pidfile >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "the launcher must refuse a relative pidfile path"
  assert_absent "$TMP_ROOT/pid" "a refused launch still wrote a pid record"
  pass "fm-herdr-lab: the viewer launcher refuses unsafe sessions and pidfiles"
}

test_refuses_unsafe_names
test_refuses_names_over_the_socket_path_limit
test_long_config_relocates_and_cleans_up
test_symlinked_config_root_keeps_other_config
test_equivalent_config_spellings_reach_the_short_directory
test_lab_pane_can_call_the_helper
test_failed_server_start_reports_its_error_quickly
test_noisy_server_log_is_bounded
test_captured_provision_returns_promptly
test_provision_run_and_guarded_teardown
test_run_scopes_session_before_double_dash
test_missing_tripwire_blocks_destruction
test_changed_default_trips_after_teardown
test_default_fleet_session_is_recorded
test_custom_fleet_session_tripwire
test_refuses_unsafe_fleet_session_names
test_clears_inherited_herdr_pane_env
test_stopped_owned_lab_can_reprovision
test_failed_delete_retains_tripwire
test_timed_out_provision_cancels_late_launch
test_viewer_refuses_unowned_sessions
test_viewer_start_cancels_an_unrecorded_launcher
test_viewer_timeout_allows_launcher_escalation
test_viewer_start_requires_its_owned_process
test_viewer_stop_only_signals_owned_processes
test_viewer_stop_requires_the_recorded_parent
test_interrupted_viewer_start_cancels_launcher
test_teardown_refuses_while_viewer_attached
test_viewer_stop_retains_record_when_detach_is_unreadable
test_viewer_launcher_refuses_unsafe_arguments
