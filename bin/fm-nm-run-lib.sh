#!/usr/bin/env bash
# Shared no-mistakes axi run attribution primitives.
#
# ONE owner for the no-mistakes run-attribution primitives used by
# fm-crew-state.sh (read-only current-state reporting), fm-teardown.sh
# (pre-teardown run abort, see its "Fix 1" header comment), fm-dod-lib.sh
# (the custody check a Gerrit no-mistakes ready report must pass), and
# fm-heartbeat.sh (read-only fleet ledger). It also owns the ci-monitor
# readers fm_nm_ci_step_status and fm_nm_ci_log_state below. Crew-state binds
# an EXECUTING run (pending, running, fixing or ci) on the task's branch
# regardless of head (fm_nm_run_is_executing); every other run still needs
# strict branch-and-head identity. Both callers then recognize a provable
# pipeline-owned continuation through fm_nm_runs_status_for_worktree below:
# crew-state for an ACTIVE run - parked, or executing with the daemon answered
# down - so a fix round never reads as an older
# failed run, and teardown for a run PARKED at a gate, so cleanup concludes it
# instead of orphaning it. Getting this wrong in either
# direction is unsafe: a false negative hides a genuinely parked run, and a
# false positive lets teardown act on a run it does not own.
#
# Bounded call to an arbitrary command in dir $1, timeout $2 seconds, and its
# `no-mistakes "$@"` specialization. Every branch is a hard limit: a child
# that ignores TERM is killed one second after the bound (timeout -k 1, or the
# perl branch's TERM then KILL), which the heartbeat run cap relies on. Any
# timed-out call exits 124, including one that needed the KILL. The bounded
# form preserves stdout, stderr, and exit status; the checked form discards
# stderr, while fm_nm_run keeps the fail-open query contract for read-only callers.
# The no-mistakes forms route host reads through the opt-in home resolver below.
fm_nm_bounded() {  # <dir> <timeout_secs> <command> <args...>
  local dir=$1 timeout_secs=$2 have_timeout=none
  shift 2
  if command -v timeout >/dev/null 2>&1; then have_timeout=timeout
  elif command -v gtimeout >/dev/null 2>&1; then have_timeout=gtimeout
  elif command -v perl >/dev/null 2>&1; then have_timeout=perl
  fi
  case "$have_timeout" in
    timeout|gtimeout)
      # timeout leads its own process group. A wrapper that exits on TERM
      # while a TERM-ignoring descendant holds the output open gets no KILL
      # from timeout, so a timed-out call reaps that leftover group itself.
      # Standard input is passed explicitly, never the background default.
      ( cd "$dir" || exit 1
        "$have_timeout" -k 1 "$timeout_secs" "$@" <&0 &
        runner=$!
        rc=0
        wait "$runner" || rc=$?
        # A KILL escalation (137) is still a timeout: report 124, as the perl
        # branch does, so no caller reads a killed probe as an answer.
        case "$rc" in 124|137) kill -KILL -- "-$runner" 2>/dev/null || true; rc=124 ;; esac
        exit "$rc" ) ;;
    perl)     ( cd "$dir" && perl -e 'my $t = shift; my $pid = fork; die "fork failed" unless defined $pid; if (!$pid) { setpgrp(0, 0); exec @ARGV } local $SIG{ALRM} = sub { kill "TERM", -$pid; select undef, undef, undef, 0.2; kill "KILL", -$pid; exit 124 }; alarm $t; waitpid $pid, 0; exit($? >> 8)' "$timeout_secs" "$@" ) ;;
    *)        return 1 ;;
  esac
}

# Opt-in no-mistakes home resolver for sites that run one no-mistakes daemon
# per isolated workspace, each against its own NM_HOME. The home cannot be
# derived from the worktree's `no-mistakes` remote, because every workspace of
# a project shares one gate URL, so the site provides a resolver and Firstmate
# only calls it. The resolver is the executable whose absolute path is the
# first line of this home's config/nm-home-resolver; it is called with the
# worktree path as its only argument, bounded by 5 seconds, and its stdout,
# when it exits 0 with exactly one line naming an existing directory by
# absolute path, is the no-mistakes home for that worktree. The directory
# must already exist because the CLI creates a fresh home's skeleton on first
# read, so a wrong answer must not plant one.
# An explicit non-empty NM_HOME always wins and the resolver is not called.
# With no config file, a config file naming no absolute executable, or a
# resolver that fails, times out, or prints anything else, nothing is resolved
# and every read uses the ambient home exactly as without the hook.
# Prints the resolved home, or nothing. Never starts a daemon.
fm_nm_home_resolver_home() {  # <worktree>
  local wt=$1 cfg cmd out
  [ -z "${NM_HOME:-}" ] || return 0
  cfg=${FM_CONFIG_OVERRIDE:-${FM_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/config}/nm-home-resolver
  [ -f "$cfg" ] || return 0
  IFS= read -r cmd < "$cfg" || [ -n "$cmd" ] || return 0
  cmd=$(fm_nm_trim "$cmd")
  case "$cmd" in /*) ;; *) return 0 ;; esac
  [ -f "$cmd" ] && [ -x "$cmd" ] || return 0
  out=$(fm_nm_bounded "$wt" 5 "$cmd" "$wt" 2>/dev/null </dev/null) || return 0
  case "$out" in
    /*) ;;
    *) return 0 ;;
  esac
  case "$out" in *$'\n'*) return 0 ;; esac
  [ -d "$out" ] || return 0
  printf '%s\n' "$out"
}

# 0 when the `no-mistakes` arguments are a host read or a run-targeted abort,
# the only calls the home resolver above may redirect: the bare `axi`
# overview, `axi status`, `axi logs`, `runs`, `daemon status`, and
# `axi abort --run <id>`. Anything else, such as starting or driving a run,
# keeps the ambient home.
fm_nm_home_resolver_applies() {  # <no-mistakes args...>
  case "${1:-}" in
    axi)
      [ "$#" -eq 1 ] && return 0
      case "${2:-}" in
        status|logs) return 0 ;;
        abort) [ "${3:-}" = --run ] && [ -n "${4:-}" ] && return 0 ;;
      esac ;;
    runs) return 0 ;;
    daemon) [ "${2:-}" = status ] && return 0 ;;
  esac
  return 1
}

fm_nm_run_bounded() {  # <dir> <timeout_secs> <args...>
  local dir=$1 timeout_secs=$2 home=''
  shift 2
  if fm_nm_home_resolver_applies "$@"; then
    home=$(fm_nm_home_resolver_home "$dir")
  fi
  if [ -n "$home" ]; then
    NM_HOME=$home fm_nm_bounded "$dir" "$timeout_secs" no-mistakes "$@"
  else
    fm_nm_bounded "$dir" "$timeout_secs" no-mistakes "$@"
  fi
}

fm_nm_run_checked() {  # <dir> <timeout_secs> <args...>
  local _dir=$1 _timeout=$2
  shift 2
  if [ -n "${FM_NM_PASS_SNAPSHOT_FILE:-}" ] && [ "${FM_CREW_STATE_NO_SNAPSHOT:-0}" != 1 ]; then
    if fm_nm_pass_snapshot_serve "$_dir" "$_timeout" "$FM_NM_PASS_SNAPSHOT_FILE" "$@"; then
      return 0
    fi
  fi
  fm_nm_run_bounded "$_dir" "$_timeout" "$@" 2>/dev/null
}

fm_nm_run() {  # <dir> <timeout_secs> <args...>
  fm_nm_run_checked "$@" || true
}

# ONE bounded `daemon status` call answering `up`, `unanswered` (the bounded
# call's own 124), or `down`. A clean stop also exits 0, with
# "○ daemon not running".
fm_nm_daemon_answer() {  # <dir> <timeout_secs>
  local rc=0 daemon_status
  daemon_status=$(fm_nm_run_checked "$1" "$2" daemon status) || rc=$?
  fm_nm_daemon_answer_of "$rc" "$daemon_status"
}

fm_nm_daemon_answer_of() {  # <daemon-status-exit> <daemon-status-output>
  local rc=$1 daemon_status=$2
  case "$rc" in
    0)
      if printf '%s\n' "$daemon_status" | grep -Eq '(^|[[:space:]])daemon running([[:space:]]|$)'; then
        printf 'up\n'
      else
        printf 'down\n'
      fi ;;
    124) printf 'unanswered\n' ;;
    *)   printf 'down\n' ;;
  esac
}

# One daemon answer shared by every reader of one observation pass. The daemon
# is a single shared process, so a pass that probes once per worker pays the
# same ~1 s `daemon status` call over and over for a single fact. The pass owner
# creates an empty regular file named nm-daemon-answer in its private work
# directory and hands that path to each reader (fm-heartbeat.sh passes it to its
# rows and, through FM_CREW_STATE_NM_DAEMON_OVERRIDE, to the crew-state children
# of its fleet snapshot). Each line is `<epoch> <up|down> nm_home=<home>`, where
# <home> is the resolved no-mistakes home the answer came from (empty for the
# ambient home), so a site whose resolver gives worktrees different daemons
# never shares one daemon's answer with another's worktree. A reader takes the
# newest line for its own home that is at most FM_NM_DAEMON_SHARED_MAX_AGE
# seconds old and not from the future; otherwise it makes fm_nm_daemon_answer's
# one bounded call and appends an `up` or `down` answer for the readers after
# it. `unanswered` is never shared, because it is the probing reader's own
# bound expiring, not a fact about the daemon, and readers use different
# bounds. A path that is not an existing regular, non-symlink file with that
# exact name is ignored and the reader probes for itself, so an absent,
# removed, or stray path never suppresses a probe and nothing is ever created.
FM_NM_DAEMON_SHARED_MAX_AGE=30
fm_nm_daemon_answer_shared() {  # <dir> <timeout_secs> <shared-answer-file-or-empty>
  local dir=$1 timeout_secs=$2 shared=${3:-} home key now answer='' c_epoch c_answer c_key out rc=0
  case "$shared" in
    nm-daemon-answer|*/nm-daemon-answer) [ -f "$shared" ] && [ ! -L "$shared" ] || shared= ;;
    *) shared= ;;
  esac
  if [ -z "$shared" ]; then
    fm_nm_daemon_answer "$dir" "$timeout_secs"
    return
  fi
  home=$(fm_nm_home_resolver_home "$dir")
  key="nm_home=${home:-${NM_HOME:-}}"
  now=${EPOCHSECONDS:-$(date +%s)}
  while read -r c_epoch c_answer c_key; do
    [ "$c_key" = "$key" ] || continue
    case "$c_answer" in up|down) ;; *) continue ;; esac
    case "$c_epoch" in ''|*[!0-9]*) continue ;; esac
    [ "$c_epoch" -le "$now" ] && [ $((now - c_epoch)) -le "$FM_NM_DAEMON_SHARED_MAX_AGE" ] || continue
    answer=$c_answer
  done < "$shared"
  if [ -z "$answer" ]; then
    # The home is already resolved, so the probe asks it directly rather than
    # letting fm_nm_run_bounded call the resolver a second time.
    if [ -n "$home" ]; then
      out=$(NM_HOME=$home fm_nm_bounded "$dir" "$timeout_secs" no-mistakes daemon status 2>/dev/null) || rc=$?
    else
      out=$(fm_nm_bounded "$dir" "$timeout_secs" no-mistakes daemon status 2>/dev/null) || rc=$?
    fi
    answer=$(fm_nm_daemon_answer_of "$rc" "$out")
    case "$answer" in
      up|down) printf '%s %s %s\n' "${EPOCHSECONDS:-$(date +%s)}" "$answer" "$key" >> "$shared" 2>/dev/null || true ;;
    esac
  fi
  printf '%s\n' "$answer"
}

fm_nm_trim() {
  local s=${1:-}
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

fm_nm_strip_quotes() {
  local s=${1:-}
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  case "$s" in
    \"*\\*\") s=$(fm_nm_toon_read "$s") ;;
    \"*\")
      s="${s#\"}"
      s="${s%\"}"
      ;;
  esac
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Path of no-mistakes' local state database as the CLI would see it from
# worktree $1: <NM_HOME>/state.sqlite, with NM_HOME falling back to the home
# resolver above and then to ~/.no-mistakes, and a relative NM_HOME resolving
# from that worktree. Readers open it with SQLite's mode=ro, so a missing
# database is never created.
fm_nm_state_db() {  # <worktree>
  local root=${NM_HOME:-}
  [ -n "$root" ] || root=$(fm_nm_home_resolver_home "$1")
  [ -n "$root" ] || root=~/.no-mistakes
  case "$root" in
    /*) ;;
    *) root="$1/$root" ;;
  esac
  printf '%s/state.sqlite\n' "$root"
}

# Scalar value of a TOON key in captured `axi status` output $1.
fm_nm_field() {  # <toon-output> <key>
  local line key=${2:-} trimmed
  [ -n "$key" ] || return 0
  case "${1:-}" in
    *"${key}:"*) ;;
    *) return 0 ;;
  esac
  while IFS= read -r line; do
    trimmed="${line#"${line%%[![:space:]]*}"}"
    case "$trimmed" in
      "${key}:"*)
        trimmed="${trimmed#*:}"
        trimmed="${trimmed#"${trimmed%%[![:space:]]*}"}"
        printf '%s\n' "$trimmed"
        return 0
        ;;
    esac
  done <<< "${1:-}"
}

# Full commit sha for sha-ish $2 as seen from worktree $1's own object store;
# empty when the object is absent or ambiguous. Read-only: never fetches,
# never moves refs or custody.
fm_nm_resolve_commit() {  # <worktree> <sha-ish>
  local __pre_br='' __pre_hd='' __sha=${2:-}
  case "$__sha" in
    ''|*[!0-9a-f]*) ;;
    *)
      if [ "${#__sha}" -ge 7 ] && [ "${#__sha}" -le 40 ] \
        && fm_nm_worktree_git_preloaded_into "$1" __pre_br __pre_hd \
        && [ -n "$__pre_hd" ]; then
        case "$__pre_hd" in
          "${__sha}"*) printf '%s\n' "$__pre_hd"; return 0 ;;
        esac
      fi
      ;;
  esac
  git -C "$1" rev-parse --verify --quiet "${2}^{commit}" 2>/dev/null || true
}

# 0 if run head $2 matches worktree $1's code identity, per the same rule
# everywhere this attribution is needed:
#   - missing/empty head: cannot bind; reject
#   - equal commits (short or full SHA): match
#   - worktree HEAD is an ancestor of run head: match (pipeline fix commits on
#     the same history advanced the run tip past local HEAD)
#   - run head is a strict ancestor of worktree HEAD, or diverged: no match
#     (local work advanced outside the run, or the branch tip was rewritten)
# A run head whose object this copy does not have cannot be proven here and is
# rejected; fm_nm_runs_status_for_worktree below owns the one ledger-anchored
# recognition for that case, fm_nm_run_is_executing below is the current-state
# exemption for a live run on this branch regardless of head, and
# fm_nm_run_is_pipeline_owned_active below carries the custody exemption: ANY
# active run - executing or parked - whose pipeline currently owns the branch
# binds without head equality.
#
# This predicate binds one run at a time, and MORE THAN ONE recorded run can
# bind to the same worktree at once: a run that died at the worktree's exact
# commit still binds by the equal-commit rule while its live successor binds by
# the ancestor rule (observed 2026-08: a crashed validation daemon left a failed
# run at the worktree's own commit while the live run that replaced it validated
# a descendant commit on the same branch).
# Head compatibility alone does not establish precedence between runs.
# fm_nm_select_run below owns identity-aware selection for current-state reads;
# fm_nm_runs_status_for_worktree owns the coarse ledger fallback.
# Look up preloaded worktree branch and HEAD SHA from FM_GIT_PRELOAD_FILE
# (<wt>\t<branch>\t<head_sha>). Uses IFS= read + parameter expansion so
# consecutive tabs (detached HEAD with empty branch) never collapse.
fm_nm_worktree_git_preloaded_into() {  # <wt> <branch-var> <head-var>
  local __wt=$1 __bvar=$2 __hvar=$3 __gfile=${FM_GIT_PRELOAD_FILE:-}
  local __row __row_wt __row_rest __row_br __row_hd
  [ -n "$__wt" ] && [ -n "$__gfile" ] && [ -f "$__gfile" ] && [ ! -L "$__gfile" ] && [ -r "$__gfile" ] || return 1
  while IFS= read -r __row || [ -n "$__row" ]; do
    __row_wt=${__row%%$'\t'*}
    if [ "$__row_wt" = "$__wt" ] && [ "$__row_wt" != "$__row" ]; then
      __row_rest=${__row#*$'\t'}
      __row_br=${__row_rest%%$'\t'*}
      if [ "$__row_br" != "$__row_rest" ]; then
        __row_hd=${__row_rest#*$'\t'}
      else
        __row_hd=''
      fi
      printf -v "$__bvar" '%s' "$__row_br"
      printf -v "$__hvar" '%s' "$__row_hd"
      return 0
    fi
  done < "$__gfile"
  return 1
}

fm_nm_head_matches_worktree() {  # <worktree> <run_head>
  local wt=$1 run_head=$2 local_full='' run_full _pre_br='' _preloaded=0
  [ -n "$run_head" ] || return 1
  if fm_nm_worktree_git_preloaded_into "$wt" _pre_br local_full && [ -n "$local_full" ]; then
    _preloaded=1
  else
    local_full=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || return 1
  fi
  [ "$run_head" = "$local_full" ] && return 0
  if [ "$_preloaded" -eq 1 ]; then
    case "$run_head" in
      *[!0-9a-f]*) ;;
      *)
        if [ "${#run_head}" -ge 7 ] && [ "${#run_head}" -lt 40 ]; then
          case "$local_full" in
            "${run_head}"*) return 0 ;;
          esac
        fi
        ;;
    esac
  fi
  run_full=$(fm_nm_resolve_commit "$wt" "$run_head")
  [ -n "$run_full" ] || return 1
  [ "$run_full" = "$local_full" ] && return 0
  git -C "$wt" merge-base --is-ancestor "$local_full" "$run_full" 2>/dev/null
}

# Liveness class of a recorded ledger status word.
# The coarse `no-mistakes runs` ledger emits database status words; an
# `axi status` run object reports its terminal result through its own outcome
# field as well, which fm_nm_run_is_active below checks directly.
fm_nm_run_status_class() {  # <status_word>
  case "${1:-}" in
    completed|failed|cancelled|handed_off) printf 'terminal' ;;
    pending|running)                       printf 'live' ;;
    *)                                     printf 'unknown' ;;
  esac
}

# 0 when the status identity with $3 is newer than the same-branch candidate
# run with $2; 2 means same-head ULIDs share a creation timestamp. The runs
# ledger $6 is read only for different heads.
fm_nm_run_is_newer_than() {  # <branch> <candidate-id> <reported-id> <candidate-head> <reported-head> <runs-list>
  local branch=$1 selected_id=$2 reported_id=$3 selected_head=$4 reported_head=$5 runs=$6 first_match
  if [ -n "$selected_head" ] && [ "${selected_head:0:7}" = "${reported_head:0:7}" ]; then
    [[ "$selected_id" =~ ^[0-9A-HJKMNP-TV-Z]{26}$ && "$reported_id" =~ ^[0-9A-HJKMNP-TV-Z]{26}$ ]] || return 1
    [ "${selected_id:0:10}" = "${reported_id:0:10}" ] && return 2
    [[ "${reported_id:0:10}" > "${selected_id:0:10}" ]] && return 0
    return 1
  fi
  [ -n "$selected_head" ] && [ -n "$reported_head" ] \
    && [ "${selected_head:0:7}" != "${reported_head:0:7}" ] || return 1
  first_match=$(printf '%s\n' "$runs" | awk -v branch="$branch" \
    -v selected="${selected_head:0:7}" -v reported="${reported_head:0:7}" '
    $2 == branch {
      if (index($3, selected) == 1) { selected_count++; if (first == "") first = "selected" }
      else if (index($3, reported) == 1) { reported_count++; if (first == "") first = "reported" }
    }
    END {
      if (selected_count == 1 && reported_count == 1) print first
    }')
  [ "$first_match" = reported ]
}

# Select from a complete `no-mistakes axi` overview with the existing awk
# toolchain. A capped overview requires an optional Python 3 sqlite3 reader
# for a read-only same-branch query of the state database fm_nm_state_db
# locates for the worktree.
# Repo identity is the overview's own top-level `repo:` line, which every axi
# release emits: it is the `working_path` the CLI itself resolved for the
# queried worktree. That is NOT the task worktree path in general - a linked
# git worktree resolves to its main clone's registered path (observed
# 2026-09-22 on v1.79.0: every task copy of a firstmate home reports
# `repo: <home clone>`, and looking the repo up by the task worktree path
# matched no row, so every capped read reported the inventory unreadable).
# The recorded spelling is matched exactly, so an overview without exactly one
# absolute `repo:` line, or with one the inventory does not record, reads as
# unreadable rather than guessed among candidates.
# The reader subprocess is bounded by $4 seconds (default 10), so a contended
# database can never outlast the caller's per-read budget.
# If that reader or inventory is unavailable, report unknown with available
# candidate ids rather than treating the displayed window as complete.
# Structural completeness applies to the whole table; semantic validation
# applies only to the requested branch, after complete identity lookup when
# capped. Branch names are matched exactly without a character whitelist.
# Its rows are ordered by creation time descending (not last update), then id.
# The newest same-branch row is the candidate regardless of outcome: an older
# live run must not hide a newer failure. If the newest is live and another
# same-branch live run exists, neither has exclusive authority: report all
# candidate ids as unknown. A newer live row can replace cancelled history,
# but the caller must fetch its full status BY ID and prove branch/head,
# executing status, or active pipeline custody before using its steps.
# Never reuse another run's gate detail.
# This is a read-only selection, not teardown authorization.
#
# Prints selected|id|status|candidate-ids, unknown|reason, absent (no row
# for this branch), or unavailable (CLI has no overview table). Malformed or
# structurally truncated tables report unknown, retaining every readable
# same-branch candidate id.
fm_nm_select_run() {  # <branch> <axi-overview> <worktree> [timeout_secs]
  local selection inventory available_ids timeout_secs=${4:-10}
  case "$timeout_secs" in ''|*[!0-9]*) timeout_secs=10 ;; esac
  if [ -n "${NM_SNAPSHOT_SELECT_OUT:-}" ] \
    && [ "${1:-}" = "${NM_SNAPSHOT_SELECT_BRANCH:-}" ] \
    && [ "${2:-}" = "${NM_SNAPSHOT_OVERVIEW_OUT:-}" ]; then
    printf '%s\n' "$NM_SNAPSHOT_SELECT_OUT"
    return 0
  fi
  selection=$(printf '%s\n' "$2" | awk -v branch="$1" '
    function scalar(s) {
      sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s)
      if (s ~ /^".*"$/) s = substr(s, 2, length(s)-2)
      return s
    }
    function row_fields(s, f, i, ch, n, quoted, escaped) {
      for (i in f) delete f[i]
      n = 1; f[n] = ""
      for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (escaped) { f[n] = f[n] ch; escaped = 0 }
        else if (quoted && ch == "\\") escaped = 1
        else if (ch == "\"") quoted = !quoted
        else if (!quoted && ch == ",") { n++; f[n] = "" }
        else f[n] = f[n] ch
      }
      if (quoted || escaped) return 0
      for (i = 1; i <= n; i++) {
        sub(/^[ \t]+/, "", f[i]); sub(/[ \t]+$/, "", f[i])
      }
      return n
    }
    /^count: / {
      if (counts++) bad = 1
      count = scalar(substr($0, 8))
      if (count !~ /^[0-9]+ of [0-9]+ total$/) bad = 1
      split(count, c, " "); shown = c[1]; total = c[3]
    }
    /^runs\[[0-9]+\]\{id,branch,status,head,pr\}:$/ {
      if (found++) bad = 1
      expected = $0; sub(/^runs\[/, "", expected); sub(/\].*$/, "", expected)
      inrows = 1; next
    }
    /^runs\[/ { bad = 1; found = 1 }
    inrows && /^[ \t]+/ {
      seen++
      n = row_fields($0, f)
      if (n != 5) bad = 1
      id = f[1]; br = f[2]; st = f[3]; head = f[4]
      if (br != branch) next
      if (id ~ /^[A-Za-z0-9_-]+$/) {
        if (known[id]++) invalid_run = 1
        else ids = ids (ids == "" ? "" : ", ") id
      }
      if (n != 5) next
      if (id !~ /^[A-Za-z0-9_-]+$/ ||
          st !~ /^[a-z_-]+$/ || head !~ /^[a-fA-F0-9]+$/ || length(head) < 7 || length(head) > 40) {
        invalid_run = 1; next
      }
      if (first == "") { first = id; first_status = st }
      if (st == "running" || st == "pending") live++
      if (st !~ /^(pending|running|completed|failed|cancelled|handed_off)$/) unknown_status = 1
      next
    }
    inrows { inrows = 0 }
    END {
      if (!found) print "unavailable"
      else if (bad || counts != 1 || (seen+0) != (expected+0) || (seen+0) != (shown+0) || (total+0) < (shown+0))
        print "unknown|unreadable runs table; run ids: " ids
      else if ((shown+0) < (total+0)) print "incomplete|" ids
      else if (invalid_run) print "unknown|unreadable runs table; run ids: " ids
      else if (unknown_status) print "unknown|unrecognized run status; run ids: " ids
      else if (first == "") print "absent"
      else if ((first_status == "running" || first_status == "pending") && live > 1)
        print "unknown|competing live runs; run ids: " ids
      else print "selected|" first "|" first_status "|" ids
    }
  ')
  case "$selection" in
    incomplete\|*) available_ids=${selection#*|} ;;
    *) printf '%s\n' "$selection"; return ;;
  esac
  if ! inventory=$(fm_nm_bounded "$3" "$timeout_secs" python3 - "$1" "$2" "$available_ids" "$(fm_nm_state_db "$3")" 2>/dev/null <<'PY'
import json
import os
import re
import sqlite3
import sys
from contextlib import closing
from pathlib import Path

branch, overview, available_ids, database = sys.argv[1:]
ids = available_ids.split(", ") if available_ids else []
try:
    repos = [line[6:].strip() for line in overview.splitlines() if line.startswith("repo: ")]
    if len(repos) != 1:
        raise ValueError
    repo_path = json.loads(repos[0]) if repos[0].startswith('"') else repos[0]
    if not isinstance(repo_path, str) or not os.path.isabs(repo_path):
        raise ValueError
    with closing(sqlite3.connect(Path(database).as_uri() + "?mode=ro", uri=True, timeout=30)) as db:
        db.execute("BEGIN")
        repo = db.execute("SELECT id FROM repos WHERE working_path = ?", (repo_path,)).fetchall()
        if len(repo) != 1:
            raise ValueError
        rows = db.execute(
            "SELECT id, branch, status, head_sha FROM runs WHERE repo_id = ? AND branch = ? "
            "ORDER BY created_at DESC, id DESC", (repo[0][0], branch)
        ).fetchall()
    displayed_ids = set(ids)
    for row in rows:
        if isinstance(row[0], str) and re.fullmatch(r"[A-Za-z0-9_-]+", row[0]) and row[0] not in ids:
            ids.append(row[0])
    if not displayed_ids.issubset(row[0] for row in rows):
        raise ValueError
    for row in rows:
        if (not all(isinstance(value, str) for value in row)
                or not re.fullmatch(r"[A-Za-z0-9_-]+", row[0]) or row[1] != branch
                or not re.fullmatch(r"[a-z_-]+", row[2]) or not re.fullmatch(r"[a-fA-F0-9]{7,40}", row[3])):
            raise ValueError
    print("count: %d of %d total" % (len(rows), len(rows)))
    print("runs[%d]{id,branch,status,head,pr}:" % len(rows))
    for row in rows:
        print("  " + ",".join(json.dumps(value, ensure_ascii=False) for value in row) + ',""')
except (ValueError, OSError, sqlite3.Error):
    print("unknown|complete same-branch run inventory unreadable; run ids: " + ", ".join(ids))
PY
  ); then
    printf 'unknown|complete same-branch run inventory reader unavailable; run ids: %s\n' "$available_ids"
    return
  fi
  case "$inventory" in
    unknown\|*) selection=$inventory ;;
    *) selection=$(fm_nm_select_run "$1" "$inventory" "$3" "$timeout_secs") ;;
  esac
  case "$selection" in
    selected\|*|unknown\|*|absent) printf '%s\n' "$selection" ;;
    *) printf 'unknown|complete same-branch run inventory unreadable; run ids: %s\n' "$available_ids" ;;
  esac
}

# branch_sync.state from captured `axi status` TOON $1: the scalar directly
# under the top-level `branch_sync:` block. The first `state:` inside the
# block is the direct child (the nested local/pipeline/target/remote
# sub-blocks carry no `state:` key). Empty when the block is absent: no run
# on the current branch, another branch's run, or a CLI without branch sync.
fm_nm_branch_sync_state() {  # <toon-output>
  local s
  case "${1:-}" in
    *branch_sync:*) ;;
    *) return 0 ;;
  esac
  s=$(printf '%s\n' "$1" \
    | sed -n '/^[[:space:]]*branch_sync:[[:space:]]*$/,/^[^[:space:]][^:]*:/s/^[[:space:]]\{1,\}state:[[:space:]]*\(.*\)/\1/p' \
    | head -1)
  fm_nm_strip_quotes "$s"
}

# One scalar from a nested block of the top-level `branch_sync:` block in
# captured `axi status` TOON $1: `<sub>.<key>` such as `next_action.code` or
# `pipeline.current_head`. Empty when either block or the key is absent.
# Indentation bounds each block, so a same-named key in a sibling sub-block
# (every sub-block of branch_sync carries its own `head`-like keys) is never
# read in its place.
fm_nm_branch_sync_nested() {  # <toon-output> <sub-block> <key>
  local s
  s=$(printf '%s\n' "$1" | awk -v sub_block="$2" -v key="$3" '
    function indent(line) { match(line, /[^ ]/); return RSTART - 1 }
    /^[^[:space:]]/ { in_sync = ($0 ~ /^branch_sync:[[:space:]]*$/); in_sub = 0; next }
    !in_sync { next }
    {
      ind = indent($0)
      if (in_sub && ind <= sub_ind) in_sub = 0
      if (!in_sub && $0 ~ ("^[[:space:]]+" sub_block ":[[:space:]]*$")) { in_sub = 1; sub_ind = ind; next }
      if (in_sub && ind > sub_ind && $0 ~ ("^[[:space:]]+" key ":")) {
        sub(("^[[:space:]]+" key ":[[:space:]]*"), "")
        print
        exit
      }
    }')
  fm_nm_strip_quotes "$s"
}

# 0 if the run in captured `axi status` TOON $1 is still in flight: no
# terminal outcome and no terminal status.
fm_nm_run_is_active() {  # <toon-output>
  local status outcome
  status=$(fm_nm_strip_quotes "$(fm_nm_field "$1" status)")
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$1" outcome)")
  [ -z "$outcome" ] || return 1
  case "$status" in completed|failed|cancelled|handed_off) return 1 ;; esac
}

# The custody exemption to the head rule above: while the pipeline OWNS the
# branch (branch_sync.state=pipeline_owned), the daemon's own branch
# attribution IS the attribution for an ACTIVE run, and
# head equality must not be required - the pipeline's lane head is routinely
# not a git object in the task worktree (rebase and fix commits that were
# never pushed back), so the head rule rejects exactly the run that is most
# current. The exemption never applies to a terminal run: a terminal run has
# released the branch, and binding one by branch name alone is the historical
# reused-branch misattribution the head rule exists to prevent.
fm_nm_run_is_pipeline_owned_active() {  # <toon-output>
  [ "$(fm_nm_branch_sync_state "$1")" = pipeline_owned ] || return 1
  fm_nm_run_is_active "$1"
}

# The gate evidence in an `axi status` TOON, as ONE set of patterns. Both
# readers must agree exactly: fm_nm_run_is_parked below decides whether a run
# keeps the strict head rule, and fm-crew-state.sh's nm_gate_step_row /
# nm_gate_status / nm_has_gate render the `parked at <gate>` detail from the
# same evidence. If a new parked marker is added to one reader only, an
# unverified run's gate detail reaches the crew report.
FM_NM_GATE_LINE_RE='^[[:space:]]*gate:[[:space:]]*'
FM_NM_AWAITING_AGENT_RE='^[[:space:]]*awaiting_agent:'
FM_NM_GATE_SCALAR_RE='^[[:space:]]*(status|state):[[:space:]]*"?(awaiting_approval|fix_review)"?[[:space:]]*$'
FM_NM_GATE_ROW_RE='^[[:space:]]*[^,]+,[[:space:]]*"?(awaiting_approval|fix_review)"?[[:space:]]*,'

# 0 if the run in captured `axi status` TOON $1 carries any of those PARKED
# markers. The top-level `status:` word alone does NOT decide this: the CLI
# leaves it at `running` while a run waits at a gate, so the word and the gate
# markers routinely disagree.
fm_nm_run_is_parked() {  # <toon-output>
  case "${1:-}" in
    *gate:*|*awaiting_agent:*|*awaiting_approval*|*fix_review*) ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$1" | grep -Eq \
    "$FM_NM_GATE_LINE_RE|$FM_NM_AWAITING_AGENT_RE|$FM_NM_GATE_SCALAR_RE|$FM_NM_GATE_ROW_RE"
}

# 0 if the run in captured `axi status` TOON $1 is EXECUTING: in flight and
# actively working (pending, running, fixing, or ci), not parked at a gate.
# Read-only current-state reporting (fm-crew-state.sh) treats an executing run
# on the task's own branch as authoritative REGARDLESS of head: the pipeline
# rebases the branch and commits fix rounds in its own checkout, so a live run's
# head routinely differs from the task worktree's local head, and falling back
# to an older run that matches the local head reads a working crew as failed.
# A run parked at a gate keeps the strict head rule, and no destructive caller
# uses this predicate: teardown stays on fm_nm_head_matches_worktree and the
# ledger rule below.
# This predicate reads the RECORD only; it cannot tell a live run from one whose
# daemon died still saying `running`. The head-free route through it is the
# caller's to license, and fm-crew-state.sh pairs it with an explicit
# daemon-down probe for exactly that reason.
# All four accepted words reach here on BOTH surfaces. The overview table
# fm_nm_select_run validates carries a narrower column
# (pending|running|completed|failed|cancelled|handed_off, its unknown_status check), but that column is not
# what this predicate reads: the selected-run route re-reads the run by id and
# passes that DETAIL object, whose own vocabulary check admits `fixing` and `ci`
# as live, and the legacy bare-status route passes the same detail shape.
# Dropping them would report a fix round or a ci wait as idle, which is the
# misreport this predicate exists to prevent.
fm_nm_run_is_executing() {  # <toon-output>
  fm_nm_run_is_active "$1" || return 1
  fm_nm_run_is_parked "$1" && return 1
  case "$(fm_nm_strip_quotes "$(fm_nm_field "$1" status)")" in
    pending|running|fixing|ci) return 0 ;;
  esac
  return 1
}

# Status of the ci step for the run in captured `axi status` TOON $1 whose
# top-level status word is $2: `running`, `fixing`, or nothing when the ci step
# is not active. Only rows inside the run's `steps[N]{...}:` table (within its
# declared row count, whether indented under `run:` or top-level as emitted by
# fm-nm-snapshot.py) are inspected, so rows in unrelated tables never match.
# A run that is fixing reads `fixing` whatever the steps table says, and a
# top-level `ci` run with no ci row reads `running`.
fm_nm_ci_step_status() {  # <toon-output> <run-status>
  local st
  if [ "${2:-}" = fixing ]; then
    printf 'fixing'
    return 0
  fi
  st=$(printf '%s\n' "$1" | awk '
    /^run:[ \t]*$/ { sec = "run"; in_steps = 0; steps_left = 0; next }
    /^steps\[[0-9]+\]\{[^}]*\}:[ \t]*$/ {
      sec = "steps"
      cnt = $0; sub(/^steps\[/, "", cnt); sub(/\].*$/, "", cnt)
      steps_left = cnt + 0; in_steps = (steps_left > 0); hdr = 1
      next
    }
    /^[^ \t]/ { sec = ""; in_steps = 0; steps_left = 0; next }
    sec == "run" && /^  steps\[[0-9]+\]\{[^}]*\}:[ \t]*$/ {
      cnt = $0; sub(/^  steps\[/, "", cnt); sub(/\].*$/, "", cnt)
      steps_left = cnt + 0; in_steps = (steps_left > 0); hdr = 3
      next
    }
    in_steps {
      if ($0 ~ /^[ \t]*$/) { in_steps = 0; steps_left = 0; next }
      match($0, /[^ \t]/)
      if (RSTART <= hdr) { in_steps = 0; steps_left = 0; next }
      steps_left--
      if (steps_left <= 0) in_steps = 0
      line = $0; sub(/^[ \t]+/, "", line)
      if (line ~ /^ci,[ \t]*"?(running|fixing)"?[ \t]*,/) {
        split(line, col, ",")
        v = col[2]; sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
        if (v ~ /^"[^"]*"$/) { sub(/^"/, "", v); sub(/"$/, "", v) }
        if (v == "running" || v == "fixing") { print v; exit }
      }
      next
    }
  ')
  if [ -n "$st" ]; then
    printf '%s' "$st"
    return 0
  fi
  [ "${2:-}" != ci ] || printf 'running'
}

# Verdict of ci step log text $1, as `green`, `no-checks`, `not-ready`, or
# `unknown`.
# Root cause of the PR #252 incident (2026-07): for a repo where merge is left
# to the operator, no-mistakes' ci step (and therefore top-level status/outcome)
# stays "running" for the ENTIRE CI-monitor phase, including long after GitHub
# reports every check green - it only reaches outcome=passed once the PR is
# actually merged (or failed/cancelled if closed). `axi status`'s steps[] table
# never distinguishes "still waiting on checks" from "checks green, waiting on
# merge": both read as plain `ci,running,...`. The only place that transition is
# recorded is the ci step's own log text, e.g. "all CI checks passed - still
# monitoring until merged or closed" or "no CI checks reported - still
# monitoring until merged or closed" (verified against 360+ real run logs under
# ~/.no-mistakes/logs/*/ci.log on the installed v1.32.2 binary, including the
# actual PR #252 run), or, for a repository whose config declares no_ci: true,
# "repository declares no CI (no_ci: true) - treating as all checks passed -
# still monitoring until merged or closed" (pinned from no-mistakes v1.84.0).
# That no_ci sentence reads as no-checks, like the zero-checks marker: no check
# ever verified the PR, so crew-state keeps it working and never promotes a
# worker's own "checks green" claim, even though its text says
# "all checks passed".
# The MOST RECENT recognized marker decides (the log is
# append-only/chronological, so the last match is current): green with nothing
# red after it means CI is green right now, still only waiting on merge/close.
# "base branch advanced (..), re-arming CI monitor timeout" is deliberately NOT
# a marker: the monitor logs a checks state only when that state changes, and a
# base advance re-arms only its idle timeout without clearing readiness, so the
# green marker before it is still current (no-mistakes' own ci-log parser
# ignores the line the same way, v1.32.2 through v1.79.0). Reading it as
# not-ready held a green PR at working for as long as main kept advancing.
fm_nm_ci_log_state() {  # <ci-log>
  local marker
  marker=$(printf '%s\n' "$1" \
    | grep -E 'CI checks passed|repository declares no CI \(no_ci: true\)|no CI checks reported - still monitoring|no CI checks reported yet|checks failed|issues detected|CI checks running' \
    | tail -1)
  case "$marker" in
    *"repository declares no CI (no_ci: true)"*) printf 'no-checks' ;;
    *"checks passed"*) printf 'green' ;;
    *"no CI checks reported - still monitoring"*) printf 'no-checks' ;;
    *"no CI checks reported yet"*|*"checks failed"*|*"issues detected"*|*"CI checks running"*) printf 'not-ready' ;;
    *) printf 'unknown' ;;
  esac
}

# Structural validation for one ledger row, already split into its columns.
# Both readers of the `no-mistakes runs` listing apply exactly this rule, so a
# row one of them rejects is never evidence for the other.
fm_nm_runs_row_valid() {  # <status> <branch> <sha> <day> <clock> <pr> <extra>
  local st=$1 br=$2 sha=$3 day=$4 clock=$5 pr=$6 extra=$7
  local year_num month_num day_num max_day
  [ -n "$st" ] && [ -n "$br" ] && [ -n "$sha" ] && [ -n "$day" ] && [ -n "$clock" ] || return 1
  [ -z "$extra" ] || return 1
  case "$st" in *[!a-z_-]*) return 1 ;; esac
  case "$br" in *[!A-Za-z0-9._/-]*) return 1 ;; esac
  case "$sha" in *[!A-Fa-f0-9]*) return 1 ;; esac
  case "$day" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) return 1 ;; esac
  case "$clock" in [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;; *) return 1 ;; esac
  case "$pr" in ''|https://*) ;; *) return 1 ;; esac
  [ "${#sha}" -ge 7 ] && [ "${#sha}" -le 40 ] || return 1
  year_num=$((10#${day%%-*}))
  month_num=${day#*-}; month_num=${month_num%%-*}; month_num=$((10#$month_num))
  day_num=$((10#${day##*-}))
  [ "$year_num" -gt 0 ] && [ "$month_num" -ge 1 ] && [ "$month_num" -le 12 ] || return 1
  case "$month_num" in
    1|3|5|7|8|10|12) max_day=31 ;;
    4|6|9|11) max_day=30 ;;
    2)
      if (( year_num % 400 == 0 || (year_num % 4 == 0 && year_num % 100 != 0) )); then
        max_day=29
      else
        max_day=28
      fi
      ;;
  esac
  [ "$day_num" -ge 1 ] && [ "$day_num" -le "$max_day" ] || return 1
  return 0
}

# ONE owner for attribution from the pipeline's own runs ledger, replacing a
# per-row scan-and-skip. The ledger is the real top-level `no-mistakes runs
# --limit N` listing (plain text, no run id, no quoting, newest-first, columns
# "<status> <branch> <short-sha> <date> [<pr-url>]"; the `axi` surface has no
# runs-listing subcommand - verified against the installed CLI). Prints the
# status word of the branch's CURRENT run row, or nothing when the ledger
# cannot prove attribution. When optional expected head $4 is supplied, its
# abbreviated commit identity must match the newest row. The branch's NEWEST
# row alone decides; older rows are history and never answer for the present:
#   - newest row's head resolves and matches the worktree (fm_nm_head_matches_worktree):
#     its status word
#   - newest row's head resolves but does not match: nothing (a newer run that
#     is not this worktree's makes every older row stale history)
#   - newest row's head does not resolve in this copy (the pipeline committed
#     its fix round in its own checkout and the task copy never fetched it):
#     recognized ONLY as a provable pipeline-owned continuation of the
#     submitted head, which requires ALL of: the row is ACTIVE (status
#     running), and the immediately older row for the SAME branch resolves to
#     EXACTLY the worktree HEAD. The pipeline's own ledger then proves an
#     unbroken run sequence from a run that ended at the submitted head to an
#     active run on the same branch - the anchored active row's status word is
#     printed. Anything else (no anchor row, an anchor that is merely an
#     ancestor, a terminal unresolvable row) prints nothing, so branch-name
#     coincidence, arbitrary remote state, and other tasks' runs never match.
# An older live row never displaces a newer terminal result.
# There is no branch-name-only acceptance here: a live row whose head this copy
# cannot tie to the worktree is not this worktree's run just because the branch
# name matches. The one live bind is the EXECUTING record on the `axi status`
# route (fm_nm_run_is_executing above), which the caller pairs with its own
# liveness evidence.
# Read-only: git reads resolve objects in place; custody never changes.
fm_nm_runs_status_for_worktree() {  # <worktree> <branch> <runs-list-output> [expected-head]
  local wt=$1 branch=$2 list=$3 expected_head=${4:-}
  local local_full='' _pre_br='' row_full row st br sha day clock pr extra pending_st=''
  local decided=''
  if ! fm_nm_worktree_git_preloaded_into "$wt" _pre_br local_full || [ -z "$local_full" ]; then
    local_full=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || return 0
  fi
  [ -n "$list" ] || return 0
  while IFS= read -r row; do
    row=$(fm_nm_trim "$row")
    [ -n "$row" ] || continue
    IFS=$' \t' read -r st br sha day clock pr extra <<< "$row"
    fm_nm_runs_row_valid "$st" "$br" "$sha" "$day" "$clock" "$pr" "$extra" || break
    [ "$br" = "$branch" ] || continue
    if [ -n "$pending_st" ]; then
      # This is the row immediately older than the active unresolvable row:
      # the only admissible anchor, and only exact head equality proves the
      # worktree still sits at the submitted head.
      if [ "$(fm_nm_resolve_commit "$wt" "$sha")" = "$local_full" ]; then
        decided=$pending_st
      fi
      break
    fi
    if [ -n "$expected_head" ]; then
      case "$expected_head" in *[!A-Fa-f0-9]*|'') break ;; esac
      [ "${#expected_head}" -ge 7 ] && [ "${#expected_head}" -le 40 ] || break
      case "$expected_head" in
        "$sha"*) ;;
        *) case "$sha" in "$expected_head"*) ;; *) break ;; esac ;;
      esac
    fi
    row_full=$(fm_nm_resolve_commit "$wt" "$sha")
    if [ -n "$row_full" ]; then
      if fm_nm_head_matches_worktree "$wt" "$sha"; then
        decided=$st
      fi
      break
    fi
    [ "$st" = running ] || break
    pending_st=$st
  done <<< "$list"
  printf '%s' "$decided"
  return 0
}

# Values of column $3 in table $2 (for example `steps` or `active_steps`) of
# captured `axi status` TOON $1, one value per row, with quoted JSON escapes
# decoded (including embedded newlines). The column
# is found by name in the table's own header, so column order is never
# assumed; commas and escaped quotes inside a quoted cell do not split it.
# Prints nothing when the table or column is absent.
fm_nm_table_column() {  # <toon-output> <table> <column> [filter-column filter-value exclude]
  case "${1:-}" in
    *"${2}["*) ;;
    *) return 0 ;;
  esac
  fm_nm_toon_read "$1" "$2" "$3" "${4:-}" "${5:-}" "${6:-0}"
}

fm_nm_toon_read() {
  printf '%s\n' "$1" | LC_ALL=C awk -v table="${2:-}" -v column="${3:-}" \
    -v filter_column="${4:-}" -v filter_value="${5:-}" -v exclude="${6:-0}" '
    function hex(s,    n, i, v) {
      n = 0
      for (i = 1; i <= length(s); i++) {
        v = index("0123456789abcdef", tolower(substr(s, i, 1))) - 1
        if (v < 0) return -1
        n = n * 16 + v
      }
      return n
    }
    function utf8(n) {
      if (n < 128) return sprintf("%c", n)
      if (n < 2048) return sprintf("%c%c", 192 + int(n / 64), 128 + n % 64)
      if (n < 65536) return sprintf("%c%c%c", 224 + int(n / 4096), 128 + int(n / 64) % 64, 128 + n % 64)
      return sprintf("%c%c%c%c", 240 + int(n / 262144), 128 + int(n / 4096) % 64, 128 + int(n / 64) % 64, 128 + n % 64)
    }
    function value(s,    out, i, c, e, n, low) {
      if (substr(s, 1, 1) != "\"" || substr(s, length(s), 1) != "\"") return s
      s = substr(s, 2, length(s) - 2); out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\" && i < length(s)) {
          e = substr(s, ++i, 1)
          if (e == "n") c = "\n"
          else if (e == "r") c = "\r"
          else if (e == "t") c = "\t"
          else if (e == "b") c = "\b"
          else if (e == "f") c = "\f"
          else if (e == "\"" || e == "\\" || e == "/") c = e
          else if (e == "u" && length(s) - i >= 4 && (n = hex(substr(s, i + 1, 4))) >= 0) {
            i += 4
            if (n >= 55296 && n <= 56319 && substr(s, i + 1, 2) == "\\u") {
              low = hex(substr(s, i + 3, 4))
              if (low >= 56320 && low <= 57343) { n = 65536 + (n - 55296) * 1024 + low - 56320; i += 6 }
            }
            c = utf8(n)
          } else c = "\\" e
        }
        out = out c
      }
      return out
    }
    function cells(line, out,    n, i, c, q, cur) {
      n = 0; cur = ""; q = 0
      for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        if (q && c == "\\" && i < length(line)) { cur = cur c substr(line, ++i, 1); continue }
        if (c == "\"") q = !q
        if (c == "," && !q) { out[++n] = cur; cur = ""; continue }
        cur = cur c
      }
      out[++n] = cur
      return n
    }
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    !table { print value($0); next }
    !inblock {
      if (match($0, "^[ \t]*" table "\\[[0-9]+\\]\\{[^}]*\\}:")) {
        hdr = index($0, table)
        cols = substr($0, index($0, "{") + 1)
        cols = substr(cols, 1, index(cols, "}") - 1)
        ncol = split(cols, names, ",")
        want = 0
        filter_index = 0
        for (i = 1; i <= ncol; i++) {
          if (trim(names[i]) == column) want = i
          if (trim(names[i]) == filter_column) filter_index = i
        }
        if (!want) exit
        inblock = 1
      }
      next
    }
    {
      if ($0 ~ /^[ \t]*$/) exit
      match($0, /[^ \t]/)
      if (RSTART <= hdr) exit
      n = cells(trim($0), row)
      matches = (filter_index && filter_index <= n && value(trim(row[filter_index])) == filter_value)
      if (filter_column && matches == exclude) next
      print (want <= n ? value(trim(row[want])) : "")
    }
  '
}

# Validation progress of the run in captured `axi status` TOON $1, as
# "<percent>\t<position>\t<total>\t<step>\t<round>": <total> is the number of
# rows in the run's steps[] table, completed and skipped steps count as done,
# <percent> is done*100/total, <step> is the active step (from active_steps[],
# else the first step not yet done) at 1-based <position>, and <round> is the
# active step's round, such as `auto-fix 1/3`. Fails when the run has no steps
# table. Display only: it does not decide which run is the task's.
fm_nm_run_progress() {  # <toon-output>
  local names=() statuses=() total done=0 position=0 step='' round='' active i
  while IFS= read -r i; do names+=("$i"); done < <(fm_nm_table_column "$1" steps step)
  while IFS= read -r i; do statuses+=("$i"); done < <(fm_nm_table_column "$1" steps status)
  total=${#names[@]}
  [ "$total" -gt 0 ] || return 1
  for ((i = 0; i < total; i++)); do
    case "${statuses[i]:-}" in
      completed | skipped) done=$((done + 1)) ;;
      *) [ -n "$step" ] || { step=${names[i]}; position=$((i + 1)); } ;;
    esac
  done
  active=$(fm_nm_table_column "$1" active_steps step | head -1)
  if [ -n "$active" ]; then
    for ((i = 0; i < total; i++)); do
      [ "${names[i]}" = "$active" ] || continue
      step=$active
      position=$((i + 1))
      round=$(fm_nm_table_column "$1" active_steps round | head -1)
      break
    done
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$((done * 100 / total))" "$position" "$total" "$step" "$round"
}

# The branch's NEWEST ledger row as "<status>|<short-sha>|<pr>", or nothing when
# the branch has no row. The ledger is newest-first and its newest row for a branch
# IS that branch's current run, which is the same rule
# fm_nm_runs_status_for_worktree applies; this accessor exists because a caller
# holding a TERMINAL run answer needs to know whether a LATER run has since
# superseded it, which the status word alone cannot say. The ledger has no run
# ID, so these fields can expose disagreement with a full run answer but cannot
# establish identity; BINDING a run still needs the strict rules above.
fm_nm_runs_newest_for_branch() {  # <branch> <runs-list-output>
  local branch=$1 list=$2 row st br sha day clock pr extra
  [ -n "$list" ] || return 0
  while IFS= read -r row; do
    row=$(fm_nm_trim "$row")
    [ -n "$row" ] || continue
    IFS=$' \t' read -r st br sha day clock pr extra <<< "$row"
    fm_nm_runs_row_valid "$st" "$br" "$sha" "$day" "$clock" "$pr" "$extra" || break
    [ "$br" = "$branch" ] || continue
    printf '%s|%s|%s' "$st" "$sha" "$pr"
    return 0
  done <<< "$list"
  return 0
}

# --- read-only SQLite status snapshot (one snapshot per supervision sweep) --
# Reads <NM_HOME>/state.sqlite strictly read-only (?mode=ro + PRAGMA
# query_only=ON) behind a schema-version and column-contract guard, caching
# one short-lived snapshot across crewmate reads in a supervision sweep and
# failing closed (returning 1) when the database is absent, unreadable,
# corrupt, or uses an unknown schema version so callers fall back to the
# daemon/CLI calls. Never creates or writes state.sqlite.
# A capture reads only the worktree's own repository: its runs, plus step rows
# for the newest and newest-active run of each branch. Each repository entry
# and the repos map are reused until FM_NM_SNAPSHOT_TTL seconds old.
# Active steps are marked quiet after <NM_HOME>/config.yaml's
# step_quiet_warning (the CLI default 10m when absent); an unparseable or
# non-positive value falls back to the CLI.
FM_NM_SNAPSHOT_SCHEMA_VERSION=3
FM_NM_SQLITE_USER_VERSION=0
FM_NM_SNAPSHOT_TTL=${FM_NM_SNAPSHOT_TTL:-5}

_FM_NM_RUN_LIB_DIR=${BASH_SOURCE[0]%/*}
[ "$_FM_NM_RUN_LIB_DIR" != "${BASH_SOURCE[0]}" ] || _FM_NM_RUN_LIB_DIR=.
case "$_FM_NM_RUN_LIB_DIR" in
  /*) FM_NM_SNAPSHOT_PY="${_FM_NM_RUN_LIB_DIR%/}/fm-nm-snapshot.py" ;;
  *)  FM_NM_SNAPSHOT_PY="$(CDPATH='' cd -- "$_FM_NM_RUN_LIB_DIR" 2>/dev/null && pwd)/fm-nm-snapshot.py" ;;
esac
unset _FM_NM_RUN_LIB_DIR

fm_nm_status_snapshot_path() {  # [state_dir]
  if [ -n "${1:-}" ]; then
    printf '%s/.nm-status-snapshot.json\n' "$1"
  elif [ -n "${STATE:-}" ]; then
    printf '%s/.nm-status-snapshot.json\n' "$STATE"
  fi
}

fm_nm_snapshot_ttl_positive() {
  local ttl=${FM_NM_SNAPSHOT_TTL:-5}
  case "$ttl" in
    ''|-*|*[!0-9.]*|*.*.*) return 1 ;;
  esac
  case "${ttl//0/}" in
    ''|'.') return 1 ;;
  esac
  return 0
}

# Preload a batch of worktree/branch snapshots in one python3 invocation.
# Reads TSV lines `<key>\t<wt>\t<branch>\t<db_path>\t<runs_limit>` from stdin.
fm_nm_snapshot_preload_batch() {  # <timeout_secs> <state_dir> <out_dir>
  local timeout_secs=${1:-10} state_dir=$2 out_dir=$3 snap_file
  [ "${FM_CREW_STATE_NO_SNAPSHOT:-0}" != 1 ] || return 0
  fm_nm_snapshot_ttl_positive || return 0
  [ -r "$FM_NM_SNAPSHOT_PY" ] || return 0
  case "$timeout_secs" in ''|*[!0-9]*) timeout_secs=10 ;; esac
  snap_file=$(fm_nm_status_snapshot_path "$state_dir")
  fm_nm_bounded "${state_dir:-.}" "$timeout_secs" python3 "$FM_NM_SNAPSHOT_PY" batch \
    "$snap_file" "$FM_NM_SNAPSHOT_SCHEMA_VERSION" "$FM_NM_SQLITE_USER_VERSION" "$FM_NM_SNAPSHOT_TTL" \
    "$out_dir" >/dev/null 2>&1 || true
}

# Populate NM_SNAPSHOT_STATUS_OUT, NM_SNAPSHOT_OVERVIEW_OUT,
# NM_SNAPSHOT_SELECTED_ID, NM_SNAPSHOT_SELECTED_OUT, NM_SNAPSHOT_RUNS_LIST,
# and NM_SNAPSHOT_CI_LOG for worktree $1 and branch $2 from the read-only
# SQLite status snapshot. Passing runs_limit=0 skips reading NM_SNAPSHOT_RUNS_LIST.
# Returns 0 when the snapshot is valid and matched the worktree's repository,
# or 1 on any schema-guard or read failure so the caller falls back to the
# no-mistakes CLI.
# shellcheck disable=SC2034 # Out-parameters read by callers (fm-crew-state.sh, fm-heartbeat.sh).
fm_nm_snapshot_load_worktree() {  # <worktree> <branch> <timeout_secs> <runs_limit> [snapshot_file]
  local wt=$1 branch=$2 timeout_secs=${3:-10} runs_limit=${4:-50} snapshot_file=${5:-}
  local db_path out line section=""
  NM_SNAPSHOT_STATUS_OUT=""
  NM_SNAPSHOT_OVERVIEW_OUT=""
  NM_SNAPSHOT_SELECTED_ID=""
  NM_SNAPSHOT_SELECTED_OUT=""
  NM_SNAPSHOT_SELECT_OUT=""
  NM_SNAPSHOT_SELECT_BRANCH=""
  NM_SNAPSHOT_RUNS_LIST=""
  NM_SNAPSHOT_CI_LOG=""
  case "$timeout_secs" in ''|*[!0-9]*) timeout_secs=10 ;; esac
  case "$runs_limit" in ''|*[!0-9]*) runs_limit=50 ;; esac
  db_path=$(fm_nm_state_db "$wt")
  if [ "${FM_CREW_STATE_NO_SNAPSHOT:-0}" != 1 ] \
    && fm_nm_snapshot_ttl_positive \
    && [ -n "${FM_NM_PRELOADED_DIR:-}" ] && [ -n "${FM_NM_PRELOADED_KEY:-}" ] \
    && [ ! -L "$FM_NM_PRELOADED_DIR" ] && [ -d "$FM_NM_PRELOADED_DIR" ]; then
    case "$FM_NM_PRELOADED_KEY" in
      '' | *[!A-Za-z0-9_-]*) ;;
      *)
        local pre_base="$FM_NM_PRELOADED_DIR/$FM_NM_PRELOADED_KEY"
        if [ -f "$pre_base.ok" ] && [ ! -L "$pre_base.ok" ] \
          && [ -f "$pre_base.meta" ] && [ ! -L "$pre_base.meta" ] \
          && [ -f "$pre_base.status" ] && [ ! -L "$pre_base.status" ] \
          && [ -f "$pre_base.overview" ] && [ ! -L "$pre_base.overview" ] \
          && [ -f "$pre_base.selected_id" ] && [ ! -L "$pre_base.selected_id" ] \
          && [ -f "$pre_base.selected" ] && [ ! -L "$pre_base.selected" ] \
          && [ -f "$pre_base.runs_list" ] && [ ! -L "$pre_base.runs_list" ] \
          && [ -f "$pre_base.ci_log" ] && [ ! -L "$pre_base.ci_log" ]; then
          local pre_wt='' pre_branch='' pre_db='' pre_limit='' pre_at='' pre_fresh=1 pre_now pre_ttl pre_age
          IFS=$'\t' read -r pre_wt pre_branch pre_db pre_limit pre_at < "$pre_base.meta" || true
          case "$pre_limit" in ''|*[!0-9]*) pre_limit=-1 ;; esac
          case "$pre_at" in
            ''|*[!0-9]*) pre_fresh=0 ;;
            *)
              pre_now=${EPOCHSECONDS:-$(date +%s)}
              pre_ttl=${FM_NM_SNAPSHOT_TTL:-5}
              pre_ttl=${pre_ttl%%.*}
              case "$pre_ttl" in ''|*[!0-9]*) pre_ttl=0 ;; esac
              pre_age=$(( pre_now - 10#$pre_at ))
              if [ "$pre_age" -lt -60 ] || [ "$pre_age" -gt "$pre_ttl" ]; then
                pre_fresh=0
              fi
              ;;
          esac
          if [ "$pre_fresh" -eq 1 ] && [ "$pre_wt" = "$wt" ] && [ "$pre_branch" = "$branch" ] && [ "$pre_db" = "$db_path" ] \
            && { [ "$runs_limit" -eq 0 ] || [ "$pre_limit" -ge "$runs_limit" ]; }; then
            NM_SNAPSHOT_STATUS_OUT=$(< "$pre_base.status")
            NM_SNAPSHOT_OVERVIEW_OUT=$(< "$pre_base.overview")
            NM_SNAPSHOT_SELECTED_ID=$(< "$pre_base.selected_id")
            NM_SNAPSHOT_SELECTED_OUT=$(< "$pre_base.selected")
            if [ -f "$pre_base.select" ] && [ ! -L "$pre_base.select" ]; then
              NM_SNAPSHOT_SELECT_OUT=$(< "$pre_base.select")
              NM_SNAPSHOT_SELECT_BRANCH=$branch
            fi
            if [ "$runs_limit" -eq 0 ]; then
              NM_SNAPSHOT_RUNS_LIST=""
            elif [ "$pre_limit" -eq "$runs_limit" ]; then
              NM_SNAPSHOT_RUNS_LIST=$(< "$pre_base.runs_list")
            else
              NM_SNAPSHOT_RUNS_LIST=$(head -n "$runs_limit" "$pre_base.runs_list")
            fi
            NM_SNAPSHOT_CI_LOG=$(< "$pre_base.ci_log")
            return 0
          fi
        fi
        ;;
    esac
  fi
  [ -r "$FM_NM_SNAPSHOT_PY" ] || return 1
  [ -f "$db_path" ] && [ -r "$db_path" ] || return 1
  out=$(fm_nm_bounded "$wt" "$timeout_secs" python3 "$FM_NM_SNAPSHOT_PY" load \
    "$wt" "$branch" "$runs_limit" "$snapshot_file" "$db_path" \
    "$FM_NM_SNAPSHOT_SCHEMA_VERSION" "$FM_NM_SQLITE_USER_VERSION" "$FM_NM_SNAPSHOT_TTL" </dev/null 2>/dev/null) || return 1

  while IFS= read -r line; do
    case "$line" in
      __FM_NM_SECTION_STATUS__) section=status; continue ;;
      __FM_NM_SECTION_OVERVIEW__) section=overview; continue ;;
      __FM_NM_SECTION_SELECTED_ID__) section=selected_id; continue ;;
      __FM_NM_SECTION_SELECTED__) section=selected; continue ;;
      __FM_NM_SECTION_RUNS_LIST__) section=runs_list; continue ;;
      __FM_NM_SECTION_CI_LOG__) section=ci_log; continue ;;
      __FM_NM_SECTION_END__) section=end; break ;;
    esac
    case "$section" in
      status) NM_SNAPSHOT_STATUS_OUT="${NM_SNAPSHOT_STATUS_OUT:+$NM_SNAPSHOT_STATUS_OUT$'\n'}$line" ;;
      overview) NM_SNAPSHOT_OVERVIEW_OUT="${NM_SNAPSHOT_OVERVIEW_OUT:+$NM_SNAPSHOT_OVERVIEW_OUT$'\n'}$line" ;;
      selected_id) NM_SNAPSHOT_SELECTED_ID="$line" ;;
      selected) NM_SNAPSHOT_SELECTED_OUT="${NM_SNAPSHOT_SELECTED_OUT:+$NM_SNAPSHOT_SELECTED_OUT$'\n'}$line" ;;
      runs_list) NM_SNAPSHOT_RUNS_LIST="${NM_SNAPSHOT_RUNS_LIST:+$NM_SNAPSHOT_RUNS_LIST$'\n'}$line" ;;
      ci_log) NM_SNAPSHOT_CI_LOG="${NM_SNAPSHOT_CI_LOG:+$NM_SNAPSHOT_CI_LOG$'\n'}$line" ;;
    esac
  done <<< "$out"
  [ "$section" = end ] || return 1
  return 0
}

# Opt-in pass-scoped read-only fast path for fm_nm_run_checked when a heartbeat
# pass exports FM_NM_PASS_SNAPSHOT_FILE (for fm-ready-pr-discovery.sh). Serves
# read-only `axi`, `axi status --run <id>`, and
# `axi logs --step ci --run <id> [--full]` from the validated SQLite status
# snapshot without modifying NM_SNAPSHOT_* globals; returns 1 on any miss or
# ambiguity so fm_nm_run_checked falls back seamlessly to the no-mistakes CLI.
fm_nm_pass_snapshot_serve() {  # <dir> <timeout_secs> <snapshot_file> <nm-args...>
  local wt=$1 timeout_secs=$2 snap_file=$3
  shift 3
  local sub="${1:-}" arg2="${2:-}" arg3="${3:-}" arg4="${4:-}" arg5="${5:-}" arg6="${6:-}"
  local db_path run_id="" mode=""
  [ "$sub" = axi ] || return 1
  if [ "$#" -eq 1 ]; then
    mode="overview"
  elif [ "$#" -eq 4 ] && [ "$arg2" = status ] && [ "$arg3" = --run ] && [ -n "$arg4" ]; then
    mode="status-run"
    run_id=$arg4
  elif [ "$#" -eq 6 ] && [ "$arg2" = logs ] && [ "$arg3" = --step ] && [ "$arg4" = ci ] \
    && [ "$arg5" = --run ] && [ -n "$arg6" ]; then
    mode="ci-log"
    run_id=$arg6
  elif [ "$#" -eq 7 ] && [ "$arg2" = logs ] && [ "$arg3" = --step ] && [ "$arg4" = ci ] \
    && [ "$arg5" = --run ] && [ -n "$arg6" ] && [ "${7:-}" = --full ]; then
    mode="ci-log"
    run_id=$arg6
  else
    return 1
  fi
  [ -r "$FM_NM_SNAPSHOT_PY" ] || return 1
  case "$timeout_secs" in ''|*[!0-9]*) timeout_secs=10 ;; esac
  db_path=$(fm_nm_state_db "$wt")
  [ -f "$db_path" ] && [ -r "$db_path" ] || return 1
  if [ "$mode" = overview ]; then
    fm_nm_bounded "$wt" "$timeout_secs" python3 "$FM_NM_SNAPSHOT_PY" overview \
      "$wt" "$snap_file" "$db_path" \
      "$FM_NM_SNAPSHOT_SCHEMA_VERSION" "$FM_NM_SQLITE_USER_VERSION" "$FM_NM_SNAPSHOT_TTL" </dev/null 2>/dev/null
    return $?
  fi
  fm_nm_bounded "$wt" "$timeout_secs" python3 "$FM_NM_SNAPSHOT_PY" "$mode" \
    "$run_id" "$wt" "$snap_file" "$db_path" \
    "$FM_NM_SNAPSHOT_SCHEMA_VERSION" "$FM_NM_SQLITE_USER_VERSION" "$FM_NM_SNAPSHOT_TTL" </dev/null 2>/dev/null
}
