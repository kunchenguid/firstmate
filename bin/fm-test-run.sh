#!/usr/bin/env bash
# fm-test-run.sh - single owner of Firstmate's behavior-test runner, lane
# composition for portable CI shards, local --jobs for proven-concurrent work,
# timing markers, and the complete-regression coverage guard.
#
# Selection modes (exactly one of: --all, --family, --changed, --lane,
# --proven-isolated, or script paths):
#   fm-test-run.sh --all
#   fm-test-run.sh --family <name>
#   fm-test-run.sh --changed [--base <git-ref>]
#   fm-test-run.sh --lane portable-parallel-1|portable-parallel-2|portable-serial
#   fm-test-run.sh --lane portable-serial-<k>of<n>   (one CI serial shard)
#   fm-test-run.sh --proven-isolated
#   fm-test-run.sh tests/<name>.test.sh [more scripts...]
#
# Inspection (no execution):
#   fm-test-run.sh --list --all
#   fm-test-run.sh --list --family <name>
#   fm-test-run.sh --list --lane portable-parallel-1
#   fm-test-run.sh --list-scheduled --family <name>
#   fm-test-run.sh --list-scheduled --lane portable-parallel-1
#   fm-test-run.sh --list-families
#   fm-test-run.sh --list-concurrent-safe-families
#   fm-test-run.sh --concurrent-safe-family-jobs-max <name>
#   fm-test-run.sh --list-lanes
#   fm-test-run.sh --check-coverage
#
# Aggregation (no suite execution):
#   fm-test-run.sh --aggregate-json <out.json> <lane.json> [more lane.json...]
#
# Options:
#   --json <path>   write a deterministic timing artifact after the run. Each
#                   script record carries its family, expected gate-skip class,
#                   exit, duration, whether it gate-skipped, and the reason it
#                   gave (empty when it ran), so a lane can say which harness or
#                   tool this host could not exercise.
#   --list          print selected script paths (one per line) and exit 0
#   --list-scheduled
#                   print selected paths longest-hint-first and exit 0.
#                   Only --lane portable-parallel-1 or portable-parallel-2 uses
#                   parallel hints, falling back to serial weights if missing.
#                   Every other selection uses serial weights alone.
#                   Equal weights are ordered by path under LC_ALL=C.
#   --base <ref>    with --changed, compare against this ref (default: origin/main)
#   --exclude-family <name>
#                   drop scripts whose primary family matches <name> after selection
#                   (repeatable; portable CI lanes exclude real-herdr-gated so the
#                   dedicated required Herdr lane owns that coverage)
#   --fail-on-gate-skip <token>
#                   after each script, fail the run if any output line contains
#                   "skip: <token>" (e.g. --fail-on-gate-skip 'herdr not found').
#                   The required Herdr CI lane uses this so a missing pin cannot
#                   silently pass as a gate skip.
#   --jobs N        run the selected scripts with up to N concurrent workers.
#                   Plain --changed and a plain list of script paths use
#                   min(4, cpus) workers when multiple selected scripts are
#                   admissible; --lane, --family, and --all stay serial unless
#                   asked for concurrency explicitly.
#                   N>1 is allowed only when every selected script is proven
#                   safe to run concurrently: individually in the proven-isolated
#                   set (bin/fm-test-isolation-proof.sh --list), or in a family
#                   carrying a recorded concurrent proof
#                   (list_concurrent_safe_families below). Overall cap is 8;
#                   family proofs may impose a lower cap. Individually proven
#                   scripts share one phase; scripts admitted only by a family
#                   proof run in a separate phase for each family. Concurrent
#                   phases use serial weights, longest-hint-first. Unproven stateful
#                   scripts run serially after all concurrent phases. Default is
#                   1 (serial) except for plain --changed and a plain list of
#                   script paths, which use the bounded automatic scheduler.
#   --per-script-timeout-secs N
#                   terminate a script that runs longer than N seconds and
#                   record it as exit 124. Outside --changed, queued runs
#                   default to 900s and direct runs have no per-script limit.
#                   Pass 0 to disable this limit outside --changed.
#                   --max-wall-ms is checked after the run and so cannot catch
#                   a hang on its own. With a bound set, external interruption
#                   cleanup is outside this runner's guarantee; the configured
#                   bound remains authoritative.
#   --suite-timeout-secs N
#                   bound the whole run by wall clock: every script gets at
#                   most the time left until N seconds after the runner
#                   started, a script still running then is terminated and
#                   recorded as exit 124, and a script not yet started is not
#                   started and is recorded as exit 124 too (0 disables, the
#                   default outside --changed). Counted from this runner's own
#                   start, after any test-queue admission. A --changed run
#                   selects its files, primary-checkout check included, under
#                   the same bound, its time left rounded up to whole seconds:
#                   a selection still running at the bound is stopped,
#                   nothing starts, and the run fails as one that executed no
#                   test. A failed git listing stops the selection with exit 2.
#   --max-wall-ms N fail the run when its measured invocation wall clock exceeds
#                   N milliseconds, including an empty selection. It is
#                   evaluated after selection and suite execution and cannot
#                   interrupt a running script; per-script hangs are
#                   bounded by --per-script-timeout-secs. Pathological output
#                   sinks that block finalization are explicitly out of scope.
#   -h, --help      print this header
#
# --changed is always bounded. Its default is 300s per script for direct runs
# and 900s for queued runs. An explicit 0 uses 300s. The default suite limit
# is 900s (also used for --suite-timeout-secs 0). With the default
# per-script bound, only a script on the explicit changed_long_script_runtimes
# allowlist, each entry a recorded successful runtime above 300s, gets the
# suite bound as its own; the scheduling weight tables never set a bound, and
# a positive --per-script-timeout-secs applies to every script alike.
# Reaching either bound does not prove a hang.
#
# Per-script machine-parseable markers (stdout):
#   FM_TEST_BEGIN <iso8601> <script> family=<family> expected_gate_skip=<class>
#   FM_TEST_END <iso8601> <script> exit=<code> duration_ms=<n> gate_skip=<true|false> [timed_out=<true|false>]
#
# After all scripts (stdout):
#   FM_TEST_SUMMARY total=<n> failed=<n> skipped_gate=<n> [timed_out=<n>] duration_ms=<n>
#   FM_TEST_SUMMARY_FAMILY family=<name> count=<n> duration_ms=<n> failed=<n> [timed_out=<n>]
#   FM_TEST_SLOWEST rank=<k> script=<path> duration_ms=<n>
#   FM_TEST_BUDGET max_wall_ms=<n> duration_ms=<n>   (only with --max-wall-ms)
# Queued runs use timed_out instead of failed for scripts a deadline stops
# or prevents from starting. A script's own exit 124 still counts as failed.
# The same fields appear in queued JSON results. Aggregate summaries include
# timed_out when any input reports it. Direct runs omit the field and count
# timeouts under failed. Both kinds of run exit non-zero on timeout.
#
# Placement refusal:
#   A task worker is assigned an isolated worktree, and that placement is
#   checked only when its task starts. When FM_TASK_ID marks such a worker and
#   this runner resolves to the repository's PRIMARY checkout, every executing
#   mode refuses before selecting a suite: the suite creates and switches
#   branches, and the primary is the checkout every linked worktree resolves
#   against. Inspection modes execute nothing and stay available, and a run with
#   no FM_TASK_ID set is unchanged.
#
# Machine-wide admission:
#   A broad selection (--all, --family, --lane, --proven-isolated) that would
#   execute at least one script waits in the machine-wide test line
#   (bin/fm-test-queue.sh, which owns the line, its slots, and its load ceiling)
#   before it runs: the runner re-executes itself as that queue's served
#   command, labelled with its selection. A targeted selection (--changed or
#   script paths) runs at once, so prompt validation never waits behind a broad
#   suite. Inspection modes, refusals, and an empty selection never queue.
#   A run that already holds a served ticket (FM_TEST_QUEUE_HELD) is admitted by
#   the queue's own nesting rule, so wrapping this runner in
#   `fm-test-queue.sh run --` stays correct and never takes a second ticket.
#   Inside a served ticket the run uses at most 2 concurrent inner scripts:
#   a larger automatic or explicit --jobs is lowered to 2 after the --jobs
#   admission checks above have passed, and the timing artifact records the
#   lowered count. A runner started by one of this runner's own scripts
#   (FM_TEST_RUN_INNER, exported to every script it runs) leaves admission,
#   that cap, and the queued timeout policy above to the outer run.
#   The served command names its interpreter as plain `bash`, so a run the
#   queue offloads to another host finds that host's own Bash; the Bash 5
#   re-exec above then applies there. A run given --json is never offloaded:
#   it may still wait in the local line, but it always runs on this machine, so
#   the timing artifact lands at the path the caller named.
#   FM_TEST_RUN_QUEUE selects admission: auto (default) queues broad
#   selections except on a GitHub Actions runner (GITHUB_ACTIONS=true), whose
#   dedicated machine needs no shared line; off runs them at once. Any other
#   value is a usage error. When admission applies but
#   bin/fm-test-queue.sh is missing beside this runner, the run refuses instead
#   of bypassing the line. A queued run exits with the queue's status: the
#   suite's own, 125 when the queue cannot run it, or 128+N for a signal.
#
# Exit status is non-zero if any selected script exits non-zero, a configured
# --fail-on-gate-skip token appears, the measured duration exceeds
# --max-wall-ms, timing-artifact finalization fails, a concurrent worker
# violates its isolation check, or the run executed no test. Other gate skips
# (first meaningful line matching ^skip:) remain successful and are counted as
# skipped_gate; each one is logged with its reason and recorded in the timing
# artifact. A run executed no test when every selected script gate-skipped or
# was not started under --suite-timeout-secs, or when the selection is empty:
# a run that executed no test cannot pass, so it exits 1. The one exception is
# a documentation-only --changed run: when every changed file is README.md,
# LICENSE, assets/*, docs/* or .gitignore that maps to no test, the run prints
# one line saying so and exits 0, unless it exceeded --max-wall-ms.
#
# expected_gate_skip classes name why a family is allowed to skip: herdr (the
# pinned real-Herdr lane), optional-binary (a backend whose binary is optional),
# live-capability (a live-harness guard governed by fm_live_gate, which records
# unavailable tools and explicit policy skips; see tests/lib.sh), or none.
#
# Every selected script runs isolated from the host's global and system Git
# configuration, including one that sources no test helper of its own;
# tests/git-config-helpers.sh owns that contract and its limits.
#
# Every selected script also runs in a process group of its own, apart from the
# runner's, with or without a per-script bound. A signal a script sends to its
# own group therefore reaches neither this runner nor whatever started it.
# Without a bound the runner shell that started the script owns that group
# (run_script_group); under --jobs that shell is the script's worker, not the
# runner process itself. The owning shell passes INT, HUP and TERM on to the
# group, the group ends when that shell is killed without releasing it, a
# script that finishes on its own keeps whatever it left running, and a
# terminal stdin is replaced by /dev/null while a redirected stdin is kept.
# With a bound, bin/fm-timeout-lib.sh owns the group and the bound is what ends
# it. Native Windows Bash layers are the exception: there an unbounded script
# runs in the runner's own group.
#
# Family labels, the changed-file map, and production portable-shard composition
# live in this script only (one owner). The proven-isolated candidate set remains
# owned by bin/fm-test-isolation-proof.sh; portable parallel shards are a
# duration-balanced partition of that exact set, packed from the measured hints
# in portable_parallel_weight_hints (see docs/fm-test-portable-shards.md).
# --check-coverage reports parallel_max_ms (the larger lane hint sum),
# parallel_imbalance_ms (the absolute difference between the sums), and
# parallel_unhinted (the number of members missing a parallel hint).
# These sums exclude unhinted members and are estimates, not measured job wall
# times. Missing parallel hints are reported without failing this guard.
#
# portable-serial stays strictly serial. Its CI shards (portable-serial-<k>of<n>)
# split it across separate runners, so two of its stateful scripts still never
# share a machine. This script owns <n>: a lane whose <n> disagrees with the
# configured shard count is refused, so a CI matrix cannot silently drop a shard.
# --check-coverage also reports serial_max_ms (largest packed hint sum excluding
# over-budget single-script shards, including default weights) and
# serial_budget_ms (the 13-minute packing target), refusing a split above that
# target. A shard whose one script alone exceeds the target cannot be packed
# smaller, so it is accepted, named on stderr, and counted as serial_oversized;
# only splitting that script shrinks it. Neither figure is an execution timeout
# or proof of observed headroom: refresh growing files from CI measurements.
# --changed is conservative: it over-selects related families rather than
# under-selecting, and never expands to the complete suite unless --all. The one
# place it is deliberately narrow is a bin/ path with no curated family: a test
# that names it is selected as that SCRIPT, because the reference is per-script
# evidence. Consumer bin/ scripts still resolve through the curated map, so
# recorded family-level coupling still expands to the whole family.
# tests/lib.sh, tests/fixtures.sh, tests/*-helpers.sh, tests/*-common.sh and
# tests/*-fixture.sh are shared files that map to the suites naming them; a
# fixture under tests/fixtures/<dir>/ or a recorded capture under
# tests/captures/<dir>/ is mapped by that directory instead. Curated family
# arms above those also name individual tests/ files explicitly.
set -eu

# Under Bash older than 5 (stock macOS /bin/bash 3.2), re-exec the runner once
# under the first Bash 5+ found at FM_TEST_RUN_BASH5_CANDIDATE (when
# FM_TEST_SEAM=1), /opt/homebrew/bin/bash, or /usr/local/bin/bash, so
# EPOCHREALTIME timing and the faster builtins apply; with none found the
# runner continues on the current Bash. FM_TEST_RUN_NO_REEXEC=1 disables the
# re-exec. The FM_TEST_RUN_BASH_REEXEC marker stops a loop and is unset
# afterwards so test children that invoke the runner re-exec on their own.
if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ] && [ -z "${FM_TEST_RUN_BASH_REEXEC:-}" ] && [ -z "${FM_TEST_RUN_NO_REEXEC:-}" ]; then
  _fm_seam_bash5=''
  [ "${FM_TEST_SEAM:-0}" = 1 ] && _fm_seam_bash5=${FM_TEST_RUN_BASH5_CANDIDATE:-}
  for _fm_bash_candidate in "$_fm_seam_bash5" /opt/homebrew/bin/bash /usr/local/bin/bash; do
    [ -n "$_fm_bash_candidate" ] && [ -x "$_fm_bash_candidate" ] || continue
    # shellcheck disable=SC2016
    if "$_fm_bash_candidate" -c '[ "${BASH_VERSINFO[0]:-0}" -ge 5 ]' 2>/dev/null; then
      unset _fm_seam_bash5
      FM_TEST_RUN_BASH_REEXEC=1 exec "$_fm_bash_candidate" "$0" "$@"
    fi
  done
  unset _fm_seam_bash5 _fm_bash_candidate
fi
unset FM_TEST_RUN_BASH_REEXEC

now_ms() {
  local rt sec frac
  rt=${EPOCHREALTIME:-}
  if [ -n "$rt" ]; then
    sec=${rt%%[.,]*}
    frac=${rt#*[.,]}
    frac="${frac}000"
    printf '%s\n' "$((sec * 1000 + 10#${frac:0:3}))"
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print(int(time.time() * 1000))'
  else
    echo $(($(date +%s) * 1000))
  fi
}

RUN_STARTED_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RUN_STARTED_MS=$(now_ms)

ROOT="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SELF="$ROOT/bin/$(basename "${BASH_SOURCE[0]}")"
ORIG_ARGS=("$@")
cd "$ROOT" || exit 1

MODE=
LIST_ONLY=0
LIST_SCHEDULED=0
LIST_FAMILIES=0
LIST_CONCURRENT_SAFE_FAMILIES=0
LIST_LANES=0
CHECK_COVERAGE=0
AGGREGATE_OUT=
FAMILY=
LANE=
BASE_REF=origin/main
JSON_PATH=
SCRIPTS=()
EXCLUDE_FAMILIES=()
FAIL_ON_GATE_SKIP=
JOBS=1
JOBS_EXPLICIT=0
JOBS_MAX=8
# Concurrent inner scripts allowed inside one served test-queue slot (header
# "Machine-wide admission").
SLOT_JOBS_MAX=2
MAX_WALL_MS=
PER_SCRIPT_TIMEOUT_SECS=0
PER_SCRIPT_TIMEOUT_EXPLICIT=0
QUEUE_DEFAULT_PER_SCRIPT_TIMEOUT_SECS=900
SUITE_TIMEOUT_SECS=0
# The bounds --changed applies when its caller gives none (header "--changed is
# always bounded"). Without them a wedged selection waited on one script after
# another, each under its own long bound, for hours. They are guards, not speed
# controls: a HUNG script becomes a bounded failure, and the whole selection
# ends within the suite bound plus a few seconds of termination grace. A script
# on the changed_long_script_runtimes allowlist gets the suite bound as its own
# instead, so a suite recorded above the default is not failed for its usual
# length.
CHANGED_DEFAULT_TIMEOUT_SECS=300
CHANGED_DEFAULT_SUITE_TIMEOUT_SECS=900
# 1 when --changed applied its default per-script bound, which is when the
# changed_long_script_runtimes allowlist applies.
CHANGED_LONG_SCRIPT_EXCEPTION=0
# 1 when the --changed file selection reached the suite bound before it
# finished, and 1 when every changed file is documentation the selection maps
# to no test (header "Exit status").
SELECTION_TIMED_OUT=0
DOCS_ONLY_SELECTION=0
TIMEOUT_LIB_LOADED=0

# Source bin/fm-timeout-lib.sh once, for the selection bound and the script
# bounds alike.
load_timeout_lib() {
  [ "$TIMEOUT_LIB_LOADED" -eq 0 ] || return 0
  [ -r "$ROOT/bin/fm-timeout-lib.sh" ] || die "per-script timeout helper not found: bin/fm-timeout-lib.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$ROOT/bin/fm-timeout-lib.sh"
  TIMEOUT_LIB_LOADED=1
}

# How many separate-runner shards the portable serial remainder splits into.
# One owner: CI lane names carry this count and are refused when they disagree.
PORTABLE_SERIAL_SHARDS=29

# Fixed balance estimate for a portable-serial script with no measurement.
# Replace it with a measured hint when CI timing becomes available.
PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=45000

# Packing target, not an execution timeout: leave two minutes below the
# fifteen-minute healthy-lane target for setup and runtime variance. --check-coverage refuses a
# multi-script serial shard above this target; refresh hints or rebalance instead.
PORTABLE_SERIAL_MAX_WEIGHT_MS=780000

# Largest share of the serial lane allowed to run on the default weight above.
# Hints are what keep the shards balanced, so once too much of the lane is
# unmeasured the balance is guesswork and one shard can reach its CI job cap
# while another sits idle. The coverage guard refuses past this share, which
# leaves room for newly added tests while making a stale hint table fail loudly
# instead of silently. docs/fm-test-portable-shards.md owns the refresh.
PORTABLE_SERIAL_MAX_UNHINTED_PERCENT=15

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0" >&2
}

die() {
  printf 'fm-test-run: %s\n' "$*" >&2
  exit 2
}

log() {
  printf 'fm-test-run: %s\n' "$*" >&2
}

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# Enforce the placement refusal described in this script's header.
#
# The primary checkout is the working tree whose own git dir IS the repository's
# common git dir; every linked worktree has a git dir under it instead. That is
# the same predicate bin/fm-spawn.sh uses to keep a launch out of the primary,
# and unlike comparing top-level paths it still holds when the primary is
# reached through a different path. When git resolves neither directory - a
# non-repository fixture, a detached copy - nothing proves this is the primary,
# so the run proceeds.
refuse_primary_checkout_for_task() {
  local task_id git_dir common_dir top
  task_id=${FM_TASK_ID:-}
  [ -n "$task_id" ] || return 0
  git_dir=$(git -C "$ROOT" rev-parse --absolute-git-dir 2>/dev/null) \
    && git_dir=$(cd "$git_dir" 2>/dev/null && pwd -P) || git_dir=
  common_dir=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    && common_dir=$(cd "$common_dir" 2>/dev/null && pwd -P) || common_dir=
  [ -n "$git_dir" ] && [ -n "$common_dir" ] || return 0
  [ "$git_dir" = "$common_dir" ] || return 0
  top=$(cd "$ROOT" && pwd -P)
  die "refusing to run in the repository primary checkout $top while FM_TASK_ID=$task_id is set; run from the assigned task worktree instead"
}

cpu_count() {
  local n
  n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$n" in
    ''|*[!0-9]*) n=1 ;;
  esac
  [ "$n" -ge 1 ] || n=1
  printf '%s\n' "$n"
}

# Primary family for one tests/*.test.sh basename. Unmapped scripts are
# unclassified so new tests are still runnable and visible in summaries.
#
# `standalone` is the residual family: scripts that belong to no subsystem
# family above but each own their own surface. Its membership is enumerated
# rather than inherited from the `*)` catch-all precisely because the catch-all
# also swallows every test nobody has classified yet. Keeping the two separate
# is what lets `standalone` carry a concurrent proof while a brand-new test
# lands in `unclassified` and stays serial until someone proves it.
family_for_basename_var() {
  case "$1" in
    fm-arm-pretool-check.test.sh|fm-ask-user-authority.test.sh|\
    fm-bearings-board.test.sh|\
    fm-brief.test.sh|fm-dod-lib.test.sh|fm-goal-integrity.test.sh|fm-merge-local.test.sh|fm-vendor-auth-probe.test.sh|\
    fm-calm-pi-extension.test.sh|fm-cd-pretool-check.test.sh|\
    fm-classify-decision-key.test.sh|\
    fm-composer-ghost.test.sh|fm-composer-lib.test.sh|fm-context-reading.test.sh|\
    fm-cpu-helper.test.sh|fm-crew-state.test.sh|fm-captain-hold-lifecycle.test.sh|\
    fm-agent-kit-pin.test.sh|fm-documentation-audiences.test.sh|fm-ensure-agents-md.test.sh|fm-forge-detect.test.sh|fm-formal-fleet-lock.test.sh|fm-grok-harness.test.sh|\
    fm-fork-free-helpers.test.sh|\
    fm-harness-precedence.test.sh|fm-install-herdr.test.sh|\
    fm-kimi-harness.test.sh|fm-devin-harness.test.sh|fm-commandcode-harness.test.sh|fm-cortex-harness.test.sh|fm-muse-harness.test.sh|fm-rovo-harness.test.sh|fm-agy-harness.test.sh|fm-droid-harness.test.sh|fm-omp-harness.test.sh|fm-polytoken-harness.test.sh|fm-herdr-lab.test.sh|fm-herdr-owned-xdg.test.sh|fm-lint.test.sh|\
    fm-lint-workflows.test.sh|\
    fm-operational-input.test.sh|fm-pi-primary-types.test.sh|fm-read-repetition.test.sh|\
    fm-calm-claude-mod.test.sh|\
    fm-harness-adapter-references.test.sh|fm-project-mode.test.sh|fm-park.test.sh|fm-parser-properties.test.sh|\
    fm-send-popup-settle.test.sh|fm-send-settle.test.sh|fm-state-verify.test.sh|\
    fm-subagent-pretool-check.test.sh|fm-pstack-verify-hook.test.sh|\
    fm-supervision-instructions.test.sh|fm-task-delivery.test.sh|\
    fm-timeout-lib.test.sh|fm-bash-compat.test.sh|fm-quiet-hours.test.sh|\
    fm-tmux-submit-busy.test.sh|fm-trace-context-lib.test.sh|\
    fm-transition-lib.test.sh|\
    fm-test-run.test.sh|fm-test-isolation-proof.test.sh|fm-test-tap-verify.test.sh|\
    fm-ci-select.test.sh|fm-ci-workflow.test.sh|\
    fm-usage-limit-pane-pending.test.sh)
      REPLY_FAMILY=pure-contract-unit
      ;;
    fm-daemon.test.sh|fm-guard-stale-banner.test.sh|fm-pi-watch-extension.test.sh|\
    fm-session-lock-ancestry.test.sh|fm-cursor-primary.test.sh|fm-agy-primary.test.sh|fm-secondmate-inbox-guard.test.sh|\
    fm-parent-channel-scan-exclusion.test.sh|\
    fm-supervision-events.test.sh|fm-turnend-guard.test.sh|fm-wake-daemon-lifecycle-e2e.test.sh|\
    fm-wake-drain-unread-status.test.sh|\
    fm-tool-update-check.test.sh|\
    fm-mail.test.sh|fm-mail-check.test.sh|\
    fm-turnend-foreign-owner-arm-fix.test.sh|\
    fm-wake-queue.test.sh|fm-wake-ledger.test.sh|fm-watch-arm.test.sh|fm-watch-checkpoint.test.sh|fm-watch-recovery-loop.test.sh|\
    fm-watch-inbox-meta.test.sh|fm-watch-open-decisions.test.sh|fm-watch-stale-backoff.test.sh|\
    fm-watch-triage.test.sh|fm-watch-triage-pause.test.sh|fm-watch-triage-wedge-defer.test.sh|fm-watch-triage-fork.test.sh|fm-task-inbox.test.sh|fm-watch-inbox-recovery.test.sh|\
    fm-watcher-lock.test.sh|fm-inactive-reconcile.test.sh|fm-pr-behind.test.sh|fm-watch-wedge-cap.test.sh|\
    fm-watch-wedge-cap-unconfigured-parity.test.sh|fm-supervision-bounds.test.sh|fm-watcher-replacement.test.sh|\
    fm-watch-dispatch-record.test.sh)
      REPLY_FAMILY=watcher-wake-lock
      ;;
    fm-afk-inject-herdr-e2e.test.sh|fm-afk-launch.test.sh|fm-backend-autodetect-smoke.test.sh|\
    fm-backend-herdr-eventwait-smoke.test.sh|fm-backend-herdr-presentation-e2e.test.sh|\
    fm-backend-herdr-launcher-workspace-e2e.test.sh|\
    fm-backend-herdr-prune-safety-e2e.test.sh|fm-backend-herdr-respawn-idem-e2e.test.sh|\
    fm-backend-herdr-focus-flash-e2e.test.sh|\
    fm-backend-herdr-stale-active-tab-e2e.test.sh|\
    fm-backend-herdr-agent-exit-shell-e2e.test.sh|\
    fm-herdr-attached-viewer-live-e2e.test.sh|fm-herdr-owned-xdg-live-e2e.test.sh|fm-herdr-session-cleanup-e2e.test.sh|\
    fm-backend-herdr-smoke.test.sh|fm-backend-herdr-workspace-per-home-e2e.test.sh|\
    fm-control-herdr-smoke.test.sh)
      REPLY_FAMILY=real-herdr-gated
      ;;
    fm-backlog-handoff.test.sh|fm-on.test.sh|fm-remote-backlog-handoff.test.sh|\
    fm-remote-doctor.test.sh|fm-remote-herdr-guard.test.sh|fm-remote-job.test.sh|fm-remote-job-orphan-reap.test.sh|fm-remote-job-process-start.test.sh|\
    fm-remote-transport-lanes.test.sh|\
    fm-remote-reply.test.sh|fm-remote-secondmate-lifecycle-e2e.test.sh|\
    fm-remote-secondmate-trace-context.test.sh|\
    fm-secondmate-harness.test.sh|fm-secondmate-lifecycle-e2e.test.sh|\
    fm-secondmate-liveness.test.sh|fm-secondmate-reconcile.test.sh|\
    fm-secondmate-restart.test.sh|fm-remote-secondmate-relaunch.test.sh|\
    fm-secondmate-safety.test.sh|fm-secondmate-sync.test.sh|\
    fm-startup-memory-budget.test.sh|fm-stow-cascade.test.sh|\
    fm-send-secondmate-marker.test.sh|fm-shared-captain-inheritance.test.sh)
      REPLY_FAMILY=secondmate
      ;;
    fm-backlog-atomicity.test.sh|\
    fm-bootstrap.test.sh|fm-bootstrap-network-parallel.test.sh|fm-fleet-sync.test.sh|fm-gate-refuse.test.sh|fm-gotmp.test.sh|\
    fm-session-start.test.sh|fm-sessionstart-nudge.test.sh|fm-startup-network.test.sh|fm-unpushed-reconcile.test.sh|\
    fm-tangle-guard.test.sh|fm-update.test.sh)
      REPLY_FAMILY=session-bootstrap
      ;;
    fm-afk-pi-herdr-return-e2e.test.sh|\
    fm-bearings-board-lavish-live-e2e.test.sh|\
    fm-orca-board-live-e2e.test.sh|\
    fm-claude-stop-autoarm-live-e2e.test.sh|\
    fm-cmux-claude-composer-live-e2e.test.sh|\
    fm-composer-matrix-live-e2e.test.sh|\
    fm-composer-codex-idle-live-e2e.test.sh|\
    fm-codex-catalog-live-e2e.test.sh|\
    fm-codex-continuity-live-e2e.test.sh|fm-codex-hook-layer-live-e2e.test.sh|\
    fm-grok-continuity-live-e2e.test.sh|fm-grok-quota-handoff-live-e2e.test.sh|\
    fm-cursor-primary-live-e2e.test.sh|fm-agy-primary-live-e2e.test.sh|\
    fm-grok-stop-live-e2e.test.sh|fm-harness-adapter-instructions-live-e2e.test.sh|\
    fm-harness-liveness-drift-live-e2e.test.sh|fm-backend-hc-liveness-live-e2e.test.sh|\
    fm-kimi-trust-prompt-live-e2e.test.sh|\
    fm-devin-signals-live-e2e.test.sh|fm-commandcode-signals-live-e2e.test.sh|fm-cortex-signals-live-e2e.test.sh|fm-hermes-signals-live-e2e.test.sh|fm-hermes-profile-safety-live-e2e.test.sh|fm-hermes-gateway-coexistence-live-e2e.test.sh|fm-muse-signals-live-e2e.test.sh|fm-rovo-signals-live-e2e.test.sh|fm-agy-signals-live-e2e.test.sh|fm-agy-spawn-live-e2e.test.sh|fm-droid-signals-live-e2e.test.sh|fm-droid-orca-signals-live-e2e.test.sh|fm-droid-secondmate-orca-live-e2e.test.sh|fm-kiro-signals-live-e2e.test.sh|fm-polytoken-signals-live-e2e.test.sh|\
    fm-launch-prompt-signals-live-e2e.test.sh|fm-backend-t3code-live-e2e.test.sh|\
    fm-backend-t3code-pr-tools-live-e2e.test.sh|\
    fm-pi-seeded-home-trust-live-e2e.test.sh|\
    fm-herdr-version-floor-live-e2e.test.sh|\
    fm-herdr-projected-cd-live-e2e.test.sh|\
    fm-herdr-pi-stale-registration-live-e2e.test.sh|fm-herdr-secondmate-watch-live-e2e.test.sh|\
    fm-worker-account-live-e2e.test.sh|\
    fm-opencode-abs-cwd-rail-live-e2e.test.sh|\
    fm-opencode-primary-live-e2e.test.sh|fm-pi-branch-live-e2e.test.sh|\
    fm-pi-branch-responsiveness-live-e2e.test.sh|\
    fm-pi-primary-live-e2e.test.sh|fm-pi-codex-native.test.sh|fm-omp-primary-live-e2e.test.sh|\
    fm-pr-state-live-e2e.test.sh|\
    fm-sessionstart-hook-live-e2e.test.sh|fm-sessionstart-instruction-refresh-live-e2e.test.sh|\
    fm-stop-policy-live-e2e.test.sh|\
    fm-task-budget-live-e2e.test.sh|\
    fm-handoff-trigger-live-e2e.test.sh|\
    fm-supervision-host-live-e2e.test.sh|fm-supervision-host-attended-live-e2e.test.sh|\
    fm-host-mirror-live-e2e.test.sh|\
    fm-quota-array-dispatch-live-e2e.test.sh|fm-send-secondmate-marker-herdr-e2e.test.sh|\
    fm-send-inbox-doorbell-live-e2e.test.sh|fm-task-inbox-codex-busy-live-e2e.test.sh|\
    fm-codex-stop-thread-live-e2e.test.sh|\
    fm-secondmate-busy-contract-live-e2e.test.sh|\
    fm-calm-claude-mod-plugin.test.sh|fm-calm-claude-mod-live-e2e.test.sh|\
    fm-calm-pi-queue-retention-live-e2e.test.sh|\
    fm-herdr-submit-confirm-live-e2e.test.sh|\
    fm-backend-rex-composer-live-e2e.test.sh|\
    fm-warm-compact-herdr-live-e2e.test.sh|\
    fm-watch-wedge-cap-live.test.sh|fm-read-repetition-live.test.sh|\
    fm-watchdog-live.test.sh|fm-usage-limit-pane-live.test.sh|\
    fm-merge-review-live.test.sh|fm-failover-live-e2e.test.sh|\
    fm-permission-route-live-e2e.test.sh|\
    fm-priority-worker-live-e2e.test.sh|fm-worktrunk.test.sh)
      REPLY_FAMILY=live-harness-optin
      ;;
    fm-backend-herdr.test.sh|fm-backend-tmux-smoke.test.sh|fm-backend.test.sh|\
    fm-backend-t3code.test.sh|fm-t3-mcp.test.sh|fm-tmux-agent-liveness.test.sh|\
    fm-control.test.sh|fm-control-relaunch.test.sh|fm-tmux-reclaim.test.sh|\
    fm-herdr-session-cleanup.test.sh|fm-send-resolve-key.test.sh|fm-send-strict.test.sh|\
    fm-send-inbox.test.sh|fm-spawn-batch.test.sh|\
    fm-spawn-dispatch-profile.test.sh|fm-task-budget.test.sh|fm-claude-trust.test.sh|\
    fm-worker-account.test.sh|\
    fm-git-strip-ai-trailers.test.sh|\
    fm-trace-context-spawn.test.sh|fm-spawn-worktree-settle.test.sh|\
    fm-spawn-compact-adviser-disable.test.sh|\
    fm-spawn-compact-adviser-disable-remote.test.sh|fm-codex-shell-env.test.sh|\
    fm-project-capacity.test.sh|fm-lane-preflight.test.sh|fm-bug-bot-handoff.test.sh|\
    fm-teardown-endpoint-safety.test.sh)
      REPLY_FAMILY=backend-dispatch
      ;;
    fm-check-unregister.test.sh|fm-pipeline-spend.test.sh|fm-pr-check-security.test.sh|\
    fm-pr-health.test.sh|fm-pr-merge.test.sh|fm-pr-reviewers.test.sh|fm-pr-state.test.sh|\
    fm-rsi-conflicts.test.sh|fm-rsi-instrument.test.sh|fm-rsi-measure.test.sh|\
    fm-task-records.test.sh|\
    fm-merge-gate.test.sh|fm-merge-review.test.sh|fm-review-diff.test.sh|fm-self-land.test.sh|fm-teardown.test.sh|\
    fm-closeout.test.sh|fm-task-reap.test.sh|\
    fm-salvage.test.sh|\
    fm-x-mode.test.sh)
      REPLY_FAMILY=pr-forge
      ;;
    fm-afk-contract.test.sh|fm-afk-inject-e2e.test.sh|fm-afk-return.test.sh|fm-auto-away.test.sh|\
    fm-supervision-host.test.sh|fm-supervision-host-fork.test.sh|fm-supervision-host-drain.test.sh|\
    fm-supervision-host-hook.test.sh|fm-supervision-host-park.test.sh|fm-supervision-host-mirror.test.sh|\
    fm-host-mirror.test.sh)
      REPLY_FAMILY=afk
      ;;
    fm-bearings-board-render.test.sh|fm-bearings-snapshot.test.sh|fm-contributions.test.sh|\
    fm-fleet-snapshot-view.test.sh|fm-home-summary-refresh.test.sh|fm-refresh-singleflight.test.sh)
      REPLY_FAMILY=snapshot-bearings
      ;;
    fm-backend-cmux.test.sh|fm-backend-cmux-smoke.test.sh)
      REPLY_FAMILY=cmux
      ;;
    fm-backend-paseo.test.sh|fm-backend-paseo-smoke.test.sh)
      REPLY_FAMILY=paseo
      ;;
    fm-backend-rex.test.sh|fm-backend-rex-smoke.test.sh|fm-backend-rex-eventwait-smoke.test.sh)
      REPLY_FAMILY=rex
      ;;
    fm-backend-zellij.test.sh|fm-backend-zellij-smoke.test.sh)
      REPLY_FAMILY=zellij
      ;;
    fm-backend-orca.test.sh|fm-orca-buffer-cap.test.sh|fm-orca-cli-cache.test.sh|fm-terminal-reap.test.sh)
      REPLY_FAMILY=orca
      ;;
    fm-backend-tern.test.sh|fm-backend-tern-smoke.test.sh)
      REPLY_FAMILY=tern
      ;;
    fm-backend-hc.test.sh|fm-backend-hc-smoke.test.sh|fm-backend-hc-appdetect-smoke.test.sh)
      REPLY_FAMILY=hc
      ;;
    fm-branch-supervision.test.sh|fm-busy-adapter-wiring.test.sh|\
    fm-busy-state.test.sh|fm-capacity.test.sh|fm-captain-record.test.sh|fm-disk-alarm.test.sh|fm-classify-corr-token.test.sh|\
    fm-claude-account-quota.test.sh|fm-quota-guard.test.sh|\
    fm-claude-stop-autoarm.test.sh|fm-cursor-harness.test.sh|\
    fm-dispatch-resolve.test.sh|\
    fm-extension-binding.test.sh|fm-gitignore-config.test.sh|fm-health-verdict.test.sh|\
    fm-host-audit.test.sh|fm-host-cleanup.test.sh|fm-host-ledger.test.sh|fm-host-reclaim.test.sh|\
    fm-no-mistakes-required.test.sh|fm-peek-remote.test.sh|\
    fm-pending-reply.test.sh|fm-pi-branch-extension.test.sh|\
    fm-procevent-extension-errors.test.sh|fm-procevent-factory.test.sh|fm-procevent-no-mistakes.test.sh|fm-procevent-quota.test.sh|fm-procevent-when.test.sh|fm-procevent.test.sh|\
    fm-escalate.test.sh|fm-escalation-class-map.test.sh|\
    fm-incident-ledger.test.sh|fm-layer-chain.test.sh|fm-live-gate.test.sh|\
    fm-project-origin.test.sh|fm-public-followup.test.sh|fm-quota-alloc.test.sh|fm-quota-choose.test.sh|\
    fm-remote-entrypoint.test.sh|fm-remote-secondmate-parent-binding.test.sh|\
    fm-send-remote-delivery.test.sh|fm-soak-record.test.sh|fm-spawn-pool-base-freshen.test.sh|\
    fm-test-fixture-cleanup.test.sh|fm-test-fixtures.test.sh|\
    fm-voice-relay.test.sh|fm-wake-drain-open-decisions-cursor.test.sh|\
    fm-wake-drain-open-decisions.test.sh|fm-wake-drain-outcome-backstop.test.sh|fm-wake-drain-latency.test.sh|\
    fm-dispatch-record.test.sh)
      REPLY_FAMILY=standalone
      ;;
    *)
      REPLY_FAMILY=unclassified
      ;;
  esac
}

family_for_basename() {
  local REPLY_FAMILY
  family_for_basename_var "$1"
  printf '%s\n' "$REPLY_FAMILY"
}

expected_gate_skip_for_family() {
  case "$1" in
    real-herdr-gated) printf '%s\n' herdr ;;
    live-harness-optin) printf '%s\n' live-capability ;;
    cmux|zellij|orca|paseo|rex|tern|hc) printf '%s\n' optional-binary ;;
    snapshot-bearings) printf '%s\n' optional-binary ;;
    *) printf '%s\n' none ;;
  esac
}

list_known_families() {
  cat <<'EOF'
pure-contract-unit
watcher-wake-lock
real-herdr-gated
secondmate
session-bootstrap
live-harness-optin
backend-dispatch
pr-forge
afk
snapshot-bearings
cmux
zellij
orca
paseo
rex
tern
hc
standalone
unclassified
EOF
}

list_known_lanes() {
  local i
  printf '%s\n' portable-parallel-1
  printf '%s\n' portable-parallel-2
  printf '%s\n' portable-serial
  i=1
  while [ "$i" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    printf 'portable-serial-%sof%s\n' "$i" "$PORTABLE_SERIAL_SHARDS"
    i=$((i + 1))
  done
  printf '%s\n' real-herdr-gated
}

# Exact proven-isolated candidate set (same paths as
# bin/fm-test-isolation-proof.sh --list). Do not expand without a new concurrent
# isolation proof archive.
list_proven_isolated() {
  cat <<'EOF'
tests/fm-arm-pretool-check.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-backend-t3code.test.sh
tests/fm-brief.test.sh
tests/fm-captain-hold-lifecycle.test.sh
tests/fm-cd-pretool-check.test.sh
tests/fm-composer-ghost.test.sh
tests/fm-composer-lib.test.sh
tests/fm-crew-state.test.sh
tests/fm-ensure-agents-md.test.sh
tests/fm-grok-harness.test.sh
tests/fm-herdr-lab.test.sh
tests/fm-lint.test.sh
tests/fm-pi-primary-types.test.sh
tests/fm-pr-merge.test.sh
tests/fm-review-diff.test.sh
tests/fm-send-popup-settle.test.sh
tests/fm-send-settle.test.sh
tests/fm-send-strict.test.sh
tests/fm-spawn-batch.test.sh
tests/fm-supervision-instructions.test.sh
tests/fm-t3-mcp.test.sh
tests/fm-test-run.test.sh
tests/fm-tmux-submit-busy.test.sh
tests/fm-transition-lib.test.sh
tests/fm-x-mode.test.sh
EOF
}

# Per-script serial CI duration hints, one "<path> <ms>" per line, used to
# pack only the two portable parallel lanes. Measurement provenance and the
# refresh procedure are owned by docs/fm-test-portable-shards.md.
portable_parallel_weight_hints() {
  cat <<'EOF'
tests/fm-arm-pretool-check.test.sh 39665
tests/fm-backend-herdr.test.sh 51350
tests/fm-backend-t3code.test.sh 239245
tests/fm-brief.test.sh 22147
tests/fm-captain-hold-lifecycle.test.sh 659650
tests/fm-cd-pretool-check.test.sh 18429
tests/fm-composer-ghost.test.sh 2601
tests/fm-composer-lib.test.sh 79716
tests/fm-crew-state.test.sh 117771
tests/fm-ensure-agents-md.test.sh 1055
tests/fm-grok-harness.test.sh 8723
tests/fm-herdr-lab.test.sh 18325
tests/fm-lint.test.sh 433053
tests/fm-pi-primary-types.test.sh 30286
tests/fm-pr-merge.test.sh 442015
tests/fm-review-diff.test.sh 14692
tests/fm-send-popup-settle.test.sh 8206
tests/fm-send-settle.test.sh 2951
tests/fm-send-strict.test.sh 9409
tests/fm-spawn-batch.test.sh 4864
tests/fm-supervision-instructions.test.sh 1925
tests/fm-t3-mcp.test.sh 57613
tests/fm-test-run.test.sh 521211
tests/fm-tmux-submit-busy.test.sh 2925
tests/fm-transition-lib.test.sh 274
tests/fm-x-mode.test.sh 49194
EOF
}

# Sum the hints above for the scripts read on stdin, and report how many of
# them had no hint at all, as "<summed_ms> <unhinted_count>".
portable_parallel_lane_weight() {
  awk '
    NR == FNR { if (NF) { hint[$1] = $2 } ; next }
    NF {
      if ($1 in hint) { total += hint[$1] } else { unhinted++ }
    }
    END { printf "%d %d\n", total + 0, unhinted + 0 }
  ' <(portable_parallel_weight_hints) -
}

# Portable parallel shard 1: LPT balance of the proven-isolated set over the
# hints above. Stored order agrees with this lane's --list-scheduled output.
# tests/fm-pi-primary-types.test.sh runs the production-consumer typecheck here;
# its own header owns temporary dependency provisioning.
list_portable_parallel_1() {
  cat <<'EOF'
tests/fm-test-run.test.sh
tests/fm-pr-merge.test.sh
tests/fm-backend-t3code.test.sh
tests/fm-t3-mcp.test.sh
tests/fm-x-mode.test.sh
tests/fm-arm-pretool-check.test.sh
tests/fm-pi-primary-types.test.sh
tests/fm-herdr-lab.test.sh
tests/fm-grok-harness.test.sh
tests/fm-spawn-batch.test.sh
tests/fm-send-settle.test.sh
tests/fm-tmux-submit-busy.test.sh
tests/fm-supervision-instructions.test.sh
EOF
}

# Portable parallel shard 2: the complementary LPT half of the proven set.
list_portable_parallel_2() {
  cat <<'EOF'
tests/fm-captain-hold-lifecycle.test.sh
tests/fm-lint.test.sh
tests/fm-crew-state.test.sh
tests/fm-composer-lib.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-brief.test.sh
tests/fm-cd-pretool-check.test.sh
tests/fm-review-diff.test.sh
tests/fm-send-strict.test.sh
tests/fm-send-popup-settle.test.sh
tests/fm-composer-ghost.test.sh
tests/fm-ensure-agents-md.test.sh
tests/fm-transition-lib.test.sh
EOF
}

# Families whose scripts are proven safe to run concurrently WITH EACH OTHER
# under the bounded local scheduler. Deliberately separate from the
# proven-isolated set, which must stay exactly equal to the portable CI shard
# union (see the coverage guard); these families keep their serial CI lane and
# only gain concurrency for a local run.
#
# Membership is empirical, never assumed:
# `bin/fm-test-isolation-proof.sh --pool <family> --jobs 4` is the owner of the
# proof, and docs/fm-test-isolation-proof.md records the dated result.
list_concurrent_safe_families() {
  cat <<'EOF'
watcher-wake-lock
pure-contract-unit
pr-forge
secondmate
session-bootstrap
standalone
EOF
}

family_is_concurrent_safe() {
  local want=$1 line
  while IFS= read -r line; do
    [ "$line" = "$want" ] && return 0
  done < <(list_concurrent_safe_families)
  return 1
}

concurrent_safe_family_jobs_max() {
  case "$1" in
    watcher-wake-lock|pure-contract-unit|pr-forge) printf '4\n' ;;
    secondmate|session-bootstrap|standalone) printf '4\n' ;;
    *) printf '1\n' ;;
  esac
}

# A script may run under --jobs when it is individually proven isolated or is
# an exact repository member of a family carrying a recorded concurrent proof.
script_allows_concurrency() {
  local s=$1 family repo_script
  is_proven_isolated_script "$s" && return 0
  family=$(family_for_basename "$(basename "$s")")
  family_is_concurrent_safe "$family" || return 1
  while IFS= read -r repo_script; do
    [ "$repo_script" = "$s" ] && return 0
  done < <(all_repo_tests)
  return 1
}

is_proven_isolated_script() {
  local want=$1 line
  while IFS= read -r line; do
    [ "$line" = "$want" ] && return 0
  done < <(list_proven_isolated)
  return 1
}

# The portable serial remainder: every tests/*.test.sh that is neither
# proven-isolated nor real-herdr-gated. Watcher, lock, AFK, real tmux, daemon,
# secondmate lifecycle, bootstrap, the live-harness-optin family, GUI-backend,
# and other unproven work stays here. Derived rather than enumerated so a newly added test
# lands here by default instead of falling out of every lane.
list_portable_serial() {
  local s REPLY_FAMILY
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    family_for_basename_var "${s##*/}"
    if [ "$REPLY_FAMILY" = "real-herdr-gated" ]; then
      continue
    fi
    printf '%s\n' "$s"
  done < <(
    awk '
      NR == FNR { if (NF) { skip[$0] = 1 }; next }
      NF && !($0 in skip) { print $0 }
    ' <(list_proven_isolated) <(all_repo_tests)
  )
}

# Measured portable-serial script durations in milliseconds, from the CI timing
# artifacts recorded in docs/fm-test-portable-shards.md. Each value is the
# slowest successful sample in the referenced complete/partial CI runs, with
# the native-host exceptions documented there.
# Refreshed with successful samples from runs 41747763452, 41730727306,
# and 41699536822. Host/mirror split hints include margin on per-case log times.
# These are balance hints only: the shard
# partition stays complete and disjoint whatever they say, so a stale hint costs
# balance rather than coverage. Local gap-filling hints are provisional;
# that doc owns their provenance and the refresh procedure.
portable_serial_weight_hints() {
  cat <<'EOF'
tests/fm-afk-contract.test.sh 13468
tests/fm-afk-inject-e2e.test.sh 43276
tests/fm-afk-pi-herdr-return-e2e.test.sh 54
tests/fm-afk-return.test.sh 68818
tests/fm-agent-kit-pin.test.sh 1000
tests/fm-agy-harness.test.sh 129716
tests/fm-agy-primary-live-e2e.test.sh 82
tests/fm-agy-primary.test.sh 41648
tests/fm-agy-signals-live-e2e.test.sh 58
tests/fm-agy-spawn-live-e2e.test.sh 55
tests/fm-approval-failover.test.sh 11286
tests/fm-ask-user-authority.test.sh 304
tests/fm-auto-away.test.sh 33149
tests/fm-backend-cmux-smoke.test.sh 39
tests/fm-backend-cmux.test.sh 4583
tests/fm-backend-orca.test.sh 95028
tests/fm-backend-paseo-smoke.test.sh 37
tests/fm-backend-paseo.test.sh 8228
tests/fm-backend-rex-composer-live-e2e.test.sh 57
tests/fm-backend-rex-eventwait-smoke.test.sh 49
tests/fm-backend-rex-smoke.test.sh 58
tests/fm-backend-rex.test.sh 23230
tests/fm-backend-t3code-live-e2e.test.sh 84
tests/fm-backend-t3code-pr-tools-live-e2e.test.sh 58
tests/fm-backend-tern-smoke.test.sh 23
tests/fm-backend-tern.test.sh 21332
tests/fm-backend-tmux-smoke.test.sh 918
tests/fm-backend-zellij-smoke.test.sh 22
tests/fm-backend-zellij.test.sh 11994
tests/fm-backend.test.sh 28754
tests/fm-backlog-atomicity.test.sh 270683
tests/fm-backlog-handoff.test.sh 69985
tests/fm-backlog-read-bound.test.sh 25674
tests/fm-bash-compat.test.sh 1094
tests/fm-bearings-board-lavish-live-e2e.test.sh 77
tests/fm-orca-board-live-e2e.test.sh 60
tests/fm-bearings-board-render.test.sh 19733
tests/fm-bearings-board.test.sh 48250
tests/fm-bearings-snapshot.test.sh 226520
tests/fm-blip-read-budget.test.sh 4390
tests/fm-blip-retry.test.sh 14728
tests/fm-bootstrap-network-parallel.test.sh 78541
tests/fm-bootstrap.test.sh 111060
tests/fm-branch-supervision.test.sh 38608
tests/fm-busy-adapter-wiring.test.sh 93732
tests/fm-busy-state.test.sh 3944
tests/fm-calm-claude-mod-live-e2e.test.sh 53
tests/fm-calm-claude-mod-plugin.test.sh 55
tests/fm-calm-claude-mod.test.sh 3279
tests/fm-calm-pi-extension.test.sh 56376
tests/fm-calm-pi-queue-retention-live-e2e.test.sh 1364
tests/fm-captain-nudge.test.sh 8000
tests/fm-capacity.test.sh 7900
tests/fm-check-unregister.test.sh 591
tests/fm-ci-select.test.sh 5000
tests/fm-ci-workflow.test.sh 14058
tests/fm-claims.test.sh 97062
tests/fm-classify-corr-token.test.sh 29212
tests/fm-classify-decision-key.test.sh 4835
tests/fm-claude-stop-autoarm-live-e2e.test.sh 68
tests/fm-claude-stop-autoarm.test.sh 61708
tests/fm-claude-trust.test.sh 20790
tests/fm-closeout.test.sh 120000
tests/fm-cmux-claude-composer-live-e2e.test.sh 84
tests/fm-codex-catalog-live-e2e.test.sh 55
tests/fm-codex-continuity-live-e2e.test.sh 82
tests/fm-codex-hook-layer-live-e2e.test.sh 91
tests/fm-codex-shell-env.test.sh 71000
tests/fm-commandcode-harness.test.sh 13984
tests/fm-commandcode-signals-live-e2e.test.sh 82
tests/fm-composer-codex-idle-live-e2e.test.sh 55
tests/fm-composer-matrix-live-e2e.test.sh 57
tests/fm-context-burn.test.sh 2030
tests/fm-contributions.test.sh 205705
tests/fm-control-relaunch.test.sh 299339
tests/fm-control.test.sh 102498
tests/fm-cortex-harness.test.sh 10154
tests/fm-cortex-signals-live-e2e.test.sh 56
tests/fm-cpu-helper.test.sh 1500
tests/fm-cursor-harness.test.sh 30092
tests/fm-cursor-primary-live-e2e.test.sh 53
tests/fm-cursor-primary.test.sh 102575
tests/fm-daemon.test.sh 51871
tests/fm-devin-harness.test.sh 4493
tests/fm-devin-signals-live-e2e.test.sh 54
tests/fm-disk-alarm.test.sh 3634
tests/fm-dispatch-log.test.sh 34124
tests/fm-dispatch-resolve.test.sh 19373
tests/fm-documentation-audiences.test.sh 2412
tests/fm-dod-lib.test.sh 4083
tests/fm-droid-harness.test.sh 103064
tests/fm-droid-orca-signals-live-e2e.test.sh 93
tests/fm-droid-secondmate-orca-live-e2e.test.sh 60
tests/fm-droid-signals-live-e2e.test.sh 54
tests/fm-droid-supervision.test.sh 3000
tests/fm-extension-binding.test.sh 27628
tests/fm-fleet-learnings.test.sh 4033
tests/fm-fleet-ledger.test.sh 23806
tests/fm-fleet-snapshot-contribution-input.test.sh 508
tests/fm-fleet-snapshot-view.test.sh 30073
tests/fm-fleet-sync.test.sh 40304
tests/fm-forge-detect.test.sh 271
tests/fm-formal-fleet-lock.test.sh 1000
tests/fm-fork-free-helpers.test.sh 920
tests/fm-gate-fixture-lib.test.sh 2526
tests/fm-gate-refuse.test.sh 15587
tests/fm-gemini-harness.test.sh 1167
tests/fm-git-push-guard.test.sh 1333
tests/fm-git-strip-ai-trailers.test.sh 4125
tests/fm-gitignore-config.test.sh 67
tests/fm-goal-integrity.test.sh 17416
tests/fm-gotmp.test.sh 1890
tests/fm-grok-continuity-live-e2e.test.sh 54
tests/fm-grok-quota-handoff-live-e2e.test.sh 58
tests/fm-grok-stop-live-e2e.test.sh 61
tests/fm-guard-stale-banner.test.sh 22198
tests/fm-handoff-trigger-live-e2e.test.sh 55
tests/fm-handoff-trigger.test.sh 32982
tests/fm-harness-adapter-instructions-live-e2e.test.sh 54
tests/fm-harness-adapter-references.test.sh 152
tests/fm-harness-liveness-drift-live-e2e.test.sh 1038
tests/fm-harness-precedence.test.sh 4680
tests/fm-heartbeat.test.sh 128044
tests/fm-herdr-groups.test.sh 4623
tests/fm-herdr-owned-xdg.test.sh 19396
tests/fm-herdr-pi-stale-registration-live-e2e.test.sh 82
tests/fm-herdr-secondmate-watch-live-e2e.test.sh 59
tests/fm-herdr-session-cleanup.test.sh 10131
tests/fm-herdr-submit-confirm-live-e2e.test.sh 84
tests/fm-herdr-version-floor-live-e2e.test.sh 74
tests/fm-home-summary-refresh.test.sh 48737
tests/fm-host-audit.test.sh 204035
tests/fm-host-cleanup.test.sh 2500
tests/fm-host-ledger.test.sh 2500
tests/fm-host-reclaim.test.sh 20000
tests/fm-host-mirror-live-e2e.test.sh 70
tests/fm-host-mirror.test.sh 14895
tests/fm-hung-ladder.test.sh 45000
tests/fm-inactive-reconcile.test.sh 70720
tests/fm-inbox.test.sh 6907
tests/fm-jev-mem-guard.test.sh 364
tests/fm-kimi-harness.test.sh 123284
tests/fm-kimi-trust-prompt-live-e2e.test.sh 84
tests/fm-launch-prompt-signals-live-e2e.test.sh 121
tests/fm-ledger.test.sh 33927
tests/fm-lint-workflows.test.sh 1857
tests/fm-live-gate.test.sh 11102
tests/fm-live-lab-up-mate.test.sh 17915
tests/fm-live-lab.test.sh 81645
tests/fm-load-relief.test.sh 12302
tests/fm-mail-check.test.sh 8048
tests/fm-mail.test.sh 11504
tests/fm-mcp-reap.test.sh 31753
tests/fm-memory-gate.test.sh 1079
tests/fm-memory-guard.test.sh 12464
tests/fm-merge-gate.test.sh 45000
tests/fm-merge-local.test.sh 8251
tests/fm-merge-review-live.test.sh 60
tests/fm-merge-review.test.sh 8500
tests/fm-monitor-watchdog-manager.test.sh 336
tests/fm-monitor-watchdog.test.sh 302047
tests/fm-muse-harness.test.sh 58029
tests/fm-muse-signals-live-e2e.test.sh 50
tests/fm-nm-test-contract.test.sh 2593
tests/fm-no-mistakes-required.test.sh 337
tests/fm-omp-harness.test.sh 76788
tests/fm-omp-primary-live-e2e.test.sh 118
tests/fm-on.test.sh 18771
tests/fm-opencode-abs-cwd-rail-live-e2e.test.sh 55
tests/fm-opencode-primary-live-e2e.test.sh 69
tests/fm-operational-input.test.sh 2856
tests/fm-orca-buffer-cap.test.sh 26000
tests/fm-orca-cli-cache.test.sh 32339
tests/fm-order.test.sh 11861
tests/fm-parent-channel-scan-exclusion.test.sh 4265
tests/fm-park.test.sh 2189
tests/fm-parser-properties.test.sh 3000
tests/fm-peek-remote.test.sh 1093
tests/fm-pending-reply.test.sh 65326
tests/fm-permission-prompt.test.sh 160717
tests/fm-permission-route-live-e2e.test.sh 60
tests/fm-permission-route.test.sh 23332
tests/fm-pi-branch-extension.test.sh 117091
tests/fm-pi-branch-live-e2e.test.sh 83
tests/fm-pi-branch-responsiveness-live-e2e.test.sh 13146
tests/fm-pi-codex-native.test.sh 83
tests/fm-pi-primary-live-e2e.test.sh 54
tests/fm-pi-seeded-home-trust-live-e2e.test.sh 2355
tests/fm-pi-watch-extension.test.sh 75071
tests/fm-pi-windows-shell-invocation.test.sh 5121
tests/fm-pipeline-spend.test.sh 2888
tests/fm-polytoken-harness.test.sh 26276
tests/fm-polytoken-signals-live-e2e.test.sh 60
tests/fm-pr-check-security.test.sh 382322
tests/fm-pr-check-watch.test.sh 11448
tests/fm-pr-health.test.sh 41509
tests/fm-pr-resync.test.sh 24602
tests/fm-pr-reviewers.test.sh 252
tests/fm-pr-state-live-e2e.test.sh 82
tests/fm-pr-state.test.sh 934
tests/fm-rsi-conflicts.test.sh 4223
tests/fm-rsi-instrument.test.sh 27571
tests/fm-rsi-measure.test.sh 1693
tests/fm-procevent-extension-errors.test.sh 102406
tests/fm-procevent-no-mistakes.test.sh 11554
tests/fm-procevent-quota.test.sh 20181
tests/fm-procevent-when.test.sh 30350
tests/fm-procevent.test.sh 339254
tests/fm-project-capacity.test.sh 74931
tests/fm-project-mode.test.sh 651
tests/fm-project-origin.test.sh 220
tests/fm-pstack-verify-hook.test.sh 12000
tests/fm-public-followup.test.sh 465889
tests/fm-quota-alloc.test.sh 9597
tests/fm-quota-array-dispatch-live-e2e.test.sh 52
tests/fm-quota-choose.test.sh 4619
tests/fm-read-repetition-live.test.sh 1185
tests/fm-read-repetition.test.sh 448
tests/fm-record-export-remote-home.test.sh 3536
tests/fm-record-export.test.sh 14888
tests/fm-remote-backlog-handoff.test.sh 111530
tests/fm-remote-delta-read.test.sh 5543
tests/fm-remote-doctor.test.sh 20968
tests/fm-remote-entrypoint.test.sh 193
tests/fm-remote-herdr-guard.test.sh 3319
tests/fm-remote-job-claim-reap.test.sh 3587
tests/fm-remote-job-claim-retention.test.sh 229
tests/fm-remote-job-launchagent.test.sh 61759
tests/fm-remote-job-orphan-reap.test.sh 3142
tests/fm-remote-job-process-start.test.sh 4042
tests/fm-remote-job.test.sh 136263
tests/fm-remote-reply.test.sh 227595
tests/fm-remote-secondmate-lifecycle-e2e.test.sh 575847
tests/fm-remote-secondmate-parent-binding.test.sh 83979
tests/fm-remote-secondmate-relaunch.test.sh 1037
tests/fm-remote-secondmate-trace-context.test.sh 157409
tests/fm-remote-transport-lanes.test.sh 77333
tests/fm-reset-audit.test.sh 45000
tests/fm-resume-doorbell.test.sh 6000
tests/fm-review-check.test.sh 1931
tests/fm-rovo-harness.test.sh 20426
tests/fm-rovo-signals-live-e2e.test.sh 73
tests/fm-salvage.test.sh 20000
tests/fm-secondmate-busy-contract-live-e2e.test.sh 6382
tests/fm-secondmate-harness.test.sh 249628
tests/fm-secondmate-inbox-guard.test.sh 10965
tests/fm-secondmate-lifecycle-e2e.test.sh 16532
tests/fm-secondmate-liveness.test.sh 51308
tests/fm-secondmate-reconcile.test.sh 72195
tests/fm-secondmate-restart.test.sh 79643
tests/fm-secondmate-safety.test.sh 93702
tests/fm-secondmate-sync.test.sh 57570
tests/fm-self-heal-issue.test.sh 2087
tests/fm-self-land.test.sh 20000
tests/fm-self-repo-role.test.sh 8373
tests/fm-send-agy-confirm.test.sh 6831
tests/fm-send-inbox-doorbell-live-e2e.test.sh 91
tests/fm-send-inbox.test.sh 49909
tests/fm-send-remote-delivery.test.sh 35708
tests/fm-send-resolve-key.test.sh 62990
tests/fm-send-secondmate-marker-herdr-e2e.test.sh 93
tests/fm-send-secondmate-marker.test.sh 10817
tests/fm-session-lock-ancestry.test.sh 88284
tests/fm-session-lock-windows-consumers.test.sh 2323
tests/fm-session-start.test.sh 391855
tests/fm-sessionstart-hook-live-e2e.test.sh 56
tests/fm-sessionstart-instruction-refresh-live-e2e.test.sh 57
tests/fm-sessionstart-nudge.test.sh 117493
tests/fm-shared-captain-inheritance.test.sh 10266
tests/fm-spawn-agent-exit-status.test.sh 86400
tests/fm-spawn-ak-lifecycle-policy.test.sh 261603
tests/fm-spawn-compact-adviser-disable-remote.test.sh 80708
tests/fm-spawn-compact-adviser-disable.test.sh 32759
tests/fm-spawn-dispatch-profile.test.sh 518005
tests/fm-spawn-external-review.test.sh 7577
tests/fm-spawn-manual-pr-text.test.sh 8535
tests/fm-spawn-orca-worktree.test.sh 138694
tests/fm-spawn-pool-base-freshen.test.sh 194296
tests/fm-spawn-worktree-settle.test.sh 62447
tests/fm-startup-growth-check.test.sh 6543
tests/fm-startup-memory-budget.test.sh 10536
tests/fm-startup-network.test.sh 79596
tests/fm-stat-shadowing.test.sh 58
tests/fm-state-verify.test.sh 3000
tests/fm-stow-cascade.test.sh 3412
tests/fm-subagent-pretool-check.test.sh 1761
tests/fm-successor-endpoint.test.sh 19227
tests/fm-supervise-quiet.test.sh 13949
tests/fm-supervision-bounds.test.sh 27649
tests/fm-supervision-events.test.sh 1545
tests/fm-supervision-host-attended-live-e2e.test.sh 67
tests/fm-supervision-host-drain.test.sh 37062
tests/fm-supervision-host-fork.test.sh 144424
tests/fm-supervision-host-hook.test.sh 276183
tests/fm-supervision-host-live-e2e.test.sh 57
tests/fm-supervision-host-mirror.test.sh 500000
tests/fm-supervision-host-park.test.sh 351454
tests/fm-supervision-host.test.sh 550000
tests/fm-tangle-guard.test.sh 14296
tests/fm-task-budget-live-e2e.test.sh 54
tests/fm-task-budget.test.sh 43903
tests/fm-task-delivery.test.sh 79979
tests/fm-task-reap.test.sh 31500
tests/fm-task-inbox-codex-busy-live-e2e.test.sh 54
tests/fm-task-inbox.test.sh 142283
tests/fm-task-records.test.sh 599
tests/fm-tasks-axi.test.sh 3140
tests/fm-teardown-endpoint-safety.test.sh 59363
tests/fm-teardown.test.sh 374320
tests/fm-terminal-reap.test.sh 18332
tests/fm-test-fixture-cleanup.test.sh 2235
tests/fm-test-fixtures.test.sh 9169
tests/fm-test-isolation-proof.test.sh 4079
tests/fm-test-queue.test.sh 14737
tests/fm-test-tap-verify.test.sh 381
tests/fm-timeout-lib.test.sh 12475
tests/fm-tmux-agent-liveness.test.sh 5539
tests/fm-tmux-reclaim.test.sh 9410
tests/fm-tool-update-check.test.sh 21297
tests/fm-trace-context-lib.test.sh 345
tests/fm-trace-context-spawn.test.sh 68435
tests/fm-turnend-foreign-owner-arm-fix.test.sh 9870
tests/fm-turnend-guard.test.sh 184432
tests/fm-update.test.sh 13354
tests/fm-usage-warner.test.sh 28630
tests/fm-vendor-auth-probe.test.sh 43665
tests/fm-voice-relay.test.sh 29242
tests/fm-wake-daemon-lifecycle-e2e.test.sh 9855
tests/fm-wake-drain-open-decisions-cursor.test.sh 54969
tests/fm-wake-drain-open-decisions.test.sh 10390
tests/fm-wake-drain-outcome-backstop.test.sh 50922
tests/fm-wake-drain-unread-status.test.sh 29469
tests/fm-wake-queue.test.sh 211009
tests/fm-warm-compact-herdr-live-e2e.test.sh 56
tests/fm-warm-compact.test.sh 6200
tests/fm-watch-arm.test.sh 389394
tests/fm-watch-checkpoint.test.sh 525605
tests/fm-watch-inbox-meta.test.sh 468
tests/fm-watch-inbox-recovery.test.sh 55825
tests/fm-watch-open-decisions.test.sh 81501
tests/fm-watch-recovery-loop.test.sh 62091
tests/fm-watch-stale-backoff.test.sh 25267
tests/fm-watch-triage-fork.test.sh 120141
tests/fm-watch-triage-pause.test.sh 568429
tests/fm-watch-triage-wedge-defer.test.sh 661765
tests/fm-watch-triage.test.sh 736368
tests/fm-watch-wedge-cap-live.test.sh 214
tests/fm-watch-wedge-cap-unconfigured-parity.test.sh 60531
tests/fm-watch-wedge-cap.test.sh 424173
tests/fm-usage-limit-pane-live.test.sh 90
tests/fm-usage-limit-pane-pending.test.sh 4000
tests/fm-watchdog-herdr-path.test.sh 1937
tests/fm-watchdog-live.test.sh 89
tests/fm-watchdog.test.sh 527813
tests/fm-watcher-lock.test.sh 73024
tests/fm-watcher-readiness.test.sh 41841
tests/fm-watcher-replacement.test.sh 97325
tests/fm-worker-account-live-e2e.test.sh 3496
tests/fm-worker-account.test.sh 78443
tests/fm-worktree-cleanup.test.sh 13276
tests/fm-backend-hc-liveness-live-e2e.test.sh 9000
tests/fm-backend-hc-smoke.test.sh 3700
tests/fm-backend-hc.test.sh 4000
tests/fm-claude-account-quota.test.sh 2492
tests/fm-quota-guard.test.sh 44000
tests/fm-codex-stop-park.test.sh 35000
tests/fm-herdr-projected-cd-live-e2e.test.sh 28000
tests/fm-install-herdr.test.sh 1000
tests/fm-live-lab-isolation.test.sh 6459
tests/fm-osc7501.test.sh 14000
tests/fm-test-linux.test.sh 1500
tests/fm-backend-hc-appdetect-smoke.test.sh 663
tests/fm-captain-record.test.sh 18894
tests/fm-codex-stop-thread-live-e2e.test.sh 60
tests/fm-context-reading.test.sh 15142
tests/fm-handoff-launch.test.sh 5980
tests/fm-handoff-launch-runtime.test.sh 82167
tests/fm-supervisor-failover.test.sh 39563
tests/fm-hc-lab.test.sh 4348
tests/fm-health-verdict.test.sh 10966
tests/fm-hermes-gateway-coexistence-live-e2e.test.sh 60
tests/fm-hermes-harness.test.sh 35700
tests/fm-hermes-profile-safety-live-e2e.test.sh 60
tests/fm-hermes-signals-live-e2e.test.sh 60
tests/fm-host-health.test.sh 35130
tests/fm-escalate.test.sh 6000
tests/fm-escalation-class-map.test.sh 6000
tests/fm-incident-ledger.test.sh 30626
tests/fm-kiro-harness.test.sh 35000
tests/fm-kiro-signals-live-e2e.test.sh 60
tests/fm-lane-register.test.sh 52000
tests/fm-lane-vitals.test.sh 9527
tests/fm-layer-chain.test.sh 29492
tests/fm-procevent-factory.test.sh 25000
tests/fm-quiet-hours.test.sh 3189
tests/fm-ready-pr-discovery.test.sh 25000
tests/fm-relay-guard.test.sh 35000
tests/fm-remote-inherit-generation.test.sh 12737
tests/fm-send-kiro-confirm.test.sh 6795
tests/fm-session-start-drift.test.sh 13657
tests/fm-soak-record.test.sh 35000
tests/fm-stop-policy-live-e2e.test.sh 60
tests/fm-stop-policy.test.sh 36274
tests/fm-stall-ledger.test.sh 20000
tests/fm-wake-ledger.test.sh 25000
tests/fm-afk-preallow.test.sh 20000
tests/fm-tmux-relaunch-input.test.sh 8356
tests/fm-unpushed-reconcile.test.sh 150000
tests/fm-agent-pgrp.test.sh 5000
tests/fm-board.test.sh 5000
tests/fm-bug-bot-handoff.test.sh 15000
tests/fm-delegated.test.sh 160000
tests/fm-dispatch-record.test.sh 44781
tests/fm-watch-dispatch-record.test.sh 41145
tests/fm-orca-board.test.sh 5000
tests/fm-enumeration-completeness.test.sh 5000
tests/fm-failover-live-e2e.test.sh 5000
tests/fm-failover-relaunch.test.sh 30000
tests/fm-failover.test.sh 295000
tests/fm-fmd.test.sh 5000
tests/fm-fmd-shadow.test.sh 10000
tests/fm-goal-digest.test.sh 45000
tests/fm-handoff-close.test.sh 30000
tests/fm-handoff-prompt-cap.test.sh 5000
tests/fm-lane-preflight.test.sh 121903
tests/fm-load-throttle.test.sh 80000
tests/fm-orca-watchdog.test.sh 130000
tests/fm-procevent-board.test.sh 15000
tests/fm-pr-behind.test.sh 15000
tests/fm-priority-worker-live-e2e.test.sh 45000
tests/fm-refresh-singleflight.test.sh 40000
tests/fm-stall-watch.test.sh 125000
tests/fm-task-inbox-receipts.test.sh 15000
tests/fm-unblock.test.sh 10000
tests/fm-wake-drain-latency.test.sh 10000
EOF
}

# The portable-serial scripts with no measured hint, one per line. These fall
# back to PORTABLE_SERIAL_DEFAULT_WEIGHT_MS, so they are balanced on a guess
# rather than on evidence; the coverage guard bounds how many there may be.
portable_serial_unhinted() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-unhinted.XXXXXX") || return 1
  portable_serial_weight_hints | awk 'NF { print $1 }' | LC_ALL=C sort -u >"$tmp/hinted"
  list_portable_serial | LC_ALL=C sort -u >"$tmp/serial"
  LC_ALL=C comm -23 "$tmp/serial" "$tmp/hinted"
  rm -rf "$tmp"
}

# Sum serial weights for paths on stdin, including the unmeasured default.
portable_serial_lane_weight() {
  awk -v fallback="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
    NR == FNR { if (NF) { hint[$1] = $2 }; next }
    NF { total += ($1 in hint) ? hint[$1] : fallback }
    END { printf "%d\n", total + 0 }
  ' <(portable_serial_weight_hints) -
}

portable_parallel_weight_for() {
  local want=$1 ms
  ms=$(portable_parallel_weight_hints | awk -v want="$want" '$1 == want { print $2; exit }')
  if [ -n "$ms" ]; then
    printf '%s\n' "$ms"
    return 0
  fi
  portable_serial_weight_for "$want"
}

portable_serial_weight_for() {
  local want=$1 path ms
  while read -r path ms; do
    if [ "$path" = "$want" ]; then
      printf '%s\n' "$ms"
      return 0
    fi
  done < <(portable_serial_weight_hints)
  printf '%s\n' "$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS"
}

# Longest-processing-time assignment of the serial remainder to
# PORTABLE_SERIAL_SHARDS bins, printing "<shard>\t<script>" for every script.
# Deterministic: candidates are ordered by hint descending then path, and ties
# between equally loaded bins always take the lowest bin index.
portable_serial_assignments() {
  local ms script i best best_load
  local -a loads=()
  i=1
  while [ "$i" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    loads[i]=0
    i=$((i + 1))
  done
  while IFS=$'\t' read -r ms script; do
    [ -n "$script" ] || continue
    best=1
    best_load=${loads[1]}
    i=2
    while [ "$i" -le "$PORTABLE_SERIAL_SHARDS" ]; do
      if [ "${loads[i]}" -lt "$best_load" ]; then
        best_load=${loads[i]}
        best=$i
      fi
      i=$((i + 1))
    done
    loads[best]=$((best_load + ms))
    printf '%s\t%s\n' "$best" "$script"
  done < <(
    awk -v fallback="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
      NR == FNR { if (NF) { hint[$1] = $2 }; next }
      NF { printf "%s\t%s\n", ($1 in hint) ? hint[$1] : fallback, $1 }
    ' <(portable_serial_weight_hints) <(list_portable_serial) | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2
  )
}

# Parse "<k>of<n>" from a portable-serial shard lane and echo <k>, refusing when
# <n> disagrees with this script's configured count so a CI matrix built for a
# different shard count fails loudly instead of dropping tests.
portable_serial_shard_index() {
  local lane=$1 spec index count
  spec=${lane#portable-serial-}
  index=${spec%%of*}
  count=${spec#*of}
  case "$spec" in
    *of*) ;;
    *) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$index" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$count" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  if [ "$count" -ne "$PORTABLE_SERIAL_SHARDS" ]; then
    die "lane '$lane' asks for $count portable serial shards but this runner is configured for $PORTABLE_SERIAL_SHARDS (see --list-lanes)"
  fi
  if [ "$index" -lt 1 ] || [ "$index" -gt "$PORTABLE_SERIAL_SHARDS" ]; then
    die "lane '$lane' shard index is outside 1..$PORTABLE_SERIAL_SHARDS (see --list-lanes)"
  fi
  printf '%s\n' "$index"
}

select_proven_isolated() {
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    add_script "$s"
  done < <(list_proven_isolated)
}

select_lane() {
  local want=$1 s shard idx found=0
  case "$want" in
    portable-parallel-1)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_parallel_1)
      ;;
    portable-parallel-2)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_parallel_2)
      ;;
    portable-serial)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_serial)
      ;;
    portable-serial-*)
      # One separate-runner shard of the same remainder, still serial in itself.
      shard=$(portable_serial_shard_index "$want")
      while IFS=$'\t' read -r idx s; do
        [ -n "$s" ] || continue
        if [ "$idx" = "$shard" ]; then
          add_script "$s"
          found=1
        fi
      done < <(portable_serial_assignments)
      ;;
    real-herdr-gated)
      select_family real-herdr-gated
      found=1
      ;;
    *)
      die "unknown lane '$want' (see --list-lanes)"
      ;;
  esac
  [ "$found" -eq 1 ] || die "lane '$want' selected no tests"
}

run_coverage_guard() {
  local tmp missing extra a b shard unhinted serial_total serial_ms serial_max_ms=0 serial_oversized=0
  local p1_ms p1_unhinted p2_ms p2_unhinted parallel_max_ms parallel_imbalance_ms
  local -a saved_scripts=()
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-coverage.XXXXXX")

  all_repo_tests | LC_ALL=C sort -u >"$tmp/all"
  list_proven_isolated | LC_ALL=C sort -u >"$tmp/proven"
  list_portable_parallel_1 | LC_ALL=C sort -u >"$tmp/s1"
  list_portable_parallel_2 | LC_ALL=C sort -u >"$tmp/s2"

  cat "$tmp/s1" "$tmp/s2" | LC_ALL=C sort | uniq -d >"$tmp/shard_dups"
  if [ -s "$tmp/shard_dups" ]; then
    log "coverage guard: portable parallel shards share scripts:"
    cat "$tmp/shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  cat "$tmp/s1" "$tmp/s2" | LC_ALL=C sort -u >"$tmp/shards_union"
  missing=$(LC_ALL=C comm -23 "$tmp/proven" "$tmp/shards_union" || true)
  extra=$(LC_ALL=C comm -13 "$tmp/proven" "$tmp/shards_union" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable shards must equal the proven-isolated set"
    [ -z "$missing" ] || { log "missing from shards:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond proven:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  # Serial (whole lane and each CI shard) + Herdr lane listings without
  # disturbing a caller's selection.
  saved_scripts=("${SCRIPTS[@]+"${SCRIPTS[@]}"}")
  SCRIPTS=()
  select_lane portable-serial
  printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | LC_ALL=C sort -u >"$tmp/serial"
  : >"$tmp/serial_shards_raw"
  shard=1
  while [ "$shard" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    SCRIPTS=()
    select_lane "portable-serial-${shard}of${PORTABLE_SERIAL_SHARDS}"
    if [ "${#SCRIPTS[@]}" -eq 0 ]; then
      log "coverage guard: portable serial shard $shard of $PORTABLE_SERIAL_SHARDS is empty"
      SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")
      rm -rf "$tmp"
      return 1
    fi
    printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" >>"$tmp/serial_shards_raw"
    serial_ms=$(printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | portable_serial_lane_weight)
    # One script over the target is indivisible here: report it rather than
    # refuse, since no packing can shrink it.
    if [ "${#SCRIPTS[@]}" -eq 1 ] && [ "$serial_ms" -gt "$PORTABLE_SERIAL_MAX_WEIGHT_MS" ]; then
      log "coverage guard: portable serial shard $shard holds only ${SCRIPTS[0]} at ${serial_ms}ms, above the ${PORTABLE_SERIAL_MAX_WEIGHT_MS}ms target; only splitting that script shrinks it"
      serial_oversized=$((serial_oversized + 1))
    elif [ "$serial_ms" -gt "$serial_max_ms" ]; then
      serial_max_ms=$serial_ms
    fi
    shard=$((shard + 1))
  done
  SCRIPTS=()
  select_family real-herdr-gated
  printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | LC_ALL=C sort -u >"$tmp/herdr"
  SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")

  # Every serial script runs in exactly one CI shard: no duplicate work across
  # runners, and no script silently left out of the required lane.
  LC_ALL=C sort "$tmp/serial_shards_raw" | uniq -d >"$tmp/serial_shard_dups"
  if [ -s "$tmp/serial_shard_dups" ]; then
    log "coverage guard: portable serial shards share scripts:"
    cat "$tmp/serial_shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/serial_shards_raw" >"$tmp/serial_shards"
  missing=$(LC_ALL=C comm -23 "$tmp/serial" "$tmp/serial_shards" || true)
  extra=$(LC_ALL=C comm -13 "$tmp/serial" "$tmp/serial_shards" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable serial shards must equal the portable serial lane"
    [ -z "$missing" ] || { log "missing from serial shards:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond serial lane:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  for pair in "shards_union:serial" "shards_union:herdr" "serial:herdr"; do
    a=${pair%%:*}
    b=${pair#*:}
    LC_ALL=C comm -12 "$tmp/$a" "$tmp/$b" >"$tmp/overlap"
    if [ -s "$tmp/overlap" ]; then
      log "coverage guard: overlap between $a and $b:"
      cat "$tmp/overlap" >&2
      rm -rf "$tmp"
      return 1
    fi
  done

  cat "$tmp/shards_union" "$tmp/serial" "$tmp/herdr" | LC_ALL=C sort >"$tmp/union_raw"
  uniq -d "$tmp/union_raw" >"$tmp/union_dups"
  if [ -s "$tmp/union_dups" ]; then
    log "coverage guard: duplicate scripts across lanes:"
    cat "$tmp/union_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/union_raw" >"$tmp/union"
  missing=$(LC_ALL=C comm -23 "$tmp/all" "$tmp/union" || true)
  extra=$(LC_ALL=C comm -13 "$tmp/all" "$tmp/union" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: union of portable shards + portable serial + Herdr must equal tests/*.test.sh"
    [ -z "$missing" ] || { log "missing from union:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond inventory:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  # Hint drift is what makes a balanced-looking partition run unbalanced: the
  # shards are packed from hints, so every unmeasured script is balanced on a
  # guess and enough of them let one shard reach its CI job cap while another
  # runner sits idle. Bound the unmeasured share here rather than waiting for a
  # shard to time out.
  portable_serial_unhinted >"$tmp/unhinted"
  unhinted=$(wc -l <"$tmp/unhinted" | tr -d ' ')
  serial_total=$(wc -l <"$tmp/serial" | tr -d ' ')
  if [ "$serial_total" -gt 0 ] &&
    [ "$((unhinted * 100))" -gt "$((serial_total * PORTABLE_SERIAL_MAX_UNHINTED_PERCENT))" ]; then
    log "coverage guard: $unhinted of $serial_total portable serial scripts have no measured duration hint (max ${PORTABLE_SERIAL_MAX_UNHINTED_PERCENT}%)"
    log "refresh the hints from a green run's timing artifacts: docs/fm-test-portable-shards.md"
    cat "$tmp/unhinted" >&2
    rm -rf "$tmp"
    return 1
  fi

  if [ "$serial_max_ms" -gt "$PORTABLE_SERIAL_MAX_WEIGHT_MS" ]; then
    log "coverage guard: largest portable serial shard packs ${serial_max_ms}ms above the ${PORTABLE_SERIAL_MAX_WEIGHT_MS}ms target"
    log "refresh CI hints and rebalance or add shards; do not raise the job timeout: docs/fm-test-portable-shards.md"
    rm -rf "$tmp"
    return 1
  fi

  if [ -x "$ROOT/bin/fm-test-isolation-proof.sh" ]; then
    "$ROOT/bin/fm-test-isolation-proof.sh" --list | LC_ALL=C sort -u >"$tmp/proof_list"
    if ! cmp -s "$tmp/proven" "$tmp/proof_list"; then
      log "coverage guard: embedded proven-isolated set diverges from bin/fm-test-isolation-proof.sh --list"
      LC_ALL=C comm -3 "$tmp/proven" "$tmp/proof_list" >&2 || true
      rm -rf "$tmp"
      return 1
    fi
  fi

  # Keep these estimates derived from the membership and hint owners; see the
  # header for the distinction between packed weights and measured job time.
  read -r p1_ms p1_unhinted <<<"$(list_portable_parallel_1 | portable_parallel_lane_weight)"
  read -r p2_ms p2_unhinted <<<"$(list_portable_parallel_2 | portable_parallel_lane_weight)"
  parallel_max_ms=$p1_ms
  [ "$p2_ms" -le "$parallel_max_ms" ] || parallel_max_ms=$p2_ms
  parallel_imbalance_ms=$((p1_ms - p2_ms))
  [ "$parallel_imbalance_ms" -ge 0 ] || parallel_imbalance_ms=$((-parallel_imbalance_ms))

  printf 'FM_TEST_COVERAGE ok total=%s parallel=%s parallel_max_ms=%s parallel_imbalance_ms=%s parallel_unhinted=%s serial=%s serial_shards=%s serial_unhinted=%s serial_max_ms=%s serial_budget_ms=%s serial_oversized=%s herdr=%s\n' \
    "$(wc -l <"$tmp/all" | tr -d ' ')" \
    "$(wc -l <"$tmp/shards_union" | tr -d ' ')" \
    "$parallel_max_ms" \
    "$parallel_imbalance_ms" \
    "$((p1_unhinted + p2_unhinted))" \
    "$(wc -l <"$tmp/serial" | tr -d ' ')" \
    "$PORTABLE_SERIAL_SHARDS" \
    "$unhinted" \
    "$serial_max_ms" \
    "$PORTABLE_SERIAL_MAX_WEIGHT_MS" \
    "$serial_oversized" \
    "$(wc -l <"$tmp/herdr" | tr -d ' ')"
  rm -rf "$tmp"
  return 0
}

aggregate_timing_json() {
  local out=$1
  shift
  [ "$#" -gt 0 ] || die "--aggregate-json requires at least one input timing JSON"
  command -v python3 >/dev/null 2>&1 || die "--aggregate-json requires python3"
  python3 - "$out" "$@" <<'PY'
import json, sys
from pathlib import Path

out = Path(sys.argv[1])
inputs = [Path(p) for p in sys.argv[2:]]
lanes = []
all_scripts = []
failed = 0
skipped = 0
timed_out = None
total = 0
wall_ms = 0
for path in inputs:
    doc = json.loads(path.read_text(encoding="utf-8"))
    summary = doc.get("summary") or {}
    lane = {
        "path": str(path),
        "run_id": doc.get("run_id"),
        "selection": doc.get("selection"),
        "started_at": doc.get("started_at"),
        "finished_at": doc.get("finished_at"),
        "summary": summary,
    }
    lanes.append(lane)
    total += int(summary.get("total") or 0)
    failed += int(summary.get("failed") or 0)
    skipped += int(summary.get("skipped_gate") or 0)
    if "timed_out" in summary:
        timed_out = (timed_out or 0) + int(summary["timed_out"])
    wall_ms = max(wall_ms, int(summary.get("duration_ms") or 0))
    for s in doc.get("scripts") or []:
        row = dict(s)
        row["lane_selection"] = doc.get("selection")
        row["lane_run_id"] = doc.get("run_id")
        all_scripts.append(row)

all_scripts.sort(key=lambda s: (-int(s.get("duration_ms") or 0), s.get("path") or ""))
agg = {
    "kind": "aggregate",
    "lanes": lanes,
    "summary": {
        "lanes": len(lanes),
        "total": total,
        "failed": failed,
        "skipped_gate": skipped,
        "critical_path_duration_ms": wall_ms,
    },
    "scripts": all_scripts,
    "slowest": all_scripts[:15],
}
timeout_field = ""
if timed_out is not None:
    agg["summary"]["timed_out"] = timed_out
    timeout_field = f" timed_out={timed_out}"
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(json.dumps(agg, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(f"FM_TEST_AGGREGATE lanes={len(lanes)} total={total} failed={failed} skipped_gate={skipped}{timeout_field} critical_path_duration_ms={wall_ms}")
PY
}

all_repo_tests() {
  # Deterministic lexical order (same as bash glob expansion under LC_ALL=C).
  local f
  # shellcheck disable=SC2035
  for f in tests/*.test.sh; do
    [ -f "$f" ] || continue
    printf '%s\n' "$f"
  done | LC_ALL=C sort
}

normalize_script_path() {
  local p=$1
  case "$p" in
    /*) printf '%s\n' "$p" ;;
    tests/*|./tests/*)
      p=${p#./}
      printf '%s\n' "$p"
      ;;
    *.test.sh)
      if [ -f "tests/$p" ]; then
        printf 'tests/%s\n' "$p"
      else
        printf '%s\n' "$p"
      fi
      ;;
    *)
      printf '%s\n' "$p"
      ;;
  esac
}

# Append unique relative-or-absolute script paths to SCRIPTS.
add_script() {
  local p existing
  p=$(normalize_script_path "$1")
  for existing in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    [ "$existing" = "$p" ] && return 0
  done
  SCRIPTS+=("$p")
}

select_all() {
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    add_script "$s"
  done < <(all_repo_tests)
}

select_family() {
  local want=$1 s REPLY_FAMILY found=0
  [ -n "$want" ] || die "--family requires a name"
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    family_for_basename_var "${s##*/}"
    if [ "$REPLY_FAMILY" = "$want" ]; then
      add_script "$s"
      found=1
    fi
  done < <(all_repo_tests)
  [ "$found" -eq 1 ] || die "no tests mapped to family '$want'"
}

families_for_test_reference() {  # <needle>...
  local s needle REPLY_FAMILY
  local found=0
  local -a needles=() tests=()
  for needle in "$@"; do needles+=(-e "$needle"); done
  while IFS= read -r s; do
    [ -n "$s" ] && tests+=("$s")
  done < <(all_repo_tests)
  [ "${#tests[@]}" -gt 0 ] || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    family_for_basename_var "${s##*/}"
    printf '%s\n' "$REPLY_FAMILY"
    found=1
  done < <(grep -Fl "${needles[@]}" "${tests[@]}" 2>/dev/null || true)
  [ "$found" -eq 1 ]
}

# Tests that name <needle>, selected as individual scripts rather than widened
# to each referencing test's whole family. A direct reference is per-script
# evidence, so it selects per script: one real-Herdr E2E sourcing a shared
# helper must not drag in every other script of that expensive family.
scripts_for_test_reference() {
  local needle=$1 s
  local found=0
  local -a tests=()
  while IFS= read -r s; do
    [ -n "$s" ] && tests+=("$s")
  done < <(all_repo_tests)
  [ "${#tests[@]}" -gt 0 ] || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    printf '__script__:%s\n' "${s##*/}"
    found=1
  done < <(grep -Fl -e "$needle" "${tests[@]}" 2>/dev/null || true)
  [ "$found" -eq 1 ]
}

# bin/ scripts other than <needle> itself that name <needle>.
bin_consumers_of() {
  local needle=$1 b
  local -a bins=()
  for b in bin/*.sh bin/backends/*.sh; do
    [ -f "$b" ] || continue
    [ "${b##*/}" = "$needle" ] && continue
    bins+=("$b")
  done
  [ "${#bins[@]}" -gt 0 ] || return 0
  grep -Fl -e "$needle" "${bins[@]}" 2>/dev/null || true
}

# An unmapped bin/ path has no curated family of its own. Its blast radius is
# the tests that name it, plus the curated families of the bin/ scripts that
# consume it. Direct test references resolve per script (above) while consumer
# scripts resolve back through the curated map, so genuine family-level
# coupling a maintainer recorded is preserved while an incidental single-script
# reference no longer selects that script's whole family.
BIN_FALLBACK_DEPTH=0
families_for_unmapped_bin() {
  local path=$1 needle consumer out found=0
  needle=$(basename "$path")
  if out=$(scripts_for_test_reference "$needle"); then
    printf '%s\n' "$out"
    found=1
  fi
  if [ "$BIN_FALLBACK_DEPTH" -lt 2 ]; then
    BIN_FALLBACK_DEPTH=$((BIN_FALLBACK_DEPTH + 1))
    while IFS= read -r consumer; do
      [ -n "$consumer" ] || continue
      out=$(families_for_changed_path "$consumer" | grep -v -e '^__unmapped__:' -e '^__docs__:' || true)
      if [ -n "$out" ]; then
        printf '%s\n' "$out"
        found=1
      fi
    done < <(bin_consumers_of "$needle")
    BIN_FALLBACK_DEPTH=$((BIN_FALLBACK_DEPTH - 1))
  fi
  [ "$found" -eq 1 ]
}

# Conservative path → family map. Over-selects rather than under-selects.
# Never expands to the complete suite.
families_for_changed_path() {
  local path=$1 fixture_ref capture_ref
  case "$path" in
    bin/fm-remote*|bin/fm-secondmate*)
      printf '%s\n' "__script__:fm-remote-inherit-generation.test.sh"
      ;;
  esac
  case "$path" in
    tests/fm-test-queue-pty.py)
      printf '%s\n' '__script__:fm-test-queue.test.sh'
      ;;
    tests/fm-backend-herdr-eventwait.test.py)
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      ;;
    tests/fm-usage-limit-pane-live.test.sh)
      printf '%s\n' "__script__:fm-usage-limit-pane-live.test.sh"
      printf '%s\n' "__script__:fm-usage-limit-pane-pending.test.sh"
      ;;
    tests/*.test.sh)
      # A single test file change selects only that script via basename family
      # resolution in the caller; emit a marker family of __script__
      printf '%s\n' "__script__:$(basename "$path")"
      ;;
    bin/fm-test-run.sh)
      # Deliberately the WHOLE family, not just the two contract tests. This
      # runner executes every pure-contract-unit script, so a change to it is
      # only proven by running them: its own contract test passing says the
      # runner's logic is right, not that the suite it drives still runs.
      printf '%s\n' pure-contract-unit
      # Only this script wraps each suite in run_script_bounded's fixture Git
      # isolation, and only a standalone-family script proves it.
      printf '%s\n' "__script__:fm-test-fixtures.test.sh"
      ;;
    bin/fm-test-isolation-proof.sh)
      # Same reason as the runner above: the proof drives every
      # pure-contract-unit script. It runs each candidate directly, never
      # through run_script_bounded, so it cannot regress fixture Git isolation.
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-test-tap-verify.sh)
      printf '%s\n' "__script__:fm-test-tap-verify.test.sh"
      ;;
    bin/fm-test-linux.sh|tests/linux/Dockerfile)
      printf '%s\n' "__script__:fm-test-linux.test.sh"
      ;;
    bin/backends/herdr*|bin/fm-herdr-lab.sh|bin/fm-herdr-owned-xdg.sh|tests/herdr-test-safety.sh|tests/herdr-client-pair-fixture.sh|tests/herdr-owned-xdg.sh)
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      printf '%s\n' pure-contract-unit
      printf '%s\n' "__script__:fm-herdr-owned-xdg-live-e2e.test.sh"
      printf '%s\n' "__script__:fm-herdr-secondmate-watch-live-e2e.test.sh"
      printf '%s\n' "__script__:fm-watchdog-herdr-path.test.sh"
      ;;
    bin/fm-herdr-session-cleanup.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/zellij*|tests/zellij-test-safety.sh)
      printf '%s\n' zellij
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/cmux*|tests/cmux-test-safety.sh)
      printf '%s\n' cmux
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/paseo*)
      printf '%s\n' paseo
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/rex*|bin/fm-rex-marks.sh|tests/rex-test-safety.sh)
      printf '%s\n' rex
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/tern*|tests/tern-test-safety.sh)
      printf '%s\n' tern
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/hc.sh|bin/fm-hc-lab.sh|tests/hc-test-safety.sh)
      printf '%s\n' hc
      printf '%s\n' backend-dispatch
      printf '%s\n' "__script__:fm-backend-hc-liveness-live-e2e.test.sh"
      ;;
    bin/fm-install-hc.sh)
      printf '%s\n' pure-contract-unit
      # Pin changes also select the hc family so the real lane's
      # coverage re-runs, mirroring the real-herdr-gated arm above.
      printf '%s\n' hc
      ;;
    bin/backends/orca*)
      printf '%s\n' backend-dispatch
      printf '%s\n' orca
      printf '%s\n' "__script__:fm-blip-retry.test.sh"
      ;;
    bin/backends/tmux.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' orca
      ;;
    bin/backends/t3code*|bin/fm-t3-mcp.mjs)
      printf '%s\n' backend-dispatch
      families_for_unmapped_bin "$path" || true
      ;;
    tests/t3-fake-*)
      families_for_test_reference "$(basename "$path")" t3-fake-lib.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    bin/fm-backend.sh|bin/fm-backend-hometag-lib.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-agent-process-lib.sh)
      # The shared harness-process classifier feeds both the tmux and Herdr
      # liveness verdicts, so a change to it is proven by both backends' suites.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-herdr-gated
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-task-budget.sh|bin/fm-task-budget.py)
      printf '%s\n' '__script__:fm-task-budget.test.sh'
      printf '%s\n' '__script__:fm-task-budget-live-e2e.test.sh'
      ;;
    bin/fm-handoff-trigger.sh)
      printf '%s\n' '__script__:fm-handoff-trigger.test.sh'
      printf '%s\n' '__script__:fm-handoff-trigger-live-e2e.test.sh'
      ;;
    bin/fm-pstack-verify-hook.sh)
      printf '%s\n' '__script__:fm-pstack-verify-hook.test.sh'
      ;;
    bin/fm-captain-nudge.sh|bin/fm-captain-nudge-lib.sh)
      printf '%s\n' '__script__:fm-captain-nudge.test.sh'
      ;;
    bin/fm-permission-route.sh)
      # The route answers a prompt the vendor raises: the portable suite pins
      # its verdicts, the wiring suite drives the hooks the spawn generates, and
      # the live guard asks the installed Claude Code.
      printf '%s\n' "__script__:fm-permission-route.test.sh"
      printf '%s\n' "__script__:fm-permission-prompt.test.sh"
      printf '%s\n' "__script__:fm-busy-adapter-wiring.test.sh"
      printf '%s\n' "__script__:fm-permission-route-live-e2e.test.sh"
      ;;
    bin/fm-watchdog.sh|bin/fm-watchdog-lib.sh|bin/fm-permission-prompt.sh)
      printf '%s\n' watcher-wake-lock
      printf '%s\n' "__script__:fm-permission-prompt.test.sh"
      printf '%s\n' "__script__:fm-permission-route.test.sh"
      printf '%s\n' "__script__:fm-backend-t3code.test.sh"
      printf '%s\n' "__script__:fm-watchdog.test.sh"
      printf '%s\n' "__script__:fm-watchdog-herdr-path.test.sh"
      printf '%s\n' "__script__:fm-quota-guard.test.sh"
      printf '%s\n' "__script__:fm-watchdog-live.test.sh"
      printf '%s\n' "__script__:fm-usage-limit-pane-live.test.sh"
      printf '%s\n' "__script__:fm-usage-limit-pane-pending.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch.test.sh"
      ;;
    bin/fm-watch*|bin/fm-classify-lib.sh)
      printf '%s\n' watcher-wake-lock
      printf '%s\n' "__script__:fm-backend-t3code.test.sh"
      printf '%s\n' "__script__:fm-parser-properties.test.sh"
      ;;
    bin/fm-wake*|bin/fm-inactive-reconcile.sh|\
    bin/fm-daemon*|bin/fm-turnend-guard*|bin/fm-guard.sh)
      printf '%s\n' watcher-wake-lock
      ;;
    bin/fm-afk*)
      printf '%s\n' afk
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-supervision-host.sh|bin/fm-supervision-handoff.sh|bin/fm-supervision-engine-lib.sh|\
    bin/fm-branch-report.sh|bin/fm-branch-dispatch.mjs)
      # The supervision host and its parts: both portable suites and live guards, plus
      # the Claude Stop hook that runs it.
      printf '%s\n' afk
      printf '%s\n' "__script__:fm-claude-stop-autoarm.test.sh"
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-supervisor-target-lib.sh)
      printf '%s\n' watcher-wake-lock
      printf '%s\n' real-herdr-gated
      printf '%s\n' live-harness-optin
      printf '%s\n' afk
      ;;
    bin/fm-startup-memory-budget.sh|bin/fm-startup-memory-budget-lib.sh)
      printf '%s\n' secondmate
      printf '%s\n' session-bootstrap
      ;;
    bin/fm-secondmate*)
      printf '%s\n' secondmate
      printf '%s\n' "__script__:fm-backend-t3code.test.sh"
      ;;
    bin/fm-blip-retry-lib.sh)
      printf '%s\n' "__script__:fm-blip-retry.test.sh"
      printf '%s\n' "__script__:fm-orca-buffer-cap.test.sh"
      ;;
    bin/fm-on.sh)
      printf '%s\n' secondmate
      printf '%s\n' "__script__:fm-blip-retry.test.sh"
      ;;
    bin/fm-remote*|bin/fm-home-seed.sh|\
    bin/fm-backlog-handoff.sh|bin/fm-backlog-receive.sh|bin/fm-procevent-remote-reply.sh|\
    bin/fm-config-inherit-lib.sh|bin/fm-config-push.sh|bin/fm-shared*|\
    bin/fm-stow-cascade.sh)
      printf '%s\n' secondmate
      ;;
    bin/fm-session-start.sh|bin/fm-fleet-sync.sh|\
    bin/fm-sessionstart-nudge.sh|bin/fm-startup-network.sh|bin/fm-unpushed-reconcile.sh|bin/fm-tangle*|bin/fm-update.sh|\
    bin/fm-gate-refuse*|bin/fm-lock*)
      printf '%s\n' session-bootstrap
      ;;
    bin/fm-bootstrap.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-brief.test.sh"
      ;;
    bin/fm-quota-axi-lib.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-capacity.test.sh"
      printf '%s\n' "__script__:fm-claude-account-quota.test.sh"
      printf '%s\n' "__script__:fm-quota-guard.test.sh"
      ;;
    bin/fm-procevent-quota.sh)
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      ;;
    bin/fm-procevent-factory.sh)
      printf '%s\n' "__script__:fm-procevent-factory.test.sh"
      ;;
    bin/fm-quota-alloc.sh)
      printf '%s\n' "__script__:fm-quota-alloc.test.sh"
      ;;
    bin/fm-quota-choose.sh|bin/fm-claude-seed.manifest)
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch.test.sh"
      ;;
    bin/fm-claude-account-quota.sh)
      printf '%s\n' "__script__:fm-claude-account-quota.test.sh"
      ;;
    bin/fm-quota-guard.sh|bin/fm-quota-guard-check-lib.sh)
      printf '%s\n' "__script__:fm-quota-guard.test.sh"
      printf '%s\n' "__script__:fm-watchdog.test.sh"
      ;;
    bin/fm-dispatch-resolve.sh)
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      ;;
    bin/fm-lane-preflight-lib.sh)
      printf '%s\n' "__script__:fm-lane-preflight.test.sh"
      ;;
    bin/fm-bug-bot-handoff.py)
      printf '%s\n' "__script__:fm-bug-bot-handoff.test.sh"
      ;;
    bin/fm-capacity.sh)
      printf '%s\n' "__script__:fm-capacity.test.sh"
      printf '%s\n' "__script__:fm-project-capacity.test.sh"
      ;;
    bin/fm-disk-alarm.sh|bin/fm-disk-retry.sh)
      printf '%s\n' "__script__:fm-disk-alarm.test.sh"
      ;;
    bin/fm-host-reclaim.sh)
      printf '%s\n' "__script__:fm-host-reclaim.test.sh"
      ;;
    bin/fm-memory-guard.sh)
      printf '%s\n' "__script__:fm-memory-guard.test.sh"
      printf '%s\n' "__script__:fm-watchdog.test.sh"
      ;;
    bin/fm-env-lib.sh)
      # The one .env accessor, sourced by bin/fm-x-lib.sh (Relay token) and
      # bin/fm-dispatch-resolve.sh (TYPESAFE_API_KEY).
      printf '%s\n' pr-forge
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      ;;
    .pi/extensions/fm-primary-read-repetition.ts|.pi/extensions/lib/fm-primary-read-repetition-policy.ts|tests/fixtures/fm-read-repetition-sdk.mjs|tests/fixtures/fm-read-repetition-live.mjs)
      printf '%s\n' __script__:fm-read-repetition.test.sh
      printf '%s\n' __script__:fm-read-repetition-live.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      ;;
    .pi/extensions/fm-branch-supervision.ts|.pi/extensions/lib/fm-async-exec.ts|\
    .pi/extensions/lib/fm-branch-dispatch.ts|.pi/extensions/lib/fm-native-contract.ts)
      # The portable suites that actually load these files, named one by one.
      # Left unmapped, a Pi extension library resolves through the reference
      # scan, which widens to each referencing suite's WHOLE family - and
      # these suites sit in four different families, so that pulls in dozens
      # of suites with nothing to do with Pi.
      printf '%s\n' __script__:fm-pi-branch-extension.test.sh
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-wake-queue.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' __script__:fm-supervision-host.test.sh
      printf '%s\n' __script__:fm-supervision-host-mirror.test.sh
      printf '%s\n' __script__:fm-supervision-host-fork.test.sh
      printf '%s\n' __script__:fm-supervision-host-drain.test.sh
      printf '%s\n' __script__:fm-supervision-host-hook.test.sh
      printf '%s\n' __script__:fm-supervision-host-park.test.sh
      # Whether an arriving outcome still lets the captain type is a fact only
      # a real Pi TUI can answer, so the live guards are selected too.
      printf '%s\n' live-harness-optin
      ;;
    .pi/extensions/lib/fm-operational-input.ts)
      # The same rule for the operational-input library, whose reach is wider:
      # every Pi extension that classifies or encodes operational text.
      printf '%s\n' __script__:fm-pi-windows-shell-invocation.test.sh
      printf '%s\n' __script__:fm-pi-branch-extension.test.sh
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-turnend-guard.test.sh
      printf '%s\n' __script__:fm-sessionstart-nudge.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    .claude/mods/firstmate-calm/*|.pi/extensions/lib/fm-calm-working-ship.ts|\
    .pi/extensions/lib/fm-calm-working-ship-sprite.ts)
      # The Claude Code Calm mod and the sprite core it shares with the Pi Calm
      # extension: the portable Node checks, the Pi suites that draw the shared
      # sprite, the Pi typecheck, and the Claude-dependent guards.
      printf '%s\n' __script__:fm-calm-claude-mod.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    .cursor/agent-kit.md|.cursor/catalog.yaml|.cursor/bin/ak|.cursor/bin/ak.js|.cursor/bin/ak-gate.mjs|bin/fm-agent-kit-pin.sh)
      printf '%s\n' "__script__:fm-agent-kit-pin.test.sh"
      ;;
    .cursor/skills/*|.cursor/agents/*|.cursor/rules/*|.cursor/roles/*|\
    .cursor/references/*|.cursor/schemas/*|.cursor/templates/*|\
    .cursor/licenses/*)
      # Vendored overlay content has no Firstmate behavior test of its own.
      # Any other .cursor path falls through to the reference-scan catch-all.
      ;;
    .agents/hooks.json|bin/fm-sessionstart-agy.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' watcher-wake-lock
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-sessionstart-run.sh|.claude/settings.json|.codex/hooks.json|\
    .pi/extensions/fm-primary-turnend-guard.ts)
      # The run tier's two harness-supplied facts (source vocabulary and
      # context-reset stdout injection) only show up against a real harness.
      printf '%s\n' __script__:fm-pi-windows-shell-invocation.test.sh
      printf '%s\n' __script__:fm-pstack-verify-hook.test.sh
      printf '%s\n' session-bootstrap
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-extension.mjs|bin/fm-extension.sh|docs/examples/process-event-extension/*)
      printf '%s\n' __script__:fm-extension-binding.test.sh
      printf '%s\n' __script__:fm-procevent-extension-errors.test.sh
      ;;
    bin/fm-procevent.sh|bin/fm-procevent-lib.sh|bin/fm-procevent-extension-capture.pl)
      printf '%s\n' __script__:fm-procevent-no-mistakes.test.sh
      printf '%s\n' __script__:fm-extension-binding.test.sh
      printf '%s\n' __script__:fm-procevent-extension-errors.test.sh
      printf '%s\n' __script__:fm-procevent.test.sh
      printf '%s\n' __script__:fm-procevent-when.test.sh
      printf '%s\n' __script__:fm-procevent-factory.test.sh
      printf '%s\n' __script__:fm-remote-reply.test.sh
      ;;
    bin/fm-procevent-no-mistakes.sh)
      printf '%s\n' __script__:fm-procevent-no-mistakes.test.sh
      ;;
    bin/fm-timeout-lib.sh)
      # The shared hard bound: session start's runtime bound, the fleet/bearings
      # snapshots, the vendor auth probe, the stow cascade's per-home step, and
      # the wedge detector's worktree write probe all depend on it.
      printf '%s\n' session-bootstrap
      printf '%s\n' snapshot-bearings
      printf '%s\n' pure-contract-unit
      printf '%s\n' secondmate
      printf '%s\n' watcher-wake-lock
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      ;;
    bin/fm-closeout.sh)
      printf '%s\n' "__script__:fm-closeout.test.sh"
      ;;
    bin/fm-task-reap.sh)
      printf '%s\n' "__script__:fm-task-reap.test.sh"
      printf '%s\n' "__script__:fm-closeout.test.sh"
      ;;
    bin/fm-salvage.sh)
      printf '%s\n' "__script__:fm-salvage.test.sh"
      ;;
    bin/fm-teardown.sh)
      printf '%s\n' pr-forge
      printf '%s\n' "__script__:fm-closeout.test.sh"
      printf '%s\n' "__script__:fm-backend-t3code.test.sh"
      ;;
    bin/fm-merge-review.sh)
      printf '%s\n' pr-forge
      printf '%s\n' "__script__:fm-merge-review-live.test.sh"
      ;;
    bin/fm-pr-behind.sh)
      printf '%s\n' "__script__:fm-pr-behind.test.sh"
      ;;
    bin/fm-pr-*|bin/fm-merge-gate*|bin/fm-merge-local.sh|bin/fm-review-diff.sh|bin/fm-self-land.sh|\
    bin/fm-x-*|bin/fm-check*|bin/fm-pipeline-spend.sh)
      printf '%s\n' pr-forge
      ;;
    bin/fm-nm-run-lib.sh|bin/fm-nm-snapshot.py)
      # Shared no-mistakes run-attribution primitives and read-only SQLite
      # snapshot helper, used by bin/fm-crew-state.sh (pure-contract-unit),
      # bin/fm-fleet-snapshot.sh (snapshot-bearings), bin/fm-heartbeat.sh,
      # bin/fm-ready-pr-discovery.sh, bin/fm-teardown.sh's pre-teardown run
      # abort (pr-forge), and bin/fm-rex-marks.sh's validation progress (rex).
      # Its ci-monitor readers also decide the completion listener's wake.
      printf '%s\n' pure-contract-unit
      printf '%s\n' snapshot-bearings
      printf '%s\n' pr-forge
      printf '%s\n' rex
      printf '%s\n' __script__:fm-procevent-no-mistakes.test.sh
      printf '%s\n' "__script__:fm-heartbeat.test.sh"
      printf '%s\n' "__script__:fm-ready-pr-discovery.test.sh"
      ;;
    bin/fm-control-lib.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      ;;
    bin/fm-composer-lib.sh)
      # The shared shape catalogue is vendor-rendered signal; a change to it
      # re-selects the live guard (fm-composer-matrix-live-e2e) alongside the
      # portable families.
      printf '%s\n' backend-dispatch
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      printf '%s\n' "__script__:fm-permission-prompt.test.sh"
      ;;
    bin/fm-spawn.sh|bin/fm-send.sh|bin/fm-harness.sh|\
    bin/fm-peek.sh|bin/fm-composer*)
      printf '%s\n' backend-dispatch
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-kimi-trust-lib.sh)
      # Kimi's folder-prompt predicates are vendor-rendered signal: the Kimi
      # suite replays recorded prompts, and the live guard
      # (fm-kimi-trust-prompt-live-e2e) asks the installed binary.
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-task-inbox-lib.sh)
      # The steering-inbox record/doorbell/ladder owner: fm-send's data plane
      # (backend-dispatch), the watcher's re-ring check (watcher-wake-lock),
      # and the live doorbell guard against real harnesses.
      printf '%s\n' backend-dispatch
      printf '%s\n' watcher-wake-lock
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-cpu-helper.py)
      printf '%s\n' pure-contract-unit
      printf '%s\n' snapshot-bearings
      printf '%s\n' "__script__:fm-heartbeat.test.sh"
      ;;
    bin/fm-bearings-snapshot.sh|bin/fm-fleet-snapshot.sh|bin/fm-fleet-view.sh|bin/fm-contributions.sh|bin/fm-contributions.jq|\
    bin/fm-home-summary-refresh.sh)
      printf '%s\n' snapshot-bearings
      ;;
    bin/fm-host-audit.sh)
      printf '%s\n' "__script__:fm-host-audit.test.sh"
      ;;
    bin/fm-host-cleanup.sh)
      printf '%s\n' "__script__:fm-host-cleanup.test.sh"
      ;;
    bin/fm-host-ledger.sh)
      printf '%s\n' "__script__:fm-host-ledger.test.sh"
      ;;
    bin/fm-ci-select.sh)
      printf '%s\n' "__script__:fm-ci-select.test.sh"
      printf '%s\n' "__script__:fm-ci-workflow.test.sh"
      ;;
    bin/fm-install-herdr.sh|bin/fm-install-treehouse.sh|bin/fm-herdr-ci-cleanup.sh)
      printf '%s\n' pure-contract-unit
      # Pin or cleanup changes also select the real-Herdr family so the required
      # lane's contract coverage re-runs.
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-lint.sh|bin/fm-lint-workflows.sh|bin/fm-install-shellcheck.sh|\
    bin/fm-install-actionlint.sh|\
    bin/fm-brief.sh|bin/fm-ensure-agents-md.sh|bin/fm-crew-state.sh|\
    bin/fm-captain-hold.sh|bin/fm-hold-reason-lib.sh|bin/fm-supervision*|bin/fm-transition-lib.sh|\
    bin/fm-tmux-lib.sh|bin/fm-operational-input.sh|bin/fm-tasks-axi-lib.sh|\
    bin/fm-vendor-auth-probe.sh|\
    bin/fm-primary-scope-lib.sh|bin/fm-project-mode.sh|bin/fm-forge-detect.sh|bin/fm-promote.sh|bin/fm-park.sh|\
    bin/fm-ff-lib.sh|bin/fm-gotmp*|bin/*pretool*)
      printf '%s\n' pure-contract-unit
      ;;
    .agents/skills/quota-array-dispatch/SKILL.md)
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      ;;
    .agents/skills/harness-adapters/SKILL.md|.agents/skills/harness-adapters/references/*)
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      ;;
    .agents/skills/*/SKILL.md)
      printf '%s\n' pure-contract-unit
      ;;
    .github/workflows/ci.yml|.no-mistakes.yaml)
      printf '%s\n' pure-contract-unit
      printf '%s\n' real-herdr-gated
      ;;
    docs/fm-test-portable-shards.md|docs/fm-test-isolation-proof.md|\
    docs/fm-test-isolation-proof.json)
      printf '%s\n' pure-contract-unit
      ;;
    fmd/*)
      # No suite builds the crate; these hold bash to the fixtures and rules
      # fmd mirrors, and check fmd itself where a binary exists.
      printf '%s\n' "__script__:fm-fmd.test.sh"
      printf '%s\n' "__script__:fm-fmd-shadow.test.sh"
      printf '%s\n' "__script__:fm-parser-properties.test.sh"
      ;;
    .github/*|.gitattributes|.tasks.toml|AGENTS.md|CLAUDE.md|CONTRIBUTING.md|\
    docs/configuration.md|docs/supervision-protocols/*)
      printf '%s\n' pure-contract-unit
      ;;
    tests/git-config-helpers.sh)
      # The reference scan is not transitive, so match the two helpers that
      # source this one as well: most suites inherit it only through them.
      families_for_test_reference git-config-helpers.sh lib.sh herdr-test-safety.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    tests/wake-helpers.sh)
      # Both supervision suites inherit wake fixtures through their helper.
      families_for_test_reference wake-helpers.sh supervision-host-helpers.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    tests/fixtures/*/*)
      # A fixture belongs to whichever suite reads its directory, found by the
      # same reference scan used for shared helpers. Keyed on the directory
      # rather than the file so adding a fixture selects the same suite.
      # A removed fixture directory has no consuming suite left to select.
      fixture_ref=${path#tests/fixtures/}
      fixture_ref=${fixture_ref%%/*}
      if [ -d "tests/fixtures/$fixture_ref" ]; then
        families_for_test_reference "fixtures/$fixture_ref" \
          || printf '%s\n' "__unmapped__:$path"
      fi
      ;;
    tests/captures/*/*)
      # A recorded capture selects the suites that read its directory, by the
      # same rule as a fixture directory.
      capture_ref=${path#tests/captures/}
      capture_ref=${capture_ref%%/*}
      if [ -d "tests/captures/$capture_ref" ]; then
        families_for_test_reference "captures/$capture_ref" \
          || printf '%s\n' "__unmapped__:$path"
      fi
      ;;
    tests/lib.sh|tests/*-helpers.sh|tests/*-common.sh|tests/fixtures.sh|tests/*-fixture.sh)
      # Shared top-level test files, selected by the suites that name them.
      # Must stay below the tests/fixtures/*/* arm: a case glob's * spans /, so
      # tests/*-fixture.sh would otherwise swallow a nested
      # tests/fixtures/<dir>/<name>-fixture.sh and scan for its basename
      # instead of the fixture directory its readers actually name.
      families_for_test_reference "$(basename "$path")" \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    bin/*)
      # A deleted script has no consuming suite left to select, the same rule
      # the fixture case above applies. Refusing on its absent mapping would
      # make every retirement branch unable to select its changed tests.
      if [ -e "$path" ]; then
        families_for_unmapped_bin "$path" \
          || printf '%s\n' "__unmapped__:$path"
      fi
      ;;
    tests/*)
      printf '%s\n' "__unmapped__:$path"
      ;;
    tools/formal/*|docs/formal/*)
      printf '%s\n' "__script__:fm-formal-fleet-lock.test.sh"
      ;;
    tools/replay/*|docs/rfc/captain-session-replay.md)
      printf '%s\n' "__script__:fm-state-verify.test.sh"
      ;;
    README.md|LICENSE|assets/*|docs/*|.gitignore)
      printf '%s\n' "__docs__:$path"
      ;;
    *)
      if [ -e "$path" ]; then
        families_for_test_reference "$path" \
          || printf '%s\n' "__unmapped__:$path"
      else
        # A retired source path with no remaining test consumer cannot select
        # a runnable suite. Known source paths above retain their mappings,
        # and a still-referenced removal is found by the same reference scan.
        families_for_test_reference "$path" || true
      fi
      ;;
  esac
}

select_changed() {
  local base=$1 path entry fam script_name s path_is_docs changed_paths=0 docs_paths=0
  local committed uncommitted untracked
  local -a wanted_families=()
  local -a wanted_scripts=()

  if ! git -C "$ROOT" rev-parse --verify "$base" >/dev/null 2>&1; then
    die "changed-file base ref not found: $base (pass --base <ref>)"
  fi

  # A listing that fails leaves its changes unclassified, so it stops the run
  # rather than letting the other listings decide it, for example as a
  # documentation-only change.
  committed=$(git -C "$ROOT" diff --name-only "${base}...HEAD" 2>/dev/null) \
    || die "cannot list the files changed since $base: git diff --name-only ${base}...HEAD failed"
  uncommitted=$(git -C "$ROOT" diff --name-only HEAD 2>/dev/null) \
    || die "cannot list the uncommitted changes: git diff --name-only HEAD failed"
  untracked=$(git -C "$ROOT" ls-files --others --exclude-standard 2>/dev/null) \
    || die "cannot list the untracked files: git ls-files --others --exclude-standard failed"

  while IFS= read -r path; do
    [ -n "$path" ] || continue
    changed_paths=$((changed_paths + 1))
    path_is_docs=0
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      case "$entry" in
        __docs__:*)
          path_is_docs=1
          ;;
        __script__:*)
          script_name=${entry#__script__:}
          wanted_scripts+=("$script_name")
          ;;
        __unmapped__:*)
          die "no changed-test mapping for source path: ${entry#__unmapped__:}"
          ;;
        *)
          wanted_families+=("$entry")
          ;;
      esac
    done < <(families_for_changed_path "$path")
    [ "$path_is_docs" -eq 0 ] || docs_paths=$((docs_paths + 1))
  done < <(printf '%s\n' "$committed" "$uncommitted" "$untracked")

  # Dedup families
  local f seen_f
  local -a unique_families=()
  for f in "${wanted_families[@]+"${wanted_families[@]}"}"; do
    seen_f=0
    for u in "${unique_families[@]+"${unique_families[@]}"}"; do
      [ "$u" = "$f" ] && { seen_f=1; break; }
    done
    [ "$seen_f" -eq 0 ] && unique_families+=("$f")
  done

  for f in "${unique_families[@]+"${unique_families[@]}"}"; do
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      if [ "$(family_for_basename "$(basename "$s")")" = "$f" ]; then
        add_script "$s"
      fi
    done < <(all_repo_tests)
  done

  for script_name in "${wanted_scripts[@]+"${wanted_scripts[@]}"}"; do
    if [ -f "tests/$script_name" ]; then
      add_script "tests/$script_name"
    fi
  done

  if [ "${#SCRIPTS[@]}" -eq 0 ]; then
    if [ "$changed_paths" -gt 0 ] && [ "$docs_paths" -eq "$changed_paths" ]; then
      DOCS_ONLY_SELECTION=1
    else
      log "no tests selected for changes vs $base (map is conservative; use --all for the complete suite)"
    fi
  fi
}

# Run select_changed under the time left in --suite-timeout-secs (header
# "--changed is always bounded"): a stalled git read or mapping scan ends the
# selection at the bound, and SELECTION_TIMED_OUT=1 leaves SCRIPTS empty so the
# run fails as one that executed no test. The selection runs in a bounded
# subshell, which hands back its scripts and documentation-only result in a
# file; a refusal inside it (exit 2) ends this run with the same status.
select_changed_within_suite_bound() {  # <base>
  local base=$1 left_ms left out rc=0 s
  left_ms=$(( SUITE_TIMEOUT_SECS * 1000 - ($(now_ms) - RUN_STARTED_MS) ))
  if [ "$left_ms" -le 0 ]; then
    SELECTION_TIMED_OUT=1
    return 0
  fi
  # The bound takes whole seconds. Rounding the time left up, not down, keeps
  # the startup's few milliseconds from refusing the selection outright under
  # a one-second suite bound; the selection can end under a second past it.
  left=$(( (left_ms + 999) / 1000 ))
  load_timeout_lib
  out=$(mktemp "${TMPDIR:-/tmp}/fm-test-run-selection.XXXXXX") \
    || die "cannot create a temporary file for the changed-file selection"
  fm_run_timed_fn "$left" select_changed_into "$base" "$out" || rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    rm -f "$out"
    SELECTION_TIMED_OUT=1
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    rm -f "$out"
    exit "$rc"
  fi
  while IFS= read -r s; do
    case "$s" in
      __docs_only__) DOCS_ONLY_SELECTION=1 ;;
      ?*) add_script "$s" ;;
    esac
  done <"$out"
  rm -f "$out"
}

# shellcheck disable=SC2329 # Invoked indirectly through fm_run_timed_fn.
select_changed_into() {  # <base> <file>
  local s
  refuse_primary_checkout_for_task
  select_changed "$1"
  : >"$2"
  for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    printf '%s\n' "$s" >>"$2"
  done
  [ "$DOCS_ONLY_SELECTION" -eq 0 ] || printf '__docs_only__\n' >>"$2"
}

detect_gate_skip() {
  # True when the first non-empty output line is a skip: gate message.
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  case "$first" in
    skip:*) return 0 ;;
    *) return 1 ;;
  esac
}

# Echo the reason a gate skip gave, i.e. the first meaningful output line with
# its leading "skip:" removed. Tabs and stray whitespace are folded so the
# reason stays one field of the tab-separated record the JSON artifact is built
# from. Callers only use this once detect_gate_skip has already said yes.
gate_skip_reason() {
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  first=${first#skip:}
  printf '%s\n' "$first" | tr '\t' ' ' | sed -e 's/^ *//' -e 's/ *$//'
}

# True when any output line contains "skip: <token>" (token may contain spaces).
detect_gate_skip_token() {
  local file=$1 token=$2
  [ -n "$token" ] || return 1
  grep -F -q "skip: $token" "$file" 2>/dev/null
}

apply_exclude_families() {
  local s fam keep ex
  local -a kept=()
  [ "${#EXCLUDE_FAMILIES[@]}" -gt 0 ] || return 0
  for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    fam=$(family_for_basename "$(basename "$s")")
    keep=1
    for ex in "${EXCLUDE_FAMILIES[@]+"${EXCLUDE_FAMILIES[@]}"}"; do
      if [ "$fam" = "$ex" ]; then
        keep=0
        break
      fi
    done
    [ "$keep" -eq 1 ] && kept+=("$s")
  done
  SCRIPTS=("${kept[@]+"${kept[@]}"}")
}

write_json_artifact() {
  local out=$1
  local started=$2
  local finished=$3
  local run_id=$4
  local total=$5
  local failed=$6
  local skipped=$7
  local timed_out=${QUEUED_RUN:+$8}
  local duration=$9
  local selection=${10}
  local records_file=${11}
  local families_file=${12}

  if ! command -v python3 >/dev/null 2>&1; then
    die "--json requires python3 to emit a valid timing artifact"
  fi

  python3 - "$out" "$started" "$finished" "$run_id" "$total" "$failed" "$skipped" "$timed_out" "$duration" "$selection" "$records_file" "$families_file" <<'PY'
import json, sys

out, started, finished, run_id, total, failed, skipped, timed_out, duration, selection, records_file, families_file = sys.argv[1:]

scripts = []
with open(records_file, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        path, family, expected, exit_s, dur_s, gate, reason, to_s = line.split("\t")
        scripts.append({
            "path": path,
            "family": family,
            "expected_gate_skip": expected,
            "duration_ms": int(dur_s),
            "exit": int(exit_s),
            "gate_skip": gate == "true",
            "gate_skip_reason": reason,
            **({"timed_out": to_s == "true"} if timed_out else {}),
        })

families = []
with open(families_file, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        name, count_s, dur_s, failed_s, to_s = line.split("\t")
        families.append({
            "name": name,
            "count": int(count_s),
            "duration_ms": int(dur_s),
            "failed": int(failed_s),
            **({"timed_out": int(to_s)} if timed_out else {}),
        })

doc = {
    "run_id": run_id,
    "started_at": started,
    "finished_at": finished,
    "selection": selection,
    "summary": {
        "total": int(total),
        "failed": int(failed),
        "skipped_gate": int(skipped),
        **({"timed_out": int(timed_out)} if timed_out else {}),
        "duration_ms": int(duration),
    },
    "scripts": scripts,
    "families": families,
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --all)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=all
      shift
      ;;
    --family)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--family requires a name"
      MODE=family
      FAMILY=$2
      shift 2
      ;;
    --family=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=family
      FAMILY=${1#--family=}
      shift
      ;;
    --lane)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--lane requires a name (see --list-lanes)"
      MODE=lane
      LANE=$2
      shift 2
      ;;
    --lane=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=lane
      LANE=${1#--lane=}
      shift
      ;;
    --proven-isolated)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=proven-isolated
      shift
      ;;
    --changed)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=changed
      shift
      ;;
    --base)
      [ "$#" -gt 1 ] || die "--base requires a git ref"
      BASE_REF=$2
      shift 2
      ;;
    --base=*)
      BASE_REF=${1#--base=}
      shift
      ;;
    --json)
      [ "$#" -gt 1 ] || die "--json requires a path"
      JSON_PATH=$2
      shift 2
      ;;
    --json=*)
      JSON_PATH=${1#--json=}
      shift
      ;;
    --jobs)
      [ "$#" -gt 1 ] || die "--jobs requires a positive integer"
      JOBS=$2
      JOBS_EXPLICIT=1
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#--jobs=}
      JOBS_EXPLICIT=1
      shift
      ;;
    --max-wall-ms)
      [ "$#" -gt 1 ] || die "--max-wall-ms requires a positive integer"
      MAX_WALL_MS=$2
      shift 2
      ;;
    --max-wall-ms=*)
      MAX_WALL_MS=${1#--max-wall-ms=}
      shift
      ;;
    --per-script-timeout-secs)
      [ "$#" -gt 1 ] || die "--per-script-timeout-secs requires a whole number of seconds"
      PER_SCRIPT_TIMEOUT_SECS=$2
      PER_SCRIPT_TIMEOUT_EXPLICIT=1
      shift 2
      ;;
    --per-script-timeout-secs=*)
      PER_SCRIPT_TIMEOUT_SECS=${1#--per-script-timeout-secs=}
      PER_SCRIPT_TIMEOUT_EXPLICIT=1
      shift
      ;;
    --suite-timeout-secs)
      [ "$#" -gt 1 ] || die "--suite-timeout-secs requires a whole number of seconds"
      SUITE_TIMEOUT_SECS=$2
      shift 2
      ;;
    --suite-timeout-secs=*)
      SUITE_TIMEOUT_SECS=${1#--suite-timeout-secs=}
      shift
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    --list-scheduled)
      LIST_SCHEDULED=1
      shift
      ;;
    --list-families)
      LIST_FAMILIES=1
      shift
      ;;
    --list-concurrent-safe-families)
      LIST_CONCURRENT_SAFE_FAMILIES=1
      shift
      ;;
    --concurrent-safe-family-jobs-max)
      [ "$#" -gt 1 ] || die "--concurrent-safe-family-jobs-max requires a family name"
      concurrent_safe_family_jobs_max "$2"
      exit 0
      ;;
    --concurrent-safe-family-jobs-max=*)
      concurrent_safe_family_jobs_max "${1#--concurrent-safe-family-jobs-max=}"
      exit 0
      ;;
    --list-lanes)
      LIST_LANES=1
      shift
      ;;
    --check-coverage)
      CHECK_COVERAGE=1
      shift
      ;;
    --aggregate-json)
      [ "$#" -gt 1 ] || die "--aggregate-json requires an output path"
      AGGREGATE_OUT=$2
      shift 2
      # Remaining args after options will be collected as inputs below via MODE.
      # For aggregation we accept only input JSON paths as free args after this.
      MODE=aggregate
      ;;
    --exclude-family)
      [ "$#" -gt 1 ] || die "--exclude-family requires a name"
      EXCLUDE_FAMILIES+=("$2")
      shift 2
      ;;
    --exclude-family=*)
      EXCLUDE_FAMILIES+=("${1#--exclude-family=}")
      shift
      ;;
    --fail-on-gate-skip)
      [ "$#" -gt 1 ] || die "--fail-on-gate-skip requires a token (e.g. 'herdr not found')"
      FAIL_ON_GATE_SKIP=$2
      shift 2
      ;;
    --fail-on-gate-skip=*)
      FAIL_ON_GATE_SKIP=${1#--fail-on-gate-skip=}
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        SCRIPTS+=("$1")
        shift
      done
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      if [ "${MODE:-}" = "aggregate" ]; then
        SCRIPTS+=("$1")
      elif [ -z "$MODE" ] || [ "$MODE" = scripts ]; then
        MODE=scripts
        SCRIPTS+=("$1")
      else
        die "script paths cannot be combined with --$MODE"
      fi
      shift
      ;;
  esac
done

if [ "$LIST_FAMILIES" -eq 1 ]; then
  list_known_families
  exit 0
fi

if [ "$LIST_CONCURRENT_SAFE_FAMILIES" -eq 1 ]; then
  list_concurrent_safe_families
  exit 0
fi

if [ "$LIST_LANES" -eq 1 ]; then
  list_known_lanes
  exit 0
fi

if [ "$CHECK_COVERAGE" -eq 1 ]; then
  run_coverage_guard
  exit $?
fi

if [ "${MODE:-}" = "aggregate" ]; then
  [ -n "$AGGREGATE_OUT" ] || die "--aggregate-json requires an output path"
  [ "${#SCRIPTS[@]}" -gt 0 ] || die "--aggregate-json requires at least one input timing JSON"
  for s in "${SCRIPTS[@]}"; do
    [ -f "$s" ] || die "aggregate input not found: $s"
  done
  aggregate_timing_json "$AGGREGATE_OUT" "${SCRIPTS[@]}"
  exit 0
fi

case "$JOBS" in
  ''|*[!0-9]*) die "--jobs must be a positive integer" ;;
esac
[ "$JOBS" -ge 1 ] || die "--jobs must be >= 1"
[ "$JOBS" -le "$JOBS_MAX" ] || die "--jobs is capped at $JOBS_MAX (got $JOBS)"

if [ -n "$MAX_WALL_MS" ]; then
  case "$MAX_WALL_MS" in
    ''|*[!0-9]*) die "--max-wall-ms requires a positive integer" ;;
  esac
  [ "$MAX_WALL_MS" -gt 0 ] || die "--max-wall-ms requires a positive integer"
fi

case "$PER_SCRIPT_TIMEOUT_SECS" in
  ''|*[!0-9]*) die "--per-script-timeout-secs requires a whole number of seconds (0 disables)" ;;
esac
case "$SUITE_TIMEOUT_SECS" in
  ''|*[!0-9]*) die "--suite-timeout-secs requires a whole number of seconds (0 disables)" ;;
esac

case "${FM_TEST_RUN_QUEUE:-auto}" in
  auto) if [ "${GITHUB_ACTIONS:-}" = true ]; then QUEUE_ADMISSION=0; else QUEUE_ADMISSION=1; fi ;;
  off) QUEUE_ADMISSION=0 ;;
  *) die "FM_TEST_RUN_QUEUE must be auto or off (got '${FM_TEST_RUN_QUEUE}')" ;;
esac

# Refuse before any suite is selected or run. The inspection modes execute
# nothing: --list-families, --list-concurrent-safe-families, --list-lanes,
# --check-coverage, --concurrent-safe-family-jobs-max and --aggregate-json have
# already exited above, and --list/--list-scheduled print their selection and
# exit below. An unset MODE still falls through to the usage error, so a caller
# who named no selection mode is told that rather than this.
# A --changed run makes this check first inside its bounded selection
# (select_changed_into), so its git reads count against the suite bound too.
if [ -n "${MODE:-}" ] && [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ] \
  && [ "$MODE" != changed ]; then
  refuse_primary_checkout_for_task
fi

QUEUED_RUN=
if [ "${FM_TEST_RUN_INNER:-}" != 1 ] && [ -n "${FM_TEST_QUEUE_HELD:-}" ]; then
  QUEUED_RUN=true
  if [ "$PER_SCRIPT_TIMEOUT_EXPLICIT" -eq 0 ]; then
    PER_SCRIPT_TIMEOUT_SECS=$QUEUE_DEFAULT_PER_SCRIPT_TIMEOUT_SECS
  fi
fi
if [ "${MODE:-}" = changed ]; then
  if [ "$PER_SCRIPT_TIMEOUT_EXPLICIT" -eq 0 ] || [ "$PER_SCRIPT_TIMEOUT_SECS" -eq 0 ]; then
    CHANGED_LONG_SCRIPT_EXCEPTION=1
    [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ] || PER_SCRIPT_TIMEOUT_SECS=$CHANGED_DEFAULT_TIMEOUT_SECS
  fi
  [ "$SUITE_TIMEOUT_SECS" -gt 0 ] || SUITE_TIMEOUT_SECS=$CHANGED_DEFAULT_SUITE_TIMEOUT_SECS
fi

case "${MODE:-}" in
  all)
    select_all
    SELECTION_DESC="all"
    ;;
  family)
    select_family "$FAMILY"
    SELECTION_DESC="family=$FAMILY"
    ;;
  lane)
    select_lane "$LANE"
    SELECTION_DESC="lane=$LANE"
    ;;
  proven-isolated)
    select_proven_isolated
    SELECTION_DESC="proven-isolated"
    ;;
  changed)
    # --list and --list-scheduled print a selection and run nothing, so only a
    # run spends its suite bound on selecting.
    if [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ]; then
      select_changed_within_suite_bound "$BASE_REF"
    else
      select_changed "$BASE_REF"
    fi
    SELECTION_DESC="changed:base=$BASE_REF"
    ;;
  scripts)
    # Normalize and re-add through add_script for consistent paths.
    raw=("${SCRIPTS[@]+"${SCRIPTS[@]}"}")
    SCRIPTS=()
    for s in "${raw[@]}"; do
      add_script "$s"
    done
    SELECTION_DESC="scripts"
    ;;
  *)
    die "select with --all, --family <name>, --lane <name>, --proven-isolated, --changed, or one or more script paths (see --help)"
    ;;
esac

apply_exclude_families
if [ "${#EXCLUDE_FAMILIES[@]}" -gt 0 ]; then
  SELECTION_DESC="${SELECTION_DESC};exclude-family=$(IFS=,; printf '%s' "${EXCLUDE_FAMILIES[*]}")"
fi
if [ -n "$FAIL_ON_GATE_SKIP" ]; then
  SELECTION_DESC="${SELECTION_DESC};fail-on-gate-skip=$FAIL_ON_GATE_SKIP"
fi
if [ "$LIST_ONLY" -eq 1 ] || [ "$LIST_SCHEDULED" -eq 1 ]; then
  if [ "$LIST_SCHEDULED" -eq 1 ]; then
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      case "$MODE:$LANE" in
        lane:portable-parallel-1|lane:portable-parallel-2)
          printf '%s\t%s\n' "$(portable_parallel_weight_for "$s")" "$s"
          ;;
        *)
          printf '%s\t%s\n' "$(portable_serial_weight_for "$s")" "$s"
          ;;
      esac
    done | LC_ALL=C sort -t"$(printf '\t')" -k1,1nr -k2,2 | cut -f2-
  else
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      printf '%s\n' "$s"
    done
  fi
  exit 0
fi

# An empty selection reports its summary here rather than falling through.
# Exiting here also keeps every array expansion below off the empty-array path:
# under `set -u`, bash 3.2 (the stock macOS shell) treats "${arr[@]}" on an
# empty array as an unbound-variable error, while bash 4.4+ makes it a harmless
# no-op. A contributor on stock macOS who changes only documentation still gets
# total=0 and the summary rather than a crash, and exit 1, because a run that
# executed no test cannot pass (header "Exit status").
if [ "${#SCRIPTS[@]}" -eq 0 ]; then
  empty_rc=1
  if [ "$SELECTION_TIMED_OUT" -eq 1 ]; then
    log "nothing to run: the changed-file selection did not finish within the suite bound of ${SUITE_TIMEOUT_SECS}s, and a run that executed no test cannot pass"
  elif [ "$DOCS_ONLY_SELECTION" -eq 1 ]; then
    log "nothing to run: this is a documentation-only change (every changed file is README.md, LICENSE, assets/*, docs/* or .gitignore, which map to no test), so it passes"
    empty_rc=0
  else
    log "nothing to run: the selection is empty, and a run that executed no test cannot pass"
  fi
  empty_finished_ms=$(now_ms)
  empty_duration=$((empty_finished_ms - RUN_STARTED_MS))
  [ "$empty_duration" -ge 0 ] || empty_duration=0
  printf 'FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0%s duration_ms=%s\n' "${QUEUED_RUN:+ timed_out=0}" "$empty_duration"
  # The budget covers the whole invocation, so a selection phase that outran it
  # still fails - reporting zero work is not the same as reporting no time.
  if [ -n "$MAX_WALL_MS" ]; then
    printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$empty_duration"
    if [ "$empty_duration" -gt "$MAX_WALL_MS" ]; then
      log "wall-clock budget exceeded: ${empty_duration}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
      empty_rc=1
    fi
  fi
  if [ -n "$JSON_PATH" ]; then
    empty_rec=$(mktemp)
    empty_fam=$(mktemp)
    : >"$empty_rec"
    : >"$empty_fam"
    empty_finished_iso=$(now_iso)
    mkdir -p "$(dirname "$JSON_PATH")"
    write_json_artifact "$JSON_PATH" "$RUN_STARTED_ISO" "$empty_finished_iso" \
      "fm-test-run-${RUN_STARTED_MS}-$$" 0 0 0 0 "$empty_duration" \
      "$SELECTION_DESC" "$empty_rec" "$empty_fam"
    rm -f "$empty_rec" "$empty_fam"
  fi
  exit "$empty_rc"
fi

# Verify selected scripts exist before starting.
for s in "${SCRIPTS[@]}"; do
  [ -f "$s" ] || die "test script not found: $s"
  [ -x "$s" ] || [ -r "$s" ] || die "test script not readable: $s"
done

# Plain --changed and a plain list of script paths both use the bounded
# representative-suite scheduler; numeric --jobs retains the strict all-script
# admission rule below. Naming scripts is how a local verification round asks
# for exactly those subjects, so it gets bounded concurrency rather than a
# serial chain of separate runs.
# The curated selections stay untouched: --lane composes CI shards whose serial
# lane must stay strictly serial, --family is what the required Herdr lane runs,
# and --all is a deliberate complete regression.
AUTO_CONCURRENCY=0
if { [ "$MODE" = changed ] || [ "$MODE" = scripts ]; } && [ "$JOBS_EXPLICIT" -eq 0 ]; then
  auto_admissible=0
  for s in "${SCRIPTS[@]}"; do
    script_allows_concurrency "$s" && auto_admissible=$((auto_admissible + 1))
  done
  if [ "$auto_admissible" -gt 1 ]; then
    JOBS=$(cpu_count)
    [ "$JOBS" -le 4 ] || JOBS=4
    [ "$JOBS" -ge 1 ] || JOBS=1
    [ "$JOBS" -eq 1 ] || AUTO_CONCURRENCY=1
  fi
fi
if [ "$JOBS" -gt 1 ] || [ "$MODE" = changed ] || [ "$MODE" = scripts ]; then
  SELECTION_DESC="${SELECTION_DESC};jobs=$JOBS"
fi

# An explicit --jobs names a concurrency for exactly the selection given, so an
# unproven script in it is a refusal rather than something to schedule around.
if [ "$JOBS" -gt 1 ] && [ "$AUTO_CONCURRENCY" -eq 0 ]; then
  # A single heavy suite can occupy a whole serial shard. Its family may have
  # a separate concurrency proof, but that never changes this lane's contract.
  if [ "$MODE" = lane ]; then
    case "$LANE" in
      portable-serial|portable-serial-*) die "--jobs $JOBS refused: portable serial lanes stay serial; use --jobs 1" ;;
    esac
  fi
  for s in "${SCRIPTS[@]}"; do
    if ! script_allows_concurrency "$s"; then
      die "--jobs $JOBS refused: $s is not in the proven-isolated set (see bin/fm-test-isolation-proof.sh --list) and its family has no recorded concurrent proof. Unproven stateful scripts stay serial."
    fi
    if ! is_proven_isolated_script "$s"; then
      family=$(family_for_basename "$(basename "$s")")
      family_jobs_max=$(concurrent_safe_family_jobs_max "$family")
      [ "$JOBS" -le "$family_jobs_max" ] \
        || die "--jobs $JOBS refused: family $family is proven only up to $family_jobs_max concurrent workers"
    fi
  done
fi

# Machine-wide admission and the per-slot inner-script cap (header "Machine-wide
# admission"). Placed after every refusal and the empty-selection exit, so only
# a run that will execute scripts ever takes a ticket.
if [ "${FM_TEST_RUN_ADMITTED:-}" = 1 ]; then
  unset FM_TEST_RUN_ADMITTED
  [ -f "${FM_TEST_QUEUE_HELD:-}" ] \
    || die "queue admission returned without a served ticket (FM_TEST_QUEUE_HELD is empty or missing)"
elif [ "${FM_TEST_RUN_INNER:-}" != 1 ] && [ "$QUEUE_ADMISSION" -eq 1 ]; then
  case "$MODE" in
    all|family|lane|proven-isolated)
      queue_bin="$ROOT/bin/fm-test-queue.sh"
      [ -f "$queue_bin" ] && [ -r "$queue_bin" ] \
        || die "broad selection $SELECTION_DESC needs the machine-wide test queue, but $queue_bin is missing; set FM_TEST_RUN_QUEUE=off only on a dedicated machine"
      export FM_TEST_RUN_ADMITTED=1
      [ -z "$JSON_PATH" ] || export FM_TEST_QUEUE_REMOTE_DISABLE=1
      exec "$BASH" "$queue_bin" run --label "fm-test-run $SELECTION_DESC" -- \
        bash "$SELF" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
      ;;
  esac
fi
if [ "$QUEUED_RUN" = true ] && [ "$JOBS" -gt "$SLOT_JOBS_MAX" ]; then
  log "inside a served test-queue ticket: lowering --jobs $JOBS to $SLOT_JOBS_MAX inner scripts per slot"
  case "$SELECTION_DESC" in
    *";jobs=$JOBS") SELECTION_DESC="${SELECTION_DESC%;jobs="$JOBS"};jobs=$SLOT_JOBS_MAX" ;;
  esac
  JOBS=$SLOT_JOBS_MAX
fi
export FM_TEST_RUN_INNER=1

# Split the run into proven concurrent phases and an unproven remainder.
# Individually proven scripts share one phase. Scripts admitted only by a family
# proof get a separate phase per family, because that proof establishes safety
# only among members of that family. The serial remainder runs after every
# concurrent phase, never beside another test.
CONCURRENT_SCRIPTS=()
SERIAL_TAIL_SCRIPTS=()
CONCURRENT_PHASE_BREAK=__fm_test_concurrent_phase_break__
if [ "$JOBS" -gt 1 ]; then
  SCHEDULE_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-test-sched.XXXXXX")
  : >"$SCHEDULE_TMP"
  for s in "${SCRIPTS[@]}"; do
    if script_allows_concurrency "$s"; then
      if is_proven_isolated_script "$s"; then
        phase=0
      else
        family=$(family_for_basename "$(basename "$s")")
        phase=1
        while IFS= read -r admitted_family; do
          [ "$family" = "$admitted_family" ] && break
          phase=$((phase + 1))
        done < <(list_concurrent_safe_families)
      fi
      # Longest first within each isolation phase: workers are handed scripts
      # in order, so starting the longest last strands it at the tail.
      printf '%s\t%s\t%s\n' "$phase" "$(portable_serial_weight_for "$s")" "$s" >>"$SCHEDULE_TMP"
    else
      SERIAL_TAIL_SCRIPTS+=("$s")
    fi
  done
  previous_phase=
  while IFS=$'\t' read -r phase _weight s; do
    [ -n "$s" ] || continue
    if [ -n "$previous_phase" ] && [ "$phase" != "$previous_phase" ]; then
      CONCURRENT_SCRIPTS+=("$CONCURRENT_PHASE_BREAK")
    fi
    CONCURRENT_SCRIPTS+=("$s")
    previous_phase=$phase
  done < <(LC_ALL=C sort -t"$(printf '\t')" -k1,1n -k2,2nr -k3,3 "$SCHEDULE_TMP")
  rm -f "$SCHEDULE_TMP"
fi

if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ] || [ "$SUITE_TIMEOUT_SECS" -gt 0 ]; then
  load_timeout_lib
fi

RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run.XXXXXX")
RECORDS="$RUN_TMP/records.tsv"
FAMILIES_TSV="$RUN_TMP/families.tsv"
: >"$RECORDS"
declare -a WORKER_PIDS=()
declare -a WORKER_IDX=()
declare -a WORKER_SCRIPTS=()

# Invoked indirectly by the EXIT trap below.
# shellcheck disable=SC2329
cleanup_run() {
  rm -rf "$RUN_TMP"
}

trap cleanup_run EXIT

# Native Windows Bash layers keep the direct path: they give this runner no
# dependable POSIX process groups or FIFOs to own a script with.
SCRIPT_GROUPS=1
case "$(uname -s)" in
  MINGW*|MSYS*) SCRIPT_GROUPS=0 ;;
esac

# How long a script whose runner died without releasing it gets to end on TERM
# before its group is killed.
SCRIPT_GROUP_KILL_GRACE_SECS=5

RUN_ID="fm-test-run-${RUN_STARTED_MS}-$$"
TOTAL=0
FAILED=0
SKIPPED_GATE=0
TIMED_OUT=0
NOT_STARTED=0
AGG_RC=0
LAST_SCRIPT_TIMED_OUT=false

# Family accumulators as TSV lines updated in-memory via temp files.
# family -> count, duration_ms, failed, timed_out
family_bump() {
  local fam=$1 dur=$2 failed_delta=$3 timed_out_delta=${4:-0}
  local line name count duration failed_count timed_out_count rest
  local found=0
  local tmp="$RUN_TMP/families.new"
  : >"$tmp"
  if [ -s "$FAMILIES_TSV" ]; then
    while IFS= read -r line; do
      name=${line%%$'\t'*}
      rest=${line#*$'\t'}
      count=${rest%%$'\t'*}
      rest=${rest#*$'\t'}
      duration=${rest%%$'\t'*}
      rest=${rest#*$'\t'}
      failed_count=${rest%%$'\t'*}
      timed_out_count=${rest#*$'\t'}
      if [ "$name" = "$fam" ]; then
        count=$((count + 1))
        duration=$((duration + dur))
        failed_count=$((failed_count + failed_delta))
        timed_out_count=$((timed_out_count + timed_out_delta))
        found=1
      fi
      printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$count" "$duration" "$failed_count" "$timed_out_count" >>"$tmp"
    done <"$FAMILIES_TSV"
  fi
  if [ "$found" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$fam" 1 "$dur" "$failed_delta" "$timed_out_delta" >>"$tmp"
  fi
  mv "$tmp" "$FAMILIES_TSV"
}

record_script_result() {
  local script=$1 rc=$2 duration=$3 out=$4 end_iso=$5 timed_out=${6:-false}
  local base family expected gate_skip gate_reason fail_delta timed_out_delta
  base=$(basename "$script")
  family=$(family_for_basename "$base")
  expected=$(expected_gate_skip_for_family "$family")

  if [ -n "$FAIL_ON_GATE_SKIP" ] && detect_gate_skip_token "$out" "$FAIL_ON_GATE_SKIP"; then
    log "required gate skip token seen in $script: skip: $FAIL_ON_GATE_SKIP"
    rc=1
    timed_out=false
  fi

  gate_skip=false
  gate_reason=
  if [ "$rc" -eq 0 ] && detect_gate_skip "$out"; then
    gate_skip=true
    gate_reason=$(gate_skip_reason "$out")
    SKIPPED_GATE=$((SKIPPED_GATE + 1))
    # A capability skip is the runner's only record of what this host could not
    # exercise, so name it rather than leaving a silent green.
    log "gate skip: $script: ${gate_reason:-<no reason given>}"
  fi

  printf 'FM_TEST_END %s %s exit=%s duration_ms=%s gate_skip=%s%s\n' \
    "$end_iso" "$script" "$rc" "$duration" "$gate_skip" "${QUEUED_RUN:+ timed_out=$timed_out}"

  fail_delta=0
  timed_out_delta=0
  if [ "$timed_out" = true ]; then
    TIMED_OUT=$((TIMED_OUT + 1))
    timed_out_delta=1
    AGG_RC=1
  elif [ "$rc" -ne 0 ]; then
    FAILED=$((FAILED + 1))
    fail_delta=1
    AGG_RC=1
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$script" "$family" "$expected" "$rc" "$duration" "$gate_skip" "$gate_reason" "$timed_out" >>"$RECORDS"
  family_bump "$family" "$duration" "$fail_delta" "$timed_out_delta"
  TOTAL=$((TOTAL + 1))
}

# Print the pid of the shell that calls this. Inside a subshell $$ still names
# the runner, and bash 3.2 has no BASHPID.
current_shell_pid() {
  exec /bin/sh -c 'echo "$PPID"'
}

# The script side of run_script_group: runs in the background shell that job
# control made the leader of a new process group, starts the owner watch inside
# that group, and becomes the command.
script_group_leader() {  # <link> <command...>
  local link=$1 group
  shift
  set +m
  trap - INT HUP TERM
  # The watch's read end opens before the command starts, so a command that
  # finishes at once cannot outrun the watch. fd 9 is the owner's write end.
  exec 7<"$link" 9>&- || exit 125
  group=$(current_shell_pid)
  # A group named after this shell's pid exists only when this shell leads it.
  if ! kill -0 -- "-$group" 2>/dev/null; then
    printf 'fm-test-run: could not give %s its own process group; not running it\n' "$*" >&2
    exit 125
  fi
  # The watch must inherit ignored signals before either child can run.
  trap '' INT HUP TERM
  (
    # A line means the owner released the group. End of file with no line means
    # the owner is gone, and then nothing else would ever end this group.
    trap '' INT HUP TERM
    verdict=
    IFS= read -r verdict <&7 || true
    [ -z "$verdict" ] || exit 0
    kill -TERM -- "-$group" 2>/dev/null || exit 0
    waited=0
    while [ "$waited" -lt "$SCRIPT_GROUP_KILL_GRACE_SECS" ] && kill -0 "$group" 2>/dev/null; do
      sleep 1
      waited=$((waited + 1))
    done
    kill -KILL -- "-$group" 2>/dev/null || true
  ) </dev/null >/dev/null 2>&1 &
  trap - INT HUP TERM
  exec "$@" 7<&-
}

# Run <command...> as the leader of its own process group and return its
# status. A signal the command sends to its own group then reaches nothing
# else: not this runner, and not whatever started this runner.
# <id> only has to be unique within this run.
#
# Owning the group replaces what sharing the runner's group gave for free:
# - INT, HUP and TERM delivered to the calling shell are passed on to the
#   command's group, and the calling shell then ends on that same signal.
# - When the calling shell dies without releasing the group (a hard kill), the
#   owner watch ends the group: TERM, then KILL once the leader has gone or
#   SCRIPT_GROUP_KILL_GRACE_SECS have passed.
# A command that finishes on its own is released, so whatever it left running
# is left alone.
# A terminal or closed stdin becomes /dev/null, because a background group must
# not read the terminal; a redirected stdin is kept.
# Both call sites run with default INT, HUP and TERM dispositions, and this
# function returns with exactly that.
run_script_group() {  # <id> <command...>
  local link="$RUN_TMP/group.$1" leader='' interrupted='' rc=0 monitor_was_on=0
  shift
  rm -f "$link"
  if ! mkfifo "$link"; then
    log "could not create the process-group owner link $link"
    return 125
  fi
  # Read-write never blocks on a FIFO and makes this shell its only writer, so
  # end of file on the watch's side means this shell is gone.
  if ! exec 9<>"$link"; then
    rm -f "$link"
    return 125
  fi
  trap 'interrupted=INT; [ -z "$leader" ] || kill -INT -- "-$leader" 2>/dev/null || true' INT
  trap 'interrupted=HUP; [ -z "$leader" ] || kill -HUP -- "-$leader" 2>/dev/null || true' HUP
  trap 'interrupted=TERM; [ -z "$leader" ] || kill -TERM -- "-$leader" 2>/dev/null || true' TERM
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m
  if [ ! -t 0 ] && ( exec 8<&0 ) 2>/dev/null; then
    { script_group_leader "$link" "$@" 0<&8 8<&- & } 8<&0
  else
    script_group_leader "$link" "$@" </dev/null &
  fi
  leader=$!
  [ "$monitor_was_on" -eq 1 ] || set +m
  # A signal that arrived before the leader was known has not been passed on.
  [ -z "$interrupted" ] || kill -s "$interrupted" -- "-$leader" 2>/dev/null || true
  while [ -z "$interrupted" ]; do
    if wait "$leader"; then rc=0; else rc=$?; fi
    # A trap interrupts wait before the leader has ended.
    kill -0 "$leader" 2>/dev/null || break
  done
  trap - INT HUP TERM
  if [ -z "$interrupted" ]; then
    printf 'released\n' >&9 2>/dev/null || true
  fi
  exec 9>&-
  rm -f "$link"
  if [ -n "$interrupted" ]; then
    kill -s "$interrupted" "$(current_shell_pid)"
    case "$interrupted" in
      INT) return 130 ;;
      HUP) return 129 ;;
      *) return 143 ;;
    esac
  fi
  return "$rc"
}

# The scripts whose recorded successful runtime exceeds the direct --changed
# default of 300s, one "<path> <ms>" per line. These alone get the suite
# bound under either per-script default (header "--changed is always
# bounded"). Each runtime is a slowest successful sample taken under the
# measurement provenance docs/fm-test-portable-shards.md records (Ubuntu CI
# timing artifacts, or a provisional local measurement that doc names). A
# derived or rounded estimate is not a
# recorded runtime and never qualifies a script. The list is independent of the
# scheduling weight tables: editing a weight never changes a timeout.
changed_long_script_runtimes() {
  cat <<'EOF'
tests/fm-captain-hold-lifecycle.test.sh 659650
tests/fm-lint.test.sh 433053
tests/fm-monitor-watchdog.test.sh 302047
tests/fm-pr-check-security.test.sh 382322
tests/fm-pr-merge.test.sh 442015
tests/fm-procevent.test.sh 339254
tests/fm-public-followup.test.sh 465889
tests/fm-remote-secondmate-lifecycle-e2e.test.sh 575847
tests/fm-session-start.test.sh 391855
tests/fm-spawn-dispatch-profile.test.sh 518005
tests/fm-supervision-host-park.test.sh 351454
tests/fm-teardown.test.sh 374320
tests/fm-test-run.test.sh 521211
tests/fm-watch-arm.test.sh 389394
tests/fm-watch-checkpoint.test.sh 525605
tests/fm-watch-triage-pause.test.sh 568429
tests/fm-watch-triage-wedge-defer.test.sh 661765
tests/fm-watch-triage.test.sh 736368
tests/fm-watch-wedge-cap.test.sh 424173
tests/fm-watchdog.test.sh 527813
EOF
}

# Set SCRIPT_BOUND (seconds, 0 for none) and SCRIPT_BOUND_KIND (per-script or
# suite) for a script about to start, from the per-script bound, the
# changed_long_script_runtimes allowlist, and the time left under
# --suite-timeout-secs. Return 1, setting
# nothing, when the suite bound has already been reached, so the script must
# not start.
SCRIPT_BOUND=0
SCRIPT_BOUND_KIND=per-script
script_bound() {  # <script>
  local bound=$PER_SCRIPT_TIMEOUT_SECS kind=per-script left
  if [ "$CHANGED_LONG_SCRIPT_EXCEPTION" -eq 1 ] && [ "$SUITE_TIMEOUT_SECS" -gt 0 ] \
    && changed_long_script_runtimes | awk -v want="$1" '$1 == want { found = 1 } END { exit !found }'; then
    bound=$SUITE_TIMEOUT_SECS
  fi
  if [ "$SUITE_TIMEOUT_SECS" -gt 0 ]; then
    left=$(( (SUITE_TIMEOUT_SECS * 1000 - ($(now_ms) - RUN_STARTED_MS)) / 1000 ))
    [ "$left" -ge 1 ] || return 1
    if [ "$bound" -eq 0 ] || [ "$left" -lt "$bound" ]; then
      bound=$left
      kind=suite
    fi
  fi
  SCRIPT_BOUND=$bound
  SCRIPT_BOUND_KIND=$kind
}

# Record a script the suite bound kept from starting.
record_not_started() {  # <script>
  local script=$1 base family expected out
  base=$(basename "$script")
  family=$(family_for_basename "$base")
  expected=$(expected_gate_skip_for_family "$family")
  NOT_STARTED=$((NOT_STARTED + 1))
  out="$RUN_TMP/not-started.$NOT_STARTED"
  printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
    "$(now_iso)" "$script" "$family" "$expected"
  printf 'not ok - %s was not started: the suite bound of %ss was reached\n' \
    "$script" "$SUITE_TIMEOUT_SECS" | tee "$out"
  record_script_result "$script" 124 0 "$out" "$(now_iso)" "${QUEUED_RUN:-false}"
}

# fm_run_timed with job control on for the call, so a bounded script receives
# INT and QUIT with their default disposition, as an unbounded one does under
# run_script_group. A non-interactive shell without job control starts an
# asynchronous command with both ignored, and a signal ignored at entry cannot
# be restored inside the script; the external timeout mechanism starts the
# script that way.
run_timed_script() {  # <bound> <command...>
  local monitor_was_on=0 rc
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m
  fm_run_timed "$@"
  rc=$?
  [ "$monitor_was_on" -eq 1 ] || set +m
  return "$rc"
}

# Run <script>, capturing output to <out>. <stream> 1 also echoes it live.
# <id> only has to be unique within this run. When <bound> is positive, a
# script that outruns it is terminated and reported as exit 124: a hung script
# must become a bounded failure rather than an unbounded suite, because an
# unbounded suite is what silently outruns its caller's budget. <kind> names
# which bound it was (per-script or suite) for the not ok line.
# Without a bound the script still runs in a process group of its own
# (run_script_group), so no script shares the runner's group in either mode.
run_script_bounded() {  # <script> <out> <stream> <id> <bound> <kind>
  local script=$1 out=$2 stream=$3 id=$4 bound=$5 kind=$6
  LAST_SCRIPT_TIMED_OUT=false
  # Declaring the variables local first keeps the helper's export scoped to this
  # call and its child script, so the runner's own environment is left as the
  # caller had it.
  local GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM
  # shellcheck source=tests/git-config-helpers.sh
  . "$ROOT/tests/git-config-helpers.sh" || return
  local rc stream_pipe tee_pid
  set +e
  if [ "$bound" -gt 0 ]; then
    : >"$out"
    # shellcheck disable=SC2016
    run_timed_script "$bound" bash -c '
      if [ "$3" = 1 ]; then
        bash "$1" 2>&1 | tee "$2"
        rc=${PIPESTATUS[0]}
      else
        bash "$1" >"$2" 2>&1
        rc=$?
      fi
      if [ "$rc" = 124 ]; then : >"$2.exit124"; fi
      exit "$rc"
    ' _ "$script" "$out" "$stream"
    rc=$?
  elif [ "$stream" -eq 1 ]; then
    if [ "$SCRIPT_GROUPS" -eq 1 ]; then
      # tee stays in the runner's group and reads a pipe, so a script that
      # signals its own group cannot cut its captured output short.
      stream_pipe="$RUN_TMP/stream.$id"
      rm -f "$stream_pipe"
      if mkfifo "$stream_pipe"; then
        tee "$out" <"$stream_pipe" &
        tee_pid=$!
        run_script_group "$id" bash "$script" >"$stream_pipe" 2>&1
        rc=$?
        wait "$tee_pid"
        rm -f "$stream_pipe"
      else
        log "could not create the output pipe $stream_pipe"
        rc=125
      fi
    else
      bash "$script" 2>&1 | tee "$out"
      rc=${PIPESTATUS[0]}
    fi
  elif [ "$SCRIPT_GROUPS" -eq 1 ]; then
    run_script_group "$id" bash "$script" >"$out" 2>&1
    rc=$?
  else
    bash "$script" >"$out" 2>&1
    rc=$?
  fi
  if [ "$bound" -gt 0 ] && [ "$rc" -eq 124 ] && [ ! -e "$out.exit124" ]; then
    LAST_SCRIPT_TIMED_OUT=${QUEUED_RUN:-false}
    if [ "$kind" = suite ]; then
      printf 'not ok - %s reached the suite bound of %ss and was terminated\n' \
        "$script" "$SUITE_TIMEOUT_SECS" >>"$out"
    else
      printf 'not ok - %s exceeded the per-script bound of %ss and was terminated\n' \
        "$script" "$bound" >>"$out"
    fi
    [ "$stream" -eq 1 ] && tail -1 "$out"
  fi
  return "$rc"
}

run_one_serial() {
  local script=$1
  local base family expected out begin_iso begin_ms end_ms end_iso duration rc
  if ! script_bound "$script"; then
    record_not_started "$script"
    return 0
  fi
  base=$(basename "$script")
  family=$(family_for_basename "$base")
  expected=$(expected_gate_skip_for_family "$family")
  out="$RUN_TMP/out.$TOTAL"
  begin_iso=$(now_iso)
  begin_ms=$(now_ms)

  printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
    "$begin_iso" "$script" "$family" "$expected"

  set +e
  # Stream live output while retaining a copy for gate-skip detection.
  run_script_bounded "$script" "$out" 1 "s$TOTAL" "$SCRIPT_BOUND" "$SCRIPT_BOUND_KIND"
  rc=$?
  set -e
  : "${rc:=1}"

  end_ms=$(now_ms)
  end_iso=$(now_iso)
  duration=$((end_ms - begin_ms))
  if [ "$duration" -lt 0 ]; then
    duration=0
  fi
  record_script_result "$script" "$rc" "$duration" "$out" "$end_iso" "$LAST_SCRIPT_TIMED_OUT"
}

if [ "$JOBS" -eq 1 ]; then
  for script in "${SCRIPTS[@]}"; do
    run_one_serial "$script"
  done
else
  # Bounded concurrent execution for admitted scripts. Each worker gets a
  # private mode-0700 TMPDIR so mktemp roots cannot collide. Native Windows
  # Bash layers report synthetic POSIX modes, so retain chmod there but enforce
  # its observed mode only where the host reports real POSIX permissions.
  # Retries are never used as a green strategy.
  worker_n=0
  active_workers=0

  worker_root_mode_is_enforceable() {
    case "$(uname -s)" in
      MINGW*|MSYS*) return 1 ;;
      *) return 0 ;;
    esac
  }

  wait_one_job_worker() {
    local slot=$1 pid idx work script rc duration mode out end_iso timed_out
    pid=${WORKER_PIDS[$slot]}
    idx=${WORKER_IDX[$slot]}
    script=${WORKER_SCRIPTS[$slot]}
    set +e
    wait "$pid"
    set -e
    unset 'WORKER_PIDS[slot]'
    unset 'WORKER_IDX[slot]'
    unset 'WORKER_SCRIPTS[slot]'
    active_workers=$((active_workers - 1))
    work="$RUN_TMP/w$idx"
    rc=$(cat "$work/exit" 2>/dev/null || echo 1)
    duration=$(cat "$work/duration_ms" 2>/dev/null || echo 0)
    timed_out=$(cat "$work/timed_out" 2>/dev/null || echo false)
    out="$work/output"
    end_iso=$(now_iso)
    # Replay captured output after the worker finishes so markers stay ordered.
    if [ -s "$out" ]; then
      cat "$out"
    fi
    if worker_root_mode_is_enforceable; then
      mode=$(stat -c %a "$work" 2>/dev/null || /usr/bin/stat -f %Lp "$work" 2>/dev/null || echo unknown)
      case "$mode" in
        700|0700) ;;
        *)
          log "isolation failure: worker root mode is $mode, expected 0700 ($work)"
          rc=1
          timed_out=false
          ;;
      esac
    fi
    record_script_result "$script" "$rc" "$duration" "$out" "$end_iso" "$timed_out"
  }

  worker_pid_is_running() {
    local want=$1 running inventory="$RUN_TMP/running-pids"
    # Keep `jobs` in this shell. A process substitution runs it in a subshell
    # without this shell's job table on Bash 3.2/5.x, falsely reporting every
    # worker complete and making the scheduler wait for the oldest PID.
    jobs -r -p >"$inventory"
    while IFS= read -r running; do
      [ "$running" = "$want" ] && return 0
    done <"$inventory"
    return 1
  }

  wait_one_completed_job_worker() {
    local slot work
    while :; do
      for slot in "${!WORKER_PIDS[@]}"; do
        work="$RUN_TMP/w${WORKER_IDX[$slot]}"
        if [ -f "$work/exit" ] || ! worker_pid_is_running "${WORKER_PIDS[$slot]}"; then
          wait_one_job_worker "$slot"
          return
        fi
      done
      sleep 0.01
    done
  }

  for script in "${CONCURRENT_SCRIPTS[@]+"${CONCURRENT_SCRIPTS[@]}"}"; do
    if [ "$script" = "$CONCURRENT_PHASE_BREAK" ]; then
      while [ "$active_workers" -gt 0 ]; do
        wait_one_completed_job_worker
      done
      continue
    fi
    while [ "$active_workers" -ge "$JOBS" ]; do
      wait_one_completed_job_worker
    done
    if ! script_bound "$script"; then
      record_not_started "$script"
      continue
    fi
    worker_n=$((worker_n + 1))
    work="$RUN_TMP/w$worker_n"
    mkdir -p "$work/tmp"
    chmod 0700 "$work" "$work/tmp" || die "could not chmod 0700 worker root $work"
    base=$(basename "$script")
    family=$(family_for_basename "$base")
    expected=$(expected_gate_skip_for_family "$family")
    printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
      "$(now_iso)" "$script" "$family" "$expected"
    (
      trap - EXIT HUP INT TERM
      set +e
      export TMPDIR="$work/tmp"
      export TMP="$work/tmp"
      unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_ROOT_OVERRIDE \
        FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE FM_BACKEND 2>/dev/null || true
      cd "$ROOT" || exit 1
      begin_ms=$(now_ms)
      set +e
      run_script_bounded "$script" "$work/output" 0 "w$worker_n" "$SCRIPT_BOUND" "$SCRIPT_BOUND_KIND"
      rc=$?
      set -e
      end_ms=$(now_ms)
      duration=$((end_ms - begin_ms))
      if [ "$duration" -lt 0 ]; then
        duration=0
      fi
      printf '%s\n' "$duration" >"$work/duration_ms"
      printf '%s\n' "$LAST_SCRIPT_TIMED_OUT" >"$work/timed_out"
      printf '%s\n' "$rc" >"$work/exit"
      exit 0
    ) &
    worker_pid=$!
    WORKER_PIDS[worker_n]=$worker_pid
    WORKER_IDX[worker_n]=$worker_n
    WORKER_SCRIPTS[worker_n]=$script
    active_workers=$((active_workers + 1))
  done
  while [ "$active_workers" -gt 0 ]; do
    wait_one_completed_job_worker
  done
  # Unproven remainder, after every concurrent worker has finished.
  for script in "${SERIAL_TAIL_SCRIPTS[@]+"${SERIAL_TAIL_SCRIPTS[@]}"}"; do
    run_one_serial "$script"
  done
fi

RUN_FINISHED_ISO=$(now_iso)
RUN_FINISHED_MS=$(now_ms)
RUN_DURATION=$((RUN_FINISHED_MS - RUN_STARTED_MS))
if [ "$RUN_DURATION" -lt 0 ]; then
  RUN_DURATION=0
fi

printf 'FM_TEST_SUMMARY total=%s failed=%s skipped_gate=%s%s duration_ms=%s\n' \
  "$TOTAL" "$FAILED" "$SKIPPED_GATE" "${QUEUED_RUN:+ timed_out=$TIMED_OUT}" "$RUN_DURATION"

if [ "$NOT_STARTED" -gt 0 ]; then
  log "suite bound of ${SUITE_TIMEOUT_SECS}s reached: $NOT_STARTED script(s) not started for $SELECTION_DESC"
fi
# A run that executed no test cannot pass (header "Exit status").
if [ $((TOTAL - SKIPPED_GATE - NOT_STARTED)) -le 0 ]; then
  log "executed no test: $TOTAL selected, $SKIPPED_GATE gate-skipped, $NOT_STARTED not started; a run that executed no test cannot pass"
  AGG_RC=1
fi

if [ -s "$FAMILIES_TSV" ]; then
  # Stable family summary order by name.
  sort -t$'\t' -k1,1 "$FAMILIES_TSV" | while IFS=$'\t' read -r name count duration failed_count timed_out_count; do
    printf 'FM_TEST_SUMMARY_FAMILY family=%s count=%s duration_ms=%s failed=%s%s\n' \
      "$name" "$count" "$duration" "$failed_count" "${QUEUED_RUN:+ timed_out=$timed_out_count}"
  done
fi

# Slowest scripts (top 15) from records.
if [ -s "$RECORDS" ]; then
  rank=1
  sort -t$'\t' -k5,5nr "$RECORDS" | head -n 15 | while IFS=$'\t' read -r path _family _expected _rc duration _gate _reason _timed_out; do
    printf 'FM_TEST_SLOWEST rank=%s script=%s duration_ms=%s\n' \
      "$rank" "$path" "$duration"
    rank=$((rank + 1))
  done
fi

if [ -n "$JSON_PATH" ]; then
  mkdir -p "$(dirname "$JSON_PATH")"
  # Families file may be unsorted; write_json reads as-is (deterministic sort in python).
  if [ -s "$FAMILIES_TSV" ]; then
    sort -t$'\t' -k1,1 "$FAMILIES_TSV" -o "$FAMILIES_TSV"
  else
    : >"$FAMILIES_TSV"
  fi
  set +e
  write_json_artifact "$JSON_PATH" \
    "$RUN_STARTED_ISO" "$RUN_FINISHED_ISO" "$RUN_ID" \
    "$TOTAL" "$FAILED" "$SKIPPED_GATE" "$TIMED_OUT" "$RUN_DURATION" \
    "$SELECTION_DESC" "$RECORDS" "$FAMILIES_TSV"
  json_rc=$?
  set -e
  if [ "$json_rc" -eq 0 ]; then
    log "wrote timing artifact: $JSON_PATH"
  else
    log "timing artifact finalization failed: $JSON_PATH"
    AGG_RC=1
  fi
fi

if [ -n "$MAX_WALL_MS" ]; then
  printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$RUN_DURATION"
  if [ "$RUN_DURATION" -gt "$MAX_WALL_MS" ]; then
    log "wall-clock budget exceeded: ${RUN_DURATION}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
    AGG_RC=1
  fi
fi

exit "$AGG_RC"
