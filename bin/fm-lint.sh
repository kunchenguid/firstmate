#!/usr/bin/env bash
# fm-lint.sh - the single owner of firstmate's lint definition.
#
# Runs its file set with ShellCheck's default severity, extended analysis,
# ambient configuration disabled, and one exact ShellCheck version. CI selects
# canonical partitions; no-mistakes invokes the context-selected default, so
# both use this owner without duplicating lint configuration.
# The explicit --fast mode is local-only and disables ShellCheck's extended
# dataflow analysis while preserving ordinary shell lint checks and source
# following. CI, main, and merge-base-less runs attempt --norc
# --external-sources with full dataflow for each canonical root. An ordinary
# local branch (changed-file mode, including the no-mistakes lint step) drops
# --external-sources, keeps dataflow, and excludes SC1091, SC2034, SC2153,
# and SC2329, the codes that need library context. CI checks those codes
# on source-following attempts (see the memory fallback below). Explicit
# paths attempt --external-sources with the selected dataflow mode.
# Tests stop source analysis at imported production modules because CI analyzes
# every production shell separately as a canonical, source-aware root.
# The test source-boundary check enforces that boundary on every run: a
# tests/*.sh source that ShellCheck would follow into bin/ - a
# `# shellcheck source=` directive naming bin/, or an undirected `.`/`source`
# of literal `bin/...` or `./bin/...` paths (unquoted or quoted), or
# `$VAR/bin/...`, `${VAR}/bin/...`, or `$(dirname ...)/bin/...` -
# fails by file and line until it is cut with `# shellcheck source=/dev/null`.
# ShellCheck inlines every followed source site again, so one such edge can
# multiply a test root past any memory bound.
# The default (no explicit-path) path also runs bin/fm-lint-workflows.sh so a
# malformed GitHub workflow, including a self-broken ci.yml, fails locally
# before merge instead of only failing to run as CI.
#
# With no explicit paths, the file set and source-following posture depend
# on context:
#   - In CI without --changed, on the main branch, or when no merge-base
#     against origin/main (or local main) can be found, it lints the full
#     canonical set: bin/*.sh bin/backends/*.sh tests/*.sh, with
#     --external-sources and full dataflow first. Main-push CI and any run
#     that changes lint tooling keep this full gate; memory failures may take
#     the narrower retry below.
#   - --changed (CI pull requests) lints only the canonical-set files changed
#     since the merge-base, still with --external-sources and full dataflow, so
#     the PR gate stays source-aware on the files it checks. If a lint-definition
#     file changed (including a delete or rename of fm-lint.sh,
#     fm-lint-workflows.sh, a pinned installer, or fm-timeout-lib.sh), or a
#     changed, deleted, or renamed file is sourced by another canonical script
#     (via `# shellcheck source=` on the merge-base tree), selection upgrades
#     to the full canonical set.
#   - Otherwise (an ordinary local branch with a real merge-base) it lints
#     only the canonical-set files changed since that merge-base, including
#     uncommitted local edits, via plain local `git diff` (no network, no
#     `gh`). That local pass drops --external-sources and excludes SC1091,
#     SC2034, SC2153, and SC2329. A branch with zero matching changed files
#     skips ShellCheck and prints a "no changed lint targets" note, then
#     still runs the backend-purity and test source-boundary checks and
#     validates workflows.
# Explicit paths always bypass this file-set selection and lint exactly the
# given paths, matching the same config, without the workflow YAML check.
# Explicit core bin/ and bin/backends/ scripts still receive the
# backend-purity check, and explicit tests/*.sh roots the test
# source-boundary check. The backend-purity check rejects direct Beads CLI
# invocations in the core bin/ and bin/backends/ scripts so every configured
# backlog backend follows the same tasks-axi lifecycle path.
#
# Lint defaults to two concurrency-limited workers over two stable logical
# shards, and each worker runs ONE canonical root per ShellCheck process, so a
# run holds at most JOBS concurrent ShellCheck processes. Diagnostics replay
# in stable shard/root order. FM_LINT_JOBS=1 changes concurrency, not diagnostics
# or exit selection.
# --partition <k>of<n> splits the selected inventory across n CI runners,
# each with those same concurrency-limited workers. Partitions of the full
# canonical set are complete, disjoint, and byte-weight balanced; --list-files
# exposes their actual roots. --changed --partition splits only the changed
# roots the same way, and an empty partition is a successful no-op for
# ShellCheck while still running workflow lint, backend-purity, and test
# source-boundary checks.
# Partition mode does not accept --fast or explicit paths. Each partition also
# runs workflow lint, backend-purity, and test source-boundary checks,
# keeping either invocation independently useful.
#
# With FM_LINT_REQUIRE_BOUNDS=1, which CI sets, every per-root ShellCheck
# process runs under an enforced envelope: a wall deadline
# (FM_LINT_ROOT_SECONDS, default 1200), a terminate-then-kill cleanup grace
# (FM_LINT_ROOT_GRACE, default 5), and a per-process address-space limit
# (FM_LINT_ROOT_MEMORY_KIB, default 12582912 = 12 GiB of virtual address
# space per analysis process). The sizing rationale and RSS reduction threshold
# live beside ROOT_MEMORY_KIB below. This is not a resident-memory ceiling;
# check aggregate runner RSS in CI. The watchdog uses the shared
# bin/fm-timeout-lib.sh group-kill pattern, so a deadline or an interrupt
# removes the owned process group. Bounds mode proves the watchdog can
# actually bound a probe command and that the host accepts the memory limit
# BEFORE any root starts; when either check fails the run refuses with a
# named error, so a required-bounds run never lints uncapped. Without
# FM_LINT_REQUIRE_BOUNDS (a local developer lint, where hosts like macOS
# cannot apply the address-space limit at all) each root runs under the same
# wall deadline and grace plus a resident-memory ceiling instead
# (FM_LINT_ROOT_RSS_KIB, default 6291456 = 6 GiB summed over the root's
# process group, sampled immediately then every 500 milliseconds). The 500 ms
# interval was chosen by measurement: a macOS ps -A sample costs about 14 ms
# median / 16 ms p95, under ~3% of a core per lint worker versus ~28% at 50 ms.
# On macOS each member counts the greater of ps RSS and physical footprint (which
# includes compressed and swapped memory); if the footprint query fails it
# falls back to RSS. This avoids missing compressed allocations when the
# footprint query succeeds; other hosts count RSS from ps.
# A root over that ceiling is killed and classified memory, like a CI memory death.
# A local run without bin/fm-timeout-lib.sh refuses rather than lint
# unbounded.
#
# If a source-following root exits with a memory failure, it is retried once
# without --external-sources under the same memory limit and only the time
# left in that root's original deadline; with under a second left, the
# memory failure stands without a retry. A clean retry passes
# with an explicit memory-fallback reason and warning; only the same
# cross-file-dependent codes omitted in local no-source lint are excluded.
# Other findings and failed retries still fail lint. The retry's diagnostics
# replace the failed attempt's output; peak RSS is the maximum of both attempts.
# On a local memory kill, that RSS field instead records the monitor's peak
# process-group total using the accounting described above.
#
# Per-root evidence is incremental: workers append begin/end records (root,
# mode, shard, start, end, duration, final exit status, reason, peak RSS when
# measured, and whether the final attempt followed sources) to a roots log
# as each root completes, so a mid-run kill still leaves the completed record
# and names the root in flight as begun-but-unfinished. With --telemetry the
# log is retained at
# <telemetry-without-.tsv>.roots.tsv (or <telemetry>.roots.tsv if there is no
# .tsv suffix); otherwise it lives only in the
# run's scratch dir. Reason values are ok, findings, memory-fallback,
# timeout, memory, signal:<sig>, limit-unavailable, or error:<rc>.
# Memory requires process-level evidence (a GHC exhaustion status, a runtime
# error on stderr, or the local resident-memory kill), not an echoed source
# excerpt or an OOM phrase in a filename. In partition mode begin/end
# lines also stream to stderr, and an abnormal root end is always reported
# there.
#
# Optional quiet telemetry writes one bounded TSV snapshot of content and source
# graph identity, wall/CPU/RSS, shard load, and competing ShellCheck processes.
# source_followed_directives counts directives only for roots whose final
# attempt followed sources, not roots that passed or failed a no-source retry.
#
# Usage:
#   fm-lint.sh                         lint the context-selected file set (see above)
#   fm-lint.sh --fast [path]...       local lint with extended analysis disabled
#   fm-lint.sh <path>...               lint explicit roots with the same config
#   fm-lint.sh --jobs <1|2> [path]...  override concurrent worker count
#   fm-lint.sh --partition <k>of<n>     lint one canonical CI partition (see fallback above)
#   fm-lint.sh --changed ...            lint changed canonical roots (CI pull requests keep source-aware analysis; sourced helpers and lint-definition files upgrade to the full set)
#   fm-lint.sh --telemetry <path> ...  write a quiet metrics snapshot
#   fm-lint.sh --required-version      print the ShellCheck pin
#   fm-lint.sh --list-files            print the file set that would be linted
#   fm-lint.sh --help                  print this usage
set -u

REQUIRED_SHELLCHECK=0.11.0
# Cross-file codes that need --external-sources. No-source checks (local
# changed-file mode and memory fallback) cannot judge them.
LOCAL_NOX_EXCLUDE=SC1091,SC2034,SC2153,SC2329
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SELF="$SELF_DIR/fm-lint.sh"
ROOT="$(cd "$SELF_DIR/.." && pwd -P)"
cd "$ROOT" || exit 1

# The sibling timeout library supplies the shared group-kill watchdog that
# bounds each root; without the library a run refuses in preflight rather than
# lint unbounded.
if [ -r "$SELF_DIR/fm-timeout-lib.sh" ]; then
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SELF_DIR/fm-timeout-lib.sh"
fi

FM_LINT_WORKER_RUN_PID=
FM_LINT_WORKER_ARGS=()
# shellcheck disable=SC2329 # Registered by the private worker's signal traps.
fm_lint_worker_stop() {
  [ -n "$FM_LINT_WORKER_RUN_PID" ] || return 0
  kill "$FM_LINT_WORKER_RUN_PID" 2>/dev/null || true
  wait "$FM_LINT_WORKER_RUN_PID" 2>/dev/null || true
  FM_LINT_WORKER_RUN_PID=
}

fm_lint_now_ms() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    local seconds=${EPOCHREALTIME%.*} micros=${EPOCHREALTIME#*.}
    printf '%s\n' "$((seconds * 1000 + 10#${micros:0:3}))"
  else
    printf '%s\n' "$(($(date +%s) * 1000))"
  fi
}

# Names are listed only for signal numbers that agree on Linux and macOS; any
# other number reports itself.
fm_lint_signal_name() {  # <signal-number>
  case "$1" in
    1) printf 'HUP\n' ;; 2) printf 'INT\n' ;; 3) printf 'QUIT\n' ;;
    6) printf 'ABRT\n' ;; 8) printf 'FPE\n' ;; 9) printf 'KILL\n' ;;
    11) printf 'SEGV\n' ;; 13) printf 'PIPE\n' ;; 14) printf 'ALRM\n' ;;
    15) printf 'TERM\n' ;; 24) printf 'XCPU\n' ;; 25) printf 'XFSZ\n' ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# Peak RSS of a finished root process: GNU time writes max_rss_kib=<KiB> while
# BSD time -l writes "maximum resident set size" in bytes.
fm_lint_root_rss() {  # <rss-file>
  local file=$1 kib
  kib=$(awk '
    /^max_rss_kib=/ { value = substr($0, 13) + 0; found = 1 }
    /maximum resident set size/ { value = int($1 / 1024); found = 1 }
    END { if (found) print value }
  ' "$file" 2>/dev/null)
  printf '%s\n' "${kib:-unavailable}"
}

fm_lint_max_root_rss() {  # <rss-kib> <rss-kib>
  local first=$1 second=$2
  case "$first" in ''|unavailable|*[!0-9]*) printf '%s\n' "$second"; return ;; esac
  case "$second" in ''|unavailable|*[!0-9]*) printf '%s\n' "$first"; return ;; esac
  if [ "$first" -gt "$second" ]; then
    printf '%s\n' "$first"
  else
    printf '%s\n' "$second"
  fi
}

# Map a root's exit status onto the reported reason vocabulary without
# pretending every signal or nonzero exit is a memory kill: only process-level
# memory-failure evidence earns the memory reason - GHC's heap-exhaustion
# status 251, the local resident-memory monitor's kill status 98, or a
# complete runtime memory-error line on the root's stderr -
# and that evidence is checked before a generic findings or signal reason.
# Diagnostics and their echoed source excerpts are on stdout and never count,
# and each stderr form is matched whole to its line end, so a root path that
# merely contains OOM words inside a file error never counts either.
fm_lint_classify_root() {  # <rc> <root-stderr-file>
  local rc=$1 err=$2
  case "$rc" in
    0) printf 'ok\n'; return 0 ;;
    97) printf 'limit-unavailable\n'; return 0 ;;
    98|251) printf 'memory\n'; return 0 ;;
  esac
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ] && [ "$rc" = 124 ]; then
    printf 'timeout\n'; return 0
  fi
  if grep -qE '^[^[:space:]:]+: (out of memory \(requested [0-9]+ bytes\)|Heap exhausted;)$|: resource exhausted \((Cannot allocate memory|out of memory)\)$' "$err" 2>/dev/null; then
    printf 'memory\n'; return 0
  fi
  if [ "$rc" = 1 ]; then
    printf 'findings\n'; return 0
  fi
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ]; then
    case "$rc" in
      137)
        # The perl watchdog exits 124 on its own bound, so a bare 137 is a real
        # SIGKILL of the child; GNU/BSD timeout instead report 137 when their
        # configured kill had to fire at the bound.
        if [ "${FM_LINT_INTERNAL_BOUNDED:-}" = perl ]; then
          printf 'signal:KILL\n'; return 0
        fi
        printf 'timeout\n'; return 0
        ;;
    esac
  fi
  case "$rc" in
    ''|*[!0-9]*) printf 'error\n' ;;
    *)
      if [ "$rc" -gt 128 ]; then
        printf 'signal:%s\n' "$(fm_lint_signal_name "$((rc - 128))")"
      else
        printf 'error:%s\n' "$rc"
      fi
      ;;
  esac
}

# Run one ShellCheck invocation under the given deadline and the per-root
# memory limit, returning its exit status in FM_LINT_LAST_RC.
fm_lint_exec_root() {  # <path> <stdout-file> <stderr-file> <rss-file> <seconds> <args...>
  local path=$1 root_out=$2 root_err=$3 rss_file=$4 seconds=$5 invocation_rc=0
  shift 5
  # The watchdog runs in a process group of its own (the same setpgrp hop the
  # workers use), so the owner's TERM-then-KILL group sweep cannot kill it
  # before it has forwarded the signal to the root's own group. If the worker
  # dies before its trap can signal the watchdog, the watchdog's parent-death
  # check still starts the same terminate-then-kill escalation; the worker
  # names itself as that owner before the launch, so a worker that dies while
  # the watchdog is still starting is detected too.
  ( FM_EXEC_TIMED_OWNER_PID=$$ exec "${FM_LINT_PERL_BIN:-perl}" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
      "${BASH:-bash}" "$SELF" --internal-timed \
      "$seconds" "$FM_LINT_INTERNAL_GRACE" \
      "${BASH:-bash}" "$SELF" --internal-root "$rss_file" "$FM_LINT_INTERNAL_MEMORY_KIND" "$FM_LINT_INTERNAL_MEMORY_KIB" \
      "$FM_LINT_SHELLCHECK" "$@" -- "$path" ) > "$root_out" 2> "$root_err" &
  FM_LINT_WORKER_RUN_PID=$!
  wait "$FM_LINT_WORKER_RUN_PID" || invocation_rc=$?
  FM_LINT_WORKER_RUN_PID=
  FM_LINT_LAST_RC=$invocation_rc
}

# Run one selected root, retry memory failures without source following, record
# its lifecycle in the roots log, and append the final diagnostics.
fm_lint_run_root() {  # <index> <path> <output-dir> <shard-index>
  local index=$1 path=$2 output_dir=$3 shard_index=$4
  local root_out="$output_dir/root.$shard_index.$index.out"
  local root_err="$output_dir/root.$shard_index.$index.err"
  local rss_file="$output_dir/root.$shard_index.$index.rss"
  local fallback_out="$output_dir/root.$shard_index.$index.fallback.out"
  local fallback_err="$output_dir/root.$shard_index.$index.fallback.err"
  local fallback_rss="$output_dir/root.$shard_index.$index.fallback.rss"
  local start_ms end_ms duration_ms invocation_rc=0 reason rss_kib initial_rc initial_reason
  local fallback_secs
  local final_follow_sources=${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}
  local -a fallback_args
  start_ms=$(fm_lint_now_ms)
  if [ -n "${FM_LINT_INTERNAL_ROOTS_LOG:-}" ]; then
    printf 'begin\t%s\t%s\t%s\t%s\t%s\n' \
      "$index" "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-}" "$start_ms" \
      >> "$FM_LINT_INTERNAL_ROOTS_LOG"
  fi
  if [ "${FM_LINT_INTERNAL_PROGRESS:-0}" = 1 ]; then
    printf 'fm-lint: begin %s (shard %s, %s mode)\n' \
      "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-unknown}" >&2
  fi
  fm_lint_exec_root "$path" "$root_out" "$root_err" "$rss_file" \
    "$FM_LINT_INTERNAL_ROOT_SECS" "${FM_LINT_WORKER_ARGS[@]}"
  invocation_rc=$FM_LINT_LAST_RC
  reason=$(fm_lint_classify_root "$invocation_rc" "$root_err")
  initial_rc=$invocation_rc
  initial_reason=$reason
  # The retry spends what is left of this root's one deadline rather than a
  # fresh one, so both attempts together still fit the budget CI sized its job
  # timeout around.
  fallback_secs=$(( (start_ms + FM_LINT_INTERNAL_ROOT_SECS * 1000 - $(fm_lint_now_ms)) / 1000 ))
  if [ "$reason" = memory ] \
    && [ "${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}" -eq 1 ] \
    && [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ] \
    && [ "$fallback_secs" -lt 1 ]; then
    printf 'fm-lint: %s hit the memory ceiling with --external-sources (reason=%s rc=%s); no time left in its %ss deadline to retry without it\n' \
      "$path" "$initial_reason" "$initial_rc" "$FM_LINT_INTERNAL_ROOT_SECS" >> "$output_dir/shard.$shard_index.out"
    rss_kib=$(fm_lint_root_rss "$rss_file")
    cat "$root_out" "$root_err" >> "$output_dir/shard.$shard_index.out"
  elif [ "$reason" = memory ] \
    && [ "${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}" -eq 1 ]; then
    fallback_args=()
    for arg in "${FM_LINT_WORKER_ARGS[@]}"; do
      [ "$arg" = --external-sources ] || fallback_args+=("$arg")
    done
    [ -z "$LOCAL_NOX_EXCLUDE" ] || fallback_args+=("--exclude=$LOCAL_NOX_EXCLUDE")
    fm_lint_exec_root "$path" "$fallback_out" "$fallback_err" "$fallback_rss" \
      "$fallback_secs" "${fallback_args[@]}"
    final_follow_sources=0
    invocation_rc=$FM_LINT_LAST_RC
    reason=$(fm_lint_classify_root "$invocation_rc" "$fallback_err")
    rss_kib=$(fm_lint_max_root_rss \
      "$(fm_lint_root_rss "$rss_file")" "$(fm_lint_root_rss "$fallback_rss")")
    printf 'fm-lint: %s hit the memory ceiling with --external-sources (reason=%s rc=%s); retried without it' \
      "$path" "$initial_reason" "$initial_rc" >> "$output_dir/shard.$shard_index.out"
    if [ "$reason" = ok ]; then
      reason=memory-fallback
      invocation_rc=0
      printf '; fallback passed with cross-file codes excluded (%s)\n' "$LOCAL_NOX_EXCLUDE" \
        >> "$output_dir/shard.$shard_index.out"
    else
      printf '; fallback reason=%s rc=%s\n' "$reason" "$invocation_rc" \
        >> "$output_dir/shard.$shard_index.out"
    fi
    cat "$fallback_out" "$fallback_err" >> "$output_dir/shard.$shard_index.out"
  else
    rss_kib=$(fm_lint_root_rss "$rss_file")
    cat "$root_out" "$root_err" >> "$output_dir/shard.$shard_index.out"
  fi
  end_ms=$(fm_lint_now_ms)
  duration_ms=$((end_ms - start_ms))
  if [ -n "${FM_LINT_INTERNAL_ROOTS_LOG:-}" ]; then
    printf 'end\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$index" "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-}" \
      "$start_ms" "$end_ms" "$duration_ms" "$invocation_rc" "$reason" "$rss_kib" "$final_follow_sources" \
      >> "$FM_LINT_INTERNAL_ROOTS_LOG"
  fi
  if [ "${FM_LINT_INTERNAL_PROGRESS:-0}" = 1 ] || { [ "$reason" != ok ] && [ "$reason" != findings ] && [ "$reason" != memory-fallback ]; }; then
    printf 'fm-lint: end %s reason=%s rc=%s duration_ms=%s rss_kib=%s\n' \
      "$path" "$reason" "$invocation_rc" "$duration_ms" "$rss_kib" >&2
  fi
  return "$invocation_rc"
}

fm_lint_worker() {  # <manifest> <output-dir> <shard-index>
  local manifest=$1 output_dir=$2 shard_index=$3 tab entry index path output invocation_rc rc=0
  local -a root_entries
  root_entries=()
  tab=$(printf '\t')
  while IFS="$tab" read -r index path || [ -n "${index:-}${path:-}" ]; do
    [ -n "${index:-}" ] || continue
    root_entries+=("$index	$path")
  done < "$manifest"
  output="$output_dir/shard.$shard_index"
  if [ "${#root_entries[@]}" -gt 0 ]; then
    trap 'fm_lint_worker_stop; exit 129' HUP
    trap 'fm_lint_worker_stop; exit 130' INT
    trap 'fm_lint_worker_stop; exit 143' TERM
    FM_LINT_WORKER_ARGS=(--norc)
    if [ "${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}" -eq 1 ]; then
      FM_LINT_WORKER_ARGS+=(--external-sources)
    fi
    if [ -n "${FM_LINT_INTERNAL_EXCLUDE:-}" ]; then
      FM_LINT_WORKER_ARGS+=(--exclude="$FM_LINT_INTERNAL_EXCLUDE")
    fi
    if [ "${FM_LINT_INTERNAL_FAST:-0}" -eq 1 ]; then
      FM_LINT_WORKER_ARGS+=(--extended-analysis=false)
    fi
    : > "$output.out"
    for entry in "${root_entries[@]}"; do
      index=${entry%%"$tab"*}
      path=${entry#*"$tab"}
      invocation_rc=0
      fm_lint_run_root "$index" "$path" "$output_dir" "$shard_index" || invocation_rc=$?
      if [ "$rc" -eq 0 ] && [ "$invocation_rc" -ne 0 ]; then
        rc=$invocation_rc
      fi
    done
    trap - HUP INT TERM
  else
    : > "$output.out"
  fi
  printf '%s\n' "$rc" > "$output.rc"
  return "$rc"
}

# Private subprocess mode used only by the bounded parent above.
if [ "${1:-}" = "--internal-worker" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-worker is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -eq 4 ] && [ -n "${FM_LINT_SHELLCHECK:-}" ] || exit 2
  fm_lint_worker "$2" "$3" "$4"
  exit $?
fi

# Private per-root payload mode used only by the bounded runner above. Under
# the address-space kind it applies that per-process limit (a positive KiB
# count) and execs the tool; a limit the host cannot apply exits 97 so the
# parent reports limit-unavailable instead of running uncapped. Under the
# resident kind it runs the tool beside a monitor that sums resident memory
# (macOS: physical footprint) over this process group (the bounded runner made this process its leader)
# immediately then every 500 milliseconds; over the limit it kills the
# group's other members, records the observed peak, and exits 98, classified as
# memory. Either kind wraps the tool in /usr/bin/time for the per-root
# peak-RSS record when it is available.
if [ "${1:-}" = "--internal-root" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-root is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -ge 5 ] || exit 2
  internal_rss_file=$2
  internal_memory_kind=$3
  internal_memory_kib=$4
  shift 4
  case "$internal_memory_kib" in
    ''|0*|*[!0-9]*)
      printf 'fm-lint.sh: --internal-root memory limit must be a positive KiB count, got %s\n' \
        "$internal_memory_kib" >&2
      exit 2
      ;;
  esac
  internal_command=("$@")
  if [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      internal_command=(/usr/bin/time -l -o "$internal_rss_file" "$@")
    else
      internal_command=(/usr/bin/time -f 'max_rss_kib=%M' -o "$internal_rss_file" "$@")
    fi
  fi
  case "$internal_memory_kind" in
    address-space)
      ulimit -v "$internal_memory_kib" 2>/dev/null || {
        printf 'fm-lint.sh: per-root memory limit %s KiB is not enforceable on this host\n' \
          "$internal_memory_kib" >&2
        exit 97
      }
      exec "${internal_command[@]}"
      ;;
    resident)
      # shellcheck disable=SC2016 # Perl, not the shell, expands its variables.
      exec "${FM_LINT_PERL_BIN:-perl}" -MPOSIX=WNOHANG -MTime::HiRes=sleep -e '
        my ($rss_file, $limit) = (shift, shift);
        # macOS: proc_pid_rusage(pid, RUSAGE_INFO_V0) through the proc_info
        # syscall (336, call 9); phys_footprint is the eighth uint64 after the
        # 16-byte uuid. It includes compressed and swapped pages that ps rss
        # omits, so a compressed allocation still counts toward the ceiling.
        my $darwin = $^O eq "darwin";
        sub footprint_kib {
          my $info = "\0" x 96;
          return undef unless syscall(336, 9, $_[0] + 0, 0, 0, $info, 0) == 0;
          return int((unpack "a16 Q10", $info)[8] / 1024);
        }
        my $child = fork;
        exit 127 unless defined $child;
        if (!$child) { exec @ARGV; exit 127 }
        my ($group, $peak) = (getpgrp(), 0);
        while (1) {
          my $done = waitpid $child, WNOHANG;
          exit(($? & 127) ? 128 + ($? & 127) : $? >> 8) if $done == $child;
          exit 127 if $done == -1;
          # Sample before the first sleep too: macOS may compress an idle
          # allocation before the next sample sees it.
          {
            my ($total, @members) = (0);
            my $ps = open(my $rows, "-|", "ps", "-A", "-o", "pid=", "-o", "pgid=", "-o", "rss=");
            if ($ps) {
              while (my $row = <$rows>) {
                my ($pid, $pgid, $rss) = split " ", $row;
                next unless defined $rss && $pgid == $group && $pid != $$ && $pid != $ps;
                if ($darwin) {
                  my $footprint = footprint_kib($pid);
                  $rss = $footprint if defined $footprint && $footprint > $rss;
                }
                $total += $rss;
                push @members, $pid;
              }
              $ps = close $rows;
            }
            unless ($ps) {
              print STDERR "fm-lint.sh: resident memory sampling failed: ps could not sample the owned root\n";
              kill "KILL", -$group;
              exit 97;
            }
            $peak = $total if $total > $peak;
            if ($total > $limit) {
              kill "KILL", @members;
              waitpid $child, 0;
              if (open my $record, ">", $rss_file) { print $record "max_rss_kib=$peak\n"; close $record }
              print STDERR "fm-lint.sh: ", ($darwin ? "physical footprint" : "resident memory"), " $total KiB exceeded the per-root limit of $limit KiB\n";
              exit 98;
            }
          }
          sleep 0.5;
        }
      ' -- "$internal_rss_file" "$internal_memory_kib" "${internal_command[@]}"
      ;;
    *)
      printf 'fm-lint.sh: --internal-root memory kind must be address-space or resident, got %s\n' \
        "$internal_memory_kind" >&2
      exit 2
      ;;
  esac
fi

# Private bounded-run mode used only by the per-root runner above: the caller
# has already moved this process into its own group, so re-enter through SELF
# keeps the watchdog out of the worker's killable group while resolving the
# shared fm_exec_timed implementation through the same source path.
if [ "${1:-}" = "--internal-timed" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-timed is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -ge 4 ] || exit 2
  declare -F fm_exec_timed >/dev/null 2>&1 || {
    printf 'fm-lint.sh: fm-timeout-lib.sh is required for bounded runs.\n' >&2
    exit 127
  }
  fm_exec_timed "$2" "$3" "${@:4}"
fi

if [ "${1:-}" = "--required-version" ]; then
  printf '%s\n' "$REQUIRED_SHELLCHECK"
  exit 0
fi

fm_lint_usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$SELF"
}

# Default no-args lint also validates GitHub workflows. Explicit paths stay a
# ShellCheck-only override so callers can target one shell root.
fm_lint_run_workflows() {
  [ "$EXPLICIT_PATHS" -eq 0 ] || return 0
  "$SELF_DIR/fm-lint-workflows.sh"
}

# Backend adapters belong behind tasks-axi. Keep direct Beads CLI invocations
# out of firstmate's core scripts so every configured backend follows the same
# lifecycle path.
fm_lint_run_backend_purity() {
  local findings path canonical
  local -a purity_roots
  purity_roots=()
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    purity_roots=(bin/*.sh bin/backends/*.sh)
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      # shellcheck disable=SC2016 # Perl, not the shell, expands $ARGV.
      canonical=$("$PERL_BIN" -MCwd=realpath -e '
        my $resolved = realpath($ARGV[0]);
        exit 1 unless defined $resolved;
        print $resolved;
      ' "$path" 2>/dev/null) || continue
      case "$canonical" in
        "$ROOT"/bin/*.sh|"$ROOT"/bin/backends/*.sh)
          purity_roots+=("$canonical")
          ;;
      esac
    done
  fi
  [ "${#purity_roots[@]}" -gt 0 ] || return 0
  findings=$(LC_ALL=C awk '
    function hex_value(character) {
      return index("0123456789abcdef", tolower(character)) - 1
    }
    function ansi_number(digits, base,    i, value) {
      value=0
      for (i=1; i <= length(digits); i++) value=value * base + hex_value(substr(digits, i, 1))
      return value
    }
    # Non-printable and non-ASCII bytes can never spell the bd command, so a
    # placeholder keeps them from colliding into it.
    function ansi_character(value) {
      if (value < 32 || value > 126) return "?"
      return sprintf("%c", value)
    }
    function invokes_bd(segment) {
      sub(/^[[:space:]]+/, "", segment)
      while (1) {
        previous=segment
        sub(/^(if|then|elif|else|while|until|do)[[:space:]]+/, "", segment)
        sub(/^![[:space:]]+/, "", segment)
        sub(/^(command|exec)[[:space:]]+/, "", segment)
        sub(/^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/, "", segment)
        if (segment ~ /^env[[:space:]]+/) {
          sub(/^env[[:space:]]+/, "", segment)
          while (1) {
            if (segment ~ /^--[[:space:]]+/) {
              sub(/^--[[:space:]]+/, "", segment)
              break
            }
            if (segment ~ /^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/) {
              sub(/^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/) {
              sub(/^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/) {
              sub(/^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/) {
              sub(/^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            break
          }
        }
        if (segment == previous) break
      }
      command_word=""
      quote=""
      ansi=0
      for (position=1; position <= length(segment); position++) {
        character=substr(segment, position, 1)
        if (quote == "") {
          if (character ~ /[[:space:]]/) break
          if (character == "$" && position < length(segment)) {
            next_character=substr(segment, position + 1, 1)
            if (next_character == "\"" || next_character == sprintf("%c", 39)) {
              position++
              quote=next_character
              ansi=(next_character == sprintf("%c", 39)) ? 1 : 0
              continue
            }
          }
          if (character == "\"" || character == sprintf("%c", 39)) {
            quote=character
            ansi=0
            continue
          }
          if (character == "\\") {
            position++
            if (position > length(segment)) return 0
            character=substr(segment, position, 1)
          }
          command_word=command_word character
          continue
        }
        if (character == quote) {
          quote=""
          ansi=0
          continue
        }
        if (character == "\\" && (quote == "\"" || ansi)) {
          position++
          if (position > length(segment)) return 0
          escape=substr(segment, position, 1)
          if (ansi) {
            # ANSI-C quoting decodes escapes, so an encoded spelling of the
            # command still runs bd and must be decoded here to be caught.
            value=-1
            if (escape == "x" || escape == "u" || escape == "U") {
              max_digits=2
              if (escape == "u") max_digits=4
              if (escape == "U") max_digits=8
              digits=""
              while (length(digits) < max_digits && position < length(segment)) {
                digit=substr(segment, position + 1, 1)
                if (digit !~ /[0-9A-Fa-f]/) break
                digits=digits digit
                position++
              }
              if (digits == "") {
                # An escape prefix with no digits yields the prefix character.
                command_word=command_word escape
                continue
              }
              value=ansi_number(digits, 16)
            } else if (escape ~ /[0-7]/) {
              digits=escape
              while (length(digits) < 3 && position < length(segment)) {
                digit=substr(segment, position + 1, 1)
                if (digit !~ /[0-7]/) break
                digits=digits digit
                position++
              }
              value=ansi_number(digits, 8)
            }
            if (value >= 0) {
              if (value == 0) {
                # NUL truncates the bash word.
                quote=""
                break
              }
              command_word=command_word ansi_character(value)
              continue
            }
            if (escape == "c") {
              # Control characters can never spell the bd command.
              if (position < length(segment)) position++
              command_word=command_word "?"
              continue
            }
            if (escape ~ /^[abeEfnrtv]$/) {
              command_word=command_word "?"
              continue
            }
            # Remaining ANSI-C escapes keep their character, and bash drops
            # the backslash before any other character.
            command_word=command_word escape
            continue
          }
          character=escape
        }
        command_word=command_word character
      }
      if (quote != "") return 0
      return command_word ~ /(^|\/)bd$/
    }
    function split_commands(line, segments,   position, character, quote, current, count) {
      delete segments
      count=0
      current=""
      quote=""
      for (position=1; position <= length(line); position++) {
        character=substr(line, position, 1)
        if (quote != "") {
          current=current character
          if (character == quote) {
            quote=""
          } else if (quote == "\"" && character == "\\") {
            position++
            if (position <= length(line)) current=current substr(line, position, 1)
          }
          continue
        }
        if (character == "\\") {
          current=current character
          position++
          if (position <= length(line)) current=current substr(line, position, 1)
          continue
        }
        if (character == "\"" || character == sprintf("%c", 39)) {
          quote=character
          current=current character
          continue
        }
        if (character ~ /[();|&{}]/) {
          segments[++count]=current
          current=""
          continue
        }
        current=current character
      }
      if (quote != "") return split(line, segments, /[();|&{}]+/)
      segments[++count]=current
      return count
    }
    /^[[:space:]]*#/ { next }
    {
      count=split_commands($0, segments)
      for (i=1; i<=count; i++) {
        if (invokes_bd(segments[i])) {
          print FILENAME ":" FNR ": direct Beads CLI invocation bypasses tasks-axi"
          break
        }
      }
    }
  ' "${purity_roots[@]}")
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

# Test roots stop source analysis at bin/: ShellCheck inlines every followed
# source site again, so a test that follows a production module re-analyzes
# that module's whole graph and can exhaust any per-root memory bound. This
# lexical check recognizes source directives and literal or variable-prefixed
# source operands as described in the header. Quoted source operands remain
# visible, including commands substituted inside double quotes, but literal
# quoted payloads, comments, and heredoc bodies do not contain followed sources. See
# test_rejects_test_sources_into_production_modules in tests/fm-lint.test.sh
# for the executable boundary cases.
fm_lint_run_test_source_boundary() {
  local findings path canonical
  local -a boundary_roots
  boundary_roots=()
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    for path in tests/*.sh; do
      [ -f "$path" ] && boundary_roots+=("$path")
    done
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      # shellcheck disable=SC2016 # Perl, not the shell, expands $ARGV.
      canonical=$("$PERL_BIN" -MCwd=realpath -e '
        my $resolved = realpath($ARGV[0]);
        exit 1 unless defined $resolved;
        print $resolved;
      ' "$path" 2>/dev/null) || continue
      case "$canonical" in
        "$ROOT"/tests/*.sh)
          case "${canonical#"$ROOT"/tests/}" in
            */*) ;;
            *) boundary_roots+=("$path") ;;
          esac
          ;;
      esac
    done
  fi
  [ "${#boundary_roots[@]}" -gt 0 ] || return 0
  # shellcheck disable=SC2016 # Perl, not the shell, expands its variables.
  findings=$("$PERL_BIN" -e '
    my $q = "\x27";
    my $bin = qr~(?:\.\.?/)*bin/~;
    my $prefix = qr~(?:\$[A-Za-z_]\w*|\$\{[A-Za-z_]\w*\}|\$\(dirname [^)]*\))"?/$bin~;
    my $command_start = qr~(?:^|[;&|({!`])\s*(?:(?:if|then|elif|else|do|while|until)\s+)*(?:[A-Za-z_]\w*=\S+\s+)*~;
    my $sourcing = qr~$command_start(?:\.|source)\s+["$q]?(?:$prefix|(?:\./)?bin/)([^"$q\s;)]*)~;
    my ($mode, $keep_quote, @heredocs, @contexts);
    sub code_of {
      my ($rest, $out, $prev) = (shift, "", "");
      while (length $rest) {
        if ($mode eq "S") {
          unless ($rest =~ s/^([^$q]*)$q//) { return $out . ($keep_quote ? $rest : "") }
          $out .= $1 if $keep_quote;
          ($mode, $prev) = ("N", $q); $out .= $q; next;
        }
        if ($mode eq "A") {
          unless ($rest =~ s/^((?:[^\\$q]|\\.)*)$q//s) { return $out . ($keep_quote ? $rest : "") }
          $out .= $1 if $keep_quote;
          ($mode, $prev) = ("N", $q); $out .= $q; next;
        }
        if ($mode eq "D") {
          unless ($rest =~ s/^((?:[^\\"\$]|\\.|\$(?!\())*)("|\$\()//s) { return $out . ($keep_quote ? $rest : "") }
          $out .= $1 if $keep_quote;
          my $token = $2;
          $out .= $token;
          if ($token eq "\$(") {
            push @contexts, [$mode, $keep_quote];
            ($mode, $keep_quote, $prev) = ("N", 0, "(");
          } else { ($mode, $prev) = ("N", "\"") }
          next;
        }
        return $out . $rest unless $rest =~ /(\\.|[$q"#()]|<<<|<<)/s;
        my ($before, $token) = ($`, $1);
        $rest = $'"'"';
        if (length $before) { $out .= $before; $prev = substr($before, -1) }
        if ($token eq $q || $token eq "\"") {
          $keep_quote = $out =~ /$command_start(?:\.|source)\s+[^;&|]*$/;
          $mode = $token eq "\"" ? "D" : $prev eq "\$" ? "A" : "S";
          $out .= $token; $prev = $token; next;
        }
        if ($token eq "(") { push @contexts, [$mode, $keep_quote] }
        if ($token eq ")" && @contexts) { ($mode, $keep_quote) = @{pop @contexts} }
        if ($token eq "#") {
          return $out if $prev eq "" || $prev =~ /[\s;&|()]/;
          $out .= $token; $prev = $token; next;
        }
        if ($token eq "<<" && $rest =~ s/^(-?)\s*("([A-Za-z_]\w*)"|$q([A-Za-z_]\w*)$q|\\?([A-Za-z_]\w*))//) {
          push @heredocs, [$3 // $4 // $5, $1 eq "-"];
          $out .= "<<$1$2"; $prev = "x"; next;
        }
        $out .= $token; $prev = substr($token, -1);
      }
      return $out;
    }
    for my $file (@ARGV) {
      open my $fh, "<", $file or next;
      ($mode, @heredocs) = ("N");
      @contexts = ();
      my ($directive, $body) = ("", 0);
      while (my $line = <$fh>) {
        chomp $line;
        if ($body) {
          my $probe = $line;
          $probe =~ s/^\t+// if $heredocs[0][1];
          if ($probe eq $heredocs[0][0]) { shift @heredocs; $body = @heredocs ? 1 : 0 }
          next;
        }
        my $start = $mode;
        my $code = code_of($line);
        $body = 1 if @heredocs;
        if ($start eq "N" && $line =~ /^\s*#/) {
          if ($line =~ /^\s*#\s*shellcheck\s/ && $line =~ /\ssource=(\S+)/) {
            $directive = $1;
            print "$file:$.: test source directive names production module $directive; use # shellcheck source=/dev/null\n"
              if $directive =~ /^$bin/;
          }
          next;
        }
        if ($code !~ /\S/) { $directive = "" if $start eq "N"; next }
        my $governed = $directive;
        $directive = "";
        next if $governed ne "";
        while ($code =~ /$sourcing/g) {
          print "$file:$.: test source follows production module bin/$1; mark it # shellcheck source=/dev/null\n";
        }
      }
      close $fh;
    }
  ' "${boundary_roots[@]}") || {
    printf 'fm-lint.sh: the test source-boundary check could not run.\n' >&2
    return 2
  }
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

JOBS=${FM_LINT_JOBS:-2}
TELEMETRY=${FM_LINT_TELEMETRY:-}
FAST=0
ANALYSIS_MODE=full
PARTITION=
PARTITION_REQUESTED=0
FORCE_CHANGED=0
LIST_FILES=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jobs)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --jobs requires 1 or 2.\n' >&2; exit 2; }
      JOBS=$2
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#*=}
      shift
      ;;
    --telemetry)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --telemetry requires a path.\n' >&2; exit 2; }
      TELEMETRY=$2
      shift 2
      ;;
    --telemetry=*)
      TELEMETRY=${1#*=}
      shift
      ;;
    --partition)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --partition requires <k>of<n>.\n' >&2; exit 2; }
      PARTITION=$2
      PARTITION_REQUESTED=1
      shift 2
      ;;
    --partition=*)
      PARTITION=${1#*=}
      PARTITION_REQUESTED=1
      shift
      ;;
    --changed)
      FORCE_CHANGED=1
      shift
      ;;
    --fast)
      FAST=1
      ANALYSIS_MODE=fast
      shift
      ;;
    --list-files)
      LIST_FILES=1
      shift
      ;;
    --help|-h)
      fm_lint_usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    *) break ;;
  esac
done

case "$JOBS" in
  1|2) ;;
  *) printf 'fm-lint.sh: jobs must be 1 or 2, got %s.\n' "$JOBS" >&2; exit 2 ;;
esac

PARTITION_INDEX=
PARTITION_COUNT=
case "$PARTITION" in
  '')
    if [ "$PARTITION_REQUESTED" -eq 1 ]; then
      printf 'fm-lint.sh: --partition requires <k>of<n>.\n' >&2
      exit 2
    fi
    ;;
  *of*)
    PARTITION_INDEX=${PARTITION%%of*}
    PARTITION_COUNT=${PARTITION#*of}
    case "$PARTITION_INDEX" in ''|*[!0-9]*|0) PARTITION_INDEX=invalid ;; esac
    case "$PARTITION_COUNT" in ''|*[!0-9]*|0) PARTITION_COUNT=invalid ;; esac
    if [ "$PARTITION_INDEX" = invalid ] || [ "$PARTITION_COUNT" = invalid ] \
      || [ "$PARTITION_INDEX" -gt "$PARTITION_COUNT" ]; then
      printf 'fm-lint.sh: --partition must be <k>of<n> with 1 <= k <= n, got %s.\n' "$PARTITION" >&2
      exit 2
    fi
    if [ "$FAST" -eq 1 ] || [ "$#" -gt 0 ]; then
      printf 'fm-lint.sh: --partition cannot combine with --fast or explicit paths.\n' >&2
      exit 2
    fi
    ;;
  *) printf 'fm-lint.sh: --partition must be <k>of<n>, got %s.\n' "$PARTITION" >&2; exit 2 ;;
esac

if [ "$FAST" -eq 1 ] && { [ "${GITHUB_ACTIONS:-}" = true ] || [ "${CI:-}" = true ]; }; then
  printf 'fm-lint.sh: --fast is local-only; CI uses full ShellCheck analysis.\n' >&2
  exit 2
fi

# fm_lint_changed_base_ref prints the ref to diff the working branch against:
# the local origin/main tracking ref when present, else local main. Returns
# nonzero when neither is resolvable, which the caller treats as "no
# merge-base found" and falls back to a full lint.
fm_lint_changed_base_ref() {
  if git rev-parse --verify -q origin/main >/dev/null 2>&1; then
    printf 'origin/main\n'
    return 0
  fi
  if git rev-parse --verify -q main >/dev/null 2>&1; then
    printf 'main\n'
    return 0
  fi
  return 1
}

# fm_lint_is_canonical_root tests membership in the canonical set (a direct
# *.sh child of bin/, bin/backends/, or tests/) without the shell case
# statement's non-pathname wildcard matching a path separator by accident.
fm_lint_is_canonical_root() {
  local path=$1 dir base
  case "$path" in
    */*) dir=${path%/*}; base=${path##*/} ;;
    *) dir=; base=$path ;;
  esac
  case "$base" in
    *.sh) : ;;
    *) return 1 ;;
  esac
  case "$dir" in
    bin|bin/backends|tests) return 0 ;;
    *) return 1 ;;
  esac
}

CHANGED_MODE=0
EXPLICIT_PATHS=0
FOLLOW_SOURCES=1
EXCLUDE_CODES=
fm_lint_collect_changed_roots() {  # <merge-base>
  local merge_base=$1 changed_path
  ROOTS=()
  while IFS= read -r -d '' changed_path; do
    fm_lint_is_canonical_root "$changed_path" || continue
    [ -f "$changed_path" ] || continue
    ROOTS+=("$changed_path")
  done < <(git diff --name-only --diff-filter=ACMR -z "$merge_base" -- 2>/dev/null | LC_ALL=C sort -z)
}

# git diff --name-only drops a rename's old path, and --diff-filter=ACMR drops
# deletions, so both upgrade checks walk name-status ACDMR and treat a rename
# or copy as both of its paths.
fm_lint_changed_paths() {  # <merge-base>
  local merge_base=$1 status p1 p2
  while IFS=$'\t' read -r status p1 p2; do
    [ -n "$status" ] || continue
    case "$status" in
      R*|C*)
        [ -n "$p1" ] && printf '%s\n' "$p1"
        [ -n "$p2" ] && printf '%s\n' "$p2"
        ;;
      *)
        [ -n "$p1" ] && printf '%s\n' "$p1"
        ;;
    esac
  done < <(git diff --name-status --diff-filter=ACDMR "$merge_base" -- 2>/dev/null)
}

# Changing the lint owner, its pinned installers, or the bounds watchdog is a
# definition change: a PR that only lists those files still needs the full
# canonical, source-aware gate rather than a changed-file subset. A delete or
# rename of any of those paths counts, including the old name of a rename.
fm_lint_is_definition_path() {  # <path>
  case "$1" in
    bin/fm-lint.sh|bin/fm-lint-workflows.sh|bin/fm-install-shellcheck.sh|bin/fm-install-actionlint.sh|bin/fm-timeout-lib.sh)
      return 0
      ;;
  esac
  return 1
}

fm_lint_definition_changed() {  # <merge-base>
  local merge_base=$1 path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    fm_lint_is_definition_path "$path" && return 0
  done < <(fm_lint_changed_paths "$merge_base")
  return 1
}

# A changed canonical file that another canonical script sources (via a
# `# shellcheck source=` directive) can introduce a ShellCheck finding only in
# that unchanged consumer. Changed-file lint would miss it and leave main's
# full gate red, so those PRs take the full set like a lint-definition change.
# Resolve targets lexically so a deleted or renamed-away helper still matches;
# walk the merge-base source graph when git can list that tree.
fm_lint_resolve_source_target() {  # <consumer> <target>
  local consumer=$1 target=$2 dir
  case "$target" in
    ''|/dev/null|/*) return 1 ;;
  esac
  case "$target" in
    */*)
      printf '%s\n' "$target"
      return 0
      ;;
  esac
  dir=$(dirname "$consumer")
  printf '%s/%s\n' "$dir" "$target"
}

fm_lint_source_targets_from_text() {
  awk '
    /^[[:space:]]*# shellcheck source=/ {
      target=$0
      sub(/^[[:space:]]*# shellcheck source=/, "", target)
      sub(/[[:space:]].*$/, "", target)
      print target
    }
  '
}

fm_lint_sourced_helper_changed() {  # <merge-base>
  local merge_base=$1 consumer target resolved changed consumers body
  changed=$(fm_lint_changed_paths "$merge_base") || return 1
  [ -n "$changed" ] || return 1
  consumers=$(git ls-tree -r --name-only "$merge_base" 2>/dev/null \
    | grep -E '^(bin/[^/]+\.sh|bin/backends/[^/]+\.sh|tests/[^/]+\.sh)$' || true)
  if [ -z "$consumers" ]; then
    consumers=$(printf '%s\n' bin/*.sh bin/backends/*.sh tests/*.sh)
  fi
  while IFS= read -r consumer; do
    [ -n "$consumer" ] || continue
    if ! body=$(git show "$merge_base:$consumer" 2>/dev/null); then
      [ -f "$consumer" ] || continue
      body=$(cat "$consumer")
    fi
    while IFS= read -r target; do
      resolved=$(fm_lint_resolve_source_target "$consumer" "$target") || continue
      [ "$resolved" != "$consumer" ] || continue
      printf '%s\n' "$changed" | grep -Fxq "$resolved" || continue
      return 0
    done < <(printf '%s\n' "$body" | fm_lint_source_targets_from_text)
  done <<EOF
$consumers
EOF
  return 1
}

if [ "$#" -gt 0 ]; then
  EXPLICIT_PATHS=1
  ROOTS=("$@")
else
  full_lint=1
  merge_base=
  want_changed=0
  if [ "$FORCE_CHANGED" -eq 1 ]; then
    want_changed=1
  elif [ -z "$PARTITION" ] && [ "${GITHUB_ACTIONS:-}" != true ] && [ "${CI:-}" != true ] \
    && command -v git >/dev/null 2>&1 \
    && git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    && [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" != main ]; then
    want_changed=1
  fi
  if [ "$want_changed" -eq 1 ]; then
    base_ref=$(fm_lint_changed_base_ref) || base_ref=
    [ -z "$base_ref" ] || merge_base=$(git merge-base "$base_ref" HEAD 2>/dev/null) || merge_base=
    if [ -n "$merge_base" ]; then
      if fm_lint_definition_changed "$merge_base"; then
        printf 'fm-lint.sh: lint definition files changed; using full canonical lint\n' >&2
        full_lint=1
      elif fm_lint_sourced_helper_changed "$merge_base"; then
        printf 'fm-lint.sh: a sourced helper changed; using full canonical lint\n' >&2
        full_lint=1
      else
        full_lint=0
      fi
    elif [ "$FORCE_CHANGED" -eq 1 ]; then
      printf 'fm-lint.sh: --changed needs a merge-base against origin/main or main.\n' >&2
      exit 2
    fi
  fi

  if [ "$full_lint" -eq 1 ]; then
    ROOTS=(bin/*.sh bin/backends/*.sh tests/*.sh)
  else
    CHANGED_MODE=1
    fm_lint_collect_changed_roots "$merge_base"
  fi
fi
if [ "$CHANGED_MODE" -eq 1 ] && [ "$FAST" -eq 0 ] && [ "$FORCE_CHANGED" -eq 0 ]; then
  FOLLOW_SOURCES=0
  EXCLUDE_CODES=$LOCAL_NOX_EXCLUDE
  ANALYSIS_MODE=local
fi
# Stable largest-first packing is shared by cross-runner partition selection
# and the two local workers. Weights are a scheduling proxy, never a skip rule.
TAB=$(printf '\t')
fm_lint_root_weights() {
  local index=1 path weight
  for path in "${ROOTS[@]}"; do
    case "$path" in
      *"$TAB"*|*$'\n'*)
        printf 'fm-lint.sh: paths containing tabs or newlines are not supported: %s\n' "$path" >&2
        return 2
        ;;
    esac
    weight=1
    if [ -f "$path" ]; then
      weight=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
    fi
    case "$weight" in ''|*[!0-9]*) weight=1 ;; esac
    printf '%s\t%s\t%s\n' "$weight" "$index" "$path"
    index=$((index + 1))
  done
}

if [ -n "$PARTITION" ] && [ "${#ROOTS[@]}" -gt 0 ]; then
  PARTITION_ROOTS=()
  partition_weights=$(fm_lint_root_weights) || exit $?
  while IFS="$TAB" read -r index path; do
    PARTITION_ROOTS+=("$path")
  done < <(printf '%s\n' "$partition_weights" | LC_ALL=C sort -t "$TAB" -k1,1nr -k2,2n | awk -F '\t' -v want="$PARTITION_INDEX" -v n="$PARTITION_COUNT" '
    {
      best = 1
      for (i = 2; i <= n; i++) {
        if (load[i] + 0 < load[best] + 0) best = i
      }
      load[best] += $1
      if (best == want) print $2 "\t" $3
    }
  ' | LC_ALL=C sort -t "$TAB" -k1,1n)
  if [ "${#PARTITION_ROOTS[@]}" -gt 0 ]; then
    ROOTS=("${PARTITION_ROOTS[@]}")
  else
    ROOTS=()
  fi
fi
ROOT_COUNT=${#ROOTS[@]}

if [ "$LIST_FILES" -eq 1 ]; then
  [ "$#" -eq 0 ] || {
    printf 'fm-lint.sh: --list-files does not accept explicit paths.\n' >&2
    exit 2
  }
  [ "$ROOT_COUNT" -eq 0 ] || printf '%s\n' "${ROOTS[@]}"
  exit 0
fi

if ! command -v shellcheck >/dev/null 2>&1; then
  printf 'fm-lint.sh: ShellCheck not found; install ShellCheck %s with bin/fm-install-shellcheck.sh <destination-directory> and put that directory on PATH.\n' \
    "$REQUIRED_SHELLCHECK" >&2
  exit 1
fi
unset SHELLCHECK_OPTS
SHELLCHECK_BIN=$(command -v shellcheck)
if ! PERL_BIN=$(command -v perl); then
  printf 'fm-lint.sh: perl is required for bounded worker cleanup.\n' >&2
  exit 127
fi
resolved=$("$SHELLCHECK_BIN" --version | awk '/^version:/ {print $2; exit}')
printf 'fm-lint.sh: ShellCheck %s (pinned %s)\n' "$resolved" "$REQUIRED_SHELLCHECK" >&2
if [ "$resolved" != "$REQUIRED_SHELLCHECK" ]; then
  printf 'fm-lint.sh: ShellCheck %s required for CI parity, found %s. Install %s with bin/fm-install-shellcheck.sh <destination-directory>.\n' \
    "$REQUIRED_SHELLCHECK" "$resolved" "$REQUIRED_SHELLCHECK" >&2
  exit 1
fi
if [ "$FAST" -eq 1 ]; then
  printf 'fm-lint.sh: fast local mode; ShellCheck extended analysis disabled\n' >&2
elif [ "$FOLLOW_SOURCES" -eq 0 ]; then
  printf 'fm-lint.sh: local changed-file mode; ShellCheck source following disabled\n' >&2
else
  printf 'fm-lint.sh: full ShellCheck extended analysis enabled\n' >&2
fi

if [ "$ROOT_COUNT" -eq 0 ]; then
  if [ -n "$PARTITION" ]; then
    printf 'fm-lint.sh: no lint targets in this partition\n'
  elif [ "$CHANGED_MODE" -eq 1 ]; then
    printf 'fm-lint.sh: no changed lint targets\n'
  else
    printf 'fm-lint.sh: no lint targets\n'
  fi
fi

if [ -n "$TELEMETRY" ]; then
  telemetry_parent=$(dirname "$TELEMETRY")
  [ -d "$telemetry_parent" ] || {
    printf 'fm-lint.sh: telemetry directory does not exist: %s\n' "$telemetry_parent" >&2
    exit 2
  }
fi

# Per-root bounded-execution envelope. Every root runs under a wall deadline
# and a memory ceiling. Under FM_LINT_REQUIRE_BOUNDS=1 the ceiling is the
# address-space limit below: the watchdog is probed and the host's acceptance
# of ulimit -v is checked before any root starts, and failed checks refuse
# with a named error, so a required-bounds run never lints uncapped. Otherwise
# the ceiling is the resident limit below, which macOS can enforce too.
ROOT_SECONDS=${FM_LINT_ROOT_SECONDS:-1200}
ROOT_GRACE=${FM_LINT_ROOT_GRACE:-5}
# 12 GiB of virtual address space per analysis process. ulimit -v caps
# address space, not resident memory; ShellCheck's GHC runtime reserves about
# a third of that space, leaving ~8 GiB usable heap per root. Before test
# source edges were cut, measured x86_64 demand reached 5.5-6 GiB per root;
# the 8 GiB address-space cap's ~5.33 GiB wall was insufficient.
# Those measurements do not describe the now-cut test roots. CI runs one root per
# lint job, so worst-case resident demand is ~8 GiB plus runner overhead,
# inside the 16 GiB runner. Local lint uses ROOT_RSS_KIB instead unless
# FM_LINT_REQUIRE_BOUNDS=1 is set. The header owns the permitted memory
# fallback and test source-boundary cuts.
# The roots sidecar records each root's peak RSS; roots peaking
# above about 3 GiB resident are reduction candidates,
# bin/fm-pending-reply-lib.sh first (its separate dedup fix is PR 5753).
ROOT_MEMORY_KIB=${FM_LINT_ROOT_MEMORY_KIB:-12582912}
# Local memory accounting (including macOS physical footprint) is owned by
# the header. The default gives two workers a combined 12 GiB ceiling,
# short of the compression and swap
# that stalled a 16 GiB host when two roots each grew past 8 GiB. Roots that
# need more, such as the heaviest production roots, take the same no-source
# retry they take in CI.
ROOT_RSS_KIB=${FM_LINT_ROOT_RSS_KIB:-6291456}
for bound_pair in \
  "FM_LINT_ROOT_SECONDS=$ROOT_SECONDS" \
  "FM_LINT_ROOT_GRACE=$ROOT_GRACE" \
  "FM_LINT_ROOT_MEMORY_KIB=$ROOT_MEMORY_KIB" \
  "FM_LINT_ROOT_RSS_KIB=$ROOT_RSS_KIB"; do
  case "${bound_pair#*=}" in
    ''|0*|*[!0-9]*)
      printf 'fm-lint.sh: %s must be a positive integer, got %s.\n' \
        "${bound_pair%%=*}" "${bound_pair#*=}" >&2
      exit 2
      ;;
  esac
done

BOUND_MECH=none
MEMORY_KIND=resident
MEMORY_LIMIT_KIB=$ROOT_RSS_KIB
if [ "$ROOT_COUNT" -gt 0 ] && [ "${FM_LINT_REQUIRE_BOUNDS:-0}" = 1 ]; then
  MEMORY_KIND=address-space
  MEMORY_LIMIT_KIB=$ROOT_MEMORY_KIB
  bounds_problems=()
  if declare -F fm_exec_timed >/dev/null 2>&1; then
    # perl is mandatory above, so fm_exec_timed always takes its perl watchdog.
    BOUND_MECH=perl
  else
    bounds_problems+=('bin/fm-timeout-lib.sh is missing beside fm-lint.sh, so no watchdog is available')
  fi
  if [ "$BOUND_MECH" != none ]; then
    # Exercise the real bound end to end before any root starts: a clean probe
    # must exit 0 and an over-deadline probe must come back as a timeout, so a
    # watchdog that cannot actually bound a command (a perl without
    # Time::HiRes, say) refuses the run here instead of failing every root at
    # run time.
    probe_rc=0
    ( fm_exec_timed 30 1 true ) >/dev/null 2>&1 || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
      bounds_problems+=("the timeout watchdog could not run a probe command (rc=$probe_rc)")
    else
      probe_rc=0
      ( fm_exec_timed 2 1 sleep 30 ) >/dev/null 2>&1 || probe_rc=$?
      case "$probe_rc" in
        124|137) : ;;
        *) bounds_problems+=("the timeout watchdog did not bound an over-deadline probe (rc=$probe_rc)") ;;
      esac
    fi
  fi
  ( ulimit -v "$ROOT_MEMORY_KIB" ) 2>/dev/null \
    || bounds_problems+=("per-root memory limit FM_LINT_ROOT_MEMORY_KIB=$ROOT_MEMORY_KIB KiB is not enforceable on this host (ulimit -v)")
  if [ "${#bounds_problems[@]}" -gt 0 ]; then
    for problem in "${bounds_problems[@]}"; do
      printf 'fm-lint.sh: bounds required but %s.\n' "$problem" >&2
    done
    printf 'fm-lint.sh: refusing to lint uncapped under FM_LINT_REQUIRE_BOUNDS=1.\n' >&2
    exit 2
  fi
elif [ "$ROOT_COUNT" -eq 0 ]; then
  :
elif declare -F fm_exec_timed >/dev/null 2>&1; then
  BOUND_MECH=perl
else
  printf 'fm-lint.sh: bin/fm-timeout-lib.sh is missing beside fm-lint.sh, so no watchdog can bound a root; refusing to lint unbounded.\n' >&2
  exit 2
fi

PROGRESS=0
if [ -n "$PARTITION" ]; then
  PROGRESS=1
fi

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-lint.XXXXXX") || exit 1
ACTIVE_PIDS=()
# shellcheck disable=SC2329 # Registered by the EXIT and signal traps below.
fm_lint_cleanup() {
  local pid
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -TERM -- "-$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -KILL -- "-$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP_ROOT"
}
trap fm_lint_cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

WEIGHTS="$TMP_ROOT/weights"
OUTPUT_DIR="$TMP_ROOT/output"
mkdir -p "$OUTPUT_DIR"

# The roots log is the retained per-root lifecycle sidecar; beside --telemetry
# it survives as ${TELEMETRY%.tsv}.roots.tsv even when a run is killed
# mid-flight.
if [ -n "$TELEMETRY" ]; then
  ROOTS_LOG=${TELEMETRY%.tsv}.roots.tsv
else
  ROOTS_LOG=$TMP_ROOT/roots.tsv
fi
: > "$ROOTS_LOG"
if [ "$BOUND_MECH" != none ]; then
  bounds_applied=1
  root_deadline_meta=$ROOT_SECONDS
  root_grace_meta=$ROOT_GRACE
  root_memory_meta=$MEMORY_LIMIT_KIB
  root_memory_kind_meta=$MEMORY_KIND
else
  bounds_applied=0
  root_deadline_meta=unbounded
  root_grace_meta=unbounded
  root_memory_meta=unbounded
  root_memory_kind_meta=unbounded
fi
{
  printf 'format\t%s\n' 'fm-lint-roots-v1'
  printf 'meta\t%s\t%s\n' 'shellcheck_version' "$resolved"
  printf 'meta\t%s\t%s\n' 'platform' "$(uname -s) $(uname -m)"
  printf 'meta\t%s\t%s\n' 'image_os' "${ImageOS:-unknown}"
  printf 'meta\t%s\t%s\n' 'image_version' "${ImageVersion:-unknown}"
  printf 'meta\t%s\t%s\n' 'mode' "$ANALYSIS_MODE"
  printf 'meta\t%s\t%s\n' 'partition' "${PARTITION:-all}"
  printf 'meta\t%s\t%s\n' 'jobs' "$JOBS"
  printf 'meta\t%s\t%s\n' 'bounds_enforced' "$bounds_applied"
  printf 'meta\t%s\t%s\n' 'root_deadline_seconds' "$root_deadline_meta"
  printf 'meta\t%s\t%s\n' 'root_kill_grace_seconds' "$root_grace_meta"
  printf 'meta\t%s\t%s\n' 'root_memory_limit_kib' "$root_memory_meta"
  printf 'meta\t%s\t%s\n' 'root_memory_limit_kind' "$root_memory_kind_meta"
  printf 'meta\t%s\t%s\n' 'timing_mechanism' "$BOUND_MECH"
} >> "$ROOTS_LOG"

SHARD_COUNT=2
worker=0
while [ "$worker" -lt "$SHARD_COUNT" ]; do
  : > "$TMP_ROOT/manifest.$worker"
  worker=$((worker + 1))
done

WORKER_LOADS=(0 0)
if [ "$ROOT_COUNT" -gt 0 ]; then
  fm_lint_root_weights > "$WEIGHTS" || exit $?

  # Largest-first deterministic greedy assignment balances the two worker
  # queues without affecting replay order. Direct bytes are a stable portable
  # proxy after the expensive dynamic adapter source fan-out is cut.
  LC_ALL=C sort -t "$TAB" -k1,1nr -k2,2n "$WEIGHTS" > "$WEIGHTS.sorted"
  while IFS="$TAB" read -r weight index path; do
    worker=0
    if [ "${WORKER_LOADS[1]}" -lt "${WORKER_LOADS[0]}" ]; then
      worker=1
    fi
    printf '%s\t%s\n' "$index" "$path" >> "$TMP_ROOT/manifest.$worker"
    WORKER_LOADS[worker]=$((WORKER_LOADS[worker] + weight))
  done < "$WEIGHTS.sorted"
  worker=0
  while [ "$worker" -lt "$SHARD_COUNT" ]; do
    LC_ALL=C sort -t "$TAB" -k1,1n "$TMP_ROOT/manifest.$worker" > "$TMP_ROOT/manifest.$worker.sorted"
    mv "$TMP_ROOT/manifest.$worker.sorted" "$TMP_ROOT/manifest.$worker"
    worker=$((worker + 1))
  done
else
  : > "$WEIGHTS"
fi

fm_lint_shellcheck_count() {
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x shellcheck 2>/dev/null | wc -l | tr -d '[:space:]'
  else
    printf 'unavailable'
  fi
}

fm_lint_load_average() {
  if [ -r /proc/loadavg ]; then
    awk '{print $1 "/" $2 "/" $3}' /proc/loadavg
  elif command -v sysctl >/dev/null 2>&1; then
    sysctl -n vm.loadavg 2>/dev/null | awk '{gsub(/[{}]/, ""); print $1 "/" $2 "/" $3}' || printf 'unavailable'
  else
    printf 'unavailable'
  fi
}

fm_lint_aggregate_cpu() {
  ps -A -o %cpu= 2>/dev/null | awk '{sum += $1} END {printf "%.2f", sum + 0}'
}

TELEMETRY_START_EPOCH=0
TELEMETRY_SHELLCHECK_START=unavailable
TELEMETRY_LOAD_START=unavailable
TELEMETRY_CPU_START=unavailable
if [ -n "$TELEMETRY" ]; then
  TELEMETRY_START_EPOCH=$(date +%s)
  TELEMETRY_SHELLCHECK_START=$(fm_lint_shellcheck_count)
  TELEMETRY_LOAD_START=$(fm_lint_load_average)
  TELEMETRY_CPU_START=$(fm_lint_aggregate_cpu)
fi

fm_lint_run_worker() {  # <worker-index>
  local worker_index=$1 manifest timing
  local -a worker_env
  manifest="$TMP_ROOT/manifest.$worker_index"
  timing="$TMP_ROOT/timing.$worker_index"
  worker_env=(
    FM_LINT_INTERNAL=1
    FM_LINT_INTERNAL_FAST="$FAST"
    FM_LINT_INTERNAL_FOLLOW_SOURCES="$FOLLOW_SOURCES"
    FM_LINT_INTERNAL_EXCLUDE="$EXCLUDE_CODES"
    FM_LINT_INTERNAL_BOUNDED="$BOUND_MECH"
    FM_LINT_INTERNAL_MEMORY_KIND="$MEMORY_KIND"
    FM_LINT_INTERNAL_MEMORY_KIB="$MEMORY_LIMIT_KIB"
    FM_LINT_INTERNAL_ROOT_SECS="$ROOT_SECONDS"
    FM_LINT_INTERNAL_GRACE="$ROOT_GRACE"
    FM_LINT_INTERNAL_ROOTS_LOG="$ROOTS_LOG"
    FM_LINT_INTERNAL_MODE="$ANALYSIS_MODE"
    FM_LINT_INTERNAL_PROGRESS="$PROGRESS"
    FM_LINT_SHELLCHECK="$SHELLCHECK_BIN"
    FM_LINT_PERL_BIN="$PERL_BIN"
  )
  if [ -n "$TELEMETRY" ] && [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        /usr/bin/time -lp -o "$timing" \
        env "${worker_env[@]}" \
        "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
    else
      exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        /usr/bin/time -f 'wall_seconds=%e\nuser_seconds=%U\nsystem_seconds=%S\nmax_rss_kib=%M' -o "$timing" \
        env "${worker_env[@]}" \
        "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
    fi
  else
    [ -z "$TELEMETRY" ] || printf 'timing_unavailable=1\n' > "$timing"
    exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
      env "${worker_env[@]}" \
      "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
  fi
}

fm_lint_start_worker() {
  fm_lint_run_worker "$1" &
  ACTIVE_PIDS+=("$!")
}

fm_lint_wait_workers() {
  local pid
  while [ "${#ACTIVE_PIDS[@]}" -gt 0 ]; do
    pid=${ACTIVE_PIDS[0]}
    wait "$pid" 2>/dev/null || true
    ACTIVE_PIDS=("${ACTIVE_PIDS[@]:1}")
  done
}

overall_rc=0
if [ "$ROOT_COUNT" -gt 0 ]; then
  if [ "$JOBS" -eq 1 ]; then
    worker=0
    while [ "$worker" -lt "$SHARD_COUNT" ]; do
      fm_lint_start_worker "$worker"
      fm_lint_wait_workers
      worker=$((worker + 1))
    done
  else
    worker=0
    while [ "$worker" -lt "$SHARD_COUNT" ]; do
      fm_lint_start_worker "$worker"
      worker=$((worker + 1))
    done
    fm_lint_wait_workers
  fi

  # Replay both stable shards in deterministic order and select the first nonzero
  # shard status. ShellCheck processes every root in a shard after earlier findings.
  worker=0
  while [ "$worker" -lt "$SHARD_COUNT" ]; do
    output="$OUTPUT_DIR/shard.$worker"
    [ ! -f "$output.out" ] || cat "$output.out"
    if [ -f "$output.rc" ]; then
      rc=$(cat "$output.rc" 2>/dev/null || printf '2')
      case "$rc" in ''|*[!0-9]*) rc=2 ;; esac
    else
      printf 'fm-lint.sh: worker produced no result for shard %s.\n' "$worker" >&2
      rc=2
    fi
    if [ "$overall_rc" -eq 0 ] && [ "$rc" -ne 0 ]; then
      overall_rc=$rc
    fi
    worker=$((worker + 1))
  done
fi

# Close the roots log with completion counts so a mid-run kill leaves
# begun-but-unfinished roots attributable by name. result_exit is appended
# after the purity and workflow checks so it records the run's final status.
if [ -s "$ROOTS_LOG" ]; then
  read -r roots_completed roots_unfinished roots_begun <<EOF
$(awk -F '\t' '
  $1 == "begin" { begun[$2 FS $3] = 1; total++ }
  $1 == "end" { ended[$2 FS $3] = 1; done_count++ }
  END { unfinished = 0; for (key in begun) if (!(key in ended)) unfinished++
        printf "%d %d %d\n", done_count + 0, unfinished, total + 0 }
' "$ROOTS_LOG")
EOF
  {
    printf 'meta\t%s\t%s\n' 'roots_begun' "$roots_begun"
    printf 'meta\t%s\t%s\n' 'roots_completed' "$roots_completed"
    printf 'meta\t%s\t%s\n' 'roots_unfinished' "$roots_unfinished"
  } >> "$ROOTS_LOG"
fi

purity_rc=0
fm_lint_run_backend_purity || purity_rc=$?
if [ "$overall_rc" -eq 0 ] && [ "$purity_rc" -ne 0 ]; then
  overall_rc=$purity_rc
fi
boundary_rc=0
fm_lint_run_test_source_boundary || boundary_rc=$?
if [ "$overall_rc" -eq 0 ] && [ "$boundary_rc" -ne 0 ]; then
  overall_rc=$boundary_rc
fi

if [ "$overall_rc" -eq 0 ]; then
  fm_lint_run_workflows || overall_rc=$?
else
  fm_lint_run_workflows || true
fi

if [ -n "$TELEMETRY" ]; then
  TELEMETRY_END_EPOCH=$(date +%s)
  TELEMETRY_SHELLCHECK_END=$(fm_lint_shellcheck_count)
  TELEMETRY_LOAD_END=$(fm_lint_load_average)
  TELEMETRY_CPU_END=$(fm_lint_aggregate_cpu)

  direct_lines=0
  if [ "$ROOT_COUNT" -gt 0 ]; then
    direct_lines=$(awk 'END {print NR + 0}' "${ROOTS[@]}" 2>/dev/null || printf 'unavailable')
  fi
  direct_bytes=0
  : > "$TMP_ROOT/content-cksums"
  : > "$TMP_ROOT/source-targets"
  source_directives=0
  source_boundaries=0
  source_followed=0
  awk -F '\t' '$1 == "end" && $12 == 0 { print $2 }' "$ROOTS_LOG" > "$TMP_ROOT/no-source-indices"
  root_index=0
  if [ "$ROOT_COUNT" -gt 0 ]; then
    for path in "${ROOTS[@]}"; do
      root_index=$((root_index + 1))
      if [ -f "$path" ]; then
        bytes=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
        case "$bytes" in ''|*[!0-9]*) bytes=0 ;; esac
        direct_bytes=$((direct_bytes + bytes))
        cksum "$path" >> "$TMP_ROOT/content-cksums" 2>/dev/null || true
        awk '
          /^[[:space:]]*# shellcheck source=/ {
            target=$0
            sub(/^[[:space:]]*# shellcheck source=/, "", target)
            sub(/[[:space:]].*$/, "", target)
            print target
          }
        ' "$path" > "$TMP_ROOT/root-source-targets"
        cat "$TMP_ROOT/root-source-targets" >> "$TMP_ROOT/source-targets"
        if [ "$FOLLOW_SOURCES" -eq 1 ] \
          && ! grep -qx "$root_index" "$TMP_ROOT/no-source-indices"; then
          followed_here=$(grep -cv '^/dev/null$' "$TMP_ROOT/root-source-targets" || true)
          source_followed=$((source_followed + followed_here))
        fi
      fi
    done
  fi
  source_directives=$(wc -l < "$TMP_ROOT/source-targets" | tr -d '[:space:]')
  source_boundaries=$(grep -c '^/dev/null$' "$TMP_ROOT/source-targets" 2>/dev/null || true)
  case "$source_boundaries" in ''|*[!0-9]*) source_boundaries=0 ;; esac
  source_targets=$(LC_ALL=C sort -u "$TMP_ROOT/source-targets" | wc -l | tr -d '[:space:]')
  content_cksum=$(cksum "$TMP_ROOT/content-cksums" | awk '{print $1 "-" $2}')
  git_head=$(git rev-parse HEAD 2>/dev/null || printf 'unavailable')

  if [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      timing_summary=$(awk '
        /^real / {wall += $2; if ($2 > max_wall) max_wall=$2}
        /^user / {user += $2}
        /^sys / {sys_cpu += $2}
        /maximum resident set size/ {
          rss=$1 / 1024
          rss_sum += rss
          if (rss > max_rss) max_rss=rss
        }
        END {printf "%.2f %.2f %.2f %.0f %.0f %.2f", user, sys_cpu, wall, max_rss, rss_sum, max_wall}
      ' "$TMP_ROOT"/timing.*)
    else
      timing_summary=$(awk -F= '
        $1 == "wall_seconds" {wall += $2; if ($2 > max_wall) max_wall=$2}
        $1 == "user_seconds" {user += $2}
        $1 == "system_seconds" {sys_cpu += $2}
        $1 == "max_rss_kib" {rss_sum += $2; if ($2 > max_rss) max_rss=$2}
        END {printf "%.2f %.2f %.2f %.0f %.0f %.2f", user, sys_cpu, wall, max_rss, rss_sum, max_wall}
      ' "$TMP_ROOT"/timing.*)
    fi
    read -r timing_user timing_system timing_worker_wall max_worker_rss worker_rss_sum max_worker_wall <<EOF
$timing_summary
EOF
  else
    timing_user=unavailable
    timing_system=unavailable
    timing_worker_wall=unavailable
    max_worker_rss=unavailable
    worker_rss_sum=unavailable
    max_worker_wall=unavailable
  fi

  telemetry_tmp="$TMP_ROOT/telemetry.tsv"
  {
    printf 'format\tfm-lint-telemetry-v1\n'
    printf 'git_head\t%s\n' "$git_head"
    printf 'content_cksum\t%s\n' "$content_cksum"
    printf 'shellcheck_version\t%s\n' "$resolved"
    printf 'analysis_mode\t%s\n' "$ANALYSIS_MODE"
    printf 'partition\t%s\n' "${PARTITION:-all}"
    printf 'jobs\t%s\n' "$JOBS"
    printf 'root_bounds_enforced\t%s\n' "$bounds_applied"
    printf 'root_deadline_seconds\t%s\n' "$root_deadline_meta"
    printf 'root_kill_grace_seconds\t%s\n' "$root_grace_meta"
    printf 'root_memory_limit_kib\t%s\n' "$root_memory_meta"
    printf 'root_memory_limit_kind\t%s\n' "$root_memory_kind_meta"
    printf 'root_timing_mechanism\t%s\n' "$BOUND_MECH"
    printf 'root_count\t%s\n' "$ROOT_COUNT"
    printf 'direct_lines\t%s\n' "$direct_lines"
    printf 'direct_bytes\t%s\n' "$direct_bytes"
    printf 'source_directives\t%s\n' "$source_directives"
    printf 'source_boundary_directives\t%s\n' "$source_boundaries"
    printf 'source_followed_directives\t%s\n' "$source_followed"
    printf 'source_target_count\t%s\n' "$source_targets"
    printf 'shard_1_weight_bytes\t%s\n' "${WORKER_LOADS[0]}"
    printf 'shard_2_weight_bytes\t%s\n' "${WORKER_LOADS[1]:-0}"
    printf 'wall_seconds\t%s\n' "$((TELEMETRY_END_EPOCH - TELEMETRY_START_EPOCH))"
    printf 'worker_wall_sum_seconds\t%s\n' "$timing_worker_wall"
    printf 'max_worker_wall_seconds\t%s\n' "$max_worker_wall"
    printf 'user_seconds\t%s\n' "$timing_user"
    printf 'system_seconds\t%s\n' "$timing_system"
    printf 'max_worker_rss_kib\t%s\n' "$max_worker_rss"
    printf 'worker_rss_sum_kib\t%s\n' "$worker_rss_sum"
    printf 'shellcheck_processes_start\t%s\n' "$TELEMETRY_SHELLCHECK_START"
    printf 'shellcheck_processes_end\t%s\n' "$TELEMETRY_SHELLCHECK_END"
    printf 'load_average_start\t%s\n' "$TELEMETRY_LOAD_START"
    printf 'load_average_end\t%s\n' "$TELEMETRY_LOAD_END"
    printf 'aggregate_cpu_percent_start\t%s\n' "$TELEMETRY_CPU_START"
    printf 'aggregate_cpu_percent_end\t%s\n' "$TELEMETRY_CPU_END"
    printf 'result_exit\t%s\n' "$overall_rc"
  } > "$telemetry_tmp"
  if ! mv -f "$telemetry_tmp" "$TELEMETRY"; then
    printf 'fm-lint.sh: could not write telemetry to %s.\n' "$TELEMETRY" >&2
    [ "$overall_rc" -ne 0 ] || overall_rc=2
  fi
fi

if [ -s "$ROOTS_LOG" ]; then
  printf 'meta\t%s\t%s\n' 'result_exit' "$overall_rc" >> "$ROOTS_LOG"
fi

exit "$overall_rc"
