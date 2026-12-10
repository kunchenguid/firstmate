#!/usr/bin/env bash
# fm-run.sh - run one long command detached from the tool call, then read its
# outcome back from a durable record.
#
# The problem it exists for: an operator's tool call can be aborted mid-flight
# (a harness interrupt, a closed window, a provider hiccup) while the command
# underneath runs to completion. Reporting that abort as the command's failure
# is the expensive mistake - it invites a re-run of something that already
# happened, or a stuck turn waiting on a result that is already on disk. So this
# script never lets a tool call carry the verdict: it splits EXECUTION from
# READING, and the verdict travels through files that survive either call.
#
# Usage:
#   fm-run.sh start --key <key> [--label <text>] [--replace] -- <command>...
#   fm-run.sh read (--key <key> | --job <job>) [--wait <seconds>] [--tail <n>]
#   fm-run.sh list [--limit <n>]
#   fm-run.sh __exec <job>            (internal: the detached runner itself)
#
# THE ONE SPELLING. `start` returns as soon as the command is running and prints
# the job's handle; `read` prints the verdict and never runs anything. Every
# "run it and get the conclusion" flow is exactly those two commands, so an
# interrupted `start` costs nothing: the record it already wrote is what `read`
# reports. `--key` is required and caller-chosen on purpose, because a lost
# `start` output would otherwise lose the only handle to the job; a key the
# caller can reconstruct (`teardown-<task>`, `ci-<task>`) always reads back.
#
# THE VERDICT is three states, printed as the first line as `VERDICT=<value>`,
# followed by `field=value` lines for the detail:
#   DONE       the command's own completion record exists and reports exit 0.
#   NOT_DONE   the command is still running (state=running, read exits 75), or
#              its completion record reports a nonzero exit (state=failed,
#              read exits 1).
#   UNKNOWN    there is no completion record and no live runner to explain the
#              absence (exit 2): the job never started, the runner was
#              signalled, the record is unreadable, or the record was pruned.
#              UNKNOWN is never a success and never a failure - it is the
#              answer "this record cannot tell you", and the next act is to look
#              at the job, not to re-run it.
# The completion record is a single `done` file the runner writes itself, last
# and atomically (write, then rename), carrying the exit code the command
# actually returned. Nothing else is ever treated as completion: not a missing
# metadata file, not a log line, not a quiet pane, not an expired wait.
#
# RECORDS live under state/detached/ (layout owner: the operational-home-layout
# skill):
#   jobs/<epoch>-<key>.<suffix>/   one job, created before the command starts:
#     meta        key, job, label, started, pid, cwd, caller, caller_chain
#     cmd         the exact argv, NUL-delimited
#     pid         the detached runner's pid, written by the forking process
#     identity    the runner's PID-reuse-proof identity (fm_pid_identity)
#     running     present once the runner is executing the command
#     out         the command's combined stdout and stderr
#     interrupted present when the runner was signalled: no `done` follows
#     done        THE COMPLETION RECORD: `exit=<n> ended=<epoch>`
#   keys/<key>     the newest job for a key, replaced atomically
#   locks/<key>/   the key's single-flight lock (job, pid) held only while that
#                  key's run is live
# Jobs older than FM_DETACHED_RETAIN_SECONDS (default seven days) are pruned by
# `start` when no live runner owns them, together with a key pointer naming
# them; a pruned job reads back as UNKNOWN, never as DONE.
#
# CONCURRENCY. One key is one run. `start` refuses (exit 6) while the key's
# previous job is live, and it refuses just as firmly when that job already
# finished or ended UNKNOWN - a second run of the same key must be a deliberate
# `--replace`, never the reflex of a lost output. The lock is a directory whose
# recorded runner is proven dead before it is cleared, so a crashed run cannot
# wedge a key forever and a live one is never displaced.
#
# DETACHMENT. The runner leaves the caller's session and process group, because
# a group-directed signal is exactly what an aborted tool call delivers.
# Verified on macOS 26.6.2 (Darwin has no setsid(1)): a job started through this
# script survived `kill -KILL -- -<caller process group>`, ran to completion,
# and its `done` record was read afterwards. This script uses setsid(1) when it
# exists and otherwise perl's POSIX::setsid (forking first only when it leads
# its process group, because setsid() refuses a group leader); without either
# it refuses to start rather than silently running in the caller's session.
#
# The requesting chain still matters to a command that kills processes by
# directory: bin/fm-teardown.sh protects its own ancestry so it never signals
# the call chain that asked for the cleanup, and a detached runner cannot stay
# in that ancestry. `start` therefore records the chain and passes it to the
# command as FM_DETACHED_CALLER_CHAIN, which fm-teardown.sh honours exactly as
# if those pids were still ancestors.
#
# The detached runner inherits `start`'s working directory and environment, so
# the command sees exactly what the interrupted call would have given it.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_ROOT_OVERRIDE resolve the home as
# everywhere else; FM_DETACHED_ROOT overrides state/detached itself and
# FM_DETACHED_RETAIN_SECONDS the prune horizon. Exit codes: start 0 launched,
# 2 usage, 3 could not start (no way to detach, or the record could not be
# written), 6 refused; read 0 DONE, 1 failed, 75 still running, 2 UNKNOWN,
# 3 usage.
set -u

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
RUN_ROOT="${FM_DETACHED_ROOT:-$STATE/detached}"
JOBS="$RUN_ROOT/jobs"
KEYS="$RUN_ROOT/keys"
LOCKS="$RUN_ROOT/locks"
FM_RUN_RETAIN="${FM_DETACHED_RETAIN_SECONDS:-604800}"

# fm-wake-lib.sh owns pid liveness and the PID-reuse-proof identity; fm-lock-lib.sh
# owns the portable epoch mtime. Both are leaf helpers with no queue side effects.
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"


die() {
  printf 'fm-run: %s\n' "$*" >&2
  exit 3
}

usage() {
  cat >&2 <<'USAGE'
usage: fm-run.sh start --key <key> [--label <text>] [--replace] -- <command>...
       fm-run.sh read (--key <key> | --job <job>) [--wait <seconds>] [--tail <n>]
       fm-run.sh list [--limit <n>]

  start   Launch <command> detached from this call and record how to read it.
          Refuses (exit 6) while <key> has a live run, and when its previous run
          already finished or is UNKNOWN, unless --replace names that intent.
  read    Print VERDICT=DONE|NOT_DONE|UNKNOWN plus the record's fields. It
          never starts, retries, stops, or modifies anything, so an interrupted
          read is simply repeated. --wait <n> polls up to n seconds for a
          terminal verdict; --tail <n> appends the last n lines of the output.
  list    Print the newest jobs, newest first: state, key, job, started, exit.
USAGE
  exit 2
}

fm_run_valid_key() {  # <key>
  case "$1" in
    ''|.*|-*|*/|*//*) return 1 ;;
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#1}" -le 100 ]
}

fm_run_valid_job() {  # <job>
  case "$1" in
    ''|.*|*/*) return 1 ;;
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

# Meta is one `field=value` line per field; the value runs to end of line, so
# fields are read back by prefix rather than parsed as shell assignments.
fm_run_read_meta() {  # <jobdir>; sets FM_META_*
  FM_META_KEY='' FM_META_JOB='' FM_META_LABEL='' FM_META_STARTED='' FM_META_PID=''
  FM_META_CWD='' FM_META_CALLER='' FM_META_CALLER_CHAIN=''
  local line
  # shellcheck disable=SC2034 # Output globals, read by this command's callers.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      key=*) FM_META_KEY=${line#key=} ;;
      job=*) FM_META_JOB=${line#job=} ;;
      label=*) FM_META_LABEL=${line#label=} ;;
      started=*) FM_META_STARTED=${line#started=} ;;
      pid=*) FM_META_PID=${line#pid=} ;;
      cwd=*) FM_META_CWD=${line#cwd=} ;;
      caller=*) FM_META_CALLER=${line#caller=} ;;
      caller_chain=*) FM_META_CALLER_CHAIN=${line#caller_chain=} ;;
    esac
  done < "$1/meta"
}

fm_run_recorded_pid() {  # <jobdir>
  local pid
  pid=$(head -n 1 "$1/pid" 2>/dev/null | tr -cd '0-9')
  printf '%s' "$pid"
}

# fm_run_pid_names_job: 0 when <pid>'s argv names the job, which is the only
# evidence available for the few milliseconds between the fork and the runner
# recording its identity.
fm_run_pid_names_job() {  # <pid> <job>
  local pid=$1 job=$2 args
  args=$(ps -o command= -p "$pid" 2>/dev/null) || return 1
  case "$args" in
    *"$job"*) return 0 ;;
  esac
  return 1
}

# fm_run_job_liveness: classify whether the job's runner still owns it.
#   live        a process is proven to be this job's runner
#   dead        no process is
#   unverified  something is alive on that pid but cannot be proven to be ours
# An unverified job is never reported as running and never as complete.
fm_run_job_liveness() {  # <jobdir>; sets FM_LIVE
  local dir=$1 pid recorded current jobid
  FM_LIVE=dead
  pid=$(fm_run_recorded_pid "$dir")
  [ -n "$pid" ] || return 0
  fm_pid_alive "$pid" || return 0
  jobid=$(basename "$dir")
  recorded=$(head -n 1 "$dir/identity" 2>/dev/null || true)
  if [ -n "$recorded" ]; then
    if current=$(fm_pid_identity "$pid"); then
      [ "$current" = "$recorded" ] && FM_LIVE=live || FM_LIVE=dead
    else
      FM_LIVE=unverified
    fi
    return 0
  fi
  if fm_run_pid_names_job "$pid" "$jobid"; then
    FM_LIVE=live
  else
    FM_LIVE=unverified
  fi
  return 0
}

# fm_run_verdict: the only place that decides DONE, and the only place allowed
# to read the completion record.
fm_run_verdict() {  # <jobdir>; sets FM_VERDICT FM_STATE FM_EXIT FM_REASON
  local dir=$1 line exitc
  # shellcheck disable=SC2034 # Output globals, read by this command's callers.
  FM_VERDICT=UNKNOWN FM_STATE=unknown FM_EXIT='' FM_REASON=''
  if [ ! -d "$dir" ]; then
    FM_REASON=no_job_record
    return 0
  fi
  if [ -e "$dir/done" ]; then
    line=$(head -n 1 "$dir/done" 2>/dev/null || true)
    exitc=${line#exit=}
    exitc=${exitc%%[[:space:]]*}
    case "$exitc" in
      ''|*[!0-9]*)
        FM_REASON=completion_record_unreadable
        return 0
        ;;
    esac
    if [ "${#exitc}" -gt 3 ] || [ "$exitc" -gt 255 ]; then
      FM_REASON=completion_record_unreadable
      FM_EXIT=
      return 0
    fi
    FM_EXIT=$exitc
    if [ "$exitc" = 0 ]; then
      FM_VERDICT=DONE
      FM_STATE='done'
    else
      FM_VERDICT=NOT_DONE
      FM_STATE=failed
      FM_REASON="command_exited_$exitc"
    fi
    return 0
  fi
  fm_run_job_liveness "$dir"
  case "$FM_LIVE" in
    live)
      FM_VERDICT=NOT_DONE
      FM_STATE=running
      ;;
    unverified)
      FM_REASON=runner_not_identifiable
      ;;
    *)
      if [ -e "$dir/interrupted" ]; then
        FM_REASON=runner_signalled
      else
        FM_REASON=runner_gone_without_completion_record
      fi
      ;;
  esac
  return 0
}

fm_run_pointer_job() {  # <key>; prints the recorded job id, if any
  local job
  job=$(head -n 1 "$KEYS/$1" 2>/dev/null || true)
  fm_run_valid_job "$job" || return 1
  printf '%s' "$job"
}

fm_run_pointer_set() {  # <key> <job>
  mkdir -p "$KEYS" || die "cannot create $KEYS"
  printf '%s\n' "$2" > "$KEYS/.$1.tmp.$$" || die "cannot record the key pointer for '$1'"
  mv -f "$KEYS/.$1.tmp.$$" "$KEYS/$1" || die "cannot record the key pointer for '$1'"
}

fm_run_pointer_drop() {  # <jobdir>
  local dir=$1 key job
  fm_run_read_meta "$dir"
  key=$FM_META_KEY
  [ -n "$key" ] || return 0
  job=$(fm_run_pointer_job "$key") || return 0
  [ "$job" = "$(basename "$dir")" ] || return 0
  rm -f "$KEYS/$key"
}

# fm_run_lock_take: single flight for one key. The lock records the job it
# guards and the pid holding it; it is cleared only when that runner is provably
# gone, and an unverifiable holder keeps it (a key that refuses is recoverable,
# a double run is not).
fm_run_lock_take() {  # <key>; sets FM_LOCK_DIR
  local key=$1 lock="$LOCKS/$1" job pid attempt=0 tomb
  FM_LOCK_DIR=$lock
  mkdir -p "$LOCKS" || die "cannot create $LOCKS"
  while [ "$attempt" -lt 3 ]; do
    attempt=$((attempt + 1))
    if mkdir "$lock" 2>/dev/null; then
      printf '%s\n' "$$" > "$lock/pid"
      return 0
    fi
    job=$(head -n 1 "$lock/job" 2>/dev/null || true)
    pid=$(head -n 1 "$lock/pid" 2>/dev/null || true)
    if [ -n "$job" ] && [ -d "$JOBS/$job" ]; then
      fm_run_job_liveness "$JOBS/$job"
      if [ "$FM_LIVE" != dead ]; then
        printf 'fm-run: refused - key %s already has a run in flight (%s)\n' "$key" "$job" >&2
        printf 'fm-run: read it with: %s read --key %s\n' "$SCRIPT_PATH" "$key" >&2
        return 6
      fi
    elif fm_pid_alive "$pid"; then
      printf 'fm-run: refused - key %s is held by live pid %s\n' "$key" "$pid" >&2
      return 6
    fi
    tomb="$LOCKS/.stale.$key.$$.$attempt"
    if ! mv "$lock" "$tomb" 2>/dev/null; then
      continue
    fi
    rm -rf "$tomb"
  done
  printf 'fm-run: refused - could not clear the stale lock for key %s\n' "$key" >&2
  return 6
}

fm_run_lock_release() {  # <key> <job>
  local lock="$LOCKS/$1" job
  [ -d "$lock" ] || return 0
  job=$(head -n 1 "$lock/job" 2>/dev/null || true)
  if [ -n "$2" ] && [ -n "$job" ] && [ "$job" != "$2" ]; then
    return 0
  fi
  rm -rf "$lock"
}

# A detached run must leave the caller's session, or a group-directed signal
# reaches it anyway. The pid is written by the process that will exec, after any
# fork needed to stop being a process-group leader, so the record always names
# the final runner.
fm_run_fork_detached() {  # <jobdir> <cwd> <argv...>
  local dir=$1 cwd=$2
  shift 2
  if command -v setsid >/dev/null 2>&1 || command -v perl >/dev/null 2>&1; then
    :
  else
    printf 'fm-run: cannot detach - neither setsid(1) nor perl is installed, and a run in this session would be killed by the same interruption this entry point exists to survive\n' >&2
    return 3
  fi
  if command -v perl >/dev/null 2>&1; then
    perl -MPOSIX -e '
      my ($dir, $cwd, @cmd) = @ARGV;
      my $pid = fork();
      die "fork: $!\n" unless defined $pid;
      exit 0 if $pid;
      if (getpgrp() == $$) {
        my $child = fork();
        die "fork: $!\n" unless defined $child;
        exit 0 if $child;
      }
      defined(POSIX::setsid()) or die "setsid: $!\n";
      open(STDIN, "<", "/dev/null") or die "stdin: $!\n";
      open(STDOUT, ">", "/dev/null") or die "stdout: $!\n";
      open(STDERR, ">&", \*STDOUT) or die "stderr: $!\n";
      open(my $pf, ">", "$dir/pid") or die "pid record: $!\n";
      print $pf "$$\n";
      close $pf;
      chdir($cwd) or die "chdir $cwd: $!\n";
      exec { $cmd[0] } @cmd;
      die "exec $cmd[0]: $!\n";
    ' -- "$dir" "$cwd" "$@" || return 3
  else
    # setsid(1) without perl: it forks only when it must, so the exec'd pid can
    # differ from $!; the child records its own pid, and start waits for it.
    (
      setsid "$SCRIPT_PATH" __exec "$dir" </dev/null >/dev/null 2>&1 &
    ) || return 3
  fi
  return 0
}

fm_run_wait_for_pid() {  # <jobdir> [polls]
  local dir=$1 polls=${2:-40} i=0
  while [ "$i" -lt "$polls" ]; do
    [ -s "$dir/pid" ] && return 0
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/pid" ]
}

fm_run_prune() {
  [ -d "$JOBS" ] || return 0
  local dir mtime now age
  now=$(date +%s)
  for dir in "$JOBS"/*; do
    [ -d "$dir" ] || continue
    mtime=$(fm_lock_path_mtime "$dir") || continue
    case "$mtime" in ''|*[!0-9]*) continue ;; esac
    age=$((now - mtime))
    [ "$age" -ge "$FM_RUN_RETAIN" ] || continue
    fm_run_job_liveness "$dir"
    [ "$FM_LIVE" = dead ] || continue
    fm_run_pointer_drop "$dir"
    rm -rf "$dir"
  done
  for dir in "$LOCKS"/* "$LOCKS"/.stale.*; do
    [ -d "$dir" ] || continue
    mtime=$(fm_lock_path_mtime "$dir") || continue
    case "$mtime" in ''|*[!0-9]*) continue ;; esac
    [ $((now - mtime)) -ge "$FM_RUN_RETAIN" ] || continue
    rm -rf "$dir"
  done
}

# The requesting chain, so a detached command that kills processes by directory
# can still spare the caller. Same walk as the consumer's: itself plus every
# parent to pid 1; a walk that cannot be completed hands over only what it has.
fm_run_caller_chain() {  # sets FM_CALLER_CHAIN
  local pid=$$ parent chain=$$ hops=0
  while [ "$pid" -gt 1 ] && [ "$hops" -lt 256 ]; do
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]') || parent=""
    case "$parent" in
      ''|*[!0-9]*) break ;;
    esac
    [ "$parent" -gt 1 ] || break
    [ "$parent" -ne "$pid" ] || break
    chain="$chain $parent"
    pid=$parent
    hops=$((hops + 1))
  done
  FM_CALLER_CHAIN=$chain
}

fm_run_start() {
  local key='' label='' replace=0 dir jobid started prev
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --key)
        [ "$#" -ge 2 ] || usage
        key=$2
        shift 2
        ;;
      --label)
        [ "$#" -ge 2 ] || usage
        label=$2
        shift 2
        ;;
      --replace)
        replace=1
        shift
        ;;
      --)
        shift
        break
        ;;
      *) usage ;;
    esac
  done
  fm_run_valid_key "$key" || usage
  [ "$#" -gt 0 ] || usage
  [ -n "$label" ] || label=$1
  # A label is prose; keep it on one line so meta stays field-per-line.
  label=$(printf '%s' "$label" | tr '\n\r\t' '   ')

  mkdir -p "$JOBS" "$KEYS" "$LOCKS" || die "cannot create $RUN_ROOT"
  fm_run_prune

  fm_run_lock_take "$key" || exit $?

  prev=$(fm_run_pointer_job "$key" || true)
  if [ -n "$prev" ] && [ ! -d "$JOBS/$prev" ]; then
    # The record a pointer names is gone (pruned, or a prune was interrupted
    # between dropping the pointer and removing the directory), so there is no
    # run to refuse or to replace.
    rm -f "$KEYS/$key"
    prev=''
  fi
  if [ -n "$prev" ] && [ "$replace" = 0 ]; then
    fm_run_verdict "$JOBS/$prev"
    printf 'fm-run: refused - key %s already has a recorded run\n' "$key" >&2
    printf 'fm-run:   job %s: VERDICT=%s state=%s\n' "$prev" "$FM_VERDICT" "$FM_STATE" >&2
    printf 'fm-run: read it instead of running again: %s read --key %s\n' "$SCRIPT_PATH" "$key" >&2
    printf 'fm-run: replacing it is deliberate: start --key %s --replace -- <command>\n' "$key" >&2
    fm_run_lock_release "$key" ""
    return 6
  fi

  started=$(date +%s)
  dir=$(mktemp -d "$JOBS/$started-$key.XXXXXX") || die "cannot create a job record under $JOBS"
  jobid=$(basename "$dir")
  if [ -n "$prev" ]; then
    printf 'superseded=%s\n' "$prev" > "$dir/supersedes"
  fi
  fm_run_caller_chain
  {
    printf 'key=%s\n' "$key"
    printf 'job=%s\n' "$jobid"
    printf 'label=%s\n' "$label"
    printf 'started=%s\n' "$started"
    printf 'cwd=%s\n' "$PWD"
    printf 'caller=%s\n' "$$"
    printf 'caller_chain=%s\n' "$FM_CALLER_CHAIN"
  } > "$dir/meta" || die "cannot write the job record $dir"
  printf '%s\0' "$@" > "$dir/cmd" || die "cannot record the command for $dir"
  # The key pointer is written BEFORE the fork: whatever happens to this call,
  # a read of the key finds the job it started.
  fm_run_pointer_set "$key" "$jobid"
  printf '%s\n' "$jobid" > "$FM_LOCK_DIR/job"

  if ! FM_DETACHED_CALLER_CHAIN="$FM_CALLER_CHAIN" fm_run_fork_detached "$dir" "$PWD" \
    "$SCRIPT_PATH" __exec "$dir"; then
    rm -rf "$dir"
    if [ -n "$prev" ]; then
      fm_run_pointer_set "$key" "$prev"
    else
      rm -f "$KEYS/$key"
    fi
    fm_run_lock_release "$key" "$jobid"
    return 3
  fi
  if ! fm_run_wait_for_pid "$dir"; then
    printf 'fm-run: warning - job %s was forked but has not recorded a pid yet; read will report what it can prove\n' "$jobid" >&2
  fi
  printf 'job=%s\n' "$jobid"
  printf 'key=%s\n' "$key"
  printf 'read=%s read --key %s\n' "$SCRIPT_PATH" "$key"
  return 0
}

fm_run_exec() {  # <jobdir>
  local dir=$1 ident a exitc
  case "$dir" in
    "$JOBS"/*) ;;
    *) die "__exec expects a job directory under $JOBS" ;;
  esac
  [ -d "$dir" ] || die "__exec: no such job directory: $dir"
  exec >> "$dir/out" 2>&1
  # A signalled runner stops the command it owns and writes no completion
  # record: the run is then UNKNOWN, never a claimed success and never a
  # claimed failure. The command runs in the background precisely so `wait`
  # can be interrupted - bash defers a trap until a foreground child exits.
  CMDPID=''
  trap 'printf "signal=TERM at=%s\n" "$(date +%s)" > "$dir/interrupted"; [ -z "${CMDPID:-}" ] || kill -TERM "$CMDPID" 2>/dev/null; exit 143' TERM
  trap 'printf "signal=INT at=%s\n" "$(date +%s)" > "$dir/interrupted"; [ -z "${CMDPID:-}" ] || kill -TERM "$CMDPID" 2>/dev/null; exit 130' INT
  trap 'printf "signal=HUP at=%s\n" "$(date +%s)" > "$dir/interrupted"; [ -z "${CMDPID:-}" ] || kill -TERM "$CMDPID" 2>/dev/null; exit 129' HUP
  ident=$(fm_pid_identity "$$" || true)
  if [ -n "$ident" ]; then
    printf '%s\n' "$ident" > "$dir/identity.tmp" && mv -f "$dir/identity.tmp" "$dir/identity"
  fi
  # The forking process records the pid in the perl path; a setsid(1)-only start
  # has no such moment, so the runner always records its own as well.
  printf '%s\n' "$$" > "$dir/pid.tmp" && mv -f "$dir/pid.tmp" "$dir/pid"
  : > "$dir/running"
  printf 'fm-run: runner pid %s running job %s\n' "$$" "$(basename "$dir")"
  local -a cmd=()
  while IFS= read -r -d '' a; do
    cmd+=("$a")
  done < "$dir/cmd"
  fm_run_read_meta "$dir"
  if [ "${#cmd[@]}" -eq 0 ]; then
    printf 'fm-run: no recorded command for job %s\n' "$(basename "$dir")"
    printf 'exit=127 ended=%s\n' "$(date +%s)" > "$dir/done.tmp"
    mv -f "$dir/done.tmp" "$dir/done"
    fm_run_lock_release "$FM_META_KEY" "$(basename "$dir")"
    exit 127
  fi
  "${cmd[@]}" &
  CMDPID=$!
  wait "$CMDPID"
  exitc=$?
  trap - TERM INT HUP
  # The completion record, and nothing else, is what a reader trusts. It is
  # written last so a torn write can never be mistaken for completion.
  printf 'exit=%s ended=%s\n' "$exitc" "$(date +%s)" > "$dir/done.tmp" &&
    mv -f "$dir/done.tmp" "$dir/done"
  fm_run_lock_release "$FM_META_KEY" "$(basename "$dir")"
  exit "$exitc"
}

fm_run_read() {
  local key='' job='' wait_seconds=0 tail_lines=0 dir deadline
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --key)
        [ "$#" -ge 2 ] || usage
        key=$2
        shift 2
        ;;
      --job)
        [ "$#" -ge 2 ] || usage
        job=$2
        shift 2
        ;;
      --wait)
        [ "$#" -ge 2 ] || usage
        wait_seconds=$2
        shift 2
        ;;
      --tail)
        [ "$#" -ge 2 ] || usage
        tail_lines=$2
        shift 2
        ;;
      *) usage ;;
    esac
  done
  case "$wait_seconds" in ''|*[!0-9]*) usage ;; esac
  case "$tail_lines" in ''|*[!0-9]*) usage ;; esac
  [ "$tail_lines" -le 200 ] || tail_lines=200
  if [ -z "$job" ]; then
    fm_run_valid_key "$key" || usage
  else
    fm_run_valid_job "$job" || usage
  fi

  if [ -z "$job" ]; then
    job=$(fm_run_pointer_job "$key" || true)
    if [ -z "$job" ]; then
      printf 'VERDICT=UNKNOWN\n'
      printf 'state=unknown\n'
      printf 'key=%s\n' "$key"
      printf 'job=\n'
      printf 'exit=\n'
      printf 'reason=no_job_record_for_key\n'
      return 2
    fi
  fi
  dir="$JOBS/$job"

  deadline=$(( $(date +%s) + wait_seconds ))
  while :; do
    fm_run_verdict "$dir"
    [ "$FM_VERDICT" = NOT_DONE ] && [ "$FM_STATE" = running ] || break
    [ "$wait_seconds" -gt 0 ] || break
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 0.5
  done

  printf 'VERDICT=%s\n' "$FM_VERDICT"
  printf 'state=%s\n' "$FM_STATE"
  if [ -n "$key" ]; then
    printf 'key=%s\n' "$key"
  elif [ -d "$dir" ]; then
    fm_run_read_meta "$dir"
    printf 'key=%s\n' "$FM_META_KEY"
  else
    printf 'key=\n'
  fi
  printf 'job=%s\n' "$job"
  if [ -d "$dir" ]; then
    fm_run_read_meta "$dir"
    printf 'label=%s\n' "$FM_META_LABEL"
    printf 'started=%s\n' "$FM_META_STARTED"
    case "$FM_META_STARTED" in
      ''|*[!0-9]*) ;;
      *) printf 'elapsed=%s\n' "$(( $(date +%s) - FM_META_STARTED ))" ;;
    esac
    printf 'pid=%s\n' "$(fm_run_recorded_pid "$dir")"
    printf 'log=%s/out\n' "$dir"
  fi
  printf 'exit=%s\n' "$FM_EXIT"
  [ -z "$FM_REASON" ] || printf 'reason=%s\n' "$FM_REASON"
  if [ "$tail_lines" -gt 0 ] && [ -f "$dir/out" ]; then
    printf -- '--- last %s line(s) of %s/out\n' "$tail_lines" "$dir"
    tail -n "$tail_lines" "$dir/out"
  fi
  case "$FM_STATE" in
    done) return 0 ;;
    failed) return 1 ;;
    running)
      [ "$wait_seconds" -gt 0 ] && printf 'fm-run: still running after %s second(s); read again - never re-run\n' "$wait_seconds" >&2
      return 75
      ;;
    *) return 2 ;;
  esac
}

fm_run_list() {
  local limit=20 dir count=0 index state_exit
  local -a dirs=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --limit)
        [ "$#" -ge 2 ] || usage
        limit=$2
        shift 2
        ;;
      *) usage ;;
    esac
  done
  case "$limit" in ''|*[!0-9]*) usage ;; esac
  [ -d "$JOBS" ] || return 0
  # Job directory names begin with the epoch, so the glob's ascending order is
  # oldest-first and reading it backwards is newest-first without opening a
  # single record.
  for dir in "$JOBS"/*; do
    [ -d "$dir" ] || continue
    dirs+=("$dir")
  done
  index=${#dirs[@]}
  while [ "$index" -gt 0 ] && [ "$count" -lt "$limit" ]; do
    index=$((index - 1))
    dir=${dirs[$index]}
    count=$((count + 1))
    fm_run_verdict "$dir"
    fm_run_read_meta "$dir"
    case "$FM_EXIT" in '') state_exit=- ;; *) state_exit=$FM_EXIT ;; esac
    printf '%s %s key=%s started=%s exit=%s\n' \
      "$FM_STATE" "$(basename "$dir")" "$FM_META_KEY" "$FM_META_STARTED" "$state_exit"
  done
  return 0
}

CMD=${1:-}
[ "$#" -gt 0 ] && shift
case "$CMD" in
  start) fm_run_start "$@" ;;
  read) fm_run_read "$@" ;;
  list) fm_run_list "$@" ;;
  __exec) [ "$#" -eq 1 ] || usage; fm_run_exec "$1" ;;
  -h|--help) cat >&2 <<'USAGE'
usage: fm-run.sh start --key <key> [--label <text>] [--replace] -- <command>...
       fm-run.sh read (--key <key> | --job <job>) [--wait <seconds>] [--tail <n>]
       fm-run.sh list [--limit <n>]

Run one long command detached, then read its verdict from its own completion
record. start exits as soon as the command is running; read is read-only and
safe to repeat. read prints VERDICT=DONE|NOT_DONE|UNKNOWN first and exits 0
(DONE), 1 (failed), 75 (still running), or 2 (UNKNOWN, which is never success).
USAGE
    exit 2 ;;
  *) usage ;;
esac
