#!/usr/bin/env bash
# Shared durable wake queue and portable lock helpers.
# docs/watcher-continuity.md owns the recovery-episode state contract.

FM_WAKE_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "${d:-/}" && pwd)"
# shellcheck source=bin/fm-bash-compat-lib.sh
. "$FM_WAKE_LIB_DIR/fm-bash-compat-lib.sh"
FM_WAKE_DEFAULT_ROOT="$(cd "$FM_WAKE_LIB_DIR/.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_WAKE_DEFAULT_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-${STATE:-$FM_HOME/state}}"
FM_WAKE_QUEUE="${FM_WAKE_QUEUE:-$STATE/.wake-queue}"
FM_WAKE_QUEUE_LOCK="${FM_WAKE_QUEUE_LOCK:-$STATE/.wake-queue.lock}"
FM_LOCK_STALE_AFTER="${FM_LOCK_STALE_AFTER:-2}"
# shellcheck source=bin/fm-path-lib.sh
. "$FM_WAKE_LIB_DIR/fm-path-lib.sh"
# Resolved once at source time: fm_pid_identity and fm_path_mtime run inside 0.2s
# confirm and 0.5s attach polls, and forking uname per call is a measurable cost on
# the platform (Git Bash/MSYS) that already pays the highest fork price.
_FM_UNAME=$(uname 2>/dev/null || echo unknown)

# Ensure the state directory exists when a caller writes state.
_fm_wake_ensure_state_dir() {
  local dir=${1:-$STATE}
  [ -n "$dir" ] || return 1
  [ -d "$dir" ] || mkdir -p "$dir"
}

# Legacy compatibility: existing CLI callers (such as bin/fm-watch-arm.sh,
# bin/fm-wake-drain.sh, bin/fm-wake-grant.sh, bin/fm-heartbeat.sh, and
# bin/fm-guard.sh) rely on sourcing this library to initialize $STATE.
# Read-only callers may set FM_WAKE_LIB_LAZY_STATE=1 to keep sourcing
# side-effect-free; write helpers below still ensure $STATE lazily.
if [ "${FM_WAKE_LIB_LAZY_STATE:-0}" != 1 ]; then
  mkdir -p "$STATE"
fi

# Most wake-library consumers need only queue and lock primitives, including
# deliberately minimal recovery fixtures and remote installations.
# Load the classifier only when a status presentation helper is actually used.
_fm_wake_require_classify() {
  declare -F status_observed_signature >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-classify-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-classify-lib.sh"
}

# Load the bounded-execution owner only for callers that use the presentation
# lock deadline. Most wake-library consumers need no timeout machinery.
_fm_wake_require_timeout() {
  declare -F fm_run_timed >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-timeout-lib.sh"
}

# Load the session-lock identity owner only for the auto-arm claim helpers,
# which read the trusted session id beside state/.lock. Sourcing it eagerly
# would pull harness identity machinery into every wake-library consumer.
_fm_wake_require_session_lock() {
  declare -F fm_session_lock_recorded_session_id >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-session-lock-lib.sh"
}

# Pass a variable name to capture this frame's pid without forking it in $().
# On Bash 3.2, exec a child shell so its PPID identifies this frame, unlike $$.
fm_current_pid() {  # [output-variable]
  local fm_pid
  fm_pid=${BASHPID:-$(exec sh -c 'printf "%s\n" "$PPID"')} || return 1
  case "$fm_pid" in ''|*[!0-9]*|0) return 1 ;; esac
  if [ "$#" -gt 0 ]; then
    printf -v "$1" '%s' "$fm_pid"
  else
    printf '%s\n' "$fm_pid"
  fi
}

# Fork-free stand-in for `$(date +%s)` on the watcher, drain, and lock paths
# that read the clock every cycle.
# printf's %(...)T is a bash 4.2 builtin; stock macOS Bash 3.2 still forks date.
if [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
  fm_epoch_seconds_to() { printf -v "$1" '%(%s)T' -1; }
else
  fm_epoch_seconds_to() { printf -v "$1" '%s' "$(date +%s)"; }
fi

fm_pid_alive() {
  local pid=$1
  case "$pid" in
    ''|0*|*[!0-9]*) return 1 ;;
  esac
  kill -0 "$pid" 2>/dev/null
}

# Store field 22 of a Linux-compatible /proc stat file (the process start in
# clock ticks since boot) in the named variable.
# Locals carry a private prefix so printf -v reaches the caller's variable.
_fm_proc_starttime_to() {  # <output-variable> <proc-root> <pid>
  local _fm_pst_line _fm_pst_value
  local -a _fm_pst_fields
  IFS= read -r _fm_pst_line < "$2/$3/stat" 2>/dev/null || return 1
  # After the final comm delimiter, array index 19 is proc stat field 22.
  read -r -a _fm_pst_fields <<< "${_fm_pst_line##*)}"
  [ "${#_fm_pst_fields[@]}" -ge 20 ] || return 1
  _fm_pst_value=${_fm_pst_fields[19]}
  case "$_fm_pst_value" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf -v "$1" '%s' "$_fm_pst_value"
}

fm_pid_identity() {
  local pid=$1 out proc_root starttime cmdline_hex identity_key
  case "$pid" in
    ''|0*|*[!0-9]*) return 1 ;;
  esac
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  # Prefer a Linux-compatible /proc when present: stat field 22 (starttime, clock ticks since boot) is
  # immune to the wall-clock steps that re-render the ps lstart fallback's date
  # (observed as WSL2 btime drift) and would evict a live watcher; combining the
  # full NUL-separated cmdline keeps PID reuse a mismatch even on a tick collision.
  # Git Bash/MSYS exposes these compatible files but its Cygwin ps rejects the
  # portable fallback's -o fields, so capability detection must not key on uname.
  if [ -r "$proc_root/$pid/stat" ] && [ -r "$proc_root/$pid/cmdline" ]; then
    _fm_proc_starttime_to starttime "$proc_root" "$pid" || return 1
    cmdline_hex=$(od -An -v -tx1 "$proc_root/$pid/cmdline" 2>/dev/null | tr -d '[:space:]') || return 1
    [ -n "$cmdline_hex" ] || return 1
    identity_key=proc-starttime
    [ "$_FM_UNAME" != Linux ] || identity_key=linux-starttime
    printf '%s=%s cmdline-hex=%s\n' "$identity_key" "$starttime" "$cmdline_hex"
    return 0
  fi
  # Pin LC_ALL=C so lstart's date format is locale-invariant: the identity is
  # written under one locale but re-read under the machine's ambient locale, which
  # would otherwise mismatch on a non-C locale (e.g. ko_KR) and reject a live watcher.
  # Pin COLUMNS wide so the command column is never cut to the ambient terminal
  # width: the identity is written from a wide shell but re-read inside a
  # narrow-COLUMNS hook, where a truncated command would likewise reject a live
  # watcher (issue #799). This mirrors fm_pending_reply_pid_identity, which pins the
  # same width for the same reason.
  # Pin TZ=UTC0 because lstart renders in local time: a supervision engine whose
  # launcher exports another TZ than the host's hooks would otherwise read the
  # host's grant owner as dead, discard the grant, and refuse its drain.
  # bin/fm-extension.mjs's pidIdentity pins the same zone. On a /proc-less host
  # outside UTC, an identity recorded before this pin may read as reused for one
  # upgrade window; this is an accepted bounded upgrade-window residual. The
  # watch lock's next claim clears it, because fm_lock_holder_alive reads that
  # watcher as dead and the replaced watcher stands down at its next poll. The
  # autoarm abandonment proof already reclaims a mismatched claim, at the cost of
  # the one-extra-continuation residual docs/turnend-guard.md describes. Only the
  # supervise-daemon lock (fm_afk_daemon_owns_supervision, daemon_pid_matches)
  # keeps the residual by design.
  out=$(COLUMNS=10000 LC_ALL=C TZ=UTC0 ps -p "$pid" -o lstart= -o command= 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | sed 's/^[[:space:]]*//'
}

# fm_pid_start_time <pid>
# Only the start-time half of fm_pid_identity, from the same sources and pins.
# exec keeps a process's pid and start time but replaces its command, so a
# record that must keep naming its holder across an exec compares this instead.
fm_pid_start_time() {
  local pid=$1 proc_root starttime out
  case "$pid" in
    ''|0*|*[!0-9]*) return 1 ;;
  esac
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ] && [ -r "$proc_root/$pid/cmdline" ]; then
    _fm_proc_starttime_to starttime "$proc_root" "$pid" || return 1
    printf 'proc-starttime=%s\n' "$starttime"
    return 0
  fi
  out=$(LC_ALL=C TZ=UTC0 ps -p "$pid" -o lstart= 2>/dev/null) || return 1
  out=${out#"${out%%[![:space:]]*}"}
  out=${out%"${out##*[![:space:]]}"}
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

fm_path_mtime() {
  if [ "$_FM_UNAME" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

fm_path_age() {
  local path=$1 m now
  m=$(fm_path_mtime "$path") || { echo 999999; return; }
  fm_epoch_seconds_to now
  echo $(( now - m ))
}

# fm_poll_derived_grace [poll-seconds]
# Default guard-grace derivation: max(300, poll + 60). The watcher's terminal
# wait can leave the beacon untouched for the poll interval, so a fixed 300s
# grace stops correctly bounding staleness once the poll cadence reaches or
# exceeds it; growing the default with the cadence while keeping the historical
# 300s floor for the
# common short-poll case fixes that without a caller-specific constant.
# Defaults to $FM_POLL (fm-watch.sh's own poll env var) when no argument is
# given, so a caller with no independent notion of the poll cadence still
# derives the same default fm-watch.sh itself would use.
# docs/turnend-guard.md "Guard grace and the poll cadence" is the single owner
# of the rationale; every FM_GUARD_GRACE default should derive from this.
fm_poll_derived_grace() {
  local poll=${1:-${FM_POLL:-15}} margin=60 derived
  case "$poll" in ''|*[!0-9]*) poll=15 ;; esac
  derived=$((poll + margin))
  [ "$derived" -ge 300 ] || derived=300
  printf '%s\n' "$derived"
}

# fm_failover_watch_bounds <stale-grace> [timeout] [relaunch-timeout]
# Prints `<timeout> <relaunch-timeout> <deadline-margin>` for bin/fm-watch.sh's
# provider failover call, which blocks one watcher iteration, so its timeout
# stays strictly inside the watcher stale grace: grace - 60, or half the grace
# when that is larger, which also caps an explicit timeout. bin/fm-failover.sh
# gets a deadline deadline-margin (15s, at most a quarter of the timeout)
# before the kill, and each relaunch fits inside that deadline.
fm_failover_watch_bounds() {
  local grace=${1:-} t=${2:-} r=${3:-} cap m
  case "$grace" in ''|*[!0-9]*) grace=300 ;; esac
  [ "$grace" -ge 2 ] || grace=2
  cap=$((grace - 60))
  [ "$cap" -ge $((grace / 2)) ] || cap=$((grace / 2))
  case "$t" in ''|*[!0-9]*|0) t=$cap ;; esac
  [ "$t" -le "$cap" ] || t=$cap
  m=15
  [ "$m" -le $((t / 4)) ] || m=$((t / 4))
  case "$r" in ''|*[!0-9]*|0) r=$((t - m - 5)) ;; esac
  [ "$r" -le $((t - m)) ] || r=$((t - m))
  [ "$r" -ge 1 ] || r=1
  printf '%s %s %s\n' "$t" "$r" "$m"
}

# fm_watcher_stall_bound [poll-seconds]
# Hard bound on a live watcher holder's beacon age: FM_WATCHER_STALL_BOUND,
# defaulting to 3x the watcher's stale grace (FM_WATCHER_STALE_GRACE, else
# FM_GUARD_GRACE, else fm_poll_derived_grace). Under it a live holder with a
# stale beacon is a slow cycle; at or past it bin/fm-watch.sh evicts that holder
# and bin/fm-watch-arm.sh stops following it, so both read this one definition.
fm_watcher_stall_bound() {
  local poll=${1:-${FM_POLL:-15}} grace
  grace=${FM_WATCHER_STALE_GRACE:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace "$poll")}}
  printf '%s\n' "${FM_WATCHER_STALL_BOUND:-$((grace * 3))}"
}

# fm_watcher_lock_unheld <state>
# True when the watcher lock or its symlinked owner directory is absent, or when
# the existing lock records no pid at all. Any non-empty pid remains held here;
# its syntax, liveness, ownership metadata, and identity are health concerns.
fm_watcher_lock_unheld() {
  local state=$1 lockdir pid
  lockdir="$state/.watch.lock"
  [ ! -e "$lockdir" ] && return 0
  [ ! -e "$lockdir/pid" ] && return 0
  pid=$(cat "$lockdir/pid" 2>/dev/null) || return 1
  [ -z "$pid" ]
}

FM_WATCHER_MATCHED_IDENTITY=
fm_grok_holding_watcher() {  # <pid>
  local pid=$1 proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc} args
  if [ -r "$proc_root/$pid/cmdline" ]; then
    [ "$(tr '\000' '\n' < "$proc_root/$pid/cmdline" | tail -n 1)" = --grok-hold ]
  else
    args=$(ps -ww -o args= -p "$pid" 2>/dev/null) || return 1
    case "$args" in *' --grok-hold') return 0 ;; esac
    return 1
  fi
}

# True when <pid> is the watchdog's managed-hold watcher (bin/fm-monitor-watchdog.sh
# runs `fm-watch.sh --managed-hold` as its arm's child). That watcher survives
# every wake, so an arm attached to it never sees its cycle end.
fm_managed_holding_watcher() {  # <pid>
  local pid=$1 proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc} args
  if [ -r "$proc_root/$pid/cmdline" ]; then
    [ "$(tr '\000' '\n' < "$proc_root/$pid/cmdline" | tail -n 1)" = --managed-hold ]
  else
    args=$(ps -ww -o args= -p "$pid" 2>/dev/null) || return 1
    case "$args" in *' --managed-hold') return 0 ;; esac
    return 1
  fi
}

# Highest queue sequence among the rows main would drain, or 0. Read without
# the queue lock, like fm_wake_actor_pending_count, whose ownership split this
# mirrors: a row a live branch grant reserves is not main's.
fm_wake_main_max_seq() {  # [<rows-file> <owner-file>]
  local rows=${1:-$STATE/.branch-eligible-rows} owner=${2:-$STATE/.branch-eligible-owner} grant='' max
  [ -f "$FM_WAKE_QUEUE" ] || { printf '0\n'; return 0; }
  if fm_wake_branch_grant_live "$rows" "$owner"; then
    grant=$rows
  fi
  max=$(awk -F '\t' -v seqs="$grant" '
    BEGIN { if (seqs != "") while ((getline line < seqs) > 0) reserved[line] = 1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && !($2 in reserved) && $2 + 0 > m { m = $2 + 0 }
    END { print m + 0 }
  ' "$FM_WAKE_QUEUE" 2>/dev/null) || max=0
  case "$max" in ''|*[!0-9]*) max=0 ;; esac
  printf '%s\n' "$max"
}

fm_watcher_lock_matches_pid() {
  local state=$1 watch_path=$2 pid=$3 home=${4:-$FM_HOME} lockdir lock_home lock_path lock_identity current_identity
  FM_WATCHER_MATCHED_IDENTITY=
  lockdir="$state/.watch.lock"
  lock_home=$(cat "$lockdir/fm-home" 2>/dev/null || true)
  lock_path=$(cat "$lockdir/watcher-path" 2>/dev/null || true)
  lock_identity=$(cat "$lockdir/pid-identity" 2>/dev/null || true)
  [ "$lock_home" = "$home" ] || return 1
  [ "$lock_path" = "$watch_path" ] || return 1
  [ -n "$lock_identity" ] || return 1
  current_identity=$(fm_pid_identity "$pid") || return 1
  [ "$current_identity" = "$lock_identity" ] || return 1
  FM_WATCHER_MATCHED_IDENTITY=$lock_identity
}

FM_WATCHER_HEALTHY_PID=
FM_WATCHER_HEALTHY_IDENTITY=
fm_watcher_healthy() {
  local state=$1 watch_path=$2 grace=${3:-${FM_GUARD_GRACE:-300}} home=${4:-$FM_HOME} lockdir beat pid identity age
  FM_WATCHER_HEALTHY_PID=
  FM_WATCHER_HEALTHY_IDENTITY=
  lockdir="$state/.watch.lock"
  beat="$state/.last-watcher-beat"
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 1
  fm_watcher_lock_matches_pid "$state" "$watch_path" "$pid" "$home" || return 1
  identity=$FM_WATCHER_MATCHED_IDENTITY
  age=$(fm_path_age "$beat")
  [ "$age" -lt "$grace" ] || return 1
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_PID=$pid
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_IDENTITY=$identity
  return 0
}

# fm_watcher_healthy above is the PID-STRICT primitive: true only when a live,
# identity-matched watcher PROCESS holds this home's lock with a fresh beacon. The
# arm layer (bin/fm-watch-arm.sh, bin/fm-claude-stop-autoarm.sh) needs exactly
# that - it decides whether to start, attach to, or replace a real watcher
# process, so a leftover beacon must never satisfy it. bin/fm-turnend-guard.sh
# also keeps this strict check because it fires at the turn boundary where the
# auto-arm brings a fresh watcher up. The pull warning (bin/fm-guard.sh) fires
# mid-turn, where the auto-arm model runs no watcher at all, so it wants a
# different, model-aware question:

# fm_supervision_model
# Print the supervision model of this home's PRIMARY harness:
#   autoarm     Claude, Cursor, and opted-in native Codex Stop-hook parks: the
#               watcher is armed at each turn end and exits on its wake, so it
#               runs only BETWEEN turns. Mid-turn a fresh beacon with no live
#               watcher process is healthy, and a stale beacon is still healthy
#               while a Claude auto-arm generation explains the gap
#               (fm_autoarm_midturn_healthy).
#   extension   Pi (and pi-signed): .pi/extensions/fm-primary-pi-watch.ts owns
#               continuity. It tears the watcher down on every actionable wake and
#               spawns the replacement itself, so a genuinely unheld singleton lock
#               is healthy during that hand-off only with extension ownership and a
#               fresh beacon. Any held but unhealthy lock remains down.
#   persistent  every other harness (codex foreground checkpoint, opencode/grok
#               background arm, tmux, unknown): the watcher runs as a tracked live
#               process, so a live identity-matched pid is the real liveness signal.
# FM_SUPERVISION_MODEL overrides detection (tests, and callers that already know
# the harness). Otherwise bin/fm-harness.sh is the single detection owner, so this
# stays consistent with the harness-specific repair line the guards already emit.
fm_supervision_model() {
  local harness
  case "${FM_SUPERVISION_MODEL:-}" in
    autoarm|extension|persistent) printf '%s\n' "$FM_SUPERVISION_MODEL"; return 0 ;;
  esac
  harness=$("$FM_WAKE_LIB_DIR/fm-harness.sh" 2>/dev/null || printf unknown)
  case "$harness" in
    claude|cursor|agy) printf 'autoarm\n' ;;
    pi|pi-signed|omp) printf 'extension\n' ;;
    *) printf 'persistent\n' ;;
  esac
}

# Pi primary supervision evidence. The Pi extensions record, in their state
# markers, the exact build they loaded and the session process that loaded it, so
# "a live Pi session owns supervision" is provable from durable state without a
# watcher process and without reading any vendor-rendered surface.
#
# fm_pi_extension_version <file>
# Print the marker version string the Pi extensions record for <file>. Must stay
# byte-identical to the "sha256:<hex>" digest .pi/extensions/fm-primary-pi-watch.ts
# and .pi/extensions/fm-primary-turnend-guard.ts compute for themselves; a host
# with no SHA-256 tool falls back to a form no marker can match, which keeps every
# consumer loud rather than silently satisfied.
fm_pi_extension_version() {
  local file=$1
  [ -f "$file" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print "sha256:" $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print "sha256:" $1}'
  else
    cksum "$file" | awk '{print "cksum:" $1 ":" $2}'
  fi
}

# fm_pi_extension_loaded <marker> <expected-version> <session-lock> [active]
# True when <marker> records <expected-version> and names the session process in
# <session-lock>, i.e. the session holding this home loaded exactly this build.
# The Pi watcher marker additionally carries its generation phase. Requiring
# `active` rejects the handoff marker a retiring generation leaves behind, so a
# running Pi process whose replacement did not load the watcher extension can
# never vouch for an unheld watcher lock with stale load evidence.
fm_pi_extension_loaded() {
  local marker=$1 expected_version=$2 lock=$3 required_phase=${4:-} marker_version marker_pid lock_pid owner
  [ -f "$marker" ] && [ -f "$lock" ] && [ -n "$expected_version" ] || return 1
  marker_version=$(sed -n '1p' "$marker")
  marker_pid=$(sed -n '2p' "$marker")
  lock_pid=$(sed -n '1p' "$lock")
  [ -n "$marker_pid" ] || return 1
  [ "$marker_version" = "$expected_version" ] && [ "$marker_pid" = "$lock_pid" ] || return 1
  [ -z "$required_phase" ] && return 0
  owner=$(sed -n '3p' "$marker")
  case "$owner" in
    generation=*\ phase="$required_phase")
      owner=${owner#generation=}
      owner=${owner%% *}
      case "$owner" in ''|0|*[!0-9]*) return 1 ;; esac
      return 0
      ;;
    *) return 1 ;;
  esac
}

# fm_pi_extension_owns_supervision <state> <root>
# True when a LIVE Pi session owns supervision continuity for this home: both
# primary extensions are loaded at their current on-disk builds by the process
# recorded in this home's session lock, and that process is still alive.
# Requiring the turn-end guard extension too is deliberate - it is the structural
# backstop that catches a cycle the watch extension failed to restore, so a home
# missing it has no benign hand-off to tolerate.
fm_pi_extension_owns_supervision() {
  fm_extension_pair_owns_supervision "$1" "$2/.pi/extensions" \
    "fm-primary-pi-watch.ts:.pi-watch-extension-loaded:active" \
    "fm-primary-turnend-guard.ts:.pi-turnend-extension-loaded"
}

# fm_omp_extension_owns_supervision <state> <root>
# The omp (Oh My Pi) primary's proof, keyed on its own two tracked extensions
# under .omp/extensions/ and their own state markers. It is a separate proof on
# purpose: omp must never inherit the Pi tolerance by accident, and a Pi home
# never satisfies the omp markers. Both proofs bind to the pid in state/.lock,
# so a session on one harness cannot vouch for a home held by the other.
fm_omp_extension_owns_supervision() {
  fm_extension_pair_owns_supervision "$1" "$2/.omp/extensions" \
    "fm-primary-omp-watch.ts:.omp-watch-extension-loaded" \
    "fm-primary-turnend-guard.ts:.omp-turnend-extension-loaded"
}

# fm_extension_owns_supervision <state> <root>
# The extension-model proof the verdict below consults: whichever extension
# family's markers the lock-owning session recorded. Exactly one family can
# match because both bind to the same lock pid.
fm_extension_owns_supervision() {
  fm_pi_extension_owns_supervision "$1" "$2" || fm_omp_extension_owns_supervision "$1" "$2"
}

fm_extension_pair_owns_supervision() {  # <state> <extension-dir> <source:marker[:phase]>...
  local state=$1 dir=$2 lock session_pid pair source rest marker phase version
  shift 2
  lock="$state/.lock"
  for pair in "$@"; do
    source=${pair%%:*}
    rest=${pair#*:}
    marker=${rest%%:*}
    phase=
    [ "$marker" = "$rest" ] || phase=${rest#*:}
    version=$(fm_pi_extension_version "$dir/$source") || return 1
    fm_pi_extension_loaded "$state/$marker" "$version" "$lock" "$phase" || return 1
  done
  session_pid=$(sed -n '1p' "$lock" 2>/dev/null)
  # A Windows-tagged holder is outside this process table, so kill -0 cannot
  # see it. Only a win:-shaped value loads the session-lock library, so a POSIX
  # home's verdict stays exactly the local liveness test below.
  case "$session_pid" in
    win:*)
      if ! declare -F fm_harness_pid_alive >/dev/null 2>&1; then
        # An analysis boundary, as in fm-lease-lib.sh: the session-lock library
        # is linted in its own right, and following it here would re-analyze it
        # for every consumer of this widely sourced library.
        # shellcheck source=/dev/null
        . "$FM_WAKE_LIB_DIR/fm-session-lock-lib.sh"
      fi
      fm_session_pid_valid "$session_pid" || return 1
      fm_harness_pid_alive "$session_pid"
      return
      ;;
  esac
  fm_pid_alive "$session_pid"
}

# Away-mode supervision evidence. While state/.afk exists the away-mode daemon
# (bin/fm-supervise-daemon.sh) owns supervision: it runs bin/fm-watch.sh
# one-shot, so the watcher exits on EVERY wake and the daemon starts its
# replacement. Between those cycles no watcher process holds the watch lock,
# with nothing at all wrong - the supervisor is the daemon, and the watcher is
# its restarting child.
#
# fm_afk_daemon_owns_supervision <state>
# True when away mode is active AND a live, identity-matched daemon holds this
# home's singleton daemon lock. The identity match is the same discipline the
# watcher lock uses (fm_watcher_lock_matches_pid): a recycled pid, a lock left
# by a killed daemon, or a daemon that never recorded its identity all fail it,
# so only a daemon process that is genuinely still running counts as ownership.
# This proves an OWNER, never freshness: callers keep their own beacon test, so
# a daemon that stops restarting its watcher still fails supervision once the
# beacon passes grace.
fm_afk_daemon_owns_supervision() {
  local state=$1 lockdir pid recorded current
  [ -e "$state/.afk" ] || return 1
  lockdir="$state/.supervise-daemon.lock"
  pid=$(cat "$lockdir/pid" 2>/dev/null) || return 1
  fm_pid_alive "$pid" || return 1
  recorded=$(cat "$lockdir/pid-identity" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  [ "$current" = "$recorded" ]
}

# fm_afk_mode <state>
# The single owner of reading state/.afk's declared mode. Always prints
# exactly one of "away" or "quiet" and always succeeds - every caller gets a
# definitive answer, never an error to handle. Presence/liveness stays owned
# by fm_afk_daemon_owns_supervision and the raw `-e "$state/.afk"` checks
# throughout the tree; this is the mode of an ALREADY-present flag.
# "away" (today's return-on-any-unmarked-message behavior) is the safe
# default: missing, empty, unreadable, or unrecognized content, and the
# legacy bare-epoch-timestamp content written before mode existed, all read
# as "away". Only an exact first-line "quiet" ever reads as "quiet" -
# kunchenguid/firstmate#2356's standing captain-present quiet mode, entered
# only through /quiet and exited only through an explicit /quiet off
# (AGENTS.md section 8's away-mode stub).
fm_afk_mode() {
  local state=$1 mode
  mode=$(head -n 1 "$state/.afk" 2>/dev/null) || { printf '%s\n' away; return 0; }
  case "$mode" in
    quiet) printf '%s\n' quiet ;;
    *) printf '%s\n' away ;;
  esac
}

# fm_watcher_supervision_verdict <state> <watch-path> [grace] [home] [root]
# Model-aware "is supervision healthy right now" verdict for the pull warning
# guard (bin/fm-guard.sh), NOT the arm layer or the turn-end guard. Sets:
#   FM_WATCHER_VERDICT_OK      true when supervision is healthy for this model
#   FM_WATCHER_VERDICT_REASON  when not ok, the true failing condition:
#                              no-watcher   - a live watcher process is the real
#                                             signal for this model but none holds
#                                             the lock (the beacon is still fresh)
#                              stale-beacon - the beacon is stale beyond grace or
#                                             absent (a genuine supervision lapse)
# autoarm: a fresh beacon within grace is healthy even with no live watcher,
# because the watcher only runs between turns. A stale beacon is still healthy
# while fm_autoarm_midturn_healthy proves a Claude auto-arm generation
# explains the gap (a rewake bound to the current recovery generation and
# live session lock), because turn-end re-arms.
# Without that proof a stale or absent beacon is a genuine lapse.
# extension: a live identity-matched watcher is the ordinary healthy state, but a
# genuinely unheld lock is also healthy while the beacon is fresh AND a live Pi
# session provably owns continuity (fm_extension_owns_supervision: the Pi or the
# omp extension pair, whichever the lock-owning session recorded) - that is the
# extension's own tear-down-and-respawn hand-off, which it retries and escalates
# itself. A lock with any recorded pid remains down if the strict health check fails.
# Without ownership proof an unheld lock is down exactly as before, so an unloaded,
# version-drifted, or exited Pi session still alarms immediately, and a cycle the
# extension never restores still alarms once the beacon passes grace.
# persistent: require a live identity-matched watcher with a fresh beacon
# (fm_watcher_healthy); a fresh leftover beacon with no live watcher is still down.
# shellcheck disable=SC2034 # Read by callers after the function returns.
FM_WATCHER_VERDICT_OK=false
# shellcheck disable=SC2034 # Read by callers after the function returns.
FM_WATCHER_VERDICT_REASON=stale-beacon
fm_watcher_supervision_verdict() {
  local state=$1 watch=$2 grace=${3:-${FM_GUARD_GRACE:-300}} home=${4:-$FM_HOME}
  local root=${5:-$FM_ROOT}
  local beat age fresh=false model
  FM_WATCHER_VERDICT_OK=false
  FM_WATCHER_VERDICT_REASON=stale-beacon
  beat="$state/.last-watcher-beat"
  age=$(fm_path_age "$beat")
  case "$age" in
    ''|*[!0-9]*) ;;
    *) [ "$age" -lt "$grace" ] && fresh=true ;;
  esac
  model=$(fm_supervision_model)
  if [ "$model" = autoarm ]; then
    if [ "$fresh" = true ] || fm_autoarm_midturn_healthy "$state" "$grace"; then
      FM_WATCHER_VERDICT_OK=true
    fi
    return 0
  fi
  if fm_watcher_healthy "$state" "$watch" "$grace" "$home"; then
    # shellcheck disable=SC2034 # Read by callers after the function returns.
    FM_WATCHER_VERDICT_OK=true
  elif [ "$fresh" = true ]; then
    if [ "$model" = extension ] && fm_watcher_lock_unheld "$state" \
      && fm_extension_owns_supervision "$state" "$root"; then
      # shellcheck disable=SC2034 # Read by callers after the function returns.
      FM_WATCHER_VERDICT_OK=true
    else
      # shellcheck disable=SC2034 # Read by callers after the function returns.
      FM_WATCHER_VERDICT_REASON=no-watcher
    fi
  fi
  return 0
}

fm_lock_clean_known_files() {
  local lockdir=$1
  case "$lockdir" in ''|*/) return 0 ;; esac
  [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 0
  rm -f -- \
    "$lockdir/pid" \
    "$lockdir/pid".tmp.* \
    "$lockdir/fm-home" \
    "$lockdir/pid-identity" \
    "$lockdir/pid-start" \
    "$lockdir/role" \
    "$lockdir/watcher-path" \
    2>/dev/null || true
}

fm_lock_set_role() {
  local lockdir=$1 role=$2 current pid back
  case "$role" in
    autoarm|terminal-check|task-spawn|forced-teardown) : ;;
    *) return 1 ;;
  esac
  fm_current_pid current || return 1
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$pid" = "$current" ] || return 1
  printf '%s\n' "$role" > "$lockdir/role" 2>/dev/null || return 1
  back=$(cat "$lockdir/role" 2>/dev/null || true)
  [ "$back" = "$role" ]
}

fm_lock_role() {
  cat "$1/role" 2>/dev/null
}

fm_lock_abs_path() {
  local abs
  fm_lock_abs_path_into abs "$1" || return 1
  printf '%s\n' "$abs"
}

# The last directory fm_lock_abs_path_into resolved, as given and resolved.
_FM_LOCK_ABS_DIR_GIVEN=
_FM_LOCK_ABS_DIR_REAL=

# fm_lock_abs_path_into <out-var> <path>: <path> with its directory resolved
# to a physical absolute path, as fm_lock_abs_path prints it. A lock user takes
# its locks in one state directory, so the resolution is kept and reused while
# the given directory still names the same directory as the kept physical path.
fm_lock_abs_path_into() {
  local __flap_dir __flap_base
  fm_dirname_to __flap_dir "$2"
  fm_basename_to __flap_base "$2"
  if [ "$__flap_dir" != "$_FM_LOCK_ABS_DIR_GIVEN" ] || [ -z "$_FM_LOCK_ABS_DIR_REAL" ] \
    || [ ! -d "$__flap_dir" ] || [ ! "$__flap_dir" -ef "$_FM_LOCK_ABS_DIR_REAL" ]; then
    _FM_LOCK_ABS_DIR_GIVEN=
    _FM_LOCK_ABS_DIR_REAL=$(cd "$__flap_dir" 2>/dev/null && pwd -P) || {
      _FM_LOCK_ABS_DIR_REAL=
      return 1
    }
    _FM_LOCK_ABS_DIR_GIVEN=$__flap_dir
  fi
  printf -v "$1" '%s/%s' "$_FM_LOCK_ABS_DIR_REAL" "$__flap_base"
}

# fm_lock_owner_template_into <out-var> <lockdir>: the mktemp template of a
# staging owner directory for <lockdir>.
fm_lock_owner_template_into() {
  local __flot_abs
  fm_lock_abs_path_into __flot_abs "$2" || return 1
  printf -v "$1" '%s' "${__flot_abs}.owner.${FM_LOCK_OWNER_SCOPE:+$FM_LOCK_OWNER_SCOPE.}XXXXXX"
}

fm_lock_owner_dir() {
  local template
  fm_lock_owner_template_into template "$1" || return 1
  # An opted-in caller can recover its own staging directories even when a
  # signal interrupts this command substitution before it returns the path.
  mktemp -d "$template" 2>/dev/null
}

# The acquiring process's own fm_pid_start_time, probed once per pid: a
# process's start time never changes, so a long-lived lock user pays it once.
_FM_LOCK_SELF_START_PID=
_FM_LOCK_SELF_START=

# Record the holder's pid and, when it can be probed, its start time, before
# the owner directory is published, so fm_lock_holder_alive can tell this
# holder from a later process that reuses its pid.
fm_lock_prepare_owner() {
  local ownerdir=$1 mypid back
  fm_current_pid mypid || return 1
  printf '%s\n' "$mypid" > "$ownerdir/pid" 2>/dev/null || return 1
  IFS= read -r back < "$ownerdir/pid" 2>/dev/null || back=''
  [ "$back" = "$mypid" ] || return 1
  if [ "$_FM_LOCK_SELF_START_PID" != "$mypid" ]; then
    _FM_LOCK_SELF_START=$(fm_pid_start_time "$mypid" 2>/dev/null || true)
    _FM_LOCK_SELF_START_PID=$mypid
  fi
  [ -z "$_FM_LOCK_SELF_START" ] \
    || printf '%s\n' "$_FM_LOCK_SELF_START" > "$ownerdir/pid-start" 2>/dev/null || true
}

# fm_lock_holder_alive <lockdir> <pid>
# True while the lock's recorded holder <pid> is alive. A record that carries
# the holder's start time is held only while that live pid still has it: macOS
# and Linux both hand a dead holder's pid to unrelated processes, and pid
# liveness alone would then read the lock as held forever. The watch lock is
# additionally held only while its recorded pid-identity still recomputes for
# the pid, so a watcher whose identity was recorded in a format this code no
# longer renders - the fm_pid_identity UTC-pin residual - is replaced rather
# than stranding every successor beside it. Only the watch lock gets that
# check because only the watcher stands down on its own once a successor owns
# its lock; the supervise daemon also records a pid-identity on its lock but
# never re-checks ownership, so reclaiming its lock would run two live daemons
# at once. A missing record, or a live pid whose value cannot be read
# right now, keeps the pid-liveness answer, so only a proven mismatch frees a
# lock.
fm_lock_holder_alive() {
  local lockdir=$1 pid=$2
  fm_pid_alive "$pid" || return 1
  _fm_lock_record_matches "$lockdir" "$pid" pid-start fm_pid_start_time || return 1
  [ "$lockdir" = "$STATE/.watch.lock" ] || return 0
  _fm_lock_record_matches "$lockdir" "$pid" pid-identity fm_pid_identity
}

# _fm_lock_record_matches <lockdir> <pid> <record-file> <probe-function>
# False only when <record-file> is recorded and <probe-function> <pid> now
# reads a different value. The pid is re-read after the record so a record
# rewritten in between (the bounded wait's handoff) is never judged against
# another holder's value.
_fm_lock_record_matches() {
  local lockdir=$1 pid=$2 record=$3 probe=$4 recorded current
  recorded=$(cat "$lockdir/$record" 2>/dev/null || true)
  [ -n "$recorded" ] || return 0
  [ "$(cat "$lockdir/pid" 2>/dev/null || true)" = "$pid" ] || return 0
  current=$("$probe" "$pid" 2>/dev/null) || return 0
  [ -n "$current" ] || return 0
  [ "$current" = "$recorded" ]
}

fm_lock_link_owner() {
  local owner
  fm_lock_link_owner_into owner "$1" || return 1
  printf '%s\n' "$owner"
}

# fm_lock_link_owner_into <out-var> <lockdir>: the owner directory the lock
# link names, as fm_lock_link_owner prints it, with readlink the only fork.
fm_lock_link_owner_into() {
  local __flloi_owner __flloi_dir
  __flloi_owner=$(readlink "$2" 2>/dev/null) || return 1
  [ -n "$__flloi_owner" ] || return 1
  case "$__flloi_owner" in
    /*) printf -v "$1" '%s' "$__flloi_owner" ;;
    *)
      fm_dirname_to __flloi_dir "$2"
      printf -v "$1" '%s/%s' "$__flloi_dir" "$__flloi_owner"
      ;;
  esac
}

fm_lock_points_to_owner() {
  local lockdir=$1 ownerdir=$2 actual
  actual=$(readlink "$lockdir" 2>/dev/null) || return 1
  [ "$actual" = "$ownerdir" ]
}

fm_lock_owner_path_is_owned() {  # <lockdir> <ownerdir>
  local lockdir=$1 ownerdir=$2 lock_abs suffix
  [ -n "$lockdir" ] && [ -n "$ownerdir" ] || return 1
  case "$ownerdir" in
    "$lockdir".owner.?*)
      suffix=${ownerdir#"$lockdir".owner.}
      case "$suffix" in */*|.|..) return 1 ;; esac
      return 0
      ;;
  esac
  fm_lock_abs_path_into lock_abs "$lockdir" 2>/dev/null || return 1
  case "$ownerdir" in
    "$lock_abs".owner.?*)
      suffix=${ownerdir#"$lock_abs".owner.}
      case "$suffix" in */*|.|..) return 1 ;; esac
      return 0
      ;;
  esac
  return 1
}

fm_lock_discard_owner() {
  local ownerdir=$1
  case "$ownerdir" in ''|*/) return 0 ;; esac
  [ -d "$ownerdir" ] && [ ! -L "$ownerdir" ] || return 0
  fm_lock_clean_known_files "$ownerdir"
  rmdir -- "$ownerdir" 2>/dev/null || true
}

# Discard only this caller's unpublished staging directories. A foreign
# acquirer uses a different scope; a published owner remains lock evidence.
fm_lock_discard_staged_owners() {
  local lockdir=$1 scope=$2 mypid=$3 owner pid
  for owner in "$lockdir.owner.$scope."*; do
    [ -d "$owner" ] && [ ! -L "$owner" ] || continue
    fm_lock_points_to_owner "$lockdir" "$owner" && continue
    pid=$(cat "$owner/pid" 2>/dev/null || true)
    [ -z "$pid" ] || [ "$pid" = "$mypid" ] || continue
    fm_lock_discard_owner "$owner"
  done
}

fm_lock_remove_stray_owner_link() {
  local lockdir=$1 ownerdir=$2 stray
  stray="$lockdir/$(basename "$ownerdir")"
  if [ -L "$stray" ] && [ "$(readlink "$stray" 2>/dev/null || true)" = "$ownerdir" ]; then
    rm -f "$stray" 2>/dev/null || true
  fi
}

fm_lock_claim_blocked_by_steal() {
  local lockdir=$1 allowed_steal_owner=${2:-} steal
  steal="$lockdir.steal"
  [ -e "$steal" ] || [ -L "$steal" ] || return 1
  if [ -n "$allowed_steal_owner" ] && fm_lock_points_to_owner "$steal" "$allowed_steal_owner"; then
    return 1
  fi
  return 0
}

fm_lock_claim() {
  local lockdir=$1 ownerdir=$2 allowed_steal_owner=${3:-} mypid back
  fm_current_pid mypid || return 1
  # The pid write goes through a same-directory rename: a plain truncating
  # redirect killed mid-write would leave the linked owner dir with an empty
  # pid, which every other contender then defers to as a fresh mid-acquire
  # lock for a whole freshness window before it can be stolen.
  if ! { printf '%s\n' "$mypid" > "$ownerdir/pid.tmp.${BASHPID:-$$}" \
      && mv -f "$ownerdir/pid.tmp.${BASHPID:-$$}" "$ownerdir/pid"; } 2>/dev/null; then
    rm -f "$ownerdir/pid.tmp.${BASHPID:-$$}" 2>/dev/null || true
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  IFS= read -r back < "$ownerdir/pid" 2>/dev/null || back=''
  if [ "$back" != "$mypid" ]; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if fm_lock_claim_blocked_by_steal "$lockdir" "$allowed_steal_owner"; then
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  return 0
}

# A fatal signal can enter EXIT while an external filesystem command is still
# running. The acquiring frame exposes its pending child through dynamically
# scoped locals so cleanup can join it before releasing/sweeping ownership.
# $! covers the small window between launch and recording the child's pid;
# the previous value distinguishes a signal that arrived before launch.
fm_lock_wait_pending_mutation() {
  [ "${FM_LOCK_PENDING_PREVIOUS_PID+x}" = x ] || return 0
  local pending=${FM_LOCK_PENDING_PID:-}
  if [ -z "$pending" ]; then
    pending=$(set +u; printf '%s' "$!")
  fi
  [ -n "$pending" ] || return 0
  [ "$pending" != "$FM_LOCK_PENDING_PREVIOUS_PID" ] || return 0
  # During an interrupted read, bash has not yet registered its process
  # substitution as waitable. It still exposes $!, and reaps it on SIGCHLD.
  # Join that child by liveness if wait cannot join it yet.
  if ! wait "$pending" 2>/dev/null; then
    while kill -0 "$pending" 2>/dev/null; do sleep 0.01; done
  fi
}

fm_lock_try_create() {
  local lockdir=$1 allowed_steal_owner=${2:-} ownerdir template
  FM_LOCK_OWNER_DIR=
  if [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    return 1
  fi
  # fm_lock_owner_dir's directory, made here so mktemp is the only fork. An
  # opted-in caller can recover its own staging directories even when a signal
  # interrupts this command substitution before it returns the path.
  fm_lock_owner_template_into template "$lockdir" || return 1
  ownerdir=$(mktemp -d "$template" 2>/dev/null) || return 1
  if [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! fm_lock_prepare_owner "$ownerdir"; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ln -s "$ownerdir" "$lockdir" 2>/dev/null && fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    if fm_lock_claim "$lockdir" "$ownerdir" "$allowed_steal_owner"; then
      FM_LOCK_OWNER_DIR=$ownerdir
      return 0
    fi
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
  else
    fm_lock_remove_stray_owner_link "$lockdir" "$ownerdir"
  fi
  fm_lock_discard_owner "$ownerdir"
  return 1
}

fm_lock_remove_path() {
  local lockdir=$1 ownerdir
  case "$lockdir" in ''|*/) return 1 ;; esac
  if [ -L "$lockdir" ]; then
    fm_lock_link_owner_into ownerdir "$lockdir" 2>/dev/null || ownerdir=''
    fm_lock_owner_path_is_owned "$lockdir" "$ownerdir" && [ ! -L "$ownerdir" ] || return 1
    rm -f -- "$lockdir" 2>/dev/null || return 1
    fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 1
  fm_lock_clean_known_files "$lockdir"
  rmdir -- "$lockdir" 2>/dev/null
}

fm_lock_mid_acquire_is_fresh() {
  local lockdir=$1 pid=$2 mid_acquire_stale
  case "$pid" in
    ''|*[!0-9]*)
      mid_acquire_stale=$FM_LOCK_STALE_AFTER
      [ "$mid_acquire_stale" -lt 2 ] && mid_acquire_stale=2
      [ "$(fm_path_age "$lockdir")" -lt "$mid_acquire_stale" ]
      return
      ;;
  esac
  return 1
}

fm_lock_recheck_stale_owner() {
  local lockdir=$1 expected_owner=$2 expected_pid=$3 actual_pid
  if [ -n "$expected_owner" ]; then
    fm_lock_points_to_owner "$lockdir" "$expected_owner" || return 1
    fm_lock_owner_path_is_owned "$lockdir" "$expected_owner" && [ ! -L "$expected_owner" ] || return 1
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 1
  fi
  actual_pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$actual_pid" = "$expected_pid" ] || return 1
  if fm_lock_holder_alive "$lockdir" "$actual_pid"; then
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$actual_pid"; then
    return 1
  fi
  return 0
}

FM_RECOVERY_MARKER_TOKEN=
FM_RECOVERY_MARKER_ACTION='none'
FM_RECOVERY_MARKER_WRITTEN_TOKEN=
FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=

# Token grammar (one owner): <pending|announced|acked>:<handling|downtime>:<generation>
# docs/watcher-continuity.md owns the recovery-episode contract, including the
# once-per-generation announcement rule for unacknowledged downtime.
fm_recovery_marker_read() {
  local marker=$1 line extra
  FM_RECOVERY_MARKER_TOKEN=
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  # Exactly one newline byte: the first line is terminated and no second is.
  { IFS= read -r line && ! IFS= read -r extra; } < "$marker" || return 1
  case "$line" in
    pending:handling:*|pending:downtime:*|announced:handling:*|announced:downtime:*|acked:handling:*|acked:downtime:*) ;;
    *) return 1 ;;
  esac
  case "${line##*:}" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  FM_RECOVERY_MARKER_TOKEN=$line
}

_fm_atomic_replace() {
  mv -f -- "$1" "$2"
}

_fm_recovery_marker_write_locked() {
  # Mint and write with sequential assignments only: two sibling $() on one
  # command is a bash 5.2 parse-error landmine when a CHLD trap is set
  # (regression: test_recovery_mint_and_delivery_log_avoid_sibling_subst in
  # tests/fm-wake-queue.test.sh).
  # Pid/date failures stay unchecked like the pre-fix sibling assignment so a
  # grammar-valid token is still minted and the durable wake row still appends.
  local marker=$1 kind=$2 generation=${3:-} status=${4:-pending} tmp pid epoch token
  FM_RECOVERY_MARKER_WRITTEN_TOKEN=
  case "$kind" in handling|downtime) ;; *) return 1 ;; esac
  case "$status" in pending|announced|acked) ;; *) return 1 ;; esac
  tmp=$(mktemp "${marker}.tmp.XXXXXX") || return 1
  if [ -z "$generation" ]; then
    # Prefer fm_current_pid's output-var form so the pid is not itself a $().
    fm_current_pid pid
    epoch=$(date +%s)
    generation="${pid}.${epoch}.${tmp##*.}"
  fi
  token="$status:$kind:$generation"
  if ! printf '%s\n' "$token" > "$tmp" \
    || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
  FM_RECOVERY_MARKER_WRITTEN_TOKEN=$token
}

# Apply the downtime republication states owned by docs/watcher-continuity.md
# while preserving an outstanding generation-bound acknowledgement. A handback
# source republishes the current episode as already announced: the close it
# hands to main is that episode's delivery.
_fm_recovery_marker_publish() {
  local marker=$1 kind=${2:-downtime} bound=${3:-} source=${4:-watcher}
  local lock saved_token generation='' status=pending previous_append_token='' guard=${5:-}
  if [ "$#" -ge 5 ]; then shift 5; else set --; fi
  case "$kind" in handling|downtime) ;; *) return 1 ;; esac
  case "$source" in watcher|append|handback) ;; *) return 1 ;; esac
  if [ "$source" = append ]; then
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fi
  lock="${marker}.lock"
  if [ -n "$bound" ]; then
    fm_lock_acquire_wait_max "$lock" "$bound" || return 1
  else
    fm_state_lock_acquire "$lock" || return $?
  fi
  if [ -d "$marker" ] && [ ! -L "$marker" ]; then
    fm_lock_release "$lock"
    return 1
  fi
  # A guarded append owns the queue lock already. Check after the last lock
  # wait and before publishing recovery evidence, including an absent marker.
  if [ -n "$guard" ] && ! "$guard" "$@"; then
    fm_lock_release "$lock"
    return 3
  fi
  if [ "$kind" = downtime ]; then
    # Read inline rather than in a command substitution: this runs inside the
    # marker-lock critical section, so it must not add a subshell fork there.
    # The token is restored because publishing owns no snapshot of its own.
    saved_token=$FM_RECOVERY_MARKER_TOKEN
    if fm_recovery_marker_read "$marker"; then
      if [ "$source" = append ]; then
        previous_append_token=$FM_RECOVERY_MARKER_TOKEN
      fi
      case "$FM_RECOVERY_MARKER_TOKEN" in
        pending:handling:*|pending:downtime:*)
          generation=${FM_RECOVERY_MARKER_TOKEN##*:}
          status=pending
          ;;
        announced:handling:*)
          generation=${FM_RECOVERY_MARKER_TOKEN##*:}
          status=pending
          ;;
        announced:downtime:*)
          if [ "$source" != append ]; then
            generation=${FM_RECOVERY_MARKER_TOKEN##*:}
            status=announced
          fi
          ;;
      esac
    fi
    FM_RECOVERY_MARKER_TOKEN=$saved_token
    [ "$source" != handback ] || status=announced
  fi
  if ! _fm_recovery_marker_write_locked "$marker" "$kind" "$generation" "$status"; then
    fm_lock_release "$lock"
    return 1
  fi
  if [ -n "$previous_append_token" ] \
    && [ "$previous_append_token" != "$FM_RECOVERY_MARKER_WRITTEN_TOKEN" ]; then
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=$previous_append_token
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN
  fi
  fm_lock_release "$lock"
}

_fm_recovery_marker_restore_token_locked() {
  local marker=$1 token=$2 status kind_and_generation kind generation
  status=${token%%:*}
  kind_and_generation=${token#*:}
  kind=${kind_and_generation%%:*}
  generation=${token##*:}
  _fm_recovery_marker_write_locked "$marker" "$kind" "$generation" "$status"
}

_fm_wake_append_recovery_restore_locked() {
  local marker="$STATE/.watcher-down" lock previous=$FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN
  [ -n "$previous" ] || return 0
  lock="${marker}.lock"
  fm_state_lock_acquire "$lock" || return $?
  if ! fm_recovery_marker_read "$marker" \
    || [ "$FM_RECOVERY_MARKER_TOKEN" != "$FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN" ]; then
    fm_lock_release "$lock"
    return 1
  fi
  if ! _fm_recovery_marker_restore_token_locked "$marker" "$previous"; then
    fm_lock_release "$lock"
    return 1
  fi
  FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
  FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fm_lock_release "$lock"
}

_fm_recovery_marker_begin_handling() {
  local marker=$1 expected_generation=${2:-} lock line generation
  lock="${marker}.lock"
  fm_state_lock_acquire "$lock" || return $?
  if ! fm_recovery_marker_read "$marker"; then
    fm_lock_release "$lock"
    return 1
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  generation=${line##*:}
  if [ -n "$expected_generation" ] && [ "$generation" != "$expected_generation" ]; then
    fm_lock_release "$lock"
    return 3
  fi
  case "$line" in
    pending:handling:*|announced:handling:*) ;;
    acked:handling:*|acked:downtime:*)
      # An already-retired episode confirms as a no-op when the caller names
      # its generation: the drain acknowledged it after the successor started
      # but before the delivery confirmation ran. Without a named generation
      # there is nothing to match, so keep the rejection.
      # docs/watcher-continuity.md owns the recovery-episode contract.
      if [ -z "$expected_generation" ]; then
        fm_lock_release "$lock"
        return 1
      fi
      ;;
    pending:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" handling "$generation"; then
        fm_lock_release "$lock"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="pending:handling:$generation"
      ;;
    announced:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" handling "$generation" announced; then
        fm_lock_release "$lock"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="announced:handling:$generation"
      ;;
    *) fm_lock_release "$lock"; return 1 ;;
  esac
  fm_lock_release "$lock"
}

fm_recovery_marker_snapshot() {
  local marker=$1 lock
  FM_RECOVERY_MARKER_TOKEN=
  lock="${marker}.lock"
  if [ ! -e "$marker" ] && [ ! -L "$marker" ] && [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    return 0
  fi
  fm_state_lock_acquire "$lock" || return $?
  fm_recovery_marker_read "$marker" || true
  fm_lock_release "$lock"
}

_fm_recovery_marker_handling_settled() {
  local marker=$1 lock line
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if [ -s "$FM_WAKE_QUEUE" ]; then
    if ! fm_recovery_marker_read "$marker"; then
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 1
    fi
    line=$FM_RECOVERY_MARKER_TOKEN
    case "$line" in
      pending:handling:*|announced:handling:*)
        if ! _fm_recovery_marker_write_locked "$marker" downtime "${line##*:}"; then
          fm_lock_release "$lock"
          fm_lock_release "$FM_WAKE_QUEUE_LOCK"
          return 1
        fi
        ;;
      pending:downtime:*|announced:downtime:*|acked:*) ;;
    esac
  fi
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

_fm_recovery_marker_ack() {
  local marker=$1 expected_generation=$2 lock tmp line
  [ -n "$expected_generation" ] || return 2
  lock="${marker}.lock"
  fm_state_lock_acquire "$lock" || return $?
  if ! fm_recovery_marker_read "$marker" \
    || [ "${FM_RECOVERY_MARKER_TOKEN##*:}" != "$expected_generation" ]; then
    fm_lock_release "$lock"
    return 3
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  case "$line" in
    pending:*|announced:*) line="acked:${line#*:}" ;;
    acked:*) fm_lock_release "$lock"; return 0 ;;
    *) fm_lock_release "$lock"; return 1 ;;
  esac
  tmp=$(mktemp "${marker}.tmp.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  if ! printf '%s\n' "$line" > "$tmp" \
    || ! chmod 0600 "$tmp" \
    || ! mv -f -- "$tmp" "$marker"; then
    rm -f -- "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

# Bounded-or-plain acquire for the recovery transitions a caller may bound.
# On a bounded refusal it records which lock refused and the last holder the
# acquire saw, so the caller can print the typed startup diagnostic
# (bin/fm-watch.sh startup_lock_failed).
# shellcheck disable=SC2034 # Read by sourcing callers after a bounded refusal.
FM_RECOVERY_HELD_LOCK=
# shellcheck disable=SC2034 # Read by sourcing callers after a bounded refusal.
FM_RECOVERY_HELD_PID=
fm_recovery_lock_wait() {  # <lockdir> <bound-seconds>
  FM_RECOVERY_HELD_LOCK=
  FM_RECOVERY_HELD_PID=
  if [ -n "$2" ]; then
    fm_lock_acquire_wait_max "$1" "$2" && return 0
    # shellcheck disable=SC2034 # Read by sourcing callers after a bounded refusal.
    FM_RECOVERY_HELD_LOCK=$1
    # shellcheck disable=SC2034 # Read by sourcing callers after a bounded refusal.
    FM_RECOVERY_HELD_PID=${FM_LOCK_HELD_PID:-}
    return 1
  fi
  fm_lock_acquire_wait "$1"
}

_fm_recovery_marker_arm_check() {
  local marker=$1 bound=${2:-} lock line quarantine
  FM_RECOVERY_MARKER_ACTION='none'
  # shellcheck disable=SC2034 # Retained for sourcing callers inspecting arm-check state.
  FM_RECOVERY_MARKER_QUEUED=0
  lock="${marker}.lock"
  fm_wake_queue_lock_acquire || return $?
  fm_state_lock_acquire "$lock" || {
    set -- "$?"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return "$1"
  }
  if [ ! -e "$marker" ] && [ ! -L "$marker" ]; then
    if [ -s "$FM_WAKE_QUEUE" ]; then
      if ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      FM_RECOVERY_MARKER_ACTION='recover'
    fi
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  if ! fm_recovery_marker_read "$marker"; then
    quarantine=$(mktemp -d "${marker}.invalid.XXXXXX") \
      || {
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      }
    if ! mv -- "$marker" "$quarantine/marker" \
      || ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
      rmdir "$quarantine" 2>/dev/null || true
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 1
    fi
    FM_RECOVERY_MARKER_ACTION='recover'
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  case "$line" in
    pending:handling:*|announced:handling:*|announced:downtime:*)
      FM_RECOVERY_MARKER_ACTION='wait'
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 0
      ;;
    pending:downtime:*)
      # Nothing is buried when every row was acknowledged: retire the episode
      # on its own generation instead of waking for bookkeeping, so an
      # acknowledgement already printed for it stays valid.
      if [ ! -s "$FM_WAKE_QUEUE" ]; then
        if ! _fm_recovery_marker_write_locked "$marker" downtime "${line##*:}" acked; then
          fm_lock_release "$lock"
          fm_lock_release "$FM_WAKE_QUEUE_LOCK"
          return 1
        fi
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 0
      fi
      if ! _fm_recovery_marker_write_locked "$marker" downtime "${line##*:}" announced; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="announced:downtime:${line##*:}"
      FM_RECOVERY_MARKER_ACTION='recover'
      ;;
    acked:*)
      if [ -s "$FM_WAKE_QUEUE" ]; then
        if ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
          fm_lock_release "$lock"
          fm_lock_release "$FM_WAKE_QUEUE_LOCK"
          return 1
        fi
        # shellcheck disable=SC2034 # Output read by callers after this function returns.
        FM_RECOVERY_MARKER_ACTION='recover'
      fi
      ;;
  esac
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

# Apply the owner-documented announced-episode arm transition atomically with
# the queue read. Handling successors and foreground checkpoints must not call
# this transition.
_fm_recovery_marker_reopen_announced() {
  local marker=$1 bound=${2:-} lock
  lock="${marker}.lock"
  fm_wake_queue_lock_acquire || return $?
  fm_state_lock_acquire "$lock" || {
    set -- "$?"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return "$1"
  }
  if ! fm_recovery_marker_read "$marker"; then
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  case "$FM_RECOVERY_MARKER_TOKEN" in
    announced:*)
      if [ -s "$FM_WAKE_QUEUE" ] \
        && ! _fm_recovery_marker_write_locked "$marker" downtime ""; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      ;;
  esac
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

# The handover rule for a watcher stopped by bin/fm-watch-arm.sh --take-over
# (docs/watcher-continuity.md "Generation reuse" owns it). The snapshot reads
# the marker token and the queue's append sequence under both locks before the
# stop; handover-restore puts an acknowledged token back only while that
# sequence is unchanged and the marker reads the fresh pending downtime the
# stopped watcher's own close published.
FM_RECOVERY_HANDOVER_TOKEN=
FM_RECOVERY_HANDOVER_SEQ=
fm_recovery_marker_handover_snapshot() {  # <marker>
  local marker=$1 lock
  FM_RECOVERY_HANDOVER_TOKEN=
  FM_RECOVERY_HANDOVER_SEQ=
  lock="${marker}.lock"
  fm_wake_queue_lock_acquire || return $?
  fm_state_lock_acquire "$lock" || {
    set -- "$?"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return "$1"
  }
  if fm_recovery_marker_read "$marker"; then
    # shellcheck disable=SC2034 # Read by callers after this function returns.
    FM_RECOVERY_HANDOVER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
  fi
  # shellcheck disable=SC2034 # Read by callers after this function returns.
  FM_RECOVERY_HANDOVER_SEQ=$(cat "$STATE/.wake-queue.seq" 2>/dev/null || true)
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

_fm_recovery_marker_handover_restore() {
  local marker=$1 token=$2 seq=$3 lock status=0
  case "$token" in acked:*) ;; *) return 0 ;; esac
  lock="${marker}.lock"
  fm_wake_queue_lock_acquire || return $?
  fm_state_lock_acquire "$lock" || {
    set -- "$?"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return "$1"
  }
  if [ "$(cat "$STATE/.wake-queue.seq" 2>/dev/null || true)" = "$seq" ] \
    && fm_recovery_marker_read "$marker"; then
    case "$FM_RECOVERY_MARKER_TOKEN" in
      pending:downtime:*)
        if [ "${FM_RECOVERY_MARKER_TOKEN##*:}" != "${token##*:}" ]; then
          _fm_recovery_marker_restore_token_locked "$marker" "$token" || status=1
        fi
        ;;
    esac
  fi
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

fm_recovery_transition() {
  local marker=$1 action=$2 target=${3:-} value=${4:-} bound=${5:-}
  case "$action" in
    handover-restore)
      _fm_recovery_marker_handover_restore "$marker" "$target" "$value"
      ;;
    publish)
      _fm_recovery_marker_publish "$marker" "${target:-downtime}" "$bound"
      ;;
    acknowledge)
      _fm_recovery_marker_ack "$marker" "$target"
      ;;
    arm-check)
      _fm_recovery_marker_arm_check "$marker" "$bound"
      ;;
    reopen-announced)
      _fm_recovery_marker_reopen_announced "$marker" "$bound"
      ;;
    handling-settled)
      _fm_recovery_marker_handling_settled "$marker"
      ;;
    handback)
      _fm_recovery_marker_publish "$marker" downtime "" handback
      ;;
    release-lock)
      [ -n "$target" ] || return 1
      _fm_recovery_marker_publish "$marker" "${value:-downtime}" "$bound" || return 1
      fm_lock_release "$target"
      ;;
    release-lock-existing)
      [ -n "$target" ] || return 1
      local lock="${marker}.lock"
      if [ -n "$bound" ]; then
        fm_lock_acquire_wait_max "$lock" "$bound" || return 1
      else
        fm_state_lock_acquire "$lock" || return $?
      fi
      if ! fm_recovery_marker_read "$marker"; then
        fm_lock_release "$lock"
        return 1
      fi
      fm_lock_release "$target"
      fm_lock_release "$lock"
      ;;
    clear-stale-lock)
      [ -n "$target" ] || return 1
      _fm_recovery_marker_publish "$marker" "${value:-downtime}" "$bound" || return 1
      fm_lock_remove_path "$target"
      ;;
    *) return 2 ;;
  esac
}

fm_recovery_marker_publish() {
  fm_recovery_transition "$1" publish "${2:-downtime}"
}

fm_recovery_marker_handback() {
  fm_recovery_transition "$1" handback
}

fm_recovery_marker_ack() {
  fm_recovery_transition "$1" acknowledge "$2"
}

fm_recovery_marker_handling_settled() {
  fm_recovery_transition "$1" handling-settled
}

fm_recovery_marker_begin_handling() {
  _fm_recovery_marker_begin_handling "$1" "${2:-}"
}

fm_recovery_marker_arm_check() {
  fm_recovery_transition "$1" arm-check "" "" "${2:-}"
}

fm_recovery_marker_reopen_announced() {
  fm_recovery_transition "$1" reopen-announced "" "" "${2:-}"
}

fm_recovery_marker_handover_restore() {  # <marker> <snapshot-token> <snapshot-seq>
  fm_recovery_transition "$1" handover-restore "$2" "$3"
}

# fm_lock_reap_dead_link <lockdir>
# Remove a link lock whose owner is dead without a nested mutex. Renaming the
# dead owner directory to this process's tombstone elects exactly one reaper,
# so a competing reaper that verified the same dead owner cannot remove a
# successor's link. A reaper that died after winning leaves its tombstone; a
# later reaper re-elects itself by renaming that dead reaper's tombstone, and a
# reaper whose own election a trap interrupted resumes it from its tombstone.
# The name publishes the reaper's start time with the election rename, rather
# than the dead holder's pid-start inside the directory. Hex keeps the same
# start-time identity portable in filenames. Legacy names and unavailable
# probes keep the PID-only answer; only a proven mismatch permits takeover.
fm_lock_reap_dead_link() {
  local lockdir=$1 owner pid token tomb current reaper recorded start
  [ -L "$lockdir" ] || return 1
  owner=$(fm_lock_link_owner "$lockdir" 2>/dev/null) || return 1
  fm_lock_owner_path_is_owned "$lockdir" "$owner" || return 1
  [ ! -L "$owner" ] || return 1
  fm_current_pid current || return 1
  if [ -d "$owner" ]; then
    pid=$(cat "$owner/pid" 2>/dev/null || true)
    fm_lock_recheck_stale_owner "$lockdir" "$owner" "$pid" || return 1
    token=$owner
  else
    token=
    for tomb in "$owner".reaped.*; do
      [ -d "$tomb" ] && [ ! -L "$tomb" ] || continue
      reaper=${tomb##*.reaped.}
      pid=${reaper%%.start-*}
      if [ "$pid" != "$current" ] && fm_pid_alive "$pid"; then
        case "$reaper" in
          *.start-*) recorded=${reaper#*.start-} ;;
          *) return 1 ;;
        esac
        [ -n "$recorded" ] || return 1
        start=$(fm_pid_start_time "$pid" 2>/dev/null || true)
        [ -n "$start" ] || return 1
        start=$(printf '%s' "$start" | od -An -v -tx1 | tr -d '[:space:]')
        [ "$start" != "$recorded" ] || return 1
      fi
      token=$tomb
    done
    [ -n "$token" ] || return 1
  fi
  tomb="$owner.reaped.$current"
  start=$(fm_pid_start_time "$current" 2>/dev/null || true)
  if [ -n "$start" ]; then
    start=$(printf '%s' "$start" | od -An -v -tx1 | tr -d '[:space:]')
    tomb="$tomb.start-$start"
  fi
  if [ "$token" != "$tomb" ]; then
    [ -d "$token" ] && [ ! -L "$token" ] && [ ! -L "$tomb" ] && [ ! -e "$tomb" ] || return 1
    mv -- "$token" "$tomb" 2>/dev/null || return 1
  fi
  if fm_lock_points_to_owner "$lockdir" "$owner"; then
    rm -f -- "$lockdir" 2>/dev/null || true
  fi
  fm_lock_discard_owner "$tomb"
}

# Acquire the short-lived steal mutex without recursively creating another
# steal mutex. A dead holder is reaped once; a dead nested steal marker left by
# the former recursive reclaim is reaped too so it cannot block the claim. A
# hold abandoned by this very process (a trap interrupted its critical section)
# is reclaimed like fm_lock_try_acquire's self-held branch.
fm_lock_try_acquire_steal_mutex() {  # <steal-lock>
  local lockdir=$1 current
  FM_LOCK_OWNER_DIR=
  fm_lock_try_create "$lockdir" && return 0
  fm_current_pid current || return 1
  fm_lock_reap_dead_link "$lockdir.steal" || true
  if [ "$(cat "$lockdir/pid" 2>/dev/null || true)" = "$current" ]; then
    fm_lock_remove_path "$lockdir" || true
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    fm_lock_reap_dead_link "$lockdir" || return 1
  fi
  fm_lock_try_create "$lockdir"
}

fm_lock_try_acquire() {
  local lockdir=$1 marker_publish_bound=${2:-} pid steal cur rc steal_owner primary_owner current
  FM_LOCK_HELD_PID=
  FM_LOCK_HELD_PATH=
  FM_LOCK_OWNER_DIR=
  FM_LOCK_RECOVERED_PID=

  if fm_lock_try_create "$lockdir"; then
    return 0
  fi

  fm_current_pid current || return 1
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  if [ -n "$pid" ] && [ "$pid" = "$current" ]; then
    # The recorded holder is THIS very process. Single-threaded bash can only
    # observe that when an interrupting trap abandoned the frame that held the
    # lock mid-critical-section (e.g. TERM inside a recovery-marker section,
    # with the EXIT path then re-acquiring the same lock), and every
    # lock-taking trap path in this repo exits rather than resuming the
    # interrupted frame. Spinning here deadlocks the exit path against itself
    # - the hang reproduced by the self-held reclaim regression in
    # tests/fm-wake-queue.test.sh - so reclaim the abandoned hold instead.
    fm_lock_remove_path "$lockdir" || true
    if fm_lock_try_create "$lockdir"; then
      return 0
    fi
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    return 1
  fi
  if fm_lock_holder_alive "$lockdir" "$pid"; then
    FM_LOCK_HELD_PID=$pid
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$pid"; then
    FM_LOCK_HELD_PID=$pid
    return 1
  fi

  steal="$lockdir.steal"
  if ! fm_lock_try_acquire_steal_mutex "$steal"; then
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  steal_owner=${FM_LOCK_OWNER_DIR:-}

  cur=$(cat "$lockdir/pid" 2>/dev/null || true)
  if fm_lock_holder_alive "$lockdir" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  if ! fm_lock_points_to_owner "$steal" "$steal_owner"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  primary_owner=
  if [ -L "$lockdir" ]; then
    primary_owner=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
  fi
  cur=$(cat "$lockdir/pid" 2>/dev/null || true)
  if ! fm_lock_recheck_stale_owner "$lockdir" "$primary_owner" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  if [ "$lockdir" = "$STATE/.watch.lock" ] \
    && ! _fm_recovery_marker_publish "$STATE/.watcher-down" downtime "$marker_publish_bound"; then
    fm_lock_release "$steal"
    if [ -n "$marker_publish_bound" ]; then
      # The marker lock refused inside the caller's bound: surface it as the
      # blocking lock rather than the dead watch-lock holder, and keep the
      # holder pid the marker acquire last reported.
      # shellcheck disable=SC2034 # Read by sourcing callers after try_acquire fails.
      FM_LOCK_HELD_PATH="$STATE/.watcher-down.lock"
    else
      FM_LOCK_HELD_PID=$cur
    fi
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  fm_lock_remove_path "$lockdir" || true
  rc=1
  if fm_lock_try_create "$lockdir" "$steal_owner"; then
    rc=0
    # shellcheck disable=SC2034 # Read by sourcing callers after lock acquisition.
    FM_LOCK_RECOVERED_PID=$cur
  fi
  if [ "$rc" -ne 0 ]; then
    # shellcheck disable=SC2034 # Read by callers after fm_lock_try_acquire returns.
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
  fi
  fm_lock_release "$steal"
  return "$rc"
}

# A lock is created inside its parent directory, so once that directory is gone
# (a removed home, state directory, or temporary test root) no retry can ever
# succeed. Succeeds only when the parent is still missing after a 0.1s recheck,
# so a directory being renamed into place is not mistaken for a removal.
fm_lock_parent_gone() {  # <lockdir>
  local parent
  case "$1" in
    */*) parent=${1%/*} ;;
    *) parent=. ;;
  esac
  [ -n "$parent" ] || parent=/
  [ -d "$parent" ] && return 1
  sleep 0.1
  [ ! -d "$parent" ]
}

# Wait for a lock. The 0.1s retry serves live contention on short critical
# sections, where a wider interval would delay every handoff between the
# watcher and its writers. The wait is unbounded only while the lock can still
# be taken: it returns 1 within 0.2s of its parent directory's removal
# (fm_lock_parent_gone) instead of polling for a lock that can never exist.
fm_lock_acquire_wait() {
  local lockdir=$1
  while ! fm_lock_try_acquire "$lockdir"; do
    ! fm_lock_parent_gone "$lockdir" || return 1
    sleep 0.1
  done
}

# Bounded in-process variant of fm_lock_acquire_wait for the watcher's EXIT
# cleanup: a live foreign holder must not let one TERM strand the watcher in
# its trap, so the wait gives up after <seconds> and leaves the ordinary
# stale-owner evidence for the next acquirer to reclaim.
#
# One blocker is allowed a single extra window: a link whose holder never
# published its pid. fm_lock_mid_acquire_is_fresh defers to such a lock for a
# whole freshness window before it can be stolen, and a creator killed or
# starved inside its claim write leaves exactly that state behind. When the
# bound is no larger than the window (the cleanup default matches the
# freshness floor), that residue would consume the entire wait without ever
# becoming reclaimable, so at the deadline a still-unpublished pid earns up to
# one freshness window more - still bounded, and any published pid, live or
# dead, returns at the original bound.
fm_lock_acquire_wait_max() {  # <lockdir> <max-seconds>
  local lockdir=$1 seconds=$2 deadline grace_deadline='' pid
  deadline=$((SECONDS + seconds))
  while ! fm_lock_try_acquire "$lockdir"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      pid=$(cat "$lockdir/pid" 2>/dev/null || true)
      case "$pid" in
        ''|*[!0-9]*)
          if [ -z "$grace_deadline" ]; then
            grace_deadline=$FM_LOCK_STALE_AFTER
            [ "$grace_deadline" -lt 2 ] && grace_deadline=2
            grace_deadline=$((deadline + grace_deadline))
          fi
          [ "$SECONDS" -lt "$grace_deadline" ] || return 1
          ;;
        *) return 1 ;;
      esac
    fi
    sleep 0.1
  done
}

# Acquire in the timed helper process, then transfer the lock record to the
# waiting caller before exiting. The lock's ordinary stale-owner recovery makes
# every interruption safe: before transfer the helper is the owner; after
# transfer the still-live caller is the owner.
_fm_lock_acquire_wait_handoff() {  # <lockdir> <caller-pid>
  local lockdir=$1 caller_pid=$2 ownerdir current back caller_start
  case "$caller_pid" in ''|*[!0-9]*) return 1 ;; esac
  fm_pid_alive "$caller_pid" || return 1
  trap 'fm_lock_release "$lockdir"; exit 143' TERM INT
  fm_lock_acquire_wait "$lockdir" || return 1
  if [ -L "$lockdir" ]; then
    ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null) || {
      fm_lock_release "$lockdir"
      return 1
    }
  else
    ownerdir=$lockdir
  fi
  fm_current_pid current || { fm_lock_release "$lockdir"; return 1; }
  # The caller may have died during the wait; never hand a lock to a dead pid.
  fm_pid_alive "$caller_pid" || { fm_lock_release "$lockdir"; return 1; }
  back=$(cat "$ownerdir/pid" 2>/dev/null || true)
  # Drop this helper's start time before the pid changes hands and record the
  # caller's only after, so fm_lock_holder_alive never pairs one holder's pid
  # with the other's start time. The pid handoff itself renames a same-
  # directory temporary so a helper killed mid-write cannot leave the linked
  # owner dir with an empty pid (see fm_lock_claim for the hazard).
  if [ "$back" != "$current" ] \
    || ! rm -f "$ownerdir/pid-start" 2>/dev/null \
    || ! { printf '%s\n' "$caller_pid" > "$ownerdir/pid.tmp.${BASHPID:-$$}" \
        && mv -f "$ownerdir/pid.tmp.${BASHPID:-$$}" "$ownerdir/pid"; } 2>/dev/null \
    || [ "$(cat "$ownerdir/pid" 2>/dev/null || true)" != "$caller_pid" ]; then
    rm -f "$ownerdir/pid.tmp.${BASHPID:-$$}" 2>/dev/null || true
    fm_lock_release "$lockdir"
    return 1
  fi
  caller_start=$(fm_pid_start_time "$caller_pid" 2>/dev/null || true)
  [ -z "$caller_start" ] \
    || printf '%s\n' "$caller_start" > "$ownerdir/pid-start" 2>/dev/null || true
  trap - TERM INT
}

# fm_lock_acquire_wait_bounded <lockdir> <positive-seconds>
#
# Bounded acquire variant. It preserves the ordinary wait/reclaim behavior
# until fm-timeout-lib.sh's hard deadline, returns 124 for retriable contention,
# and leaves FM_LOCK_HELD_PID naming a live holder when one is known.
# Use it where a caller must refuse rather than block: wake presentation, and
# the guarded remote link clear, whose whole contract is to return a
# reconciliation refusal instead of wedging an unattended close.
# Mutation-critical callers that can safely block keep fm_lock_acquire_wait.
fm_lock_acquire_wait_bounded() {
  local lockdir=$1 seconds=$2 caller_pid rc owner_pid wait_pid
  case "$seconds" in ''|*[!0-9]*|0) return 2 ;; esac
  _fm_wake_require_timeout || return 1
  if fm_lock_try_acquire "$lockdir"; then
    return 0
  fi

  fm_current_pid caller_pid || return 1
  # Run the timed helper as a background job and wait on it: a caller's trap
  # runs immediately while bash sits in the wait builtin, whereas a trap taken
  # during a foreground external command is deferred until that command's
  # whole bound elapses, which stranded interrupted watcher startup inside
  # this wait for its full 30s. A caller whose trap only records the signal
  # keeps waiting here instead, so the helper - and the handoff that proves
  # lock exclusion - never outlives this call.
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  fm_run_timed "$seconds" env \
    "FM_STATE_OVERRIDE=$STATE" \
    "FM_ROOT_OVERRIDE=$FM_ROOT" \
    "FM_LOCK_STALE_AFTER=$FM_LOCK_STALE_AFTER" \
    bash -c '. "$1"; _fm_lock_acquire_wait_handoff "$2" "$3"' \
      _ "$FM_WAKE_LIB_DIR/fm-wake-lib.sh" "$lockdir" "$caller_pid" \
      </dev/null >/dev/null 2>&1 &
  wait_pid=$!
  rc=0
  fm_wait_for_background_job "$wait_pid" 2>/dev/null || rc=$?

  owner_pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  if [ "$owner_pid" = "$caller_pid" ]; then
    return 0
  fi
  [ "$rc" -ne 0 ] || rc=1
  # A deadline can kill the helper just after it acquired and before handoff.
  # Give ordinary stale-owner recovery one final non-blocking chance so that
  # helper cleanup cannot manufacture a false contention advisory.
  if fm_lock_try_acquire "$lockdir"; then
    return 0
  fi
  if [ "$rc" -eq 124 ]; then
    owner_pid=$(cat "$lockdir/pid" 2>/dev/null || true)
    # shellcheck disable=SC2034 # Output read by callers after bounded acquisition.
    FM_LOCK_HELD_PID=
    case "$owner_pid" in
      '')
        fm_lock_parent_gone "$lockdir" && return 1
        if [ -e "$lockdir" ] || [ -L "$lockdir" ]; then [ -d "$lockdir" ] || return 1; fi
        ;;
      *[!0-9]*|0) return 1 ;;
      *)
        if [ "$owner_pid" -gt 0 ] 2>/dev/null && fm_pid_alive "$owner_pid"; then
          FM_LOCK_HELD_PID=$owner_pid
        fi
        ;;
    esac
    return 124
  fi
  return "$rc"
}

# Print a process's identity (bin/fm-wake-lib.sh fm_pid_identity) on one
# line, the form the descendant ledger records and compares.
fm_pid_identity_line() {  # <pid>
  local identity
  identity=$(fm_pid_identity "$1" 2>/dev/null) || return 1
  [ -n "$identity" ] || return 1
  printf '%s\n' "$identity" | tr '\t\n' '  ' | sed 's/ *$//'
}

# Print "<pid> <ppid>" for every process.
fm_process_table() {
  ps -A -o pid= -o ppid= 2>/dev/null
}

# fm_snapshot_descendants <root-pid> <ledger-file>: record every
# current descendant of <root-pid> as "<pid>\t<identity>". A pid that is still
# a descendant is re-recorded under its current identity, because a process
# first seen between its fork and its exec carries its parent's command line;
# a pid that is no longer a descendant keeps the last identity it was seen
# with, which is what the reap matches once the engine has exited.
fm_snapshot_descendants() {
  local root=$1 ledger=$2 table pids pid identity fresh
  table=$(fm_process_table) || return 0
  pids=$(printf '%s\n' "$table" | awk -v root="$root" '
    { parent[$1] = $2; seen[$1] = 1 }
    END {
      for (pid in seen) {
        p = parent[pid]; depth = 0
        while (p != "" && p != "0" && p != "1" && depth < 64) {
          if (p == root) { print pid; break }
          p = parent[p]; depth++
        }
      }
    }')
  [ -n "$pids" ] || return 0
  fresh=
  for pid in $pids; do
    identity=$(fm_pid_identity_line "$pid") || continue
    fresh="$fresh$pid	$identity
"
  done
  [ -n "$fresh" ] || return 0
  {
    printf '%s' "$fresh" | awk -F '\t' '{ print $1 }' > "$ledger.pids"
    awk -F '\t' 'NR == FNR { now[$1] = 1; next } !($1 in now)' "$ledger.pids" "$ledger" 2>/dev/null
    printf '%s' "$fresh"
  } > "$ledger.next" && mv -f "$ledger.next" "$ledger"
  rm -f "$ledger.pids" "$ledger.next" 2>/dev/null || true
}

# fm_reap_ledger <ledger-file> [grace]: TERM, then KILL after the grace (2 s), every recorded descendant
# that is still alive under its recorded identity. A recycled pid never
# matches its recorded identity, so it is never signalled.
fm_reap_ledger() {  # <ledger-file> [grace-seconds]
  local ledger=$1 grace=${2:-2} pid identity current signal survivors i
  [ -s "$ledger" ] || return 0
  for signal in TERM KILL; do
    survivors=0
    while IFS="$(printf '\t')" read -r pid identity; do
      fm_pid_alive "$pid" || continue
      current=$(fm_pid_identity_line "$pid") || continue
      [ "$current" = "$identity" ] || continue
      kill "-$signal" "$pid" 2>/dev/null || true
      survivors=$((survivors + 1))
    done < "$ledger"
    [ "$survivors" -gt 0 ] || return 0
    [ "$signal" = KILL ] && return 0
    i=0
    while [ "$i" -lt $((grace * 10)) ]; do
      sleep 0.1
      i=$((i + 1))
      _fm_ledger_any_alive "$ledger" || return 0
    done
  done
}

_fm_ledger_any_alive() {  # <ledger-file>
  local pid _rest
  while IFS="$(printf '\t')" read -r pid _rest; do
    fm_pid_alive "$pid" && return 0
  done < "$1"
  return 1
}

# fm_watcher_stalled <state> <watch-path> <pid> <home> [extra-seconds] [own]:
# 0 when <pid> holds this home's watcher lock under its recorded identity and
# the beacon - and the lock itself, so a successor still starting under its
# predecessor's stale beacon is never taken for it - is at or past
# fm_watcher_stall_bound plus [extra-seconds]; the beacon age read is left in
# FM_WATCHER_STALL_AGE. With [own], <pid> is the caller's own unreaped child,
# which no other process can be, so a lock naming it that never got its
# identity (a watcher wedged in startup) counts too. The one predicate every
# watcher owner (arm, away daemon, supervision host) replaces a watcher on.
fm_watcher_stalled() {
  local state=$1 watch=$2 pid=$3 home=$4 extra=${5:-0} own=${6:-} bound
  bound=$(( $(fm_watcher_stall_bound) + extra ))
  FM_WATCHER_STALL_AGE=$(fm_path_age "$state/.last-watcher-beat")
  [ "$FM_WATCHER_STALL_AGE" -ge "$bound" ] || return 1
  [ "$(fm_path_age "$state/.watch.lock/pid")" -ge "$bound" ] || return 1
  fm_watcher_lock_matches_pid "$state" "$watch" "$pid" "$home" && return 0
  [ "$own" = own ] && [ "$(cat "$state/.watch.lock/pid" 2>/dev/null)" = "$pid" ] \
    && [ ! -s "$state/.watch.lock/pid-identity" ]
}

# fm_watcher_stop_tree <pid> <identity> <grace-seconds>: stop a watcher and every
# process descended from it at this moment, shared by every watcher owner (the
# arm, the watcher's stalled-holder eviction, the away daemon). A no-op unless
# <pid> is alive and still answers to <identity>; an empty <identity> is only
# for the caller's own unreaped child, whose pid cannot be recycled. The
# descendants are snapshotted by parent links with their identities. The root's
# verified identity is retained and checked again after the snapshot, before
# any signals: otherwise a recycled root could admit unrelated descendants.
# A helper a bounded runner moved into its own process group is still reached;
# each is TERMed only while it still answers to its snapshotted identity, and
# KILLed after the grace if it does. No process group is ever signalled, so a
# backend server a descendant started (it reparents away at once) is never hit.
# Returns 0 when the root is gone or fails identity verification (no signals),
# or no verified snapshotted process survives.
fm_watcher_stop_tree() {  # <pid> <identity> <grace-seconds>
  local pid=$1 identity=$2 grace=${3:-5} ledger rc=0 line spid sidentity
  fm_pid_alive "$pid" || return 0
  if [ -n "$identity" ] && [ "$(fm_pid_identity "$pid" 2>/dev/null)" != "$identity" ]; then
    return 0
  fi
  ledger=$(mktemp "${TMPDIR:-/tmp}/fm-stop-tree.XXXXXX") || return 1
  if [ -z "$identity" ]; then
    identity=$(fm_pid_identity "$pid" 2>/dev/null) || { rm -f "$ledger"; return 1; }
  fi
  [ -n "$identity" ] || { rm -f "$ledger"; return 1; }
  identity=$(printf '%s\n' "$identity" | tr '\t\n' '  ' | sed 's/ *$//')
  printf '%s\t%s\n' "$pid" "$identity" > "$ledger"
  fm_snapshot_descendants "$pid" "$ledger"
  if [ "$(fm_pid_identity_line "$pid")" != "$identity" ]; then
    rm -f "$ledger" "$ledger.pids" "$ledger.next"
    return 0
  fi
  fm_reap_ledger "$ledger" "$grace"
  while IFS= read -r line; do
    spid=${line%%	*}
    sidentity=${line#*	}
    fm_pid_alive "$spid" || continue
    [ "$(fm_pid_identity_line "$spid")" = "$sidentity" ] && rc=1
  done < "$ledger"
  rm -f "$ledger" "$ledger.pids" "$ledger.next" 2>/dev/null || true
  return "$rc"
}

# fm_lock_holder_name <pid>: "pid <pid> (<script>)" for a live pid, else empty.
# Names the holder by its script basename (or command name) only, never its
# argument list, which can carry message text.
fm_lock_holder_name() {
  local pid=${1:-} name
  case "$pid" in '' | 0* | *[!0-9]*) return 0 ;; esac
  name=$(ps -o args= -p "$pid" 2>/dev/null \
    | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /\.sh$/) { n = $i; sub(/.*\//, "", n); print n; exit } }')
  [ -n "$name" ] || name=$(ps -o comm= -p "$pid" 2>/dev/null) || return 0
  [ -n "$name" ] || return 0
  printf 'pid %s (%s)' "$pid" "${name##*/}"
}

# fm_state_lock_acquire <lockdir>: the one owner of bounded acquisition for the
# short critical-section state locks - the wake queue, a recovery marker, a
# pending-reply record. Their critical sections take milliseconds, so a wait
# past FM_WAKE_QUEUE_LOCK_WAIT seconds (default 30) means a live holder is
# wedged: the caller gets a nonzero status (124 for a live holder) with the
# holder named on stderr, and must not touch the guarded state. A dead holder is
# reclaimed as before.
fm_state_lock_acquire() {  # <lockdir>
  local lockdir=$1 wait=${FM_WAKE_QUEUE_LOCK_WAIT:-30} rc holder
  case "$wait" in '' | *[!0-9]* | 0) wait=30 ;; esac
  fm_lock_try_acquire "$lockdir" && return 0
  if fm_lock_acquire_wait_bounded "$lockdir" "$wait"; then
    return 0
  else
    rc=$?
  fi
  holder=$(fm_lock_holder_name "${FM_LOCK_HELD_PID:-}")
  echo "fm-wake: the lock $lockdir is still held${holder:+ by $holder} after ${wait}s; the state it guards was left untouched" >&2
  return "$rc"
}

# fm_wake_queue_lock_acquire [<lockdir>]: fm_state_lock_acquire for the wake
# queue's lock (bin/fm-wake-drain.sh's presentation keeps its own shorter bound) (default $FM_WAKE_QUEUE_LOCK; a caller working on an explicit
# state directory passes that directory's queue lock).
fm_wake_queue_lock_acquire() {
  fm_state_lock_acquire "${1:-$FM_WAKE_QUEUE_LOCK}"
}

fm_lock_release() {
  local lockdir=$1 pid current ownerdir
  case "$lockdir" in ''|*/) return 0 ;; esac
  fm_current_pid current || return 1
  if [ -L "$lockdir" ]; then
    fm_lock_link_owner_into ownerdir "$lockdir" 2>/dev/null || ownerdir=''
    [ -n "$ownerdir" ] || return 0
    fm_lock_owner_path_is_owned "$lockdir" "$ownerdir" && [ -d "$ownerdir" ] && [ ! -L "$ownerdir" ] || return 0
    IFS= read -r pid < "$ownerdir/pid" 2>/dev/null || pid=''
    [ "$pid" = "$current" ] || return 0
    fm_lock_points_to_owner "$lockdir" "$ownerdir" || return 0
    rm -f -- "$lockdir" 2>/dev/null || return 0
    fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 0
  IFS= read -r pid < "$lockdir/pid" 2>/dev/null || pid=''
  [ "$pid" = "$current" ] || return 0
  fm_lock_clean_known_files "$lockdir"
  rmdir -- "$lockdir" 2>/dev/null || true
}

fm_meta_lock_path() {
  local meta=$1 dir base id
  dir=${meta%/*}
  base=${meta##*/}
  [ "$dir" != "$meta" ] || dir=.
  case "$base" in
    *.meta) id=${base%.meta} ;;
    *) return 1 ;;
  esac
  case "$id" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  printf '%s/.meta-%s.lock\n' "$dir" "$id"
}

# fm_task_set_lock_path: the per-home lock guarding WHICH tasks exist in a home,
# as opposed to fm_meta_lock_path, which guards one task's record.
#
# A per-task lock cannot protect a task that does not exist yet. Forced
# secondmate teardown enumerates a home's task set, locks what it found, and
# then re-enumerates while removing; a fresh spawn publishing a record inside
# that window is invisible to the first enumeration and visible to the second,
# so it gets destructively processed while never lifecycle-locked (reproduced
# with real agents: a record published 0.249s after teardown began was removed
# and its worktree returned to the pool, with both commands reporting success).
# Holding this lock from enumeration through cleanup makes the two operations
# serialize: either the spawn publishes first and the teardown's preflight
# covers it, or the teardown owns the set and the spawn refuses. Both directions
# fail closed.
fm_task_set_lock_path() {  # <state-dir>
  local state=$1
  [ -n "$state" ] || return 1
  case "$state" in *[$'\n\r\t']*) return 1 ;; esac
  printf '%s/.task-set.lock\n' "$state"
}

# The top-most firstmate home reachable from this one on THIS machine, used as
# the single anchor every local home agrees on for machine-local shared state.
#
# A local parent binding is followed upward. A remote parent binding terminates
# the walk at the current home, which is the correct answer rather than an
# error: the parent lives on another machine, so its filesystem can neither hold
# nor be observed by a lock taken here, and a remote-seeded home is itself the
# top of the local tree that fm_local_firstmate_state_dirs below enumerates
# (that walk already skips remote registry entries for the same reason).
# Refusing a remote binding instead made every operation anchored here fail
# closed inside a remote secondmate home and its local descendants.
#
# Everything else still fails closed: an unreadable or malformed binding, an
# unreachable local parent, a cycle, and a chain deeper than the bound.
fm_firstmate_root_home() {
  local home=${1:-$FM_HOME} marker parent seen="|" depth=0
  home=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P) || return 1
  while [ -e "$home/.fm-secondmate-parent" ] || [ -L "$home/.fm-secondmate-parent" ]; do
    marker="$home/.fm-secondmate-parent"
    if ! declare -F fm_secondmate_parent_record_parse >/dev/null 2>&1; then
      # shellcheck source=bin/fm-secondmate-parent-lib.sh
      . "$FM_WAKE_LIB_DIR/fm-secondmate-parent-lib.sh"
    fi
    fm_secondmate_parent_record_parse "$marker" || return 1
    case "$FM_SECONDMATE_PARENT_ROUTE" in
      local) ;;
      remote) break ;;
      *) return 1 ;;
    esac
    parent=$(CDPATH='' cd -- "$FM_SECONDMATE_PARENT_HOME" 2>/dev/null && pwd -P) || return 1
    case "$seen" in *"|$parent|"*) return 1 ;; esac
    seen="$seen$home|"
    home=$parent
    depth=$((depth + 1))
    [ "$depth" -le 64 ] || return 1
  done
  printf '%s\n' "$home"
}

# Every Firstmate state directory on THIS machine whose task records can share a
# machine-local resource with <first-state>: <first-state> itself, then the local
# root home and each local secondmate home registered below it, walked through
# every data/secondmates.md breadth-first. Remote registry entries are skipped,
# because their workers run on another machine.
#
# Sets FM_LOCAL_FIRSTMATE_STATES to that list, <first-state> first and without
# duplicates however each directory is spelled. Returns 1 with
# FM_LOCAL_FIRSTMATE_ERROR naming what could not be proved - an unresolvable
# root, an unsafe or malformed registry, or an unavailable registered local
# home - so a caller refuses rather than treating an unreadable home as one
# with no tasks. Requires bin/fm-secondmate-registry-lib.sh to be sourced first.
# shellcheck disable=SC2034 # FM_LOCAL_FIRSTMATE_ERROR is read by callers.
fm_local_firstmate_state_dirs() {  # <first-state>
  local first=$1 root home reg line child known existing i=0
  local -a homes
  FM_LOCAL_FIRSTMATE_STATES=("$first")
  FM_LOCAL_FIRSTMATE_ERROR=
  root=$(fm_firstmate_root_home "$FM_HOME") || {
    FM_LOCAL_FIRSTMATE_ERROR="cannot resolve the root Firstmate home"
    return 1
  }
  homes=("$root")
  while [ "$i" -lt "${#homes[@]}" ]; do
    home=${homes[$i]}
    i=$((i + 1))
    known=0
    for existing in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
      if [ "$existing" = "$home/state" ] || [ "$existing" -ef "$home/state" ]; then
        known=1
      fi
    done
    [ "$known" = 1 ] || FM_LOCAL_FIRSTMATE_STATES+=("$home/state")
    reg="$home/data/secondmates.md"
    [ ! -e "$reg" ] && [ ! -L "$reg" ] && continue
    [ -f "$reg" ] && [ ! -L "$reg" ] || {
      FM_LOCAL_FIRSTMATE_ERROR="local Firstmate registry is unsafe at $reg"
      return 1
    }
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "- "*)
          secondmate_registry_parse_line "$line" || {
            FM_LOCAL_FIRSTMATE_ERROR="malformed local Firstmate registry entry in $reg"
            return 1
          }
          [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
          child=$([ -d "$SECONDMATE_REGISTRY_HOME" ] &&
            CDPATH='' cd -- "$SECONDMATE_REGISTRY_HOME" 2>/dev/null && pwd -P) || {
            FM_LOCAL_FIRSTMATE_ERROR="registered local Firstmate home is unavailable: $SECONDMATE_REGISTRY_HOME"
            return 1
          }
          known=0
          for existing in "${homes[@]}"; do
            [ "$existing" != "$child" ] || known=1
          done
          [ "$known" = 1 ] || homes+=("$child")
          ;;
      esac
    done < "$reg"
  done
}

# The one lock serializing Treehouse slot allocation and return for a project,
# and project capacity admission (bin/fm-project-capacity-lib.sh), which a
# fresh spawn evaluates under it on every backend.
#
# It is anchored in the local root home's state directory so that every home on
# this machine that can reach the same pool - the root, and each secondmate home
# below it, including a remote-seeded home and its own local descendants -
# derives the identical path. Its identity is the project's resolved origin, so
# separate clones of one origin share a single lock; an origin-less local-only
# project falls back to its own worktree top instead of failing to resolve.
fm_treehouse_project_lock_path() {  # <project-dir>
  local project=$1 root origin identity hash top
  [ -d "$project" ] || return 1
  root=$(fm_firstmate_root_home "$FM_HOME") || return 1
  origin=$(git -C "$project" remote get-url origin 2>/dev/null || true)
  if [ -n "$origin" ]; then
    case "$origin" in
      /*) [ ! -d "$origin" ] || origin=$(CDPATH='' cd -- "$origin" 2>/dev/null && pwd -P) || return 1 ;;
      *://*|*:* ) ;;
      *) [ ! -d "$project/$origin" ] || origin=$(CDPATH='' cd -- "$project/$origin" 2>/dev/null && pwd -P) || return 1 ;;
    esac
    identity=$origin
  else
    top=$(git -C "$project" rev-parse --show-toplevel 2>/dev/null) || return 1
    top=$(CDPATH='' cd -- "$top" 2>/dev/null && pwd -P) || return 1
    identity=$top
  fi
  hash=$(printf '%s' "$identity" | git hash-object --stdin 2>/dev/null) || return 1
  [ -d "$root/state" ] || return 1
  printf '%s/.treehouse-project-%s.lock\n' "$root/state" "$hash"
}

# A Treehouse slot has the managed pool's fixed <pool>/<slot>/<repo> layout.
# Require both its pool state and the same Git common directory as the recorded
# project; an ordinary linked worktree is not evidence that Treehouse owns it.
fm_treehouse_pool_slot() {  # <project-dir> <worktree>
  local project=$1 worktree=$2 slot pool state project_common slot_common
  [ -d "$project" ] && [ -d "$worktree" ] || return 1
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  pool=$(dirname "$(dirname "$slot")")
  state="$pool/treehouse-state.json"
  [ -f "$state" ] && [ ! -L "$state" ] || return 1
  project_common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  slot_common=$(git -C "$slot" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  project_common=$(CDPATH='' cd -- "$project_common" 2>/dev/null && pwd -P) || return 1
  slot_common=$(CDPATH='' cd -- "$slot_common" 2>/dev/null && pwd -P) || return 1
  [ "$project_common" = "$slot_common" ]
}

# Slot-owner claim: which task a Treehouse pool slot currently belongs to.
#
# Treehouse can record ownership durably: `treehouse get --lease --lease-holder`
# reserves a slot under a label until `treehouse return --if-lease-holder`
# releases it, and Firstmate uses exactly that for secondmate homes
# (bin/fm-home-seed.sh). Herdr crewmate spawns take that path too; the other
# crewmate spawns acquire their slot through the interactive pane-driven
# `treehouse get`, whose state
# entry is a live process lease (owner_pid plus owner_started_at, and `treehouse
# status` reports in-use from the processes actually running under the path).
# That answers "is anything running here", never "which task owns this", and it
# is released by the very event that makes a task record stale - the worker
# exiting - so a slot whose lease has lapsed reads identical whether it is still
# this task's or has since been handed to another one. Firstmate therefore keeps
# its own claim on top: one file naming the task that took the slot, written by
# bin/fm-spawn.sh under the same project lock that allocates the slot and
# released by bin/fm-teardown.sh when the slot goes back to the pool. Moving
# the remaining crewmate spawns onto the durable lease is separate follow-up work.
#
# The claim identifies a task even after a process lease expires. AGY's durable
# lease prevents slot reuse across endpoint close, but does not replace this
# claim: relaunch must also reject a checkout claimed by another task or home.
# The claim lives at <pool>/<slot>/.fm-slot-owner - a sibling of the repo
# checkout rather than a file inside it - so claiming a slot can never dirty the
# copy teardown's landed-work checks inspect, and a returned slot carries no
# untracked leftover from it.
fm_treehouse_slot_owner_marker() {  # <worktree>
  local worktree=$1 slot
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  printf '%s/.fm-slot-owner\n' "$(dirname "$slot")"
}

# Claim a pool slot for a task, replacing whatever the previous holder left.
# The rename is atomic, so a reader either sees the old claim or the new one.
fm_treehouse_slot_owner_claim() {  # <worktree> <task-id> <home>
  local worktree=$1 id=$2 home=$3 marker tmp
  [ -n "$id" ] || return 1
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 1
  # Only a plain claim file may be replaced: renaming onto a directory would
  # move the new claim inside it and leave the slot reading as unclaimable.
  if { [ -e "$marker" ] || [ -L "$marker" ]; } \
     && { [ ! -f "$marker" ] || [ -L "$marker" ]; }; then
    return 1
  fi
  tmp="$marker.tmp.${BASHPID:-$$}"
  rm -f "$tmp" || return 1
  {
    printf 'task=%s\n' "$id"
    printf 'home=%s\n' "$home"
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$marker" 2>/dev/null || { rm -f "$tmp"; return 1; }
}

# Read the claim on a pool slot and compare it with a task id.
# Sets FM_TREEHOUSE_SLOT_OWNER to one of:
#   mine   - the claim names this task
#   other  - the claim names a different task, so the slot was reassigned
#   absent - no claim: the slot was taken before claims existed, or returned since
#   unsafe - a claim file exists but cannot be read as a claim
# FM_TREEHOUSE_SLOT_OWNER_ID and FM_TREEHOUSE_SLOT_OWNER_HOME carry the recorded
# claimant as evidence. The home is reported, never matched: a home that moved
# must not turn a task's own slot into a refusal.
fm_treehouse_slot_owner_state() {  # <worktree> <task-id>
  local worktree=$1 id=$2 marker line owner_id='' owner_home=''
  FM_TREEHOUSE_SLOT_OWNER=unsafe
  FM_TREEHOUSE_SLOT_OWNER_ID=
  FM_TREEHOUSE_SLOT_OWNER_HOME=
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  if [ ! -e "$marker" ] && [ ! -L "$marker" ]; then
    FM_TREEHOUSE_SLOT_OWNER=absent
    return 0
  fi
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      task=*) owner_id=${line#task=} ;;
      home=*) owner_home=${line#home=} ;;
    esac
  done < "$marker" || return 0
  [ -n "$owner_id" ] || return 0
  # shellcheck disable=SC2034 # Output globals, read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_ID=$owner_id
  # shellcheck disable=SC2034 # Output globals, read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_HOME=$owner_home
  if [ "$owner_id" = "$id" ]; then
    FM_TREEHOUSE_SLOT_OWNER=mine
  else
    FM_TREEHOUSE_SLOT_OWNER=other
  fi
}

# Drop a task's own claim once its slot is back in the pool. Never removes
# another task's claim, so a misdirected release cannot strip the evidence that
# protects the slot's real owner.
fm_treehouse_slot_owner_release() {  # <worktree> <task-id>
  local worktree=$1 id=$2 marker
  fm_treehouse_slot_owner_state "$worktree" "$id"
  [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || return 0
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  rm -f "$marker" 2>/dev/null || true
}

fm_treehouse_slot_require_owner() {
  local worktree=$1 id=$2
  fm_treehouse_slot_owner_state "$worktree" "$id"
  [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] && return 0
  echo "error: task $id cannot reclaim pool slot $worktree: ownership=$FM_TREEHOUSE_SLOT_OWNER claimant=${FM_TREEHOUSE_SLOT_OWNER_ID:-none}; refusing to touch another task's checkout" >&2
  return 1
}

fm_treehouse_require_agy_custody() {
  local capability custody_command flag help
  for capability in get:lease get:lease-holder lease:lease-holder status:json return:if-lease-holder; do
    custody_command=${capability%%:*}
    flag=${capability#*:}
    if ! help=$(treehouse "$custody_command" --help 2>/dev/null) ||
      ! printf '%s\n' "$help" | grep -Eq "(^|[[:space:],])--$flag([=[:space:],]|$)"; then
      echo "error: AGY custody requires 'treehouse $custody_command --$flag'; installed Treehouse does not advertise this capability" >&2
      return 1
    fi
  done
}

fm_treehouse_slot_reserve() {
  local project=$1 worktree=$2 id=$3 slot reserved lease_state
  fm_treehouse_slot_require_owner "$worktree" "$id" || return 1
  slot=$(CDPATH='' cd -- "$worktree" && pwd -P) || return 1
  lease_state=$(set -o pipefail
    cd "$project" && treehouse status --json | node -e '
    const fs = require("node:fs");
    const [path, holder] = process.argv.slice(1);
    const rows = JSON.parse(fs.readFileSync(0, "utf8"));
    const matches = rows.filter(row => fs.existsSync(row.path) && fs.realpathSync(row.path) === path);
    if (matches.length !== 1) throw new Error("recorded checkout is not uniquely present in the configured Treehouse pool");
    const row = matches[0];
    if (row.lease_id && row.lease_holder === holder) console.log("owned");
    else if (!row.lease_id && !row.lease_holder) console.log("unleased");
    else throw new Error("recorded checkout carries a different Treehouse lease holder");
  ' "$slot" "$id") || return 1
  [ "$lease_state" != owned ] || return 0
  slot=$(basename "${slot%/*}")
  reserved=$(cd "$project" && treehouse lease "$slot" --lease-holder "$id") || return 1
  [ "$reserved" -ef "$worktree" ]
}

fm_failure_episode_reset() {
  local state=$1 mode=${2:-acquire} lock current pid acquired=0 path
  lock="$state/.turnend-claude-blocks.lock"
  case "$mode" in
    acquire)
      fm_lock_try_acquire "$lock" || return 1
      acquired=1
      ;;
    held)
      fm_current_pid current || return 1
      pid=$(cat "$lock/pid" 2>/dev/null || true)
      [ "$pid" = "$current" ] || return 1
      ;;
    *) return 1 ;;
  esac
  for path in \
    "$state/.turnend-claude-blocks" \
    "$state/.claude-autoarm-failure-notified" \
    "$state/.claude-autoarm-failure-alarmed"
  do
    if [ -d "$path" ] && [ ! -L "$path" ]; then
      [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
      return 1
    fi
  done
  if ! rm -f \
    "$state/.turnend-claude-blocks" \
    "$state/.claude-autoarm-failure-notified" \
    "$state/.claude-autoarm-failure-alarmed" \
    2>/dev/null; then
    [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
    return 1
  fi
  [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
  return 0
}

# --- Claude Stop auto-arm generation claims -----------------------------------
# Both Stop-event participants (bin/fm-claude-stop-autoarm.sh and
# bin/fm-turnend-guard.sh --claude) coordinate through the epoch ledger
# state/.claude-autoarm-epoch, whose monotonic epoch sequence IS the claim
# generation. This is an optimistic, generation-based single-flight design:
#
#   - The CURRENT claim is the ledger's latest entry: line 1 begins with the
#     "epoch=N owner_pid=P outcome=O updated_at=T" record. A "rewake" outcome
#     also records "session_pid=S recovery_generation=G", binding that
#     handling turn to its live session-lock owner and watcher recovery episode.
#     A same-session re-anchor of state/.lock moves S with lock line 1
#     (fm_autoarm_rekey_session).
#     Line 2 is the claiming process's pid-identity, the same identity every other
#     supervision lock in this repo records (fm_pid_identity above). The
#     identity is MANDATORY: a claimant that cannot record it does not claim
#     (continuity falls to the synchronous guard), and the identity is read
#     from the ledger entry alone - never substituted from any lock - so a
#     reused pid can never authenticate someone else's stale entry. Line 3 of an
#     arming entry that recorded owner_session_id is the session-lock identity
#     of the holder the claim was taken under, read by the session-lock bridge
#     when the holder is a tagged Windows pid.
#   - A claim is OPEN (fm_autoarm_claim_open) while its outcome is "arming",
#     its owner pid is alive, its recorded identity successfully recomputes
#     and matches that pid, its owner is still REACHABLE by its session -
#     either it DESCENDS from the numeric session-lock pid (state/.lock line 1)
#     or, for a tagged Windows session-lock pid that is outside the local
#     process table, its recorded owner_session_id matches the trusted session
#     id beside that lock (state/.lock-session) WHILE the recorded pid-identity
#     of the lock holder it claimed under (entry line 3) still recomputes from
#     the lock's current holder pid. A missing or malformed lock means no
#     session can receive a rewake. The id signal is the second one
#     the claiming hook's own admission accepts (fm_session_lock_owned_by_self),
#     so a background session whose bridge is recycled mid-cycle keeps its live
#     claim; pinning it to the recorded lock-holder identity is what keeps a
#     resumed session - same conversation id, new process - from reading its own
#     dead predecessor's orphan as open, even when that new process reuses the
#     dead holder's pid number - and it is not STUCK - stuck meaning both the
#     ledger entry and the watcher beacon (state/.last-watcher-beat) are older
#     than the guard grace, which proves the owner hung mid-arm with nothing
#     supervising (every legitimate arming phase with no watcher is bounded in
#     seconds, while a healthy hours-long cycle keeps the beacon beating).
#     A fresh beacon alone does not keep a claim open, because the watchdog's
#     managed-hold watcher beats forever: an arming entry at least
#     FM_AUTOARM_HOOK_TIMEOUT seconds old (default 28800, the Stop hook's
#     registered timeout, past which the harness no longer delivers its exit 2)
#     is closed, and so is an entry older than state/.context-epoch, which the
#     completed lock owner writes at each compact or clear session open
#     (bin/fm-sessionstart-run.sh). The next Stop then takes the next generation
#     and the parked owner goes silent when its arm returns.
#     The reachability test is what makes a claim deliverable: a hook whose
#     session exited mid-cycle stays alive, reparented to init, with no parent
#     to receive its exit 2, so deferring to it leaves the home deaf until a
#     captain turn (tests/fm-claude-stop-autoarm.test.sh,
#     test_orphaned_claim_from_dead_session_is_superseded_by_replacement). Such
#     an orphan fails both signals: it no longer descends from the replacement's
#     lock pid, and its recorded lock-holder identity is the dead session's,
#     whichever id the sidecar carries after lock recovery. An entry written by
#     a build before these fields existed records neither and falls back to the
#     descent signal alone.
#   - Every firing DEFERS (exits 0) to an open claim; anything else - a
#     terminal outcome, a dead or identity-mismatched owner, a stuck owner, an
#     identityless entry, or no claim at all - lets the next firing take
#     generation N+1 (fm_autoarm_claim_next). Taking a newer generation IS the
#     reclaim: a steady-state predecessor is never signalled or revoked.
#   - NO mutex is ever held across a blocking step. The owner lock
#     state/.claude-autoarm.lock survives only as a micro-mutex serializing
#     individual ledger reads-then-writes (a few non-blocking file
#     operations); a holder that dies inside the hold is reclaimed by
#     fm_lock_try_acquire's ordinary dead-owner steal.
#   - A superseded owner goes COMPLETELY silent - cleanup only. Ownership is
#     re-verified before every side effect: each arm invocation, each
#     episode-state mutation, each ledger write, and each continuation.
#   - The irrevocable commit point of a translation is the EXIT STATUS: the
#     harness delivers the collected stderr banner only on exit 2 and discards
#     it on exit 0. Markerless outcomes commit with the owned terminal ledger
#     write. The once-per-episode failure notice commits only when its marker is
#     created after the winning "failed" write in the same owned critical
#     section. A superseded generation or failed required-marker creation is
#     refused and exits 0 silently even after printing; a later generation
#     supersedes the terminal entry and retries the notice.
#
# This structurally removes the failure classes the lock-held-across-arm
# design produced: a hung owner deferring every later firing forever (observed
# 2026-08-26: a hook hung mid-arm with its ledger frozen at "arming" kept the
# watcher from ever being auto-re-armed again; and 2026-08-14: a finished
# claim whose leftover lock silenced both participants for 40 beacon-less
# minutes), a reclaim mutex held across a blocking banner write recreating the
# same unreclaimable-live-owner shape, and a reclaimed-but-alive owner racing
# its replacement to translate one close twice.
#
# Two bounded residuals are ACCEPTED INTENT, because closing them absolutely
# would require a mutex held across output or steady-state revocation, both
# deliberately rejected: (1) an owner that dies between its owned terminal
# write and its own process exit leaves a committed outcome whose banner was
# never delivered (process-death territory; the durable wake queue retains the
# underlying event), and (2) a hung old-build owner that resumes during the
# one legacy upgrade window may add one duplicate continuation. Each residual
# costs at most one extra exit-2 continuation turn absorbed by the durable
# idempotent wake queue. A claim misread as stuck in a pathological race
# (e.g. a beacon read right at system wake) likewise yields at most one extra
# arm that the watcher singleton dedupes, while the superseded owner still
# goes silent.
#
# fm_autoarm_claim_abandoned / fm_autoarm_release_abandoned below survive as
# the LEGACY shim for a lock-holding claim from a pre-generation build (the
# lock carries a role file only in that legacy shape, and in the guard's own
# short terminal-check hold): a live legacy owner still defers per the legacy
# proof, and a proven-abandoned one is reclaimed once through the steal mutex
# - with an identity-verified live owner retired via TERM first, because old
# code cannot re-check generations - so an upgrade mid-session can neither
# double-arm nor deadlock behind a hung legacy hook.
_fm_autoarm_epoch_field() {  # <epoch-file> <field>
  local file=$1 field=$2 tok
  local -a toks=()
  [ -r "$file" ] || return 1
  # 2> before <: a failed input redirection reports through whatever stderr is
  # current when it runs, so the suppression has to be established first.
  IFS=' ' read -r -a toks 2>/dev/null < "$file" || return 1
  for tok in ${toks[@]+"${toks[@]}"}; do
    case "$tok" in
      "$field="?*) printf '%s\n' "${tok#*=}"; return 0 ;;
    esac
  done
  return 1
}

# Parse the current ledger claim. Sets FM_AUTOARM_GEN, FM_AUTOARM_OWNER,
# FM_AUTOARM_OUTCOME, FM_AUTOARM_SESSION, FM_AUTOARM_RECOVERY,
# FM_AUTOARM_OWNER_SESSION_ID, FM_AUTOARM_OWNER_LOCK_IDENTITY (line 3 of the
# entry: the session-lock identity of the holder as the claim was taken), and
# FM_AUTOARM_IDENTITY (line 2 of the entry, and ONLY
# line 2 - identity is never substituted from a lock, so a transient
# micro-mutex hold or a reused pid can never authenticate a stale entry).
fm_autoarm_ledger_read() {  # <state-dir>
  local state=$1 epoch
  epoch="$state/.claude-autoarm-epoch"
  FM_AUTOARM_GEN=
  FM_AUTOARM_OWNER=
  FM_AUTOARM_OUTCOME=
  FM_AUTOARM_SESSION=
  FM_AUTOARM_RECOVERY=
  FM_AUTOARM_OWNER_SESSION_ID=
  FM_AUTOARM_OWNER_LOCK_IDENTITY=
  FM_AUTOARM_IDENTITY=
  FM_AUTOARM_GEN=$(_fm_autoarm_epoch_field "$epoch" epoch) || return 1
  FM_AUTOARM_OWNER=$(_fm_autoarm_epoch_field "$epoch" owner_pid) || return 1
  FM_AUTOARM_OUTCOME=$(_fm_autoarm_epoch_field "$epoch" outcome) || return 1
  FM_AUTOARM_SESSION=$(_fm_autoarm_epoch_field "$epoch" session_pid 2>/dev/null || true)
  FM_AUTOARM_RECOVERY=$(_fm_autoarm_epoch_field "$epoch" recovery_generation 2>/dev/null || true)
  FM_AUTOARM_OWNER_SESSION_ID=$(_fm_autoarm_epoch_field "$epoch" owner_session_id 2>/dev/null || true)
  case "$FM_AUTOARM_GEN" in
    ''|*[!0-9]*) return 1 ;;
  esac
  FM_AUTOARM_IDENTITY=$(sed -n '2p' "$epoch" 2>/dev/null || true)
  FM_AUTOARM_OWNER_LOCK_IDENTITY=$(sed -n '3p' "$epoch" 2>/dev/null || true)
  return 0
}

# True when <ancestor> is <pid> itself or appears in <pid>'s parent chain,
# walking at most 16 hops up toward init.
fm_pid_descends_from() {  # <pid> <ancestor>
  local pid=$1 ancestor=$2
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    [ "$pid" = "$ancestor" ] && return 0
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$pid" -ge 1 ] || return 1
  done
  return 1
}

# True while the CURRENT ledger claim is open and healthy - the defer predicate
# both Stop participants use. The generation-claim contract above owns the full
# predicate and its reachability and stuck proofs. fm_path_age reports an
# absent beacon as ancient, which is exactly right: arming for a full grace
# window without producing a first beat is the same hang. An identityless
# entry is never open: real generation claims always record identity, a legacy
# build's entry gets its deference from its held role-carrying lock through
# the legacy shim, and anything else must not defer.
fm_autoarm_claim_open() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} epoch current lock_pid lock_identity recorded
  local hook_timeout epoch_age
  epoch="$state/.claude-autoarm-epoch"
  case "$grace" in
    ''|*[!0-9]*|0) grace=300 ;;
  esac
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_OUTCOME" = arming ] || return 1
  fm_pid_alive "$FM_AUTOARM_OWNER" || return 1
  [ -n "$FM_AUTOARM_IDENTITY" ] || return 1
  current=$(fm_pid_identity "$FM_AUTOARM_OWNER" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  [ "$current" = "$FM_AUTOARM_IDENTITY" ] || return 1
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  _fm_wake_require_session_lock
  fm_session_pid_valid "$lock_pid" || return 1
  if ! fm_pid_descends_from "$FM_AUTOARM_OWNER" "$lock_pid"; then
    [ -n "$FM_AUTOARM_OWNER_SESSION_ID" ] || return 1
    [ -n "$FM_AUTOARM_OWNER_LOCK_IDENTITY" ] || return 1
    lock_identity=$(fm_session_pid_identity "$lock_pid" 2>/dev/null) || return 1
    [ "$lock_identity" = "$FM_AUTOARM_OWNER_LOCK_IDENTITY" ] || return 1
    recorded=$(fm_session_lock_recorded_session_id "$state" 2>/dev/null || true)
    [ -n "$recorded" ] && [ "$recorded" = "$FM_AUTOARM_OWNER_SESSION_ID" ] || return 1
  fi
  # Hook-timeout and context-epoch bounds: see the generation-claim contract above.
  hook_timeout=${FM_AUTOARM_HOOK_TIMEOUT:-28800}
  case "$hook_timeout" in
    ''|*[!0-9]*|0) hook_timeout=28800 ;;
  esac
  epoch_age=$(fm_path_age "$epoch")
  [ "$epoch_age" -lt "$hook_timeout" ] || return 1
  if [ -e "$state/.context-epoch" ] && [ "$(fm_path_age "$state/.context-epoch")" -lt "$epoch_age" ]; then
    return 1
  fi
  if [ "$epoch_age" -ge "$grace" ] \
    && [ "$(fm_path_age "$state/.last-watcher-beat")" -ge "$grace" ]; then
    return 1
  fi
  return 0
}

# True when a stale mid-turn beacon is explained by a healthy Claude Stop
# auto-arm generation, so the pull guard must not cry supervision-off.
# The watcher runs only between turns; turn-end re-arms.
#
# Healthy means outcome=rewake with no exhausted-failure marker, bound to the
# current session-lock pid and current watcher recovery generation. The rewake
# ledger must also be at least as new as the last watcher beacon: a later beacon
# proves another between-turns watcher cycle has begun, so the rewake belongs to
# an earlier handling turn.
#
# A missing generation, a failed or exhausted episode, an open arming claim, a
# changed or dead session lock, a moved recovery generation, or an absent/later
# beacon all fail it, so a genuine lapse stays loud. Cursor autoarm homes have no
# Claude epoch ledger and fail this, keeping their existing fresh-beacon-only
# pull-guard contract. The rewake and beacon may both be older than grace: a
# legitimate handling turn can outrun grace, which is the false alarm this
# exists to stop.
fm_autoarm_midturn_healthy() {  # <state-dir> [grace]
  local state=$1 lock_pid recovery epoch_mtime beacon_mtime
  [ -e "$state/.claude-autoarm-failure-notified" ] && return 1
  [ -e "$state/.claude-autoarm-failure-alarmed" ] && return 1
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_OUTCOME" = rewake ] || return 1
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  [ -n "$FM_AUTOARM_SESSION" ] && [ "$FM_AUTOARM_SESSION" = "$lock_pid" ] || return 1
  _fm_wake_require_session_lock
  fm_session_pid_alive "$lock_pid" || return 1
  fm_recovery_marker_read "$state/.watcher-down" || return 1
  recovery=${FM_RECOVERY_MARKER_TOKEN##*:}
  [ -n "$FM_AUTOARM_RECOVERY" ] && [ "$FM_AUTOARM_RECOVERY" = "$recovery" ] || return 1
  epoch_mtime=$(fm_path_mtime "$state/.claude-autoarm-epoch") || return 1
  beacon_mtime=$(fm_path_mtime "$state/.last-watcher-beat") || return 1
  [ "$epoch_mtime" -ge "$beacon_mtime" ]
}

# Match an interrupted episode to the current lock's process identity AND
# recorded session id. A changed anchor is still the same session only when
# the existing trusted-session ownership proof verifies that recorded id.
fm_autoarm_session_matches() {  # <state-dir> <identity> [recorded-session-id]
  local state=$1 identity=$2 session_id=${3:-} lock_pid current recorded
  [ -n "$identity" ] || return 1
  _fm_wake_require_session_lock
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  current=$(fm_session_pid_identity "$lock_pid" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  recorded=$(fm_session_lock_recorded_session_id "$state" 2>/dev/null || true)
  [ "$session_id" = "$recorded" ] || return 1
  [ "$identity" = "$current" ] && return 0
  [ -n "$session_id" ] && fm_session_lock_same_session "$state"
}

# Atomically publish this process as the owner of generation N+1, under one
# short micro-mutex hold. Returns 0 with FM_AUTOARM_MY_GEN set on success, 2
# when a competing claimant won the race (the ledger holds an open claim), and
# 1 when the micro-mutex is contended, the mandatory identity cannot be
# computed, or the write failed.
fm_autoarm_claim_next() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} lock epoch pid gen identity session_id lock_pid lock_identity tmp
  _fm_wake_ensure_state_dir "$state" || return 1
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  FM_AUTOARM_MY_GEN=
  # Resolve the pid into a variable FIRST: expanding ${BASHPID:-$$} inside a
  # command substitution would resolve it in that subshell, recording the
  # identity of a process that exits immediately.
  pid=${BASHPID:-$$}
  identity=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$identity" ] || return 1
  _fm_wake_require_session_lock
  session_id=$(fm_session_lock_trusted_session_id 2>/dev/null || true)
  case "$session_id" in
    *[![:alnum:]_.-]*) session_id= ;;
  esac
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  lock_identity=$(fm_session_pid_identity "$lock_pid" 2>/dev/null || true)
  [ -n "$lock_identity" ] || session_id=
  fm_lock_try_acquire "$lock" || return 1
  if fm_autoarm_claim_open "$state" "$grace"; then
    fm_lock_release "$lock"
    return 2
  fi
  # Only interrupted hooks bind their notice to a session. A new lock holder
  # retires that episode before its first claim, so a teardown cannot consume
  # the replacement's real failure notice. Empty legacy markers stay unchanged.
  interrupted_identity=$(sed -n 's/^session_identity=//p' "$state/.claude-autoarm-failure-notified" 2>/dev/null || true)
  interrupted_session=$(sed -n 's/^session_id=//p' "$state/.claude-autoarm-failure-notified" 2>/dev/null || true)
  if [ -n "$interrupted_identity" ] && [ -n "$lock_identity" ] \
    && ! fm_autoarm_session_matches "$state" "$interrupted_identity" "$interrupted_session"; then
    if ! fm_failure_episode_reset "$state"; then
      fm_lock_release "$lock"
      return 1
    fi
  fi
  gen=$(_fm_autoarm_epoch_field "$epoch" epoch 2>/dev/null || true)
  case "$gen" in
    ''|*[!0-9]*) gen=0 ;;
  esac
  gen=$((gen + 1))
  tmp="$epoch.tmp.$pid"
  if ! {
      printf 'epoch=%s owner_pid=%s outcome=arming updated_at=%s' \
        "$gen" "$pid" "$(date +%s)"
      [ -z "$session_id" ] || printf ' owner_session_id=%s' "$session_id"
      printf '\n%s\n' "$identity"
      [ -z "$session_id" ] || printf '%s\n' "$lock_identity"
    } > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$epoch" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
  # shellcheck disable=SC2034 # Read by callers after the claim succeeds.
  FM_AUTOARM_MY_GEN=$gen
  return 0
}

# Write a new outcome for a generation this process still owns, re-verified
# under the micro-mutex so a superseded owner can never clobber a newer claim.
# With a fourth argument, create that marker after the ledger rename in the same
# owned critical section (the once-per-episode failure notice). A marker failure
# refuses the commit even though its terminal ledger entry remains; marker-first
# ordering could permanently suppress a notice whose ledger write never won.
# The optional interrupted-session identity and recorded id are checked under
# the hold and written into the marker, allowing claim_next to retire it when
# another session takes the lock without resetting a verified same-session move.
# Returns 0 committed, 2 refused (superseded or required-marker failure), and 1
# unable (bounded contention or ledger-write failure).
fm_autoarm_write_owned() {  # <state-dir> <gen> <outcome> [marker-file] [session-pid] [recovery-generation] [interrupted-session-identity] [interrupted-session-id]
  local state=$1 gen=$2 outcome=$3 marker=${4:-} session=${5:-} recovery=${6:-} marker_identity=${7:-} marker_session=${8:-} lock i rc
  lock="$state/.claude-autoarm.lock"
  i=0
  while ! fm_lock_try_acquire "$lock"; do
    [ "$i" -lt 20 ] || return 1
    sleep 0.02
    i=$((i + 1))
  done
  _fm_autoarm_write_owned_locked "$state" "$gen" "$outcome" "$marker" "$session" "$recovery" "$marker_identity" "$marker_session"
  rc=$?
  fm_lock_release "$lock"
  return "$rc"
}

# The held-lock core of fm_autoarm_write_owned: the caller owns the owner lock
# (<state>/.claude-autoarm.lock) for this process, so the generation check,
# ledger write and marker create share one owned critical section with
# whatever the caller already serialized. Returns 0 on commit, 1 on a failed
# write, 2 on refusal (superseded generation or failed required marker).
_fm_autoarm_write_owned_locked() {  # <state-dir> <gen> <outcome> [marker-file] [session-pid] [recovery-generation] [interrupted-session-identity] [interrupted-session-id]
  local state=$1 gen=$2 outcome=$3 marker=${4:-} session=${5:-} recovery=${6:-} marker_identity=${7:-} marker_session=${8:-} epoch pid identity tmp marker_content
  epoch="$state/.claude-autoarm-epoch"
  pid=${BASHPID:-$$}
  if ! fm_autoarm_ledger_read "$state" \
    || [ "$FM_AUTOARM_GEN" != "$gen" ] || [ "$FM_AUTOARM_OWNER" != "$pid" ]; then
    return 2
  fi
  identity=$FM_AUTOARM_IDENTITY
  if [ -n "$marker_identity" ] && ! fm_autoarm_session_matches "$state" "$marker_identity" "$marker_session"; then
    return 2
  fi
  tmp="$epoch.tmp.$pid"
  if ! {
      printf 'epoch=%s owner_pid=%s outcome=%s updated_at=%s' \
        "$gen" "$pid" "$outcome" "$(date +%s)"
      [ -z "$session" ] || printf ' session_pid=%s' "$session"
      [ -z "$recovery" ] || printf ' recovery_generation=%s' "$recovery"
      printf '\n'
      [ -z "$identity" ] || printf '%s\n' "$identity"
    } > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$epoch" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  marker_content=
  [ -z "$marker_identity" ] || printf -v marker_content 'session_identity=%s\nsession_id=%s\n' "$marker_identity" "$marker_session"
  [ -z "$marker" ] || printf '%s' "$marker_content" > "$marker" 2>/dev/null || return 2
  return 0
}

# Lockless pre-side-effect ownership check: true while the ledger still names
# <gen> owned by this process. A superseded owner must go silent instead of
# arming, mutating shared state, or emitting.
fm_autoarm_still_owner() {  # <state-dir> <gen>
  local state=$1 gen=$2 pid
  pid=${BASHPID:-$$}
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_GEN" = "$gen" ] && [ "$FM_AUTOARM_OWNER" = "$pid" ]
}

fm_autoarm_reset_owned() {  # <state-dir> <gen>
  local state=$1 gen=$2 lock pid
  lock="$state/.claude-autoarm.lock"
  pid=${BASHPID:-$$}
  fm_lock_try_acquire "$lock" || return 2
  if ! fm_autoarm_ledger_read "$state" \
    || [ "$FM_AUTOARM_GEN" != "$gen" ] || [ "$FM_AUTOARM_OWNER" != "$pid" ]; then
    fm_lock_release "$lock"
    return 2
  fi
  if ! fm_failure_episode_reset "$state"; then
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
  return 0
}

# Move the current entry's session_pid from <old-pid> to <new-pid> when
# bin/fm-lock.sh re-anchors a live lock line 1 within the same session, so a
# rewake stays bound to the session-lock owner fm_autoarm_midturn_healthy
# reads. Every other field, the identity line, and the ledger mtime are kept,
# so neither the rewake-versus-beacon order nor the stuck proof's age moves.
# The caller holds state/.claude-autoarm.lock. Returns 0 when the entry records
# another session_pid or none, and 1 when the rewrite failed.
fm_autoarm_rekey_session() {  # <state-dir> <old-pid> <new-pid>
  local state=$1 old=$2 new=$3 epoch tok line='' tmp
  local -a toks=()
  epoch="$state/.claude-autoarm-epoch"
  [ "$(_fm_autoarm_epoch_field "$epoch" session_pid 2>/dev/null)" = "$old" ] || return 0
  IFS=' ' read -r -a toks 2>/dev/null < "$epoch" || return 1
  for tok in ${toks[@]+"${toks[@]}"}; do
    [ "$tok" != "session_pid=$old" ] || tok="session_pid=$new"
    line="${line:+$line }$tok"
  done
  tmp="$epoch.tmp.${BASHPID:-$$}"
  if { printf '%s\n' "$line" && sed '1d' "$epoch"; } > "$tmp" 2>/dev/null \
    && touch -r "$epoch" "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$epoch" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# LEGACY shim (see the contract comment above): the abandonment proof for a
# lock-holding claim from a pre-generation build, recognizable by the role
# file only such claims and the guard's short terminal-check hold publish.
# A live legacy owner defers per this proof; a finished, identity-mismatched,
# or stuck one is abandoned:
#
#   1. the owner lock exists and carries the auto-arm role,
#   2. its recorded pid is numeric,
#   3. a recorded pid-identity that no longer matches the live pid is
#      abandonment on its own (pid reuse after a group kill), and otherwise
#   4. the ledger's owner_pid is exactly that pid and its outcome is present
#      and either is not "arming", or is "arming" while both the ledger entry
#      and the watcher beacon are older than the guard grace (the same stuck
#      proof as fm_autoarm_claim_open).
fm_autoarm_claim_abandoned() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} epoch lock role pid owner outcome recorded current
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  case "$grace" in
    ''|*[!0-9]*|0) grace=300 ;;
  esac
  [ -e "$lock" ] || [ -L "$lock" ] || return 1
  role=$(fm_lock_role "$lock")
  [ "$role" = autoarm ] || return 1
  pid=$(cat "$lock/pid" 2>/dev/null || true)
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  recorded=$(cat "$lock/pid-identity" 2>/dev/null || true)
  if [ -n "$recorded" ] && current=$(fm_pid_identity "$pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" != "$recorded" ]; then
    return 0
  fi
  owner=$(_fm_autoarm_epoch_field "$epoch" owner_pid) || return 1
  [ "$owner" = "$pid" ] || return 1
  outcome=$(_fm_autoarm_epoch_field "$epoch" outcome) || return 1
  case "$outcome" in
    '') return 1 ;;
    arming)
      [ "$(fm_path_age "$epoch")" -ge "$grace" ] || return 1
      [ "$(fm_path_age "$state/.last-watcher-beat")" -ge "$grace" ] || return 1
      return 0
      ;;
  esac
  return 0
}

# Remove a proven-abandoned legacy claim so the next claimant can arm. The
# proof is re-verified while holding the lock's steal mutex, the same
# serialization fm_lock_try_acquire uses for stale-owner reclaim: while it is
# held no other process can publish the primary lock, so the window between
# proving abandonment and removing the lock cannot swallow a genuine new
# claim.
#
# Old-build code cannot re-check generations, so a LIVE proven-abandoned
# legacy owner whose recorded identity is verified to match its pid is retired
# with TERM before the lock is removed: once the TERM is successfully queued
# the process can never resume normal execution (delivery precedes any further
# user code when it continues), so a short bounded wait for observed exit is a
# courtesy, not a requirement. A pid is never signalled without a verified
# matching identity; when the kill itself fails or the identity stops matching
# mid-procedure (pid reuse), the reclaim refuses. Missing identity evidence
# never blocks the reclaim of a proven-abandoned claim - it only disables the
# TERM and the ledger graft below, keeping the documented bounded
# upgrade-window residual instead of the deadlock.
fm_autoarm_release_abandoned() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} lock steal epoch lock_pid recorded current owner line1 tmp i
  lock="$state/.claude-autoarm.lock"
  steal="$lock.steal"
  epoch="$state/.claude-autoarm-epoch"
  fm_autoarm_claim_abandoned "$state" "$grace" || return 1
  fm_lock_try_acquire_steal_mutex "$steal" || return 1
  if ! fm_autoarm_claim_abandoned "$state" "$grace"; then
    fm_lock_release "$steal"
    return 1
  fi
  lock_pid=$(cat "$lock/pid" 2>/dev/null || true)
  recorded=$(cat "$lock/pid-identity" 2>/dev/null || true)
  if [ -n "$recorded" ] && fm_pid_alive "$lock_pid" \
    && current=$(fm_pid_identity "$lock_pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" = "$recorded" ]; then
    # A live pid still answering to the recorded identity IS the genuine
    # legacy owner (proven stuck or blocked after a terminal write): retire it
    # before removing its lock, because old-build code cannot re-check
    # generations. A pid the recorded identity does NOT verify - reused,
    # unverifiable, or never recorded - is NEVER signalled; those shapes are
    # reclaimed as-is, which is safe exactly because the recorded owner is
    # gone or was never provably this process.
    if ! kill -TERM "$lock_pid" 2>/dev/null; then
      fm_lock_release "$steal"
      return 1
    fi
    i=0
    while [ "$i" -lt 20 ] && fm_pid_alive "$lock_pid"; do
      sleep 0.05
      i=$((i + 1))
    done
  fi
  # Preserve the legacy lock's identity evidence in the ledger before the lock
  # disappears, keeping the ledger's original mtime so the stuck proof's age
  # window is not silently reopened. Best effort.
  if [ -n "$recorded" ] && [ -n "$lock_pid" ] \
    && owner=$(_fm_autoarm_epoch_field "$epoch" owner_pid 2>/dev/null) \
    && [ "$owner" = "$lock_pid" ] \
    && [ -z "$(sed -n '2p' "$epoch" 2>/dev/null)" ]; then
    line1=$(sed -n '1p' "$epoch" 2>/dev/null || true)
    tmp="$epoch.tmp.${BASHPID:-$$}"
    if [ -n "$line1" ] \
      && printf '%s\n%s\n' "$line1" "$recorded" > "$tmp" 2>/dev/null \
      && touch -r "$epoch" "$tmp" 2>/dev/null \
      && mv -f "$tmp" "$epoch" 2>/dev/null; then
      :
    fi
    rm -f "$tmp" 2>/dev/null || true
  fi
  fm_lock_remove_path "$lock" || true
  fm_lock_release "$steal"
  [ -e "$lock" ] || [ -L "$lock" ] || return 0
  return 1
}

fm_wake_clean_field() {
  LC_ALL=C tr '\t\r\n' '   '
}

# fm_wake_clean_field_into <out-var> <text>: what
# `$(printf '%s' <text> | fm_wake_clean_field)` assigns, without the pipeline:
# each tab, carriage return, and newline becomes one space.
fm_wake_clean_field_into() {
  local __fwcf_ws=$'\t\r\n'
  printf -v "$1" '%s' "${2//[$__fwcf_ws]/ }"
}

fm_wake_append() {
  local status=0
  _fm_wake_ensure_state_dir "$STATE" || return 1
  fm_wake_queue_lock_acquire || return $?
  fm_wake_append_locked "$@" || status=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

# fm_wake_append_guarded <predicate> <kind> <key> <payload> [predicate args...]
# Reject obsolete observations after publication lock waits. A rejection returns
# 3 before publishing recovery evidence or committing a queue sequence or row.
fm_wake_append_guarded() {
  local guard=$1 kind=$2 key=$3 payload=$4 status=0
  shift 4
  declare -F "$guard" >/dev/null || return 2
  _fm_wake_ensure_state_dir "$STATE" || return 1
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  fm_wake_append_locked "$kind" "$key" "$payload" "$guard" "$@" || status=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

# fm_wake_append_locked <kind> <key> <payload> [predicate [predicate args...]]
# Locked core of fm_wake_append: appends the wake row under an already-held
# FM_WAKE_QUEUE_LOCK. Callers that must commit another durable record atomically
# with the append (holding this lock excludes the drain's acknowledgement, which
# deletes consumed rows under the same lock) acquire the lock once, run this and
# their own write, then release.
fm_wake_append_locked() {
  local kind=$1 key=$2 payload=$3 clean_key clean_payload epoch seq seq_file status
  local recovery_marker guard=${4:-}
  shift 3
  [ -z "$guard" ] || shift
  case "$kind" in
    signal|stale|check|heartbeat|incident) ;;
    *) printf 'fm_wake_append: invalid wake kind: %s\n' "$kind" >&2; return 2 ;;
  esac
  _fm_wake_ensure_state_dir "$STATE" || return 1

  fm_wake_clean_field_into clean_key "$key"
  fm_wake_clean_field_into clean_payload "$payload"
  epoch=$(date +%s)
  seq_file="$STATE/.wake-queue.seq"
  recovery_marker="$STATE/.watcher-down"
  status=0

  _fm_recovery_marker_publish "$recovery_marker" downtime "" append "$guard" "$@" || status=$?
  if [ "$status" -eq 0 ]; then
    fm_read_file_into seq "$seq_file" || seq=0
    case "$seq" in
      ''|*[!0-9]*) seq=0 ;;
    esac
    # A lost or unreadable counter must not reuse a queued row's sequence: an
    # outstanding sequence-bound acknowledgement would consume the new row.
    # Compare and print the decimal text, never an awk number: awk floats lose
    # exactness and may format large values in scientific notation.
    seq=$(awk -F '\t' -v n="$seq" '
      function digits(v) { sub(/^0+/, "", v); return v }
      NF >= 5 && $2 ~ /^[0-9]+$/ {
        a = digits($2); b = digits(n)
        if (length(a) > length(b) || (length(a) == length(b) && ("" a) > ("" b))) n = $2
      }
      END { print n }
    ' "$FM_WAKE_QUEUE" 2>/dev/null || printf '%s\n' "$seq")
    seq=$((10#$seq + 1))
    printf '%s\n' "$seq" > "$seq_file" || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$epoch" "$seq" "$kind" "$clean_key" "$clean_payload" >> "$FM_WAKE_QUEUE" || status=$?
  fi
  if [ "$status" -ne 0 ]; then
    _fm_wake_append_recovery_restore_locked || true
  else
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fi
  return "$status"
}

# fm_wake_queued_keys <kind>
# Print the distinct keys currently queued for <kind>, oldest first. Read under
# the append lock so a concurrent append is never observed half-written. The
# durable queue stays the authority: a key appears here exactly while a record
# for it is queued and unacknowledged, and disappears only after post-handling
# acknowledgement consumes it.
fm_wake_queued_keys() {
  local kind=$1
  case "$kind" in
    signal|stale|check|heartbeat|incident) ;;
    *) printf 'fm_wake_queued_keys: invalid wake kind: %s\n' "$kind" >&2; return 2 ;;
  esac
  [ -d "$STATE" ] || return 0
  fm_wake_queue_lock_acquire || return $?
  fm_wake_queued_keys_locked "$kind"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

fm_wake_queued_keys_locked() {
  local kind=$1
  awk -F '\t' -v kind="$kind" 'NF >= 5 && $3 == kind && !seen[$4]++ { print $4 }' \
    "$FM_WAKE_QUEUE" 2>/dev/null || true
}

# fm_wake_queued_carries_locked: 0 iff an unacknowledged queued row of <kind>
# for exactly <key> carries <needle> in its payload. The payload-shaped twin of
# fm_wake_queued_keys_locked, for a publisher that must write one wake of a
# given shape at most once: the durable queue stays the authority, so a row
# matches only while the supervisor has not consumed it, and no separate
# duplicate ledger can drift from what was actually published.
# <kind> <key> <needle>
fm_wake_queued_carries_locked() {
  local kind=$1 key=$2 needle=$3
  [ -n "$needle" ] || return 1
  awk -F '\t' -v kind="$kind" -v key="$key" -v needle="$needle" \
    'NF >= 5 && $3 == kind && $4 == key && index($5, needle) { found = 1; exit }
     END { exit !found }' "$FM_WAKE_QUEUE" 2>/dev/null
}

fm_wake_secondmate_progress_marker_write() { # <task> <observed-at> <oldest-row-key>
  local task=$1 observed_at=$2 oldest_row_key=$3 marker tmp existing onset
  local old_at old_key old_rest
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$observed_at" in ''|*[!0-9]*) return 1 ;; esac
  case "$oldest_row_key" in ''|*[!0-9-]*) return 1 ;; esac
  _fm_wake_ensure_state_dir "$STATE" || return 1
  marker="$STATE/.secondmate-wake-progress-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  onset=$observed_at
  if [ -f "$marker" ]; then
    IFS= read -r existing < "$marker" || existing=
    old_at=${existing%%[[:space:]]*}
    old_rest=${existing#*[[:space:]]}
    old_key=${old_rest%%[[:space:]]*}
    if [ "$old_key" = "$oldest_row_key" ]; then
      case "$old_rest" in
        *[[:space:]]*)
          onset=${old_rest#*[[:space:]]}
          onset=${onset%%[[:space:]]*}
          ;;
        *) onset=$old_at ;;
      esac
      case "$onset" in ''|*[!0-9]*) onset=$old_at ;; esac
      case "$onset" in ''|*[!0-9]*) onset=$observed_at ;; esac
      [ "$onset" -le "$observed_at" ] || onset=$observed_at
    fi
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-progress.XXXXXX") || return 1
  if [ "$onset" = "$observed_at" ]; then
    printf '%s\t%s\n' "$observed_at" "$oldest_row_key" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  else
    printf '%s\t%s\t%s\n' "$observed_at" "$oldest_row_key" "$onset" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  fi
  if ! chmod 0600 "$tmp" || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_ring_marker_write() { # <task> <row-key>
  local task=$1 row_key=$2 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  _fm_wake_ensure_state_dir "$STATE" || return 1
  marker="$STATE/.secondmate-wake-ring-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-ring.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_stall_marker_write() { # <task> <row-key>
  local task=$1 row_key=$2 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  _fm_wake_ensure_state_dir "$STATE" || return 1
  marker="$STATE/.secondmate-wake-stall-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-stall.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_stall_receipt_write() { # <task> <row-key>
  local task=$1 row_key=$2 root task_dir receipt tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  _fm_wake_ensure_state_dir "$STATE" || return 1
  root="$STATE/.secondmate-wake-stall-receipts"
  task_dir="$root/$task"
  if [ -e "$root" ] || [ -L "$root" ]; then
    [ -d "$root" ] && [ ! -L "$root" ] || return 1
  else
    mkdir "$root" || return 1
    chmod 0700 "$root" || return 1
  fi
  if [ -e "$task_dir" ] || [ -L "$task_dir" ]; then
    [ -d "$task_dir" ] && [ ! -L "$task_dir" ] || return 1
  else
    mkdir "$task_dir" || return 1
    chmod 0700 "$task_dir" || return 1
  fi
  receipt="$task_dir/$row_key"
  [ "$(cat "$receipt" 2>/dev/null || true)" != "$row_key" ] || return 0
  tmp=$(mktemp "$task_dir/.receipt.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$receipt"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_commit_secondmate_stall_receipts_through() { # <cutoff> [<rows-file>]
  local cutoff=$1 rows=${2:-} key seq rest epoch task row_key
  while IFS= read -r key; do
    seq=${key##*-}
    rest=${key%-*}
    epoch=${rest##*-}
    task=${rest#secondmate-wake-loop-}
    task=${task%-"$epoch"}
    case "$seq" in ''|*[!0-9]*) return 1 ;; esac
    case "$epoch" in ''|*[!0-9]*) return 1 ;; esac
    case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    row_key="$epoch-$seq"
    fm_wake_secondmate_stall_receipt_write "$task" "$row_key" || return 1
  done < <(awk -F '\t' -v cutoff="$cutoff" -v rows="$rows" '
    BEGIN { if (rows != "") while ((getline line < rows) > 0) owned[line]=1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && $2 <= cutoff \
      && (rows == "" || ($2 in owned)) && $3 == "check" \
      && $4 ~ /^secondmate-wake-loop-[A-Za-z0-9._-]+-[0-9]+-[0-9]+$/ { print $4 }
  ' "$FM_WAKE_QUEUE" 2>/dev/null)
}

fm_wake_restore_queue() {
  local drained=$1 restore
  _fm_wake_ensure_state_dir "$STATE" || return 1
  restore="$STATE/.wake-queue.restore.$(fm_current_pid)"
  if [ -e "$FM_WAKE_QUEUE" ]; then
    cat "$drained" "$FM_WAKE_QUEUE" > "$restore" && mv "$restore" "$FM_WAKE_QUEUE"
  else
    mv "$drained" "$FM_WAKE_QUEUE"
  fi
}

# Load the wake ledger (bin/fm-wake-ledger-lib.sh) only when a removal needs
# it, like the classifier above. A missing ledger library is an error: the
# removal stops rather than taking rows out with no ledger row.
_fm_wake_require_ledger() {
  declare -F fm_wake_ledger_record_removal_locked >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-wake-ledger-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-wake-ledger-lib.sh"
}

# fm_wake_queue_prune_task <state> <task-id> [target]
# Prune pending durable wakes for <task-id> and its recorded <target> from
# the wake queue. Removes stale wakes for <target>, signal wakes for the task's
# status or turn-ended files, and task-specific check wakes. A prune that
# removes a row appends one `pruned` row to <state>'s wake ledger while it
# still holds the queue lock; when that row cannot be written the prune
# removes nothing and fails.
fm_wake_queue_prune_task() {  # <state> <task-id> [target]
  local state=$1 task=$2 target=${3:-}
  local queue="$state/.wake-queue" lock="$state/.wake-queue.lock" tmp removed=
  [ -f "$queue" ] || return 0
  [ -s "$queue" ] || return 0
  fm_wake_queue_lock_acquire "$lock" || return 1
  tmp=$(mktemp "$state/.wake-queue.prune.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  chmod 0600 "$tmp" 2>/dev/null || true
  awk -F '\t' -v task="$task" -v target="$target" -v state="$state" '
    NF >= 5 {
      if ($3 == "stale" && target != "" && $4 == target) next
      if ($3 == "signal" && ($4 == task || $4 == task ".status" || $4 == task ".turn-ended" || $4 == state "/" task ".status" || $4 == state "/" task ".turn-ended")) next
      if ($3 == "check" && $4 == state "/" task ".check.sh") next
    }
    { print }
  ' "$queue" > "$tmp" || { rm -f "$tmp"; fm_lock_release "$lock"; return 1; }
  _fm_wake_require_ledger || { rm -f "$tmp"; fm_lock_release "$lock"; return 1; }
  if ! removed=$(_fm_wake_ledger_removed_rows "$queue" "$tmp"); then
    fm_wake_ledger_report_unwritten "$state" pruned
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  if ! fm_wake_ledger_commit_removal_locked "$state" pruned - - "$removed" "" _fm_atomic_replace "$tmp" "$queue"; then
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

# P0 alarm rows can represent distinct blocker openings with identical payloads.
# Keep each row so acknowledgement cannot hide an opening from the supervisor.
fm_wake_print_deduped() {
  local file=$1
  awk -F '\t' '
    NF >= 5 {
      dedupe = $3 SUBSEP $4
      if ($3 == "heartbeat") {
        dedupe = "heartbeat"
      }
      if ($3 == "check") {
        dedupe = dedupe SUBSEP $5
      }
      if ($3 == "stale" && index($5, " (P0 blocker ")) {
        dedupe = dedupe SUBSEP NR
      }
      if (!(dedupe in seen)) {
        order[++count] = dedupe
        seen[dedupe] = 1
      }
      line[dedupe] = $0
    }
    END {
      for (i = 1; i <= count; i++) {
        print line[order[i]]
      }
    }
  ' "$file"
}

# --- branch grant evidence and per-actor pending rows ------------------------
#
# docs/watcher-continuity.md "Per-actor acknowledgement" owns the contract these
# helpers read; this is its single implementation, shared by the drain (which
# repairs and consumes a grant under the queue lock), the grant publisher, and
# the guard (which only counts, and never takes the lock).

# 0 when <rows-file> is a non-empty list of distinct sequence numbers.
fm_wake_grant_rows_valid() {  # <rows-file>
  [ -s "$1" ] && awk 'BEGIN { ok=1 } !/^[0-9]+$/ || seen[$0]++ { ok=0 } END { exit !ok }' "$1"
}

# 0 when <owner-file> holds the supported record, names a live process whose
# identity still matches what was recorded, and matches any expected pid and
# generation the caller pins. An unreadable, malformed, or superseded record is
# not a match, so uncertainty reads as "no live owner".
fm_wake_branch_owner_matches() {  # <owner-file> [<pid>] [<generation>]
  local file=$1 expected_pid=${2:-} expected_generation=${3:-}
  local version pid identity generation current extra
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  exec 8< "$file" || return 1
  IFS= read -r version <&8 || { exec 8<&-; return 1; }
  IFS= read -r pid <&8 || { exec 8<&-; return 1; }
  IFS= read -r identity <&8 || { exec 8<&-; return 1; }
  IFS= read -r generation <&8 || { exec 8<&-; return 1; }
  if IFS= read -r extra <&8; then exec 8<&-; return 1; fi
  exec 8<&-
  [ "$version" = fm-branch-eligible-owner-v1 ] || return 1
  case "$pid" in ''|*[!0-9]*|1) return 1 ;; esac
  case "$generation" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -z "$expected_pid" ] || [ "$pid" = "$expected_pid" ] || return 1
  [ -z "$expected_generation" ] || [ "$generation" = "$expected_generation" ] || return 1
  current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$current" ] && [ "$current" = "$identity" ]
}

# 0 when a branch grant is currently reserving rows: a valid row snapshot whose
# recorded owner is still live. Anything else means no row is reserved.
fm_wake_branch_grant_live() {  # <rows-file> <owner-file>
  fm_wake_grant_rows_valid "$1" && fm_wake_branch_owner_matches "$2"
}

# How many queued rows <actor> can act on right now - exactly the rows a drain
# by that actor would present or retire, and therefore the only rows worth
# telling that actor to drain. Main owns every structurally valid row a live
# branch grant does not reserve, plus every structurally invalid row. The branch
# owns exactly the rows its live grant names. Read without the queue lock: a
# torn read can only mis-count one poll, and the drain re-derives the set under
# the lock before it presents or mutates anything.
fm_wake_actor_pending_count() {  # <actor> [<rows-file> <owner-file>]
  local actor=${1:-main} rows=${2:-$STATE/.branch-eligible-rows}
  local owner=${3:-$STATE/.branch-eligible-owner} grant='' count=''
  [ -f "$FM_WAKE_QUEUE" ] || { printf '0\n'; return 0; }
  if fm_wake_branch_grant_live "$rows" "$owner"; then
    grant=$rows
  fi
  if [ "$actor" = branch ]; then
    [ -n "$grant" ] || { printf '0\n'; return 0; }
    count=$(awk -F '\t' -v seqs="$grant" '
      BEGIN { while ((getline line < seqs) > 0) keep[line] = 1 }
      NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in keep) { n++ }
      END { print n + 0 }
    ' "$FM_WAKE_QUEUE") || count=''
  else
    count=$(awk -F '\t' -v seqs="$grant" '
      BEGIN { if (seqs != "") while ((getline line < seqs) > 0) reserved[line] = 1 }
      NF < 5 || $2 !~ /^[0-9]+$/ { n++; next }
      !($2 in reserved) { n++ }
      END { print n + 0 }
    ' "$FM_WAKE_QUEUE") || count=''
  fi
  # A queue that exists but cannot be counted (unreadable file, unreadable
  # state/) is not evidence of an empty queue: report a pending row so callers
  # still raise the alarm on a queue nobody can prove is drained. A failed count
  # is decided by awk's exit status, not by what it printed, because an awk that
  # reaches END after failing to open the queue would otherwise report 0 rows.
  case "$count" in ''|*[!0-9]*) count=1 ;; esac
  printf '%s\n' "$count"
}

# Print which of the given sequence numbers are still queued, one per line.
# Read without the queue lock, like the count above, so it answers for a
# caller that asks only after the actor that could consume those rows is done.
# Fails when the queue exists but cannot be read.
fm_wake_rows_queued() {  # <seq>...
  [ -f "$FM_WAKE_QUEUE" ] || return 0
  awk -F '\t' -v seqs="$*" '
    BEGIN { n = split(seqs, list, " "); for (i = 1; i <= n; i++) want[list[i]] = 1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in want) { print $2 }
  ' "$FM_WAKE_QUEUE"
}

# --- signal announcement signatures -----------------------------------------
#
# The watcher's per-file signal scan (bin/fm-watch.sh scan_signals) detects a
# status or turn-ended change by comparing a file signature against a persisted
# state/.seen-* marker.
# fm-classify-lib.sh's header owns the status marker contract, including its
# independent reported signature and classified position.
# These helpers own wake-facing marker routing, the legacy turn-ended signature,
# drain-time staleness checks, and guarded bookkeeping writes.

fm_wake_signal_sig() {  # <file> -> reported-state signature
  case "$1" in
    *.status)
      _fm_wake_require_classify || return 1
      status_observed_signature "$1"
      ;;
    *)
      if [ "$_FM_UNAME" = Darwin ]; then /usr/bin/stat -f '%z:%Fm' "$1" 2>/dev/null; else stat -c '%s:%Y' "$1" 2>/dev/null; fi
      ;;
  esac
}

# fm_wake_signal_sig_into <out-var> <file>: the signature fm_wake_signal_sig
# prints, without the command-substitution fork for a status file.
fm_wake_signal_sig_into() {
  case "$2" in
    *.status)
      _fm_wake_require_classify || { printf -v "$1" '%s' ''; return 1; }
      status_observed_signature_into "$1" "$2"
      ;;
    *)
      local __fm_wss_sig
      __fm_wss_sig=$(fm_wake_signal_sig "$2") || { printf -v "$1" '%s' ''; return 1; }
      printf -v "$1" '%s' "$__fm_wss_sig"
      ;;
  esac
}

fm_wake_signal_seen_path() {  # <state> <file>
  local __fm_wsp_path
  fm_wake_signal_seen_path_into __fm_wsp_path "$1" "$2"
  printf '%s' "$__fm_wsp_path"
}

fm_wake_signal_seen_path_into() {  # <out-var> <state> <file>
  local __fm_wsp_task
  fm_basename_to __fm_wsp_task "$3"
  printf -v "$1" '%s/.seen-%s' "$2" "${__fm_wsp_task//./_}"
}

# The byte size recorded in <file>'s seen marker, or 0 when no marker exists, it
# cannot be read, or it does not hold the supported presentation-marker format.
# That size is the position the watcher has already classified, independently of
# the file signature it has already reported. A 0 means "classify the whole
# file", which surfaces events rather than losing them.
fm_wake_signal_seen_size() {  # <state> <file>
  local marker sig size
  marker=$(fm_wake_signal_seen_path "$1" "$2")
  case "$2" in
    *.status)
      _fm_wake_require_classify || { printf '0'; return 0; }
      status_presentation_marker_offset "$marker" "$2"
      ;;
    *)
      sig=$(cat "$marker" 2>/dev/null) || { printf '0'; return 0; }
      case "$sig" in *:*) size=${sig%%:*} ;; *) size=0 ;; esac
      case "$size" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$size" ;; esac
      ;;
  esac
}

# 0 when <file>'s current signature matches its recorded reported state.
# For a status file this means the current state was already reported, not that
# every byte was successfully classified; the separate classified position owns
# that fact.
# A missing marker or unreadable signature is not a match, so uncertainty reads
# as an unreported state.
# This predicate never consults the owned-append ledger, which is what makes it
# the safe gate for a captain-facing surface: a line must never be withheld from
# presentation merely because this home is the writer that appended it.
# An optional third argument is <file>'s signature as the caller just read it,
# so a scan that already holds it does not read it a second time.
fm_wake_signal_reported_current() {  # <state> <file> [<signature>]
  local sig marker
  if [ "$#" -ge 3 ]; then sig=$3; else fm_wake_signal_sig_into sig "$2" || return 1; fi
  [ -n "$sig" ] || return 1
  fm_wake_signal_seen_path_into marker "$1" "$2"
  case "$2" in
    *.status)
      _fm_wake_require_classify || return 1
      status_presentation_marker_reported_matches "$marker" "$sig"
      ;;
    *) [ "$(cat "$marker" 2>/dev/null)" = "$sig" ] ;;
  esac
}

# 0 when the state was already reported, or when the file is a readable regular
# file that grew past the watcher's classified offset and every grown byte is in
# this home's owned-append ledger. Owned-only growth past the classified offset
# is this home's own bookkeeping and is not a new signal, so separate
# --resolve-key answers do not each force a wake. Any other signature change
# without owned growth is not a match, so uncertainty still reads as unreported.
# This is the wake-scan predicate and answers only "should this wake the home?".
# Presentation asks the different question and uses
# fm_wake_signal_reported_current.
fm_wake_signal_seen_current() {  # <state> <file> [<signature>]
  local classified size
  fm_wake_signal_reported_current "$@" && return 0
  case "$2" in *.status) ;; *) return 1 ;; esac
  _fm_wake_require_classify || return 1
  classified=$(fm_wake_signal_seen_size "$1" "$2")
  size=$(_fm_status_file_size "$2") || return 1
  size=${size//[[:space:]]/}
  case "$classified:$size" in *[!0-9:]*) return 1 ;; esac
  [ "$classified" -lt "$size" ] && [ -f "$2" ] && [ -r "$2" ] && [ ! -L "$2" ] || return 1
  status_home_appends_covers "$2" "$classified" "$size"
}

fm_wake_status_reported_commit() {  # <state> <status-file> <reported-signature>
  _fm_wake_require_classify || return 1
  status_presentation_marker_report "$(fm_wake_signal_seen_path "$1" "$2")" "$3"
}

fm_wake_status_seen_commit() {  # <state> <status-file> <captured-end> <captured-identity>
  _fm_wake_require_classify || return 1
  status_presentation_marker_commit "$(fm_wake_signal_seen_path "$1" "$2")" "$2" "$3" "$4"
}

# Mark the current complete status snapshot as both reported and classified.
# This is the public setup primitive for consumers that adopt an existing log.
fm_wake_status_mark_current() {  # <state> <status-file>
  local size ident
  _fm_wake_require_classify || return 1
  size=$(_fm_status_file_size "$2") || return 1
  ident=$(_fm_open_decisions_file_ident "$2") || return 1
  fm_wake_status_seen_commit "$1" "$2" "$size" "$ident"
}

# Guarded self-announced status append - the one dedup primitive for the status
# lines THIS home's own machinery writes as bookkeeping it has already presented
# in the very turn or tick that writes them (answerer-closes resolved lines, a
# pending-reply escalation close, captain-held transfers). Such a close must
# not wake the session that wrote it, so this appends one command's lines
# together, records the exact appended byte range in the home-owned append
# ledger (bin/fm-classify-lib.sh), and then advances the watcher's seen marker
# across the appended bytes and no byte this home has not already read. The
# advance is provenance-gated and fails toward waking:
#   - the marker advances only when this home already read every pre-append
#     byte, the post-append size equals that size plus exactly the appended
#     bytes (no foreign write interleaved), AND the watcher's own span
#     classifier finds no actionable event from its classified offset through
#     the post-append end (classifying after the append keeps the just-closed
#     decisions from counting as live);
#   - "already read" means the watcher's classified seen offset equals the
#     pre-append size, or the OPEN DECISIONS fold cursor does and every
#     non-blank line the watcher has not classified yet is a keyed
#     needs-decision or blocked line, which OPEN DECISIONS listed as open. The
#     fold reads bytes it never prints, so a worker's `failed:`, `paused:`,
#     `working:`, `resolved` or verb-less line there must still wake, and so
#     must a captain-held line, which raises the watcher's needs-decision
#     side-band;
#   - on ANY other condition - a missing file, pending foreign bytes, an
#     interleaved writer, an unreadable size or identity - the lines are still
#     appended and the owned range is still recorded when growth is proven, but
#     the marker is left alone, so the watcher surfaces the file normally.
# Later signal scans treat owned ranges as already owned even when the watcher
# has not caught up, so separate --resolve-key answers do not each force a
# captain-facing wake. A later, different line from any other writer grows the
# size past the owned ranges and wakes as before: task identity alone can never
# suppress new content.
# Each line is stamped with its emission time on the way in (status_stamp_line,
# bin/fm-classify-lib.sh), so the appended bytes are the stamped ones, not the
# caller's: a caller that caps a line first must reserve status_stamp_width,
# and one that suppresses a repeat must ask status_event_recorded rather than
# compare exact bytes.
# Returns 0 appended and self-announced, 1 appended but left for the watcher
# (the safe direction), 2 the append itself failed.
fm_wake_status_append_self_announced() {  # <state> <status-file> <line>...
  local state=$1 file=$2 line appended=0 pre_size='' pre_ident='' post_size post_ident
  local classified folded lag span_rc=0
  local LC_ALL=C stamped=()
  shift 2
  _fm_wake_require_classify || return 1
  for line in "$@"; do
    stamped+=("$(status_stamp_line "$line")")
  done
  if [ -e "$file" ]; then
    pre_size=$(_fm_status_file_size "$file") || pre_size=''
    pre_ident=$(_fm_open_decisions_file_ident "$file") || pre_ident=''
  fi
  printf '%s\n' "${stamped[@]}" >> "$file" || return 2
  case "$pre_size" in ''|*[!0-9]*) return 1 ;; esac
  post_size=$(_fm_status_file_size "$file") || return 1
  post_ident=$(_fm_open_decisions_file_ident "$file") || return 1
  case "$post_size" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$pre_ident" ] && [ "$post_ident" = "$pre_ident" ] || return 1
  for line in "${stamped[@]}"; do appended=$((appended + ${#line} + 1)); done
  [ "$post_size" -eq $((pre_size + appended)) ] || return 1
  status_home_appends_record "$file" "$pre_size" "$post_size" || return 1
  classified=$(fm_wake_signal_seen_size "$state" "$file")
  if [ "$classified" != "$pre_size" ]; then
    folded=$(status_open_decisions_cursor_offset "$file") || folded=0
    [ "$folded" = "$pre_size" ] && [ "$classified" -lt "$pre_size" ] || return 1
    lag=$(_fm_status_read_span "$file" "$classified" "$((pre_size - classified))") || return 1
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in *[![:space:]]*) ;; *) continue ;; esac
      case "$(status_line_verb "$line")" in
        needs-decision|blocked) ;;
        *) return 1 ;;
      esac
      _fm_key_before_colon "$line" || _fm_key_at_note_head "$line" >/dev/null || return 1
      _fm_decision_key "$line" >/dev/null || return 1
    done <<EOF
$lag
EOF
  fi
  status_span_first_actionable_record "$file" "$classified" >/dev/null || span_rc=$?
  [ "$span_rc" -eq 1 ] || return 1
  fm_wake_status_seen_commit "$state" "$file" "$post_size" "$post_ident" || return 1
  return 0
}

# Map one structurally valid signal key to its home-local status filename.
# Queue payload text is intentionally ignored: it is display data, not a path
# authority. The caller still verifies the resulting regular file immediately
# before its bounded read.
FM_WAKE_STATUS_KEY=
FM_WAKE_STATUS_HISTORICAL=false
fm_wake_status_key_map() {  # <queue-key>
  local key=$1 id
  FM_WAKE_STATUS_KEY=
  FM_WAKE_STATUS_HISTORICAL=false
  case "$key" in
    *.status)
      id=${key%.status}
      ;;
    *.turn-ended)
      id=${key%.turn-ended}
      FM_WAKE_STATUS_HISTORICAL=true
      ;;
    *)
      return 1
      ;;
  esac
  case "$id" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#id}" -le 64 ] || return 1
  FM_WAKE_STATUS_KEY="$id.status"
}

fm_wake_annotation_manifest() {  # <deduped-raw-rows>
  local rows=$1 epoch seq kind key payload
  while IFS=$(printf '\t') read -r epoch seq kind key payload; do
    [ "$kind" = signal ] || continue
    fm_wake_status_key_map "$key" || continue
    if [ "$FM_WAKE_STATUS_HISTORICAL" = true ]; then
      printf '%s\thistorical\n' "$FM_WAKE_STATUS_KEY"
    else
      printf '%s\tdirect\n' "$FM_WAKE_STATUS_KEY"
    fi
  done <<EOF
$rows
EOF
}

FM_WAKE_EVENT_LINE=
FM_WAKE_UNREAD_LINES=
fm_wake_status_cursor_offset() {  # <validated-status-path> -> already-presented byte offset
  local path=$1 offset
  declare -F status_presentation_cursor_offset >/dev/null 2>&1 || return 1
  offset=$(status_presentation_cursor_offset "$path" 2>/dev/null) || return 1
  case "$offset" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$offset"
}

# O_NOFOLLOW read of every still-unread status byte. min-offset is the
# already-presented cursor from classify-lib. Lines whose bytes begin before
# that offset are not replayed. Prints nothing and returns 1 when no unread
# non-blank line exists.
fm_wake_unread_events() {  # <validated-status-path> <unused-tail-byte-cap> <min-offset> [<end-offset>]
  local path=$1 min_offset=$3 end_offset=${4:-} result last_line unread_body
  local LC_ALL=C
  FM_WAKE_EVENT_LINE=
  FM_WAKE_UNREAD_LINES=
  case "$min_offset" in ''|*[!0-9]*) min_offset=0 ;; esac
  result=$(perl -MFcntl=:DEFAULT -e '
    my ($path, $start, $end) = @ARGV;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or exit 1;
    my @stat = stat $file or exit 1;
    exit 1 unless -f _;
    my $size = $stat[7];
    exit 1 unless $size =~ /\A\d+\z/ && $start =~ /\A\d+\z/ && $start <= $size;
    $end = $size unless length $end;
    exit 1 unless $end =~ /\A\d+\z/ && $start <= $end && $end <= $size;
    exit 1 unless $start < $end;
    seek($file, $start, 0) or exit 1;
    my $buf = "";
    my $remaining = $end - $start;
    while ($remaining > 0) {
      my $read = read($file, my $chunk, $remaining);
      exit 1 unless defined $read;
      last unless $read;
      $buf .= $chunk;
      $remaining -= $read;
    }
    my @lines;
    for my $line (split /\n/, $buf) {
      next unless $line =~ /[^\s]/;
      push @lines, $line;
    }
    exit 1 unless @lines;
    my $last = $lines[-1];
    $last =~ tr/\t\r/  /;
    print "$last\n";
    for my $line (@lines) {
      print "$line\n";
    }
  ' "$path" "$min_offset" "$end_offset" 2>/dev/null) || return 1
  [ -n "$result" ] || return 1
  case "$result" in
    *$'\n'*)
      last_line=${result%%$'\n'*}
      unread_body=${result#*$'\n'}
      ;;
    *) return 1 ;;
  esac
  [ -n "$unread_body" ] || return 1
  FM_WAKE_EVENT_LINE=$last_line
  FM_WAKE_UNREAD_LINES=$unread_body
}

fm_wake_latest_event() {  # <validated-status-path> <tail-byte-cap>
  fm_wake_unread_events "$1" "$2" 0
}

# Print supplemental drain-time context only after the caller has committed the
# raw queue consumption and released the append lock.
fm_wake_print_annotations() {  # <deduped-raw-rows> [<presentation-snapshot>]
  local rows=$1 snapshot=${2:-} manifest status_key mode path prefix line task endpoint
  local snapshot_task snapshot_endpoint _snapshot_ident offset last_event event_line
  local LC_ALL=C

  manifest=$(fm_wake_annotation_manifest "$rows" | awk -F '\t' '
    {
      key = $1
      if (!(key in seen)) {
        order[++count] = key
        seen[key] = 1
        mode[key] = $2
      } else if ($2 == "direct") {
        mode[key] = "direct"
      }
    }
    END {
      for (i = 1; i <= count; i++) print order[i] "\t" mode[order[i]]
    }
  ') || return 0
  [ -n "$manifest" ] || return 0

  # Test-only latency seam for proving that queue appends remain independent of
  # a slow best-effort annotation phase.
  case "${FM_WAKE_ENRICH_TEST_DELAY:-0}" in
    0) ;;
    ''|*[!0-9]*) ;;
    *) sleep "$FM_WAKE_ENRICH_TEST_DELAY" ;;
  esac

  if [ -z "${FM_STATUS_IDENTITY_READER:-}" ] && [ -z "${FM_STATUS_SIZE_READER:-}" ] \
    && [ -z "${FM_STATUS_SPAN_READER:-}" ] \
    && declare -F _fm_status_stat_batch_lines >/dev/null 2>&1 \
    && command -v perl >/dev/null 2>&1; then
    local -a c_keys=() c_modes=() c_eps=() c_files=() c_idents=() c_sizes=()
    local stat_out dev_ino size mtime epoch birth rest idx=0 b_ident rc=0
    while IFS=$'\t' read -r status_key mode; do
      [ -n "$status_key" ] || continue
      path="$STATE/$status_key"
      if [ "$mode" = historical ] && fm_wake_signal_reported_current "$STATE" "$path"; then
        continue
      fi
      [ -f "$path" ] && [ -r "$path" ] && [ ! -L "$path" ] || continue
      endpoint=
      if [ -n "$snapshot" ]; then
        task=${status_key%.status}
        while IFS=$'\t' read -r snapshot_task snapshot_endpoint _snapshot_ident; do
          if [ "$snapshot_task" = "$task" ]; then endpoint=$snapshot_endpoint; break; fi
        done <<EOF
$snapshot
EOF
        [ -n "$endpoint" ] || continue
      fi
      c_keys+=("$status_key")
      c_modes+=("$mode")
      c_eps+=("$endpoint")
      c_files+=("$path")
    done <<EOF
$manifest
EOF
    [ "${#c_files[@]}" -gt 0 ] || return 0
    if stat_out=$(_fm_status_stat_batch_lines "${c_files[@]}"); then
      local batch_stat_ok=1
      while IFS=$'\t' read -r dev_ino size mtime epoch birth rest; do
        if [ "$idx" -ge "${#c_files[@]}" ] || [ -n "${rest:-}" ]; then batch_stat_ok=0; break; fi
        size=${size//[[:space:]]/}
        [ "$epoch" != 0 ] || birth=''
        case "$dev_ino$birth" in *$'\t'*|*$'\n'*|'') batch_stat_ok=0; break ;; esac
        case "$size" in ''|*[!0-9]*) batch_stat_ok=0; break ;; esac
        if [ -n "$birth" ]; then b_ident="strong:$dev_ino:$birth"; else b_ident="weak:$dev_ino"; fi
        c_idents+=("$b_ident")
        c_sizes+=("$size")
        idx=$((idx + 1))
      done <<EOF
$stat_out
EOF
      if [ "$batch_stat_ok" -eq 1 ] && [ "$idx" -eq "${#c_files[@]}" ]; then
        LC_ALL=C perl -MFcntl=:DEFAULT -e '
      my ($manifest, $state) = @ARGV;
      my %m_ident;
      my %m_offset;
      my $has_manifest = (-e $manifest || -l $manifest) ? 1 : 0;
      if ($has_manifest) {
        exit 2 if -l $manifest || !-f $manifest || !-r $manifest;
        open my $mf, "<", $manifest or exit 2;
        while (defined(my $line = <$mf>)) {
          $line =~ s/\r?\n\z//;
          next if $line eq "";
          my @f = split /\t/, $line, -1;
          exit 2 if @f > 4;
          my ($rt, $ri, $rp, $rb) = @f;
          $rb = "" unless defined $rb;
          exit 2 unless defined($rt) && $rt ne "" && defined($ri) && $ri ne "" && defined($rp) && $rp ne "";
          exit 2 if "$rp:$rb" =~ /[^0-9:]/;
          exit 2 if exists $m_ident{$rt};
          $m_ident{$rt} = $ri;
          $m_offset{$rt} = $rp + 0;
        }
        close $mf;
      }
      while (defined(my $row = <STDIN>)) {
        $row =~ s/\r?\n\z//;
        my ($skey, $mode, $ep, $ci, $cs) = split /\t/, $row, 5;
        (my $task = $skey) =~ s/\.status\z//;
        my $off = 0;
        if ($has_manifest && exists $m_ident{$task}) {
          $off = ($m_ident{$task} eq $ci && $m_offset{$task} <= $cs) ? $m_offset{$task} : 0;
        }
        next if $ep ne "" && $off >= $ep;
        my $path = "$state/$skey";
        sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or next;
        my @st = stat $file or do { close $file; next; };
        if (!-f _) { close $file; next; }
        my $size = $st[7];
        my $end = $ep ne "" ? $ep + 0 : $size;
        if ($off > $size || $end > $size || $off >= $end) { close $file; next; }
        if (!seek($file, $off, 0)) { close $file; next; }
        my $buf = "";
        my $rem = $end - $off;
        while ($rem > 0) {
          my $r = read($file, my $chunk, $rem);
          last unless defined($r) && $r > 0;
          $buf .= $chunk;
          $rem -= $r;
        }
        close $file;
        my @lines;
        for my $l (split /\n/, $buf) {
          next unless $l =~ /[^\s]/;
          $l =~ tr/\t\r/  /;
          push @lines, $l;
        }
        next unless @lines;
        my $last = $lines[-1];
        my $hist = ($mode eq "historical") ? "; historical / not necessarily the triggering event" : "";
        for my $l (@lines) {
          my $prefix = ($l eq $last)
            ? "wake annotation: latest wake-EVENT observed at drain, not current state"
            : "wake annotation: unread wake-EVENT since last drain, not current state";
          print "$prefix$hist: $skey: $l\n" or exit 1;
        }
      }
    ' "$STATE/.status-presentation-cursor" "$STATE" "${c_files[@]}" <<EOF || rc=$?
$(
  idx=0
  while [ "$idx" -lt "${#c_files[@]}" ]; do
    printf '%s\t%s\t%s\t%s\t%s\n' "${c_keys[$idx]}" "${c_modes[$idx]}" "${c_eps[$idx]}" "${c_idents[$idx]}" "${c_sizes[$idx]}"
    idx=$((idx + 1))
  done
)
EOF
        return "$rc"
      fi
    fi
  fi

  while IFS=$(printf '\t') read -r status_key mode; do
    [ -n "$status_key" ] || continue
    path="$STATE/$status_key"
    if [ "$mode" = historical ] && fm_wake_signal_reported_current "$STATE" "$path"; then
      continue
    fi
    offset=$(fm_wake_status_cursor_offset "$path") || return 1
    endpoint=
    if [ -n "$snapshot" ]; then
      task=${status_key%.status}
      while IFS=$(printf '\t') read -r snapshot_task snapshot_endpoint _snapshot_ident; do
        if [ "$snapshot_task" = "$task" ]; then endpoint=$snapshot_endpoint; break; fi
      done <<EOF
$snapshot
EOF
      [ -n "$endpoint" ] || continue
    fi
    if [ -n "$endpoint" ] && [ "$offset" -ge "$endpoint" ]; then continue; fi
    if ! fm_wake_unread_events "$path" 0 "$offset" "$endpoint"; then
      continue
    fi
    last_event=$FM_WAKE_EVENT_LINE
    while IFS= read -r event_line || [ -n "$event_line" ]; do
      [ -n "$event_line" ] || continue
      event_line=${event_line//$'\t'/ }
      event_line=${event_line//$'\r'/ }
      prefix="wake annotation: latest wake-EVENT observed at drain, not current state"
      if [ "$event_line" != "$last_event" ]; then
        prefix="wake annotation: unread wake-EVENT since last drain, not current state"
      fi
      if [ "$mode" = historical ]; then
        prefix="$prefix; historical / not necessarily the triggering event"
      fi
      line="$prefix: $status_key: $event_line"
      printf '%s\n' "$line" || return 1
    done <<EOF
$FM_WAKE_UNREAD_LINES
EOF
  done <<EOF
$manifest
EOF

  return 0
}
