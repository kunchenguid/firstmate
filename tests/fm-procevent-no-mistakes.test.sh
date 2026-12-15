#!/usr/bin/env bash
# Public adapter/runner regression: one detached attachment delivers an advisory
# gate or CI-ready return to its task inbox, without worker-side polling.
set -u
# An inherited NM_HOME pins every read to that home and bypasses the home
# resolver, which would make the ambient-daemon case below vacuous.
unset NM_HOME
# Arm confirms the detached listener within this window and returns as soon as
# it claims the source; the 3s default flakes on a heavily loaded host.
export FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=60
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-pipeline-wait)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
FAKE=$(fm_fakebin "$TMP_ROOT/fake")
fm_test_fake_tmux_send "$FAKE"
# The stub lives apart from the other fakes, standing in for a per-user bin
# directory such as ~/.local/bin that a runner's environment may not search.
USERBIN="$TMP_ROOT/userbin"
mkdir -p "$USERBIN"
export PATH="$USERBIN:$FAKE:$PATH"
cat > "$USERBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$NM_FIXTURE_ROOT/calls"
case "$*" in
  'axi run --wait 24h') ;;
  'axi')
    if [ -n "${NM_HOME:-}" ] && [ "$NM_HOME" = "$NM_FIXTURE_ROOT/resolved-home" ] && [ -e "$NM_FIXTURE_ROOT/resolved-overview" ]; then
      cat "$NM_FIXTURE_ROOT/resolved-overview"; exit 0
    fi
    if [ -e "$NM_FIXTURE_ROOT/overview" ]; then
      cat "$NM_FIXTURE_ROOT/overview"; exit 0
    fi
    awk '
      /^  id:/ && id == "" { id = $2; gsub(/"/, "", id) }
      /^  branch:/ && br == "" { br = $2; gsub(/"/, "", br) }
      /^  status:/ && st == "" { st = $2; gsub(/"/, "", st) }
      /^  head:/ && hd == "" { hd = $2; gsub(/"/, "", hd) }
      END {
        if (id != "" && br != "" && st != "" && hd != "") {
          if (st == "ci" || st == "fixing") st = "running"
          printf "count: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  %s,%s,%s,%s,\"\"\n", id, br, st, hd
        } else {
          printf "count: 0 of 0 total\nruns[0]{id,branch,status,head,pr}:\n"
        }
      }
    ' "$NM_FIXTURE_ROOT/status"
    exit 0 ;;
  'axi status') if [ -n "${NM_HOME:-}" ] && [ "$NM_HOME" = "$NM_FIXTURE_ROOT/resolved-home" ] && [ -e "$NM_FIXTURE_ROOT/resolved-status" ]; then cat "$NM_FIXTURE_ROOT/resolved-status"; exit 0; fi; cat "$NM_FIXTURE_ROOT/status"; [ ! -e "$NM_FIXTURE_ROOT/status-stderr" ] || printf 'SECRET_STDERR_TEXT\n' >&2; exit 0 ;;
  'axi status --run '*)
    args="$*"
    run_id=${args#'axi status --run '}
    if [ -e "$NM_FIXTURE_ROOT/status.$run_id" ]; then cat "$NM_FIXTURE_ROOT/status.$run_id"; exit 0; fi
    cat "$NM_FIXTURE_ROOT/status"; exit 0 ;;
  'axi logs --step ci --run '*' --full')
    args="$*"
    run_id=${args#'axi logs --step ci --run '}
    run_id=${run_id%' --full'}
    if [ -e "$NM_FIXTURE_ROOT/ci-log.$run_id" ]; then cat "$NM_FIXTURE_ROOT/ci-log.$run_id"; exit 0; fi
    cat "$NM_FIXTURE_ROOT/ci-log"; exit 0 ;;
  'daemon status') if [ -n "${NM_HOME:-}" ] && [ "$NM_HOME" = "$NM_FIXTURE_ROOT/resolved-home" ]; then printf '● daemon running\n'; exit 0; fi; cat "$NM_FIXTURE_ROOT/daemon" 2>/dev/null || printf '● daemon running\n'; exit 0 ;;
  *) exit 90 ;;
esac
# The CLI's bare reattach outside the run's submitted or current head.
if [ -e "$NM_FIXTURE_ROOT/refuse" ]; then
  [ ! -e "$NM_FIXTURE_ROOT/attach-extra" ] || printf 'SECRET_ATTACH_TEXT\n' >&2
  printf 'error: "--intent or --intent-file is required to start a run"\n'
  printf 'help[1]: "Pass the user\047s goal with --intent TEXT"\n'
  exit 2
fi
if [ -e "$NM_FIXTURE_ROOT/timeout" ]; then
  rm -f "$NM_FIXTURE_ROOT/timeout"
  printf 'error: wait of 24h0m0s elapsed while driving the run\n'
  printf 'help[1]: "This bounded hold ended; it is not a pipeline failure"\n'
  exit 1
fi
while [ ! -e "$NM_FIXTURE_ROOT/trigger" ]; do
  [ "$SECONDS" -lt 60 ] || exit 75
  sleep 0.05
done
cat "$NM_FIXTURE_ROOT/return"
exit "$(cat "$NM_FIXTURE_ROOT/exit")"
SH
chmod +x "$USERBIN/no-mistakes"
# PATH as a runner without any no-mistakes directory would see it.
RUNNER_PATH=
IFS=: read -r -a path_entries <<< "$PATH"
for dir in "${path_entries[@]}"; do
  [ -x "$dir/no-mistakes" ] || RUNNER_PATH="${RUNNER_PATH:+$RUNNER_PATH:}$dir"
done
PATH=$RUNNER_PATH command -v no-mistakes >/dev/null && fail 'runner PATH fixture still finds no-mistakes'

adapter() { FM_HOME="$HOME_FIXTURE" "$ROOT/bin/fm-procevent-no-mistakes.sh" "$@"; }
runner() { FM_HOME="$HOME_FIXTURE" "$ROOT/bin/fm-procevent.sh" "$@"; }
attaches() { grep -c '^axi run ' "$HOME_FIXTURE/calls"; }
prepare() {
  HOME_FIXTURE="$TMP_ROOT/$1"
  export NM_FIXTURE_ROOT="$HOME_FIXTURE"
  mkdir -p "$HOME_FIXTURE/state" "$HOME_FIXTURE/workdir"
  printf 'window=fmtest:fm-ship\nworktree=%s/workdir\nproject=fmtest\n' "$HOME_FIXTURE" > "$HOME_FIXTURE/state/ship.meta"
  printf '0\n' > "$HOME_FIXTURE/exit"
  : > "$HOME_FIXTURE/calls"
  fm_test_track_procevent_home "$HOME_FIXTURE"
}
await_result() {
  local i=0
  while [ "$i" -lt 1000 ]; do
    for RESULT in "$HOME_FIXTURE/state/procevent-inbox/"*.result; do
      [ -f "$RESULT" ] && return 0
    done
    i=$((i + 1)); sleep 0.05
  done
  fail 'attachment did not capture its return'
}

prepare gate
printf 'gate: review\nfindings[1]{id,action,description}:\n  r1,ask-user,decision required\n' > "$HOME_FIXTURE/return"
out=$(adapter arm ship 2>&1) || fail "arm did not confirm a listener: $out"
case "$out" in *'armed: '*) ;; *) fail "arm returned no confirmed listener: $out" ;; esac
adapter arm ship > "$TMP_ROOT/rearm.out" 2>&1 && fail 'duplicate arm started a second attachment'
FM_HOME="$HOME_FIXTURE/" "$ROOT/bin/fm-procevent-no-mistakes.sh" arm ship \
  > "$TMP_ROOT/alias.out" 2>&1 && fail 'equivalent home spelling started a second attachment'
for f in "$HOME_FIXTURE/state/procevent-inbox/"*.result; do
  [ ! -e "$f" ] || fail 'result appeared before the external condition cleared'
done
: > "$HOME_FIXTURE/trigger"
await_result
[ "$(adapter classify "$RESULT")" = gate ] || fail 'gate was not classified'
adapter read "$RESULT" | grep 'r1,ask-user,decision required' >/dev/null || fail 'finding changed in capture'
SOURCE=${RESULT##*/}; SOURCE=${SOURCE%.*.result}
SEQ=${RESULT%.result}; SEQ=${SEQ##*.}
runner reconcile >/dev/null 2>&1
runner reconcile >/dev/null 2>&1
[ "$(wc -l < "$HOME_FIXTURE/calls" | tr -d ' ')" = 1 ] || fail 'reconcile repeated an attachment with an open result'
set -- "$HOME_FIXTURE/state/ship.inbox/"*.msg
[ "$#" = 1 ] && [ -f "$1" ] || fail 'result did not reach exactly one task inbox record'
REC=$1
grep 'advisory' "$REC" >/dev/null || fail 'completion was not identified as advisory'
[ ! -e "${RESULT%.result}.handled" ] || fail 'capture was acknowledged before worker handling'
# A response-not-sent crash leaves both records recoverable; a later durable
# handling/escalation may acknowledge the source while the inbox still survives.
runner handled "$SOURCE" "$SEQ" >/dev/null || fail 'source acknowledgement failed'
[ -f "$REC" ] || fail 'source acknowledgement removed the unhandled inbox record'
runner reconcile >/dev/null 2>&1
[ -f "$REC" ] || fail 'partial acknowledgement lost the inbox recovery record'
mv "$REC" "$HOME_FIXTURE/state/ship.inbox/handled/"
runner handled "$SOURCE" "$SEQ" >/dev/null || fail 'repeat source acknowledgement failed'
runner reconcile >/dev/null 2>&1
for f in "$HOME_FIXTURE/state/ship.inbox/"*.msg; do [ ! -e "$f" ] || fail 'handled inbox record was resurrected'; done
pass 'gate capture remains recoverable until explicit handling; reconciliation and acknowledgements are idempotent'

prepare timeout-ci
: > "$HOME_FIXTURE/timeout"
printf 'outcome: checks-passed\nhelp[1]:\n  PR https://example.test/owner/repo/pull/1\n' > "$HOME_FIXTURE/return"
out=$(adapter arm ship 2>&1) || fail "CI attachment failed: $out"
: > "$HOME_FIXTURE/trigger"
await_result
[ "$(adapter classify "$RESULT")" = checks-passed ] || fail 'CI readiness waited for a terminal run instead'
[ "$(attaches)" = 2 ] || fail 'elapsed hold did not reattach inside the listener'
pass 'elapsed hold reattaches without a worker turn and CI-ready returns before merge'

for shape in error unknown empty; do
  prepare "$shape"
  case "$shape" in
    error) printf 'error: daemon unavailable\n' > "$HOME_FIXTURE/return"; printf '1\n' > "$HOME_FIXTURE/exit" ;;
    unknown) printf 'unrecognized response\n' > "$HOME_FIXTURE/return" ;;
    empty) : > "$HOME_FIXTURE/return" ;;
  esac
  : > "$HOME_FIXTURE/trigger"
  out=$(adapter arm ship 2>&1) || fail "completed $shape attachment did not arm/capture: $out"
  await_result
  expected=unknown; [ "$shape" != error ] || expected=error
  [ "$(adapter classify "$RESULT")" = "$expected" ] || fail "$shape result was silently treated as running or successful"
  grep 'attachment-exit:' "$RESULT" >/dev/null || fail 'capture omitted the CLI return status'
done
pass 'CLI errors, unknown and empty returns wake visibly with the return status'

prepare invalid
adapter arm missing > "$TMP_ROOT/missing.out" 2>&1 && fail 'missing task endpoint was accepted'
rm -f "$HOME_FIXTURE/state/ship.meta"
printf 'window=fmtest:fm-ship\nworktree=/nonexistent/fm-l3\nproject=fmtest\n' > "$HOME_FIXTURE/state/ship.meta"
adapter arm ship > "$TMP_ROOT/missing-dir.out" 2>&1 && fail 'missing worktree was accepted'
pass 'unusable task routing refuses before a successful wait'

# Run the real watcher reconciliation between registration and readiness, so
# the attachment has already completed when ensure-listening takes its stamp.
prepare precompleted
printf 'outcome: checks-passed\n' > "$HOME_FIXTURE/return"
: > "$HOME_FIXTURE/trigger"
export FM_TEST_REAL_BASH
FM_TEST_REAL_BASH=$(command -v bash)
export FM_TEST_CODE_ROOT="$ROOT"
cat > "$FAKE/bash" <<'SH'
#!/bin/bash
if [ "${1-}" = "$FM_TEST_CODE_ROOT/bin/fm-procevent.sh" ] && [ "${2-}" = ensure-listening ]; then
  [ -z "${NM_REMOVE_BEFORE_LAUNCH-}" ] || rm -f -- "$NM_REMOVE_BEFORE_LAUNCH"
  PATH="${NM_RUNNER_PATH:-$PATH}" "$FM_TEST_REAL_BASH" "$1" reconcile >/dev/null 2>&1 || exit 91
  ready=0
  for ignored in $(seq 1 200); do
    for result in "$NM_FIXTURE_ROOT/state/procevent-inbox/"*.result; do
      [ ! -f "$result" ] || ready=1
    done
    if [ "$ready" -eq 1 ] && [ ! -e "$FM_PROCEVENT_CLAIM_ROOT/${3-}.claim" ]; then break; fi
    ready=0
    sleep 0.05
  done
  [ "$ready" -eq 1 ] || exit 92
  : > "$NM_FIXTURE_ROOT/captured-before-readiness"
fi
exec "$FM_TEST_REAL_BASH" "$@"
SH
chmod +x "$FAKE/bash"
out=$(adapter arm ship 2>&1) || fail "an already-captured completion failed readiness: $out"
[ -e "$HOME_FIXTURE/captured-before-readiness" ] || fail 'readiness race fixture did not complete before the check'
[ "$(wc -l < "$HOME_FIXTURE/calls" | tr -d ' ')" = 1 ] || fail 'readiness restarted a completed attachment'
pass 'a watcher-captured result confirms readiness without starting another attachment'

# The watcher's reconcile, not the arming shell, starts these listeners.
prepare runner-path
printf 'outcome: checks-passed\n' > "$HOME_FIXTURE/return"
: > "$HOME_FIXTURE/trigger"
out=$(NM_RUNNER_PATH=$RUNNER_PATH adapter arm ship 2>&1) || fail "arm failed: $out"
await_result
[ -e "$HOME_FIXTURE/captured-before-readiness" ] || fail 'the reconcile-launched listener fixture did not run'
[ "$(adapter classify "$RESULT")" = checks-passed ] \
  || fail "listener without the arming PATH lost the armed tool: $(cat "$RESULT")"
pass 'a listener started without the tool on PATH runs the one the arming shell found'

prepare relative-path
printf 'outcome: checks-passed\n' > "$HOME_FIXTURE/return"
: > "$HOME_FIXTURE/trigger"
out=$( (cd "$TMP_ROOT" && PATH="userbin:$FAKE:$RUNNER_PATH" NM_RUNNER_PATH=$RUNNER_PATH adapter arm ship) 2>&1) \
  || fail "arm through a relative PATH entry failed: $out"
await_result
[ "$(adapter classify "$RESULT")" = checks-passed ] \
  || fail "a relative arming PATH entry did not survive the worktree change: $(cat "$RESULT")"
pass 'a tool found through a relative PATH entry is still found from the task worktree'

prepare removed
mkdir -p "$HOME_FIXTURE/bin"
cp "$USERBIN/no-mistakes" "$HOME_FIXTURE/bin/no-mistakes"
out=$(PATH="$HOME_FIXTURE/bin:$PATH" NM_RUNNER_PATH=$RUNNER_PATH \
  NM_REMOVE_BEFORE_LAUNCH="$HOME_FIXTURE/bin/no-mistakes" adapter arm ship 2>&1) \
  || fail "arm did not capture the missing-tool return: $out"
await_result
grep -x 'attachment-exit: 127' "$RESULT" >/dev/null || fail "missing tool lost its status: $(cat "$RESULT")"
grep -F "$HOME_FIXTURE/bin/no-mistakes: No such file or directory" "$RESULT" >/dev/null \
  || fail "missing tool was not named: $(cat "$RESULT")"
[ "$(adapter classify "$RESULT")" = error ] || fail 'missing tool was not classified as an error'
runner reconcile >/dev/null 2>&1
runner reconcile >/dev/null 2>&1
set -- "$HOME_FIXTURE/state/procevent-inbox/"*.result
[ "$#" = 1 ] || fail 'a missing tool was retried'
[ ! -s "$HOME_FIXTURE/calls" ] || fail 'a different no-mistakes was substituted for the removed one'
pass 'a tool removed after arming is reported once, by path, without substitution or retry'

prepare not-installed
out=$(PATH="$FAKE:$RUNNER_PATH" adapter arm ship 2>&1) && fail 'arm without the tool was accepted'
case "$out" in *'no-mistakes is not installed'*) ;; *) fail "unclear missing-tool refusal: $out" ;; esac
for f in "$HOME_FIXTURE/state/procevent/"*.source; do [ ! -e "$f" ] || fail 'refused arm left a registration'; done
pass 'arm without the tool refuses plainly and registers nothing'

# Registrations published before the tool path was recorded carry only the
# worktree and must keep attaching through PATH until their next arm.
prepare legacy-argv
printf 'outcome: checks-passed\n' > "$HOME_FIXTURE/return"
: > "$HOME_FIXTURE/trigger"
out=$(adapter listen "$HOME_FIXTURE/workdir" 2>&1) || fail "worktree-only listen failed: $out"
case "$out" in *'outcome: checks-passed'*) ;; *) fail "worktree-only listen did not attach: $out" ;; esac
pass 'a worktree-only registration still attaches through PATH'
rm -f "$FAKE/bash"

# A refused bare reattach is quiet only while this branch's run keeps working.
REAL_SLEEP=$(command -v sleep)
cat > "$FAKE/sleep" <<SH
#!/usr/bin/env bash
[ "\$1" != 60 ] || set -- 1
exec "$REAL_SLEEP" "\$@"
SH
chmod +x "$FAKE/sleep"
REFUSAL='error: "--intent or --intent-file is required to start a run"'
status_running() {  # <ci-step-status>
  cat <<EOF
run:
  id: "RUN1"
  branch: fm/task
  status: running
  head: "abc1234"
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    review,completed,0,0
    ci,$1,0,0
EOF
}
status_gate() { status_running pending; printf 'gate:\n  step: review\n'; }
prepare_refused() {  # <case>
  prepare "$1"
  git init -q -b fm/task "$HOME_FIXTURE/workdir"
  fm_git_identity
  git -C "$HOME_FIXTURE/workdir" commit -q --allow-empty -m base
  : > "$HOME_FIXTURE/refuse"
}
arm_refused() { out=$(adapter arm ship 2>&1) || fail "refused attachment did not arm: $out"; }
still_waiting() {
  local i=0
  while [ "$(attaches)" -lt 2 ]; do
    i=$((i + 1)); [ "$i" -lt 400 ] || fail 'refused attach on a working run did not retry'
    sleep 0.05
  done
  for f in "$HOME_FIXTURE/state/procevent-inbox/"*.result; do
    [ ! -e "$f" ] || fail 'refused attach woke the worker while its run was still working'
  done
}
captured() { adapter read "$RESULT" | grep -F -- "$1" >/dev/null || fail "capture omitted: $1"; }
captured_refusal() {
  [ "$(adapter classify "$RESULT")" = error ] || fail 'refused attach was not classified as an error'
  captured "$REFUSAL"
  captured "local-checkout: branch=fm/task head=$(git -C "$HOME_FIXTURE/workdir" rev-parse HEAD)"
}
read_only_calls() {
  if grep -E -- '--intent|rerun|respond' "$HOME_FIXTURE/calls" >/dev/null; then
    fail 'listener sent an intent, rerun or respond'
  fi
}

prepare_refused refused-gate
status_running pending > "$HOME_FIXTURE/status"
arm_refused
still_waiting
# The listener is polling this file, so publish the new status whole.
status_gate > "$HOME_FIXTURE/status.new"
mv "$HOME_FIXTURE/status.new" "$HOME_FIXTURE/status"
await_result
captured_refusal
captured 'step: review'
set -- "$HOME_FIXTURE/state/procevent-inbox/"*.result
[ "$#" = 1 ] || fail 'refused attach captured more than once'
read_only_calls
pass 'refused attach waits on a working run and captures the refusal with the gate it reaches'

prepare_refused refused-reattach
status_running pending > "$HOME_FIXTURE/status"
printf 'outcome: checks-passed\n' > "$HOME_FIXTURE/return"
: > "$HOME_FIXTURE/trigger"
arm_refused
still_waiting
rm -f "$HOME_FIXTURE/refuse"
await_result
[ "$(adapter classify "$RESULT")" = checks-passed ] || fail 'drive return after a refused attach was not captured'
read_only_calls
pass 'a later accepted attach captures the drive return'

prepare_refused refused-daemon-down
status_running pending > "$HOME_FIXTURE/status"
arm_refused
still_waiting
printf '○ daemon not running\n' > "$HOME_FIXTURE/daemon.new"
mv "$HOME_FIXTURE/daemon.new" "$HOME_FIXTURE/daemon"
await_result
captured_refusal
read_only_calls
pass 'refused attach stops waiting once the daemon is down, though the run record still says running'

for shape in none other-branch terminal; do
  prepare_refused "refused-$shape"
  case "$shape" in
    none) printf 'current_branch: fm/task\nruns_on_current_branch: 0\n' > "$HOME_FIXTURE/status" ;;
    other-branch) status_running pending | sed 's|fm/task|fm/other|' > "$HOME_FIXTURE/status" ;;
    terminal) { status_running completed | sed 's/status: running/status: completed/'; printf 'outcome: passed\n'; } > "$HOME_FIXTURE/status" ;;
  esac
  arm_refused
  await_result
  captured_refusal
  [ "$shape" != terminal ] || captured 'outcome: passed'
  [ "$(attaches)" = 1 ] || fail "$shape: refused attach retried without a working run"
  read_only_calls
done
pass 'refused attach with no working run on this branch wakes at once as an error'

for ci in green no-checks; do
  prepare_refused "refused-ci-$ci"
  status_running running > "$HOME_FIXTURE/status"
  printf 'CI checks running, waiting for results...\n' > "$HOME_FIXTURE/ci-log"
  arm_refused
  still_waiting
  case "$ci" in
    green) printf 'all CI checks passed - still monitoring until merged or closed\n' >> "$HOME_FIXTURE/ci-log" ;;
    no-checks) printf 'no CI checks reported - still monitoring until merged or closed\n' >> "$HOME_FIXTURE/ci-log" ;;
  esac
  await_result
  captured_refusal
  captured "ci-checks: $ci"
  read_only_calls
done
pass 'refused attach returns once the ci monitor reads green or no-checks, without waiting for merge'

# The runner's PATH may lack the armed tool; the refusal reads still use it.
prepare_refused refused-runner-path
printf 'current_branch: fm/task\nruns_on_current_branch: 0\n' > "$HOME_FIXTURE/status"
out=$(PATH=$RUNNER_PATH "$ROOT/bin/fm-procevent-no-mistakes.sh" listen "$HOME_FIXTURE/workdir" "$USERBIN/no-mistakes" 2>&1) \
  || fail "refused listen without the tool on PATH failed: $out"
case "$out" in *'runs_on_current_branch: 0'*) ;; *) fail "refusal status was not read through the armed tool: $out" ;; esac
grep -Fx 'axi status' "$HOME_FIXTURE/calls" >/dev/null || fail 'armed tool did not serve the status read'
read_only_calls
pass 'refusal reads use the armed tool when the runner PATH does not find it'

prepare_refused refused-ambient-down
status_running pending > "$HOME_FIXTURE/status"
mkdir -p "$HOME_FIXTURE/config" "$HOME_FIXTURE/resolved-home"
# shellcheck disable=SC2016 # $NM_FIXTURE_ROOT expands when the resolver runs.
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$NM_FIXTURE_ROOT/resolved-home"\n' > "$HOME_FIXTURE/resolver"
chmod +x "$HOME_FIXTURE/resolver"
printf '%s\n' "$HOME_FIXTURE/resolver" > "$HOME_FIXTURE/config/nm-home-resolver"
printf '○ daemon not running\n' > "$HOME_FIXTURE/daemon"
arm_refused
await_result
captured_refusal
[ "$(attaches)" = 1 ] || fail 'a down ambient daemon was masked by the resolved home daemon'
read_only_calls
pass 'refused attach stops waiting when the ambient daemon is down, even though the resolved daemon is up'

prepare_refused refused-resolved-home-does-not-mask-ambient
printf 'current_branch: fm/task\nruns_on_current_branch: 0\n' > "$HOME_FIXTURE/status"
status_running pending > "$HOME_FIXTURE/resolved-status"
mkdir -p "$HOME_FIXTURE/config" "$HOME_FIXTURE/resolved-home"
# shellcheck disable=SC2016 # $NM_FIXTURE_ROOT expands when the resolver runs.
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$NM_FIXTURE_ROOT/resolved-home"\n' > "$HOME_FIXTURE/resolver"
chmod +x "$HOME_FIXTURE/resolver"
printf '%s\n' "$HOME_FIXTURE/resolver" > "$HOME_FIXTURE/config/nm-home-resolver"
arm_refused
await_result
captured_refusal
captured 'runs_on_current_branch: 0'
[ "$(attaches)" = 1 ] || fail 'an executing run in a resolved home masked an ambient refusal with no run'
read_only_calls
pass 'refused attach does not retry against a run in a different resolved home'

prepare_refused refused-custom-nm-no-path-shadow
printf 'current_branch: fm/task\nruns_on_current_branch: 0\n' > "$HOME_FIXTURE/status"
CUSTOM_NM_DIR="$HOME_FIXTURE/custom-bin"
mkdir -p "$CUSTOM_NM_DIR"
cp "$USERBIN/no-mistakes" "$CUSTOM_NM_DIR/no-mistakes-custom"
chmod +x "$CUSTOM_NM_DIR/no-mistakes-custom"
printf '#!/usr/bin/env bash\n: > "%s/shadowed-awk-called"\nexit 99\n' "$HOME_FIXTURE" > "$CUSTOM_NM_DIR/awk"
chmod +x "$CUSTOM_NM_DIR/awk"
out=$(PATH=$RUNNER_PATH "$ROOT/bin/fm-procevent-no-mistakes.sh" listen "$HOME_FIXTURE/workdir" "$CUSTOM_NM_DIR/no-mistakes-custom" 2>&1) \
  || fail "custom-named armed tool refusal listen failed: $out"
case "$out" in *'runs_on_current_branch: 0'*) ;; *) fail "custom-named armed tool did not serve refusal status: $out" ;; esac
[ ! -e "$HOME_FIXTURE/shadowed-awk-called" ] || fail 'refusal listen mutated PATH and executed an adjacent shadowed command'
read_only_calls
pass 'refusal reads invoke the exact armed executable directly without mutating PATH'

prepare_refused refused-older-live-sibling
status_running pending | sed 's/"RUN1"/"RUN_OLD"/' > "$HOME_FIXTURE/status"
{ status_running completed | sed 's/"RUN1"/"RUN_NEW"/; s/status: running/status: completed/'; printf 'outcome: passed\n'; } > "$HOME_FIXTURE/status.RUN_NEW"
cat > "$HOME_FIXTURE/overview" <<'EOF'
count: 2 of 2 total
runs[2]{id,branch,status,head,pr}:
  RUN_NEW,fm/task,completed,def5678,""
  RUN_OLD,fm/task,running,abc1234,""
EOF
arm_refused
await_result
captured_refusal
captured 'id: RUN_NEW'
captured 'outcome: passed'
[ "$(attaches)" = 1 ] || fail 'an older live sibling masked a newer finished run in branch inventory'
read_only_calls
pass 'refused attach resolves newer finished run from branch inventory instead of retrying an older live sibling'

prepare_refused refused-older-green-sibling
status_running running | sed 's/"RUN1"/"RUN_OLD"/' > "$HOME_FIXTURE/status"
printf 'all CI checks passed - still monitoring until merged or closed\n' > "$HOME_FIXTURE/ci-log.RUN_OLD"
status_running pending | sed 's/"RUN1"/"RUN_NEW"/' > "$HOME_FIXTURE/status.RUN_NEW"
cat > "$HOME_FIXTURE/overview" <<'EOF'
count: 2 of 2 total
runs[2]{id,branch,status,head,pr}:
  RUN_NEW,fm/task,running,def5678,""
  RUN_OLD,fm/task,completed,abc1234,""
EOF
arm_refused
still_waiting
status_gate | sed 's/"RUN1"/"RUN_NEW"/' > "$HOME_FIXTURE/status.RUN_NEW.new"
mv "$HOME_FIXTURE/status.RUN_NEW.new" "$HOME_FIXTURE/status.RUN_NEW"
await_result
captured_refusal
captured 'id: RUN_NEW'
captured 'step: review'
if grep -F 'ci-checks: green' "$RESULT" >/dev/null; then fail 'older sibling green CI marker woke the newer executing run'; fi
read_only_calls
pass 'refused attach keeps waiting on a newer executing run even when bare axi status shows an older green sibling'

prepare_refused refused-ci-unrelated-table-ignored
{ status_running pending; printf '  other[1]{step,status,findings,duration_ms}:\n    ci,running,0,0\n'; } > "$HOME_FIXTURE/status"
printf 'all CI checks passed - still monitoring until merged or closed\n' > "$HOME_FIXTURE/ci-log"
arm_refused
still_waiting
status_gate > "$HOME_FIXTURE/status.new"
mv "$HOME_FIXTURE/status.new" "$HOME_FIXTURE/status"
await_result
captured_refusal
captured 'step: review'
if grep -F 'ci-checks: green' "$RESULT" >/dev/null; then fail 'a ci,running row in an unrelated table triggered an early CI-green wake'; fi
read_only_calls
pass 'ci step status ignores ci,running rows outside the run steps table'

prepare_refused refused-filtered-capture
cat > "$HOME_FIXTURE/overview" <<'EOF'
count: 0 of 0 total
runs[0]{id,branch,status,head,pr}:
EOF
{
  printf 'run:\n  id: RUN_BAD extra\n  id: "RUN1"\n  branch: fm/other\n  status: SECRET_STATUS_X\n  status: ci\n  head: "deadbeef" SECRET_TAIL_TEXT\n  head: SECRET_HEAD trailing\n  head: de"ad"beef\n  head: "abc1234"\n  intent: "SECRET_GOAL_TEXT"\n  step: SECRET_STEP_X\n  steps[8]{step,status,findings,duration_ms}:\n    ci,completed,0,0,SECRET_ROW_TEXT\n    ci,completed,SECRET_COL_TEXT,0\n    review,completed,0,0 SECRET_DUR_TEXT\n    secret-step,completed,123,0\n    ci,SECRET_ROWSTATUS,0,0\n    l\ti\tnt,completed,0,0\n    review,completed,0,0\n    ci,fixing,0,0\n    lint,completed,0,0\nnote: hunter2-secret\n  branch: fm/out-of-section\noutcome: SECRET_OUTCOME trailing\noutcome: passed extra\nruns_on_current_branch: SECRET_RUNS_X\n'
} > "$HOME_FIXTURE/status"
: > "$HOME_FIXTURE/status-stderr"
: > "$HOME_FIXTURE/attach-extra"
arm_refused
await_result
captured_refusal
captured 'id: RUN1'
captured 'branch: fm/other'
captured 'status: ci'
captured 'head: abc1234'
captured '    review,completed,0,0'
captured '    ci,fixing,0,0'
if grep -F 'RUN_BAD' "$RESULT" >/dev/null; then fail 'refusal capture kept a scalar id with trailing tokens'; fi
if grep -F 'deadbeef' "$RESULT" >/dev/null; then fail 'refusal capture kept a scalar head with trailing tokens'; fi
if grep -F 'outcome: passed' "$RESULT" >/dev/null; then fail 'refusal capture kept a scalar outcome with trailing tokens'; fi
if grep -F 'SECRET_GOAL_TEXT' "$RESULT" >/dev/null; then fail 'refusal capture leaked a status intent field'; fi
if grep -F 'hunter2-secret' "$RESULT" >/dev/null; then fail 'refusal capture leaked a free-text status line'; fi
if grep -F 'SECRET_STDERR_TEXT' "$RESULT" >/dev/null; then fail 'refusal capture leaked status stderr'; fi
if grep -F 'SECRET_TAIL_TEXT' "$RESULT" >/dev/null; then fail 'refusal capture leaked text trailing an allowlisted field'; fi
if grep -F 'SECRET_ROW_TEXT' "$RESULT" >/dev/null; then fail 'refusal capture leaked a trailing step-row column'; fi
if grep -F 'SECRET_COL_TEXT' "$RESULT" >/dev/null; then fail 'refusal capture leaked a non-numeric step-row column'; fi
if grep -F 'SECRET_DUR_TEXT' "$RESULT" >/dev/null; then fail 'refusal capture leaked text in a step-row duration'; fi
if grep -F 'secret-step' "$RESULT" >/dev/null; then fail 'refusal capture kept an unknown step name'; fi
if grep -F 'SECRET_OUTCOME' "$RESULT" >/dev/null; then fail 'refusal capture kept a non-enum outcome value'; fi
if grep -F 'SECRET_HEAD' "$RESULT" >/dev/null; then fail 'refusal capture kept a non-hex head value'; fi
if grep -F 'SECRET_STATUS_X' "$RESULT" >/dev/null; then fail 'refusal capture kept a non-enum status value'; fi
if grep -F 'SECRET_STEP_X' "$RESULT" >/dev/null; then fail 'refusal capture kept a non-enum step value'; fi
if grep -F 'SECRET_RUNS_X' "$RESULT" >/dev/null; then fail 'refusal capture kept a non-numeric runs count'; fi
if grep -F 'de"ad"beef' "$RESULT" >/dev/null; then fail 'refusal capture kept a malformed quoted head'; fi
if grep -F 'SECRET_ROWSTATUS' "$RESULT" >/dev/null; then fail 'refusal capture kept a non-enum step-row status'; fi
if grep -F 'SECRET_ATTACH_TEXT' "$RESULT" >/dev/null; then fail 'refusal capture leaked attach diagnostics beyond the refusal line'; fi
if grep -F 'fm/out-of-section' "$RESULT" >/dev/null; then fail 'refusal capture kept a field outside its TOON section'; fi
if grep -F 'lint,completed,0,0' "$RESULT" >/dev/null; then fail 'refusal capture emitted a tab-split or past-table-boundary step row'; fi
read_only_calls
pass 'refusal capture carries only allowlisted status fields, never intent, free text, or stderr'
