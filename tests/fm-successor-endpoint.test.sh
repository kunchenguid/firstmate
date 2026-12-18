#!/usr/bin/env bash
# The endpoint recorded when a primary session takes the lock.
# Exercises bin/fm-lock.sh and bin/fm-handoff-ack.sh through real processes.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-successor-endpoint)
FAKEBIN="$TMP_ROOT/bin"
PIDS="$TMP_ROOT/pids"
mkdir -p "$FAKEBIN"
ln -s /bin/bash "$FAKEBIN/claude"
: > "$PIDS"
export PATH="$FAKEBIN:$PATH"
unset ORCA_TERMINAL_HANDLE TMUX TMUX_PANE ZELLIJ HERDR_ENV HERDR_PANE_ID HERDR_SESSION
unset FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND FM_SESSION_ENDPOINT_META FM_BACKEND
unset CLAUDE_PID CLAUDE_CODE_SESSION_ID TERM_PROGRAM

cleanup_successor_endpoint() {
  local pid
  if [ -f "$PIDS" ]; then
    while read -r pid; do
      [ -n "$pid" ] || continue
      kill "$pid" 2>/dev/null || true
    done < "$PIDS"
  fi
  fm_test_cleanup
}
trap cleanup_successor_endpoint EXIT

cat > "$TMP_ROOT/hold.sh" <<'EOF'
#!/usr/bin/env bash
set -u
export CLAUDE_CODE_SESSION_ID=${FM_LOCK_SESSION:?}
export CLAUDE_PID=$$
bash "$ROOT/bin/fm-lock.sh" > "$FM_HOME/lock.out" 2>&1
echo $? > "$FM_HOME/lock.rc"
echo $$ > "$FM_HOME/holder.pid"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$ROOT/bin/fm-session-lock-lib.sh"
fm_session_process_start $$ > "$FM_HOME/holder.start"
touch "$FM_HOME/ready"
while kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null && [ "$SECONDS" -lt 120 ]; do sleep 1; done
EOF

cat > "$TMP_ROOT/ack.sh" <<'EOF'
#!/usr/bin/env bash
set -u
export CLAUDE_CODE_SESSION_ID=${FM_LOCK_SESSION:?}
export CLAUDE_PID=$$
# This fixture has no launcher to publish a completion record for close.
FM_HANDOFF_CLOSE_RECORD_WAIT_SECS=0 bash "$ROOT/bin/fm-handoff-ack.sh" "$FM_ACK_NONCE" "$FM_ACK_SHA" > "$FM_HOME/ack.out" 2>&1
echo $? > "$FM_HOME/ack.rc"
echo $$ > "$FM_HOME/succ.pid"
touch "$FM_HOME/ack.ready"
while kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null && [ "$SECONDS" -lt 120 ]; do sleep 1; done
EOF
chmod +x "$TMP_ROOT/hold.sh" "$TMP_ROOT/ack.sh"

# A tool shell whose Orca markers were stripped. The session root is this
# script's pid, which parents the ack and is the only process the fake sweep
# may treat as an owner. Other commands exit 91 so a live orca is never used.
cat > "$TMP_ROOT/ack-orca.sh" <<'EOF'
#!/usr/bin/env bash
set -u
export CLAUDE_CODE_SESSION_ID=${FM_LOCK_SESSION:?}
export CLAUDE_PID=$$
printf '%s\n' "$$" > "$FM_HOME/ack.shell.pid"
bash "$ROOT/bin/fm-handoff-ack.sh" "$FM_ACK_NONCE" "$FM_ACK_SHA" > "$FM_HOME/ack.out" 2>&1
echo $? > "$FM_HOME/ack.rc"
echo $$ > "$FM_HOME/succ.pid"
touch "$FM_HOME/ack.ready"
while kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null && [ "$SECONDS" -lt 120 ]; do sleep 1; done
EOF
chmod +x "$TMP_ROOT/ack-orca.sh"

cat > "$FAKEBIN/orca" <<'EOF'
#!/usr/bin/env bash
printf 'unexpected orca %s\n' "$*" >&2
exit 91
EOF
chmod +x "$FAKEBIN/orca"

install_owning_orca() { # <home> <memory-template>
  local bin=$1/bin
  mkdir -p "$bin"
  printf '%s\n' "$2" > "$1/memory.template"
  cat > "$bin/orca" <<'EOF'
#!/usr/bin/env bash
set -u
case "${1:-} ${2:-}" in
  'terminal list') cat "${FM_ORCA_LIST_JSON:?}" ;;
  'diagnostics memory')
    owner=$(cat "${FM_ORCA_OWNER_FILE:?}")
    awk -v owner="$owner" -v suite="${FM_TEST_SUITE_PID:-0}" \
      '{gsub(/OWNER_PID/, owner); gsub(/SUITE_PID/, suite); print}' \
      "${FM_ORCA_MEM_TEMPLATE:?}"
    ;;
  *) printf 'unexpected orca %s\n' "$*" >&2; exit 91 ;;
esac
EOF
  chmod +x "$bin/orca"
}

orca_list_json() { # <count> then handle pty pairs are appended by the caller via args
  local count=$1 handle pty i=0 terms=""
  shift
  while [ "$#" -ge 2 ]; do
    handle=$1 pty=$2
    shift 2
    [ "$i" -eq 0 ] || terms="$terms,"
    terms="$terms{\"handle\":\"$handle\",\"ptyId\":\"$pty\",\"executionHostId\":\"local\",\"connected\":true}"
    i=$((i + 1))
  done
  printf '{"ok":true,"result":{"truncated":false,"totalCount":%s,"terminals":[%s]}}\n' "$count" "$terms"
}

start_stripped_ack() { # <home> <nonce> <sha> then extra env
  local home=$1 nonce=$2 sha=$3
  shift 3
  env -u ORCA_TERMINAL_HANDLE -u TMUX -u TMUX_PANE -u ZELLIJ \
    -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION \
    -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND -u FM_SESSION_ENDPOINT_META \
    -u FM_BACKEND -u FM_CONFIG_OVERRIDE -u FM_BACKEND_CONFIG_DIR \
    -u TERM_PROGRAM \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_ROOT_OVERRIDE="$ROOT" \
    ROOT="$ROOT" FM_LOCK_SESSION=succ-session FM_ACK_NONCE="$nonce" FM_ACK_SHA="$sha" \
    FM_HANDOFF_CLOSE_RECORD_WAIT_SECS=0 \
    FM_ORCA_LIST_JSON="$home/list.json" FM_ORCA_MEM_TEMPLATE="$home/memory.template" \
    FM_ORCA_OWNER_FILE="$home/ack.shell.pid" \
    PATH="$home/bin:$FAKEBIN:$PATH" \
    "$@" claude "$TMP_ROOT/ack-orca.sh" &
  echo $! >> "$PIDS"
}

new_home() {
  local home=$TMP_ROOT/$1
  rm -rf "$home"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

wait_ready() { # <path> <label>
  local limit=$((SECONDS + 30))
  while [ ! -e "$1" ] && [ "$SECONDS" -lt "$limit" ]; do sleep 0.1; done
  [ -e "$1" ] || fail "$2 did not become ready"
}

start_holder() { # <home> <session> then extra env assignments
  local home=$1 session=$2
  shift 2
  env -u ORCA_TERMINAL_HANDLE -u TMUX -u TMUX_PANE -u ZELLIJ \
    -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION \
    -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND -u FM_SESSION_ENDPOINT_META \
    -u TERM_PROGRAM \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_ROOT_OVERRIDE="$ROOT" \
    ROOT="$ROOT" FM_LOCK_SESSION="$session" \
    "$@" claude "$TMP_ROOT/hold.sh" &
  echo $! >> "$PIDS"
}

sidecar_terminal() {
  sed -n 's/^terminal=//p' "$1/state/.lock-session"
}

test_herdr_session_records_its_pane() {
  local home locate
  home=$(new_home herdr)
  start_holder "$home" herdr-session \
    HERDR_ENV=1 HERDR_SESSION=fm-lab HERDR_PANE_ID=w1:p9
  wait_ready "$home/ready" herdr
  assert_equals 0 "$(cat "$home/lock.rc")" "herdr lock refused: $(cat "$home/lock.out")"
  assert_equals "fm-lab:w1:p9" "$(sidecar_terminal "$home")" "herdr pane is the recorded terminal"
  assert_contains "$(cat "$home/state/.lock-session")" "backend=herdr" "herdr backend is recorded"
  locate=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-captain-locate.sh") \
    || fail "herdr endpoint should be discoverable: $(cat "$home/state/.lock-session")"
  assert_contains "$locate" "handle=fm-lab:w1:p9" "locate names the herdr pane"
  pass "a Herdr session records its pane when it takes the lock"
}

# A tmux pane id addresses a pane only on its own server, so a tmux session
# records its server's socket beside the pane, and discovery reports both.
test_tmux_session_records_its_server_socket() {
  local home locate sock="$TMP_ROOT/fleet.sock"
  home=$(new_home tmux-socket)
  start_holder "$home" tmux-socket-session TMUX="$sock,4242,0" TMUX_PANE=%0
  wait_ready "$home/ready" tmux-socket
  assert_equals 0 "$(cat "$home/lock.rc")" "tmux lock refused: $(cat "$home/lock.out")"
  assert_equals %0 "$(sidecar_terminal "$home")" "the pane is the recorded terminal"
  assert_equals "$sock" "$(sed -n 's/^tmux_socket=//p' "$home/state/.lock-session")" "the pane's server socket is recorded with it"
  locate=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-captain-locate.sh") \
    || fail "tmux endpoint should be discoverable: $(cat "$home/state/.lock-session")"
  assert_contains "$locate" "handle=%0" "locate names the pane"
  assert_contains "$locate" "socket=$sock" "locate names the pane's server"
  home=$(new_home tmux-no-socket)
  start_holder "$home" tmux-no-socket-session TMUX_PANE=%3
  wait_ready "$home/ready" tmux-no-socket
  assert_equals "" "$(sed -n 's/^tmux_socket=//p' "$home/state/.lock-session")" "no TMUX records no socket"
  locate=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-captain-locate.sh") || fail "tmux pane without a socket should still be discoverable"
  assert_contains "$locate" "handle=%3" "locate names the pane"
  assert_contains "$locate" "socket=none" "and says no server was recorded"
  # A socket path with a comma cannot be split from $TMUX unambiguously.
  home=$(new_home tmux-comma-socket)
  start_holder "$home" tmux-comma-session TMUX="$TMP_ROOT/a,b.sock,4242,0" TMUX_PANE=%0
  wait_ready "$home/ready" tmux-comma-socket
  assert_equals "" "$(sed -n 's/^tmux_socket=//p' "$home/state/.lock-session")" "an ambiguous TMUX records no socket"
  assert_not_contains "$(sidecar_terminal "$home")" "%0" "and its pane id is not published without its server"
  pass "a tmux session records its server socket and discovery reports it"
}

test_undiscoverable_session_records_unknown() {
  local home locate
  home=$(new_home unknown)
  start_holder "$home" unknown-session
  wait_ready "$home/ready" unknown
  assert_equals 0 "$(cat "$home/lock.rc")" "unknown lock refused: $(cat "$home/lock.out")"
  assert_equals unknown "$(sidecar_terminal "$home")" "an unresolved endpoint is recorded as unknown"
  assert_contains "$(cat "$home/state/.lock-session")" "backend=unknown" "the backend is unknown too"
  locate=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-captain-locate.sh" || true)
  assert_contains "$locate" "handle=none" "unknown is not a terminal handle"
  pass "a session with no confident endpoint records unknown"
}

test_new_session_does_not_keep_the_predecessor_terminal() {
  local home
  home=$(new_home replace)
  start_holder "$home" pred-session TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_pred
  wait_ready "$home/ready" predecessor
  assert_equals term_pred "$(sidecar_terminal "$home")" "the predecessor records its own terminal"
  kill "$(cat "$home/holder.pid")" 2>/dev/null || true
  wait "$(cat "$home/holder.pid")" 2>/dev/null || true
  rm -f "$home/ready" "$home/lock.rc"
  start_holder "$home" succ-session
  wait_ready "$home/ready" successor
  assert_equals 0 "$(cat "$home/lock.rc")" "successor lock refused: $(cat "$home/lock.out")"
  assert_equals unknown "$(sidecar_terminal "$home")" "the successor does not inherit the predecessor terminal"
  assert_not_contains "$(cat "$home/state/.lock-session")" "term_pred" "the predecessor handle is gone"
  pass "a new session records unknown instead of the predecessor terminal"
}

test_same_session_keeps_its_concrete_endpoint() {
  local home
  home=$(new_home resume)
  start_holder "$home" same-session TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_same
  wait_ready "$home/ready" "same-session first"
  assert_equals term_same "$(sidecar_terminal "$home")" "the first publication records the live terminal"
  kill "$(cat "$home/holder.pid")" 2>/dev/null || true
  wait "$(cat "$home/holder.pid")" 2>/dev/null || true
  rm -f "$home/ready" "$home/lock.rc"
  start_holder "$home" same-session
  wait_ready "$home/ready" "same-session second"
  assert_equals 0 "$(cat "$home/lock.rc")" "same-session relock refused: $(cat "$home/lock.out")"
  assert_equals term_same "$(sidecar_terminal "$home")" "the same trusted session keeps its concrete endpoint"
  pass "the same trusted session keeps its endpoint when the new process has none"
}

test_explicit_metadata_outranks_a_live_herdr_pane() {
  local home
  home=$(new_home explicit)
  printf 'backend=orca\nterminal=term_explicit\nworktree=%s\nspawn_gen=s1.1.1\n' "$home" > "$home/endpoint"
  start_holder "$home" explicit-session \
    FM_SESSION_ENDPOINT_META="$home/endpoint" \
    HERDR_ENV=1 HERDR_SESSION=fm-lab HERDR_PANE_ID=w1:p9
  wait_ready "$home/ready" explicit
  assert_equals 0 "$(cat "$home/lock.rc")" "explicit lock refused: $(cat "$home/lock.out")"
  assert_equals term_explicit "$(sidecar_terminal "$home")" "explicit launch metadata outranks the live pane"
  assert_contains "$(cat "$home/state/.lock-session")" "spawn_gen=s1.1.1" "explicit metadata keeps its generation"
  pass "explicit endpoint metadata still outranks a live Herdr pane"
}

test_illegal_live_target_fails_publication() {
  local home
  home=$(new_home illegal)
  start_holder "$home" illegal-session FM_SUPERVISOR_TARGET="not a handle"
  wait_ready "$home/ready" illegal
  assert_equals 1 "$(cat "$home/lock.rc")" "an illegal live target must fail the lock: $(cat "$home/lock.out")"
  assert_not_contains "$(cat "$home/state/.lock-session" 2>/dev/null || true)" "not a handle" \
    "an illegal target is not recorded"
  pass "a present but illegal endpoint fails publication"
}

write_claim() { # <home> <nonce>
  local home=$1 nonce=$2 doc sha deadline
  doc=$home/handoff.md
  printf 'handoff\n' > "$doc"
  if command -v sha256sum >/dev/null 2>&1; then
    sha=$(sha256sum -- "$doc" | awk '{print $1}')
  else
    sha=$(shasum -a 256 -- "$doc" | awk '{print $1}')
  fi
  deadline=$(( $(date +%s) + 600 ))
  jq -n --arg nonce "$nonce" --arg sha "$sha" --arg doc "$doc" \
    --arg start "$(cat "$home/holder.start")" \
    --argjson pid "$(cat "$home/holder.pid")" --argjson deadline "$deadline" \
    '{version:1,nonce:$nonce,handoff:$doc,sha256:$sha,predecessor_pid:$pid,predecessor_start:$start,deadline:$deadline}' \
    > "$home/state/.handoff-pending"
  printf '%s\n' "$sha"
}

test_herdr_ack_records_the_successor_pane() {
  local home nonce sha ack
  home=$(new_home ack-herdr)
  nonce=ab0123456789abcd
  start_holder "$home" pred-session TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_pred
  wait_ready "$home/ready" "ack predecessor"
  assert_equals term_pred "$(sidecar_terminal "$home")" "the predecessor pane is recorded before the ack"
  sha=$(write_claim "$home" "$nonce")
  env -u ORCA_TERMINAL_HANDLE -u TMUX -u TMUX_PANE -u ZELLIJ \
    -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND -u FM_SESSION_ENDPOINT_META \
    -u TERM_PROGRAM \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_ROOT_OVERRIDE="$ROOT" \
    ROOT="$ROOT" FM_LOCK_SESSION=succ-session FM_ACK_NONCE="$nonce" FM_ACK_SHA="$sha" \
    HERDR_ENV=1 HERDR_SESSION=fm-lab HERDR_PANE_ID=w1:p9 \
    claude "$TMP_ROOT/ack.sh" &
  echo $! >> "$PIDS"
  wait_ready "$home/ack.ready" "herdr ack"
  assert_equals 0 "$(cat "$home/ack.rc")" "herdr ack refused: $(cat "$home/ack.out")"
  assert_equals "fm-lab:w1:p9" "$(sidecar_terminal "$home")" "the committed sidecar names the successor pane"
  ack=$home/data/handoff-ack-$nonce.json
  assert_equals "fm-lab:w1:p9" "$(jq -r .terminal_handle "$ack")" "the ack names the same successor pane"
  kill -0 "$(cat "$home/holder.pid")" || fail "the predecessor must stay alive"
  assert_not_contains "$(cat "$home/state/.lock-session")" "term_pred" "the predecessor handle is not the successor endpoint"
  pass "a Herdr successor ack records its pane and leaves the predecessor alive"
}

test_ack_without_an_endpoint_refuses() {
  local home nonce sha
  home=$(new_home ack-none)
  nonce=cd0123456789abcd
  start_holder "$home" pred-session TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_pred
  wait_ready "$home/ready" "refused-ack predecessor"
  sha=$(write_claim "$home" "$nonce")
  env -u ORCA_TERMINAL_HANDLE -u TMUX -u TMUX_PANE -u ZELLIJ \
    -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION \
    -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND -u FM_SESSION_ENDPOINT_META \
    -u TERM_PROGRAM \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_ROOT_OVERRIDE="$ROOT" \
    ROOT="$ROOT" FM_LOCK_SESSION=succ-session FM_ACK_NONCE="$nonce" FM_ACK_SHA="$sha" \
    claude "$TMP_ROOT/ack.sh" &
  echo $! >> "$PIDS"
  wait_ready "$home/ack.ready" "refused ack"
  assert_equals 1 "$(cat "$home/ack.rc")" "an ack with no endpoint must refuse: $(cat "$home/ack.out")"
  assert_equals "$(cat "$home/holder.pid")" "$(cat "$home/state/.lock")" "the predecessor keeps the lock"
  assert_equals term_pred "$(sidecar_terminal "$home")" "the predecessor endpoint stays until a real successor commits"
  pass "an acknowledgement with no endpoint does not take the lock"
}

prepare_orca_predecessor() { # <name> <nonce> -> PREP_HOME PREP_SHA
  local nonce=$2
  PREP_HOME=$(new_home "$1")
  printf 'orca\n' > "$PREP_HOME/config/backend"
  start_holder "$PREP_HOME" pred-session TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_pred
  wait_ready "$PREP_HOME/ready" "$1 predecessor"
  assert_equals term_pred "$(sidecar_terminal "$PREP_HOME")" "the predecessor records its own terminal"
  PREP_SHA=$(write_claim "$PREP_HOME" "$nonce")
}

test_stripped_orca_ack_resolves_owning_terminal() {
  local home nonce sha ack
  nonce=ee0123456789abcd
  prepare_orca_predecessor stripped-own "$nonce"
  home=$PREP_HOME
  sha=$PREP_SHA
  orca_list_json 1 term_owned pty_owned > "$home/list.json"
  install_owning_orca "$home" '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty_owned","pid":OWNER_PID}]}]}}'
  start_stripped_ack "$home" "$nonce" "$sha"
  wait_ready "$home/ack.ready" "stripped orca ack"
  assert_equals 0 "$(cat "$home/ack.rc")" "stripped orca ack refused: $(cat "$home/ack.out")"
  ack=$home/data/handoff-ack-$nonce.json
  assert_equals term_owned "$(jq -r .terminal_handle "$ack")" "the ack names the owning Orca terminal"
  assert_equals term_owned "$(sidecar_terminal "$home")" "the committed sidecar names that terminal"
  assert_contains "$(cat "$home/state/.lock-session")" "backend=orca" "the successor backend is orca"
  kill -0 "$(cat "$home/holder.pid")" || fail "the predecessor must stay alive"
  assert_not_contains "$(cat "$home/state/.lock-session")" "term_pred" "the predecessor handle is not the successor endpoint"
  pass "a stripped Orca tool shell acks the terminal that owns its session"
}

test_partial_strip_orca_ack_resolves_owning_terminal() {
  local home nonce sha
  nonce=ef0123456789abcd
  home=$(new_home partial-strip)
  start_holder "$home" pred-session TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_pred
  wait_ready "$home/ready" "partial-strip predecessor"
  sha=$(write_claim "$home" "$nonce")
  orca_list_json 1 term_owned pty_owned > "$home/list.json"
  install_owning_orca "$home" '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty_owned","pid":OWNER_PID}]}]}}'
  start_stripped_ack "$home" "$nonce" "$sha" TERM_PROGRAM=Orca
  wait_ready "$home/ack.ready" "partial-strip ack"
  assert_equals 0 "$(cat "$home/ack.rc")" "partial-strip ack refused: $(cat "$home/ack.out")"
  assert_equals term_owned "$(jq -r .terminal_handle "$home/data/handoff-ack-$nonce.json")" \
    "TERM_PROGRAM=Orca with no handle still names the owning terminal"
  pass "TERM_PROGRAM=Orca with the handle stripped still resolves the owning terminal"
}

test_stripped_orca_ack_refuses_unrelated_owner() {
  local home nonce sha sleeper
  nonce=f00123456789abcd
  prepare_orca_predecessor stripped-other "$nonce"
  home=$PREP_HOME
  sha=$PREP_SHA
  sleep 30 &
  sleeper=$!
  echo "$sleeper" >> "$PIDS"
  orca_list_json 1 term_other pty_other > "$home/list.json"
  install_owning_orca "$home" "{\"ok\":true,\"result\":{\"worktrees\":[{\"sessions\":[{\"sessionId\":\"pty_other\",\"pid\":$sleeper}]}]}}"
  start_stripped_ack "$home" "$nonce" "$sha"
  wait_ready "$home/ack.ready" "unrelated orca ack"
  assert_equals 1 "$(cat "$home/ack.rc")" "an unrelated Orca session must not ack: $(cat "$home/ack.out")"
  assert_contains "$(cat "$home/ack.out")" "reason=no_terminal" "the refusal is no terminal"
  assert_equals "$(cat "$home/holder.pid")" "$(cat "$home/state/.lock")" "the predecessor keeps the lock"
  assert_equals term_pred "$(sidecar_terminal "$home")" "the predecessor endpoint stays"
  pass "a stripped tool shell does not ack a terminal it does not own"
}

test_stripped_orca_ack_refuses_two_owners() {
  local home nonce sha
  nonce=f10123456789abcd
  prepare_orca_predecessor stripped-two "$nonce"
  home=$PREP_HOME
  sha=$PREP_SHA
  orca_list_json 2 term_owned pty_owned term_suite pty_suite > "$home/list.json"
  install_owning_orca "$home" '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty_owned","pid":OWNER_PID},{"sessionId":"pty_suite","pid":SUITE_PID}]}]}}'
  start_stripped_ack "$home" "$nonce" "$sha"
  wait_ready "$home/ack.ready" "two-owner orca ack"
  assert_equals 1 "$(cat "$home/ack.rc")" "two owning terminals must not ack: $(cat "$home/ack.out")"
  assert_contains "$(cat "$home/ack.out")" "reason=no_terminal" "the refusal is no terminal"
  assert_equals "$(cat "$home/holder.pid")" "$(cat "$home/state/.lock")" "the predecessor keeps the lock"
  pass "two live Orca terminals that own this process are not a handle"
}

test_stripped_orca_ack_refuses_conflicting_handle() {
  local home nonce sha
  nonce=f20123456789abcd
  prepare_orca_predecessor stripped-conflict "$nonce"
  home=$PREP_HOME
  sha=$PREP_SHA
  orca_list_json 1 term_owned pty_owned > "$home/list.json"
  install_owning_orca "$home" '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty_owned","pid":OWNER_PID}]}]}}'
  start_stripped_ack "$home" "$nonce" "$sha" ORCA_TERMINAL_HANDLE=term_other
  wait_ready "$home/ack.ready" "conflicting orca ack"
  assert_equals 1 "$(cat "$home/ack.rc")" "a conflicting leftover handle must not ack: $(cat "$home/ack.out")"
  assert_contains "$(cat "$home/ack.out")" "reason=no_terminal" "the refusal is no terminal"
  assert_equals term_pred "$(sidecar_terminal "$home")" "the predecessor endpoint stays"
  pass "a leftover handle that is not the proved terminal is refused"
}

test_stripped_orca_ack_refuses_truncated_list() {
  local home nonce sha
  nonce=f30123456789abcd
  prepare_orca_predecessor stripped-trunc "$nonce"
  home=$PREP_HOME
  sha=$PREP_SHA
  printf '%s\n' '{"ok":true,"result":{"truncated":true,"totalCount":1,"terminals":[{"handle":"term_owned","ptyId":"pty_owned","executionHostId":"local","connected":true}]}}' > "$home/list.json"
  install_owning_orca "$home" '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty_owned","pid":OWNER_PID}]}]}}'
  start_stripped_ack "$home" "$nonce" "$sha"
  wait_ready "$home/ack.ready" "truncated orca ack"
  assert_equals 1 "$(cat "$home/ack.rc")" "a truncated terminal list must not ack: $(cat "$home/ack.out")"
  assert_contains "$(cat "$home/ack.out")" "reason=no_terminal" "the refusal is no terminal"
  assert_equals "$(cat "$home/holder.pid")" "$(cat "$home/state/.lock")" "the predecessor keeps the lock"
  pass "an incomplete Orca terminal list is not a handle"
}

test_stripped_orca_ack_rolls_back_unproved_publication() {
  local mode home nonce sha guard
  nonce=f40123456789abcd
  for mode in 3 4 5 6 mismatch; do
    prepare_orca_predecessor "stripped-publication-$mode" "$nonce"
    home=$PREP_HOME
    sha=$PREP_SHA
    cp "$home/state/.lock-session" "$home/session.before"
    printf 'holder=%s\n' "$(cat "$home/holder.pid")" > "$home/state/.lease-task-a"
    cp "$home/state/.lease-task-a" "$home/lease.before"
    orca_list_json 1 term_owned pty_owned > "$home/list.json"
    install_owning_orca "$home" '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty_owned","pid":OWNER_PID}]}]}}'
    if [ "$mode" = mismatch ]; then
      printf 'backend=orca\nterminal=term_other\nworktree=%s\n' "$home" > "$home/endpoint"
      start_stripped_ack "$home" "$nonce" "$sha" FM_SESSION_ENDPOINT_META="$home/endpoint"
    else
      mv "$home/bin/orca" "$home/bin/orca-read"
      cat > "$home/bin/orca" <<'SH'
#!/usr/bin/env bash
set -eu
count=0
[ ! -f "$FM_HOME/orca.calls" ] || count=$(cat "$FM_HOME/orca.calls")
count=$((count + 1))
printf '%s\n' "$count" > "$FM_HOME/orca.calls"
if [ "$count" = "$FM_ORCA_FAIL_AT" ]; then
  printf '%s\n' "$*" > "$FM_HOME/orca.failed"
  exit 1
fi
exec "${0%/*}/orca-read" "$@"
SH
      chmod +x "$home/bin/orca"
      start_stripped_ack "$home" "$nonce" "$sha" FM_ORCA_FAIL_AT="$mode"
    fi
    wait_ready "$home/ack.ready" "$mode publication refusal"
    assert_equals 1 "$(cat "$home/ack.rc")" "$mode publication must refuse: $(cat "$home/ack.out")"
    assert_contains "$(cat "$home/ack.out")" reason=lock_refused "$mode rejects the lock transfer"
    assert_not_contains "$(cat "$home/ack.out")" event=handoff_ack "$mode must not report success"
    assert_equals term_owned "$(jq -r .terminal_handle "$home/data/handoff-ack-$nonce.json")" \
      "$mode resolved a concrete terminal before attempting publication"
    [ "$mode" = mismatch ] || [ -s "$home/orca.failed" ] || fail "$mode did not inject the CLI failure"
    assert_equals "$(cat "$home/holder.pid")" "$(cat "$home/state/.lock")" "$mode keeps predecessor ownership"
    cmp -s "$home/session.before" "$home/state/.lock-session" || fail "$mode did not restore the sidecar"
    cmp -s "$home/lease.before" "$home/state/.lease-task-a" || fail "$mode retired the predecessor lease"
    for guard in .lock.acquire .fm-lease-command.lock; do
      [ ! -e "$home/state/$guard" ] && [ ! -L "$home/state/$guard" ] || fail "$mode retained $guard"
    done
  done
  pass "unresolved or mismatched handoff publication preserves predecessor ownership and leases"
}

install_codex_process_fixture() {
  mkdir -p "$1"
  cat > "$1/codex.c" <<'C'
#include <stdlib.h>
#include <unistd.h>
#include <sys/wait.h>
#include <signal.h>
int main(void) {
  const char *body = getenv("FM_TEST_CODEX_BODY");
  if (!body || !*body) {
    const char *suite = getenv("FM_TEST_SUITE_PID");
    pid_t owner = suite ? (pid_t)atoi(suite) : getppid();
    for (int seconds = 0; seconds < 600 && kill(owner, 0) == 0; seconds++) sleep(1);
    return 0;
  }
  pid_t child = fork();
  if (child < 0) return 1;
  if (!child) {
    execl("/bin/bash", "bash", body, (char *)0);
    _exit(127);
  }
  int status;
  if (waitpid(child, &status, 0) < 0) return 1;
  return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
C
  cc "$1/codex.c" -o "$1/codex" || fail "cannot compile the daemon argv fixture"
}

test_daemon_served_codex_handoff_uses_verified_launch() {
  local fixture home mode guard limit
  fixture=$TMP_ROOT/codex-launch
  install_codex_process_fixture "$fixture"
  ln -s "$fixture/codex" "$fixture/codex-code-mode-host"
  mkdir -p "$fixture/node_modules/@openai/codex/bin" "$fixture/node_modules/@openai/codex/vendor/codex"
  ln -s "$fixture/codex" "$fixture/node_modules/@openai/codex/vendor/codex/codex"
  cat > "$fixture/node_modules/@openai/codex/bin/codex.js" <<'JS'
const fs = require("fs");
const path = require("path");
const {spawn} = require("child_process");
const home = process.env.FM_HOME;
const native = path.join(process.env.FM_CODEX_FIXTURE, "node_modules/@openai/codex/vendor/codex/codex");
const zero = process.env.FM_CODEX_CASE === "zero-sessions";
const child = spawn(zero ? "/bin/bash" : native, zero ? [home + "/tool.sh"] : ["resume", "session-B"], {
  stdio:"inherit", env:{...process.env, FM_TEST_CODEX_BODY:home + "/tool.sh"}
});
fs.writeFileSync(home + "/session-B.pid", String(child.pid) + "\n");
child.on("exit", code => { process.exitCode = code || 0; });
if (process.env.FM_CODEX_CASE === "two-sessions") {
  const other = spawn(native, ["resume", "session-C"], {
    stdio:"inherit", env:{...process.env, FM_TEST_CODEX_BODY:"", CODEX_THREAD_ID:"session-C", CODEX_SESSION_ID:"session-C"}
  });
  fs.appendFileSync(process.env.FM_TEST_PIDS, String(other.pid) + "\n");
}
JS
  for mode in success npm-direct zero-sessions two-sessions dead missing mismatch read-failure late-read-failure; do
    home=$(new_home "codex-launch-$mode")
    git init -q "$home"
    mkdir -p "$home/bin"
    printf 'orca\n' > "$home/config/backend"
    printf 'handoff\n' > "$home/handoff.md"
    printf '#!/bin/sh\nexit 1\n' > "$home/bin/quota-axi"
    chmod +x "$home/bin/quota-axi"
    cat > "$home/launch-holder.sh" <<'SH'
#!/usr/bin/env bash
export CLAUDE_CODE_SESSION_ID=launch-predecessor CLAUDE_PID=$$
bash "$ROOT/bin/fm-lock.sh" > "$FM_HOME/lock.out" 2>&1 || exit 1
printf '%s\n' "$$" > "$FM_HOME/holder.pid"
cp "$FM_HOME/state/.lock-session" "$FM_HOME/session.before"
printf 'holder=%s\n' "$$" > "$FM_HOME/state/.lease-task-a"
cp "$FM_HOME/state/.lease-task-a" "$FM_HOME/lease.before"
bash "$ROOT/bin/fm-handoff-launch.sh" --harness codex "$FM_HOME/handoff.md" > "$FM_HOME/launch.out" 2>&1 &
printf '%s\n' "$!" > "$FM_HOME/launcher.pid"
wait "$!"
printf '%s\n' "$?" > "$FM_HOME/launch.rc"
touch "$FM_HOME/launch.ready"
while kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null && [ "$SECONDS" -lt 600 ]; do sleep 1; done
SH
    cat > "$home/session-A.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$PPID" > "$FM_HOME/session-A.pid"
FM_TEST_CODEX_BODY="$FM_HOME/host.sh" "$FM_CODEX_FIXTURE/codex" app-server --listen unix:// --managed-daemon
SH
    cat > "$home/host.sh" <<'SH'
#!/usr/bin/env bash
FM_TEST_CODEX_BODY="$FM_HOME/tool.sh" "$FM_CODEX_FIXTURE/codex-code-mode-host"
SH
    cat > "$home/tool.sh" <<'SH'
#!/usr/bin/env bash
export CODEX_THREAD_ID=session-B CODEX_SESSION_ID=session-B
unset ORCA_TERMINAL_HANDLE TERM_PROGRAM CLAUDE_PID CLAUDE_CODE_SESSION_ID
touch "$FM_HOME/ack.started"
nonce=$(jq -r .nonce "$FM_HOME/state/.handoff-pending")
sha=$(jq -r .sha256 "$FM_HOME/state/.handoff-pending")
bash "$ROOT/bin/fm-handoff-ack.sh" "$nonce" "$sha" > "$FM_HOME/ack.out" 2>&1
printf '%s\n' "$?" > "$FM_HOME/ack.rc"
touch "$FM_HOME/ack.ready"
if [ "$FM_CODEX_CASE" = npm-direct ]; then
  while kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null && [ "$SECONDS" -lt 600 ]; do sleep 1; done
fi
SH
    cat > "$home/bin/orca" <<'SH'
#!/usr/bin/env bash
set -eu
case "$1 $2" in
  'agent launch')
    case "$FM_CODEX_CASE" in
      npm-direct|zero-sessions|two-sessions)
        CODEX_THREAD_ID=session-B CODEX_SESSION_ID=session-B \
          node "$FM_CODEX_FIXTURE/node_modules/@openai/codex/bin/codex.js" > "$FM_HOME/tui.out" 2>&1 &
        printf '%s\n' "$!" > "$FM_HOME/session-B-root.pid"
        printf '%s\n' "$!" >> "$FM_TEST_PIDS"
        FM_TEST_CODEX_BODY= "$FM_CODEX_FIXTURE/codex" resume session-A > "$FM_HOME/daemon.out" 2>&1 &
        printf '%s\n' "$!" > "$FM_HOME/session-A.pid"
        printf '%s\n' "$!" >> "$FM_TEST_PIDS"
        ;;
      *)
        FM_TEST_CODEX_BODY= CODEX_THREAD_ID=session-B CODEX_SESSION_ID=session-B \
          "$FM_CODEX_FIXTURE/codex" resume session-B > "$FM_HOME/tui.out" 2>&1 &
        printf '%s\n' "$!" > "$FM_HOME/session-B.pid"
        printf '%s\n' "$!" > "$FM_HOME/session-B-root.pid"
        printf '%s\n' "$!" >> "$FM_TEST_PIDS"
        FM_TEST_CODEX_BODY="$FM_HOME/session-A.sh" "$FM_CODEX_FIXTURE/codex" resume session-A \
          > "$FM_HOME/daemon.out" 2>&1 &
        printf '%s\n' "$!" >> "$FM_TEST_PIDS"
        ;;
    esac
    limit=$((SECONDS + 120))
    while [ ! -e "$FM_HOME/ack.started" ] && [ "$SECONDS" -lt "$limit" ]; do sleep 0.1; done
    [ -e "$FM_HOME/ack.started" ] || exit 1
    printf '%s\n' '{"ok":true,"result":{"outcome":{"kind":"terminal","handle":"term_B"}}}'
    ;;
  'terminal show')
    [ "${4:-}" = term_B ] || exit 91
    count=0
    [ ! -f "$FM_HOME/shows" ] || count=$(cat "$FM_HOME/shows")
    count=$((count + 1)); printf '%s\n' "$count" > "$FM_HOME/shows"
    case "$FM_CODEX_CASE:$count" in
      read-failure:2|late-read-failure:6) touch "$FM_HOME/read.failed"; exit 1 ;;
    esac
    case "$FM_CODEX_CASE" in
      missing) printf '%s\n' '{"ok":false,"error":{"code":"terminal_handle_stale"}}'; exit 1 ;;
      dead) connected=false; handle=term_B ;;
      mismatch) connected=true; handle=term_A ;;
      *) connected=true; handle=term_B ;;
    esac
    jq -n --arg handle "$handle" --arg wt "$FM_HOME" --argjson connected "$connected" \
      '{ok:true,result:{terminal:{handle:$handle,ptyId:"pty-B",incarnationId:"incarnation-B",
        worktreePath:$wt,executionHostId:"local",agentIdentity:"codex",connected:$connected,writable:$connected}}}'
    ;;
  'diagnostics memory')
    jq -n --argjson a "$(cat "$FM_HOME/session-A.pid")" --argjson b "$(cat "$FM_HOME/session-B-root.pid")" \
      '{ok:true,result:{worktrees:[{sessions:[{sessionId:"pty-A",pid:$a},{sessionId:"pty-B",pid:$b}]}]}}'
    ;;
  'terminal list')
    printf '%s\n' '{"ok":true,"result":{"truncated":false,"totalCount":2,"terminals":[{"handle":"term_A","ptyId":"pty-A","executionHostId":"local"},{"handle":"term_B","ptyId":"pty-B","executionHostId":"local"}]}}'
    ;;
  *) exit 91 ;;
esac
SH
    chmod +x "$home/bin/orca"
    env -u CODEX_THREAD_ID -u CODEX_SESSION_ID -u FM_HANDOFF_NONCE -u FM_SESSION_ENDPOINT_META \
      -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND -u TMUX_PANE -u ZELLIJ \
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_ROOT_OVERRIDE="$ROOT" FM_CONFIG_OVERRIDE="$home/config" \
      ROOT="$ROOT" FM_CODEX_FIXTURE="$fixture" FM_CODEX_CASE="$mode" FM_TEST_PIDS="$PIDS" \
      FM_HANDOFF_SUCCESSOR_TIMEOUT_SECS=600 FM_HANDOFF_CLOSE_RECORD_WAIT_SECS=0 \
      TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_pred PATH="$home/bin:$FAKEBIN:$PATH" \
      claude "$home/launch-holder.sh" &
    printf '%s\n' "$!" >> "$PIDS"
    limit=$((SECONDS + 180))
    while [ ! -e "$home/ack.ready" ] && [ ! -e "$home/launch.ready" ] && [ "$SECONDS" -lt "$limit" ]; do sleep 0.1; done
    [ -e "$home/ack.ready" ] || [ -e "$home/launch.ready" ] \
      || fail "$mode handoff stalled: $(cat "$home/ack.out" "$home/launch.out" 2>/dev/null)"
    wait_ready "$home/ack.ready" "$mode daemon-served acknowledgement"
    if [ "$mode" = success ] || [ "$mode" = npm-direct ]; then
      wait_ready "$home/launch.ready" "daemon-served launch completion"
      assert_equals 0 "$(cat "$home/launch.rc")" "daemon-served launch refused: $(cat "$home/launch.out" "$home/ack.out")"
      assert_equals "$(cat "$home/session-B.pid")" "$(cat "$home/state/.lock")" "the verified B TUI owns the lock"
      assert_equals term_B "$(sidecar_terminal "$home")" "session A is never selected"
      assert_equals session-B "$(head -n 1 "$home/state/.lock-session")" "the trusted B thread is recorded"
      [ -f "$home/state/.handoff-successor" ] || fail "the real launcher did not record completion"
      if [ "$mode" = npm-direct ]; then
        assert_equals "$(cat "$home/session-B-root.pid")" "$(ps -o ppid= -p "$(cat "$home/session-B.pid")" | tr -d '[:space:]')" \
          "the native session must be a child of the real Node npm shim"
      fi
    else
      [ ! -f "$home/ack.rc" ] || assert_equals 1 "$(cat "$home/ack.rc")" "$mode acknowledgement must refuse"
      kill -TERM "$(cat "$home/launcher.pid")" 2>/dev/null || true
      wait_ready "$home/launch.ready" "$mode launch refusal"
      assert_equals 1 "$(cat "$home/launch.rc")" "$mode launcher must refuse"
      assert_equals "$(cat "$home/holder.pid")" "$(cat "$home/state/.lock")" "$mode keeps the predecessor lock"
      cmp -s "$home/session.before" "$home/state/.lock-session" || fail "$mode changed the predecessor endpoint"
      cmp -s "$home/lease.before" "$home/state/.lease-task-a" || fail "$mode retired the predecessor lease"
      assert_absent "$home/state/.handoff-successor" "$mode must not record completion"
      case "$mode" in *read-failure) [ -e "$home/read.failed" ] || fail "$mode did not exercise the failed read" ;; esac
    fi
    for guard in .lock.acquire .fm-lease-command.lock .handoff-launch.lock; do
      [ ! -e "$home/state/$guard" ] && [ ! -L "$home/state/$guard" ] || fail "$mode retained $guard"
    done
  done
  pass "Codex handoff accepts native and npm sessions and refuses zero, multiple, dead, mismatched or unreadable sessions"
}

test_orca_discovery_respects_shared_daemon_boundary() {
  local home shape root_kind expected_target expected_rc axis out rc
  home=$(new_home daemon-boundary)
  install_codex_process_fixture "$home"
  cat > "$home/discover.sh" <<'SH'
#!/usr/bin/env bash
set -u
case "$FM_TEST_ROOT_KIND" in
  daemon) printf '%s\n' "$PPID" ;;
  ancestor) printf '%s\n' "$FM_TEST_SUITE_PID" ;;
  local) printf '%s\n' "$$" ;;
esac > "$FM_ORCA_OWNER_FILE"
. "$ROOT/bin/fm-supervisor-target-lib.sh"
"discover_supervisor_$FM_TEST_AXIS"
SH
  orca_list_json 1 term_owned pty_owned > "$home/list.json"
  install_owning_orca "$home" '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty_owned","pid":OWNER_PID}]}]}}'
  for shape in direct daemon; do
    for root_kind in daemon ancestor local; do
      expected_target=term_owned
      expected_rc=0
      if [ "$shape" = daemon ] && [ "$root_kind" != local ]; then
        expected_target=''
        expected_rc=3
      fi
      for axis in target backend; do
        rc=0
        out=$(env -u ORCA_TERMINAL_HANDLE -u TERM_PROGRAM -u TMUX_PANE -u ZELLIJ \
          -u HERDR_ENV -u HERDR_PANE_ID -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET \
          -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND \
          FM_HOME="$home" FM_BACKEND=orca ROOT="$ROOT" \
          FM_ORCA_LIST_JSON="$home/list.json" FM_ORCA_MEM_TEMPLATE="$home/memory.template" \
          FM_ORCA_OWNER_FILE="$home/owner.pid" FM_TEST_SUITE_PID="$$" \
          FM_TEST_CODEX_BODY="$home/discover.sh" FM_TEST_ROOT_KIND="$root_kind" FM_TEST_AXIS="$axis" \
          PATH="$home/bin:$FAKEBIN:$PATH" \
          "$home/codex" "$([ "$shape" = daemon ] && printf app-server || printf resume)" \
          --listen unix:// --managed-daemon) || rc=$?
        assert_equals "$expected_rc" "$rc" "$shape $root_kind $axis status"
        if [ "$axis" = backend ] && [ "$expected_rc" = 0 ]; then
          assert_equals orca "$out" "$shape $root_kind backend"
        else
          assert_equals "$expected_target" "$out" "$shape $root_kind $axis output"
        fi
      done
    done
  done
  pass "Orca discovery stops before the shared daemon but keeps local terminal ownership"
}

fm_test_run \
  test_herdr_session_records_its_pane \
  test_tmux_session_records_its_server_socket \
  test_undiscoverable_session_records_unknown \
  test_new_session_does_not_keep_the_predecessor_terminal \
  test_same_session_keeps_its_concrete_endpoint \
  test_explicit_metadata_outranks_a_live_herdr_pane \
  test_illegal_live_target_fails_publication \
  test_herdr_ack_records_the_successor_pane \
  test_ack_without_an_endpoint_refuses \
  test_stripped_orca_ack_resolves_owning_terminal \
  test_partial_strip_orca_ack_resolves_owning_terminal \
  test_stripped_orca_ack_refuses_unrelated_owner \
  test_stripped_orca_ack_refuses_two_owners \
  test_stripped_orca_ack_refuses_conflicting_handle \
  test_stripped_orca_ack_refuses_truncated_list \
  test_stripped_orca_ack_rolls_back_unproved_publication \
  test_daemon_served_codex_handoff_uses_verified_launch \
  test_orca_discovery_respects_shared_daemon_boundary
