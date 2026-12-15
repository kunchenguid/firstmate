#!/usr/bin/env bash
# Worker-owned advisory completion wake for an existing no-mistakes run.
#
# Usage:
#   FM_HOME=<owning-home> fm-procevent-no-mistakes.sh arm <task-id>
#   fm-procevent-no-mistakes.sh listen <worktree> [<no-mistakes-path>]
#   fm-procevent-no-mistakes.sh read|classify|terminal <result-file>
#
# arm resolves the existing task endpoint/worktree and confirms task-owned
# completion readiness. Declare paused only after success, then end the turn.
# listen is the runner's blocking child, never a conversational command. The
# runner may be started by a process whose PATH differs from the arming shell's,
# so arm records the absolute path of the no-mistakes it found and listen runs
# that one; if it is gone, the round captures the failure and does not fall back
# to another. Without the path, listen searches its own PATH. It
# attaches with axi run --wait 24h, without intent or gate responses. A normal
# elapsed hold (exit 1, `error: wait of ... elapsed while driving the run`)
# reattaches here without a worker turn, as does a successful return that shows
# an executing run with no gate, outcome, or error; apart from the refusal below,
# other returns are captured verbatim with their CLI exit status. The existing
# runner owns leases, durable capture, recovery, inbox delivery, and
# acknowledgement.
#
# The CLI refuses a bare reattach (exit 2, intent required) when the branch has
# no active run, or when the local HEAD is neither that run's submitted head nor
# its current head. On that refusal listen resolves the checked-out branch's
# authoritative run against the ambient branch inventory (`axi`, `axi status`,
# `axi status --run <id>`, `axi logs`, and `daemon status`) through the exact
# armed no-mistakes executable against the ambient home the attach spoke to
# (never redirected by config/nm-home-resolver or a pass snapshot): while the
# branch's selected run is positively executing, its ci monitor does not read
# green or no-checks, and the ambient daemon does not answer down, it retries
# the same attach every 60 seconds. Otherwise it captures the refusal with a
# local-checkout line, a ci-checks line when that verdict ended the wait, and
# only the allowlisted status fields (refusal_status_summary); the capture
# still classifies as error because the attach was refused. These reads are
# read-only, and listen never moves the worktree.
#
# This wake is advisory for the task worktree's CURRENT BRANCH, not pinned to a
# run id. bin/fm-dod-lib.sh owns the generated worker completion-handling
# contract, including fresh-state inspection and acknowledgement ordering.
# Every captured attachment is terminal for its source round, including a gate.
# classify prints gate, the returned outcome, error, or unknown; read preserves
# the capture. Neither command decides a finding or authorizes publication.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME=${FM_HOME:-}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"
NM_READ_TIMEOUT=30

usage() { sed -n '2,/^set -u/{ /^#/s/^# \{0,1\}//p; }' "${BASH_SOURCE[0]}"; exit 2; }
die() { printf 'error: %s\n' "$1" >&2; exit 1; }

arm() {
  local task=${1-} wt nm id digest='' listening=0 owner
  [ "$#" -eq 1 ] || usage
  case "$FM_HOME" in /*) ;; *) die 'FM_HOME must explicitly name the owning home' ;; esac
  STATE=$(fm_procevent_state_root_resolve "$STATE") || die 'owning state root is unavailable'
  fm_backend_validate_task_endpoint "$STATE/$task.meta" "$task" >/dev/null \
    || die "task endpoint is unavailable: $task"
  wt=$(fm_backend_meta_exact_value "$STATE/$task.meta" worktree) || die 'missing worktree'
  case "$wt" in /*) ;; *) die 'task worktree must be absolute' ;; esac
  [ -d "$wt" ] || die "task worktree is unavailable: $wt"
  nm=$(type -P no-mistakes) || die 'no-mistakes is not installed'
  case "$nm" in /*) ;; *) nm=$PWD/$nm ;; esac
  if command -v shasum >/dev/null 2>&1; then
    digest=$(printf '%s\n%s\n' "$STATE" "$task" | shasum -a 256 | cut -c1-32)
  elif command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s\n%s\n' "$STATE" "$task" | sha256sum | cut -c1-32)
  fi
  [ "${#digest}" -eq 32 ] || die 'cannot derive the source id: shasum or sha256sum is required'
  id="nm-$digest"
  "$SCRIPT_DIR/fm-procevent.sh" register-task no-mistakes "$id" "$task" -- \
    "$SCRIPT_DIR/fm-procevent-no-mistakes.sh" listen "$wt" "$nm" || return 1
  "$SCRIPT_DIR/fm-procevent.sh" ensure-listening "$id" || listening=$?
  if [ "$listening" -eq 3 ]; then
    printf 'still-listening: %s\n' "$id"
    return 0
  fi
  if [ "$listening" -ne 0 ]; then
    owner=$("$SCRIPT_DIR/fm-procevent.sh" list 2>/dev/null | awk -v id="$id" '$1 == id { print $3; exit }')
    case "$owner" in
      live|orphaned|task:*/listening|task:*/round-open) ;;
      *) "$SCRIPT_DIR/fm-procevent.sh" retire "$id" >/dev/null 2>&1 || true ;;
    esac
    return 1
  fi
  printf 'armed: %s\n' "$id"
}

# Only the status fields the refusal capture may carry, scoped to TOON sections,
# deduplicated, length-bounded, and validated as complete scalar values (and
# exact 4-column step rows within the declared run:/steps[N] row count): no free
# text or trailing garbage, so a status payload (or anything on its stderr,
# which the checked read drops) cannot leak an intent, secret, or unrelated
# branch payload.
refusal_status_summary() {  # <axi-status>
  printf '%s\n' "$1" | awk '
    function strip_pair_quotes(v) {
      if (v ~ /^"[^"]*"$/) { sub(/^"/, "", v); sub(/"$/, "", v) }
      return v
    }
    function exact_scalar(raw,    v) {
      v = raw
      sub(/^[ \t]+/, "", v)
      sub(/[ \t]+$/, "", v)
      if (v == "" || v ~ /[ \t]/) return ""
      return strip_pair_quotes(v)
    }
    function value_ok(key, tok) {
      if (key == "head") return length(tok) >= 7 && length(tok) <= 64 && tok ~ /^[0-9a-f]+$/
      if (key == "status") return tok ~ /^(running|completed|pending|failed|cancelled|fixing|skipped|ci|awaiting_approval|fix_review|handed_off)$/
      if (key == "step") return tok ~ /^(intent|rebase|review|test|document|lint|push|pr|ci|fix)$/
      if (key == "outcome") return tok ~ /^(passed|failed|checks-passed|passed-with-override|passed-with-skips|cancelled)$/
      if (key == "runs_on_current_branch") return length(tok) <= 10 && tok ~ /^[0-9]+$/
      if (key == "branch" || key == "current_branch") return length(tok) <= 128 && tok ~ /^[A-Za-z0-9][A-Za-z0-9._\/-]*$/
      if (key == "id") return length(tok) <= 64 && tok ~ /^[A-Za-z0-9][A-Za-z0-9_-]*$/
      return 0
    }
    function emit(line) {
      if (emitted >= 32) return
      emitted++
      print line
    }
    /^run:$/ {
      sec = "run"; in_steps = 0; steps_left = 0
      if (!seen["sec:run"]++) emit("run:")
      next
    }
    /^gate:$/ {
      sec = "gate"; in_steps = 0; steps_left = 0
      if (!seen["sec:gate"]++) emit("gate:")
      next
    }
    /^gate:[ \t]+/ {
      sec = ""; in_steps = 0; steps_left = 0
      rest = $0; sub(/^gate:[ \t]*/, "", rest)
      val = exact_scalar(rest)
      if (value_ok("step", val) && !seen["top:gate"]++) emit("gate: " val)
      next
    }
    /^(outcome|current_branch|runs_on_current_branch):/ {
      sec = ""; in_steps = 0; steps_left = 0
      label = $0; sub(/:.*/, ":", label); rest = $0; sub(/^[^:]*:[ \t]*/, "", rest)
      key = label; sub(/:/, "", key)
      val = exact_scalar(rest)
      if (value_ok(key, val) && !seen["top:" key]++) emit(label " " val)
      next
    }
    /^[^ \t]/ {
      sec = ""; in_steps = 0; steps_left = 0
      next
    }
    sec == "run" && /^  steps\[[0-9]+\]\{step,status,findings,duration_ms\}:$/ {
      cnt = $0; sub(/^  steps\[/, "", cnt); sub(/\].*$/, "", cnt)
      steps_left = cnt + 0
      in_steps = (steps_left > 0)
      next
    }
    sec == "run" && /^  (id|branch|status|head):/ {
      in_steps = 0; steps_left = 0
      label = $0; sub(/:.*/, ":", label); rest = $0; sub(/^  [^:]*:[ \t]*/, "", rest)
      key = label; gsub(/[ :]/, "", key)
      val = exact_scalar(rest)
      if (value_ok(key, val) && !seen["run:" key]++) emit(label " " val)
      next
    }
    sec == "run" && /^  [^ ]/ {
      in_steps = 0; steps_left = 0
      next
    }
    sec == "gate" && /^  (step|status):/ {
      label = $0; sub(/:.*/, ":", label); rest = $0; sub(/^  [^:]*:[ \t]*/, "", rest)
      key = label; gsub(/[ :]/, "", key)
      val = exact_scalar(rest)
      if (value_ok(key, val) && !seen["gate:" key]++) emit(label " " val)
      next
    }
    sec == "run" && in_steps && /^    / {
      steps_left--
      if (steps_left <= 0) in_steps = 0
      if ($0 ~ /^    [^ ,\t]+,(completed|running|pending|failed|fixing|skipped|cancelled|awaiting_approval|fix_review),/ \
        && split($0, col, ",") == 4) {
        name = col[1]; sub(/^ +/, "", name)
        if (value_ok("step", name) && col[3] ~ /^[0-9]+$/ && length(col[3]) <= 10 && col[4] ~ /^[0-9]+$/ && length(col[4]) <= 12 && !seen["step:" name]++)
          emit(sprintf("    %s,%s,%s,%s", name, col[2], col[3], col[4]))
      }
      next
    }
    sec == "run" && in_steps {
      in_steps = 0; steps_left = 0
      next
    }
  '
}

# Bounded read-only call through the exact armed no-mistakes executable
# against the ambient home that `axi run --wait 24h` spoke to: never
# redirected by config/nm-home-resolver or a pass snapshot, and never
# mutating PATH or falling back to another binary.
nm_ambient_checked() {  # <worktree> <nm-bin> <args...>
  local wt=$1 nm=$2
  shift 2
  fm_nm_bounded "$wt" "$NM_READ_TIMEOUT" "$nm" "$@" 2>/dev/null
}

nm_ambient_daemon_answer() {  # <worktree> <nm-bin>
  local rc=0 out
  out=$(nm_ambient_checked "$1" "$2" daemon status) || rc=$?
  fm_nm_daemon_answer_of "$rc" "$out"
}

# Resolve the checked-out branch's authoritative run from the ambient branch
# inventory (`axi` + `axi status --run <id>` when bare `axi status` names a
# different run or branch). Sets RESOLVED_STATUS to the authoritative run's
# detail when available and returns 0 only if that run is positively executing.
# Fails closed (returns 1) when the branch has no run, the inventory is
# unreadable or ambiguous (competing live runs), or the newest run is terminal
# or parked - so an older live sibling never suppresses a refusal or leaks a
# stale CI verdict.
resolve_ambient_branch_run() {  # <worktree> <nm-bin> <branch> <bare-status>
  local wt=$1 nm=$2 branch=$3 bare=$4
  local overview run_choice sel_id sel_status _ bare_id bare_branch sel_out
  RESOLVED_STATUS=$bare
  if [ "$(fm_nm_strip_quotes "$(fm_nm_field "$bare" current_branch)")" = "$branch" ] \
    && [ "$(fm_nm_strip_quotes "$(fm_nm_field "$bare" runs_on_current_branch)")" = 0 ]; then
    return 1
  fi
  overview=$(nm_ambient_checked "$wt" "$nm" axi) || return 1
  [ -n "$overview" ] || return 1
  run_choice=$(FM_NM_PASS_SNAPSHOT_FILE='' NM_SNAPSHOT_OVERVIEW_OUT='' \
    NM_HOME="${NM_HOME:-$HOME/.no-mistakes}" \
    fm_nm_select_run "$branch" "$overview" "$wt" "$NM_READ_TIMEOUT")
  case "$run_choice" in
    selected\|*)
      IFS='|' read -r _ sel_id sel_status _ <<< "$run_choice"
      bare_id=$(fm_nm_strip_quotes "$(fm_nm_field "$bare" id)")
      bare_branch=$(fm_nm_strip_quotes "$(fm_nm_field "$bare" branch)")
      if [ "$bare_id" = "$sel_id" ] && [ "$bare_branch" = "$branch" ]; then
        RESOLVED_STATUS=$bare
      else
        sel_out=$(nm_ambient_checked "$wt" "$nm" axi status --run "$sel_id") || return 1
        [ "$(fm_nm_strip_quotes "$(fm_nm_field "$sel_out" id)")" = "$sel_id" ] || return 1
        [ "$(fm_nm_strip_quotes "$(fm_nm_field "$sel_out" branch)")" = "$branch" ] || return 1
        RESOLVED_STATUS=$sel_out
      fi
      case "$sel_status" in
        running|pending) ;;
        *) return 1 ;;
      esac
      fm_nm_run_is_executing "$RESOLVED_STATUS"
      ;;
    *) return 1 ;;
  esac
}

# The ci monitor's green or no-checks verdict for the run in `axi status`
# output $3, or nothing while that monitor still has checks to wait for.
ci_ready_state() {  # <worktree> <nm-bin> <axi-status>
  local run_status run_id log state
  run_status=$(fm_nm_strip_quotes "$(fm_nm_field "$3" status)")
  [ "$(fm_nm_ci_step_status "$3" "$run_status")" = running ] || return 0
  run_id=$(fm_nm_strip_quotes "$(fm_nm_field "$3" id)")
  [ -n "$run_id" ] || return 0
  log=$(nm_ambient_checked "$1" "$2" axi logs --step ci --run "$run_id" --full) || return 0
  state=$(fm_nm_ci_log_state "$log")
  case "$state" in green|no-checks) printf '%s' "$state" ;; esac
}

listen() {
  local wt=$1 nm=${2:-no-mistakes} out rc branch head status status_rc ci RESOLVED_STATUS
  while :; do
    rc=0
    out=$( ( cd "$wt" && "$nm" axi run --wait 24h ) 2>&1) || rc=$?
    if [ "$rc" -eq 1 ] && printf '%s\n' "$out" \
      | grep -Eq '^error: wait of [0-9hms.]+ elapsed while driving the run$'; then
      continue
    fi
    # Reuse the shared positive executing/parked predicates. An unknown or
    # failed return is news, never a reason for an unbounded quiet retry.
    if [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -Eq '^(gate|outcome|error):' \
      && printf '%s\n' "$out" | grep -q '^run:' \
      && fm_nm_run_is_executing "$out"; then
      continue
    fi
    # The one quiet retry of a failure: a refused attach while this branch's
    # authoritative run is positively executing in the ambient home.
    if [ "$rc" -eq 2 ] && printf '%s\n' "$out" \
      | grep -Fxq 'error: "--intent or --intent-file is required to start a run"'; then
      branch=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null) || branch=''
      head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || head=''
      status_rc=0
      status=$(nm_ambient_checked "$wt" "$nm" axi status) || status_rc=$?
      ci=''
      if [ "$status_rc" -eq 0 ] && [ -n "$branch" ]; then
        RESOLVED_STATUS=$status
        if resolve_ambient_branch_run "$wt" "$nm" "$branch" "$status"; then
          status=$RESOLVED_STATUS
          ci=$(ci_ready_state "$wt" "$nm" "$status")
          if [ -z "$ci" ] && [ "$(nm_ambient_daemon_answer "$wt" "$nm")" != down ]; then
            sleep 60
            continue
          fi
        else
          status=$RESOLVED_STATUS
        fi
      fi
      [ -z "$ci" ] || ci="ci-checks: $ci"$'\n'
      if [ "$status_rc" -eq 0 ]; then
        status=$(refusal_status_summary "$status")
      else
        status="status-read: failed (exit $status_rc)"
      fi
      # Only the refusal line itself is captured from the attach output;
      # its other stdout/stderr diagnostics never reach the wake.
      out=$(printf '%s\nlocal-checkout: branch=%s head=%s\n%s%s' \
        'error: "--intent or --intent-file is required to start a run"' \
        "${branch:-none}" "${head:-unknown}" "$ci" "$status")
    fi
    printf 'attachment-exit: %s\n%s\n' "$rc" "$out"
    return 0
  done
}

classify() {
  local file=$1 outcome
  [ -f "$file" ] || return 1
  if grep -Eq '^attachment-exit: [1-9][0-9]*$|^error:' "$file"; then
    printf 'error\n'
  elif grep -q '^gate:' "$file"; then
    printf 'gate\n'
  else
    outcome=$(sed -n 's/^outcome: *//p' "$file" | head -1)
    case "$outcome" in
      checks-passed|passed|passed-with-override|passed-with-skips|failed|cancelled) printf '%s\n' "$outcome" ;;
      *) printf 'unknown\n' ;;
    esac
  fi
}

case "${1-}" in
  arm) shift; arm "$@" ;;
  listen) [ "$#" -eq 2 ] || [ "$#" -eq 3 ] || usage; listen "$2" "${3-}" ;;
  classify) [ "$#" -eq 2 ] || usage; classify "$2" ;;
  read) [ "$#" -eq 2 ] || usage; cat -- "$2" ;;
  terminal) [ "$#" -eq 2 ] || usage; [ -f "$2" ] ;;
  *) usage ;;
esac
