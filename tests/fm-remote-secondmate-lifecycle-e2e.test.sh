#!/usr/bin/env bash
# Full remote secondmate lifecycle over the deterministic generic SSH boundary.
# Pass --watcher-only to exercise recovery without unrelated lifecycle cases.
set -u
WATCHER_ONLY=0
SPAWN_RECOVERY_ONLY=0
CLEANUP_ONLY=0
case "${1:-}" in
  --cleanup-only) CLEANUP_ONLY=1 ;;
  --watcher-only) WATCHER_ONLY=1 ;;
  --spawn-recovery-only) WATCHER_ONLY=1; SPAWN_RECOVERY_ONLY=1 ;;
  '') ;;
  *) printf 'usage: %s [--watcher-only|--spawn-recovery-only|--cleanup-only]\n' "$0" >&2; exit 2 ;;
esac

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/remote-herdr-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/remote-herdr-fixture.sh"
# shellcheck source=tests/herdr-client-pair-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/herdr-client-pair-fixture.sh"
# shellcheck source=tests/rex-fake-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/rex-fake-fixture.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-remote-secondmate-e2e)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
PARENT="$TMP_ROOT/parent"
REMOTE_ROOT="$TMP_ROOT/remote-root"
REMOTE_HOME="$TMP_ROOT/remote-home"
LOCAL_HOME="$TMP_ROOT/local-home"
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fake")
SSH_COUNT="$TMP_ROOT/ssh.count"
DOCTOR_LOG="$TMP_ROOT/doctor.log"
HERDR_STATE="$TMP_ROOT/remote-herdr.state"
HERDR_LOG="$TMP_ROOT/remote-herdr.log"
REX_FAKE="$TMP_ROOT/remote-rex"
TMUX_LOG="$TMP_ROOT/remote-tmux.log"
TMUX_STATE="$TMP_ROOT/remote-tmux.state"
# One fixture value names the remote route's steering-inbox surface, so the
# charter render assertions and the delivery checks below cannot drift apart.
PARENT_ROUTE_INBOX="$REMOTE_HOME/state/parent-route/ios.inbox"
CLAIMS="$TMP_ROOT/claims"
mkdir -p "$PARENT/data" "$PARENT/state" "$PARENT/config" "$PARENT/projects" "$REMOTE_ROOT" "$CLAIMS"
stop_fixture_watcher() {
  local pid=$1 signal deadline member group status own_group snapshot owned alive
  local -a pids groups
  own_group=$(ps -o pgid= -p "$$" | tr -d ' ') || return 1
  pids=("$pid"); groups=("$pid")
  kill -STOP "$pid" 2>/dev/null || true
  deadline=$((SECONDS + 2))
  while :; do
    snapshot=$(ps -eo pid=,ppid=,pgid=,stat=) || return 1
    owned=$(printf '%s\n' "$snapshot" | awk -v root="$pid" '
    { parent[$1]=$2; group[$1]=$3; state[$1]=$4 }
    END {
      owned[root]=1
      do {
        changed=0
        for (p in parent) if (!owned[p] && owned[parent[p]]) { owned[p]=1; changed=1 }
      } while (changed)
      for (p in owned) if (owned[p]) print p, group[p], state[p]
    }') || return 1
    alive=''
    while read -r member group status; do
      case " ${pids[*]} " in
        *" $member "*) ;;
        *) pids+=("$member"); alive=1 ;;
      esac
      case "$status" in T*|Z*|'') ;; *) alive=1 ;; esac
      kill -STOP "$member" 2>/dev/null || true
      if [ -n "$group" ] && [ "$group" != "$own_group" ]; then
        groups+=("$group")
      fi
    done <<<"$owned"
    [ -n "$alive" ] || break
    [ "$SECONDS" -lt "$deadline" ] || return 1
  done
  for signal in TERM KILL; do
    for group in "${groups[@]}"; do
      kill -s "$signal" -- "-$group" 2>/dev/null || true
    done
    for member in "${pids[@]}"; do
      kill -s "$signal" "$member" 2>/dev/null || true
    done
    deadline=$((SECONDS + 2))
    while :; do
      snapshot=$(ps -eo pid=,pgid=,stat=) || return 1
      alive=$(printf '%s\n' "$snapshot" | awk -v pids="${pids[*]}" -v groups="${groups[*]}" '
        BEGIN {
          n=split(pids,a," "); for (i=1;i<=n;i++) p[a[i]]=1
          n=split(groups,a," "); for (i=1;i<=n;i++) g[a[i]]=1
        }
        $3 !~ /^Z/ && (p[$1] || g[$2]) { print $1 }
      ')
      [ -n "$alive" ] || break
      [ "$SECONDS" -lt "$deadline" ] || break
      sleep 0.02
    done
    [ -n "$alive" ] || break
  done
  [ -z "$alive" ] || return 1
  wait "$pid" 2>/dev/null || true
}
cleanup() {
  local status=$? log
  local worker_pid=''
  if [ "$status" -ne 0 ]; then
    for log in spawn-concurrent.out spawn-retirement.out watch-liveness.out watch-liveness.err watch-unreachable.err; do
      [ ! -f "$TMP_ROOT/$log" ] || { printf 'diagnostic: %s\n' "$log"; cat "$TMP_ROOT/$log"; }
    done
    if [ -n "${watch_pid:-}" ]; then
      printf 'diagnostic: fixture watcher pid=%s\n' "$watch_pid"
      for log in "${WATCH_STATE:-$PARENT/state}/.wake-queue" \
        "${WATCH_STATE:-$PARENT/state}/.secondmate-relaunch-ios" \
        "${WATCH_STATE:-$PARENT/state}/ios.meta" \
        "${WATCH_STATE:-$PARENT/state}/.watch.lock/"* \
        "$REMOTE_HOME/state/parent-route/"*; do
        [ ! -f "$log" ] || { printf 'diagnostic: %s\n' "$log"; cat "$log"; }
      done
      printf 'diagnostic: recent host endpoint operations\n'
      tail -60 "$HERDR_LOG" 2>/dev/null || true
    fi
  fi
  touch "$TMP_ROOT/provision.release" "$TMP_ROOT/seed.release" "$TMP_ROOT/handoff.release" \
    "$TMP_ROOT/inherit.release" "$TMP_ROOT/launch.release" "$TMP_ROOT/race-clone.release" 2>/dev/null || true
  # A watcher leg cut short by a failed assertion is still polling the root.
  if [ -n "${watch_pid:-}" ]; then
    stop_fixture_watcher "$watch_pid" || { printf 'error: fixture watcher cleanup failed\n' >&2; return 1; }
  fi
  FM_HOME="$PARENT" FM_PROCEVENT_CLAIM_ROOT="$CLAIMS" \
    "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
  if [ -f "$TMP_ROOT/remote-jobs/worker.pid" ]; then
    worker_pid=$(cat "$TMP_ROOT/remote-jobs/worker.pid")
    # The published pid is the serving child; killing it alone lets its
    # detached supervisor restart it while the fixture root is being removed.
    . "$ROOT/bin/fm-remote-job-lib.sh"
    fm_remote_job_stop_worker_tree "$worker_pid" || true
  fi
  if [ "$status" -ne 0 ] && [ -n "${FM_PRESERVE_FIXTURE_ROOT:-}" ]; then
    cp -a -- "$TMP_ROOT" "$FM_PRESERVE_FIXTURE_ROOT"
  fi
  fm_test_remove_tree "$TMP_ROOT"
}
trap cleanup EXIT

cat >"$TMP_ROOT/recovery.sh" <<'SH'
#!/usr/bin/env bash
trap '' TERM
printf '%s\n' "$$" >"$1"
while :; do sleep 1; done
SH
set -m
bash -c '
  . "$1/bin/fm-timeout-lib.sh"
  fm_run_timed 120 bash "$2/recovery.sh" "$2/recovery.pid"
' _ "$ROOT" "$TMP_ROOT" &
watch_pid=$!
set +m
deadline=$((SECONDS + 10))
while [ ! -s "$TMP_ROOT/recovery.pid" ] && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.02; done
[ -s "$TMP_ROOT/recovery.pid" ] || fail "recovery child did not start"
recovery_pid=$(cat "$TMP_ROOT/recovery.pid")
recovery_group=$(ps -o pgid= -p "$recovery_pid" | tr -d ' ')
[ "$recovery_group" != "$watch_pid" ] || fail "recovery must use a separate process group"
stop_fixture_watcher "$watch_pid" || fail "recovery descendants survived cleanup"
watch_pid=''
if ps -eo pgid=,stat= | awk -v group="$recovery_group" '$1 == group && $2 !~ /^Z/ { found=1 } END { exit !found }'; then
  fail "orphan recovery group survived interrupt"
fi
pass "watcher cleanup stops a separate timeout recovery process group"
set -m
bash -c '
  printf ready >"$2/recovery-launch.ready"
  while [ ! -e "$2/recovery-launch.release" ]; do sleep 0.02; done
  . "$1/bin/fm-timeout-lib.sh"
  fm_run_timed 120 bash "$2/recovery.sh" "$2/recovery-late.pid"
' _ "$ROOT" "$TMP_ROOT" &
watch_pid=$!
set +m
deadline=$((SECONDS + 10))
while [ ! -s "$TMP_ROOT/recovery-launch.ready" ] && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.02; done
[ -s "$TMP_ROOT/recovery-launch.ready" ] || fail "recovery launcher did not start"
stop_fixture_watcher "$watch_pid" || fail "recovery launch escaped cleanup"
watch_pid=''
touch "$TMP_ROOT/recovery-launch.release"
sleep 0.2
assert_absent "$TMP_ROOT/recovery-late.pid" "interrupted launcher started recovery after cleanup"
pass "watcher cleanup prevents a pending timeout recovery launch"
[ "$CLEANUP_ONLY" -eq 0 ] || exit 0

# Materialize the current branch as the remote host's tracked code root. The
# fixture is a real git repository because provisioning and guarded sync exercise
# the same clone and fast-forward path as a second Mac.
(
  cd "$ROOT" || exit
  tar --exclude=.git --exclude=.no-mistakes --exclude=data --exclude=state --exclude=config -cf - .
) | (cd "$REMOTE_ROOT" && tar -xf -)
cat > "$REMOTE_ROOT/bin/tmux" <<SH
#!/usr/bin/env bash
set -u
log='$TMUX_LOG'
state='$TMUX_STATE'
fail_send='$TMP_ROOT/tmux-send-fail'
printf '%s\n' "\$*" >> "\$log"
case "\${1:-}" in
  has-session|new-session|set-window-option) exit 0 ;;
  list-windows)
    [ -f "\$state" ] || exit 0
    name=\$(cut -d'|' -f1 "\$state")
    case "\$*" in *'#{session_name}:#{window_name}'*) printf 'firstmate:%s\n' "\$name" ;; *) printf '%s\n' "\$name" ;; esac
    exit 0
    ;;
  new-window)
    name=; cwd=
    while [ "\$#" -gt 0 ]; do
      case "\$1" in -n) shift; name=\$1 ;; -c) shift; cwd=\$1 ;; esac
      shift
    done
    printf '%s|%s\n' "\$name" "\$cwd" > "\$state"
    printf '@1\n'
    exit 0
    ;;
  display-message)
    case "\$*" in
      *'#{pane_current_path}'*) cut -d'|' -f2- "\$state" ;;
      *'#{pane_current_command}'*) printf 'codex\n' ;;
      *'#{cursor_y}'*) printf '0\n' ;;
      *'#S'*) printf 'firstmate\n' ;;
      *) printf '%%1\n' ;;
    esac
    exit 0
    ;;
  capture-pane) printf '❯\n'; exit 0 ;;
  send-keys) [ ! -f "\$fail_send" ] || exit 1; exit 0 ;;
  kill-window) rm -f -- "\$state"; exit 0 ;;
  list-panes) printf 'codex\n'; exit 0 ;;
esac
exit 0
SH
chmod +x "$REMOTE_ROOT/bin/tmux"
install_remote_herdr_fixture "$REMOTE_ROOT" "$HERDR_STATE" "$HERDR_LOG" \
  "$TMP_ROOT/herdr-send-fail" "$TMP_ROOT/herdr.sock"
git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" config user.email test@example.com
git -C "$REMOTE_ROOT" config user.name Test
git -C "$REMOTE_ROOT" add .
git -C "$REMOTE_ROOT" commit -qm 'remote fixture root'
REMOTE_ORIGIN="$TMP_ROOT/firstmate-origin.git"
git init -q --bare "$REMOTE_ORIGIN"
git -C "$REMOTE_ROOT" remote add origin "file://$REMOTE_ORIGIN"
git -C "$REMOTE_ROOT" push -q -u origin main
git --git-dir="$REMOTE_ORIGIN" symbolic-ref HEAD refs/heads/main

# One remote-backed direct-PR project. The remote home clones its origin, never
# the primary working tree.
git init -q --bare "$TMP_ROOT/alpha.git"
git -C "$PARENT/projects" init -q -b main alpha
git -C "$PARENT/projects/alpha" config user.email test@example.com
git -C "$PARENT/projects/alpha" config user.name Test
printf 'alpha\n' > "$PARENT/projects/alpha/README.md"
git -C "$PARENT/projects/alpha" add README.md
git -C "$PARENT/projects/alpha" commit -qm init
git -C "$PARENT/projects/alpha" remote add origin "file://$TMP_ROOT/alpha.git"
git -C "$PARENT/projects/alpha" push -q -u origin main
cat > "$PARENT/data/projects.md" <<EOF
- alpha [direct-PR] - alpha project (added 2026-08-02)
EOF
printf 'codex\n' > "$PARENT/config/secondmate-harness"
printf 'tmux\n' > "$PARENT/config/backend"
printf 'primary harness defaults\n' > "$PARENT/config/crew-harness"

cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
# The encoded remote argv is the last argument. Decoding it before the
# transport checks below counts even a malformed call.
argv_b64=${!#}
command_fields=$(perl -MMIME::Base64=decode_base64 -e '
  my $data=decode_base64($ARGV[0]);
  my @args=split(/\0/, $data);
  my $op = "-";
  for (my $i = 0; $i < @args; $i++) { $op = $args[$i + 1] if $args[$i] eq "--operation"; }
  print join("\t", (map { defined $_ ? $_ : "" } @args[0..2]), $op);
' "$argv_b64")
IFS=$'\t' read -r command_name _command_action command_rel seat_op <<EOF
$command_fields
EOF
# The remote reply source keeps reading through this transport in the
# background on its own schedule. Its reads get their own counter, so a counted
# window holds only the calls the command under test made.
count_file=$FM_FAKE_SSH_COUNT
[ "$command_name" != fm-remote-delta-read.sh ] || count_file=$FM_FAKE_SSH_COUNT.reply-source
count=$(cat "$count_file" 2>/dev/null || echo 0)
printf '%s\n' "$((count + 1))" > "$count_file"
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
host=$1
entry=$2
shift 2
[ "$host" = remote-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
cd "$FM_FAKE_REMOTE_CWD" || exit 93
case "${FM_FAKE_SSH_MODE:-normal}:$command_name:$_command_action" in
  launch-rex-bad-server-route:fm-remote-secondmate-control.sh:launch|launch-rex-mismatched-route:fm-remote-secondmate-control.sh:launch)
    argv_b64=$(perl -MMIME::Base64=decode_base64,encode_base64 -e '
      my @args=split(/\0/, decode_base64($ARGV[0]));
      $args[6] = "herdr";
      print encode_base64(join("\0", @args) . "\0", "");
    ' "$argv_b64") || exit $?
    set -- "$1" "$2" "$3" "$argv_b64"
    ;;
esac
# Launch-response overrides must preserve the host's predecessor evidence.
case "${FM_FAKE_SSH_MODE:-normal}:$command_name:$_command_action" in
  launch-*:fm-remote-secondmate-control.sh:disposition)
    exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@" ;;
esac
# fake_seat_disposition <disposition> <startup> [actual]: an operation-bound host answer.
fake_seat_disposition() {
  local actual=null route=null
  if [ -n "${3:-}" ]; then
    actual="\"$3\""
    route='{"placement":"remote","backend":"herdr","target":"fm-remote:w1:p2","home":null,"host":null,"remote_root":null,"spawn_gen":null}'
  fi
  printf 'seat_disposition={"schema":"fm-remote-seat-operation.v2","task":"ios","operation":"%s","requested_generation":"%s","actual_generation":%s,"previous_generation":null,"disposition":"%s","startup_confirmed":%s,"old_stopped":false,"route":%s,"actual_model":null,"complete":true}\n' \
    "$seat_op" "$seat_op" "$actual" "$1" "$2" "$route"
}
case "${FM_FAKE_SSH_MODE:-normal}:$command_name:$command_rel" in
  inherit-partial:fm-remote-inherit.sh:config/crew-harness) exit 255 ;;
  inherit-block:fm-remote-inherit.sh:data/captain-shared.md)
    cat > "$FM_FAKE_INHERIT_PAYLOAD"
    touch "$FM_FAKE_INHERIT_ENTERED"
    while [ ! -f "$FM_FAKE_INHERIT_RELEASE" ]; do sleep 0.02; done
    "$FM_FAKE_REMOTE_ENTRYPOINT" "$@" < "$FM_FAKE_INHERIT_PAYLOAD"
    exit $?
    ;;
esac
# The readiness gate is answered here rather than by the real doctor, which
# would inspect and repair the RUNNER's own account. tests/fm-remote-doctor.test.sh
# owns the doctor's real behavior against controlled account fixtures; this
# boundary owns only what the callers do with its verdict.
if [ "$command_name" = fm-remote-doctor.sh ]; then
  printf '%s %s\n' "${FM_FAKE_SSH_MODE:-normal}" "${_command_action:--}" >> "$FM_FAKE_DOCTOR_LOG"
  case "${FM_FAKE_SSH_MODE:-normal}" in
    unreachable) exit 255 ;;
    doctor-fix-unknown)
      if [ "${_command_action:-}" = --fix ]; then
        printf 'fix launchagent=applied: wrote the Aqua-scoped launch agent\n'
        exit 255
      fi
      printf 'check launchagent=fixable: no Firstmate herdr launch agent\n'
      printf 'error: this host is not ready for a remote second mate; unresolved: launchagent\n' >&2
      exit 1
      ;;
    doctor-human)
      printf 'check gui-session=human: no Aqua login session exists for uid 501\n'
      printf 'action: gui-session: log that account in once at the console\n'
      printf 'error: this host is not ready for a remote second mate; unresolved: gui-session\n' >&2
      exit 1
      ;;
    doctor-old)
      # A remote still on the herdr-only doctor exits 2 on the unknown
      # --backend flag; bare calls answer like the normal readiness probe.
      case "${_command_action:-}:${command_rel:-}" in *--backend*) exit 2 ;; esac
      ;;
    doctor-fixable)
      # Red until --fix runs on this host, green on every later read-only run.
      if [ "${_command_action:-}" = --fix ]; then
        touch "$FM_FAKE_DOCTOR_REPAIRED"
        printf 'fix launchagent=applied: wrote the Aqua-scoped launch agent\n'
        printf 'ok: remote second-mate readiness confirmed on this host\n'
        exit 0
      fi
      [ -f "$FM_FAKE_DOCTOR_REPAIRED" ] || {
        printf 'check launchagent=fixable: no Firstmate herdr launch agent\n'
        printf 'error: this host is not ready for a remote second mate; unresolved: launchagent\n' >&2
        exit 1
      }
      ;;
  esac
  printf 'check herdr=ok: /usr/bin/herdr\n'
  printf 'ok: remote second-mate readiness confirmed on this host\n'
  exit 0
fi
if [ "${FM_FAKE_SSH_MODE:-normal}" = doctor-fixable ] \
  && [ "$command_name" = fm-remote-secondmate-control.sh ] \
  && [ "$_command_action" = state ] \
  && [ ! -f "$FM_FAKE_DOCTOR_REPAIRED" ]; then
  printf 'unreadable\n'
  exit 0
fi
case "${FM_FAKE_SSH_MODE:-normal}:$command_name:$command_rel" in
  state-dead:fm-remote-secondmate-control.sh:*)
    [ "$_command_action" = state ] || exit 93
    printf 'dead\n'
    exit 0
    ;;
  state-missing:fm-remote-secondmate-control.sh:*)
    [ "$_command_action" = state ] || exit 93
    printf 'missing\n'
    exit 0
    ;;
  launch-prelaunch-refusal:fm-remote-secondmate-control.sh:*)
    [ "$_command_action" = launch ] || exit 93
    [ "$seat_op" = - ] || fake_seat_disposition prelaunch false >&2
    printf 'relaunch_failure=prelaunch\n' >&2
    exit 1
    ;;
  launch-missing-model:fm-remote-secondmate-control.sh:*)
    [ "$_command_action" = launch ] || exit 93
    printf 'schema=fm-remote-secondmate-control.v1\n'
    printf 'backend=herdr\n'
    printf 'target=fm-remote:w1:p2\n'
    printf 'herdr_session=fm-remote\n'
    printf 'harness=codex\n'
    [ "$seat_op" = - ] || fake_seat_disposition started true "$seat_op"
    exit 0
    ;;
  launch-default-model:fm-remote-secondmate-control.sh:*)
    [ "$_command_action" = launch ] || exit 93
    printf 'schema=fm-remote-secondmate-control.v1\n'
    printf 'backend=herdr\n'
    printf 'target=%s\n' "$FM_FAKE_ROUTE_TARGET"
    printf 'herdr_session=fm-remote\n'
    printf 'harness=codex\n'
    printf 'model=default\n'
    exit 0
    ;;
  launch-nonherdr-route:fm-remote-secondmate-control.sh:*)
    [ "$_command_action" = launch ] || exit 93
    route_out=$("$FM_FAKE_REMOTE_ENTRYPOINT" "$@") || exit $?
    printf '%s\n' "$route_out" | sed 's/^backend=.*/backend=tmux/; s/^target=.*/target=firstmate:fm-ios/'
    exit 0
    ;;
  launch-default-session-route:fm-remote-secondmate-control.sh:*)
    [ "$_command_action" = launch ] || exit 93
    route_out=$("$FM_FAKE_REMOTE_ENTRYPOINT" "$@") || exit $?
    printf '%s\n' "$route_out" | sed 's/^target=.*/target=default:w1:p2/; s/^herdr_session=.*/herdr_session=default/'
    exit 0
    ;;
  launch-rex-bad-server-route:fm-remote-secondmate-control.sh:*)
    # A host that launches normally but answers the launch with a route the
    # parent must refuse: the real launch still writes the host-side seat
    # receipt, so a later reconciliation can account for the endpoint the
    # refused reply left behind.
    [ "$_command_action" = launch ] || exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
    "$FM_FAKE_REMOTE_ENTRYPOINT" "$@" >/dev/null 2>&1 || exit $?
    printf 'schema=fm-remote-secondmate-control.v1\n'
    printf 'backend=rex\n'
    printf 'target=00000001-0000-7000-8000-000000000002:00000002-0000-7000-8000-000000000003\n'
    printf 'rex_session_id=session:00000001-0000-7000-8000-000000000002\n'
    printf 'rex_server=tcp://127.0.0.1:7299\n'
    printf 'harness=codex\n'
    exit 0
    ;;
  launch-rex-mismatched-route:fm-remote-secondmate-control.sh:*)
    [ "$_command_action" = launch ] || exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
    "$FM_FAKE_REMOTE_ENTRYPOINT" "$@" >/dev/null 2>&1 || exit $?
    printf 'schema=fm-remote-secondmate-control.v1\n'
    printf 'backend=rex\n'
    printf 'target=99999999-0000-7000-8000-000000000009:00000002-0000-7000-8000-000000000003\n'
    printf 'rex_session_id=session:00000001-0000-7000-8000-000000000002\n'
    printf 'rex_server=unix:///tmp/fake-rex.sock\n'
    printf 'harness=codex\n'
    exit 0
    ;;
  provision-block-fail:fm-remote-home-provision.sh:*)
    touch "$FM_FAKE_SEED_ENTERED"
    while [ ! -f "$FM_FAKE_SEED_RELEASE" ]; do sleep 0.02; done
    exit 1
    ;;
  launch-block:fm-remote-secondmate-control.sh:*)
    [ "$_command_action" = launch ] || exit 93
    touch "$FM_FAKE_LAUNCH_ENTERED"
    while [ ! -f "$FM_FAKE_LAUNCH_RELEASE" ]; do sleep 0.02; done
    ;;
esac
case "${FM_FAKE_SSH_MODE:-normal}" in
  unreachable) exit 255 ;;
  ambiguous) "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"; exit 255 ;;
  *) exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@" ;;
esac
SH
chmod +x "$FAKEBIN/fake-ssh"

# The counted windows below compare $SSH_COUNT before and after a command, so
# the fake transport must count every call that command makes and none of the
# background reply source's reads. A wrong host makes each probe exit before
# it reaches the remote side.
fake_ssh_probe() { # <remote command name>
  FM_FAKE_SSH_COUNT="$TMP_ROOT/probe.count" "$FAKEBIN/fake-ssh" -- not-the-remote \
    fm-remote-entrypoint.sh 1 root home "$(printf '%s\0' "$1" | base64 | tr -d '\n')" \
    >/dev/null 2>&1
}
fake_ssh_probe fm-remote-delta-read.sh
fake_ssh_probe fm-remote-delta-read.sh
fake_ssh_probe fm-remote-secondmate-control.sh
[ "$(cat "$TMP_ROOT/probe.count")" = 1 ] \
  || fail "the fake ssh counted reply-source reads as calls by the command under test"
[ "$(cat "$TMP_ROOT/probe.count.reply-source")" = 2 ] \
  || fail "the fake ssh lost count of the reply source's reads"
pass "the fake ssh counts the reply source's reads apart from every other call"

publish_healthy_watcher_identity() { # <state> <home> <watch-script>
  local state=$1 home=$2 watch=$3 identity
  identity=$(FM_HOME="$PARENT" FM_STATE_OVERRIDE="$PARENT/state" /bin/bash -c \
    '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$$") \
    || fail "could not derive fixture watcher identity"
  mkdir -p "$state/.watch.lock"
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  printf '%s\n' "$home" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$watch" > "$state/.watch.lock/watcher-path"
  touch "$state/.last-watcher-beat"
}

# Every remote leg here runs the real entrypoint and job worker on this
# machine, which on a loaded runner can outlast the production per-mate
# convergence budget; tests/fm-bootstrap-network-parallel.test.sh owns that
# budget's behavior, so this suite gives convergence ample time.
# The inheritance push overlaps its sends to hide real SSH round trips, but
# this fixture's transport has none and its job worker still runs one home's
# commands one at a time, so overlap only adds submission overhead to every
# remote spawn here; the suite sends one item at a time and leaves the
# overlapped scheduler to tests/fm-bootstrap-network-parallel.test.sh.
remote_env() {
  FM_SECONDMATE_CONVERGENCE_TIMEOUT="${FM_SECONDMATE_CONVERGENCE_TIMEOUT:-900}" \
  FM_REMOTE_INHERIT_PUSH_JOBS=1 \
  FM_HOME="$PARENT" \
  FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_PROCEVENT_CLAIM_ROOT="$CLAIMS" \
  FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  FM_FAKE_SSH_COUNT="$SSH_COUNT" \
  FM_FAKE_REMOTE_ENTRYPOINT="$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
  FM_FAKE_SSH_MODE="${FM_FAKE_SSH_MODE:-normal}" \
  FM_FAKE_REMOTE_CWD="$TMP_ROOT" \
  FM_FAKE_SEED_ENTERED="$TMP_ROOT/seed.entered" \
  FM_FAKE_SEED_RELEASE="$TMP_ROOT/seed.release" \
  FM_FAKE_DOCTOR_LOG="$DOCTOR_LOG" \
  FM_FAKE_DOCTOR_REPAIRED="$TMP_ROOT/doctor.repaired" \
  FM_FAKE_INHERIT_ENTERED="$TMP_ROOT/inherit.entered" \
  FM_FAKE_INHERIT_RELEASE="$TMP_ROOT/inherit.release" \
  FM_FAKE_INHERIT_PAYLOAD="$TMP_ROOT/inherit.payload" \
  FM_FAKE_LAUNCH_ENTERED="$TMP_ROOT/launch.entered" \
  FM_FAKE_LAUNCH_RELEASE="$TMP_ROOT/launch.release" \
  FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 FM_REMOTE_REPLY_WAIT_SECONDS=10 \
  "$@"
}

reply_owner() {
  remote_env "$ROOT/bin/fm-procevent.sh" list 2>/dev/null \
    | awk -v id="$SID" 'NR > 1 && $1 == id { print $3; exit }'
}

await_reply_result() { # <result-path>
  local result=$1 handled=${1%.result}.handled _
  if [ "$(reply_owner)" != live ]; then
    remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" >/dev/null 2>&1 &
  fi
  for _ in $(seq 1 800); do
    [ -s "$result" ] && [ -f "$handled" ] && return 0
    sleep 0.05
  done
  return 1
}

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'; else sha256sum "$1" | awk '{print $1}'; fi
}

# The correlation token of the newest record in the remote secondmate's
# steering inbox: a remote steer is delivered as a durable record there, so
# the corr a reply must echo is read from the record body, never from typed
# pane bytes.
newest_remote_inbox_corr() {
  grep -Eoh 'corr=[a-f0-9]{16}' "$PARENT_ROUTE_INBOX"/*.msg 2>/dev/null \
    | tail -1 | cut -d= -f2-
}

seed_env() {
  FM_HOME="$TMP_ROOT/seed-parent" \
  FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_PROCEVENT_CLAIM_ROOT="$CLAIMS" \
  FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  FM_FAKE_SSH_COUNT="$SSH_COUNT" \
  FM_FAKE_REMOTE_ENTRYPOINT="$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
  FM_FAKE_SSH_MODE="${FM_FAKE_SSH_MODE:-normal}" \
  FM_FAKE_REMOTE_CWD="$TMP_ROOT" \
  FM_FAKE_SEED_ENTERED="$TMP_ROOT/seed.entered" \
  FM_FAKE_SEED_RELEASE="$TMP_ROOT/seed.release" \
  FM_FAKE_DOCTOR_LOG="$DOCTOR_LOG" \
  FM_FAKE_DOCTOR_REPAIRED="$TMP_ROOT/doctor.repaired" \
  "$@"
}

REAL_GIT=$(command -v git)
cat > "$FAKEBIN/git" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = clone ]; then
  case "\${!#}" in
    "$TMP_ROOT/concurrent-home"|"$TMP_ROOT"/.fm-home-provisioning.*)
      printf 'clone\n' >> "$TMP_ROOT/provision-clones"
      if mkdir "$TMP_ROOT/provision-first" 2>/dev/null; then
        touch "$TMP_ROOT/provision.entered"
        while [ ! -f "$TMP_ROOT/provision.release" ]; do sleep 0.02; done
      fi
      ;;
  esac
fi
if [ "\${1:-}" = clone ] && [ -n "\${FM_FAKE_CLONE_HOLD_DIR:-}" ] \
  && [ "\$(dirname "\${!#}")" = "\$FM_FAKE_CLONE_HOLD_DIR" ]; then
  hold_dest="\${!#}"
  "$REAL_GIT" "\$@" &
  hold_git=\$!
  hold_state() { ps -o stat= -p "\$hold_git" 2>/dev/null | tr -d '[:space:]'; }
  while [ ! -d "\$hold_dest/.git/objects" ]; do
    case "\$(hold_state)" in ''|Z*) wait "\$hold_git"; exit \$? ;; esac
    sleep 0.005
  done
  kill -STOP "\$hold_git" 2>/dev/null || true
  while :; do
    case "\$(hold_state)" in
      T*) break ;;
      ''|Z*) wait "\$hold_git"; exit \$? ;;
    esac
    sleep 0.005
  done
  touch "$TMP_ROOT/race-clone.held"
  while [ ! -f "$TMP_ROOT/race-clone.release" ] && [ -d "$TMP_ROOT" ]; do sleep 0.02; done
  kill -CONT "\$hold_git" 2>/dev/null || true
  wait "\$hold_git"
  exit \$?
fi
exec "$REAL_GIT" "\$@"
SH
chmod +x "$FAKEBIN/git"
printf 'schema=fm-remote-home-provision.v1\nid_b64=%s\ncharter_b64=%s\nproject_count=0\n' \
  "$(printf ios | base64 | tr -d '\n')" \
  "$(printf 'Concurrent provisioning charter.\n' | base64 | tr -d '\n')" \
  > "$TMP_ROOT/provision.manifest"
PATH="$FAKEBIN:$PATH" FM_HOME="$TMP_ROOT/concurrent-home" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  "$REMOTE_ROOT/bin/fm-remote-home-provision.sh" < "$TMP_ROOT/provision.manifest" \
  > "$TMP_ROOT/provision-one.out" 2>&1 &
provision_one=$!
provision_wait=0
while [ ! -f "$TMP_ROOT/provision.entered" ]; do
  kill -0 "$provision_one" 2>/dev/null || fail "first provisioning attempt exited before cloning"
  provision_wait=$((provision_wait + 1))
  [ "$provision_wait" -le 250 ] || fail "first provisioning attempt never reached cloning"
  sleep 0.02
done
PATH="$FAKEBIN:$PATH" FM_HOME="$TMP_ROOT/concurrent-home" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  "$REMOTE_ROOT/bin/fm-remote-home-provision.sh" < "$TMP_ROOT/provision.manifest" \
  > "$TMP_ROOT/provision-two.out" 2>&1 &
provision_two=$!
sleep 0.2
[ "$(grep -cF clone "$TMP_ROOT/provision-clones")" -eq 1 ] \
  || fail "overlapping provisioning reached home classification concurrently"
touch "$TMP_ROOT/provision.release"
wait "$provision_one" || fail "first serialized provisioning attempt failed"
wait "$provision_two" || fail "reconciled provisioning attempt failed"
[ "$(cat "$TMP_ROOT/concurrent-home/.fm-secondmate-home")" = ios ] \
  || fail "serialized provisioning lost the published home"
[ "$(grep -cF clone "$TMP_ROOT/provision-clones")" -eq 1 ] \
  || fail "reconciled provisioning cloned the already-published home"
pass "overlapping remote home provisioning serializes through publication and rollback"

# A competing cleanup aimed at the public home path must never reach a clone
# that is still being written: the home clone is staged privately and published
# by rename, so the racing rm -rf finds only an absent path.
printf 'schema=fm-remote-home-provision.v1\nid_b64=%s\ncharter_b64=%s\nproject_count=0\n' \
  "$(printf race | base64 | tr -d '\n')" \
  "$(printf 'Cleanup-race provisioning charter.\n' | base64 | tr -d '\n')" \
  > "$TMP_ROOT/race.manifest"
PATH="$FAKEBIN:$PATH" FM_HOME="$TMP_ROOT/raced-home" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_FAKE_CLONE_HOLD_DIR="$TMP_ROOT" \
  "$REMOTE_ROOT/bin/fm-remote-home-provision.sh" < "$TMP_ROOT/race.manifest" \
  > "$TMP_ROOT/race-provision.out" 2>&1 &
race_provision=$!
race_wait=0
while [ ! -f "$TMP_ROOT/race-clone.held" ]; do
  kill -0 "$race_provision" 2>/dev/null || fail "provision exited before its clone could be held"
  race_wait=$((race_wait + 1))
  [ "$race_wait" -le 250 ] || fail "provision clone never reached the held point"
  sleep 0.02
done
rm -rf -- "$TMP_ROOT/raced-home"
touch "$TMP_ROOT/race-clone.release"
wait "$race_provision" \
  || { sed 's/^/race-provision: /' "$TMP_ROOT/race-provision.out"; fail "competing home cleanup reached a live provisioning clone"; }
[ "$(cat "$TMP_ROOT/raced-home/.fm-secondmate-home")" = race ] \
  || fail "raced provisioning lost its published home marker"
if [ "$(git -C "$TMP_ROOT/raced-home" rev-parse --show-toplevel 2>/dev/null)" = "$TMP_ROOT/raced-home" ] \
  && [ "$(git -C "$TMP_ROOT/raced-home" rev-parse HEAD)" = "$(git -C "$REMOTE_ROOT" rev-parse HEAD)" ] \
  && git -C "$TMP_ROOT/raced-home" fsck --full --no-progress >/dev/null 2>&1 \
  && [ -z "$(git -C "$TMP_ROOT/raced-home" status --porcelain)" ] \
  && cmp -s "$REMOTE_ROOT/AGENTS.md" "$TMP_ROOT/raced-home/AGENTS.md"; then
  :
else
  fail "raced provisioning published an incomplete clone"
fi
if find "$TMP_ROOT" -maxdepth 1 -name '.fm-home-provisioning.*' -print -quit | grep -q .; then
  fail "raced provisioning left staging litter beside the home"
fi
pass "competing cleanup of the public home cannot reach a live provisioning clone"

# A home that appears at the public path while the clone is staged must make
# the provision die without adopting, altering, or nesting into that home.
rm -f -- "$TMP_ROOT/race-clone.held" "$TMP_ROOT/race-clone.release"
PATH="$FAKEBIN:$PATH" FM_HOME="$TMP_ROOT/appeared-home" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_FAKE_CLONE_HOLD_DIR="$TMP_ROOT" \
  "$REMOTE_ROOT/bin/fm-remote-home-provision.sh" < "$TMP_ROOT/race.manifest" \
  > "$TMP_ROOT/appeared-provision.out" 2>&1 &
appeared_provision=$!
race_wait=0
while [ ! -f "$TMP_ROOT/race-clone.held" ]; do
  kill -0 "$appeared_provision" 2>/dev/null || fail "appeared-home provision exited before its clone could be held"
  race_wait=$((race_wait + 1))
  [ "$race_wait" -le 250 ] || fail "appeared-home provision clone never reached the held point"
  sleep 0.02
done
mkdir "$TMP_ROOT/appeared-home"
printf 'foreign\n' > "$TMP_ROOT/appeared-home/foreign"
touch "$TMP_ROOT/race-clone.release"
if wait "$appeared_provision"; then
  fail "provision adopted a home that appeared while it was being provisioned"
fi
grep -qF "remote home appeared while it was being provisioned" "$TMP_ROOT/appeared-provision.out" \
  || { sed 's/^/appeared-provision: /' "$TMP_ROOT/appeared-provision.out"; fail "appeared-home provision died for the wrong reason"; }
[ "$(find "$TMP_ROOT/appeared-home" -mindepth 1 | wc -l | tr -d ' ')" -eq 1 ] \
  && [ "$(cat "$TMP_ROOT/appeared-home/foreign")" = foreign ] \
  || fail "provision altered a home that appeared while it was being provisioned"
if find "$TMP_ROOT" -maxdepth 1 -name '.fm-home-provisioning.*' -print -quit | grep -q .; then
  fail "appeared-home provisioning left staging litter beside the home"
fi
pass "a home that appears mid-provision makes the provision die without touching it"
if [ "${FM_TEST_PROVISION_ONLY:-0}" = 1 ]; then
  echo "ALL TESTS PASSED"
  exit 0
fi

mkdir -p "$TMP_ROOT/seed-parent/data" "$TMP_ROOT/seed-parent/state"
FM_SECONDMATE_CHARTER='Failing seed charter.' FM_SECONDMATE_SCOPE='failed seed' \
  FM_FAKE_SSH_MODE=provision-block-fail seed_env "$ROOT/bin/fm-remote-home-seed.sh" \
  seed-fail remote-mac "$REMOTE_ROOT" "$TMP_ROOT/seed-fail-home" --no-projects \
  > "$TMP_ROOT/seed-fail.out" 2>&1 &
seed_fail_pid=$!
seed_wait=0
while [ ! -f "$TMP_ROOT/seed.entered" ]; do
  kill -0 "$seed_fail_pid" 2>/dev/null || fail "failing seed exited before remote provisioning"
  seed_wait=$((seed_wait + 1))
  [ "$seed_wait" -le 250 ] || fail "failing seed never reached remote provisioning"
  sleep 0.02
done
FM_SECONDMATE_CHARTER='Successful seed charter.' FM_SECONDMATE_SCOPE='successful seed' \
  seed_env "$ROOT/bin/fm-remote-home-seed.sh" seed-keep remote-mac "$REMOTE_ROOT" \
  "$TMP_ROOT/seed-keep-home" --no-projects > "$TMP_ROOT/seed-keep.out" 2>&1 &
seed_keep_pid=$!
sleep 0.2
kill -0 "$seed_keep_pid" 2>/dev/null || fail "competing seed bypassed the shared registry transaction"
touch "$TMP_ROOT/seed.release"
if wait "$seed_fail_pid"; then
  fail "known-failing seed unexpectedly succeeded"
fi
wait "$seed_keep_pid" || fail "serialized successful seed failed"
assert_no_grep '- seed-fail ' "$TMP_ROOT/seed-parent/data/secondmates.md" "failed seed route survived rollback"
assert_grep '- seed-keep ' "$TMP_ROOT/seed-parent/data/secondmates.md" "failed seed rollback removed a competing successful route"
assert_present "$TMP_ROOT/seed-keep-home/.fm-secondmate-home" "serialized seed lost its published remote home"
pass "remote seed rollback preserves serialized competing routes"

: > "$DOCTOR_LOG"
if FM_SECONDMATE_CHARTER='Unknown readiness charter.' FM_SECONDMATE_SCOPE='unknown readiness' \
  FM_FAKE_SSH_MODE=doctor-fix-unknown seed_env "$ROOT/bin/fm-remote-home-seed.sh" \
  seed-unknown remote-mac "$REMOTE_ROOT" "$TMP_ROOT/seed-unknown-home" --no-projects \
  > "$TMP_ROOT/seed-unknown.out" 2>&1; then
  fail "seeding claimed success after readiness repair completion became unknown"
fi
assert_grep 'remote readiness completion is unknown' "$TMP_ROOT/seed-unknown.out" \
  "unknown readiness did not report its distinct completion state"
assert_grep '- seed-unknown ' "$TMP_ROOT/seed-parent/data/secondmates.md" \
  "unknown readiness removed the registered route"
assert_present "$TMP_ROOT/seed-parent/data/seed-unknown/brief.md" \
  "unknown readiness removed the scaffolded brief"
assert_absent "$TMP_ROOT/seed-unknown-home" \
  "unknown readiness proceeded into remote home provisioning"
[ "$(cat "$DOCTOR_LOG")" = 'doctor-fix-unknown -
doctor-fix-unknown --fix' ] || fail "unknown readiness did not occur during the repair stage"$'\n'"$(cat "$DOCTOR_LOG")"
pass "unknown readiness preserves its route and brief for reconciliation"

# A host that cannot hold a durable second mate must be rejected by the
# readiness gate before any home is created on it, and the operator must get the
# gap text rather than a bare refusal.
: > "$DOCTOR_LOG"
if FM_SECONDMATE_CHARTER='Unready host charter.' FM_SECONDMATE_SCOPE='unready host' \
  FM_FAKE_SSH_MODE=doctor-human seed_env "$ROOT/bin/fm-remote-home-seed.sh" \
  seed-toolless remote-mac "$REMOTE_ROOT" "$TMP_ROOT/seed-toolless-home" --no-projects \
  > "$TMP_ROOT/seed-toolless.out" 2>&1; then
  fail "seeding proceeded against a host that is not ready for a remote second mate"
fi
assert_grep 'check gui-session=human:' \
  "$TMP_ROOT/seed-toolless.out" "the seed hid the remaining human gap"
assert_grep 'action: gui-session:' \
  "$TMP_ROOT/seed-toolless.out" "the seed hid the operator step that closes the gap"
assert_grep 'remote runtime preflight failed' "$TMP_ROOT/seed-toolless.out" \
  "the seed did not report the failing stage"
assert_absent "$TMP_ROOT/seed-toolless-home" "the seed provisioned a home despite a failing preflight"
assert_no_grep '- seed-toolless ' "$TMP_ROOT/seed-parent/data/secondmates.md" \
  "the refused route survived the preflight rollback"
assert_absent "$TMP_ROOT/seed-parent/data/seed-toolless/brief.md" \
  "the refused route left its scaffolded charter behind"
[ "$(cat "$DOCTOR_LOG")" = 'doctor-human -
doctor-human --fix
doctor-human -' ] || fail "the seed did not run the check, repair, re-check sequence"$'\n'"$(cat "$DOCTOR_LOG")"
pass "remote seeding checks, repairs, and re-checks readiness, then stops on a remaining gap"

# The same gate must accept a host whose only gaps were repairable.
: > "$DOCTOR_LOG"
rm -f "$TMP_ROOT/doctor.repaired"
out=$(FM_SECONDMATE_CHARTER='Repairable host charter.' FM_SECONDMATE_SCOPE='repairable host' \
  FM_FAKE_SSH_MODE=doctor-fixable seed_env "$ROOT/bin/fm-remote-home-seed.sh" \
  seed-repair remote-mac "$REMOTE_ROOT" "$TMP_ROOT/seed-repair-home" --no-projects 2>&1) \
  || fail "seeding refused a host whose gaps the repair closed"$'\n'"$out"
assert_present "$TMP_ROOT/seed-repair-home/.fm-secondmate-home" "the repaired host was never provisioned"
assert_grep '- seed-repair ' "$TMP_ROOT/seed-parent/data/secondmates.md" "the repaired route was not registered"
[ "$(cat "$DOCTOR_LOG")" = 'doctor-fixable -
doctor-fixable --fix
doctor-fixable -' ] || fail "the repaired seed did not re-check after its repair"$'\n'"$(cat "$DOCTOR_LOG")"
pass "remote seeding proceeds once the repair closes every gap"

# Seeding must not need a copy of the project in this home: firstmate names the
# origin it already resolved, the seed validates and transports it, and the
# primary project tree is left exactly as it was found.
projects_snapshot() { # <dir>
  local dir=$1 path
  (
    cd "$dir" 2>/dev/null || exit 0
    find . -print | LC_ALL=C sort | while IFS= read -r path; do
      if [ -f "$path" ] && [ ! -L "$path" ]; then
        printf '%s %s\n' "$path" "$(sha256_file "$path")"
      else
        printf '%s\n' "$path"
      fi
    done
  )
}
mkdir -p "$TMP_ROOT/seed-parent/projects"
fm_git_init_commit "$TMP_ROOT/seed-parent/projects/resident"
# Pin the bare origin's initial branch to the one fm_git_init_commit creates.
# Left to init.defaultBranch, its HEAD names a branch the push never creates on
# a host that still defaults to master, and cloning it checks out nothing.
git init -q --bare -b main "$TMP_ROOT/beta.git"
fm_git_init_commit "$TMP_ROOT/beta-src"
git -C "$TMP_ROOT/beta-src" remote add origin "file://$TMP_ROOT/beta.git"
git -C "$TMP_ROOT/beta-src" push -q -u origin HEAD
rm -rf "$TMP_ROOT/beta-src"
cat > "$TMP_ROOT/seed-parent/data/projects.md" <<'EOF'
- beta [direct-PR] - beta project (added 2026-08-06)
- delta [local-only] - delta project (added 2026-08-06)
EOF
BETA_ORIGIN="file://$TMP_ROOT/beta.git"
PROJECTS_BEFORE=$(projects_snapshot "$TMP_ROOT/seed-parent/projects")

if FM_SECONDMATE_CHARTER='Unsupplied origin charter.' FM_SECONDMATE_SCOPE='unsupplied origin' \
  seed_env "$ROOT/bin/fm-remote-home-seed.sh" seed-noorigin remote-mac "$REMOTE_ROOT" \
  "$TMP_ROOT/seed-noorigin-home" beta > "$TMP_ROOT/seed-noorigin.out" 2>&1; then
  fail "seeding an uncloned project with no origin claimed success"
fi
assert_grep 'pass beta=<origin-url>' "$TMP_ROOT/seed-noorigin.out" \
  "the refusal did not name how to supply the origin"
assert_absent "$TMP_ROOT/seed-noorigin-home" "the unresolvable origin still provisioned a remote home"

if FM_SECONDMATE_CHARTER='Unsafe origin charter.' FM_SECONDMATE_SCOPE='unsafe origin' \
  seed_env "$ROOT/bin/fm-remote-home-seed.sh" seed-unsafe remote-mac "$REMOTE_ROOT" \
  "$TMP_ROOT/seed-unsafe-home" 'beta=ext::git-upload-pack' \
  > "$TMP_ROOT/seed-unsafe.out" 2>&1; then
  fail "seeding accepted a remote-helper origin the remote host would execute"
fi
assert_grep 'not an accepted clone URL' "$TMP_ROOT/seed-unsafe.out" \
  "the unsafe-origin refusal did not name the reason"
assert_absent "$TMP_ROOT/seed-unsafe-home" "the unsafe origin still provisioned a remote home"

if FM_SECONDMATE_CHARTER='Local-only charter.' FM_SECONDMATE_SCOPE='local only' \
  seed_env "$ROOT/bin/fm-remote-home-seed.sh" seed-localonly remote-mac "$REMOTE_ROOT" \
  "$TMP_ROOT/seed-localonly-home" "delta=$BETA_ORIGIN" \
  > "$TMP_ROOT/seed-localonly.out" 2>&1; then
  fail "a supplied origin bypassed the local-only delivery-mode refusal"
fi
assert_grep 'is local-only and cannot be provisioned remotely' "$TMP_ROOT/seed-localonly.out" \
  "the local-only refusal did not name the registered mode"

if FM_SECONDMATE_CHARTER='Unregistered charter.' FM_SECONDMATE_SCOPE='unregistered' \
  seed_env "$ROOT/bin/fm-remote-home-seed.sh" seed-unregistered remote-mac "$REMOTE_ROOT" \
  "$TMP_ROOT/seed-unregistered-home" "gamma=$BETA_ORIGIN" \
  > "$TMP_ROOT/seed-unregistered.out" 2>&1; then
  fail "a supplied origin bypassed the project registry requirement"
fi
assert_grep 'has no registry record' "$TMP_ROOT/seed-unregistered.out" \
  "the unregistered-project refusal did not name the missing record"

out=$(FM_SECONDMATE_CHARTER='Own beta delivery on the build Mac.' \
  FM_SECONDMATE_SCOPE='beta delivery and validation' \
  seed_env "$ROOT/bin/fm-remote-home-seed.sh" seed-noclone remote-mac "$REMOTE_ROOT" \
  "$TMP_ROOT/seed-noclone-home" "beta=$BETA_ORIGIN" 2>&1) \
  || fail "seeding refused a registered project whose origin was supplied"$'\n'"$out"
assert_contains "$out" "home=remote-mac:$TMP_ROOT/seed-noclone-home" \
  "the no-clone seed did not report the host-qualified home"
assert_grep '- seed-noclone ' "$TMP_ROOT/seed-parent/data/secondmates.md" \
  "the no-clone seed did not register the remote route"
assert_present "$TMP_ROOT/seed-noclone-home/projects/beta/README.md" \
  "the remote host did not clone the supplied origin"
[ "$(git -C "$TMP_ROOT/seed-noclone-home/projects/beta" remote get-url origin)" = "$BETA_ORIGIN" ] \
  || fail "the remote clone did not come from the supplied origin"
assert_grep '- beta [direct-PR]' "$TMP_ROOT/seed-noclone-home/data/projects.md" \
  "the remote home did not publish the project's registered posture"
assert_absent "$TMP_ROOT/seed-parent/projects/beta" \
  "seeding cloned the project into the primary project tree"
[ "$(projects_snapshot "$TMP_ROOT/seed-parent/projects")" = "$PROJECTS_BEFORE" ] \
  || fail "seeding changed the primary project tree"
pass "remote seeding provisions a supplied origin without touching the primary project tree"

# The receiving host validates the origin itself rather than trusting whatever
# reached it, so a manifest naming an executable transport provisions nothing.
printf 'schema=fm-remote-home-provision.v1\nid_b64=%s\ncharter_b64=%s\nproject_count=1\nproject=%s|%s|%s|%s\n' \
  "$(printf unsafe-origin | base64 | tr -d '\n')" \
  "$(printf 'Unsafe origin manifest charter.\n' | base64 | tr -d '\n')" \
  "$(printf beta | base64 | tr -d '\n')" \
  "$(printf 'ext::git-upload-pack' | base64 | tr -d '\n')" \
  "$(printf -- '- beta [direct-PR] - beta project (added 2026-08-06)' | base64 | tr -d '\n')" \
  "$(printf direct-PR | base64 | tr -d '\n')" \
  > "$TMP_ROOT/unsafe-origin.manifest"
if FM_HOME="$TMP_ROOT/unsafe-origin-home" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  "$REMOTE_ROOT/bin/fm-remote-home-provision.sh" < "$TMP_ROOT/unsafe-origin.manifest" \
  > "$TMP_ROOT/unsafe-origin.out" 2>&1; then
  fail "remote provisioning accepted an origin the transport had not validated"
fi
assert_grep 'not an accepted clone URL' "$TMP_ROOT/unsafe-origin.out" \
  "remote provisioning did not name the rejected origin"
assert_absent "$TMP_ROOT/unsafe-origin-home" "the rejected manifest left a remote home behind"
pass "remote provisioning re-validates a supplied origin at the receiving host"

# Firstmate is a shared template, so seeding must carry a project origin from any
# forge or host, not a privileged one. These four URL shapes have to survive the
# parent's validation, the manifest, the transport, and the receiving host's own
# validation, and arrive at git unchanged. A fixture resolver records the exact
# clone source the remote side hands to git and then serves it from a local bare
# repository, because an offline run cannot reach bitbucket.org itself.
FORGE_CLONE_LOG="$TMP_ROOT/forge-clone.log"
FORGE_ORIGIN_MAP="$TMP_ROOT/forge-origin.map"
: > "$FORGE_CLONE_LOG"
: > "$FORGE_ORIGIN_MAP"
forge_project() { # <project> <origin-url>
  local project=$1 origin=$2 tab
  tab=$(printf '\t')
  fm_git_init_commit "$TMP_ROOT/forge-src-$project"
  printf 'served from %s\n' "$origin" > "$TMP_ROOT/forge-src-$project/ORIGIN.txt"
  git -C "$TMP_ROOT/forge-src-$project" add ORIGIN.txt
  git -C "$TMP_ROOT/forge-src-$project" \
    -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm origin
  git clone --quiet --bare "$TMP_ROOT/forge-src-$project" "$TMP_ROOT/forge-$project.git"
  rm -rf "$TMP_ROOT/forge-src-$project"
  printf '%s%s%s\n' "$origin" "$tab" "$TMP_ROOT/forge-$project.git" >> "$FORGE_ORIGIN_MAP"
  printf -- '- %s [direct-PR] - %s project (added 2026-08-06)\n' "$project" "$project" \
    >> "$TMP_ROOT/seed-parent/data/projects.md"
}
forge_project bitbucket-app 'https://bitbucket.org/team/bitbucket-app.git'
forge_project ghe-app 'https://git.example.com/org/ghe-app.git'
forge_project gitlab-app 'ssh://git@gitlab.self.hosted:2222/group/subgroup/gitlab-app.git'
forge_project scp-app 'git@host.internal:group/scp-app.git'

cat > "$REMOTE_ROOT/bin/git" <<SH
#!/usr/bin/env bash
# Fixture origin resolver for the remote side: record the clone source exactly as
# the production code hands it to git, then serve any recorded URL from a local
# bare repository so the run stays offline. Everything else is real git.
set -u
if [ "\${1:-}" = clone ]; then
  printf '%s\n' "\$*" >> '$FORGE_CLONE_LOG'
  args=()
  for arg in "\$@"; do
    replacement=\$(awk -v k="\$arg" -F'\t' '\$1 == k { print \$2; exit }' '$FORGE_ORIGIN_MAP' 2>/dev/null)
    if [ -n "\$replacement" ]; then args+=("\$replacement"); else args+=("\$arg"); fi
  done
  exec '$REAL_GIT' "\${args[@]}"
fi
exec '$REAL_GIT' "\$@"
SH
chmod +x "$REMOTE_ROOT/bin/git"

FORGE_HOME="$TMP_ROOT/seed-forge-home"
out=$(FM_SECONDMATE_CHARTER='Own delivery for projects hosted anywhere.' \
  FM_SECONDMATE_SCOPE='multi-forge delivery' \
  seed_env "$ROOT/bin/fm-remote-home-seed.sh" seed-forge remote-mac "$REMOTE_ROOT" \
  "$FORGE_HOME" \
  'bitbucket-app=https://bitbucket.org/team/bitbucket-app.git' \
  'ghe-app=https://git.example.com/org/ghe-app.git' \
  'gitlab-app=ssh://git@gitlab.self.hosted:2222/group/subgroup/gitlab-app.git' \
  'scp-app=git@host.internal:group/scp-app.git' 2>&1) \
  || fail "seeding refused origins hosted outside GitHub"$'\n'"$out"

while IFS="$(printf '\t')" read -r forge_origin _; do
  [ -n "$forge_origin" ] || continue
  assert_grep "$forge_origin" "$FORGE_CLONE_LOG" \
    "the remote host did not clone from the supplied origin $forge_origin"
done < "$FORGE_ORIGIN_MAP"
for forge_project_name in bitbucket-app ghe-app gitlab-app scp-app; do
  assert_present "$FORGE_HOME/projects/$forge_project_name/.git" \
    "the remote home has no clone for $forge_project_name"
  assert_grep "$forge_project_name" "$FORGE_HOME/data/projects.md" \
    "the remote registry omitted $forge_project_name"
  assert_absent "$TMP_ROOT/seed-parent/projects/$forge_project_name" \
    "seeding $forge_project_name cloned it into the primary project tree"
done
# Each clone must carry its own origin's content, so one shared fixture repo
# cannot make a mismatched route look routed.
[ "$(cat "$FORGE_HOME/projects/bitbucket-app/ORIGIN.txt")" = \
  'served from https://bitbucket.org/team/bitbucket-app.git' ] \
  || fail "the bitbucket route did not clone its own origin"
[ "$(cat "$FORGE_HOME/projects/scp-app/ORIGIN.txt")" = \
  'served from git@host.internal:group/scp-app.git' ] \
  || fail "the scp-like route did not clone its own origin"
[ "$(projects_snapshot "$TMP_ROOT/seed-parent/projects")" = "$PROJECTS_BEFORE" ] \
  || fail "seeding non-GitHub projects changed the primary project tree"
assert_grep '- seed-forge ' "$TMP_ROOT/seed-parent/data/secondmates.md" \
  "the multi-forge route was not registered"

rm -f "$REMOTE_ROOT/bin/git"
[ -z "$(git -C "$REMOTE_ROOT" status --porcelain)" ] \
  || fail "the fixture origin resolver was left behind in the remote code root"
pass "seeding carries bitbucket, self-hosted, and scp-like origins through to the remote clone"

# Provision and register the remote route from the captain-facing primary.
out=$(FM_SECONDMATE_CHARTER='Own iOS delivery on the build Mac.' \
  FM_SECONDMATE_SCOPE='iOS implementation and Xcode validation' \
  remote_env "$ROOT/bin/fm-remote-home-seed.sh" ios remote-mac "$REMOTE_ROOT" "$REMOTE_HOME" alpha)
assert_contains "$out" "home=remote-mac:$REMOTE_HOME" "remote seed did not report the host-qualified home"
assert_grep 'host: remote-mac; root:' "$PARENT/data/secondmates.md" "registry did not record the remote host dimension"
assert_present "$REMOTE_HOME/.fm-secondmate-home" "remote provisioning did not publish the identity marker"
assert_present "$REMOTE_HOME/projects/alpha/.git" "remote provisioning did not clone the project on that host"
assert_grep "$REMOTE_HOME/state/parent-replies.status" "$REMOTE_HOME/data/charter.md" "remote charter did not use its append-only reply log"
assert_no_grep "$PARENT/state/ios.status" "$REMOTE_HOME/data/charter.md" "remote charter retained the inaccessible local status path"
assert_grep "$PARENT_ROUTE_INBOX" "$REMOTE_HOME/data/charter.md" "remote charter did not name its host-local steering inbox"
assert_no_grep "$PARENT/state/ios.inbox" "$REMOTE_HOME/data/charter.md" "remote charter retained the inaccessible local steering inbox path"
assert_grep "$PARENT_ROUTE_INBOX'/NNN.msg '$PARENT_ROUTE_INBOX'/handled/" "$REMOTE_HOME/data/charter.md" "remote charter did not render the inbox acknowledgement move host-local"
if FM_SECONDMATE_CHARTER='Own iOS delivery on the build Mac.' \
  FM_SECONDMATE_SCOPE='iOS implementation and Xcode validation' \
  remote_env "$ROOT/bin/fm-remote-home-seed.sh" ios remote-mac "$REMOTE_ROOT" "$TMP_ROOT/other-home" alpha \
  >/dev/null 2>&1; then
  fail "remote seed allowed an existing id to move to another home"
fi
assert_grep "home: $REMOTE_HOME" "$PARENT/data/secondmates.md" "refused remote reassignment changed the durable route"
pass "remote seed registers the route and provisions the whole home and project clone on that host"

PROTOCOL_HOME="$TMP_ROOT/protocol-home"
mkdir -p "$PROTOCOL_HOME/config" "$PROTOCOL_HOME/data" "$PROTOCOL_HOME/state"
printf 'complete inherited payload\n' > "$TMP_ROOT/inherit-complete"
inherit_bytes=$(LC_ALL=C wc -c < "$TMP_ROOT/inherit-complete" | tr -d ' ')
inherit_hash=$(sha256_file "$TMP_ROOT/inherit-complete")
if printf 'complete' | FM_HOME="$PROTOCOL_HOME" "$REMOTE_ROOT/bin/fm-remote-inherit.sh" \
  put config/crew-harness "$inherit_bytes" "$inherit_hash" 1 >/dev/null 2>&1; then
  fail "remote inheritance published a truncated payload"
fi
assert_absent "$PROTOCOL_HOME/config/crew-harness" "truncated inheritance published a destination"
FM_HOME="$PROTOCOL_HOME" "$REMOTE_ROOT/bin/fm-remote-inherit.sh" \
  put config/crew-harness "$inherit_bytes" "$inherit_hash" 2 \
  < "$TMP_ROOT/inherit-complete" >/dev/null
printf 'stale inherited payload\n' > "$TMP_ROOT/inherit-stale"
inherit_stale_bytes=$(LC_ALL=C wc -c < "$TMP_ROOT/inherit-stale" | tr -d ' ')
inherit_stale_hash=$(sha256_file "$TMP_ROOT/inherit-stale")
if FM_HOME="$PROTOCOL_HOME" "$REMOTE_ROOT/bin/fm-remote-inherit.sh" \
  put config/crew-harness "$inherit_stale_bytes" "$inherit_stale_hash" 1 \
  < "$TMP_ROOT/inherit-stale" >/dev/null 2>&1; then
  fail "remote inheritance accepted a superseded payload generation"
fi
cmp -s "$TMP_ROOT/inherit-complete" "$PROTOCOL_HOME/config/crew-harness" \
  || fail "superseded inheritance replaced the current payload"
pass "remote inheritance rejects incomplete and superseded payload generations"

# Add one local route to prove mixed fleets remain parseable and projected.
mkdir -p "$LOCAL_HOME/data" "$LOCAL_HOME/state" "$LOCAL_HOME/config" "$LOCAL_HOME/projects" "$LOCAL_HOME/bin"
printf 'local\n' > "$LOCAL_HOME/.fm-secondmate-home"
printf 'fixture\n' > "$LOCAL_HOME/AGENTS.md"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$LOCAL_HOME/data/backlog.md"
cat >> "$PARENT/data/secondmates.md" <<EOF
- local - Local delivery (home: $LOCAL_HOME; scope: local work; projects: alpha; added 2026-08-02)
EOF
remote_env "$ROOT/bin/fm-home-seed.sh" validate >/dev/null || fail "mixed local and remote registry validation failed"
pass "mixed local and remote routes validate without migration"

printf 'wrong\n' > "$REMOTE_HOME/.fm-secondmate-home"
if FM_HOME="$REMOTE_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  "$REMOTE_ROOT/bin/fm-remote-secondmate-control.sh" launch ios codex pool-model-a - herdr \
  > "$TMP_ROOT/launch-bad-home.out" 2>&1; then
  fail "host control accepted an invalid secondmate home"
fi
assert_grep 'relaunch_failure=prelaunch' "$TMP_ROOT/launch-bad-home.out" \
  "host home validation did not confirm prelaunch failure"
printf 'ios\n' > "$REMOTE_HOME/.fm-secondmate-home"
if FM_HOME="$REMOTE_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  "$REMOTE_ROOT/bin/fm-remote-secondmate-control.sh" launch ios codex pool-model-a ultra herdr \
  > "$TMP_ROOT/launch-bad-effort.out" 2>&1; then
  fail "host control accepted unsupported native effort"
fi
assert_grep 'relaunch_failure=prelaunch' "$TMP_ROOT/launch-bad-effort.out" \
  "native effort validation did not confirm prelaunch failure"
pass "host launch validation confirms refusal before any agent starts"

# Launch on the remote home's own configured backend. Parent metadata records
# host placement separately from that backend and arms the reply source.
printf 'pi\n' > "$PARENT/config/crew-harness"
if [ "$WATCHER_ONLY" = 1 ]; then
  if [ "$SPAWN_RECOVERY_ONLY" = 1 ]; then
    printf '{"pools":[{"name":"shared","capacity":1,"models":["pool-model-a"]}]}\n' > "$PARENT/config/fleet-seats"
    remote_env "$ROOT/bin/fm-fleet-seats.sh" serve-remotes >/dev/null || fail "recovery policy could not be confirmed"
    # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
    remote_env bash -c '
      "$1/bin/fm-fleet-seats.sh" reserve ios --generation prepared-recovery --kind secondmate \
        --harness codex --model pool-model-a --holder-pid "$$" >/dev/null
    ' _ "$ROOT" || fail "could not reserve the abandoned initial launch"
  fi
  if [ "$SPAWN_RECOVERY_ONLY" = 1 ]; then
    out=$(remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --model pool-model-a) || fail "recovery fixture launch failed: $out"
  else
    out=$(remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate) || fail "watcher fixture launch failed: $out"
  fi
  if [ "$SPAWN_RECOVERY_ONLY" = 1 ]; then
    recovery_ledger=$(remote_env "$ROOT/bin/fm-fleet-seats.sh" show ios)
    assert_equals reclaimed "$(printf '%s\n' "$recovery_ledger" | jq -r '.incarnations[] | select(.generation == "prepared-recovery") | .lifecycle')" "abandoned initial launch was not reclaimed"
    assert_equals true "$(printf '%s\n' "$recovery_ledger" | jq '[.incarnations[] | select(.lifecycle == "confirmed")] | length == 1 and (.[0] | .previous_generation == null and .route.spawn_gen == .generation and .route.target != null)')" "recovered launch did not bind its own host generation without a predecessor"
    bound_generation=$(printf '%s\n' "$recovery_ledger" | jq -r '.incarnations[] | select(.lifecycle == "confirmed") | .generation')
    out=$(remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --model pool-model-a) || fail "retry with the bound host predecessor failed: $out"
    recovery_ledger=$(remote_env "$ROOT/bin/fm-fleet-seats.sh" show ios)
    assert_equals true "$(printf '%s\n' "$recovery_ledger" | jq --arg g "$bound_generation" '(.incarnations | last | .previous_generation == $g and .lifecycle == "released") and ([.incarnations[] | select(.lifecycle == "confirmed") | .generation] == [$g])')" "retry failed to preserve the host-bound generation and release its unused candidate"
    pass "initial remote launch recovery never names a never-dispatched host predecessor"
    exit 0
  fi
else
launches_before_inherit=0
[ ! -f "$HERDR_LOG" ] || launches_before_inherit=$(grep -c '^tab create' "$HERDR_LOG" || true)
if FM_FAKE_SSH_MODE=inherit-partial remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate \
  > "$TMP_ROOT/spawn-inherit-partial.out" 2>&1; then
  fail "remote spawn launched after ambiguous partial inheritance"
fi
launches_after_inherit=0
[ ! -f "$HERDR_LOG" ] || launches_after_inherit=$(grep -c '^tab create' "$HERDR_LOG" || true)
[ "$launches_before_inherit" -eq "$launches_after_inherit" ] \
  || fail "remote spawn reached launch after ambiguous partial inheritance"
assert_absent "$PARENT/state/ios.meta" "failed remote inheritance published launch metadata"
printf '{"pools":[{"name":"shared","capacity":1,"models":["pool-model-a"]},{"name":"other","capacity":1,"models":["pool-model-b"]}]}\n' \
  > "$PARENT/config/fleet-seats"
remote_env "$ROOT/bin/fm-fleet-seats.sh" serve-remotes >/dev/null \
  || fail "remote seat policy could not be confirmed before launch"
ios_seats() { remote_env "$ROOT/bin/fm-fleet-seats.sh" show ios; }
ios_latest() {  # the counted incarnation, else the most recent terminal one
  ios_seats | jq -r '(([.incarnations[] | select(.lifecycle == "reserved" or .lifecycle == "confirmed")] | last)
    // (.incarnations | last)) | .generation + " " + .lifecycle'
}
# The host is now pooled: a launch that does not come through the parent's
# seat operation is refused before anything is touched.
if remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh launch ios codex pool-model-a - herdr \
  > "$TMP_ROOT/launch-unaccounted.out" 2>&1; then
  fail "a pooled host accepted a supervisor launch with no parent seat operation"
fi
assert_grep "parent's seat operation" "$TMP_ROOT/launch-unaccounted.out" \
  "the unaccounted host launch was not refused by name"
if FM_FAKE_SSH_MODE=launch-prelaunch-refusal remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate \
  --model pool-model-a > "$TMP_ROOT/spawn-prelaunch-refusal.out" 2>&1; then
  fail "remote spawn accepted a confirmed prelaunch refusal"
fi
assert_grep 'relaunch_failure=prelaunch' "$TMP_ROOT/spawn-prelaunch-refusal.out" \
  "the remote launch did not reach its confirmed prelaunch refusal"
assert_absent "$PARENT/state/ios.meta" "confirmed prelaunch refusal published metadata"
case "$(ios_latest)" in *" released") ;; *) fail "a token-scoped prelaunch refusal retained its reservation: $(ios_seats)" ;; esac
if FM_FAKE_SSH_MODE=launch-missing-model remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate \
  --model pool-model-a > "$TMP_ROOT/spawn-missing-model.out" 2>&1; then
  fail "remote spawn accepted a route without a confirmed model"
fi
assert_grep 'did not confirm its model' "$TMP_ROOT/spawn-missing-model.out" \
  "a route without a model was not refused before publication"
assert_absent "$PARENT/state/ios.meta" "an unconfirmed model was published to the parent route"
missing_model_gen=$(ios_latest)
case "$missing_model_gen" in *" confirmed") ;; *) fail "a started launch without a confirmed model lost its seat: $(ios_seats)" ;; esac
missing_model_gen=${missing_model_gen%% *}
# The fixture's synthetic agent never ran on the host, so its death receipt
# for that exact operation ends it.
printf '{"schema":"fm-remote-seat-operation.v2","task":"ios","operation":"%s","requested_generation":"%s","actual_generation":"%s","previous_generation":null,"disposition":"dead-after-start","startup_confirmed":true,"old_stopped":false,"route":null,"actual_model":null,"complete":true}\n' \
  "$missing_model_gen" "$missing_model_gen" "$missing_model_gen" > "$TMP_ROOT/missing-model-death.json"
chmod 0600 "$TMP_ROOT/missing-model-death.json"
remote_env "$ROOT/bin/fm-fleet-seats.sh" reconcile-remote ios --generation "$missing_model_gen" \
  --response-file "$TMP_ROOT/missing-model-death.json" >/dev/null \
  || fail "the exact death receipt did not end the unconfirmed launch"
cat > "$FAKEBIN/mv" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do last=\$arg; done
[ "\$last" != "$PARENT/state/ios.meta" ] || exit 1
exec /bin/mv "\$@"
SH
chmod +x "$FAKEBIN/mv"
if PATH="$FAKEBIN:$PATH" remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate \
  --model pool-model-a > "$TMP_ROOT/spawn-publication-failure.out" 2>&1; then
  fail "remote spawn reported success after parent publication failed"
fi
assert_grep 'task record could not be published' "$TMP_ROOT/spawn-publication-failure.out" \
  "the injected parent publication failure was not reached"
assert_absent "$PARENT/state/ios.meta" "failed parent publication unexpectedly published metadata"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = alive ] \
  || fail "the publication failure fixture did not launch a remote agent"
started_gen=$(ios_latest)
case "$started_gen" in *" confirmed") ;; *) fail "the host-confirmed start was not confirmed despite the failed publication: $(ios_seats)" ;; esac
started_gen=${started_gen%% *}
assert_grep "requested_generation=$started_gen" "$REMOTE_HOME/state/parent-route/ios.seat-operation.$started_gen" \
  "the host receipt does not name the parent's operation"
if remote_env "$ROOT/bin/fm-fleet-seats.sh" reserve another --generation g-another1 --harness codex --model pool-model-a \
  --holder-pid "$$" > "$TMP_ROOT/spawn-held-seat.out" 2>&1; then
  fail "an unpublished remote agent lost its primary reservation"
fi
assert_grep 'pool shared is full' "$TMP_ROOT/spawn-held-seat.out" \
  "the unpublished remote agent did not consume the sole seat"
assert_grep 'ios' "$TMP_ROOT/spawn-held-seat.out" \
  "the retained seat did not identify the launched remote supervisor"
# A retry replaces the ledger's confirmed generation, not the stale record: the
# host reports the live agent as existing and launches nothing twice.
if PATH="$FAKEBIN:$PATH" remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate \
  --model pool-model-a > "$TMP_ROOT/spawn-same-model-retry.out" 2>&1; then
  fail "a repeated publication failure was reported as a successful retry"
fi
assert_grep 'task record could not be published' "$TMP_ROOT/spawn-same-model-retry.out" \
  "the matching-model retry did not reach publication"
assert_equals confirmed "$(ios_seats | jq -r --arg g "$started_gen" '.incarnations[] | select(.generation == $g) | .lifecycle')" \
  "the retry disturbed the running generation"
# Transport failure and repeated reconciliation never free the running seat.
if FM_FAKE_SSH_MODE=unreachable remote_env "$ROOT/bin/fm-fleet-seats.sh" reserve uncertain --generation g-uncertain \
  --harness codex --model pool-model-a --holder-pid "$$" \
  > "$TMP_ROOT/spawn-unknown-seat.out" 2>&1; then
  fail "an unavailable remote host freed an unpublished supervisor seat"
fi
assert_grep 'pool shared is full' "$TMP_ROOT/spawn-unknown-seat.out" \
  "unknown remote liveness did not keep the unpublished seat"
remote_env "$ROOT/bin/fm-fleet-seats.sh" reclaim ios --generation "$started_gen" > "$TMP_ROOT/reclaim-live.out" 2>&1 \
  || fail "reconciling a live generation failed: $(cat "$TMP_ROOT/reclaim-live.out")"
assert_equals confirmed "$(ios_seats | jq -r --arg g "$started_gen" '.incarnations[] | select(.generation == $g) | .lifecycle')" \
  "reconciliation freed a live remote supervisor"
rm -f "$PARENT"/state/ios.meta.tmp.*
out=$(remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --model pool-model-a) \
  || fail "the publication repair launch failed: $out"
assert_grep "fleet_seat_generation=$started_gen" "$PARENT/state/ios.meta" \
  "the repaired record does not name the running generation"
if remote_env "$ROOT/bin/fm-fleet-seats.sh" reserve another --generation g-another2 --harness codex --model pool-model-a \
  --holder-pid "$$" > "$TMP_ROOT/spawn-published-seat.out" 2>&1; then
  fail "a published remote supervisor lost its seat"
fi
assert_grep 'pool shared is full' "$TMP_ROOT/spawn-published-seat.out" \
  "the published supervisor did not consume the sole seat"
if out_mismatch=$(remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --model pool-model-b 2>&1); then
  fail "a remote retry reported the unlaunched requested model as successful"
fi
assert_contains "$out_mismatch" 'remains on confirmed model pool-model-a' \
  "the retry did not report the model the host kept running"
assert_equals pool-model-a "$(sed -n 's/^model=//p' "$PARENT/state/ios.meta")" \
  "the retry published its unconfirmed requested model"
if remote_env "$ROOT/bin/fm-fleet-seats.sh" reserve another --generation g-another3 --harness codex --model pool-model-a \
  --holder-pid "$$" > "$TMP_ROOT/spawn-mismatch-shared.out" 2>&1; then
  fail "the confirmed model lost its seat after a mismatched retry"
fi
assert_grep 'pool shared is full' "$TMP_ROOT/spawn-mismatch-shared.out" \
  "the confirmed model was not counted after the retry"
remote_env "$ROOT/bin/fm-fleet-seats.sh" reserve another --generation g-another4 --harness codex --model pool-model-b \
  --holder-pid "$$" > "$TMP_ROOT/spawn-mismatch-other.out" 2>&1 \
  || fail "the unlaunched requested model kept a seat"
rm -f "$PARENT/config/fleet-seats"
remote_env "$ROOT/bin/fm-fleet-seats.sh" serve-remotes >/dev/null \
  || fail "the cleared seat policy could not be delivered"
pass "remote initial launch accounts started, refused, unconfirmed, and republished generations exactly"
default_parent="$TMP_ROOT/default-parent"
mkdir -p "$default_parent/state"
cp -R "$PARENT/config" "$PARENT/data" "$default_parent/"
cp "$PARENT/state/ios.meta" "$default_parent/state/ios.meta"
cp "$PARENT/state/.remote-inherit-ios.generation" "$default_parent/state/.remote-inherit-ios.generation"
default_route_target=$(sed -n 's/^remote_target=//p' "$PARENT/state/ios.meta")
if ! default_out=$(PARENT="$default_parent" FM_FAKE_ROUTE_TARGET="$default_route_target" FM_FAKE_SSH_MODE=launch-default-model \
  remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate 2>&1); then
  fail "an undeclared unpinned remote spawn was refused: $default_out"
fi
assert_not_contains "$default_out" 'requested model' \
  "equivalent default spellings were reported as a model mismatch"
assert_equals '' "$(sed -n 's/^model=//p' "$default_parent/state/ios.meta")" \
  "an unpinned remote route gained an explicit model"
cp "$default_parent/state/.remote-inherit-ios.generation" "$PARENT/state/.remote-inherit-ios.generation"
pass "undeclared unpinned remote spawn preserves default-model behavior"
fi
assert_contains "$out" 'remote=remote-mac backend=herdr' "remote spawn did not report separate host and backend dimensions"
assert_grep 'remote_host=remote-mac' "$PARENT/state/ios.meta" "parent metadata omitted the remote host"
assert_grep 'remote_backend=herdr' "$PARENT/state/ios.meta" "parent metadata omitted the remote-local backend"
assert_grep 'remote_herdr_session=fm-remote' "$PARENT/state/ios.meta" "parent metadata omitted the pinned remote Herdr session"
assert_grep 'remote_target=fm-remote:' "$PARENT/state/ios.meta" "parent metadata did not record an fm-remote endpoint"
assert_grep 'herdr_session=fm-remote' "$REMOTE_HOME/state/parent-route/ios.meta" "remote metadata did not record the pinned Herdr session"
assert_grep '--session fm-remote' "$HERDR_LOG" "remote launch did not target the fm-remote session"
assert_no_grep '--session default' "$HERDR_LOG" "remote launch targeted the interactive default session"
assert_grep 'window=remote:ios' "$PARENT/state/ios.meta" "parent metadata pretended the endpoint was local"
assert_present "$PARENT/state/procevent/remote-reply-ios.source" "remote spawn did not arm its reply source"
publish_healthy_watcher_identity "$PARENT/state" "$PARENT" "$ROOT/bin/fm-watch.sh"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = alive ] \
  || fail "remote endpoint was not projected alive from its own host"
# Herdr reports a native agent state, so the delivery observation resolves
# without the rendered-output fallback a tmux endpoint needs.
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh observe ios)" = idle ] \
  || fail "remote endpoint delivery observation did not execute on its own host"
pass "remote spawn launches on the remote-local backend and records a host-qualified route"

if [ "$WATCHER_ONLY" != 1 ]; then
remote_route_meta="$REMOTE_HOME/state/parent-route/ios.meta"
cp "$remote_route_meta" "$TMP_ROOT/remote-ios-before-default-session.meta"
legacy_pane=$(sed -n 's/^herdr_pane_id=//p' "$remote_route_meta")
awk -v pane="$legacy_pane" '
  /^window=/ { print "window=default:" pane; next }
  /^herdr_session=/ { print "herdr_session=default"; next }
  { print }
' "$TMP_ROOT/remote-ios-before-default-session.meta" > "$remote_route_meta"
cp "$HERDR_LOG" "$TMP_ROOT/herdr-before-default-session.log"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios 2>/dev/null)" = unverified ] \
  || fail "legacy default-session metadata was not classified unverified"
if remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh route ios >/dev/null 2>&1 \
  || remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh send ios probe >/dev/null 2>&1 \
  || remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh key ios Enter >/dev/null 2>&1 \
  || remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh capture ios >/dev/null 2>&1 \
  || remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh observe ios >/dev/null 2>&1 \
  || remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh retire ios --force >/dev/null 2>&1 \
  || remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh launch ios codex - - herdr >/dev/null 2>&1; then
  fail "legacy default-session metadata remained operational"
fi
cmp -s "$TMP_ROOT/herdr-before-default-session.log" "$HERDR_LOG" \
  || fail "legacy default-session metadata caused a Herdr operation"
assert_present "$REMOTE_HOME" "refused legacy retirement removed the remote home"
assert_grep 'herdr_session=default' "$remote_route_meta" "refused legacy retirement rewrote endpoint metadata"

awk -v pane="$legacy_pane" '
  /^window=/ { print "window=default:" pane; next }
  { print }
' "$TMP_ROOT/remote-ios-before-default-session.meta" > "$remote_route_meta"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios 2>/dev/null)" = unverified ] \
  || fail "mismatched fm-remote target was not classified unverified"
cmp -s "$TMP_ROOT/herdr-before-default-session.log" "$HERDR_LOG" \
  || fail "mismatched fm-remote target caused a Herdr operation"
mv -f "$TMP_ROOT/remote-ios-before-default-session.meta" "$remote_route_meta"
pass "legacy and mismatched remote endpoints fail closed before backend access"

cp "$PARENT/state/ios.meta" "$TMP_ROOT/parent-ios-before-nonherdr.meta"
cp "$PARENT/data/secondmates.md" "$TMP_ROOT/registry-before-nonherdr.md"
set +e
FM_FAKE_SSH_MODE=launch-nonherdr-route remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate \
  > "$TMP_ROOT/spawn-nonherdr-route.out" 2>&1
nonherdr_parent_rc=$?
set -e
[ "$nonherdr_parent_rc" -ne 0 ] || fail "parent accepted a non-herdr remote launch route"
assert_grep "remote launch returned backend 'tmux', expected herdr" "$TMP_ROOT/spawn-nonherdr-route.out" \
  "parent refusal did not name the returned remote backend"
cmp -s "$TMP_ROOT/parent-ios-before-nonherdr.meta" "$PARENT/state/ios.meta" \
  || fail "parent rewrote its endpoint metadata after a non-herdr route refusal"
cmp -s "$TMP_ROOT/registry-before-nonherdr.md" "$PARENT/data/secondmates.md" \
  || fail "parent removed or changed the registry route after a non-herdr route refusal"

set +e
FM_FAKE_SSH_MODE=launch-default-session-route remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate \
  > "$TMP_ROOT/spawn-default-session-route.out" 2>&1
default_session_parent_rc=$?
set -e
[ "$default_session_parent_rc" -ne 0 ] || fail "parent accepted an interactive default-session remote route"
assert_grep "remote launch returned Herdr session 'default', expected 'fm-remote'" "$TMP_ROOT/spawn-default-session-route.out" \
  "parent refusal did not name the default session"
cmp -s "$TMP_ROOT/parent-ios-before-nonherdr.meta" "$PARENT/state/ios.meta" \
  || fail "parent rewrote its endpoint metadata after a default-session route refusal"

remote_route_meta="$REMOTE_HOME/state/parent-route/ios.meta"
cp "$remote_route_meta" "$TMP_ROOT/remote-ios-before-legacy.meta"
cat > "$remote_route_meta" <<EOF
window=firstmate:fm-ios
worktree=$REMOTE_HOME
project=$REMOTE_ROOT
harness=codex
kind=secondmate
backend=tmux
EOF
cp "$remote_route_meta" "$TMP_ROOT/remote-ios-legacy-before-refusal.meta"
printf 'fm-ios|%s\n' "$REMOTE_HOME" > "$TMUX_STATE"
set +e
remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh launch ios codex - - herdr \
  > "$TMP_ROOT/legacy-alive-refusal.out" 2>&1
legacy_alive_rc=$?
set -e
[ "$legacy_alive_rc" -ne 0 ] || fail "remote control reused an alive legacy tmux endpoint"
assert_grep "endpoint is recorded on backend 'tmux', expected 'herdr'" "$TMP_ROOT/legacy-alive-refusal.out" \
  "remote refusal did not name the endpoint's recorded backend"
cmp -s "$TMP_ROOT/remote-ios-legacy-before-refusal.meta" "$remote_route_meta" \
  || fail "remote refusal changed the legacy endpoint metadata"
assert_present "$TMUX_STATE" "remote refusal killed the alive legacy endpoint"
cmp -s "$TMP_ROOT/registry-before-nonherdr.md" "$PARENT/data/secondmates.md" \
  || fail "remote legacy refusal removed or changed the registry route"
mv -f "$TMP_ROOT/remote-ios-before-legacy.meta" "$remote_route_meta"
rm -f "$TMUX_STATE"
pass "non-herdr remote endpoints are refused without changing either route"

rm -f "$TMP_ROOT/inherit.entered" "$TMP_ROOT/inherit.release" "$TMP_ROOT/inherit.payload"
cat > "$PARENT/data/captain-shared.md" <<'EOF'
# Shared captain preferences
This file is main-authoritative and maintained by the main firstmate.
It is read-only in secondmate homes and must not be edited there.
Changes return through a marked status document pointer.
stale spawn preference
EOF
FM_FAKE_SSH_MODE=inherit-block remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate \
  > "$TMP_ROOT/spawn-concurrent.out" 2>&1 &
spawn_concurrent=$!
spawn_inherit_wait=0
# Earlier inherited files traverse the worker before captain-shared.md. Allow
# the configured convergence budget, as remote_env does, before timing out.
while [ ! -f "$TMP_ROOT/inherit.entered" ]; do
  kill -0 "$spawn_concurrent" 2>/dev/null || fail "remote spawn exited before its blocked inheritance write"
  spawn_inherit_wait=$((spawn_inherit_wait + 1))
  [ "$spawn_inherit_wait" -le "$(( ${FM_SECONDMATE_CONVERGENCE_TIMEOUT:-900} * 50 ))" ] || fail "remote spawn never reached its blocked inheritance write"
  sleep 0.02
done
cat > "$PARENT/data/captain-shared.md" <<'EOF'
# Shared captain preferences
This file is main-authoritative and maintained by the main firstmate.
It is read-only in secondmate homes and must not be edited there.
Changes return through a marked status document pointer.
current post-spawn preference
EOF
remote_env "$ROOT/bin/fm-config-push.sh" > "$TMP_ROOT/spawn-concurrent-push.out" 2>&1 &
spawn_config_push=$!
sleep 0.2
kill -0 "$spawn_config_push" 2>/dev/null \
  || fail "config push bypassed the active remote spawn inheritance transaction"
touch "$TMP_ROOT/inherit.release"
wait "$spawn_concurrent" || fail "serialized remote spawn failed"
wait "$spawn_config_push" || fail "config push failed after serialized remote spawn"$'\n'"$(cat "$TMP_ROOT/spawn-concurrent-push.out")"
[ "$(tail -1 "$REMOTE_HOME/data/captain-shared.md")" = 'current post-spawn preference' ] \
  || fail "stale spawn inheritance overwrote later config convergence"
pass "remote spawn serializes inheritance through launch publication"

# A normal marked parent request traverses SSH as a durable remote inbox
# record plus a rung doorbell - the payload is never typed into the pane. An
# ambiguous transport (the remote leg executed, then ssh exit 255) is retried
# identically once, and the idempotent remote write lands both executions on
# ONE record; the send reports itself unconfirmed with a correlation-preserving
# resend command, and the expectation resolves only after the correlated remote log
# delta is ingested.
ssh_before_send=$(cat "$SSH_COUNT")
records_before_send=$(find "$PARENT_ROUTE_INBOX" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' ')
set +e
FM_FAKE_SSH_MODE=ambiguous remote_env "$ROOT/bin/fm-send.sh" fm-ios \
  'report the build result' > "$TMP_ROOT/send.out" 2> "$TMP_ROOT/send.err"
send_rc=$?
set -e
[ "$send_rc" -ne 0 ] || fail "ambiguous remote send claimed definite delivery"
assert_grep 'Only the correlation-reusing resend below is idempotent' "$TMP_ROOT/send.err" "ambiguous remote send did not state the correlation-preserving resend boundary"
assert_no_grep 'do not resend' "$TMP_ROOT/send.err" "ambiguous remote send kept the deleted do-not-resend trap"
ssh_after_send=$(cat "$SSH_COUNT")
[ "$ssh_after_send" -eq $((ssh_before_send + 2)) ] \
  || fail "ambiguous remote send was not retried exactly once (ssh calls: $((ssh_after_send - ssh_before_send)))"
records_after_send=$(find "$PARENT_ROUTE_INBOX" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
[ "$records_after_send" -eq $((records_before_send + 1)) ] \
  || fail "the retried remote steer did not dedup onto one new record, went $records_before_send -> $records_after_send"
assert_no_grep 'report the build result' "$HERDR_LOG" "the steer payload was typed into the remote pane"
assert_grep 'Firstmate instruction waiting' "$HERDR_LOG" "the remote doorbell never rang"
CORR=$(newest_remote_inbox_corr)
[ -n "$CORR" ] || fail "remote send did not carry a correlation token"
assert_grep "FM_PENDING_REPLY_EXISTING_CORR=$CORR" "$TMP_ROOT/send.err" "ambiguous remote send did not print its correlation-reusing command"
phase=$(grep '^phase=' "$PARENT/state/pending-replies/$CORR" | cut -d= -f2-)
[ "$phase" = delivery_unknown ] || fail "ambiguous remote send did not preserve its pending expectation"
printf 'done [corr=%s]: remote build passed\n' "$CORR" >> "$REMOTE_HOME/state/parent-replies.status"
SID='remote-reply-ios'
await_reply_result "$PARENT/state/procevent-inbox/$SID.1.result" \
  || fail "remote reply source did not capture the correlated answer"
RESULT="$PARENT/state/procevent-inbox/$SID.1.result"
remote_env "$ROOT/bin/fm-procevent-remote-reply.sh" handle ios 1 "$RESULT" >/dev/null \
  || fail "remote reply ingest failed"
assert_grep "done [corr=$CORR]: remote build passed" "$PARENT/state/ios.status" "correlated remote reply did not reach the parent status channel"
phase=$(grep '^phase=' "$PARENT/state/pending-replies/$CORR" | cut -d= -f2-)
[ "$phase" = resolved ] || fail "correlated remote reply did not resolve the parent expectation"
pass "marked send and routed reply complete through the existing parent correlation owner"
rm -f "$PARENT/state/.wake-queue"

printf '{"revision":2}\n' > "$PARENT/config/crew-dispatch.json"
printf 'grok\n' > "$PARENT/config/crew-harness"
set +e
FM_FAKE_SSH_MODE=inherit-partial remote_env "$ROOT/bin/fm-config-push.sh" \
  > "$TMP_ROOT/config-partial.out" 2>&1
config_partial_rc=$?
set -e
[ "$config_partial_rc" -ne 0 ] || fail "partial remote inheritance claimed complete convergence"
assert_grep '"revision":2' "$REMOTE_HOME/config/crew-dispatch.json" "partial inheritance did not apply its first file"
[ "$(cat "$REMOTE_HOME/config/crew-harness")" != grok ] \
  || fail "partial inheritance unexpectedly applied the failed file"
NUDGE_MARKER="$PARENT/state/.secondmate-nudge-pending/ios.pending"
assert_grep 'remote=1' "$NUDGE_MARKER" "partial inheritance left no durable remote reread marker"
publish_healthy_watcher_identity "$PARENT/state" "$PARENT" "$REMOTE_ROOT/bin/fm-watch.sh"
remote_env "$ROOT/bin/fm-bootstrap.sh" > "$TMP_ROOT/config-partial-retry.out" \
  || fail "bootstrap did not converge partial remote inheritance"
[ "$(cat "$REMOTE_HOME/config/crew-harness")" = grok ] \
  || fail "bootstrap did not apply the remaining inherited file"
assert_absent "$NUDGE_MARKER" "bootstrap cleared no remote reread marker after convergence"
PARTIAL_CONFIG_CORR=$(newest_remote_inbox_corr)
[ -n "$PARTIAL_CONFIG_CORR" ] || fail "bootstrap config reread did not carry a correlation token"
printf 'done [corr=%s]: converged inherited config re-read\n' "$PARTIAL_CONFIG_CORR" >> "$REMOTE_HOME/state/parent-replies.status"
await_reply_result "$PARENT/state/procevent-inbox/$SID.2.result" \
  || fail "remote reply source did not capture the converged config acknowledgment"
PARTIAL_CONFIG_RESULT="$PARENT/state/procevent-inbox/$SID.2.result"
remote_env "$ROOT/bin/fm-procevent-remote-reply.sh" handle ios 2 "$PARTIAL_CONFIG_RESULT" >/dev/null \
  || fail "converged remote config acknowledgment was not ingested"
pass "partial remote inheritance retains reread intent through bootstrap convergence"

rm -f "$TMP_ROOT/inherit.entered" "$TMP_ROOT/inherit.release" "$TMP_ROOT/inherit.payload"
cat > "$PARENT/data/captain-shared.md" <<'EOF'
# Shared captain preferences
This file is main-authoritative and maintained by the main firstmate.
It is read-only in secondmate homes and must not be edited there.
Changes return through a marked status document pointer.
stale concurrent preference
EOF
FM_FAKE_SSH_MODE=inherit-block remote_env "$ROOT/bin/fm-config-push.sh" \
  > "$TMP_ROOT/config-concurrent-first.out" 2>&1 &
config_first=$!
inherit_wait=0
while [ ! -f "$TMP_ROOT/inherit.entered" ]; do
  kill -0 "$config_first" 2>/dev/null || fail "first inheritance transaction exited before its blocked write"
  inherit_wait=$((inherit_wait + 1))
  # Match the earlier spawn/inheritance wait: a loaded portable runner can
  # spend several seconds in the remote entrypoint before reaching this write.
  [ "$inherit_wait" -le "$(( ${FM_SECONDMATE_CONVERGENCE_TIMEOUT:-900} * 50 ))" ] || fail "first inheritance transaction never reached its blocked write"
  sleep 0.02
done
cat > "$PARENT/data/captain-shared.md" <<'EOF'
# Shared captain preferences
This file is main-authoritative and maintained by the main firstmate.
It is read-only in secondmate homes and must not be edited there.
Changes return through a marked status document pointer.
current concurrent preference
EOF
remote_env "$ROOT/bin/fm-bootstrap.sh" > "$TMP_ROOT/config-concurrent-second.out" 2>&1 &
config_second=$!
sleep 0.2
kill -0 "$config_second" 2>/dev/null \
  || fail "bootstrap bypassed the active remote inheritance transaction"
touch "$TMP_ROOT/inherit.release"
wait "$config_first" || fail "first serialized inheritance transaction failed"
wait "$config_second" || fail "bootstrap inheritance transaction failed after waiting"
[ "$(tail -1 "$REMOTE_HOME/data/captain-shared.md")" = 'current concurrent preference' ] \
  || fail "later bootstrap convergence was overwritten by stale inherited bytes"
pass "config push and bootstrap serialize remote inheritance convergence"

printf 'codex\n' > "$PARENT/config/crew-harness"
# A failed reread nudge now means the durable remote inbox RECORD could not be
# written (a swallowed doorbell alone no longer fails a recorded steer), so
# the failure is induced by making the remote steering inbox unwritable.
chmod 555 "$PARENT_ROUTE_INBOX"
if remote_env "$ROOT/bin/fm-config-push.sh" > "$TMP_ROOT/config-push-fail.out" 2>&1; then
  chmod 755 "$PARENT_ROUTE_INBOX"
  fail "remote config push claimed success after its reread record could not be written"
fi
if [ ! -f "$NUDGE_MARKER" ]; then
  chmod 755 "$PARENT_ROUTE_INBOX"
  printf 'config push failure output:\n%s\n' "$(cat "$TMP_ROOT/config-push-fail.out")" >&2
  fail "failed remote config reread did not retain a retry marker"
fi
assert_grep 'remote=1' "$NUDGE_MARKER" "remote config reread marker lost its placement"
chmod 755 "$PARENT_ROUTE_INBOX"
remote_env "$ROOT/bin/fm-config-push.sh" > "$TMP_ROOT/config-push-retry.out" \
  || fail "unchanged remote config push did not retry its pending reread"
assert_absent "$NUDGE_MARKER" "successful remote config reread left its retry marker"
assert_grep 'config-reread: sent' "$TMP_ROOT/config-push-retry.out" "remote config reread retry was not reported"
CONFIG_CORR=$(newest_remote_inbox_corr)
[ -n "$CONFIG_CORR" ] || fail "remote config reread did not carry a correlation token"
printf 'done [corr=%s]: inherited config re-read\n' "$CONFIG_CORR" >> "$REMOTE_HOME/state/parent-replies.status"
await_reply_result "$PARENT/state/procevent-inbox/$SID.3.result" \
  || fail "remote reply source did not capture the config reread acknowledgement"
CONFIG_RESULT="$PARENT/state/procevent-inbox/$SID.3.result"
remote_env "$ROOT/bin/fm-procevent-remote-reply.sh" handle ios 3 "$CONFIG_RESULT" >/dev/null \
  || fail "remote config reread acknowledgement was not ingested"
pass "remote inherited config retains and retries a failed live reread nudge"

resolve_ios_pending() {
  local pending_record pending_corr pending_result pending_seq before_results candidate pending_seen handle_out handle_rc
  for pending_record in "$PARENT/state/pending-replies"/*; do
    [ -f "$pending_record" ] || continue
    [ "$(grep '^task_id=' "$pending_record" | cut -d= -f2-)" = ios ] || continue
    [ "$(grep '^phase=' "$pending_record" | cut -d= -f2-)" != resolved ] || continue
    pending_corr=$(basename "$pending_record")
    before_results=$(find "$PARENT/state/procevent-inbox" -name "$SID.*.result" -print 2>/dev/null | LC_ALL=C sort)
    printf 'done [corr=%s]: concurrent inherited data re-read\n' "$pending_corr" \
      >> "$REMOTE_HOME/state/parent-replies.status"
    if [ "$(reply_owner)" != live ]; then
      remote_env "$ROOT/bin/fm-procevent.sh" start "$SID" >/dev/null 2>&1 &
    fi
    pending_seen=0
    pending_result=
    for _ in $(seq 1 800); do
      for candidate in "$PARENT/state/procevent-inbox/$SID".*.result; do
        [ -f "$candidate" ] || continue
        printf '%s\n' "$before_results" | grep -Fxq -- "$candidate" && continue
        [ -f "${candidate%.result}.handled" ] || continue
        pending_result=$candidate
        break
      done
      if [ -n "$pending_result" ]; then
        pending_seen=1
        break
      fi
      sleep 0.05
    done
    [ "$pending_seen" -eq 1 ] \
      || fail "remote reply source did not capture a concurrent inheritance acknowledgment"
    pending_seq=${pending_result%.result}
    pending_seq=${pending_seq##*.}
    handle_rc=0
    handle_out=$(remote_env "$ROOT/bin/fm-procevent-remote-reply.sh" handle ios "$pending_seq" "$pending_result" 2>&1) \
      || handle_rc=$?
    [ "$handle_rc" -eq 0 ] \
      || fail "concurrent inheritance acknowledgment was not ingested (exit $handle_rc): $handle_out"
  done
}
resolve_ios_pending

# Structured fleet state comes from each home's published ledger. The remote
# host is explicit, and the local route remains alongside it.
FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LOCAL_HOME" \
  "$ROOT/bin/fm-home-summary-refresh.sh" >/dev/null \
  || fail "local fixture did not publish its home ledger"
remote_env "$ROOT/bin/fm-on.sh" ios fm-home-summary-refresh.sh >/dev/null \
  || fail "remote fixture did not publish its home ledger"
SNAPSHOT=$(remote_env "$ROOT/bin/fm-fleet-snapshot.sh" --json)
if ! printf '%s' "$SNAPSHOT" | jq -e '.secondmate_current.records | any(.id == "ios" and .remote == true and .host == "remote-mac" and .provenance.selected == "structured-home")' >/dev/null; then
  printf 'secondmate projection:\n%s\n' "$(printf '%s' "$SNAPSHOT" | jq '.secondmate_current')" >&2
  fail "fleet snapshot did not select the remote structured-home projection"
fi
printf '%s' "$SNAPSHOT" | jq -e '.tasks[] | select(.id == "ios") | .paths.home.present == null and .endpoint.agent_alive == "unknown"' >/dev/null \
  || fail "the fleet snapshot performed or invented a remote endpoint-liveness probe"
printf '%s' "$SNAPSHOT" | jq -e '.secondmate_current.records | any(.id == "local" and .remote == false)' >/dev/null \
  || fail "fleet snapshot lost the existing local secondmate route"
pass "fleet snapshot projects mixed local and remote structured state"
rm -f "$PARENT/state/.wake-queue"

# The remote code root updates independently, then the persistent home imports
# and fast-forwards to that host-local commit without touching project clones.
REMOTE_SEED="$TMP_ROOT/firstmate-seed"
git clone -q "file://$REMOTE_ORIGIN" "$REMOTE_SEED"
git -C "$REMOTE_SEED" config user.email test@example.com
git -C "$REMOTE_SEED" config user.name Test
printf 'remote update probe\n' > "$REMOTE_SEED/REMOTE_UPDATE_PROBE"
git -C "$REMOTE_SEED" add REMOTE_UPDATE_PROBE
git -C "$REMOTE_SEED" commit -qm 'advance remote code root'
git -C "$REMOTE_SEED" push -q origin main
UPDATE_OUT=$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh update ios)
assert_contains "$UPDATE_OUT" 'synced:' "remote update did not report a host-local fast-forward"
[ "$(git -C "$REMOTE_HOME" rev-parse HEAD)" = "$(git -C "$REMOTE_ROOT" rev-parse HEAD)" ] \
  || fail "remote persistent home did not fast-forward to its code-root commit"
assert_present "$REMOTE_HOME/REMOTE_UPDATE_PROBE" "remote update did not materialize the code-root commit"
pass "remote update imports and fast-forwards the persistent home on its configured host"

# The remote restart verb is not a second implementation: its host-local leg runs
# the ORDINARY control plane against a record that is plain and local on that
# host. These two refusals can only come from that plane's own pre-stop
# capability tables, and they leave the live agent exactly as it was - which is
# the whole safety property of asking before anything is stopped.
RELAUNCH_UNVERIFIED=$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh \
  relaunch ios notaharness - - 2>&1) && fail "an unverified runtime should refuse a remote restart"
assert_contains "$RELAUNCH_UNVERIFIED" 'unverified remote secondmate harness' \
  "the remote restart verb did not refuse an unverified runtime"
RELAUNCH_ROUTE_META="$REMOTE_HOME/state/parent-route/ios.meta"
cp "$RELAUNCH_ROUTE_META" "$TMP_ROOT/ios-before-relaunch.meta"
mkdir -p "$TMP_ROOT/not-a-checkout"
sed "s|^worktree=.*|worktree=$TMP_ROOT/not-a-checkout|" \
  "$TMP_ROOT/ios-before-relaunch.meta" > "$RELAUNCH_ROUTE_META"
RELAUNCH_CHECKPOINT=$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh \
  relaunch ios codex - - 2>&1) && fail "a restart with no accountable checkout should refuse"
assert_contains "$RELAUNCH_CHECKPOINT" 'refusing to relaunch without a checkout whose unlanded work can be accounted for' \
  "the host-local restart did not reach the control plane's own pre-stop checkpoint"
cp "$TMP_ROOT/ios-before-relaunch.meta" "$RELAUNCH_ROUTE_META"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = alive ] \
  || fail "a refused remote restart must leave the running agent untouched"
pass "the remote restart verb delegates to the host-local control plane and refuses before stopping anything"


rm -f "$TMP_ROOT/doctor.repaired"
: > "$DOCTOR_LOG"
[ "$(FM_FAKE_SSH_MODE=doctor-fixable remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = unreadable ] \
  || fail "the stopped-server fixture did not make the pre-repair endpoint probe unreadable"
launches_before_repair=$(grep -c '^tab create' "$HERDR_LOG" || true)
BOOT_REPAIRED=$(FM_FAKE_SSH_MODE=doctor-fixable remote_env "$ROOT/bin/fm-bootstrap.sh")
[ "$(cat "$DOCTOR_LOG")" = 'doctor-fixable --backend
doctor-fixable --fix
doctor-fixable --backend' ] || fail "liveness did not check, repair, and re-check readiness before probing"$'\n'"$(cat "$DOCTOR_LOG")"
assert_not_contains "$BOOT_REPAIRED" 'SECONDMATE_LIVENESS: secondmate ios:' \
  "successful pre-probe readiness repair produced a liveness failure"
launches_after_repair=$(grep -c '^tab create' "$HERDR_LOG" || true)
[ "$launches_before_repair" -eq "$launches_after_repair" ] \
  || fail "readiness repair introduced a new remote relaunch point"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = alive ] \
  || fail "the endpoint was not probed successfully after readiness repair"
pass "startup repairs remote readiness before probing without relaunching"
fi

# --- ordinary-supervision recovery of a dead remote endpoint -----------------
# The watcher's cadence-gated liveness tick (bin/fm-watch.sh
# secondmate_liveness_tick) drives the same shared probe+relaunch library the
# startup sweep used above: a positively dead remote endpoint relaunches
# through the guarded remote spawn and emits exactly one check wake, while an
# unreachable host is preserved untouched. The tick uses the real fixture
# parent state so the replacement and its seat ledger retain one owner.

remote_route_meta="$REMOTE_HOME/state/parent-route/ios.meta"
WATCH_STATE="$PARENT/state"
# Replace the synthetic healthy watcher identity with the real test watcher,
# and make its first liveness tick due before other supervision sources run.
rm -rf -- "$WATCH_STATE/.watch.lock"
rm -f -- "$WATCH_STATE/.wake-queue" "$WATCH_STATE/.secondmate-liveness-tick"
touch "$WATCH_STATE/home-summary.json"

# A graceful agent exit leaves the pane with no registered agent - the exact
# incident this tick exists for.
ios_pane=$(sed -n 's/^herdr_pane_id=//p' "$remote_route_meta")
[ -n "$ios_pane" ] || fail "the remote route meta did not record its Herdr pane"
jq --arg p "$ios_pane" \
  '.typed |= with_entries(select(.key != $p)) | .working |= with_entries(select(.key != $p))' \
  "$HERDR_STATE" > "$TMP_ROOT/herdr-dead.json" && mv "$TMP_ROOT/herdr-dead.json" "$HERDR_STATE"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = dead ] \
  || fail "the agent-free remote pane did not classify dead"

tabs_before=$(grep -c '^tab create' "$HERDR_LOG" || true)
# The watcher bounds this relaunch itself: its guarded spawn runs under
# FM_SECONDMATE_LIVENESS_TIMEOUT, and either outcome wakes and exits the
# watcher. The leg waits for that same bound plus probe headroom on the wall
# clock, so a slow runner cannot fail a relaunch the watcher still accepts.
watch_relaunch_timeout=120
# exec keeps $! the watcher itself rather than the function's subshell, so a
# kill reaches the process that probes and writes into the fixture root.
set -m
FM_STATE_OVERRIDE="$WATCH_STATE" FM_SECONDMATE_LIVENESS_SECS=1 FM_POLL=1 \
  FM_SECONDMATE_LIVENESS_TIMEOUT="$watch_relaunch_timeout" \
  FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  remote_env exec "$ROOT/bin/fm-watch.sh" \
  > "$TMP_ROOT/watch-liveness.out" 2> "$TMP_ROOT/watch-liveness.err" &
watch_pid=$!
set +m
# Use a wall-clock deadline because each poll forks kill(1); allow the bounded
# relaunch window plus startup headroom on a loaded runner.
watch_exit_budget=$((watch_relaunch_timeout + 30))
watch_exit_deadline=$((SECONDS + watch_exit_budget))
while kill -0 "$watch_pid" 2>/dev/null && [ "$SECONDS" -lt "$watch_exit_deadline" ]; do
  sleep 0.02
done
watch_still_alive=no
kill -0 "$watch_pid" 2>/dev/null && watch_still_alive=yes
if [ "$watch_still_alive" = yes ]; then
  stop_fixture_watcher "$watch_pid" || true
  fail "the watcher did not exit on its auto-relaunch wake within ${watch_exit_budget}s (still alive: yes; pid $watch_pid): stdout: $(cat "$TMP_ROOT/watch-liveness.out" 2>/dev/null); stderr: $(cat "$TMP_ROOT/watch-liveness.err" 2>/dev/null)"
fi
wait "$watch_pid" \
  || fail "the liveness watcher leg exited non-zero: $(cat "$TMP_ROOT/watch-liveness.err")"
watch_pid=''
grep -F 'check: secondmate ios auto-relaunched after remote endpoint dead on its configured host (host=remote-mac)' \
  "$TMP_ROOT/watch-liveness.out" >/dev/null \
  || fail "the dead remote secondmate was not auto-relaunched: $(cat "$TMP_ROOT/watch-liveness.out")"
[ "$(grep -c 'check: secondmate ios auto-relaunched' "$TMP_ROOT/watch-liveness.out")" -eq 1 ] \
  || fail "the remote auto-relaunch did not produce exactly one captain-facing line"
grep -F $'\tcheck\tsecondmate-relaunch-ios-' "$WATCH_STATE/.wake-queue" >/dev/null \
  || fail "the durable auto-relaunch wake row was not queued: $(cat "$WATCH_STATE/.wake-queue" 2>/dev/null)"
grep -F 'relaunched' "$WATCH_STATE/.secondmate-relaunch-ios" >/dev/null \
  || fail "the durable per-mate ledger did not record the relaunch"
tabs_after=$(grep -c '^tab create' "$HERDR_LOG" || true)
[ "$tabs_after" -gt "$tabs_before" ] \
  || fail "the remote relaunch did not create a fresh remote endpoint ($tabs_before -> $tabs_after)"
assert_grep 'remote_host=remote-mac' "$WATCH_STATE/ios.meta" \
  "the watcher relaunch dropped the remote host route"
assert_grep 'herdr_session=fm-remote' "$remote_route_meta" \
  "the watcher relaunch did not re-record the pinned remote Herdr session"
assert_grep '- ios ' "$PARENT/data/secondmates.md" \
  "the watcher relaunch changed the registry route"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = alive ] \
  || fail "the auto-relaunched remote endpoint did not read alive"
if [ -d "$WATCH_STATE/fleet-seats/holders" ]; then
  replacement_gen=$(sed -n 's/^fleet_seat_generation=//p' "$WATCH_STATE/ios.meta")
  remote_env "$ROOT/bin/fm-fleet-seats.sh" show ios | jq -e --arg gen "$replacement_gen" \
    '.incarnations | any(.generation == $gen and .lifecycle == "confirmed")' >/dev/null \
    || fail "the watcher replacement is not confirmed in the parent's seat ledger"
fi
pass "watch liveness: a dead remote secondmate is auto-relaunched on its own host with one wake"

# Host loss mid-supervision is never evidence of death: the same tick on an
# unreachable route probes, preserves, and stays silent.
WATCH_STATE_UNREACHABLE="$TMP_ROOT/watch-liveness-unreachable"
mkdir -p "$WATCH_STATE_UNREACHABLE"
cp "$WATCH_STATE/ios.meta" "$WATCH_STATE_UNREACHABLE/ios.meta"
touch "$WATCH_STATE_UNREACHABLE/home-summary.json"
ssh_before=$(cat "$SSH_COUNT" 2>/dev/null || printf '0')
set -m
FM_FAKE_SSH_MODE=unreachable FM_STATE_OVERRIDE="$WATCH_STATE_UNREACHABLE" \
  FM_SECONDMATE_LIVENESS_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
  FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  remote_env exec "$ROOT/bin/fm-watch.sh" \
  > "$TMP_ROOT/watch-unreachable.out" 2> "$TMP_ROOT/watch-unreachable.err" &
watch_pid=$!
set +m
i=0
processed=0
while [ "$i" -lt 80 ]; do
  kill -0 "$watch_pid" 2>/dev/null \
    || fail "the watcher exited against an unreachable remote secondmate: $(cat "$TMP_ROOT/watch-unreachable.out" "$TMP_ROOT/watch-unreachable.err")"
  if [ "$processed" -eq 0 ] \
    && grep -Fq 'secondmate ios liveness:' "$WATCH_STATE_UNREACHABLE/.watch-triage.log" 2>/dev/null; then
    processed=1
    touch "$TMP_ROOT/watch-unreachable.processed"
  fi
  if [ "$processed" -eq 1 ] \
    && [ "$WATCH_STATE_UNREACHABLE/.last-watcher-beat" -nt "$TMP_ROOT/watch-unreachable.processed" ]; then
    break
  fi
  sleep 0.1
  i=$((i + 1))
done
kill -0 "$watch_pid" 2>/dev/null \
  || fail "the watcher exited against an unreachable remote secondmate: $(cat "$TMP_ROOT/watch-unreachable.out" "$TMP_ROOT/watch-unreachable.err")"
stop_fixture_watcher "$watch_pid" || fail "the unreachable watcher could not be stopped"
watch_pid=''
sleep 1
ssh_after=$(cat "$SSH_COUNT" 2>/dev/null || printf '0')
[ "$ssh_after" -gt "$ssh_before" ] || fail "the unreachable remote endpoint was never probed"
# A watcher that survives this stop keeps probing into the fixture root until
# the EXIT trap races its removal, so prove nothing polls past a few cycles.
touch "$TMP_ROOT/watch-unreachable.stopped"
sleep 3
[ "$(cat "$SSH_COUNT" 2>/dev/null || printf '0')" = "$ssh_after" ] \
  || fail "the stopped unreachable watcher kept probing the remote endpoint"
[ -z "$(find "$WATCH_STATE_UNREACHABLE" -newer "$TMP_ROOT/watch-unreachable.stopped" -print)" ] \
  || fail "the stopped unreachable watcher kept writing its state"
[ ! -s "$WATCH_STATE_UNREACHABLE/.wake-queue" ] \
  || fail "an unreachable remote probe queued a wake: $(cat "$WATCH_STATE_UNREACHABLE/.wake-queue")"
assert_absent "$WATCH_STATE_UNREACHABLE/.secondmate-relaunch-ios" \
  "an unreachable remote probe ledgered a relaunch attempt"
assert_grep 'remote_host=remote-mac' "$WATCH_STATE_UNREACHABLE/ios.meta" \
  "an unreachable remote probe changed the route metadata"
assert_grep '- ios ' "$PARENT/data/secondmates.md" \
  "an unreachable remote probe changed the registry route"
pass "watch liveness: an unreachable remote secondmate is probed, preserved, and never failed over"
[ "$WATCHER_ONLY" != 1 ] || exit 0

# --- a stale herdr client shadowing the one the server accepts --------------
# The remote host's job PATH can resolve an older self-updated herdr ahead of
# the one its running server accepts; the server then refuses every command
# from it with protocol_mismatch. The host-local state read must still reach
# the live endpoint through the accepted client.
make_herdr_client_pair "$TMP_ROOT/client-pair" 0.7.1 14 0.7.5 16
export FM_HERDR_PAIR_DIR="$TMP_ROOT/client-pair"
# The tail after the fixtures supplies only the ordinary toolchain (jq, sed,
# grep, ...); a host can keep it outside /usr/bin (NixOS ships it in
# /run/current-system/sw/bin), so resolve the running jq's directory instead of
# pinning FHS paths. The compatible fixture still precedes it on this PATH, so
# client selection never reaches a package-managed herdr.
system_tools=$(dirname "$(command -v jq)")
SHADOWED_STATE=$(FM_HOME="$REMOTE_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  PATH="$TMP_ROOT/client-pair/stale:$REMOTE_ROOT/bin:$TMP_ROOT/client-pair/tools:$system_tools:/usr/bin:/bin" \
  "$REMOTE_ROOT/bin/fm-remote-secondmate-control.sh" state ios 2>"$TMP_ROOT/shadowed-state.err")
[ "$SHADOWED_STATE" = alive ] \
  || fail "a live endpoint behind a stale shadowing client must still read alive, got: $SHADOWED_STATE ($(cat "$TMP_ROOT/shadowed-state.err"))"
assert_contains "$(cat "$TMP_ROOT/client-pair/stale.log")" 'pane get' "the stale client was not the one the job PATH resolved first"
unset FM_HERDR_PAIR_DIR
pass "the host-local state read steps around a stale shadowing herdr client"

remote_route_meta="$REMOTE_HOME/state/parent-route/ios.meta"
cp "$remote_route_meta" "$TMP_ROOT/remote-ios-before-liveness-legacy.meta"
cp "$PARENT/state/ios.meta" "$TMP_ROOT/parent-ios-before-liveness-legacy.meta"
cp "$PARENT/data/secondmates.md" "$TMP_ROOT/registry-before-liveness-legacy.md"
cat > "$remote_route_meta" <<EOF
window=firstmate:fm-ios
worktree=$REMOTE_HOME
project=$REMOTE_ROOT
harness=codex
kind=secondmate
backend=tmux
EOF
cp "$remote_route_meta" "$TMP_ROOT/remote-ios-liveness-legacy.meta"
printf 'fm-ios|%s\n' "$REMOTE_HOME" > "$TMUX_STATE"
tmux_state_before=$(cat "$TMUX_STATE")
launches_before_legacy=$(grep -c '^tab create' "$HERDR_LOG" || true)
BOOT_LEGACY=$(remote_env "$ROOT/bin/fm-bootstrap.sh")
assert_contains "$BOOT_LEGACY" "SECONDMATE_LIVENESS: secondmate ios: skipped: remote endpoint state is unverified on remote-mac" \
  "liveness accepted an alive legacy remote backend"
cmp -s "$TMP_ROOT/remote-ios-liveness-legacy.meta" "$remote_route_meta" \
  || fail "liveness rewrote the alive legacy endpoint metadata"
cmp -s "$TMP_ROOT/parent-ios-before-liveness-legacy.meta" "$PARENT/state/ios.meta" \
  || fail "liveness rewrote the parent route metadata for an alive legacy endpoint"
cmp -s "$TMP_ROOT/registry-before-liveness-legacy.md" "$PARENT/data/secondmates.md" \
  || fail "liveness changed the registry route for an alive legacy endpoint"
[ "$(cat "$TMUX_STATE")" = "$tmux_state_before" ] \
  || fail "liveness changed or killed the alive legacy endpoint"
launches_after_legacy=$(grep -c '^tab create' "$HERDR_LOG" || true)
[ "$launches_before_legacy" -eq "$launches_after_legacy" ] \
  || fail "liveness relaunched an alive legacy endpoint"
mv -f "$TMP_ROOT/remote-ios-before-liveness-legacy.meta" "$remote_route_meta"
rm -f "$TMUX_STATE"
pass "startup reports alive legacy backends without changing their routes"

# A remote may instead run a rex second mate on that host's persistent personal
# rex server: the parent asks for the backend explicitly, and the remote home's
# own control script launches, states, and reports the rex route.
remote_route_meta="$REMOTE_HOME/state/parent-route/ios.meta"

# A remote still on the herdr-only doctor exits 2 on --backend: a herdr request
# retries bare, a rex request does not, because that remote cannot run rex.
FM_FAKE_SSH_MODE=doctor-old remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --backend herdr >/dev/null \
  || fail "a herdr spawn did not survive the old remote doctor's --backend refusal"
assert_grep 'remote_backend=herdr' "$PARENT/state/ios.meta" \
  "the old-doctor herdr spawn did not record its backend"
cp "$PARENT/state/ios.meta" "$TMP_ROOT/parent-ios-before-old-rex.meta"
if FM_FAKE_SSH_MODE=doctor-old remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --backend rex \
  >"$TMP_ROOT/spawn-rex-old-doctor.out" 2>&1; then
  fail "a rex spawn was accepted by a remote too old to select its backend"
fi
assert_grep 'not ready' "$TMP_ROOT/spawn-rex-old-doctor.out" \
  "the old-doctor rex refusal did not come from readiness"
cmp -s "$TMP_ROOT/parent-ios-before-old-rex.meta" "$PARENT/state/ios.meta" \
  || fail "the refused rex spawn rewrote the recorded route"

# An explicit backend outside {herdr, rex} is refused before any remote call.
ssh_before=$(cat "$SSH_COUNT")
if remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --backend tmux >"$TMP_ROOT/spawn-tmux-backend.out" 2>&1; then
  fail "an unknown remote backend was accepted"
fi
assert_grep 'runs only on the herdr or rex backend' "$TMP_ROOT/spawn-tmux-backend.out" \
  "an unknown remote backend did not fail with the backend refusal"
[ "$(cat "$SSH_COUNT")" = "$ssh_before" ] || fail "an unknown remote backend still made a remote call"

# A rex route reply that breaks the contract at the parent boundary is refused
# and leaves the recorded route untouched: a non-local server, or a target
# whose session half is not the reported session. The reply is judged even
# though the host already has an endpoint recorded for this task.
#
# Each malformed reply is its own launch. The real host launch the reply is
# checked against leaves the refused generation counted in the parent's seat
# ledger, and a second launch of the same task is refused while it is pending,
# so the next case starts from the ledger as it stood before this scenario.
cp -a "$PARENT/state/fleet-seats" "$TMP_ROOT/fleet-seats-before-malformed-replies"
cp "$PARENT/state/ios.meta" "$TMP_ROOT/parent-ios-pre-launch.meta"
if FM_FAKE_SSH_MODE=launch-rex-bad-server-route remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --backend rex \
  >"$TMP_ROOT/spawn-rex-bad-server.out" 2>&1; then
  fail "a rex route naming a non-local server was accepted"
fi
assert_grep 'malformed Rex route metadata' "$TMP_ROOT/spawn-rex-bad-server.out" \
  "a non-local rex server route did not fail with the rex metadata refusal: $(cat "$TMP_ROOT/spawn-rex-bad-server.out" 2>/dev/null)"
cmp -s "$TMP_ROOT/parent-ios-pre-launch.meta" "$PARENT/state/ios.meta" \
  || fail "a refused rex server route rewrote the recorded route"
rm -rf "$PARENT/state/fleet-seats"
cp -a "$TMP_ROOT/fleet-seats-before-malformed-replies" "$PARENT/state/fleet-seats"
if FM_FAKE_SSH_MODE=launch-rex-mismatched-route remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --backend rex \
  >"$TMP_ROOT/spawn-rex-mismatched.out" 2>&1; then
  fail "a rex route whose target did not match its session was accepted"
fi
assert_grep 'malformed Rex route metadata' "$TMP_ROOT/spawn-rex-mismatched.out" \
  "a session-mismatched rex route did not fail with the rex metadata refusal: $(cat "$TMP_ROOT/spawn-rex-mismatched.out" 2>/dev/null)"
cmp -s "$TMP_ROOT/parent-ios-pre-launch.meta" "$PARENT/state/ios.meta" \
  || fail "a refused rex session route rewrote the recorded route"
rm -rf "$PARENT/state/fleet-seats"
cp -a "$TMP_ROOT/fleet-seats-before-malformed-replies" "$PARENT/state/fleet-seats"
pass "remote secondmate backend selection is strict on both sides of the boundary"

# The remote host itself launches on rex: with no recorded endpoint (a
# never-launched route) the remote control script runs the host-local spawn on
# the remote's own rex server and both sides record the rex route.
#
# Getting there is a backend migration, not a file deletion. The herdr endpoint
# the policy-opt-out launch left running is still the counted predecessor of
# this route, and the parent refuses to reserve a replacement until it can
# resolve a counted generation (bin/fm-spawn.sh "REMOTE SUPERVISORS"), so the
# endpoint is retired on its own host and its generation is settled on that
# host's destruction proof - the same evidence bin/fm-teardown.sh feeds the
# release. Deleting the endpoint record alone would leave a generation the host
# can no longer bind to a route, which is exactly what the reclaim refuses.
install_remote_rex_fixture "$REMOTE_ROOT" "$REX_FAKE" "unix://$REX_FAKE/rex.sock" codex
# The current endpoint is still herdr, so a rex request is refused until the
# existing route is retired through the host's lifecycle contract. This refusal
# must preserve the parent route, host route, and counted predecessor.
cp "$PARENT/state/ios.meta" "$TMP_ROOT/parent-ios-before-rex-migration.meta"
cp "$remote_route_meta" "$TMP_ROOT/remote-ios-before-rex-migration.meta"
predecessor_generation=$(sed -n 's/^fleet_seat_generation=//p' "$PARENT/state/ios.meta")
[ -n "$predecessor_generation" ] || fail "the herdr predecessor has no recorded fleet-seat generation"
if remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --backend rex \
  >"$TMP_ROOT/spawn-rex-before-retirement.out" 2>&1; then
  fail "a rex launch replaced the live herdr endpoint without explicit retirement"
fi
assert_grep "endpoint is recorded on backend 'herdr', expected 'rex'" \
  "$TMP_ROOT/spawn-rex-before-retirement.out" \
  "the rex refusal did not identify the existing herdr route: $(cat "$TMP_ROOT/spawn-rex-before-retirement.out" 2>/dev/null)"
cmp -s "$TMP_ROOT/parent-ios-before-rex-migration.meta" "$PARENT/state/ios.meta" \
  || fail "the refused rex migration rewrote the parent route"
cmp -s "$TMP_ROOT/remote-ios-before-rex-migration.meta" "$remote_route_meta" \
  || fail "the refused rex migration rewrote the host route"
seat_state=$(remote_env "$ROOT/bin/fm-fleet-seats.sh" show ios) \
  || fail "the counted herdr predecessor could not be read after the rex refusal"
jq -e --arg generation "$predecessor_generation" \
  '.incarnations[] | select(.generation == $generation and .lifecycle == "confirmed")' \
  <<<"$seat_state" >/dev/null \
  || fail "the refused rex migration lost the counted herdr predecessor"
retire_out=$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh retire ios 2>&1) \
  || fail "the counted herdr endpoint refused retirement before the rex handoff: $retire_out"
case "$retire_out" in
  *seat_retirement=*) ;;
  *) fail "the herdr endpoint retirement published no destruction proof: $retire_out" ;;
esac
printf '%s\n' "${retire_out#*seat_retirement=}" > "$TMP_ROOT/rex-handoff-retirement.json"
chmod 0600 "$TMP_ROOT/rex-handoff-retirement.json"
while IFS= read -r counted_gen; do
  [ -n "$counted_gen" ] || continue
  remote_env "$ROOT/bin/fm-fleet-seats.sh" release ios --generation "$counted_gen" \
    --reason teardown --response-file "$TMP_ROOT/rex-handoff-retirement.json" >/dev/null \
    || fail "the rex handoff left counted generation $counted_gen counted"
done <<EOF_COUNTED
$(remote_env "$ROOT/bin/fm-fleet-seats.sh" show ios | jq -r \
  '.incarnations[] | select(.lifecycle == "reserved" or .lifecycle == "confirmed") | .generation')
EOF_COUNTED
[ ! -e "$remote_route_meta" ] || fail "the retired herdr endpoint kept its host record"
# The remote home is replaced below, so the reply stream the parent cursor
# tracks is new. Retire the old channel before re-provisioning; otherwise the
# first delta from the new home is correctly escalated as a continuity break
# and the channel stays stopped instead of following the replacement route.
remote_env "$ROOT/bin/fm-procevent-remote-reply.sh" retire ios >/dev/null \
  || fail "the retired remote endpoint's reply channel did not retire"
FM_SECONDMATE_CHARTER='Own iOS delivery on the build Mac.' \
FM_SECONDMATE_SCOPE='iOS implementation and Xcode validation' \
  remote_env "$ROOT/bin/fm-remote-home-seed.sh" ios remote-mac "$REMOTE_ROOT" "$REMOTE_HOME" alpha \
  >/dev/null || fail "the remote home was not re-provisioned for the rex handoff"
if ! remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --backend rex \
  >"$TMP_ROOT/spawn-rex-legit.out" 2>&1; then
  fail "a remote rex secondmate launch was refused: $(cat "$TMP_ROOT/spawn-rex-legit.out" 2>/dev/null)"
fi
assert_grep 'remote_backend=rex' "$PARENT/state/ios.meta" "the rex launch did not record its backend"
assert_grep 'remote_rex_session_id=session:' "$PARENT/state/ios.meta" "the rex launch did not record its session"
assert_grep 'remote_rex_server=unix://' "$PARENT/state/ios.meta" "the rex launch did not record its server"
assert_grep 'remote_target=' "$PARENT/state/ios.meta" "the rex launch did not record its target"
assert_grep 'backend=rex' "$remote_route_meta" "the remote endpoint record did not record the rex backend"
assert_grep 'rex_server=unix://' "$remote_route_meta" "the remote endpoint record did not record the rex server"
assert_grep 'rex_session_id=session:' "$remote_route_meta" "the remote endpoint record did not record the rex session"
[ "$(jq '[.sessions[] | select((.windows[0].blocks | length) > 0)] | length' "$REX_FAKE/state.json")" -ge 1 ] \
  || fail "the remote rex launch did not create its own session"
jq -e '.sessions[] | select(.label | startswith("2ndmate-ios-"))' "$REX_FAKE/state.json" >/dev/null \
  || fail "the remote rex launch did not use the secondmate home's per-home session"
assert_grep ' send -s ' "$REX_FAKE/log" "the remote rex launch did not deliver its launch text"
assert_grep 'fm-ios' "$REX_FAKE/sent" "the remote rex launch delivered no launch-source text"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = alive ] \
  || fail "the rex endpoint was not projected alive from its own host"
route=$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh route ios)
assert_contains "$route" 'backend=rex' "the remote route did not report rex"
assert_contains "$route" 'rex_session_id=session:' "the remote route did not report its rex session"
assert_contains "$route" 'rex_server=unix://' "the remote route did not report its rex server"
pass "the remote control plane launches, states, and reports a rex route"

# A rex route pinned to a server that is not this host's local unix socket is
# refused by every verb and classified unverified by the state probe.
cp "$remote_route_meta" "$TMP_ROOT/remote-ios-rex-good.meta"
awk '/^rex_server=/{print "rex_server=tcp://127.0.0.1:7299"; next} {print}' \
  "$remote_route_meta" > "$remote_route_meta.new"
mv -f "$remote_route_meta.new" "$remote_route_meta"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = unverified ] \
  || fail "a non-local rex server record was not classified unverified"
if remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh route ios >/dev/null 2>&1; then
  fail "a non-local rex server record stayed operational for route"
fi
if remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh launch ios codex - - rex >/dev/null 2>&1; then
  fail "a non-local rex server record accepted a launch"
fi
mv -f "$TMP_ROOT/remote-ios-rex-good.meta" "$remote_route_meta"

# The parent's startup liveness probe keeps a live rex route alive and reports
# a recorded/remote backend mismatch instead of migrating it.
BOOT_REX=$(remote_env "$ROOT/bin/fm-bootstrap.sh")
assert_not_contains "$BOOT_REX" 'SECONDMATE_LIVENESS: secondmate ios:' \
  "the full sweep did not keep the live rex route alive"
cp "$PARENT/state/ios.meta" "$TMP_ROOT/parent-ios-rex-good.meta"
awk '/^remote_backend=/{print "remote_backend=herdr"; next} {print}' \
  "$PARENT/state/ios.meta" > "$PARENT/state/ios.meta.new"
mv -f "$PARENT/state/ios.meta.new" "$PARENT/state/ios.meta"
BOOT_DRIFT=$(remote_env "$ROOT/bin/fm-bootstrap.sh")
assert_contains "$BOOT_DRIFT" "runs on backend 'rex', but this home recorded 'herdr'" \
  "the full sweep did not report the recorded/remote backend drift"
mv -f "$TMP_ROOT/parent-ios-rex-good.meta" "$PARENT/state/ios.meta"

# A named key reaches the rex endpoint through its recorded route: the parent's
# fm-send crosses to the remote key verb, which must address the rex block from
# that host's endpoint record rather than as a bare tmux-looking target.
: > "$REX_FAKE/keys"
remote_env "$ROOT/bin/fm-send.sh" fm-ios --key Escape >"$TMP_ROOT/send-rex-key.out" 2>&1 \
  || fail "a key was not sent to the remote rex secondmate: $(cat "$TMP_ROOT/send-rex-key.out")"
grep -qx escape "$REX_FAKE/keys" || fail "the remote rex endpoint never received the Escape key"
pass "a key reaches a remote rex secondmate through its recorded endpoint"

# Recovery keeps the recorded backend: once the rex agent exits, the startup
# sweep relaunches the mate on rex again, never on the herdr default.
rex_target_before=$(sed -n 's/^remote_target=//p' "$PARENT/state/ios.meta" | tail -1)
herdr_launches_before=$(grep -c '^tab create' "$HERDR_LOG" || true)
rm -f "$REX_FAKE/agent-blocks"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = dead ] \
  || fail "the exited rex agent was not projected dead from its own host"
BOOT_REX_DEAD=$(FM_BOOTSTRAP_VERBOSE_FACTS=1 remote_env "$ROOT/bin/fm-bootstrap.sh")
assert_not_contains "$BOOT_REX_DEAD" 'SECONDMATE_LIVENESS: secondmate ios:' \
  "the dead rex secondmate was not relaunched cleanly"
assert_contains "$BOOT_REX_DEAD" 'secondmate ios relaunched after remote endpoint dead' \
  "the dead rex secondmate was not reported relaunched"
assert_grep 'remote_backend=rex' "$PARENT/state/ios.meta" "recovery moved the rex secondmate off its recorded backend"
assert_grep 'backend=rex' "$remote_route_meta" "recovery rewrote the remote endpoint onto another backend"
[ "$(sed -n 's/^remote_target=//p' "$PARENT/state/ios.meta" | tail -1)" != "$rex_target_before" ] \
  || fail "recovery did not record a fresh rex endpoint"
[ "$(grep -c '^tab create' "$HERDR_LOG" || true)" = "$herdr_launches_before" ] \
  || fail "recovery launched the rex secondmate into herdr"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = alive ] \
  || fail "the relaunched rex endpoint did not read alive"
pass "liveness recovery relaunches a remote rex secondmate on rex"

# A stopped remote rex server stays stopped under every control-plane probe:
# Rex starts a missing server as exit-empty, which remote readiness refuses and
# cannot repair while it answers. Once a persistent server is started, the
# startup sweep relaunches the mate on it.
"$REMOTE_ROOT/bin/rex" server stop >/dev/null || fail "the fake remote rex server did not stop"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = unreadable ] \
  || fail "a stopped remote rex server was not projected unreadable"
if remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh launch ios codex - - rex >/dev/null 2>&1; then
  fail "a launch over a stopped remote rex server was accepted"
fi
[ -f "$REX_FAKE/down" ] || fail "a remote control-plane probe started the stopped rex server"
"$REMOTE_ROOT/bin/rex" server start >/dev/null || fail "the fake remote rex server did not start"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = missing ] \
  || fail "the restarted rex server did not prove the old block missing"
BOOT_REX_RESTARTED=$(FM_BOOTSTRAP_VERBOSE_FACTS=1 remote_env "$ROOT/bin/fm-bootstrap.sh")
assert_contains "$BOOT_REX_RESTARTED" 'secondmate ios relaunched after remote endpoint missing' \
  "the rex secondmate was not relaunched onto the restarted persistent server"
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = alive ] \
  || fail "the rex secondmate relaunched onto the restarted server did not read alive"
pass "remote rex control-plane probes never start a stopped server, and recovery follows a persistent start"

# Retirement contract: neither close nor home deletion is authorized without
# an answering server whose identity matches the launch record. Exercise both
# ordinary and forced retirement; observing only a refusal would miss a close
# that happened before the refusal.
cp "$REX_FAKE/state.json" "$TMP_ROOT/rex-before-refused-retire.json"
for server_failure in repointed unreadable unreachable; do
  case "$server_failure" in
    repointed) printf 'unix:///other/rex.sock\n' > "$REX_FAKE/endpoint" ;;
    unreadable) touch "$REX_FAKE/whoami-fail" ;;
    unreachable) touch "$REX_FAKE/unreachable" ;;
  esac
  for retire_force in '' --force; do
    : > "$REX_FAKE/log"
    if remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh retire ios ${retire_force:+"$retire_force"} \
      > "$TMP_ROOT/rex-refused-retire.out" 2>&1; then
      fail "rex retirement accepted $server_failure server ($retire_force)"
    fi
    assert_present "$REMOTE_HOME" "refused rex retirement deleted the home"
    assert_grep 'restore access to the recorded Rex server' "$TMP_ROOT/rex-refused-retire.out" \
      "refused rex retirement omitted the human action"
    assert_no_grep 'block close' "$REX_FAKE/log" "refused rex retirement attempted to close the block"
    cmp -s "$TMP_ROOT/rex-before-refused-retire.json" "$REX_FAKE/state.json" \
      || fail "refused rex retirement changed running sessions"
  done
  printf 'unix://%s/rex.sock\n' "$REX_FAKE" > "$REX_FAKE/endpoint"
  rm -f "$REX_FAKE/whoami-fail" "$REX_FAKE/unreachable"
done
[ "$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh state ios)" = alive ] \
  || fail "the rex agent did not survive refused retirement"
pass "rex retirement refuses server drift and unreadable or unreachable identity without closing or deleting"

# The earlier herdr endpoint was retired before the rex handoff, so return to a
# fresh live herdr endpoint before the shared-session sibling and retirement
# cases below: settle the rex generation through its host proof, replace the
# remote home, and launch herdr as the ordinary replacement.
rex_retire_out=$(remote_env "$ROOT/bin/fm-on.sh" ios fm-remote-secondmate-control.sh retire ios 2>&1) \
  || fail "the rex endpoint refused retirement before returning to herdr: $rex_retire_out"
case "$rex_retire_out" in
  *seat_retirement=*) ;;
  *) fail "the rex endpoint retirement published no destruction proof: $rex_retire_out" ;;
esac
printf '%s\n' "${rex_retire_out#*seat_retirement=}" > "$TMP_ROOT/rex-to-herdr-retirement.json"
chmod 0600 "$TMP_ROOT/rex-to-herdr-retirement.json"
while IFS= read -r counted_gen; do
  [ -n "$counted_gen" ] || continue
  remote_env "$ROOT/bin/fm-fleet-seats.sh" release ios --generation "$counted_gen" \
    --reason teardown --response-file "$TMP_ROOT/rex-to-herdr-retirement.json" >/dev/null \
    || fail "the herdr return left counted generation $counted_gen counted"
done <<EOF_COUNTED
$(remote_env "$ROOT/bin/fm-fleet-seats.sh" show ios | jq -r \
  '.incarnations[] | select(.lifecycle == "reserved" or .lifecycle == "confirmed") | .generation')
EOF_COUNTED
[ ! -e "$remote_route_meta" ] || fail "the retired rex endpoint kept its host record"
remote_env "$ROOT/bin/fm-procevent-remote-reply.sh" retire ios >/dev/null \
  || fail "the retired rex endpoint's reply channel did not retire"
FM_SECONDMATE_CHARTER='Own iOS delivery on the build Mac.' \
FM_SECONDMATE_SCOPE='iOS implementation and Xcode validation' \
  remote_env "$ROOT/bin/fm-remote-home-seed.sh" ios remote-mac "$REMOTE_ROOT" "$REMOTE_HOME" alpha \
  >/dev/null || fail "the remote home was not re-provisioned for the herdr return"
if ! remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate --backend herdr \
  >"$TMP_ROOT/spawn-herdr-return.out" 2>&1; then
  fail "a remote herdr secondmate launch was refused after the rex section: $(cat "$TMP_ROOT/spawn-herdr-return.out" 2>/dev/null)"
fi
assert_grep 'remote_backend=herdr' "$PARENT/state/ios.meta" \
  "the herdr return did not record its backend"
assert_grep 'backend=herdr' "$remote_route_meta" \
  "the herdr return did not record the remote herdr route"
pass "a remote secondmate may run on rex with strict route validation both ways"

# Host loss never creates a local replacement. Remove both the published ledger
# and its parent-side cache so the structured-home read degrades explicitly;
# endpoint liveness remains the startup supervisor's concern.
rm -f -- "$REMOTE_HOME/state/home-summary.json"
rm -rf -- "$PARENT/state/secondmate-summary-cache"
launches_before=$(grep -c '^tab create' "$HERDR_LOG" || true)
rm -rf -- "$PARENT/state/.watch.lock"
rm -f -- "$PARENT/state/.last-watcher-beat"
BOOT_UNAVAILABLE=$(FM_FAKE_SSH_MODE=unreachable remote_env "$ROOT/bin/fm-bootstrap.sh")
assert_contains "$BOOT_UNAVAILABLE" 'SECONDMATE_LIVENESS: secondmate ios: skipped: remote host unavailable or endpoint state unknown' \
  "bootstrap did not preserve an unreachable remote endpoint as unknown"
UNAVAILABLE=$(FM_FAKE_SSH_MODE=unreachable remote_env "$ROOT/bin/fm-fleet-snapshot.sh" --json)
printf '%s' "$UNAVAILABLE" | jq -e '.secondmate_current.records | any(.id == "ios"
  and .current.state == "unknown" and .provenance.selected != "structured-home"
  and (.current.reason | test("home ledger.*(timed out|missing|unreadable|invalid)")))' >/dev/null \
  || fail "unreachable no-ledger remote home did not degrade to explicit unknown state"
printf '%s' "$UNAVAILABLE" | jq -e '.tasks[] | select(.id == "ios") | .paths.home.present == null and .endpoint.agent_alive == "unknown"' >/dev/null \
  || fail "unreachable remote endpoint liveness was not left to supervision"
rm -f "$PARENT/state/.wake-queue"
launches_after=$(grep -c '^tab create' "$HERDR_LOG" || true)
[ "$launches_before" -eq "$launches_after" ] || fail "unreachable projection attempted a replacement launch"
assert_present "$PARENT/state/ios.meta" "unreachable readiness removed the parent route metadata"
assert_grep '- ios ' "$PARENT/data/secondmates.md" "unreachable readiness removed the registry route"
pass "unreachable no-ledger remote state remains explicit with no local respawn or failover"

# Retirement delegates its safety check to the remote home. An in-flight child
# record refuses cleanup and preserves both machines' durable routes.
# A sibling remote secondmate workspace shares fm-remote and must survive every
# refusal and the eventual successful retirement of ios.
# This fixture overrides FM_ROOT for transport, so teardown's root-owned guard
# sees the fixture root rather than the source script path used by fm-send.
publish_healthy_watcher_identity "$PARENT/state" "$PARENT" "$REMOTE_ROOT/bin/fm-watch.sh"
resolve_ios_pending
SIBLING_CREATE=$("$REMOTE_ROOT/bin/herdr" workspace create --cwd "$REMOTE_ROOT" \
  --label 2ndmate-macos --no-focus --session fm-remote)
SIBLING_WORKSPACE=$(printf '%s' "$SIBLING_CREATE" | jq -r '.result.workspace.workspace_id')
SIBLING_PANE=$(printf '%s' "$SIBLING_CREATE" | jq -r '.result.root_pane.pane_id')
[ -n "$SIBLING_WORKSPACE" ] && [ "$SIBLING_WORKSPACE" != null ] \
  || fail "the shared-session sibling fixture did not create a workspace"
[ -n "$SIBLING_PANE" ] && [ "$SIBLING_PANE" != null ] \
  || fail "the shared-session sibling fixture did not create a pane"
printf 'kind=ship\n' > "$REMOTE_HOME/state/child.meta"
rm -rf "$PARENT/state/procevent"
: > "$PARENT/state/procevent"
if remote_env "$ROOT/bin/fm-teardown.sh" ios >/dev/null 2>&1; then
  fail "remote retirement ignored in-flight child work"
fi
assert_present "$REMOTE_HOME" "refused remote retirement removed the home"
assert_present "$PARENT/state/ios.meta" "refused remote retirement removed parent metadata"
assert_grep '- ios ' "$PARENT/data/secondmates.md" "refused remote retirement removed the route"
rm -f "$PARENT/state/procevent"
mkdir "$PARENT/state/procevent"
remote_env "$ROOT/bin/fm-bootstrap.sh" >/dev/null \
  || fail "bootstrap failed while repairing a preserved remote reply source"
assert_present "$PARENT/state/procevent/remote-reply-ios.source" \
  "bootstrap did not repair reply registration after retirement rollback"
resolve_ios_pending
rm -f "$REMOTE_HOME/state/child.meta"
mkdir -p "$PARENT/data/handoff"
ln -s "$TMP_ROOT/missing-outbox-target" "$PARENT/data/handoff/ios.outbox.md"
if remote_env "$ROOT/bin/fm-teardown.sh" ios >/dev/null 2>&1; then
  fail "remote retirement accepted an unsafe backlog outbox"
fi
assert_present "$REMOTE_HOME" "unsafe backlog outbox retirement removed the remote home"
rm -f "$PARENT/data/handoff/ios.outbox.md"
mkdir -p "$TMP_ROOT/external-pending"
printf 'task_id=ios\nphase=resolved\n' > "$TMP_ROOT/external-pending/escape"
mv "$PARENT/state/pending-replies" "$PARENT/state/pending-replies.safe"
ln -s "$TMP_ROOT/external-pending" "$PARENT/state/pending-replies"
if remote_env "$ROOT/bin/fm-teardown.sh" ios >/dev/null 2>&1; then
  fail "remote retirement accepted a symlinked pending-replies directory"
fi
assert_present "$REMOTE_HOME" "unsafe pending-replies retirement removed the remote home"
assert_present "$TMP_ROOT/external-pending/escape" "unsafe retirement removed an external pending reply"
rm -f "$PARENT/state/pending-replies"
mv "$PARENT/state/pending-replies.safe" "$PARENT/state/pending-replies"
retired_wake_corr=$(FM_HOME="$PARENT" bash -c '
  . "$1"
  fm_pending_reply_create "$2" "$2/state" ios "New routed work is in your backlog."
' _ "$ROOT/bin/fm-pending-reply-lib.sh" "$PARENT") \
  || fail "could not seed remote receiver wake retirement state"
retired_wake_rec="$PARENT/state/pending-replies/$retired_wake_corr"
FM_HOME="$PARENT" bash -c '
  . "$1"
  fm_pending_reply_set "$2" phase resolved
  fm_pending_reply_set "$2" delivered_epoch 1
' _ "$ROOT/bin/fm-pending-reply-lib.sh" "$retired_wake_rec" \
  || fail "could not settle remote receiver wake retirement state"
printf 'confirmed:%s\n' "$retired_wake_corr" > "$PARENT/state/.backlog-handoff-ios.wake-pending"
printf '%s\tattempt\n' "$(date +%s)" > "$PARENT/state/.secondmate-relaunch-ios"
printf '%s\tdead\n' "$(date +%s)" > "$PARENT/state/.secondmate-relaunch-bound-ios"
liveness_lock="$PARENT/state/.secondmate-liveness-ios.lock"
# The link is published before the claim finishes; signal only after acquire.
# shellcheck disable=SC2016 # Positional parameters expand in the child shell.
( STATE="$PARENT/state" exec bash -c '. "$1" && fm_lock_acquire_wait "$2" && touch "$3" && exec sleep 120' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$liveness_lock" "$TMP_ROOT/liveness.entered" ) &
liveness_holder_pid=$!
liveness_wait=0
while [ ! -f "$TMP_ROOT/liveness.entered" ]; do
  kill -0 "$liveness_holder_pid" 2>/dev/null || fail "liveness lock holder exited before acquiring the lock"
  liveness_wait=$((liveness_wait + 1))
  [ "$liveness_wait" -le 250 ] || fail "liveness lock holder never acquired the lock"
  sleep 0.02
done
liveness_owner=$liveness_holder_pid
[ "$(cat "$liveness_lock/pid" 2>/dev/null)" = "$liveness_owner" ] \
  || fail "liveness lock holder did not own its acquired lock"
if remote_env "$ROOT/bin/fm-teardown.sh" ios > "$TMP_ROOT/teardown-liveness-busy.out" 2>&1; then
  fail "remote retirement proceeded under an active liveness episode"
fi
assert_grep 'liveness check is in progress for ios' "$TMP_ROOT/teardown-liveness-busy.out" \
  "a liveness-busy retirement did not ask for a retry"
assert_present "$REMOTE_HOME" "a liveness-busy retirement removed the remote home"
assert_present "$PARENT/state/ios.meta" "a liveness-busy retirement removed parent metadata"
assert_grep '- ios ' "$PARENT/data/secondmates.md" "a liveness-busy retirement removed the registry route"
[ "$(cat "$liveness_lock/pid" 2>/dev/null)" = "$liveness_owner" ] \
  || fail "a liveness-busy retirement removed or took the episode's lock"
kill "$liveness_holder_pid" 2>/dev/null || true
wait "$liveness_holder_pid" 2>/dev/null || true
handoff_lock="$PARENT/state/.backlog-handoff-ios.lock"
FM_HOME="$PARENT" /bin/bash -c '
  . "$1"
  fm_lock_acquire_wait "$2"
  touch "$3"
  while [ ! -f "$4" ]; do sleep 0.02; done
  fm_lock_release "$2"
' _ "$ROOT/bin/fm-wake-lib.sh" "$handoff_lock" "$TMP_ROOT/handoff.entered" \
  "$TMP_ROOT/handoff.release" &
handoff_holder_pid=$!
handoff_wait=0
while [ ! -f "$TMP_ROOT/handoff.entered" ]; do
  kill -0 "$handoff_holder_pid" 2>/dev/null || fail "handoff lock holder exited before acquiring the route lock"
  handoff_wait=$((handoff_wait + 1))
  [ "$handoff_wait" -le 250 ] || fail "handoff lock holder never acquired the route lock"
  sleep 0.02
done
rm -f "$TMUX_STATE" "$TMP_ROOT/launch.entered" "$TMP_ROOT/launch.release"
FM_FAKE_SSH_MODE=launch-block remote_env "$ROOT/bin/fm-spawn.sh" ios --secondmate \
  > "$TMP_ROOT/spawn-retirement.out" 2>&1 &
spawn_retirement_pid=$!
launch_wait=0
# The respawn performs readiness, inheritance, and fleet-seat reconciliation
# jobs before launch. Allow the configured convergence budget plus the remote
# seat wait bound, as for the inheritance barriers, under a loaded CI runner.
while [ ! -f "$TMP_ROOT/launch.entered" ]; do
  kill -0 "$spawn_retirement_pid" 2>/dev/null || fail "remote respawn exited before its blocked launch"
  launch_wait=$((launch_wait + 1))
  [ "$launch_wait" -le "$(( ${FM_SECONDMATE_CONVERGENCE_TIMEOUT:-900} * 50 + 4500 ))" ] || fail "remote respawn never reached its blocked launch"

  sleep 0.02
done
# Both opt-in archives must cover the parent-side records on the real remote path.
touch "$PARENT/config/status-archive"
record_export_root="$TMP_ROOT/record-export"
printf '%s\n' "$record_export_root" > "$PARENT/config/record-export-root"
printf 'working: remote task history\ndone: remote task complete\n' > "$PARENT/state/ios.status"
mkdir -p "$PARENT/state/ios.inbox/handled"
printf 'pending remote steer\n' > "$PARENT/state/ios.inbox/001.msg"
printf 'handled remote steer\n' > "$PARENT/state/ios.inbox/handled/002.msg"
grep '^- ios ' "$PARENT/data/secondmates.md" > "$TMP_ROOT/remote-route.saved"
mv "$REMOTE_ROOT/bin/fm-teardown.sh" "$REMOTE_ROOT/bin/fm-teardown-real.sh"
cat > "$REMOTE_ROOT/bin/fm-teardown.sh" <<'SH'
#!/usr/bin/env bash
"$(dirname "$0")/fm-teardown-real.sh" "$@" || exit "$?"
printf 'warning: treehouse return left pool slot 3 (/remote/slot-3) dirty or unverified; the pool lost this slot. Remaining paths:\n' >&2
printf '  ?? left-behind-clone/\n' >&2
exit 4
SH
chmod +x "$REMOTE_ROOT/bin/fm-teardown.sh"
FM_FAKE_SSH_MODE=retire-lost-slot remote_env "$ROOT/bin/fm-teardown.sh" ios \
  > "$TMP_ROOT/teardown-serialized.out" 2> "$TMP_ROOT/teardown-serialized.err" &
teardown_pid=$!
sleep 0.2
kill -0 "$teardown_pid" 2>/dev/null || fail "remote retirement bypassed an active remote respawn"
assert_present "$REMOTE_HOME" "remote retirement removed the home during an active remote respawn"
touch "$TMP_ROOT/launch.release"
if ! wait "$spawn_retirement_pid"; then
  printf 'serialized respawn output:\n%s\n' "$(cat "$TMP_ROOT/spawn-retirement.out")" >&2
  fail "serialized remote respawn failed"
fi
# Pin the archive fixture generation only after the respawn has finished
# publishing metadata, so the exporter sees exactly one spawn_gen.
awk -F= '$1 != "spawn_gen"' "$PARENT/state/ios.meta" > "$TMP_ROOT/remote-meta.tmp"
printf 'spawn_gen=remote-retirement-test\n' >> "$TMP_ROOT/remote-meta.tmp"
mv -- "$TMP_ROOT/remote-meta.tmp" "$PARENT/state/ios.meta"
cp "$PARENT/state/ios.status" "$TMP_ROOT/remote-status.expected"
cp "$PARENT/state/ios.meta" "$TMP_ROOT/remote-meta.saved"
sleep 0.2
kill -0 "$teardown_pid" 2>/dev/null || fail "remote retirement bypassed an active backlog handoff"
touch "$TMP_ROOT/handoff.release"
wait "$handoff_holder_pid" || fail "handoff lock holder failed to release"
teardown_rc=0
wait "$teardown_pid" || teardown_rc=$?
mv "$REMOTE_ROOT/bin/fm-teardown-real.sh" "$REMOTE_ROOT/bin/fm-teardown.sh"
if [ "$teardown_rc" -ne 4 ]; then
  printf 'serialized retirement output:\n%s\n%s\n' "$(cat "$TMP_ROOT/teardown-serialized.out")" \
    "$(cat "$TMP_ROOT/teardown-serialized.err")" >&2
  fail "remote retirement with a lost child slot did not exit 4 (exit $teardown_rc)"
fi
assert_grep 'teardown ios complete (remote ' "$TMP_ROOT/teardown-serialized.out" \
  "remote retirement with a lost child slot did not report its local completion on stdout"
assert_grep 'pool slot 3 (/remote/slot-3) dirty or unverified; the pool lost this slot' "$TMP_ROOT/teardown-serialized.err" \
  "remote retirement did not forward the remote lost-slot warning"
assert_grep 'left-behind-clone' "$TMP_ROOT/teardown-serialized.err" \
  "remote retirement did not forward the lost slot's remaining paths"
assert_no_grep 'teardown ios ' "$TMP_ROOT/teardown-serialized.err" \
  "remote retirement forwarded remote completion text to stderr"
assert_absent "$REMOTE_HOME" "remote retirement did not remove the remote home"
assert_absent "$PARENT/state/ios.meta" "remote retirement did not remove parent metadata"
assert_absent "$PARENT/state/.backlog-handoff-ios.wake-pending" \
  "remote retirement left receiver wake state that could poison a replacement route"
assert_absent "$retired_wake_rec" "remote retirement left the retired receiver wake correlation"
assert_absent "$PARENT/state/.secondmate-relaunch-ios" \
  "remote retirement left the relaunch ledger a same-id replacement would inherit"
assert_absent "$PARENT/state/.secondmate-relaunch-bound-ios" \
  "remote retirement left the relaunch park marker a same-id replacement would inherit"
assert_absent "$liveness_lock" "remote retirement left its liveness lock behind"
assert_no_grep '- ios ' "$PARENT/data/secondmates.md" "remote retirement did not remove the registry route"
jq -e --arg workspace "$SIBLING_WORKSPACE" --arg pane "$SIBLING_PANE" '
  any(.workspaces[]; .workspace_id == $workspace and .label == "2ndmate-macos")
  and any(.tabs[]; .workspace_id == $workspace and .pane_id == $pane)
' "$HERDR_STATE" >/dev/null \
  || fail "remote retirement removed the sibling secondmate workspace or pane from fm-remote"
assert_no_grep 'session stop' "$HERDR_LOG" "remote retirement stopped the shared fm-remote session"
assert_no_grep 'server stop' "$HERDR_LOG" "remote retirement stopped the shared fm-remote server"
pass "remote retirement refuses child work, then removes only its own endpoint while a shared-session sibling survives"
cmp -s "$TMP_ROOT/remote-status.expected" "$PARENT/data/ios/status.log" \
  || fail "remote retirement lost the parent-side status history"
assert_absent "$PARENT/state/ios.status" "remote retirement left the archived status live"
pass "remote retirement archives the complete parent-side status log when enabled"
remote_spawn_gen=$(awk -F= '$1 == "spawn_gen" { print substr($0, index($0, "=") + 1) }' "$TMP_ROOT/remote-meta.saved")
remote_record_archive="$record_export_root/archive/ios/$remote_spawn_gen"
cmp -s "$TMP_ROOT/remote-meta.saved" "$remote_record_archive/meta" \
  || fail "remote retirement lost the parent-side metadata export"
cmp -s "$TMP_ROOT/remote-status.expected" "$remote_record_archive/status" \
  || fail "remote retirement lost the parent-side status export"
assert_grep 'pending remote steer' "$remote_record_archive/inbox/001.msg" \
  "remote retirement lost a pending inbox export"
assert_grep 'handled remote steer' "$remote_record_archive/inbox/handled/002.msg" \
  "remote retirement lost a handled inbox export"
assert_present "$remote_record_archive/manifest.v1.json" "remote retirement did not commit the record export manifest"
pass "remote retirement commits parent-side metadata, status, and inbox records before cleanup"

cp "$TMP_ROOT/remote-meta.saved" "$PARENT/state/ios.meta"
cat "$TMP_ROOT/remote-route.saved" >> "$PARENT/data/secondmates.md"
cp "$TMP_ROOT/remote-status.expected" "$PARENT/state/ios.status"
mv "$PARENT/data/ios" "$TMP_ROOT/status-archive.saved"
ln -s "$TMP_ROOT/status-archive.saved" "$PARENT/data/ios"
archive_retry_rc=0
remote_env "$ROOT/bin/fm-teardown.sh" ios > "$TMP_ROOT/archive-retry.out" 2> "$TMP_ROOT/archive-retry.err" || archive_retry_rc=$?
expect_code 1 "$archive_retry_rc" "unsafe local archive must retain the remote route"
assert_grep 'unsafe status archive directory' "$TMP_ROOT/archive-retry.err" "retirement did not reach status archival"
assert_present "$PARENT/state/ios.meta" "failed archival lost the retry metadata"
assert_grep '- ios ' "$PARENT/data/secondmates.md" "failed archival lost the retry registry route"
rm "$PARENT/data/ios"
mv "$TMP_ROOT/status-archive.saved" "$PARENT/data/ios"
archive_retry_rc=0
remote_env "$ROOT/bin/fm-teardown.sh" ios > "$TMP_ROOT/archive-retry-ok.out" 2> "$TMP_ROOT/archive-retry-ok.err" \
  || archive_retry_rc=$?
expect_code 4 "$archive_retry_rc" "archive repair retry must replay the retained retirement exit"
assert_absent "$PARENT/state/ios.meta" "successful retirement retry retained metadata"
assert_no_grep '- ios ' "$PARENT/data/secondmates.md" "successful retry retained the registry route"
pass "remote retirement retains its route through a failed local archive and succeeds on retry"

# Reconcile an already-retired remote home with no parent-side status. Holding
# an unrelated presentation lock proves the no-op without risking an unbounded
# hang if that fast path regresses.
mv "$PARENT/data/ios" "$TMP_ROOT/remote-archive.saved"
cp "$TMP_ROOT/remote-meta.saved" "$PARENT/state/ios.meta"
cat "$TMP_ROOT/remote-route.saved" >> "$PARENT/data/secondmates.md"
mkdir -p "$PARENT/state/.status-presentation-lock"
printf '%s\n' "$$" > "$PARENT/state/.status-presentation-lock/pid"
printf 'neighbor\tidentity\t0\t0\n' > "$PARENT/state/.status-presentation-cursor"
cp "$PARENT/state/.status-presentation-cursor" "$TMP_ROOT/remote-cursor.expected"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"
remote_noop_rc=0
remote_env fm_run_timed 60 "$ROOT/bin/fm-teardown.sh" ios \
  > "$TMP_ROOT/remote-noop.out" 2> "$TMP_ROOT/remote-noop.err" || remote_noop_rc=$?
expect_code 4 "$remote_noop_rc" "missing-status retirement must replay the retained retirement exit"
assert_grep 'teardown ios complete (remote ' "$TMP_ROOT/remote-noop.out" "no-op did not drive remote retirement"
cmp -s "$TMP_ROOT/remote-cursor.expected" "$PARENT/state/.status-presentation-cursor" \
  || fail "remote no-op rewrote the neighboring cursor"
assert_present "$PARENT/state/.status-presentation-lock" "remote no-op acquired another presenter's lock"
assert_absent "$PARENT/data/ios" "remote no-op created an empty archive directory"
assert_absent "$PARENT/state/ios.meta" "remote no-op retained stale parent metadata"
assert_absent "$REMOTE_HOME" "remote no-op recreated the retired remote home"
pass "remote missing-status retirement remains lock-free with archival enabled"

# An absent home accepts exactly the retire dispatcher's arguments, and an
# invalid option still fails with usage instead of reporting a retirement.
remote_control_retire() { # <args...>
  FM_HOME="$REMOTE_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
    "$REMOTE_ROOT/bin/fm-remote-secondmate-control.sh" retire "$@"
}
retired_rc=0
remote_control_retire ios --force > "$TMP_ROOT/retired-force.out" 2>&1 || retired_rc=$?
[ "$retired_rc" -eq 0 ] || fail "forced retirement of an absent home failed ($retired_rc): $(cat "$TMP_ROOT/retired-force.out")"
assert_grep 'already-retired: ios' "$TMP_ROOT/retired-force.out" "forced retirement of an absent home was not a no-op"
bogus_rc=0
remote_control_retire ios --bogus > "$TMP_ROOT/retired-bogus.out" 2>&1 || bogus_rc=$?
[ "$bogus_rc" -eq 2 ] || fail "an invalid retire option on an absent home did not fail with usage (exit $bogus_rc)"
assert_grep 'fm-remote-secondmate-control.sh retire <id> [--force]' "$TMP_ROOT/retired-bogus.out" "an invalid retire option did not print usage"
assert_no_grep 'already-retired' "$TMP_ROOT/retired-bogus.out" "an invalid retire option reported a retirement"
assert_absent "$REMOTE_HOME" "retiring an absent home recreated it"
pass "an absent remote home retires only with the dispatcher's arguments and is never recreated"

echo "ALL TESTS PASSED"
