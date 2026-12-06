#!/usr/bin/env bash
# Behavior tests for the bounded remote job queue and worker.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-remote-job)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
REMOTE_ROOT="$TMP_ROOT/remote-root"
REMOTE_HOME="$TMP_ROOT/remote-home"
ACCOUNT_HOME="$TMP_ROOT/account"
STATE_ROOT="$TMP_ROOT/remote-jobs"
RUNTIME_BIN="$TMP_ROOT/runtime-bin"
FAKE_PERL_LOG="$TMP_ROOT/perl.log"
REAL_GIT=$(command -v git)
OTHER_PID=
RECOVERY_WORKER_PID=
REPEAT_WORKER_PID=
RESTART_SUPERVISOR_PID=
LOST_TERM_PID=
REPLACEMENT_OWNER_PID=
STALL_WORKER_PID=
STALL_REPLACEMENT_PID=
STALL_JOB_GROUP=
QUIET_WORKER_PID=
SCAN_LANE_PID=
DUP_OWNER=
DUP_GROUP=
DUP_INIT_BASE_PATH=$PATH
mkdir -p "$REMOTE_ROOT/bin" "$REMOTE_HOME" "$ACCOUNT_HOME" "$RUNTIME_BIN"
# worker.pid records the serving child, not its restart supervisor, so stopping
# that pid alone leaves the supervisor to respawn - the leak
# tests/fm-remote-job-orphan-reap.test.sh pins. Stop the whole worker tree.
cleanup_remote_job_fixture() {
  [ -z "$OTHER_PID" ] || kill "$OTHER_PID" 2>/dev/null || true
  [ -z "$RECOVERY_WORKER_PID" ] || kill "$RECOVERY_WORKER_PID" 2>/dev/null || true
  [ -z "$REPEAT_WORKER_PID" ] || kill "$REPEAT_WORKER_PID" 2>/dev/null || true
  [ -z "$RESTART_SUPERVISOR_PID" ] || kill -KILL "$RESTART_SUPERVISOR_PID" 2>/dev/null || true
  [ -z "$LOST_TERM_PID" ] || kill -KILL "$LOST_TERM_PID" 2>/dev/null || true
  [ -z "$REPLACEMENT_OWNER_PID" ] || kill -KILL "$REPLACEMENT_OWNER_PID" 2>/dev/null || true
  [ -z "$QUIET_WORKER_PID" ] || kill -KILL "$QUIET_WORKER_PID" 2>/dev/null || true
  [ -z "$SCAN_LANE_PID" ] || kill -KILL "$SCAN_LANE_PID" 2>/dev/null || true
  local stall_pid
  for stall_pid in "$STALL_WORKER_PID" "$STALL_REPLACEMENT_PID"; do
    [ -n "$stall_pid" ] || continue
    kill -KILL "$stall_pid" 2>/dev/null || true
    wait "$stall_pid" 2>/dev/null || true
  done
  [ -z "$STALL_JOB_GROUP" ] || kill -KILL -- "-$STALL_JOB_GROUP" 2>/dev/null || true
  [ -z "$DUP_GROUP" ] || kill -CONT -- "-$DUP_GROUP" 2>/dev/null || true
  [ -z "$DUP_OWNER" ] || fm_remote_job_stop_worker_tree "$DUP_OWNER" || true
  if [ -f "$STATE_ROOT/worker.pid" ]; then
    fm_remote_job_stop_worker_tree "$(cat "$STATE_ROOT/worker.pid")" || true
  fi
  rm -rf -- "$TMP_ROOT"
}
trap cleanup_remote_job_fixture EXIT

cp "$ROOT/bin/fm-remote-job-lib.sh" "$ROOT/bin/fm-remote-job-worker.sh" \
  "$ROOT/bin/fm-remote-delta-read.sh" "$REMOTE_ROOT/bin/"
printf 'fixture\n' > "$REMOTE_ROOT/AGENTS.md"
cat > "$REMOTE_ROOT/bin/fm-probe-job.sh" <<'SH'
#!/bin/bash
set -u
printf 'home=%s\nroot=%s\nactive=%s\npath=%s\n' "$FM_HOME" "$FM_ROOT_OVERRIDE" "${FM_REMOTE_JOB_ACTIVE:-}" "$PATH"
printf 'args:'
printf ' <%s>' "$@"
printf '\n'
if [ -n "${TOP_SECRET:-}" ]; then printf 'secret=leaked\n'; else printf 'secret=absent\n'; fi
printf 'user=%s\nlogname=%s\n' "${USER-<unset>}" "${LOGNAME-<unset>}"
while IFS= read -r line || [ -n "$line" ]; do printf 'stdin=%s\n' "$line"; done
exit "${FM_PROBE_EXIT:-0}"
SH
cat > "$REMOTE_ROOT/bin/fm-timeout-job.sh" <<'SH'
#!/bin/bash
sleep 3
SH
cat > "$REMOTE_ROOT/bin/fm-delay-job.sh" <<'SH'
#!/bin/bash
sleep "$1"
printf 'ran\n' > "$2"
SH
cat > "$REMOTE_ROOT/bin/fm-touch-job.sh" <<'SH'
#!/bin/bash
printf 'ran\n' > "$1"
SH
cat > "$REMOTE_ROOT/bin/fm-shutdown-job.sh" <<'SH'
#!/bin/bash
trap '' HUP INT TERM
printf 'started\n' > "$1"
sleep 3
printf 'ran\n' > "$2"
SH
cat > "$REMOTE_ROOT/bin/fm-output-job.sh" <<'SH'
#!/bin/bash
set -e
head -c 1200000 < /dev/zero
head -c 1200000 < /dev/zero >&2
exit 23
SH
chmod +x "$REMOTE_ROOT/bin"/*.sh
cat > "$RUNTIME_BIN/perl" <<'SH'
#!/bin/bash
printf 'invoked\n' >> "$FM_FAKE_PERL_LOG"
exit 127
SH
chmod +x "$RUNTIME_BIN/perl"

git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" config user.email test@example.com
git -C "$REMOTE_ROOT" config user.name Test
git -C "$REMOTE_ROOT" add AGENTS.md bin
git -C "$REMOTE_ROOT" commit -qm 'remote job fixture'

# Observe the actual sleep executable boundary for the result consumer, a
# top-level command lane, and the dispatcher. Re-source the public library as
# callers may do; its own dispatcher default must not become a legacy override.
poll_cadence_case() (
  local label=$1 legacy=$2 active=$3 expected=$4 dispatch=$5 poll_dir pid='' i
  poll_dir="$TMP_ROOT/poll-$label"
  mkdir -p "$poll_dir/bin"
  cat > "$poll_dir/bin/sleep" <<'SH'
#!/bin/bash
printf '%s\n' "$1" >> "$FM_POLL_SLEEP_LOG"
exec /bin/sleep "$@"
SH
  chmod +x "$poll_dir/bin/sleep"
  trap '[ -z "$pid" ] || { kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }' EXIT
  unset FM_REMOTE_JOB_POLL_SECONDS FM_REMOTE_JOB_ACTIVE_POLL_SECONDS
  # shellcheck disable=SC2030 # The legacy override is local to this cadence fixture.
  [ -z "$legacy" ] || export FM_REMOTE_JOB_POLL_SECONDS="$legacy"
  # shellcheck disable=SC2030 # The active override is local to this cadence fixture.
  [ -z "$active" ] || export FM_REMOTE_JOB_ACTIVE_POLL_SECONDS="$active"
  # shellcheck disable=SC2030 # Each cadence fixture owns its subshell environment.
  export FM_REMOTE_JOB_STATE_ROOT="$poll_dir/state" FM_ROOT_OVERRIDE="$REMOTE_ROOT"
  # shellcheck disable=SC2030 # Each cadence fixture owns its subshell's bounds.
  export FM_REMOTE_JOB_QUEUE_TIMEOUT=60 FM_REMOTE_JOB_TIMEOUT=30
  # shellcheck disable=SC2030 # The recording executable is local to this fixture.
  export PATH="$poll_dir/bin:$PATH" FM_POLL_SLEEP_LOG="$poll_dir/sleeps"
  # shellcheck source=bin/fm-remote-job-lib.sh
  . "$ROOT/bin/fm-remote-job-lib.sh"
  # shellcheck source=bin/fm-remote-job-lib.sh
  . "$ROOT/bin/fm-remote-job-lib.sh"
  fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
    fm-delay-job.sh 0.8 "$poll_dir/ran" </dev/null >/dev/null || fail "$FM_REMOTE_JOB_ERROR"
  # Publish a real bounded result after the caller has entered its wait, without
  # a lane's own samples contaminating this consumer-only executable log.
  (
    /bin/sleep 0.8
    : > "$FM_REMOTE_JOB_JOBS/$FM_REMOTE_JOB_ID/stdout"
    : > "$FM_REMOTE_JOB_JOBS/$FM_REMOTE_JOB_ID/stderr"
    printf '0\n' > "$FM_REMOTE_JOB_JOBS/$FM_REMOTE_JOB_ID/exit"
    fm_remote_job_write_state "$FM_REMOTE_JOB_JOBS/$FM_REMOTE_JOB_ID" 'done'
  ) &
  pid=$!
  fm_remote_job_wait "$ACCOUNT_HOME" "$FM_REMOTE_JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
  wait "$pid" || fail "$label result producer failed"
  pid=''
  [ "$FM_REMOTE_JOB_EXIT" -eq 0 ] || fail "$label result consumer lost the exit status"
  grep -qx "$expected" "$FM_POLL_SLEEP_LOG" || fail "$label consumer never sampled at $expected seconds"
  [ "$(sort -u "$FM_POLL_SLEEP_LOG")" = "$expected" ] || fail "$label consumer used another cadence"

  : > "$FM_POLL_SLEEP_LOG"
  fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
    fm-delay-job.sh 0.8 "$poll_dir/ran" </dev/null >/dev/null || fail "$FM_REMOTE_JOB_ERROR"
  HOME="$ACCOUNT_HOME" "$BASH" "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --lane "$FM_REMOTE_JOB_ID" &
  pid=$!
  wait "$pid" || fail "$label command lane failed"
  pid=''
  [ -e "$poll_dir/ran" ] || fail "$label lane did not execute its command"
  [ "$(fm_remote_job_read_state "$FM_REMOTE_JOB_JOBS/$FM_REMOTE_JOB_ID")" = 'done' ] || fail "$label lane did not publish completion"
  grep -qx "$expected" "$FM_POLL_SLEEP_LOG" || fail "$label lane never sampled at $expected seconds"
  if [ "$expected" != 0.05 ]; then
    ! grep -qx 0.05 "$FM_POLL_SLEEP_LOG" || fail "$label lane still sampled at the dispatcher default"
  fi

  : > "$FM_POLL_SLEEP_LOG"
  HOME="$ACCOUNT_HOME" "$BASH" "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" > "$poll_dir/worker.log" 2>&1 &
  pid=$!
  for ((i = 0; i < 200; i++)); do
    grep -qx 1 "$FM_POLL_SLEEP_LOG" && break
    /bin/sleep 0.05
  done
  grep -qx 1 "$FM_POLL_SLEEP_LOG" || fail "$label dispatcher never reached its one-second quiet wait"
  [ "$(grep -cx "$dispatch" "$FM_POLL_SLEEP_LOG")" -eq 4 ] || fail "$label dispatcher did not limit its fast burst to four $dispatch-second waits"
  kill -TERM "$pid" || fail "$label dispatcher stopped unexpectedly"
  wait "$pid" 2>/dev/null || true
  pid=''
  pass "$label: result and command samples use $expected seconds; dispatcher uses four $dispatch-second waits then one second"
)
poll_cadence_case default '' '' 0.25 0.05 || exit 1
poll_cadence_case legacy 0.07 '' 0.07 0.07 || exit 1
poll_cadence_case active 0.07 0.12 0.12 0.07 || exit 1

DEFAULT_STATE="$TMP_ROOT/default-timeout-jobs"
DEFAULT_BOUNDS=$(
  unset FM_REMOTE_JOB_QUEUE_TIMEOUT
  unset FM_REMOTE_JOB_TIMEOUT
  # shellcheck disable=SC2030 # This source intentionally initializes subshell-only defaults.
  FM_REMOTE_JOB_STATE_ROOT="$DEFAULT_STATE"
  export FM_REMOTE_JOB_STATE_ROOT
  # shellcheck source=bin/fm-remote-job-lib.sh
  . "$ROOT/bin/fm-remote-job-lib.sh"
  fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" fm-probe-job.sh </dev/null >/dev/null
  printf '%s %s\n' \
    "$(cat "$DEFAULT_STATE/jobs/$FM_REMOTE_JOB_ID/queue_deadline")" \
    "$(cat "$DEFAULT_STATE/jobs/$FM_REMOTE_JOB_ID/timeout")"
)
read -r DEFAULT_QUEUE_DEADLINE DEFAULT_EXECUTION_TIMEOUT <<< "$DEFAULT_BOUNDS"
DEFAULT_QUEUE_REMAINING=$((DEFAULT_QUEUE_DEADLINE - $(date +%s)))
[ "$DEFAULT_QUEUE_REMAINING" -ge 350 ] || fail "the default queue bound is too short"
[ "$DEFAULT_EXECUTION_TIMEOUT" -ge 350 ] || fail "the default execution bound cannot contain a 300-second long poll"
pass "default queue and execution bounds independently cover long polls"

# shellcheck disable=SC2031 # The earlier assignment was confined to DEFAULT_BOUNDS.
export FM_REMOTE_JOB_STATE_ROOT="$STATE_ROOT"
export FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux
# shellcheck disable=SC2031 # The sourced defaults above were confined to DEFAULT_BOUNDS.
export FM_REMOTE_JOB_QUEUE_TIMEOUT=5
# shellcheck disable=SC2031 # The sourced defaults above were confined to DEFAULT_BOUNDS.
export FM_REMOTE_JOB_TIMEOUT=5
# shellcheck source=bin/fm-remote-job-lib.sh
. "$ROOT/bin/fm-remote-job-lib.sh"

# ps lstart follows the caller's locale (de_DE renders "Fr. 16 Okt. ..."),
# while lock and claim ownership records are written by one process and
# verified by others, including SSH callers with no locale. A recorded live
# owner must still verify under a checker whose locale renders lstart
# differently, or the checker declares it dead and a second worker splits the
# queue - the z590 remote job worker churn.
IDENTITY_LOCALE=
while IFS= read -r CANDIDATE; do
  [ -n "$IDENTITY_LOCALE" ] && break
  case "$CANDIDATE" in C|C.*|POSIX|en_US*) continue ;; esac
  [ "$(LC_ALL="$CANDIDATE" ps -p "$$" -o lstart= 2>/dev/null)" = "$(LC_ALL=C ps -p "$$" -o lstart= 2>/dev/null)" ] && continue
  IDENTITY_LOCALE=$CANDIDATE
done <<EOF
$(locale -a 2>/dev/null)
EOF
if [ -z "$IDENTITY_LOCALE" ]; then
  printf 'note: no installed locale renders ps lstart differently from C; locale-invariance case is inert here\n'
fi
if [ -n "$IDENTITY_LOCALE" ]; then
  RECORDED_START=$(LC_ALL="$IDENTITY_LOCALE" fm_remote_job_process_start "$$")
  CHECKED_START=$(LC_ALL=C fm_remote_job_process_start "$$")
  [ "$RECORDED_START" = "$CHECKED_START" ] \
    || fail "the process start identity changed with the caller's locale"$'\n'"  recorded under $IDENTITY_LOCALE: $RECORDED_START"$'\n'"  checked under C:               $CHECKED_START"
  IDENTITY_RECORD="$TMP_ROOT/identity-record"
  mkdir -p "$IDENTITY_RECORD"
  printf '%s\n' "$$" > "$IDENTITY_RECORD/pid"
  printf '%s\n' "$RECORDED_START" > "$IDENTITY_RECORD/start"
  LC_ALL="$IDENTITY_LOCALE" fm_remote_job_process_command "$$" > "$IDENTITY_RECORD/command"
  LC_ALL=C fm_remote_job_recorded_owner_alive "$IDENTITY_RECORD" \
    || fail "a live owner recorded under $IDENTITY_LOCALE looked dead to a C-locale checker"
  rm -rf -- "$IDENTITY_RECORD"
  pass "lock and claim owner identity stays locale-invariant ($IDENTITY_LOCALE)"
fi

LOCAL_BIN_PARENT="$ACCOUNT_HOME/.local"
LOCAL_BIN_TARGET="$TMP_ROOT/local-bin-target"
mkdir -p "$LOCAL_BIN_PARENT" "$LOCAL_BIN_TARGET"
ln -s "$LOCAL_BIN_TARGET" "$LOCAL_BIN_PARENT/bin"
fm_remote_job_compose_operator_path "$ACCOUNT_HOME" >/dev/null
case ":$FM_REMOTE_JOB_OPERATOR_PATH:" in
  *":$LOCAL_BIN_PARENT/bin:"*|*":$LOCAL_BIN_TARGET:"*) fail "the composed PATH followed a symlinked local bin" ;;
esac
rm -f "$LOCAL_BIN_PARENT/bin"
mkdir "$LOCAL_BIN_PARENT/bin"
pass "operator PATH excludes a symlinked local bin"

NVM_ROOT="$ACCOUNT_HOME/.nvm"
NVM_V20="$NVM_ROOT/versions/node/v20.18.0/bin"
NVM_V24="$NVM_ROOT/versions/node/v24.14.1/bin"
mkdir -p "$NVM_ROOT/alias" "$NVM_V20" "$NVM_V24"
printf '20\n' > "$NVM_ROOT/alias/default"
printf '#!/bin/bash\nprintf "20\\n"\n' > "$NVM_V20/node"
printf '#!/bin/bash\nprintf "24\\n"\n' > "$NVM_V24/node"
chmod +x "$NVM_V20/node" "$NVM_V24/node"
fm_remote_job_compose_operator_path "$ACCOUNT_HOME" >/dev/null
NVM_SELECTED=$(PATH="$FM_REMOTE_JOB_OPERATOR_PATH" node)
[ "$NVM_SELECTED" = 20 ] || fail "the composed PATH ignored nvm's default alias"
rm -f "$NVM_ROOT/alias/default"
fm_remote_job_compose_operator_path "$ACCOUNT_HOME" >/dev/null
NVM_SELECTED=$(PATH="$FM_REMOTE_JOB_OPERATOR_PATH" node)
[ "$NVM_SELECTED" = 24 ] || fail "the nvm fallback did not select the highest installed version"
printf 'system\n' > "$NVM_ROOT/alias/default"
fm_remote_job_compose_operator_path "$ACCOUNT_HOME" >/dev/null
case ":$FM_REMOTE_JOB_OPERATOR_PATH:" in
  *":$NVM_V20:"*|*":$NVM_V24:"*) fail "the composed PATH ignored nvm's system default" ;;
esac
printf '20\n' > "$NVM_ROOT/alias/default"
pass "operator PATH honors nvm defaults with a deterministic fallback"

NIX_PROFILE="$ACCOUNT_HOME/.nix-profile"
NIX_BIN="$TMP_ROOT/nix-profile-bin"
mkdir -p "$NIX_PROFILE" "$NIX_BIN"
ln -s "$NIX_BIN" "$NIX_PROFILE/bin"
fm_remote_job_compose_operator_path "$ACCOUNT_HOME" >/dev/null
case ":$FM_REMOTE_JOB_OPERATOR_PATH:" in
  *":$NIX_BIN:"*) ;;
  *) fail "the composed PATH omitted a resolved Nix profile bin link" ;;
esac
pass "operator PATH resolves the authorized Nix profile bin link"

# Which install of a multi-version tool a remote job resolves is decided by the
# order these directories land on PATH, so the composition has to be sorted
# rather than whatever order the filesystem returns. The fixture is created in
# a deliberately unsorted order, and the expectation is the shell's own
# pathname expansion - the mechanism the portable-PATH contract in
# tests/fm-on.test.sh reconstructs.
MISE_INSTALLS="$ACCOUNT_HOME/.local/share/mise/installs"
for TOOL_VERSION in node/26.7.0 node/8.1 node/26 bun/1.4 bun/1.3.14 python/3.12.7; do
  mkdir -p "$MISE_INSTALLS/$TOOL_VERSION/bin"
done
fm_remote_job_compose_operator_path "$ACCOUNT_HOME" >/dev/null
MISE_COMPOSED=$(printf '%s\n' "$FM_REMOTE_JOB_OPERATOR_PATH" | tr ':' '\n' | grep -F "$MISE_INSTALLS/" || true)
MISE_EXPECTED=$(printf '%s\n' "$MISE_INSTALLS"/*/*/bin)
[ "$MISE_COMPOSED" = "$MISE_EXPECTED" ] \
  || fail "the composed operator PATH did not order tool installs like the shell's own expansion"$'\n'"expected: $MISE_EXPECTED"$'\n'"actual:   $MISE_COMPOSED"
# This assertion detects the defect on bash 3.2 and 5.2, where compgen -G returns unsorted glob matches, but reads green on bash 5.3+ because glob sorting moved into the glob library so both mechanisms agree there.
rm -rf -- "$ACCOUNT_HOME/.local/share/mise"
pass "operator PATH orders discovered tool installs deterministically"

HOME="$ACCOUNT_HOME" PATH="$RUNTIME_BIN:/usr/bin:/bin:/usr/sbin:/sbin" FM_FAKE_PERL_LOG="$FAKE_PERL_LOG" \
  USER=fm-test-user LOGNAME=fm-test-login FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$STATE_ROOT" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_TIMEOUT=5 \
  "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" > "$TMP_ROOT/worker.out" 2> "$TMP_ROOT/worker.err" &
for _ in $(seq 1 100); do
  [ -f "$STATE_ROOT/worker.ready" ] && break
  sleep 0.05
done
assert_present "$STATE_ROOT/worker.ready" "the worker did not publish its readiness heartbeat"

file_mode() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %Lp "$1"
  else
    stat -c %a "$1"
  fi
}

file_inode() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %i "$1" 2>/dev/null || true
  else
    stat -c %i "$1" 2>/dev/null || true
  fi
}

printf 'first line\nsecond line\n' > "$TMP_ROOT/stdin"
# shellcheck disable=SC2016 # Literal shell-looking argv is an injection probe.
TOP_SECRET=must-not-cross fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-probe-job.sh 'two words' '$(not executed)' < "$TMP_ROOT/stdin" > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
JOB_DIR="$STATE_ROOT/jobs/$JOB_ID"
[ "$(file_mode "$JOB_DIR")" = 700 ] \
  || fail "staged job directory is not mode 0700"
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 0 ] || fail "the completed probe did not preserve exit status"
OUT=$(<"$FM_REMOTE_JOB_STDOUT")
assert_contains "$OUT" "home=$REMOTE_HOME" "the worker did not pass the staged FM_HOME"
assert_contains "$OUT" "root=$REMOTE_ROOT" "the worker did not pass the configured root"
assert_contains "$OUT" 'active=1' "the target did not execute inside the worker environment"
# shellcheck disable=SC2016 # Literal shell-looking expected output is an injection probe.
assert_contains "$OUT" 'args: <two words> <$(not executed)>' "the worker changed argv boundaries"
assert_contains "$OUT" 'stdin=first line' "the worker lost staged stdin"
assert_contains "$OUT" 'stdin=second line' "the worker lost staged stdin"
assert_contains "$OUT" 'secret=absent' "ambient environment crossed into the worker child"
assert_contains "$OUT" 'user=fm-test-user' "the worker did not pass USER to the child"
assert_contains "$OUT" 'logname=fm-test-login' "the worker did not pass LOGNAME to the child"
case "$OUT" in *"$REMOTE_ROOT/bin:$ACCOUNT_HOME/.local/bin:"*) : ;; *) fail "worker PATH omitted its fixed root and account head" ;; esac
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the completed job could not be reaped"
assert_absent "$JOB_DIR" "reap retained a completed job record"
assert_absent "$FAKE_PERL_LOG" "the worker invoked an unavailable Perl runtime"
pass "the worker preserves bounded argv and stdin in an empty environment"

# A worker without USER or LOGNAME must not invent them: the child gets neither
# variable, rather than empty strings a macOS credential lookup would misread.
# The fixture runs as its own bash process, so the job library's variables never
# enter this shell and the surrounding top-level assertions stay unaffected.
IDENTITY_DIR="$TMP_ROOT/identity-unset"
mkdir -p "$IDENTITY_DIR"
cat > "$IDENTITY_DIR/run.sh" <<'SH'
set -u
. "$ROOT/bin/fm-remote-job-lib.sh"
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" fm-probe-job.sh </dev/null >/dev/null \
  || { echo "$FM_REMOTE_JOB_ERROR" >&2; exit 1; }
HOME="$ACCOUNT_HOME" "$BASH" "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --lane "$FM_REMOTE_JOB_ID" || exit 1
fm_remote_job_wait "$ACCOUNT_HOME" "$FM_REMOTE_JOB_ID" || { echo "$FM_REMOTE_JOB_ERROR" >&2; exit 1; }
cat "$FM_REMOTE_JOB_STDOUT"
SH
IDENTITY_OUT=$(env -u USER -u LOGNAME ROOT="$ROOT" ACCOUNT_HOME="$ACCOUNT_HOME" REMOTE_ROOT="$REMOTE_ROOT" \
  REMOTE_HOME="$REMOTE_HOME" FM_REMOTE_JOB_STATE_ROOT="$IDENTITY_DIR/state" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_REMOTE_JOB_QUEUE_TIMEOUT=60 FM_REMOTE_JOB_TIMEOUT=30 "$BASH" "$IDENTITY_DIR/run.sh") \
  || fail "the identity-unset job did not complete"
assert_contains "$IDENTITY_OUT" 'user=<unset>' "the worker invented USER for the child"
assert_contains "$IDENTITY_OUT" 'logname=<unset>' "the worker invented LOGNAME for the child"
pass "the worker passes USER and LOGNAME through only when set"

ACTIVE_SIDE_EFFECT="$TMP_ROOT/active-side-effect"
FM_REMOTE_JOB_TIMEOUT=10
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-delay-job.sh 4 "$ACTIVE_SIDE_EFFECT" < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
JOB_DIR="$STATE_ROOT/jobs/$JOB_ID"
for _ in $(seq 1 100); do
  [ "$(fm_remote_job_read_state "$JOB_DIR" 2>/dev/null || true)" = running ] && break
  sleep 0.05
done
[ "$(fm_remote_job_read_state "$JOB_DIR" 2>/dev/null || true)" = running ] \
  || fail "the active-job readiness fixture did not begin running"
ACTIVE_WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
touch -t 200001010000 "$STATE_ROOT/worker.ready"
for _ in $(seq 1 40); do
  fm_remote_job_probe "$ACCOUNT_HOME" && break
  sleep 0.05
done
fm_remote_job_probe "$ACCOUNT_HOME" || fail "the active worker did not refresh its readiness heartbeat"
fm_remote_job_ensure_worker "$REMOTE_ROOT" "$ACCOUNT_HOME" || fail "$FM_REMOTE_JOB_ERROR"
[ "$(cat "$STATE_ROOT/worker.pid")" = "$ACTIVE_WORKER_PID" ] \
  || fail "ensure replaced a healthy worker during an active job"
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 0 ] || fail "the active job did not complete after the readiness probe"
assert_present "$ACTIVE_SIDE_EFFECT" "the active job was interrupted by the concurrent readiness check"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the active readiness job could not be reaped"
pass "active jobs keep the worker ready for concurrent requests"

OLD_WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
printf '\n' >> "$REMOTE_ROOT/bin/fm-remote-job-worker.sh"
fm_remote_job_ensure_worker "$REMOTE_ROOT" "$ACCOUNT_HOME" \
  || fail "$FM_REMOTE_JOB_ERROR"
NEW_WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
[ "$NEW_WORKER_PID" != "$OLD_WORKER_PID" ] || fail "ensure retained a worker running stale code"
fm_remote_job_worker_identity_matches "$REMOTE_ROOT" "$ACCOUNT_HOME" \
  || fail "the replacement worker did not publish the current code identity"
pass "ensure replaces a live worker after its code changes"

RELOCATED_ROOT="$TMP_ROOT/relocated-root"
cp -R "$REMOTE_ROOT" "$RELOCATED_ROOT"
OLD_WORKER_PID=$NEW_WORKER_PID
OLD_WORKER_PGID=$(fm_remote_job_process_pgid "$OLD_WORKER_PID") \
  || fail "the worker replacement fixture could not resolve its process group"
fm_remote_job_ensure_worker "$RELOCATED_ROOT" "$ACCOUNT_HOME" \
  || fail "$FM_REMOTE_JOB_ERROR"
NEW_WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
[ "$NEW_WORKER_PID" != "$OLD_WORKER_PID" ] || fail "ensure retained a worker bound to a different code root"
! kill -0 -- "-$OLD_WORKER_PGID" 2>/dev/null \
  || fail "ensure left the replaced worker supervisor group alive"
fm_remote_job_stage "$ACCOUNT_HOME" "$RELOCATED_ROOT" "$REMOTE_HOME" fm-probe-job.sh < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 0 ] || fail "the relocated worker rejected its configured code root"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the relocated-root probe could not be reaped"
fm_remote_job_ensure_worker "$REMOTE_ROOT" "$ACCOUNT_HOME" || fail "$FM_REMOTE_JOB_ERROR"
NEW_WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
pass "worker identity binds the canonical configured code root"

CRASHED_WORKER_PID=$NEW_WORKER_PID
kill -KILL "$CRASHED_WORKER_PID"
wait "$CRASHED_WORKER_PID" 2>/dev/null || true
assert_present "$STATE_ROOT/worker.lock" "an unclean exit did not retain the worker ownership lock"
sleep 20 &
OTHER_PID=$!
printf '%s\n' "$OTHER_PID" > "$STATE_ROOT/worker.pid"
printf '%s\n' "$OTHER_PID" > "$STATE_ROOT/worker.lock/pid"
touch -t 200001010000 "$STATE_ROOT/worker.ready" "$STATE_ROOT/worker.lock"
fm_remote_job_ensure_worker "$REMOTE_ROOT" "$ACCOUNT_HOME" \
  || fail "$FM_REMOTE_JOB_ERROR"
kill -0 "$OTHER_PID" 2>/dev/null || fail "stale worker state caused an unrelated process to be signaled"
NEW_WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
[ "$NEW_WORKER_PID" != "$OTHER_PID" ] || fail "the replacement adopted an unrelated persisted pid"
fm_remote_job_worker_identity_matches "$REMOTE_ROOT" "$ACCOUNT_HOME" \
  || fail "stale ownership recovery did not start the current worker"
kill "$OTHER_PID" 2>/dev/null || true
wait "$OTHER_PID" 2>/dev/null || true
OTHER_PID=
pass "stale ownership is reclaimed without signaling a reused pid"

FM_REMOTE_JOB_TIMEOUT=1
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" fm-timeout-job.sh < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 124 ] || fail "the worker did not terminate an over-time job"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the timed-out job could not be reaped"
pass "the worker enforces the job timeout and publishes its result"

QUEUED_SIDE_EFFECT="$TMP_ROOT/queued-side-effect"
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" fm-timeout-job.sh < /dev/null > /dev/null
FIRST_JOB_ID=$FM_REMOTE_JOB_ID
FIRST_JOB_DIR="$STATE_ROOT/jobs/$FIRST_JOB_ID"
for _ in $(seq 1 100); do
  [ "$(fm_remote_job_read_state "$FIRST_JOB_DIR" 2>/dev/null || true)" = running ] && break
  sleep 0.05
done
[ "$(fm_remote_job_read_state "$FIRST_JOB_DIR" 2>/dev/null || true)" = running ] \
  || fail "the blocking job did not begin running"
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" fm-touch-job.sh "$QUEUED_SIDE_EFFECT" < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
printf '%s\n' "$(fm_remote_job_read_deadline "$FIRST_JOB_DIR")" > "$STATE_ROOT/jobs/$JOB_ID/queue_deadline"
fm_remote_job_wait "$ACCOUNT_HOME" "$FIRST_JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 124 ] || fail "an expired queued job did not publish a timeout result"
assert_absent "$QUEUED_SIDE_EFFECT" "the worker executed a queued job after its durable deadline"
fm_remote_job_reap "$ACCOUNT_HOME" "$FIRST_JOB_ID" || fail "the blocking job could not be reaped"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the expired queued job could not be reaped"
pass "the worker expires queued jobs before they can mutate"

FIRST_DELAYED_SIDE_EFFECT="$TMP_ROOT/first-delayed-side-effect"
SECOND_DELAYED_SIDE_EFFECT="$TMP_ROOT/second-delayed-side-effect"
FM_REMOTE_JOB_QUEUE_TIMEOUT=5
FM_REMOTE_JOB_TIMEOUT=3
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-delay-job.sh 1.8 "$FIRST_DELAYED_SIDE_EFFECT" < /dev/null > /dev/null
FIRST_JOB_ID=$FM_REMOTE_JOB_ID
FIRST_JOB_DIR="$STATE_ROOT/jobs/$FIRST_JOB_ID"
for _ in $(seq 1 100); do
  [ "$(fm_remote_job_read_state "$FIRST_JOB_DIR" 2>/dev/null || true)" = running ] && break
  sleep 0.05
done
[ "$(fm_remote_job_read_state "$FIRST_JOB_DIR" 2>/dev/null || true)" = running ] \
  || fail "the first delayed job did not begin running"
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-delay-job.sh 1.8 "$SECOND_DELAYED_SIDE_EFFECT" < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
fm_remote_job_wait "$ACCOUNT_HOME" "$FIRST_JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 0 ] || fail "queue time consumed the second job's execution timeout"
assert_present "$SECOND_DELAYED_SIDE_EFFECT" "the queued job did not receive its full execution timeout"
fm_remote_job_reap "$ACCOUNT_HOME" "$FIRST_JOB_ID" || fail "the first delayed job could not be reaped"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the second delayed job could not be reaped"
pass "queued jobs receive a fresh bounded execution window"

if command -v shasum >/dev/null 2>&1; then
  EMPTY_SHA=$(: | shasum -a 256 | awk '{print $1}')
else
  EMPTY_SHA=$(: | sha256sum | awk '{print $1}')
fi
mkdir -p "$REMOTE_HOME/state"
REPLY_LOG_REL=state/parent-replies.status
PREEMPT_SIDE_EFFECT="$TMP_ROOT/preempt-side-effect"
FM_REMOTE_JOB_QUEUE_TIMEOUT=60
FM_REMOTE_JOB_TIMEOUT=40
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-remote-delta-read.sh "$REPLY_LOG_REL" 0 "$EMPTY_SHA" 30 < /dev/null > /dev/null
POLL_JOB_ID=$FM_REMOTE_JOB_ID
POLL_JOB_DIR="$STATE_ROOT/jobs/$POLL_JOB_ID"
for _ in $(seq 1 100); do
  [ "$(fm_remote_job_read_state "$POLL_JOB_DIR" 2>/dev/null || true)" = running ] && break
  sleep 0.05
done
[ "$(fm_remote_job_read_state "$POLL_JOB_DIR" 2>/dev/null || true)" = running ] \
  || fail "the long-poll job did not begin running"
PREEMPT_BEGAN=$(date +%s)
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-touch-job.sh "$PREEMPT_SIDE_EFFECT" < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
PREEMPT_ELAPSED=$(( $(date +%s) - PREEMPT_BEGAN ))
[ "$FM_REMOTE_JOB_EXIT" -eq 0 ] || fail "the short command behind a long poll did not complete"
assert_present "$PREEMPT_SIDE_EFFECT" "the short command behind a long poll did not run"
[ "$PREEMPT_ELAPSED" -le 10 ] || fail "a queued short command waited a full poll window behind the long poll"
fm_remote_job_wait "$ACCOUNT_HOME" "$POLL_JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq "$FM_REMOTE_JOB_PREEMPTED_EXIT" ] \
  || fail "a preempted long poll was not distinguished from an elapsed window"
[ ! -s "$FM_REMOTE_JOB_STDOUT" ] || fail "a preempted long poll published partial stdout"
[ ! -s "$FM_REMOTE_JOB_STDERR" ] || fail "a preempted long poll published partial stderr"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the short command could not be reaped"
fm_remote_job_reap "$ACCOUNT_HOME" "$POLL_JOB_ID" || fail "the preempted poll could not be reaped"
pass "a queued short command preempts a running long poll instead of waiting its window"

printf 'hello after preemption\n' > "$REMOTE_HOME/$REPLY_LOG_REL"
FM_REMOTE_JOB_TIMEOUT=10
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-remote-delta-read.sh "$REPLY_LOG_REL" 0 "$EMPTY_SHA" 5 < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 0 ] || fail "the re-armed poll after preemption did not complete"
OUT=$(<"$FM_REMOTE_JOB_STDOUT")
assert_contains "$OUT" 'status=delta' "the re-armed poll did not return a delta from the preserved cursor"
assert_contains "$OUT" 'hello after preemption' "the re-armed poll lost data appended around the preemption"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the re-armed poll could not be reaped"
rm -f -- "$REMOTE_HOME/$REPLY_LOG_REL"
pass "a poll re-armed after preemption reads the same cursor with nothing lost"

FM_REMOTE_JOB_TIMEOUT=15
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-remote-delta-read.sh "$REPLY_LOG_REL" 0 "$EMPTY_SHA" 6 < /dev/null > /dev/null
FIRST_JOB_ID=$FM_REMOTE_JOB_ID
FIRST_JOB_DIR="$STATE_ROOT/jobs/$FIRST_JOB_ID"
for _ in $(seq 1 100); do
  [ "$(fm_remote_job_read_state "$FIRST_JOB_DIR" 2>/dev/null || true)" = running ] && break
  sleep 0.05
done
[ "$(fm_remote_job_read_state "$FIRST_JOB_DIR" 2>/dev/null || true)" = running ] \
  || fail "the first sibling poll did not begin running"
POLL_PAIR_BEGAN=$(date +%s)
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-remote-delta-read.sh "$REPLY_LOG_REL" 0 "$EMPTY_SHA" 1 < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
fm_remote_job_wait "$ACCOUNT_HOME" "$FIRST_JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
POLL_PAIR_ELAPSED=$(( $(date +%s) - POLL_PAIR_BEGAN ))
[ "$FM_REMOTE_JOB_EXIT" -eq 75 ] || fail "the first sibling poll did not close its own window"
[ "$POLL_PAIR_ELAPSED" -ge 4 ] || fail "a queued sibling poll preempted a running poll"
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 75 ] || fail "the queued sibling poll did not run after the first window"
fm_remote_job_reap "$ACCOUNT_HOME" "$FIRST_JOB_ID" || fail "the first sibling poll could not be reaped"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the queued sibling poll could not be reaped"
FM_REMOTE_JOB_QUEUE_TIMEOUT=5
pass "sibling polls never preempt each other into a re-arm churn loop"

STARTED="$TMP_ROOT/shutdown-started"
SHUTDOWN_SIDE_EFFECT="$TMP_ROOT/shutdown-side-effect"
FM_REMOTE_JOB_TIMEOUT=5
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-shutdown-job.sh "$STARTED" "$SHUTDOWN_SIDE_EFFECT" < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
for _ in $(seq 1 100); do
  [ -f "$STARTED" ] && break
  sleep 0.05
done
assert_present "$STARTED" "the shutdown fixture did not begin executing"
WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
kill -TERM "$WORKER_PID"
for _ in $(seq 1 100); do
  kill -0 "$WORKER_PID" 2>/dev/null || break
  sleep 0.05
done
kill -0 "$WORKER_PID" 2>/dev/null && fail "the worker did not finish its TERM shutdown"
HOME="$ACCOUNT_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$STATE_ROOT" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_TIMEOUT=1 \
  "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" >> "$TMP_ROOT/worker.out" 2>> "$TMP_ROOT/worker.err" &
for _ in $(seq 1 100); do
  [ -f "$STATE_ROOT/worker.ready" ] && break
  sleep 0.05
done
assert_present "$STATE_ROOT/worker.ready" "the replacement worker did not become ready"
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 125 ] || fail "the interrupted job did not publish an unknown-completion result"
sleep 3
assert_absent "$SHUTDOWN_SIDE_EFFECT" "the active command mutated after worker shutdown"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the interrupted job could not be reaped"
pass "worker shutdown terminates the active command tree before replacement"

CRASH_STARTED="$TMP_ROOT/crash-started"
CRASH_SIDE_EFFECT="$TMP_ROOT/crash-side-effect"
FM_REMOTE_JOB_TIMEOUT=5
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-shutdown-job.sh "$CRASH_STARTED" "$CRASH_SIDE_EFFECT" < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
for _ in $(seq 1 100); do
  [ -f "$CRASH_STARTED" ] && break
  sleep 0.05
done
assert_present "$CRASH_STARTED" "the crash fixture did not begin executing"
CRASHED_WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
kill -KILL "$CRASHED_WORKER_PID"
for _ in $(seq 1 200); do
  RESTARTED_WORKER_PID=$(cat "$STATE_ROOT/worker.pid" 2>/dev/null || true)
  [ -n "$RESTARTED_WORKER_PID" ] && [ "$RESTARTED_WORKER_PID" != "$CRASHED_WORKER_PID" ] && break
  sleep 0.05
done
[ -n "${RESTARTED_WORKER_PID:-}" ] && [ "$RESTARTED_WORKER_PID" != "$CRASHED_WORKER_PID" ] \
  || fail "the Linux supervisor did not restart a crashed worker"
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 125 ] || fail "worker crash recovery did not publish unknown completion"
sleep 3
assert_absent "$CRASH_SIDE_EFFECT" "an orphaned command mutated after worker crash recovery"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the crash-recovered job could not be reaped"
fm_remote_job_probe "$ACCOUNT_HOME" || fail "the restarted worker did not remain ready"
pass "Linux supervision recovers crashes and stops orphaned commands"

mkdir -p "$ACCOUNT_HOME/.local/bin"
PREEXEC_STARTED="$TMP_ROOT/preexecution-started"
PREEXEC_FINISHED="$TMP_ROOT/preexecution-finished"
cat > "$ACCOUNT_HOME/.local/bin/git" <<SH
#!/bin/bash
if [ "\${3:-}" = ls-files ]; then
  printf 'started\n' > "$PREEXEC_STARTED"
  sleep 30
  printf 'finished\n' > "$PREEXEC_FINISHED"
fi
exec "$REAL_GIT" "\$@"
SH
chmod +x "$ACCOUNT_HOME/.local/bin/git"
FM_REMOTE_JOB_TIMEOUT=3
PREEXEC_BEGAN=$(date +%s)
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" fm-probe-job.sh < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
JOB_DIR="$STATE_ROOT/jobs/$JOB_ID"
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
PREEXEC_ELAPSED=$(( $(date +%s) - PREEXEC_BEGAN ))
[ "$FM_REMOTE_JOB_EXIT" -eq 124 ] || fail "the pre-execution deadline did not publish a timeout result"
assert_present "$PREEXEC_STARTED" "the pre-execution timeout fixture did not enter tracked-command validation"
assert_absent "$PREEXEC_FINISHED" "tracked-command validation continued after the job timeout"
[ "$PREEXEC_ELAPSED" -le 7 ] || fail "tracked-command validation exceeded the job timeout bound"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the pre-execution timeout leaked output readers or FIFOs"
rm -f -- "$ACCOUNT_HOME/.local/bin/git"
pass "pre-execution validation obeys the job timeout"

fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" fm-output-job.sh < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 23 ] || fail "bounded output changed the command exit status"
OUTPUT_BYTES=$(LC_ALL=C wc -c < "$FM_REMOTE_JOB_STDOUT" | tr -d ' ')
[ "$OUTPUT_BYTES" -le "$FM_REMOTE_JOB_MAX_BYTES" ] || fail "the worker retained output beyond its byte bound"
ERROR_BYTES=$(LC_ALL=C wc -c < "$FM_REMOTE_JOB_STDERR" | tr -d ' ')
[ "$ERROR_BYTES" -le "$FM_REMOTE_JOB_MAX_BYTES" ] || fail "the worker retained stderr beyond its byte bound"
fm_remote_job_reap "$ACCOUNT_HOME" "$JOB_ID" || fail "the bounded-output job could not be reaped"
pass "the worker drains bounded output without changing command results"

SIDE_EFFECT="$TMP_ROOT/side-effect"
WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
fm_remote_job_stop_worker_tree "$WORKER_PID" \
  || fail "the worker tree did not stop before the staged-record tamper"
assert_absent "$STATE_ROOT/worker.pid" "the worker did not clear its pid before the staged-record tamper"
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" fm-touch-job.sh "$SIDE_EFFECT" < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
JOB_DIR="$STATE_ROOT/jobs/$JOB_ID"
rm -f -- "$JOB_DIR/argv"
ln -s "$TMP_ROOT/not-an-argv" "$JOB_DIR/argv"
fm_remote_job_ensure_worker "$REMOTE_ROOT" "$ACCOUNT_HOME" || fail "$FM_REMOTE_JOB_ERROR"
fm_remote_job_wait "$ACCOUNT_HOME" "$JOB_ID" || fail "$FM_REMOTE_JOB_ERROR"
[ "$FM_REMOTE_JOB_EXIT" -eq 126 ] || fail "the worker accepted a symlinked argv record"
assert_absent "$SIDE_EFFECT" "the worker executed a job after its argv changed to a symlink"
pass "the worker refuses symlinked job fields before command execution"

QUARANTINE_STARTED="$TMP_ROOT/quarantine-started"
QUARANTINE_SIDE_EFFECT="$TMP_ROOT/quarantine-side-effect"
FM_REMOTE_JOB_TIMEOUT=5
fm_remote_job_stage "$ACCOUNT_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-shutdown-job.sh "$QUARANTINE_STARTED" "$QUARANTINE_SIDE_EFFECT" < /dev/null > /dev/null
JOB_ID=$FM_REMOTE_JOB_ID
JOB_DIR="$STATE_ROOT/jobs/$JOB_ID"
for _ in $(seq 1 100); do
  [ -f "$QUARANTINE_STARTED" ] && break
  sleep 0.05
done
assert_present "$QUARANTINE_STARTED" "the quarantine fixture did not begin executing"
GROUP_PID=$(cat "$JOB_DIR/.claim/group")
printf 'invalid\n' > "$JOB_DIR/.claim/group"
WORKER_PID=$(cat "$STATE_ROOT/worker.pid")
kill -TERM "$WORKER_PID"
wait "$WORKER_PID" 2>/dev/null || true
for _ in $(seq 1 100); do
  [ -f "$STATE_ROOT/worker.lock/quarantine" ] && break
  sleep 0.05
done
assert_present "$STATE_ROOT/worker.lock/quarantine" "failed shutdown released worker ownership"
fm_remote_job_probe "$ACCOUNT_HOME" && fail "quarantined worker ownership still reported ready"
set +e
HOME="$ACCOUNT_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$STATE_ROOT" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" \
  >> "$TMP_ROOT/worker.out" 2>> "$TMP_ROOT/worker.err"
REPLACEMENT_RC=$?
set -e
[ "$REPLACEMENT_RC" -ne 0 ] || fail "a replacement worker ignored quarantined ownership"
assert_present "$STATE_ROOT/worker.lock/quarantine" "a replacement removed quarantined ownership"
kill -KILL -- "-$GROUP_PID" 2>/dev/null || true
sleep 3
assert_absent "$QUARANTINE_SIDE_EFFECT" "the quarantined command mutated after explicit termination"
pass "failed shutdown quarantines ownership against replacement workers"

RECOVERY_HOME="$TMP_ROOT/recovery-account"
RECOVERY_STATE="$TMP_ROOT/recovery-jobs"
RECOVERY_JOB="$RECOVERY_STATE/jobs/job-quarantine"
mkdir -p "$RECOVERY_HOME" "$RECOVERY_STATE/jobs" "$RECOVERY_STATE/logs" \
  "$RECOVERY_STATE/worker.lock" "$RECOVERY_JOB/.claim"
chmod 700 "$RECOVERY_HOME" "$RECOVERY_STATE" "$RECOVERY_STATE/jobs" "$RECOVERY_STATE/logs" \
  "$RECOVERY_STATE/worker.lock" "$RECOVERY_JOB" "$RECOVERY_JOB/.claim"
sleep 20 &
QUARANTINED_PROCESS_PID=$!
sleep 0.01 &
QUARANTINE_OWNER_PID=$!
wait "$QUARANTINE_OWNER_PID" 2>/dev/null || true
printf '%s\n' "$QUARANTINE_OWNER_PID" > "$RECOVERY_STATE/worker.lock/pid"
printf 'stale\n' > "$RECOVERY_STATE/worker.lock/start"
printf 'stale\n' > "$RECOVERY_STATE/worker.lock/command"
printf 'active execution could not be confirmed stopped\n' > "$RECOVERY_STATE/worker.lock/quarantine"
printf 'running\n' > "$RECOVERY_JOB/state"
printf '%s\n' "$QUARANTINE_OWNER_PID" > "$RECOVERY_JOB/.claim/owner"
printf '%s\n' "$QUARANTINED_PROCESS_PID" > "$RECOVERY_JOB/.claim/supervisor"
: > "$RECOVERY_JOB/stdout"
: > "$RECOVERY_JOB/stderr"
chmod 600 "$RECOVERY_STATE/worker.lock"/* "$RECOVERY_JOB/state" "$RECOVERY_JOB/.claim"/* \
  "$RECOVERY_JOB/stdout" "$RECOVERY_JOB/stderr"
touch -t 200001010000 "$RECOVERY_STATE/worker.lock"
set +e
HOME="$RECOVERY_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$RECOVERY_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" \
  > "$TMP_ROOT/recovery-refused.out" 2> "$TMP_ROOT/recovery-refused.err"
RECOVERY_REFUSED_RC=$?
set -e
[ "$RECOVERY_REFUSED_RC" -ne 0 ] || fail "quarantine recovery ignored a recorded live process"
assert_present "$RECOVERY_STATE/worker.lock/quarantine" "a live recorded process lost quarantine protection"
printf '%s\n' "$QUARANTINED_PROCESS_PID" > "$RECOVERY_JOB/.claim/owner"
printf 'stale owner identity\n' > "$RECOVERY_JOB/.claim/owner_start"
printf 'stale supervisor identity\n' > "$RECOVERY_JOB/.claim/supervisor_start"
chmod 600 "$RECOVERY_JOB/.claim/owner" "$RECOVERY_JOB/.claim/owner_start" \
  "$RECOVERY_JOB/.claim/supervisor_start"
HOME="$RECOVERY_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$RECOVERY_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" \
  > "$TMP_ROOT/recovery-worker.out" 2> "$TMP_ROOT/recovery-worker.err" &
RECOVERY_WORKER_PID=$!
for _ in $(seq 1 300); do
  [ -f "$RECOVERY_STATE/worker.ready" ] && break
  sleep 0.05
done
assert_present "$RECOVERY_STATE/worker.ready" "a reused supervisor pid did not permit worker recovery"
assert_absent "$RECOVERY_STATE/worker.lock/quarantine" "recovered worker retained stale quarantine"
kill -0 "$QUARANTINED_PROCESS_PID" 2>/dev/null \
  || fail "worker recovery signalled a process whose supervisor identity did not match"
kill -TERM "$RECOVERY_WORKER_PID"
wait "$RECOVERY_WORKER_PID" 2>/dev/null || true
RECOVERY_WORKER_PID=
kill "$QUARANTINED_PROCESS_PID" 2>/dev/null || true
wait "$QUARANTINED_PROCESS_PID" 2>/dev/null || true
pass "quarantine recovery refuses unverifiable supervisors and ignores reused pids"

# A replacement stops a Linux worker by signalling its whole isolated group, and
# the supervisor in that group forwards a second stop signal to the same serving
# child, so the serving child is always signalled more than once. Signal a small
# bounded burst and then keep signalling until it is gone: the first signal
# starts the shutdown and every later one lands inside it, the same way the group
# signal and the forwarded signal do. A shutdown that dies part way through
# leaves its ownership lock behind holding a half-written temp file no later
# worker can clear, and every replacement then fails to report ready.
#
# The burst is bounded and the follow-up signals are paced deliberately. An
# unpaced signal loop delivers hundreds of thousands of signals per second,
# which corrupts the signalled bash's own pending-trap bookkeeping ("warning:
# run_pending_traps: bad value in trap_list[15]") and then kills it part way
# through the shutdown with SIGTERM or SIGSEGV. That reports a shutdown defect
# this worker does not have. Ten back-to-back signals still all land inside the
# shutdown's first file operation, so the repeat this pins is unchanged: with
# the default disposition restored instead of ignored, the ownership lock is
# left behind every run.
REPEAT_HOME="$TMP_ROOT/repeat-signal-account"
REPEAT_STATE="$TMP_ROOT/repeat-signal-jobs"
mkdir -p "$REPEAT_HOME"
chmod 700 "$REPEAT_HOME"
HOME="$REPEAT_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$REPEAT_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  > "$TMP_ROOT/repeat-signal.out" 2> "$TMP_ROOT/repeat-signal.err" &
REPEAT_WORKER_PID=$!
for _ in $(seq 1 300); do
  [ -f "$REPEAT_STATE/worker.ready" ] && break
  sleep 0.05
done
assert_present "$REPEAT_STATE/worker.ready" "the repeated-signal worker did not become ready"
REPEAT_DEADLINE=$((SECONDS + 30))
REPEAT_BURST=0
while [ "$REPEAT_BURST" -lt 10 ]; do
  kill -TERM "$REPEAT_WORKER_PID" 2>/dev/null || true
  REPEAT_BURST=$((REPEAT_BURST + 1))
done
while kill -0 "$REPEAT_WORKER_PID" 2>/dev/null && [ "$SECONDS" -lt "$REPEAT_DEADLINE" ]; do
  kill -TERM "$REPEAT_WORKER_PID" 2>/dev/null || true
  sleep 0.05
done
if kill -0 "$REPEAT_WORKER_PID" 2>/dev/null; then
  kill -KILL "$REPEAT_WORKER_PID" 2>/dev/null || true
  wait "$REPEAT_WORKER_PID" 2>/dev/null || true
  REPEAT_WORKER_PID=
  fail "the repeatedly signalled worker never finished its shutdown"
fi
wait "$REPEAT_WORKER_PID" 2>/dev/null || true
REPEAT_WORKER_PID=
assert_absent "$REPEAT_STATE/worker.lock" \
  "a repeatedly signalled shutdown left its ownership lock behind"
assert_absent "$REPEAT_STATE/worker.ready" \
  "a repeatedly signalled shutdown left its readiness heartbeat behind"
HOME="$REPEAT_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$REPEAT_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  >> "$TMP_ROOT/repeat-signal.out" 2>> "$TMP_ROOT/repeat-signal.err" &
REPEAT_WORKER_PID=$!
for _ in $(seq 1 600); do
  [ -f "$REPEAT_STATE/worker.ready" ] && break
  sleep 0.05
done
assert_present "$REPEAT_STATE/worker.ready" \
  "the worker after a repeatedly signalled shutdown never reported ready"
kill -TERM "$REPEAT_WORKER_PID"
wait "$REPEAT_WORKER_PID" 2>/dev/null || true
REPEAT_WORKER_PID=
pass "a repeatedly signalled shutdown still releases ownership for the next worker"

cat > "$REMOTE_ROOT/bin/fm-hold-job.sh" <<'SH'
#!/bin/bash
trap '' HUP INT TERM
printf 'started\n' > "$1"
sleep 30
printf 'ran\n' > "$2"
SH
chmod +x "$REMOTE_ROOT/bin/fm-hold-job.sh"
git -C "$REMOTE_ROOT" add bin/fm-hold-job.sh
git -C "$REMOTE_ROOT" commit -qm 'hold job'

LOST_HOME="$TMP_ROOT/lost-term-account"
LOST_STATE="$TMP_ROOT/lost-term-jobs"
mkdir -p "$LOST_HOME"
chmod 700 "$LOST_HOME"
HOME="$LOST_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$LOST_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  > "$TMP_ROOT/lost-term.out" 2> "$TMP_ROOT/lost-term.err" &
LOST_TERM_PID=$!
for _ in $(seq 1 300); do
  [ -f "$LOST_STATE/worker.ready" ] && break
  sleep 0.05
done
assert_present "$LOST_STATE/worker.ready" "the ownership-loss worker did not become ready"
assert_present "$LOST_STATE/worker.lock" "the ownership-loss worker did not publish its lock"
kill -STOP "$LOST_TERM_PID"
for _ in $(seq 1 100); do
  [ "$(ps -o state= -p "$LOST_TERM_PID" 2>/dev/null | cut -c1)" = T ] && break
  sleep 0.05
done
[ "$(ps -o state= -p "$LOST_TERM_PID" 2>/dev/null | cut -c1)" = T ] \
  || fail "the ownership-loss worker did not stop"
rm -rf -- "$LOST_STATE/worker.lock"
kill -CONT "$LOST_TERM_PID"
# The independent heartbeat may already have verified ownership before the
# lock was removed. Let that in-flight refresh expire through the public
# probe's 10-second freshness window instead of racing it with a backdated file.
for _ in $(seq 1 80); do
  ( FM_REMOTE_JOB_STATE_ROOT="$LOST_STATE"; fm_remote_job_probe "$LOST_HOME" ) || break
  sleep 0.25
done
! ( FM_REMOTE_JOB_STATE_ROOT="$LOST_STATE"; fm_remote_job_probe "$LOST_HOME" ) \
  || fail "a worker without its ownership lock kept readiness fresh"
assert_absent "$LOST_STATE/worker.lock" "the ownership lock reappeared before TERM"
kill -TERM "$LOST_TERM_PID"
for _ in $(seq 1 100); do
  kill -0 "$LOST_TERM_PID" 2>/dev/null || break
  sleep 0.05
done
if kill -0 "$LOST_TERM_PID" 2>/dev/null; then
  fail "TERM after ownership loss left the serving worker alive"
fi
wait "$LOST_TERM_PID" 2>/dev/null || true
LOST_TERM_PID=
LOST_READY_SETTLED=$(file_inode "$LOST_STATE/worker.ready")
sleep 0.3
[ "$(file_inode "$LOST_STATE/worker.ready")" = "$LOST_READY_SETTLED" ] \
  || fail "a worker that lost ownership kept replacing its heartbeat after TERM"
pass "TERM after ownership loss stops the serving worker"

HOLD_STARTED="$TMP_ROOT/hold-started"
HOLD_SIDE_EFFECT="$TMP_ROOT/hold-side-effect"
rm -f -- "$HOLD_STARTED" "$HOLD_SIDE_EFFECT"
LOST_HOME="$TMP_ROOT/lost-cleanup-account"
LOST_STATE="$TMP_ROOT/lost-cleanup-jobs"
mkdir -p "$LOST_HOME"
chmod 700 "$LOST_HOME"
HOME="$LOST_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$LOST_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  > "$TMP_ROOT/lost-cleanup.out" 2> "$TMP_ROOT/lost-cleanup.err" &
LOST_TERM_PID=$!
for _ in $(seq 1 300); do
  [ -f "$LOST_STATE/worker.ready" ] && break
  sleep 0.05
done
assert_present "$LOST_STATE/worker.ready" "the cleanup worker did not become ready"
FM_REMOTE_JOB_STATE_ROOT="$LOST_STATE" FM_REMOTE_JOB_TIMEOUT=20 \
  fm_remote_job_stage "$LOST_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-hold-job.sh "$HOLD_STARTED" "$HOLD_SIDE_EFFECT" < /dev/null > /dev/null
for _ in $(seq 1 100); do
  [ -f "$HOLD_STARTED" ] && break
  sleep 0.05
done
assert_present "$HOLD_STARTED" "the held command did not start before ownership loss"
kill -STOP "$LOST_TERM_PID"
for _ in $(seq 1 100); do
  [ "$(ps -o state= -p "$LOST_TERM_PID" 2>/dev/null | cut -c1)" = T ] && break
  sleep 0.05
done
rm -rf -- "$LOST_STATE/worker.lock"
kill -TERM "$LOST_TERM_PID"
kill -CONT "$LOST_TERM_PID"
for _ in $(seq 1 100); do
  kill -0 "$LOST_TERM_PID" 2>/dev/null || break
  sleep 0.05
done
if kill -0 "$LOST_TERM_PID" 2>/dev/null; then
  fail "TERM after ownership loss did not stop a worker with an active command"
fi
wait "$LOST_TERM_PID" 2>/dev/null || true
LOST_TERM_PID=
sleep 0.5
assert_absent "$HOLD_SIDE_EFFECT" "the active command kept running after an unowned TERM"
pass "TERM after ownership loss still stops the active command tree"

OWNER_HOME="$TMP_ROOT/replacement-owner-account"
OWNER_STATE="$TMP_ROOT/replacement-owner-jobs"
OWNER_STARTED="$TMP_ROOT/replacement-started"
OWNER_SIDE_EFFECT="$TMP_ROOT/replacement-side-effect"
mkdir -p "$OWNER_HOME"
chmod 700 "$OWNER_HOME"
HOME="$OWNER_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$OWNER_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  > "$TMP_ROOT/replacement-lost.out" 2> "$TMP_ROOT/replacement-lost.err" &
LOST_TERM_PID=$!
for _ in $(seq 1 300); do
  [ -f "$OWNER_STATE/worker.ready" ] && break
  sleep 0.05
done
assert_present "$OWNER_STATE/worker.ready" "the worker that will lose ownership did not become ready"
kill -STOP "$LOST_TERM_PID"
for _ in $(seq 1 100); do
  [ "$(ps -o state= -p "$LOST_TERM_PID" 2>/dev/null | cut -c1)" = T ] && break
  sleep 0.05
done
rm -rf -- "$OWNER_STATE/worker.lock"
HOME="$OWNER_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$OWNER_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  > "$TMP_ROOT/replacement-owner.out" 2> "$TMP_ROOT/replacement-owner.err" &
REPLACEMENT_OWNER_PID=$!
for _ in $(seq 1 300); do
  [ -f "$OWNER_STATE/worker.lock/pid" ] && [ "$(cat "$OWNER_STATE/worker.lock/pid")" = "$REPLACEMENT_OWNER_PID" ] && break
  sleep 0.05
done
[ "$(cat "$OWNER_STATE/worker.lock/pid" 2>/dev/null || true)" = "$REPLACEMENT_OWNER_PID" ] \
  || fail "the replacement worker did not take ownership"
FM_REMOTE_JOB_STATE_ROOT="$OWNER_STATE" FM_REMOTE_JOB_TIMEOUT=20 \
  fm_remote_job_stage "$OWNER_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-hold-job.sh "$OWNER_STARTED" "$OWNER_SIDE_EFFECT" < /dev/null > /dev/null
for _ in $(seq 1 100); do
  [ -f "$OWNER_STARTED" ] && break
  sleep 0.05
done
assert_present "$OWNER_STARTED" "the replacement worker's command did not start"
OWNER_JOB_SUPERVISOR=$(cat "$OWNER_STATE/jobs/$FM_REMOTE_JOB_ID/.claim/supervisor")
printf 'replacement guard\n' > "$OWNER_STATE/worker.lock/quarantine"
OWNER_QUARANTINE_INODE=$(file_inode "$OWNER_STATE/worker.lock/quarantine")
LATE_BURST=0
while [ "$LATE_BURST" -lt 10 ]; do
  kill -TERM "$LOST_TERM_PID" 2>/dev/null || true
  LATE_BURST=$((LATE_BURST + 1))
done
kill -CONT "$LOST_TERM_PID"
for _ in $(seq 1 100); do
  kill -0 "$LOST_TERM_PID" 2>/dev/null || break
  sleep 0.05
done
if kill -0 "$LOST_TERM_PID" 2>/dev/null; then
  fail "a burst of TERMs after ownership loss left the old worker alive"
fi
wait "$LOST_TERM_PID" 2>/dev/null || true
LOST_DEAD_PID=$LOST_TERM_PID
LOST_TERM_PID=
kill -TERM "$LOST_DEAD_PID" 2>/dev/null || true
kill -0 "$REPLACEMENT_OWNER_PID" 2>/dev/null \
  || fail "terminating the old worker also terminated the replacement owner"
kill -0 "$OWNER_JOB_SUPERVISOR" 2>/dev/null \
  || fail "terminating the old worker stopped the replacement owner's command"
[ "$(cat "$OWNER_STATE/worker.lock/pid" 2>/dev/null || true)" = "$REPLACEMENT_OWNER_PID" ] \
  || fail "the old worker's cleanup removed the replacement owner's lock"
[ "$(cat "$OWNER_STATE/worker.lock/quarantine" 2>/dev/null || true)" = "replacement guard" ] \
  && [ "$(file_inode "$OWNER_STATE/worker.lock/quarantine")" = "$OWNER_QUARANTINE_INODE" ] \
  || fail "the old worker's TERM rewrote or removed the replacement owner's quarantine"
rm -f -- "$OWNER_STATE/worker.lock/quarantine"
assert_absent "$OWNER_SIDE_EFFECT" "the replacement command finished during the ownership handoff"
kill -TERM "$REPLACEMENT_OWNER_PID"
for _ in $(seq 1 100); do
  kill -0 "$REPLACEMENT_OWNER_PID" 2>/dev/null || break
  sleep 0.05
done
if kill -0 "$REPLACEMENT_OWNER_PID" 2>/dev/null; then
  fail "the replacement owner did not finish its own TERM shutdown"
fi
wait "$REPLACEMENT_OWNER_PID" 2>/dev/null || true
REPLACEMENT_OWNER_PID=
assert_absent "$OWNER_STATE/worker.lock" \
  "the replacement owner's shutdown left its lock behind"
sleep 0.5
assert_absent "$OWNER_SIDE_EFFECT" \
  "the replacement owner's command kept running after its own shutdown"
pass "a lost owner terminates without stopping the replacement owner's work"

# Shutdown publishes quarantine, then stops the command, then clears quarantine.
# Steal the lock in that gap: the ousted worker must not write or clear the
# replacement's quarantine when it resumes.
STALL_HOME="$TMP_ROOT/stall-owner-account"
STALL_STATE="$TMP_ROOT/stall-owner-jobs"
STALL_STARTED="$TMP_ROOT/stall-started"
STALL_SIDE_EFFECT="$TMP_ROOT/stall-side-effect"
STALL_BIN="$TMP_ROOT/stall-bin"
STALL_HOLD="$TMP_ROOT/stall-hold"
STALL_HELD="$TMP_ROOT/stall-held"
mkdir -p "$STALL_HOME" "$STALL_BIN"
chmod 700 "$STALL_HOME"
# The stop loop gives up after a bounded number of retries, so pausing the
# worker from outside races that bound on a slow runner. This sleep holds the
# worker's own shell at its first stop-loop retry instead: that is the only
# sleep it runs while its quarantine exists. Removing the hold file (or the
# whole fixture) releases it.
cat > "$STALL_BIN/sleep" <<SH
#!/bin/sh
if [ "\$PPID" = "\$(cat '$STALL_HOLD' 2>/dev/null)" ] && [ -e '$STALL_STATE/worker.lock/quarantine' ]; then
  : > '$STALL_HELD'
  while [ -e '$STALL_HOLD' ]; do '$(command -v sleep)' 0.05; done
fi
exec '$(command -v sleep)' "\$@"
SH
chmod +x "$STALL_BIN/sleep"
# shellcheck disable=SC2031 # Cadence fixture PATH changes stayed in their subshells.
HOME="$STALL_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$STALL_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux PATH="$STALL_BIN:$PATH" \
  "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  > "$TMP_ROOT/stall-lost.out" 2> "$TMP_ROOT/stall-lost.err" &
STALL_WORKER_PID=$!
printf '%s\n' "$STALL_WORKER_PID" > "$STALL_HOLD"
STALL_DEADLINE=$((SECONDS + 30))
until [ -f "$STALL_STATE/worker.ready" ] || [ "$SECONDS" -ge "$STALL_DEADLINE" ]; do sleep 0.05; done
assert_present "$STALL_STATE/worker.ready" "the worker stalled in shutdown did not become ready"
FM_REMOTE_JOB_STATE_ROOT="$STALL_STATE" FM_REMOTE_JOB_TIMEOUT=20 \
  fm_remote_job_stage "$STALL_HOME" "$REMOTE_ROOT" "$REMOTE_HOME" \
  fm-hold-job.sh "$STALL_STARTED" "$STALL_SIDE_EFFECT" < /dev/null > /dev/null
STALL_DEADLINE=$((SECONDS + 30))
until [ -f "$STALL_STARTED" ] || [ "$SECONDS" -ge "$STALL_DEADLINE" ]; do sleep 0.05; done
assert_present "$STALL_STARTED" "the command that keeps shutdown in its stop loop did not start"
STALL_JOB="$STALL_STATE/jobs/$FM_REMOTE_JOB_ID"
# An unreadable start record keeps the worker from signalling the job's own
# command group while it still counts that group as alive, so shutdown waits in
# its stop loop until the test stops the group.
STALL_JOB_GROUP=$(cat "$STALL_JOB/.claim/group")
printf 'unconfirmed\nstart\n' > "$STALL_JOB/.claim/group_start"
kill -TERM "$STALL_WORKER_PID"
STALL_DEADLINE=$((SECONDS + 30))
until [ -f "$STALL_HELD" ] || [ "$SECONDS" -ge "$STALL_DEADLINE" ]; do sleep 0.05; done
assert_present "$STALL_HELD" "shutdown did not reach its stop loop behind its own quarantine"
assert_present "$STALL_STATE/worker.lock/quarantine" \
  "the worker held in its stop loop did not hold its own quarantine"
rm -rf -- "$STALL_STATE/worker.lock"
HOME="$STALL_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$STALL_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve \
  > "$TMP_ROOT/stall-replacement.out" 2> "$TMP_ROOT/stall-replacement.err" &
STALL_REPLACEMENT_PID=$!
STALL_DEADLINE=$((SECONDS + 30))
until [ "$(cat "$STALL_STATE/worker.lock/pid" 2>/dev/null || true)" = "$STALL_REPLACEMENT_PID" ] \
  || [ "$SECONDS" -ge "$STALL_DEADLINE" ]; do
  sleep 0.05
done
[ "$(cat "$STALL_STATE/worker.lock/pid" 2>/dev/null || true)" = "$STALL_REPLACEMENT_PID" ] \
  || fail "the replacement did not take ownership while the old worker was stopped in shutdown"
printf 'replacement guard\n' > "$STALL_STATE/worker.lock/quarantine"
STALL_QUARANTINE_INODE=$(file_inode "$STALL_STATE/worker.lock/quarantine")
# Both workers stop the job's recorded execution and then delete its records.
# A worker resumed while the other is deleting can lose a record read and exit
# before its quarantine clear, so freeze the replacement until the ousted
# worker has finished.
kill -STOP "$STALL_REPLACEMENT_PID"
STALL_DEADLINE=$((SECONDS + 30))
until [ "$(ps -o state= -p "$STALL_REPLACEMENT_PID" 2>/dev/null | cut -c1)" = T ] \
  || [ "$SECONDS" -ge "$STALL_DEADLINE" ]; do
  sleep 0.05
done
[ "$(ps -o state= -p "$STALL_REPLACEMENT_PID" 2>/dev/null | cut -c1)" = T ] \
  || fail "the replacement could not be held while the ousted worker resumed"
kill -KILL -- "-$STALL_JOB_GROUP" 2>/dev/null || true
STALL_DEADLINE=$((SECONDS + 30))
until ! kill -0 -- "-$STALL_JOB_GROUP" 2>/dev/null || [ "$SECONDS" -ge "$STALL_DEADLINE" ]; do
  sleep 0.05
done
! kill -0 -- "-$STALL_JOB_GROUP" 2>/dev/null \
  || fail "the job's command group was still alive after the test stopped it"
rm -f -- "$STALL_HOLD"
STALL_DEADLINE=$((SECONDS + 30))
until [ "$(ps -o state= -p "$STALL_WORKER_PID" 2>/dev/null | cut -c1)" = Z ] \
  || ! kill -0 "$STALL_WORKER_PID" 2>/dev/null || [ "$SECONDS" -ge "$STALL_DEADLINE" ]; do
  sleep 0.05
done
[ "$(ps -o state= -p "$STALL_WORKER_PID" 2>/dev/null | cut -c1)" = Z ] \
  || ! kill -0 "$STALL_WORKER_PID" 2>/dev/null \
  || fail "the ousted worker did not exit after shutdown resumed"
STALL_WORKER_RC=0
wait "$STALL_WORKER_PID" 2>/dev/null || STALL_WORKER_RC=$?
STALL_WORKER_PID=
[ "$STALL_WORKER_RC" -eq 0 ] \
  || fail "the ousted worker did not finish shutdown through its lost-ownership exit (exit $STALL_WORKER_RC: $(cat "$TMP_ROOT/stall-lost.err"))"
kill -CONT "$STALL_REPLACEMENT_PID"
kill -0 "$STALL_REPLACEMENT_PID" 2>/dev/null \
  || fail "the ousted worker's resumed shutdown terminated the replacement"
[ "$(cat "$STALL_STATE/worker.lock/pid" 2>/dev/null || true)" = "$STALL_REPLACEMENT_PID" ] \
  || fail "the ousted worker's resumed shutdown removed the replacement lock"
[ "$(cat "$STALL_STATE/worker.lock/quarantine" 2>/dev/null || true)" = "replacement guard" ] \
  && [ "$(file_inode "$STALL_STATE/worker.lock/quarantine")" = "$STALL_QUARANTINE_INODE" ] \
  || fail "the ousted worker wrote or cleared the replacement quarantine during shutdown"
kill -TERM "$STALL_REPLACEMENT_PID"
STALL_DEADLINE=$((SECONDS + 30))
until [ "$(ps -o state= -p "$STALL_REPLACEMENT_PID" 2>/dev/null | cut -c1)" = Z ] \
  || ! kill -0 "$STALL_REPLACEMENT_PID" 2>/dev/null || [ "$SECONDS" -ge "$STALL_DEADLINE" ]; do
  sleep 0.05
done
[ "$(ps -o state= -p "$STALL_REPLACEMENT_PID" 2>/dev/null | cut -c1)" = Z ] \
  || ! kill -0 "$STALL_REPLACEMENT_PID" 2>/dev/null \
  || fail "the replacement did not finish its own TERM shutdown"
wait "$STALL_REPLACEMENT_PID" 2>/dev/null || true
STALL_REPLACEMENT_PID=
STALL_JOB_GROUP=
pass "an ousted worker in shutdown leaves the replacement quarantine untouched"

# An idle worker must not busy-poll its queue: between passes it sleeps one
# second, so its only steady cost is that sleep and the once-a-second heartbeat
# (including its lock-owner validation and state preparation) plus the periodic
# sweep, which the 2-second stage reap age pulls in to every 2 seconds.
# Every external command the worker runs by name goes through a
# counting shim, which makes the exec rate observable without privileges.
QUIET_HOME="$TMP_ROOT/quiet-account"
QUIET_STATE="$TMP_ROOT/quiet-state"
QUIET_SHIM="$TMP_ROOT/quiet-shim"
QUIET_EXEC_LOG="$TMP_ROOT/quiet-execs"
QUIET_TOUCHED="$TMP_ROOT/quiet-touched"
mkdir -p "$QUIET_HOME" "$QUIET_SHIM"
for QUIET_TOOL in sleep chmod mktemp mv rm date stat uname dirname basename wc tr tail head ps sort cat mkdir rmdir; do
  QUIET_REAL=$(PATH=/usr/bin:/bin command -v "$QUIET_TOOL") || continue
  QUIET_LOG_LINE=$QUIET_TOOL
  [ "$QUIET_TOOL" != sleep ] || QUIET_LOG_LINE='sleep $*'
  cat > "$QUIET_SHIM/$QUIET_TOOL" <<SH
#!/bin/sh
printf '%s\n' "$QUIET_LOG_LINE" >> "\$FM_TEST_EXEC_LOG"
exec $QUIET_REAL "\$@"
SH
  chmod +x "$QUIET_SHIM/$QUIET_TOOL"
done
HOME="$QUIET_HOME" PATH="$QUIET_SHIM:/usr/bin:/bin:/usr/sbin:/sbin" FM_TEST_EXEC_LOG="$QUIET_EXEC_LOG" \
  FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_STATE_ROOT="$QUIET_STATE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_STAGE_REAP_SECONDS=2 \
  "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --serve > "$TMP_ROOT/quiet-worker.out" 2> "$TMP_ROOT/quiet-worker.err" &
QUIET_WORKER_PID=$!
quiet_wait_ready() { # <state> <label>
  for _ in $(seq 1 200); do
    [ -f "$1/worker.ready" ] && break
    sleep 0.05
  done
  assert_present "$1/worker.ready" "the $2 worker did not become ready"
}
# Startup counts as activity, so measure only after the worker's first
# one-second idle sleep: a window with no sleeps can still be a slow first
# sweep that owes its fast-poll passes.
quiet_settle() {
  local deadline=$((SECONDS + 30))
  : > "$QUIET_EXEC_LOG"
  until grep -qx 'sleep 1' "$QUIET_EXEC_LOG"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "an idle worker never entered its one-second idle wait"
    sleep 0.1
  done
  : > "$QUIET_EXEC_LOG"
}
quiet_measure() { # <label> <max-sleeps>
  local execs sleeps
  sleep 4
  execs=$(wc -l < "$QUIET_EXEC_LOG" | tr -d ' ')
  sleeps=$(grep -c '^sleep ' "$QUIET_EXEC_LOG" || true)
  [ "$sleeps" -le "$2" ] \
    || fail "$1 kept polling with sleep ($sleeps sleeps in 4s)"
  # Allow the independent heartbeat's bounded ownership checks as well as
  # sweeps at either edge of the window; the sleep limit still rejects fast
  # queue polling independently of this external-command budget.
  [ "$execs" -le 120 ] \
    || fail "$1 ran $execs commands in 4s; expected only heartbeats and sweeps"$'\n'"$(sort "$QUIET_EXEC_LOG" | uniq -c)"
}
# fm_remote_job_probe must keep reading an idle worker as ready: its heartbeat
# stays far inside the probe's 10-second bound across several idle waits.
quiet_heartbeat_stays_fresh() { # <state> <account-home> <label>
  local deadline=$((SECONDS + 5)) mtime age
  while [ "$SECONDS" -lt "$deadline" ]; do
    ( FM_REMOTE_JOB_STATE_ROOT="$1"; fm_remote_job_probe "$2" ) \
      || fail "the probe read the live $3 worker as unready"
    mtime=$(fm_remote_job_path_mtime "$1/worker.ready") || fail "the $3 worker heartbeat vanished"
    age=$(( $(date +%s) - mtime ))
    [ "$age" -le 3 ] || fail "the $3 worker heartbeat went ${age}s stale"
    sleep 0.5
  done
}
quiet_stage_completes() { # <state> <account-home> <touched> <label>
  local began=$SECONDS elapsed
  (
    FM_REMOTE_JOB_STATE_ROOT="$1"
    FM_REMOTE_JOB_QUEUE_TIMEOUT=60
    FM_REMOTE_JOB_TIMEOUT=30
    fm_remote_job_stage "$2" "$REMOTE_ROOT" "$REMOTE_HOME" fm-touch-job.sh "$3" \
      < /dev/null > /dev/null || exit 1
    fm_remote_job_wait "$2" "$FM_REMOTE_JOB_ID" || exit 1
    [ "$FM_REMOTE_JOB_EXIT" -eq 0 ] || exit 1
    fm_remote_job_reap "$2" "$FM_REMOTE_JOB_ID"
  ) || fail "a job staged to the $4 worker did not complete"
  elapsed=$((SECONDS - began))
  assert_present "$3" "the job staged to the $4 worker did not run"
  [ "$elapsed" -le 5 ] \
    || fail "a job staged to the $4 worker waited ${elapsed}s"
}
quiet_stop() { # <pid>
  kill -TERM "$1"
  for _ in $(seq 1 100); do
    kill -0 "$1" 2>/dev/null || break
    sleep 0.05
  done
  kill -0 "$1" 2>/dev/null && fail "TERM did not stop the idle worker"
  wait "$1" 2>/dev/null || true
}
quiet_wait_ready "$QUIET_STATE" idle-rate
quiet_settle
quiet_measure "an idle worker" 6
pass "an idle worker sleeps out a second between passes instead of busy-polling"

quiet_heartbeat_stays_fresh "$QUIET_STATE" "$QUIET_HOME" idle
pass "an idle worker keeps its readiness heartbeat fresh between passes"

# The one-second idle bound is the pickup latency: a job staged to an idle
# worker is claimed on its next pass and completes within a few seconds.
quiet_stage_completes "$QUIET_STATE" "$QUIET_HOME" "$QUIET_TOUCHED" idle
pass "an idle worker claims and publishes a staged job within a few seconds"

# Hoisting setup out of every pass must not drop the worker's own repair of the
# queue directories' 0700 modes: the periodic sweep still re-applies them with
# no staging to trigger it.
chmod 755 "$QUIET_STATE/jobs" "$QUIET_STATE/.seq-claims" "$QUIET_STATE/logs"
for _ in $(seq 1 100); do
  [ "$(file_mode "$QUIET_STATE/jobs")" = 700 ] && [ "$(file_mode "$QUIET_STATE/.seq-claims")" = 700 ] \
    && [ "$(file_mode "$QUIET_STATE/logs")" = 700 ] && break
  sleep 0.1
done
for QUIET_DIR in jobs .seq-claims logs; do
  [ "$(file_mode "$QUIET_STATE/$QUIET_DIR")" = 700 ] \
    || fail "the idle worker did not restore 0700 on its $QUIET_DIR directory"
done
quiet_stop "$QUIET_WORKER_PID"
QUIET_WORKER_PID=
pass "an idle worker still repairs queue permissions and stops promptly on TERM"

# fm_remote_job_read_state is the per-sample read of the result consumers and
# the lane preemption scan, so it is built from builtins and must keep the
# published contract: a regular non-symlink file of at most 64 bytes, one
# newline-terminated line, and a value in the published set. An unterminated
# trailing fragment inside the size bound is still tolerated, matching the
# former tail -n +2 check.
STATE_CORPUS="$TMP_ROOT/state-corpus"
mkdir -p "$STATE_CORPUS/job-x"
state_accepts() { # <expected-value> <label>
  local expected=$1 label=$2 printed outvar
  printed=$(fm_remote_job_read_state "$STATE_CORPUS/job-x" 2>/dev/null) \
    || fail "$label: a valid state record was rejected"
  [ "$printed" = "$expected" ] || fail "$label: read '$printed' instead of '$expected'"
  fm_remote_job_read_state "$STATE_CORPUS/job-x" outvar 2>/dev/null \
    || fail "$label: the result-variable read was rejected"
  [ "$outvar" = "$expected" ] || fail "$label: the result-variable read returned '$outvar'"
}
state_rejects() { # <label>
  local label=$1 outvar=untouched
  fm_remote_job_read_state "$STATE_CORPUS/job-x" > /dev/null 2>&1 \
    && fail "$label: a malformed state record was accepted"
  fm_remote_job_read_state "$STATE_CORPUS/job-x" outvar 2>/dev/null \
    && fail "$label: the result-variable read accepted a malformed record"
  [ "$outvar" = untouched ] \
    || fail "$label: a rejected read still wrote the result variable"
}
printf 'queued\n' > "$STATE_CORPUS/job-x/state"
state_accepts queued 'a queued record'
printf 'done\n' > "$STATE_CORPUS/job-x/state"
state_accepts 'done' 'a done record'
printf 'queued' > "$STATE_CORPUS/job-x/state"
state_rejects 'an unterminated record'
printf 'queued\nextra\n' > "$STATE_CORPUS/job-x/state"
state_rejects 'a two-line record'
printf 'queued\nshort-tail' > "$STATE_CORPUS/job-x/state"
state_accepts queued 'an unterminated trailing fragment'
printf 'queued\n%0200d\n' 0 > "$STATE_CORPUS/job-x/state"
state_rejects 'a record padded past the bound'
printf 'bogus\n' > "$STATE_CORPUS/job-x/state"
state_rejects 'a value outside the published set'
printf '\n' > "$STATE_CORPUS/job-x/state"
state_rejects 'a blank record'
printf 'queued\n\n' > "$STATE_CORPUS/job-x/state"
state_rejects 'a terminated empty second line'
printf 'queued\r\n' > "$STATE_CORPUS/job-x/state"
state_rejects 'a carriage-return record'
printf 'queued\n\r' > "$STATE_CORPUS/job-x/state"
state_rejects 'a carriage-return trailing fragment'
printf 'queued\n\0pad' > "$STATE_CORPUS/job-x/state"
state_rejects 'a NUL-padded record'
rm -f -- "$STATE_CORPUS/job-x/state"
state_rejects 'a missing record'
mkdir "$STATE_CORPUS/job-x/state"
state_rejects 'a directory record'
rmdir "$STATE_CORPUS/job-x/state"
printf 'queued\n' > "$STATE_CORPUS/state-target"
ln -s ../state-target "$STATE_CORPUS/job-x/state"
state_rejects 'a symlinked record'
rm -f -- "$STATE_CORPUS/job-x/state" "$STATE_CORPUS/state-target"
pass "the fork-free state read keeps every malformed-record rejection"

# The record bounds are bytes, not characters: in a UTF-8 locale a multibyte
# tail that fits the character count but busts the byte bound still rejects.
UTF8_LOCALE=
for CANDIDATE in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
  if locale -a 2>/dev/null | grep -qx "$CANDIDATE"; then UTF8_LOCALE=$CANDIDATE; break; fi
done
[ -n "$UTF8_LOCALE" ] || fail "no UTF-8 locale is available for the byte-bound checks"
perl -e 'print "queued\n", "\xc3\xa9" x 30' > "$STATE_CORPUS/job-x/state"
( LC_ALL="$UTF8_LOCALE" state_rejects 'a multibyte tail within 65 characters but past 64 bytes' ) || exit 1
printf '%s\n' "$REMOTE_HOME" > "$STATE_CORPUS/job-x/home"
( LC_ALL="$UTF8_LOCALE" fm_remote_job_read_line "$STATE_CORPUS/job-x/home" 8192 HOME_VALUE \
    || fail 'a home record within its byte bound was rejected'
  [ "$HOME_VALUE" = "$REMOTE_HOME" ] || fail "the home record read '$HOME_VALUE'" ) || exit 1
perl -e 'print $ARGV[0], "\n", "\xc3\xa9" x 4100' "$REMOTE_HOME" > "$STATE_CORPUS/job-x/home"
( if LC_ALL="$UTF8_LOCALE" fm_remote_job_read_line "$STATE_CORPUS/job-x/home" 8192 HOME_VALUE 2>/dev/null; then
    fail 'a multibyte home record past its byte bound was accepted'
  fi ) || exit 1
rm -f -- "$STATE_CORPUS/job-x/home"
pass "the builtin record reads bound bytes, not characters, in a UTF-8 locale"

# While a lane runs a preemptible long poll it scans staged queued jobs once a
# second for a same-home waiter. The field reads must not exec: the scan used
# to spend a pipeline per field per record per second, which the counting
# shims make observable. A same-home non-poll job still preempts, while a
# queued job for another home or another preemptible poll does not.
SCAN_ACCOUNT="$TMP_ROOT/scan-account"
SCAN_STATE="$TMP_ROOT/scan-state"
SCAN_HOME_B="$TMP_ROOT/scan-home-b"
SCAN_EXEC_LOG="$TMP_ROOT/scan-execs"
SCAN_CHILD_LOG="$TMP_ROOT/scan-child-execs"
mkdir -p "$SCAN_ACCOUNT" "$SCAN_HOME_B" "$SCAN_ACCOUNT/.local/bin"
# The delta-read child runs under env -i with the composed child PATH, which
# includes the account's .local/bin: a shim there counts its stat polls where
# the lane-level shims cannot see them.
cat > "$SCAN_ACCOUNT/.local/bin/stat" <<SH
#!/bin/bash
printf 'child-stat\n' >> '$SCAN_CHILD_LOG'
exec /usr/bin/stat "\$@"
SH
chmod +x "$SCAN_ACCOUNT/.local/bin/stat"
scan_stage() { # <home> <command> [args...]; echoes the staged job id
  local home=$1
  shift
  (
    FM_REMOTE_JOB_STATE_ROOT="$SCAN_STATE" FM_REMOTE_JOB_QUEUE_TIMEOUT=60 \
      FM_REMOTE_JOB_TIMEOUT=40 \
      fm_remote_job_stage "$SCAN_ACCOUNT" "$REMOTE_ROOT" "$home" "$@" \
        </dev/null >/dev/null || exit 1
    printf '%s\n' "$FM_REMOTE_JOB_ID"
  )
}
SCAN_POLL_ID=$(scan_stage "$REMOTE_HOME" \
  fm-remote-delta-read.sh "$REPLY_LOG_REL" 0 "$EMPTY_SHA" 20)
[ -n "$SCAN_POLL_ID" ] || fail "the scan fixture's long poll did not stage"
# A queued sibling poll for the running lane's own home exercises the full
# field read and must not count as a waiter; a queued command for a second
# home must be invisible to this lane's scan.
SCAN_SIBLING_ID=$(scan_stage "$REMOTE_HOME" \
  fm-remote-delta-read.sh "$REPLY_LOG_REL" 0 "$EMPTY_SHA" 3)
SCAN_OTHER_ID=$(scan_stage "$SCAN_HOME_B" fm-delay-job.sh 1 "$TMP_ROOT/other-ran")
[ -n "$SCAN_SIBLING_ID" ] && [ -n "$SCAN_OTHER_ID" ] \
  || fail "the scan fixture's queued jobs did not stage"
: > "$SCAN_EXEC_LOG"
: > "$SCAN_CHILD_LOG"
# Direct exec, not "$BASH": the production shebang is /bin/bash, so this lane
# runs on the stock macOS bash the same way the deployed worker does.
HOME="$SCAN_ACCOUNT" PATH="$QUIET_SHIM:/usr/bin:/bin:/usr/sbin:/sbin" \
  FM_TEST_EXEC_LOG="$SCAN_EXEC_LOG" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_REMOTE_JOB_STATE_ROOT="$SCAN_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --lane "$SCAN_POLL_ID" \
  > "$TMP_ROOT/scan-lane.out" 2> "$TMP_ROOT/scan-lane.err" &
SCAN_LANE_PID=$!
for _ in $(seq 1 200); do
  [ "$(fm_remote_job_read_state "$SCAN_STATE/jobs/$SCAN_POLL_ID" 2>/dev/null || true)" = running ] && break
  sleep 0.05
done
[ "$(fm_remote_job_read_state "$SCAN_STATE/jobs/$SCAN_POLL_ID" 2>/dev/null || true)" = running ] \
  || fail "the long poll did not begin running in the scan fixture"
sleep 1.5
: > "$SCAN_EXEC_LOG"
sleep 4
for SCAN_TOOL in wc tr tail; do
  SCAN_HITS=$(grep -cx "$SCAN_TOOL" "$SCAN_EXEC_LOG" || true)
  [ "$SCAN_HITS" -eq 0 ] \
    || fail "the lane scan ran $SCAN_TOOL $SCAN_HITS times in a 4-second window"
done
[ "$(grep -c '^sleep ' "$SCAN_EXEC_LOG" || true)" -gt 0 ] \
  || fail "the lane stopped sampling during the window"
[ "$(grep -cx 'child-stat' "$SCAN_CHILD_LOG" || true)" -gt 0 ] \
  || fail "the long poll stopped statting during the window"
[ "$(fm_remote_job_read_state "$SCAN_STATE/jobs/$SCAN_POLL_ID" 2>/dev/null || true)" = running ] \
  || fail "a queued job for another home preempted the running poll"
pass "the lane scan reads staged records without execs and honors home isolation"

SCAN_WAITER_ID=$(scan_stage "$REMOTE_HOME" fm-touch-job.sh "$TMP_ROOT/scan-touched")
[ -n "$SCAN_WAITER_ID" ] || fail "the same-home waiter did not stage"
for _ in $(seq 1 200); do
  [ "$(fm_remote_job_read_state "$SCAN_STATE/jobs/$SCAN_POLL_ID" 2>/dev/null || true)" = 'done' ] && break
  sleep 0.05
done
[ "$(fm_remote_job_read_state "$SCAN_STATE/jobs/$SCAN_POLL_ID" 2>/dev/null || true)" = 'done' ] \
  || fail "a same-home queued command did not preempt the running poll"
[ "$(cat "$SCAN_STATE/jobs/$SCAN_POLL_ID/exit")" -eq "$FM_REMOTE_JOB_PREEMPTED_EXIT" ] \
  || fail "the preempted poll did not publish the preemption exit"
wait "$SCAN_LANE_PID" 2>/dev/null || true
SCAN_LANE_PID=
pass "a same-home queued command still preempts the poll through the builtin scan"

# A queued poll whose argv busts the byte bound is not a valid poll, so it
# preempts like any other waiter. Its multibyte field fits the bound in
# characters, which the scan must not count in a UTF-8 locale. The earlier
# fixture's queued same-home waiter is cancelled so only this record can
# preempt.
( FM_REMOTE_JOB_STATE_ROOT="$SCAN_STATE" fm_remote_job_cancel "$SCAN_ACCOUNT" "$SCAN_WAITER_ID" ) \
  || fail "the earlier same-home waiter could not be cancelled"
SCAN_BOUND_POLL_ID=$(scan_stage "$REMOTE_HOME" \
  fm-remote-delta-read.sh "$REPLY_LOG_REL" 0 "$EMPTY_SHA" 20)
SCAN_BOUND_SIBLING_ID=$(scan_stage "$REMOTE_HOME" \
  fm-remote-delta-read.sh "$REPLY_LOG_REL" 0 "$EMPTY_SHA" 3)
[ -n "$SCAN_BOUND_POLL_ID" ] && [ -n "$SCAN_BOUND_SIBLING_ID" ] \
  || fail "the byte-bound scan fixture did not stage"
perl -e 'print "fm-remote-delta-read.sh\0", "\xc3\xa9" x 2100, "\0"' \
  > "$SCAN_STATE/jobs/$SCAN_BOUND_SIBLING_ID/argv"
HOME="$SCAN_ACCOUNT" PATH="$QUIET_SHIM:/usr/bin:/bin:/usr/sbin:/sbin" \
  FM_TEST_EXEC_LOG="$SCAN_EXEC_LOG" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_REMOTE_JOB_STATE_ROOT="$SCAN_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_MAX_BYTES=4096 LC_ALL="$UTF8_LOCALE" \
  "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" --lane "$SCAN_BOUND_POLL_ID" \
  > "$TMP_ROOT/scan-bound-lane.out" 2> "$TMP_ROOT/scan-bound-lane.err" &
SCAN_LANE_PID=$!
for _ in $(seq 1 200); do
  [ "$(fm_remote_job_read_state "$SCAN_STATE/jobs/$SCAN_BOUND_POLL_ID" 2>/dev/null || true)" = 'done' ] && break
  sleep 0.05
done
[ "$(fm_remote_job_read_state "$SCAN_STATE/jobs/$SCAN_BOUND_POLL_ID" 2>/dev/null || true)" = 'done' ] \
  || fail "a queued poll with a multibyte argv past the byte bound did not preempt"
[ "$(cat "$SCAN_STATE/jobs/$SCAN_BOUND_POLL_ID/exit")" -eq "$FM_REMOTE_JOB_PREEMPTED_EXIT" ] \
  || fail "the byte-bound preemption did not publish the preemption exit"
wait "$SCAN_LANE_PID" 2>/dev/null || true
SCAN_LANE_PID=
pass "the lane scan bounds argv in bytes, not characters, in a UTF-8 locale"

# A child that stays up for FM_REMOTE_JOB_SUPERVISOR_HEALTHY_SECONDS clears the
# consecutive-failure backoff, so a child that dies just past that threshold
# used to reset the only guard the supervisor had and restart forever. The
# fixture below is that worker: it exits non-zero after living just longer than
# the healthy window, so every restart is accounted as healthy-then-failed.
RESTART_ROOT="$TMP_ROOT/restart-root"
RESTART_HOME="$TMP_ROOT/restart-account"
RESTART_STATE="$TMP_ROOT/restart-state"
RESTART_CHILD_LOG="$TMP_ROOT/restart-children"
mkdir -p "$RESTART_ROOT/bin" "$RESTART_HOME"
cp "$ROOT/bin/fm-remote-job-lib.sh" "$RESTART_ROOT/bin/"
cp "$ROOT/bin/fm-remote-job-worker.sh" "$RESTART_ROOT/bin/fm-remote-job-supervisor-under-test.sh"
printf 'fixture\n' > "$RESTART_ROOT/AGENTS.md"
cat > "$RESTART_ROOT/bin/fm-remote-job-worker.sh" <<'SH'
#!/bin/bash
set -u
[ "${1:-}" = --serve ] || exit 2
printf '%s\n' "${BASHPID:-$$}" >> "$FM_TEST_SUPERVISOR_CHILD_LOG"
sleep "$FM_TEST_SUPERVISOR_CHILD_SECONDS"
exit "$FM_TEST_SUPERVISOR_CHILD_STATUS"
SH
chmod +x "$RESTART_ROOT/bin"/*.sh
HOME="$RESTART_HOME" FM_ROOT_OVERRIDE="$RESTART_ROOT" \
  FM_REMOTE_JOB_STATE_ROOT="$RESTART_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_SUPERVISOR_HEALTHY_SECONDS=1 FM_REMOTE_JOB_SUPERVISOR_MAX_RESTARTS=3 \
  FM_REMOTE_JOB_SUPERVISOR_MAX_BACKOFF_SECONDS=0 FM_TEST_SUPERVISOR_CHILD_LOG="$RESTART_CHILD_LOG" \
  FM_TEST_SUPERVISOR_CHILD_SECONDS=1.1 FM_TEST_SUPERVISOR_CHILD_STATUS=1 \
  "$RESTART_ROOT/bin/fm-remote-job-supervisor-under-test.sh" \
  > "$TMP_ROOT/restart-supervisor.out" 2> "$TMP_ROOT/restart-supervisor.err" &
RESTART_SUPERVISOR_PID=$!
for _ in $(seq 1 300); do
  kill -0 "$RESTART_SUPERVISOR_PID" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$RESTART_SUPERVISOR_PID" 2>/dev/null; then
  fail "workers dying just past the healthy threshold drove an unbounded restart loop"
fi
set +e
wait "$RESTART_SUPERVISOR_PID"
RESTART_SUPERVISOR_RC=$?
set -e
RESTART_SUPERVISOR_PID=
[ "$RESTART_SUPERVISOR_RC" -ne 0 ] || fail "the exhausted restart guard reported success"
[ "$(wc -l < "$RESTART_CHILD_LOG" | tr -d ' ')" -eq 3 ] \
  || fail "the restart guard did not stop at the configured maximum"
assert_grep "remote job worker exited 3 times; stopping the supervisor" "$TMP_ROOT/restart-supervisor.err" \
  "the restart guard did not explain why it stopped"
pass "barely healthy worker failures remain bounded by the restart guard"

# A live lock owner is never duplicated. On a loaded host the owner's heartbeat
# can age past the probe's bound while the owner still holds the lock and
# serves, and the start path used to read that as a dead worker and launch
# another restart supervisor beside it. Stopping the owner's whole group freezes
# every writer the way a starved host does without ending the lock owner. The
# fixture runs from its own root so its processes are distinguishable from the
# other workers this file started.
DUP_ROOT="$TMP_ROOT/dup-root"
DUP_HOME="$TMP_ROOT/dup-account"
DUP_STATE="$TMP_ROOT/dup-state"
cp -R "$REMOTE_ROOT" "$DUP_ROOT"
mkdir -p "$DUP_HOME"
dup_lib() { # <command> [args...]; runs a library call against the fixture state
  (
    FM_REMOTE_JOB_STATE_ROOT="$DUP_STATE"
    "$@"
  )
}
dup_wait_fresh() { # <label>
  for _ in $(seq 1 100); do
    dup_lib fm_remote_job_probe "$DUP_HOME" && return 0
    sleep 0.05
  done
  fail "$1"
}
dup_worker_groups() {
  ps -eo pgid=,command= 2>/dev/null \
    | awk -v worker="$DUP_ROOT/bin/fm-remote-job-worker.sh" '$3 == worker { print $1 }' | sort -u
}
# Pause the real worker at a publication rename after it has published lock
# ownership: its code identity rename, or its public PID rename after the
# identity. A concurrent start must accept that owner even when its identity is
# unpublished or worker.pid and worker.identity are absent or still contain an
# unclean predecessor's PID and stale code identity.
DUP_INIT_SHIM="$TMP_ROOT/dup-init-shim"
DUP_INIT_GATE="$TMP_ROOT/dup-init-gate"
DUP_INIT_REAL_MV=$(command -v mv)
mkdir -p "$DUP_INIT_SHIM" "$DUP_INIT_GATE"
cat > "$DUP_INIT_SHIM/mv" <<'SH'
#!/bin/bash
for destination; do :; done
if [ "$destination" = "$FM_TEST_INIT_STATE/$FM_TEST_INIT_TARGET" ]; then
  : > "$FM_TEST_INIT_GATE/blocked"
  deadline=$((SECONDS + ${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}))
  while [ ! -f "$FM_TEST_INIT_GATE/release" ]; do
    [ "$SECONDS" -lt "$deadline" ] || exit 1
    /bin/sleep 0.05
  done
fi
exec "$FM_TEST_INIT_REAL_MV" "$@"
SH
chmod +x "$DUP_INIT_SHIM/mv"
dup_initialization_case() { # <public-pid-state> [barrier-file]
  local public_pid_state=$1 barrier=${2:-worker.pid} repaired groups
  rm -f -- "$DUP_INIT_GATE/blocked" "$DUP_INIT_GATE/release"
  dup_lib fm_remote_job_prepare_state "$DUP_HOME" || fail "cannot prepare initialization fixture"
  if [ "$public_pid_state" = stale ]; then
    printf '%s\n' "$$" > "$DUP_STATE/worker.pid"
    printf '0:0:0\n' > "$DUP_STATE/worker.identity"
  fi
  (
    # shellcheck disable=SC2030,SC2031 # This PATH override is confined to the initializing worker fixture.
    export PATH="$DUP_INIT_SHIM:$DUP_INIT_BASE_PATH"
    export FM_TEST_INIT_STATE="$DUP_STATE" FM_TEST_INIT_GATE="$DUP_INIT_GATE" FM_TEST_INIT_TARGET="$barrier"
    export FM_TEST_INIT_REAL_MV="$DUP_INIT_REAL_MV"
    dup_lib fm_remote_job_start_linux_worker "$DUP_ROOT" "$DUP_HOME"
  ) || fail "the initializing fixture worker did not start"
  for _ in $(seq 1 200); do
    [ -f "$DUP_INIT_GATE/blocked" ] && break
    sleep 0.05
  done
  assert_present "$DUP_INIT_GATE/blocked" "the worker did not reach the $barrier publication barrier"
  DUP_OWNER=$(cat "$DUP_STATE/worker.lock/pid")
  DUP_GROUP=$(fm_remote_job_process_pgid "$DUP_OWNER") \
    || fail "cannot resolve the initializing owner's group"
  dup_lib fm_remote_job_lock_owner_matches_process "$DUP_HOME" \
    || fail "the initializing fixture lacks verified live ownership"
  if [ "$barrier" = worker.identity ]; then
    assert_absent "$DUP_STATE/worker.identity" "the initializing fixture already published its code identity"
  else
    dup_lib fm_remote_job_worker_identity_matches "$DUP_ROOT" "$DUP_HOME" \
      || fail "the initializing fixture has not published its code identity"
  fi
  assert_absent "$DUP_STATE/worker.ready" "the initializing fixture published readiness before its PID"
  if [ "$public_pid_state" = stale ]; then
    [ "$(cat "$DUP_STATE/worker.pid")" = "$$" ] || fail "the stale public PID was already replaced"
  else
    assert_absent "$DUP_STATE/worker.pid" "the initializing fixture already published its PID"
  fi
  repaired=$(
    FM_REMOTE_JOB_STATE_ROOT="$DUP_STATE"
    FM_REMOTE_JOB_REPAIRED=0
    fm_remote_job_start_linux_worker "$DUP_ROOT" "$DUP_HOME" || exit 1
    printf '%s\n' "$FM_REMOTE_JOB_REPAIRED"
  ) || fail "the start path refused the initializing owner before $barrier publication"
  groups=$(dup_worker_groups)
  [ "$repaired" = 0 ] || fail "the start path stopped or duplicated the owner before $barrier publication"
  [ "$groups" = "$DUP_GROUP" ] || fail "another worker group runs beside the initializing owner"
  : > "$DUP_INIT_GATE/release"
  dup_wait_fresh "the initializing owner did not become ready after $barrier publication"
  [ "$(cat "$DUP_STATE/worker.pid")" = "$DUP_OWNER" ] \
    || fail "the initializing owner was replaced instead of publishing its PID"
  dup_lib fm_remote_job_worker_identity_matches "$DUP_ROOT" "$DUP_HOME" \
    || fail "the initializing owner did not publish its code identity"
  fm_remote_job_stop_worker_tree "$DUP_OWNER" || fail "the initializing fixture worker did not stop"
  DUP_OWNER=
  DUP_GROUP=
  if [ "$barrier" = worker.identity ]; then
    pass "a live lock owner is neither stopped nor duplicated before it publishes its code identity over $public_pid_state predecessor state"
  else
    pass "a live lock owner is never duplicated before $public_pid_state public PID publication"
  fi
}
dup_initialization_case absent
dup_initialization_case stale
dup_initialization_case absent worker.identity
dup_initialization_case stale worker.identity

dup_lib fm_remote_job_start_linux_worker "$DUP_ROOT" "$DUP_HOME" \
  || fail "the duplicate-owner fixture worker did not start"
for _ in $(seq 1 200); do
  [ -f "$DUP_STATE/worker.ready" ] && [ -f "$DUP_STATE/worker.pid" ] && break
  sleep 0.05
done
assert_present "$DUP_STATE/worker.ready" "the duplicate-owner fixture worker did not become ready"
DUP_OWNER=$(cat "$DUP_STATE/worker.pid")
DUP_GROUP=$(fm_remote_job_process_pgid "$DUP_OWNER") \
  || fail "the duplicate-owner fixture could not resolve its worker group"
[ "$(cat "$DUP_STATE/worker.lock/pid")" = "$DUP_OWNER" ] \
  || fail "the duplicate-owner fixture worker does not hold the ownership lock"
kill -STOP -- "-$DUP_GROUP"
sleep 0.2
touch -t 200001010000 "$DUP_STATE/worker.ready"
! dup_lib fm_remote_job_probe "$DUP_HOME" \
  || fail "the frozen owner's aged heartbeat still read as ready"
DUP_REPAIRED=$(
  FM_REMOTE_JOB_STATE_ROOT="$DUP_STATE"
  FM_REMOTE_JOB_REPAIRED=0
  fm_remote_job_start_linux_worker "$DUP_ROOT" "$DUP_HOME" > /dev/null 2>&1 || exit 1
  printf '%s\n' "$FM_REMOTE_JOB_REPAIRED"
) || fail "the start path refused a live lock owner with an aged heartbeat"
DUP_GROUPS=$(dup_worker_groups)
kill -CONT -- "-$DUP_GROUP"
[ "$DUP_REPAIRED" = 0 ] \
  || fail "the start path launched a second supervisor beside a live lock owner with an aged heartbeat"
[ "$DUP_GROUPS" = "$DUP_GROUP" ] \
  || fail "a second worker group runs beside the live lock owner: $(printf '%s' "$DUP_GROUPS" | tr '\n' ' ')"
dup_wait_fresh "the resumed owner did not refresh its heartbeat"
[ "$(cat "$DUP_STATE/worker.lock/pid")" = "$DUP_OWNER" ] \
  || fail "the live lock owner lost ownership after an aged heartbeat"
pass "a live lock owner with an aged heartbeat is never duplicated"


# A heartbeat refreshes only the readiness it opened or recreated, so a refresh
# delayed past a loss of ownership cannot keep a replacement owner's readiness
# fresh. Replacing the published object stands in for that replacement; the
# heartbeat then recreates a removed ready file and keeps that one fresh.
if [ -d /proc/self/fd ]; then
  printf 'replacement\n' > "$DUP_STATE/.ready.replacement"
  touch -t 200001010000 "$DUP_STATE/.ready.replacement"
  mv -f -- "$DUP_STATE/.ready.replacement" "$DUP_STATE/worker.ready"
  DUP_REPLACED_MTIME=$(fm_remote_job_path_mtime "$DUP_STATE/worker.ready")
  sleep 2.5
  [ "$(fm_remote_job_path_mtime "$DUP_STATE/worker.ready")" = "$DUP_REPLACED_MTIME" ] \
    || fail "the heartbeat refreshed a ready file it did not open or recreate"
  rm -f -- "$DUP_STATE/worker.ready"
  dup_wait_fresh "the heartbeat did not recreate a removed ready file"
  [ "$(cat "$DUP_STATE/worker.ready")" = "$DUP_OWNER" ] \
    || fail "the recreated ready file does not name the serving process"
  sleep 2.5
  dup_wait_fresh "the heartbeat did not keep refreshing the ready file it recreated"
  pass "the readiness heartbeat refreshes only the ready file it opened or recreated"
fi
fm_remote_job_stop_worker_tree "$DUP_OWNER" || fail "the duplicate-owner fixture worker did not stop"
DUP_OWNER=
DUP_GROUP=

echo "ALL TESTS PASSED"
