#!/usr/bin/env bash
# Contract tests for bin/fm-test-run.sh - the single owner of behavior suite
# selection, portable lane composition, bounded concurrency, budgets, timing
# markers, JSON artifacts, coverage guard, and aggregate exit status.
#
# These tests intentionally exercise the runner with fixtures, --list, and
# focused scheduler checks, not the complete Firstmate suite.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"

# This file often runs inside a served machine-wide queue ticket. Fixture runs
# model a direct run unless a case passes its own FM_TEST_QUEUE_HELD, so the
# outer ticket must not apply the per-slot job cap to their concurrency checks.
unset FM_TEST_QUEUE_HELD FM_TEST_QUEUE_PER_SCRIPT_TIMEOUT_SECS

assert_present "$RUNNER" "bin/fm-test-run.sh is missing"
[ -x "$RUNNER" ] || fail "bin/fm-test-run.sh must be executable"

test_list_all_exact_suite_coverage() {
  local listed expected missing extra f
  listed=$("$RUNNER" --list --all | LC_ALL=C sort)
  expected=$(
    for f in "$ROOT"/tests/*.test.sh; do
      [ -f "$f" ] || continue
      printf 'tests/%s\n' "$(basename "$f")"
    done | LC_ALL=C sort
  )
  [ -n "$listed" ] || fail "--list --all printed nothing"
  missing=$(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed") || true)
  extra=$(comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed") || true)
  [ -z "$missing" ] || fail "--list --all missing scripts: $missing"
  [ -z "$extra" ] || fail "--list --all unexpected scripts: $extra"
  # No duplicates.
  [ "$(printf '%s\n' "$listed" | uniq | wc -l | tr -d ' ')" = \
    "$(printf '%s\n' "$listed" | wc -l | tr -d ' ')" ] \
    || fail "--list --all must not duplicate scripts"
  pass "exact suite coverage: --all lists every tests/*.test.sh once"
}

test_family_selection() {
  local listed line
  listed=$("$RUNNER" --list --family pure-contract-unit)
  [ -n "$listed" ] || fail "--family pure-contract-unit selected nothing"
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-test-run.test.sh' \
    || fail "pure-contract-unit must include fm-test-run.test.sh"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      tests/*.test.sh) ;;
      *) fail "family selection produced non-test path: $line" ;;
    esac
  done <<<"$listed"
  # Family mode must not equal the complete suite for a narrow family.
  local all_count fam_count
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  fam_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
  [ "$fam_count" -lt "$all_count" ] \
    || fail "pure-contract-unit must be a proper subset of --all"
  pass "family selection returns a proper subset of the suite"
}

test_single_script_selection() {
  local listed
  listed=$("$RUNNER" --list tests/fm-lint.test.sh)
  [ "$listed" = "tests/fm-lint.test.sh" ] \
    || fail "single-script list expected tests/fm-lint.test.sh, got: $listed"
  pass "single-script selection lists exactly that path"
}

test_changed_file_selection_is_conservative() {
  local listed all_count fam_count listed_count
  # A path-mapped pure unit should not expand to --all.
  listed=$("$RUNNER" --list --family pure-contract-unit)
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  fam_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
  [ "$fam_count" -lt "$all_count" ] || fail "changed-informed pure family still full suite"
  # Directly exercise --changed: empty or partial selection is ok; must not
  # exceed the suite and must never silently become --all by accident.
  listed=$("$RUNNER" --list --changed --base HEAD 2>/dev/null || true)
  if [ -n "$listed" ]; then
    listed_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
    [ "$listed_count" -le "$all_count" ] || fail "changed selection larger than suite"
  fi
  # A single test path selects only that script (same contract as a
  # tests/*.test.sh change entry in the map).
  listed=$("$RUNNER" --list tests/fm-brief.test.sh)
  [ "$listed" = "tests/fm-brief.test.sh" ] \
    || fail "test-file-only change contract should select one script"
  pass "changed-file selection stays conservative (never silent full suite)"
}

# A second argument of "real" installs the real bounded-execution libraries, for
# fixtures whose --changed run selects under the suite bound; the default keeps
# bin/fm-timeout-lib.sh an empty mapping subject.
init_changed_fixture_repo() {
  local repo=$1 timeout_lib=${2:-empty} script
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  for script in \
    fm-brief.test.sh \
    fm-ask-user-authority.test.sh \
    fm-documentation-audiences.test.sh \
    fm-test-isolation-proof.test.sh \
    fm-test-run.test.sh \
    fm-test-fixtures.test.sh \
    fm-cd-pretool-check.test.sh \
    fm-daemon.test.sh \
    fm-harness-adapter-instructions-live-e2e.test.sh \
    fm-harness-adapter-references.test.sh \
    fm-backend-herdr-smoke.test.sh \
    fm-secondmate-safety.test.sh \
    fm-session-start.test.sh \
    fm-afk-pi-herdr-return-e2e.test.sh \
    fm-backend.test.sh \
    fm-pr-merge.test.sh \
    fm-procevent-quota.test.sh \
    fm-quota-choose.test.sh \
    fm-pi-watch-extension.test.sh \
    fm-pi-windows-shell-invocation.test.sh \
    fm-afk-return.test.sh \
    fm-bearings-snapshot.test.sh \
    fm-backend-cmux.test.sh \
    fm-backend-zellij.test.sh \
    fm-control-herdr-smoke.test.sh \
    fm-control-relaunch.test.sh \
    fm-backend-orca.test.sh; do
    printf '#!/usr/bin/env bash\n# tests/lib.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  : >"$repo/tests/lib.sh"
  : >"$repo/tests/fm-backend-herdr-eventwait.test.py"
  : >"$repo/bin/fm-supervisor-target-lib.sh"
  : >"$repo/bin/fm-control-lib.sh"
  if [ "$timeout_lib" = real ]; then
    cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/"
  else
    : >"$repo/bin/fm-timeout-lib.sh"
  fi
  : >"$repo/bin/fm-procevent-quota.sh"
  : >"$repo/bin/fm-quota-axi-lib.sh"
  : >"$repo/bin/fm-quota-choose.sh"
  : >"$repo/bin/fm-claude-seed.manifest"
  : >"$repo/bin/unmapped-source.sh"
  # A shared top-level test fixture read by two suites in different families,
  # beside a tests/ file nothing reads at all.
  : >"$repo/tests/shared-probe-fixture.sh"
  : >"$repo/tests/unread-thing.sh"
  printf '# shared-probe-fixture.sh\n' >>"$repo/tests/fm-pr-merge.test.sh"
  printf '# shared-probe-fixture.sh\n' >>"$repo/tests/fm-secondmate-safety.test.sh"
  # A nested fixture whose consuming suite names only the fixture directory,
  # the shape the tests/fixtures/<dir>/ arm is keyed for.
  mkdir -p "$repo/tests/fixtures/demo"
  : >"$repo/tests/fixtures/demo/demo-fixture.sh"
  printf '# tests/fixtures/demo\n' >>"$repo/tests/fm-backend-orca.test.sh"
  # A shared helper with no curated family of its own, named by exactly ONE
  # script of the expensive real-Herdr family and consumed by one curated
  # watcher script. This is the shape that made a one-line helper change select
  # every real-Herdr E2E.
  : >"$repo/bin/shared-probe-lib.sh"
  printf '# shared-probe-lib.sh\n' >>"$repo/tests/fm-backend-herdr-smoke.test.sh"
  # shellcheck disable=SC2016  # literal fixture text: the reference must reach
  # the file verbatim so the changed-file scan can find it, not expand here.
  printf '. "$ROOT/bin/shared-probe-lib.sh"\n' >"$repo/bin/fm-watch-probe.sh"
  printf '# .claude/settings.json\n# .pi/extensions/fm-primary-turnend-guard.ts\n' \
    >>"$repo/tests/fm-cd-pretool-check.test.sh"
  printf '# .pi/extensions/fm-primary-pi-watch.ts\n' >>"$repo/tests/fm-pi-watch-extension.test.sh"
  mkdir -p \
    "$repo/.agents/skills/example" \
    "$repo/.agents/skills/harness-adapters/references/common" \
    "$repo/.claude" "$repo/.pi/extensions" "$repo/docs" "$repo/src"
  : >"$repo/.agents/skills/example/SKILL.md"
  : >"$repo/.agents/skills/harness-adapters/SKILL.md"
  : >"$repo/.agents/skills/harness-adapters/references/common/dispatch.md"
  : >"$repo/.claude/settings.json"
  : >"$repo/.pi/extensions/fm-primary-pi-watch.ts"
  : >"$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions/lib"
  : >"$repo/.pi/extensions/lib/fm-operational-input.ts"
  : >"$repo/docs/fm-test-isolation-proof.md"
  : >"$repo/CONTRIBUTING.md"
  : >"$repo/src/unmapped.ts"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
}

# Build a repository with a primary checkout and one linked worktree, each
# holding a runnable copy of the runner and a probe suite that records the fact
# that it ran. Untracked copies are enough: the runner resolves its root from
# its own path, and the probe is named explicitly.
init_primary_and_linked_worktree() {
  local repo=$1 linked=$2 tree
  fm_git_init_commit "$repo"
  git -C "$repo" worktree add --quiet -b linked-probe "$linked"
  for tree in "$repo" "$linked"; do
    mkdir -p "$tree/bin" "$tree/tests"
    cp "$RUNNER" "$tree/bin/fm-test-run.sh"
    cp "$ROOT/tests/git-config-helpers.sh" "$tree/tests/"
    chmod +x "$tree/bin/fm-test-run.sh"
    cat >"$tree/tests/probe.test.sh" <<PROBE
#!/usr/bin/env bash
echo "ok - probe suite"
: >"$tree/ran"
PROBE
    chmod +x "$tree/tests/probe.test.sh"
  done
}

# A task worker's isolated placement is checked once, when the task starts.
# Nothing re-checks it, so a worker that later changes directory into the
# repository's primary checkout would run this branch-switching suite in the one
# checkout every linked worktree resolves against. The runner refuses that.
test_task_marker_refuses_the_primary_checkout() {
  local tmp repo linked out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-primary.XXXXXX")
  repo="$tmp/repo"
  linked="$tmp/linked"
  init_primary_and_linked_worktree "$repo" "$linked"

  # Marker set, primary checkout: refuse, name the primary, and run nothing.
  out=$(FM_TASK_ID=probe-task "$repo/bin/fm-test-run.sh" tests/probe.test.sh 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "the runner must refuse the primary checkout under a task marker"; }
  assert_contains "$out" "primary checkout" "refusal did not name the primary checkout"
  assert_contains "$out" "FM_TASK_ID=probe-task" "refusal did not name the task marker"
  assert_contains "$out" "task worktree" "refusal did not point at the task worktree"
  assert_not_contains "$out" "FM_TEST_BEGIN" "the refusal must happen before any suite runs"
  assert_absent "$repo/ran" "the refused run still executed a suite"

  # Marker set, linked worktree: the assigned placement, so the suite runs.
  FM_TASK_ID=probe-task "$linked/bin/fm-test-run.sh" tests/probe.test.sh >/dev/null 2>&1 \
    || { rm -rf "$tmp"; fail "the runner must still run in a linked task worktree"; }
  assert_present "$linked/ran" "the linked-worktree run did not execute its suite"

  # No marker: a person in their own checkout is unaffected.
  "$repo/bin/fm-test-run.sh" tests/probe.test.sh >/dev/null 2>&1 \
    || { rm -rf "$tmp"; fail "an unmarked run in the primary checkout must be unchanged"; }
  assert_present "$repo/ran" "the unmarked run did not execute its suite"

  # Inspection executes nothing, so it stays available even in the primary.
  rm -f "$repo/ran"
  out=$(FM_TASK_ID=probe-task "$repo/bin/fm-test-run.sh" --list tests/probe.test.sh 2>&1) \
    || { rm -rf "$tmp"; fail "--list must remain available under a task marker"; }
  [ "$out" = "tests/probe.test.sh" ] \
    || { rm -rf "$tmp"; fail "--list under a task marker printed: $out"; }
  assert_absent "$repo/ran" "--list must not execute a suite"

  rm -rf "$tmp"
  pass "a task marker refuses execution in the primary checkout and leaves worktrees and inspection alone"
}

test_changed_runner_surfaces_select_their_family() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-owner-scope.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  # A change to the runner selects the WHOLE pure-contract-unit family, not
  # just its own contract test. The runner executes every script in that
  # family, so its own test passing proves its logic is right, not that the
  # suite it drives still runs. Narrowing this to the contract owners would
  # also make any wall-clock claim about the changed suite trivially true by
  # not running the work.
  printf '\n' >>"$repo/bin/fm-test-run.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort)
  case "$listed" in
    *tests/fm-test-run.test.sh*) ;;
    *) fail "runner change did not select its own contract test: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-brief.test.sh*) ;;
    *) fail "runner change did not select its pure-contract-unit family: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-ask-user-authority.test.sh*) ;;
    *) fail "runner change did not select its pure-contract-unit family: $listed" ;;
  esac
  # The suite that proves the runner's per-suite fixture Git isolation lives in
  # the standalone family, which pure-contract-unit never reaches.
  case "$listed" in
    *tests/fm-test-fixtures.test.sh*) ;;
    *) fail "runner change did not select its fixture-isolation regression: $listed" ;;
  esac
  git -C "$repo" add bin/fm-test-run.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm runner-change

  # The same holds for the surfaces that document that contract.
  printf '\n' >>"$repo/docs/fm-test-isolation-proof.md"
  printf '\n' >>"$repo/CONTRIBUTING.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort)
  case "$listed" in
    *tests/fm-documentation-audiences.test.sh*) ;;
    *) fail "documentation surface change did not select audience coverage: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-brief.test.sh*) ;;
    *) fail "documentation surface change did not select its curated family: $listed" ;;
  esac

  rm -rf "$tmp"
  pass "runner and its documentation surfaces select their curated family, not just their contract owners"
}

test_shell_line_ending_policy_selects_runner_contract() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-attributes.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '*.sh text eol=lf\n' >"$repo/.gitattributes"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-test-run.test.sh" \
    "shell line-ending policy selects the runner contract"
  rm -rf "$tmp"
  pass "shell line-ending policy selects runner coverage"
}

test_changed_remote_inheritance_selects_generation_contract() {
  local tmp repo listed source
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-inheritance.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-remote-inherit-generation.test.sh"
  chmod +x "$repo/tests/fm-remote-inherit-generation.test.sh"
  for source in fm-remote-inherit-push.sh fm-remote-inherit.sh fm-secondmate-nudge-lib.sh; do
    : >"$repo/bin/$source"
  done
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm inheritance-fixture
  for source in fm-remote-inherit-push.sh fm-remote-inherit.sh fm-secondmate-nudge-lib.sh; do
    printf '\n' >>"$repo/bin/$source"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
    assert_contains "$listed" "tests/fm-remote-inherit-generation.test.sh" \
      "$source change must select the generation regression"
    assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" \
      "$source change must retain secondmate coverage"
    assert_not_contains "$listed" "tests/fm-ask-user-authority.test.sh" \
      "$source change must not select the whole pure-contract-unit family"
    git -C "$repo" checkout -q -- "bin/$source"
  done
  rm -rf "$tmp"
  pass "changed inheritance sender, receiver and counter select the focused generation contract"
}

test_changed_dependency_selection_and_unmapped_failure() {
  local tmp repo listed rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/tests/lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "shared helper selects pr-forge dependents"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" "shared helper selects secondmate dependents"
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "shared helper selects snapshot dependents"
  git -C "$repo" add tests/lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm helper-change

  printf '\n' >>"$repo/tests/git-config-helpers.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "git-config helper selects lib.sh dependents"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" "git-config helper selects secondmate dependents"
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "git-config helper selects snapshot dependents"
  git -C "$repo" add tests/git-config-helpers.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm git-config-helper-change

  printf '\n' >>"$repo/tests/fm-backend-herdr-eventwait.test.py"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend-herdr-smoke.test.sh" "eventwait test selects Herdr coverage"
  assert_contains "$listed" "tests/fm-backend.test.sh" "eventwait test selects backend coverage"
  git -C "$repo" add tests/fm-backend-herdr-eventwait.test.py
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm eventwait-change

  printf '\n' >>"$repo/bin/fm-supervisor-target-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-daemon.test.sh" "supervisor target selects daemon coverage"
  assert_contains "$listed" "tests/fm-afk-return.test.sh" "supervisor target selects afk coverage"
  git -C "$repo" add bin/fm-supervisor-target-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervisor-change

  printf '\n' >>"$repo/.agents/skills/example/SKILL.md"
  printf '\n' >>"$repo/.claude/settings.json"
  printf '\n' >>"$repo/.pi/extensions/fm-primary-pi-watch.ts"
  printf '\n' >>"$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-ask-user-authority.test.sh" "skill source selects pure contract coverage"
  assert_contains "$listed" "tests/fm-cd-pretool-check.test.sh" "Claude and Pi source selects hook coverage"
  assert_contains "$listed" "tests/fm-pi-watch-extension.test.sh" "Pi source selects watcher coverage"
  assert_contains "$listed" "tests/fm-pi-windows-shell-invocation.test.sh" \
    "turn-end extension selects native-Windows shell coverage"
  git -C "$repo" add .agents .claude .pi
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm non-bin-source-change

  printf '\n' >>"$repo/.pi/extensions/lib/fm-operational-input.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pi-windows-shell-invocation.test.sh" \
    "operational-input extension selects native-Windows shell coverage"
  git -C "$repo" add .pi/extensions/lib/fm-operational-input.ts
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm operational-input-source-change

  printf '\n' >>"$repo/.agents/skills/harness-adapters/references/common/dispatch.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-harness-adapter-references.test.sh" "harness adapter reference selects portable structural coverage"
  assert_contains "$listed" "tests/fm-harness-adapter-instructions-live-e2e.test.sh" "harness adapter reference selects opt-in instruction coverage"
  git -C "$repo" add .agents/skills/harness-adapters
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm harness-adapter-reference-change

  printf '\n' >>"$repo/.agents/skills/harness-adapters/SKILL.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-harness-adapter-references.test.sh" "harness adapter router selects portable structural coverage"
  assert_contains "$listed" "tests/fm-harness-adapter-instructions-live-e2e.test.sh" "harness adapter router selects opt-in instruction coverage"
  git -C "$repo" add .agents/skills/harness-adapters/SKILL.md
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm harness-adapter-router-change

  printf '\n' >>"$repo/bin/fm-procevent-quota.sh"
  printf '\n' >>"$repo/bin/fm-quota-choose.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "quota process-event source selects its focused test"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "quota chooser source selects its focused test"
  git -C "$repo" add bin/fm-procevent-quota.sh bin/fm-quota-choose.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm quota-source-change

  printf '\n' >>"$repo/bin/fm-claude-seed.manifest"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "seed catalog selects chooser coverage"
  assert_contains "$listed" "tests/fm-control-relaunch.test.sh" \
    "seed catalog selects relaunch coverage"
  git -C "$repo" add bin/fm-claude-seed.manifest
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm seed-catalog-change

  printf '\n' >>"$repo/bin/fm-quota-axi-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "shared quota validator selects process-event coverage"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "shared quota validator selects chooser coverage"
  git -C "$repo" add bin/fm-quota-axi-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm quota-validator-change

  printf '\n' >>"$repo/bin/fm-control-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend.test.sh" \
    "control library keeps backend coverage"
  assert_contains "$listed" "tests/fm-session-start.test.sh" \
    "control library keeps session coverage"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "control library selects chooser coverage"
  git -C "$repo" add bin/fm-control-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm control-lib-change

  printf '\n' >>"$repo/bin/fm-timeout-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "timeout library selects quota polling coverage"
  git -C "$repo" add bin/fm-timeout-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm timeout-lib-change

  printf '\n' >>"$repo/src/unmapped.ts"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "unmapped changed source must fail with exit 2, got $rc"
  grep -Fq 'no changed-test mapping for source path: src/unmapped.ts' "$tmp/err" \
    || fail "unmapped changed source failure is not actionable: $(cat "$tmp/err")"

  rm -f "$repo/src/unmapped.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  [ -z "$listed" ] || fail "a retired unmapped source without consumers selected tests: $listed"
  rm -rf "$tmp"
  pass "changed selection covers dependents, fails closed for live unmapped source, and accepts retired unconsumed source"
}

# Vendored .cursor overlay trees are empty-mapped; any other .cursor path keeps
# the catch-all reference scan (or refuses as unmapped) so the coverage guard
# still sees a firstmate-owned file.
test_changed_cursor_overlay_mapping_is_narrow() {
  local tmp repo listed rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-cursor.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '# .cursor/hooks.json\n' >>"$repo/tests/fm-cd-pretool-check.test.sh"
  git -C "$repo" add tests/fm-cd-pretool-check.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid \
    commit -qm seed-cursor-reader

  mkdir -p "$repo/.cursor/skills/example"
  : >"$repo/.cursor/skills/example/SKILL.md"
  rc=0
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || rc=$?
  [ "$rc" -eq 0 ] || fail "vendored .cursor overlay must not refuse, got $rc"
  [ -z "$listed" ] || fail "vendored .cursor overlay selected tests: $listed"
  git -C "$repo" add .cursor/skills
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid \
    commit -qm vendored-cursor-skill

  : >"$repo/.cursor/hooks.json"
  rc=0
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || rc=$?
  [ "$rc" -eq 0 ] || fail "referenced firstmate-owned .cursor path must not refuse, got $rc"
  assert_contains "$listed" "tests/fm-cd-pretool-check.test.sh" \
    "a referenced firstmate-owned .cursor path must select its reader"
  git -C "$repo" add .cursor/hooks.json
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid \
    commit -qm firstmate-cursor-hooks

  : >"$repo/.cursor/environment.json"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 2 ] || fail "unmapped .cursor path must fail with exit 2, got $rc"
  grep -Fq 'no changed-test mapping for source path: .cursor/environment.json' \
    "$tmp/err" \
    || fail "unmapped .cursor path failure is not actionable: $(cat "$tmp/err")"

  rm -rf "$tmp"
  pass "vendored .cursor overlay is empty-mapped; other .cursor paths keep the catch-all"
}

test_changed_ci_select_selects_its_contract_tests() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-ci-select.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-ci-select.test.sh"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-ci-workflow.test.sh"
  chmod +x "$repo/tests/fm-ci-select.test.sh" "$repo/tests/fm-ci-workflow.test.sh"
  : >"$repo/bin/fm-ci-select.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-ci-select.test.sh" \
    "a change to the CI path classifier must select its contract test"
  assert_contains "$listed" "tests/fm-ci-workflow.test.sh" \
    "a change to the CI path classifier must select the workflow contract test"
  rm -rf "$tmp"
  pass "a change to bin/fm-ci-select.sh selects the classifier and workflow contract tests"
}

# A direct test reference is per-script evidence. Widening it to the referencing
# test's whole family is what turned a one-line change to a shared helper into
# every real-Herdr E2E, including scripts with no dependency on it at all.
# Consumer bin/ scripts must still resolve through the curated map, so recorded
# family-level coupling is not lost along the way.
test_changed_bin_reference_selects_per_script_not_per_family() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed-scope.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/bin/shared-probe-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)

  assert_contains "$listed" "tests/fm-backend-herdr-smoke.test.sh" \
    "the one gated script that names the helper must still be selected"
  case "$listed" in
    *tests/fm-control-herdr-smoke.test.sh*)
      fail "a single gated script's reference dragged in its whole family: $listed"
      ;;
  esac
  # The curated consumer keeps its family-level coupling.
  assert_contains "$listed" "tests/fm-daemon.test.sh" \
    "a curated consumer of the helper must still select its whole family"
  assert_contains "$listed" "tests/fm-pi-watch-extension.test.sh" \
    "a curated consumer of the helper must still select its whole family"

  rm -rf "$tmp"
  pass "a bin reference selects the referencing scripts, and consumers still select their curated families"
}

# Exercise begin/end markers from real fixture processes to prove the automatic
# changed-suite default and its explicit serial override.
test_changed_uses_bounded_automatic_concurrency() {
  local tmp repo script serial_shape parallel_shape timeout_repo timeout_script expected_jobs rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed-consent.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/fm-bash-compat-lib.sh"
  for script in fm-backend-herdr-smoke.test.sh fm-daemon.test.sh fm-pi-watch-extension.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - concurrency consent fixture"
SH
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixtures
  printf '\n' >>"$repo/bin/shared-probe-lib.sh"

  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --json "$tmp/parallel.json") \
    >"$tmp/parallel.out" 2>"$tmp/parallel.err" \
    || fail "default changed fixture run failed: $(cat "$tmp/parallel.err")"
  parallel_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/parallel.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$parallel_shape" = FM_TEST_BEGIN,FM_TEST_BEGIN ] \
    || fail "plain --changed did not use bounded concurrent scheduling: $parallel_shape"

  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --jobs 1 --json "$tmp/serial.json") \
    >"$tmp/serial.out" 2>"$tmp/serial.err" \
    || fail "explicit serial changed fixture run failed: $(cat "$tmp/serial.err")"
  serial_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/serial.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$serial_shape" = FM_TEST_BEGIN,FM_TEST_END ] \
    || fail "explicit --jobs 1 did not force serial execution: $serial_shape"
  expected_jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$expected_jobs" in
    ''|*[!0-9]*) expected_jobs=1 ;;
  esac
  [ "$expected_jobs" -le 4 ] || expected_jobs=4
  [ "$expected_jobs" -ge 1 ] || expected_jobs=1
  python3 - "$tmp/parallel.json" "$tmp/serial.json" "$expected_jobs" <<'PY' \
    || fail "changed timing artifacts did not record their resolved worker counts"
import json, sys
automatic = json.load(open(sys.argv[1], encoding="utf-8"))
serial = json.load(open(sys.argv[2], encoding="utf-8"))
expected = int(sys.argv[3])
assert automatic["selection"].split(";")[-1] == f"jobs={expected}"
assert serial["selection"].split(";")[-1] == "jobs=1"
PY

  timeout_repo="$tmp/timeout-repo"
  timeout_script=tests/fm-calm-pi-extension.test.sh
  mkdir -p "$timeout_repo/bin" "$timeout_repo/tests"
  cp "$RUNNER" "$timeout_repo/bin/fm-test-run.sh"
  cp "$ROOT/tests/git-config-helpers.sh" "$timeout_repo/tests/"
  # The changed-file selection runs through fm_run_timed_fn; only the script
  # bound is under test here, so the selection passes straight through.
  cat >"$timeout_repo/bin/fm-timeout-lib.sh" <<'SH'
fm_run_timed() {
  [ "$1" -eq 300 ] || return 99
  return 124
}
fm_run_timed_fn() {
  shift
  "$@"
}
SH
  cat >"$timeout_repo/$timeout_script" <<'SH'
#!/usr/bin/env bash
touch should-not-run
echo "not ok - automatic timeout helper was bypassed"
SH
  chmod +x "$timeout_repo/bin/fm-test-run.sh" "$timeout_repo/$timeout_script"
  git -C "$timeout_repo" init -q
  git -C "$timeout_repo" add .
  git -C "$timeout_repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  printf '\n' >>"$timeout_repo/$timeout_script"
  set +e
  (cd "$timeout_repo" && bin/fm-test-run.sh --changed --base HEAD) \
    >"$tmp/timeout.out" 2>"$tmp/timeout.err"
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "single-script automatic timeout must fail the run, got $rc"
  grep -Eq '^FM_TEST_END .+ tests/fm-calm-pi-extension\.test\.sh exit=124 ' "$tmp/timeout.out" \
    || fail "single unproven changed script did not receive the automatic timeout: $(cat "$tmp/timeout.out")"
  [ ! -e "$timeout_repo/should-not-run" ] || fail "automatic timeout helper did not own the single changed script"

  rm -rf "$tmp"
  pass "changed defaults to bounded automatic scheduling with serial override"
}

test_windows_posix_mode_emulation_does_not_fail_parallel_runs() {
  local tmp repo fakebin real_stat out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-windows-modes.XXXXXX")
  repo="$tmp/repo"
  fakebin="$tmp/fakebin"
  real_stat=$(command -v stat)
  init_changed_fixture_repo "$repo"
  mkdir -p "$fakebin"
  cat >"$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_UNAME:-MINGW64_NT-10.0}"
SH
  cat >"$fakebin/stat" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -c ] && [ "${2:-}" = %a ]; then
  printf '%s\n' 755
  exit 0
fi
exec "$REAL_STAT" "$@"
SH
  chmod +x "$fakebin/uname" "$fakebin/stat"
  set +e
  out=$(cd "$repo" && PATH="$fakebin:$PATH" REAL_STAT="$real_stat" \
    bin/fm-test-run.sh --jobs 2 \
      tests/fm-cd-pretool-check.test.sh tests/fm-ask-user-authority.test.sh 2>&1)
  rc=$?
  set -e
  expect_code 0 "$rc" "native-Windows POSIX-mode emulation"
  assert_contains "$out" "FM_TEST_SUMMARY total=2 failed=0" \
    "Windows mode emulation did not complete both parallel scripts"

  set +e
  out=$(cd "$repo" && PATH="$fakebin:$PATH" REAL_STAT="$real_stat" FAKE_UNAME=CYGWIN_NT-10.0 \
    bin/fm-test-run.sh --jobs 2 \
      tests/fm-cd-pretool-check.test.sh tests/fm-ask-user-authority.test.sh 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "Cygwin POSIX-mode enforcement"
  assert_contains "$out" "isolation failure: worker root mode is 755, expected 0700" \
    "Cygwin mode enforcement did not reject a non-0700 worker root"
  rm -rf "$tmp"
  pass "Windows emulation exempts only synthetic POSIX modes"
}

# A local verification round names the subjects it cares about. Exercise begin/end
# markers from real fixture processes to prove that a plain list of script paths
# gets bounded automatic scheduling without changing its per-script timeout
# contract, so verifying several subjects is one bounded concurrent run rather
# than a serial chain of separate `bash tests/X.test.sh` invocations.
test_script_list_uses_bounded_automatic_concurrency() {
  local tmp repo script parallel_shape serial_shape mixed_shape expected_jobs
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-script-list.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  rm -f "$repo/bin/fm-timeout-lib.sh"
  # fm-cd-pretool-check and fm-pr-merge are individually proven isolated;
  # fm-backend-orca is not, so it must still land in the serial tail.
  for script in fm-cd-pretool-check.test.sh fm-pr-merge.test.sh fm-backend-orca.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - script-list concurrency fixture"
SH
    chmod +x "$repo/tests/$script"
  done

  (cd "$repo" && bin/fm-test-run.sh tests/fm-cd-pretool-check.test.sh tests/fm-pr-merge.test.sh \
      --json "$tmp/parallel.json") >"$tmp/parallel.out" 2>"$tmp/parallel.err" \
    || fail "default script-list run failed: $(cat "$tmp/parallel.err")"
  parallel_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/parallel.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$parallel_shape" = FM_TEST_BEGIN,FM_TEST_BEGIN ] \
    || fail "a plain script list did not use bounded concurrent scheduling: $parallel_shape"

  (cd "$repo" && bin/fm-test-run.sh tests/fm-cd-pretool-check.test.sh tests/fm-pr-merge.test.sh \
      --jobs 1 --json "$tmp/serial.json") >"$tmp/serial.out" 2>"$tmp/serial.err" \
    || fail "explicit serial script-list run failed: $(cat "$tmp/serial.err")"
  serial_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/serial.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$serial_shape" = FM_TEST_BEGIN,FM_TEST_END ] \
    || fail "explicit --jobs 1 did not force a serial script list: $serial_shape"

  # An unproven script in the list is scheduled around, never refused and never
  # run beside another script.
  (cd "$repo" && bin/fm-test-run.sh tests/fm-cd-pretool-check.test.sh tests/fm-pr-merge.test.sh \
      tests/fm-backend-orca.test.sh) >"$tmp/mixed.out" 2>"$tmp/mixed.err" \
    || fail "mixed proven/unproven script list failed: $(cat "$tmp/mixed.err")"
  mixed_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/mixed.out" | awk '{print $1}' | paste -sd, -)
  [ "$mixed_shape" = FM_TEST_BEGIN,FM_TEST_BEGIN,FM_TEST_END,FM_TEST_END,FM_TEST_BEGIN,FM_TEST_END ] \
    || fail "an unproven script was not kept in the serial tail: $mixed_shape"

  expected_jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$expected_jobs" in
    ''|*[!0-9]*) expected_jobs=1 ;;
  esac
  [ "$expected_jobs" -le 4 ] || expected_jobs=4
  [ "$expected_jobs" -ge 1 ] || expected_jobs=1
  python3 - "$tmp/parallel.json" "$tmp/serial.json" "$expected_jobs" <<'PYJSON' \
    || fail "script-list timing artifacts did not record their resolved worker counts"
import json, sys
automatic = json.load(open(sys.argv[1], encoding="utf-8"))
serial = json.load(open(sys.argv[2], encoding="utf-8"))
expected = int(sys.argv[3])
assert automatic["selection"].split(";")[-1] == f"jobs={expected}"
assert serial["selection"].split(";")[-1] == "jobs=1"
PYJSON

  (cd "$repo" && bin/fm-test-run.sh tests/fm-backend-orca.test.sh) \
    >"$tmp/named.out" 2>"$tmp/named.err" \
    || fail "a named script unexpectedly required a timeout helper: $(cat "$tmp/named.err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-backend-orca\.test\.sh exit=0 ' "$tmp/named.out" \
    || fail "a named script did not run without an automatic bound: $(cat "$tmp/named.out")"

  rm -rf "$tmp"
  pass "a plain script list defaults to bounded automatic concurrency without an automatic timeout"
}

test_family_proofs_run_in_separate_concurrent_phases() {
  local tmp repo script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-family-phases.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/fm-bash-compat-lib.sh"
  chmod +x "$repo/bin/fm-test-run.sh"
  for script in \
    fm-calm-pi-extension.test.sh fm-vendor-auth-probe.test.sh \
    fm-pr-check-security.test.sh fm-teardown.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - family phase fixture"
SH
    chmod +x "$repo/tests/$script"
  done

  (cd "$repo" && bin/fm-test-run.sh \
      tests/fm-pr-check-security.test.sh tests/fm-calm-pi-extension.test.sh \
      tests/fm-teardown.test.sh tests/fm-vendor-auth-probe.test.sh --jobs 4) \
    >"$tmp/out" 2>"$tmp/err" \
    || fail "cross-family phase fixture failed: $(cat "$tmp/err")"

  python3 - "$tmp/out" <<'PY' \
    || fail "family-proof scripts from different families overlapped: $(cat "$tmp/out")"
import re, sys
active = {}
overlap = {"pure-contract-unit": False, "pr-forge": False}
for line in open(sys.argv[1], encoding="utf-8"):
    if line.startswith("FM_TEST_BEGIN "):
        match = re.search(r" (tests/\S+) family=(\S+) ", line)
        assert match, line
        path, family = match.groups()
        assert not active or set(active.values()) == {family}, (active, line)
        active[path] = family
        if sum(value == family for value in active.values()) > 1:
            overlap[family] = True
    elif line.startswith("FM_TEST_END "):
        match = re.search(r" (tests/\S+) exit=", line)
        assert match and match.group(1) in active, (active, line)
        del active[match.group(1)]
assert not active, active
assert all(overlap.values()), overlap
PY

  rm -rf "$tmp"
  pass "family proofs run concurrently only within separate family phases"
}

test_empty_selection_emits_summary() {
  local tmp repo out json rc fake_bin real_git
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-empty.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo" real
  # A clean tree changes nothing, so its selection is empty without being a
  # documentation-only change.
  set +e
  out=$(cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --json "$tmp/artifacts/timing.json" 2>"$tmp/err")
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "an empty changed selection executed no test and must exit 1, got $rc"
  grep -q 'executed no test cannot pass' "$tmp/err" \
    || fail "an empty selection must say it executed no test: $(cat "$tmp/err")"
  printf '%s\n' "$out" | grep -Eq \
    '^FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=[0-9]+$' \
    || fail "empty selection summary is missing or malformed: $out"
  json="$tmp/artifacts/timing.json"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["summary"]["total"] == 0
assert doc["summary"]["failed"] == 0
assert doc["summary"]["skipped_gate"] == 0
assert doc["summary"]["duration_ms"] >= 0
assert doc["scripts"] == []
assert doc["families"] == []
' "$json" || { rm -rf "$tmp"; fail "empty selection JSON summary is wrong"; }
  fake_bin="$tmp/fake-bin"
  real_git=$(command -v git)
  mkdir -p "$fake_bin"
  cat >"$fake_bin/git" <<'SH'
#!/usr/bin/env bash
if [ ! -e "$SLOW_GIT_MARKER" ]; then
  : >"$SLOW_GIT_MARKER"
  sleep 1
fi
exec "$REAL_GIT" "$@"
SH
  chmod +x "$fake_bin/git"
  # A documentation-only change that outran its budget still fails.
  printf 'documentation only\n' >"$repo/README.md"
  set +e
  (cd "$repo" && PATH="$fake_bin:$PATH" REAL_GIT="$real_git" SLOW_GIT_MARKER="$tmp/slow-git" \
    bin/fm-test-run.sh --changed --base HEAD --max-wall-ms 100) \
    >"$tmp/slow-selection.out" 2>"$tmp/slow-selection.err"
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "an empty run past its budget must fail normally, got $rc"
  grep -Eq '^FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=[0-9]+$' "$tmp/slow-selection.out" \
    || fail "over-budget empty selection omitted its summary"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=100 duration_ms=[0-9]+$' "$tmp/slow-selection.out" \
    || fail "over-budget empty selection omitted its budget result"
  [ -e "$tmp/slow-git" ] || fail "the slow selection fixture did not run"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --max-wall-ms nope) \
    >"$tmp/bad-budget.out" 2>"$tmp/bad-budget.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "malformed budget on an empty selection must be refused, got $rc"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --per-script-timeout-secs nope) \
    >"$tmp/bad-timeout.out" 2>"$tmp/bad-timeout.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "malformed timeout on an empty selection must be refused, got $rc"
  rm -rf "$tmp"
  pass "empty changed selection emits deterministic text and JSON summaries and cannot pass"
}

# A change made only of files the documentation rule maps to no test passes
# with one line saying so; any other empty selection still fails.
test_docs_only_change_passes_with_one_line() {
  local tmp repo out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-docs-only.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo" real
  mkdir -p "$repo/assets"
  printf 'documentation only\n' >"$repo/README.md"
  printf 'license\n' >"$repo/LICENSE"
  printf 'guide\n' >"$repo/docs/guide.md"
  printf '<svg/>\n' >"$repo/assets/logo.svg"
  printf '*.tmp\n' >"$repo/.gitignore"
  set +e
  out=$(cd "$repo" && FM_TEST_RUN_QUEUE=off bin/fm-test-run.sh --changed --base HEAD 2>"$tmp/err")
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "a documentation-only change must pass, got $rc: $(cat "$tmp/err")"
  [ "$(grep -c 'documentation-only change' "$tmp/err")" -eq 1 ] \
    || fail "a documentation-only change must say so in one line: $(cat "$tmp/err")"
  ! grep -q 'cannot pass' "$tmp/err" \
    || fail "a documentation-only change must not report that it cannot pass: $(cat "$tmp/err")"
  printf '%s\n' "$out" | grep -Eq '^FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=[0-9]+$' \
    || fail "a documentation-only change omitted its summary: $out"
  # A removed source file with no test consumer also selects nothing, but it is
  # not documentation, so the same empty selection fails.
  git -C "$repo" rm -q src/unmapped.ts
  set +e
  (cd "$repo" && FM_TEST_RUN_QUEUE=off bin/fm-test-run.sh --changed --base HEAD) >"$tmp/mixed.out" 2>"$tmp/mixed.err"
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "an empty selection that is not documentation-only must fail, got $rc: $(cat "$tmp/mixed.err")"
  grep -q 'executed no test cannot pass' "$tmp/mixed.err" \
    || fail "a mixed empty selection must say it executed no test: $(cat "$tmp/mixed.err")"
  ! grep -q 'documentation-only change' "$tmp/mixed.err" \
    || fail "a mixed empty selection must not claim to be documentation-only: $(cat "$tmp/mixed.err")"
  rm -rf "$tmp"
  pass "a documentation-only change passes with one line, and any other empty selection still fails"
}

# A script the external timeout mechanism bounds must receive INT with its
# default disposition, as an unbounded script does: a test that ends itself by
# INT exits 130. Without job control, the async launch leaves INT ignored.
test_bounded_script_receives_int_by_default() {
  local tmp repo rc
  if ! type -P timeout >/dev/null 2>&1 && ! type -P gtimeout >/dev/null 2>&1; then
    echo "skip: fm-test-run.sh bounded-script INT check: no timeout or gtimeout on PATH, so the external timeout mechanism cannot run"
    return 0
  fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-int.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$repo/tests/fm-self-int.test.sh" <<'SH'
#!/usr/bin/env bash
sh -c 'kill -INT $$'
rc=$?
[ "$rc" -eq 130 ] || { echo "not ok - a self-INT exited $rc, not 130"; exit 1; }
echo "ok - a self-INT exited 130"
SH
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/tests/fm-self-int.test.sh"
  set +e
  (cd "$repo" && env -u FM_TIMEOUT_MECHANISM_OVERRIDE FM_TEST_RUN_QUEUE=off \
    bin/fm-test-run.sh --per-script-timeout-secs 60 tests/fm-self-int.test.sh) >"$tmp/out" 2>&1
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "a bounded script that ends itself by INT must exit 130 under the external timeout mechanism, run exit $rc: $(grep -e '^not ok' -e 'fm-test-run' "$tmp/out" | head -5)"
  grep -q '^ok - a self-INT exited 130$' "$tmp/out" \
    || fail "the bounded self-INT script did not report its 130: $(cat "$tmp/out")"
  rm -rf "$tmp"
  pass "fm-test-run.sh: a script bounded by the external timeout mechanism receives INT by default"
}

# A --changed run in a task makes its primary-checkout check inside the
# bounded selection, so a stalled git read there ends near the suite bound.
test_changed_primary_check_runs_under_the_suite_bound() {
  local tmp repo fake_bin real_git rc started elapsed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-primary-bound.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo" real
  printf 'documentation only\n' >"$repo/README.md"
  fake_bin="$tmp/fake-bin"
  real_git=$(command -v git)
  mkdir -p "$fake_bin"
  cat >"$fake_bin/git" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = --absolute-git-dir ]; then
    sleep 10
    break
  fi
done
exec "$REAL_GIT" "$@"
SH
  chmod +x "$fake_bin/git"
  started=$SECONDS
  set +e
  (cd "$repo" && PATH="$fake_bin:$PATH" REAL_GIT="$real_git" FM_TASK_ID=fm-fixture-task \
    FM_TEST_RUN_QUEUE=off bin/fm-test-run.sh --changed --base HEAD --suite-timeout-secs 2) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  elapsed=$((SECONDS - started))
  [ "$elapsed" -lt 8 ] \
    || fail "a stalled primary-checkout check was not bounded by the suite bound: ${elapsed}s elapsed, exit $rc: $(cat "$tmp/err")"
  [ "$rc" -eq 1 ] || fail "a primary-checkout check that outran the suite bound must fail the run with 1, got $rc: $(cat "$tmp/err")"
  grep -q 'selection did not finish within the suite bound of 2s' "$tmp/err" \
    || fail "a primary-checkout check that outran the suite bound must say the selection did not finish: $(cat "$tmp/err")"
  rm -rf "$tmp"
  pass "--changed makes its primary-checkout check under the suite bound"
}

# A git listing that fails leaves its changes unclassified, so the run stops
# with exit 2 rather than passing on what the other listings saw: here a
# committed README.md change beside an untracked source file must never pass
# as documentation-only because the listing after it failed.
test_changed_failed_git_listing_stops_the_run() {
  local tmp repo fake_bin real_git rc listing
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-listing.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo" real
  printf 'documentation only\n' >"$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm docs
  printf 'source\n' >"$repo/src/new-unmapped.ts"
  fake_bin="$tmp/fake-bin"
  real_git=$(command -v git)
  mkdir -p "$fake_bin"
  cat >"$fake_bin/git" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"$FAIL_GIT_LISTING") echo "fatal: simulated failure" >&2; exit 128 ;;
esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$fake_bin/git"
  for listing in 'diff --name-only HEAD~1...HEAD' 'diff --name-only HEAD' 'ls-files --others --exclude-standard'; do
    set +e
    (cd "$repo" && PATH="$fake_bin:$PATH" REAL_GIT="$real_git" FAIL_GIT_LISTING="$listing" \
      FM_TEST_RUN_QUEUE=off bin/fm-test-run.sh --changed --base HEAD~1) >"$tmp/out" 2>"$tmp/err"
    rc=$?
    set -e
    [ "$rc" -eq 2 ] || fail "a failed 'git $listing' must stop the run with 2, got $rc: $(cat "$tmp/err")"
    grep -q '^fm-test-run: cannot list ' "$tmp/err" \
      || fail "a failed 'git $listing' must say which listing failed: $(cat "$tmp/err")"
    ! grep -q 'documentation-only change' "$tmp/err" \
      || fail "a failed 'git $listing' must never pass as documentation-only: $(cat "$tmp/err")"
  done
  rm -rf "$tmp"
  pass "--changed stops on a failed git listing instead of classifying only the rest"
}

# The --changed file selection runs under --suite-timeout-secs, so a stalled
# git read ends the run near the bound instead of after every read finishes.
# Under a one-second bound the selection still starts: the stalled read runs
# and leaves its mark before the bound stops it.
test_changed_selection_runs_under_the_suite_bound() {
  local tmp repo fake_bin real_git rc started elapsed duration
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-selection-bound.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo" real
  printf 'documentation only\n' >"$repo/README.md"
  fake_bin="$tmp/fake-bin"
  real_git=$(command -v git)
  mkdir -p "$fake_bin"
  cat >"$fake_bin/git" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = diff ]; then
    : >"$GIT_DIFF_MARK"
    sleep 10
    break
  fi
done
exec "$REAL_GIT" "$@"
SH
  chmod +x "$fake_bin/git"
  started=$SECONDS
  set +e
  (cd "$repo" && PATH="$fake_bin:$PATH" REAL_GIT="$real_git" GIT_DIFF_MARK="$tmp/diff-ran" \
    FM_TEST_RUN_QUEUE=off bin/fm-test-run.sh --changed --base HEAD --suite-timeout-secs 1) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  elapsed=$((SECONDS - started))
  [ -e "$tmp/diff-ran" ] \
    || fail "a one-second suite bound must still start the selection, but its git diff never ran: $(cat "$tmp/err")"
  [ "$rc" -eq 1 ] || fail "a selection that outran the suite bound must fail the run, got $rc: $(cat "$tmp/err")"
  grep -q 'selection did not finish within the suite bound of 1s' "$tmp/err" \
    || fail "a selection that outran the suite bound must say so: $(cat "$tmp/err")"
  ! grep -q 'documentation-only change' "$tmp/err" \
    || fail "an unfinished selection must never pass as documentation-only: $(cat "$tmp/err")"
  duration=$(sed -n 's/^FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=\([0-9][0-9]*\)$/\1/p' "$tmp/out")
  [ -n "$duration" ] || fail "a selection that outran the suite bound omitted its summary: $(cat "$tmp/out")"
  # Two stalled diff reads take 20s unbounded; the bound ends the run near 1s.
  [ "$duration" -lt 8000 ] && [ "$elapsed" -lt 9 ] \
    || fail "the selection was not bounded by the suite bound: duration_ms=$duration, ${elapsed}s elapsed"
  rm -rf "$tmp"
  pass "--changed selects files under the suite bound and fails a selection that outruns it"
}

test_timing_markers_and_json() {
  local tmp fixture out json begin_n end_n summary
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-timing.XXXXXX")
  fixture="$tmp/ok.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$fixture" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture"
exit 0
SH
  chmod +x "$fixture"
  "$RUNNER" --json "$json" "$fixture" >"$out" 2>"$tmp/err.txt" \
    || { rm -rf "$tmp"; fail "runner should pass on a green fixture"; }
  begin_n=$(grep -c '^FM_TEST_BEGIN ' "$out" || true)
  end_n=$(grep -c '^FM_TEST_END ' "$out" || true)
  [ "$begin_n" -eq 1 ] || fail "expected one FM_TEST_BEGIN, got $begin_n"
  [ "$end_n" -eq 1 ] || fail "expected one FM_TEST_END, got $end_n"
  grep -Eq '^FM_TEST_BEGIN .+ family=unclassified expected_gate_skip=none$' "$out" \
    || fail "BEGIN line missing family/expected_gate_skip: $(grep '^FM_TEST_BEGIN' "$out")"
  grep -Eq '^FM_TEST_END .+ exit=0 duration_ms=[0-9]+ gate_skip=false$' "$out" \
    || fail "END line missing exit/duration/gate_skip: $(grep '^FM_TEST_END' "$out")"
  summary=$(grep '^FM_TEST_SUMMARY ' "$out" || true)
  assert_contains "$summary" "total=1" "summary total"
  assert_contains "$summary" "failed=0" "summary failed"
  assert_contains "$summary" "skipped_gate=0" "summary skipped_gate"
  grep -q '^FM_TEST_SLOWEST rank=1 ' "$out" \
    || fail "expected FM_TEST_SLOWEST rank=1"
  [ -f "$json" ] || fail "JSON timing artifact was not written"
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$json" \
    || fail "JSON timing artifact is not valid JSON"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert "scripts" in doc and len(doc["scripts"]) == 1, doc
assert all("timed_out" not in row for row in [doc["summary"], *doc["scripts"], *doc["families"]])
assert doc["scripts"][0]["exit"] == 0
assert doc["scripts"][0]["gate_skip"] is False
assert doc["summary"]["total"] == 1
assert doc["summary"]["failed"] == 0
assert "duration_ms" in doc["scripts"][0]
assert "family" in doc["scripts"][0]
' "$json" || { rm -rf "$tmp"; fail "JSON timing artifact missing required fields"; }
  rm -rf "$tmp"
  pass "timing markers and JSON artifact are valid"
}

test_aggregate_exit_behavior() {
  local tmp pass_f fail_f rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-agg.XXXXXX")
  pass_f="$tmp/pass.test.sh"
  fail_f="$tmp/fail.test.sh"
  cat >"$pass_f" <<'SH'
#!/usr/bin/env bash
echo "ok - pass"
exit 0
SH
  cat >"$fail_f" <<'SH'
#!/usr/bin/env bash
echo "not ok - fail"
exit 1
SH
  chmod +x "$pass_f" "$fail_f"
  set +e
  "$RUNNER" "$pass_f" "$fail_f" >"$tmp/out.txt" 2>"$tmp/err.txt"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "aggregate exit must be non-zero when any script fails"
  grep -q 'FM_TEST_SUMMARY total=2 failed=1' "$tmp/out.txt" \
    || fail "summary should report total=2 failed=1: $(grep FM_TEST_SUMMARY "$tmp/out.txt")"
  # All-green stays 0.
  set +e
  "$RUNNER" "$pass_f" >"$tmp/out2.txt" 2>"$tmp/err2.txt"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || { rm -rf "$tmp"; fail "aggregate exit must be 0 when every script passes"; }
  rm -rf "$tmp"
  pass "aggregate exit reflects any script failure"
}

test_gate_skip_accounting() {
  local tmp skip_f ran_f out json rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-skip.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  ran_f="$tmp/ran.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found"
exit 0
SH
  cat >"$ran_f" <<'SH'
#!/usr/bin/env bash
echo "ok - ran beside a gate skip"
SH
  chmod +x "$skip_f" "$ran_f"
  "$RUNNER" --json "$json" "$skip_f" "$ran_f" >"$out" 2>"$tmp/err.txt" \
    || fail "a gate skip beside an executed script must exit 0 from the runner: $(cat "$tmp/err.txt")"
  grep -Eq "^FM_TEST_END .+ $skip_f exit=0 duration_ms=[0-9]+ gate_skip=true\$" "$out" \
    || fail "END must mark gate_skip=true: $(grep '^FM_TEST_END' "$out")"
  grep -q 'FM_TEST_SUMMARY total=2 failed=0 skipped_gate=1' "$out" \
    || fail "summary must count skipped_gate=1: $(grep FM_TEST_SUMMARY "$out")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
skip = [r for r in doc["scripts"] if r["path"] == sys.argv[2]]
assert skip and skip[0]["gate_skip"] is True, doc["scripts"]
assert doc["summary"]["skipped_gate"] == 1
assert doc["summary"]["failed"] == 0
' "$json" "$skip_f" || { rm -rf "$tmp"; fail "JSON gate_skip accounting is wrong"; }
  # A run whose every script gate-skipped executed no test, so it cannot pass,
  # while the skip itself is still accounted as a skip rather than a failure.
  set +e
  "$RUNNER" --json "$json" "$skip_f" >"$out" 2>"$tmp/err.txt"
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "a run that only gate-skipped must exit 1, got $rc"
  grep -q 'FM_TEST_SUMMARY total=1 failed=0 skipped_gate=1' "$out" \
    || fail "an all-skip run must still count the skip: $(grep FM_TEST_SUMMARY "$out")"
  grep -q 'executed no test' "$tmp/err.txt" \
    || fail "an all-skip run must say it executed no test: $(cat "$tmp/err.txt")"
  rm -rf "$tmp"
  pass "gate-skip accounting is honest, and a run of only gate skips cannot pass"
}

test_gate_skip_reason_is_recorded() {
  local tmp skip_f out json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-skipreason.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: live: fmnosuchharness absent"
exit 0
SH
  printf '#!/usr/bin/env bash\necho "ok - ran"\n' >"$tmp/ran.test.sh"
  chmod +x "$skip_f" "$tmp/ran.test.sh"
  "$RUNNER" --json "$json" "$skip_f" "$tmp/ran.test.sh" >"$out" 2>"$tmp/err.txt" \
    || fail "a capability skip beside an executed script must still exit 0 from the runner"
  grep -q 'live: fmnosuchharness absent' "$tmp/err.txt" \
    || fail "the runner log must name what this host could not exercise: $(cat "$tmp/err.txt")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
record = [r for r in doc["scripts"] if r["path"] == sys.argv[2]][0]
assert record["gate_skip"] is True, record
assert record["gate_skip_reason"] == "live: fmnosuchharness absent", record
' "$json" "$skip_f" || { rm -rf "$tmp"; fail "the timing artifact must carry the skip reason"; }
  rm -rf "$tmp"
  pass "a gate skip records why it skipped"
}

test_a_run_that_ran_records_no_skip_reason() {
  local tmp ran_f json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-ranreason.XXXXXX")
  ran_f="$tmp/ran.test.sh"
  json="$tmp/timing.json"
  cat >"$ran_f" <<'SH'
#!/usr/bin/env bash
echo "ok - ran"
exit 0
SH
  chmod +x "$ran_f"
  "$RUNNER" --json "$json" "$ran_f" >"$tmp/out.txt" 2>&1 \
    || fail "a passing fixture must exit 0 from the runner"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
record = doc["scripts"][0]
assert record["gate_skip"] is False, record
assert record["gate_skip_reason"] == "", record
' "$json" || { rm -rf "$tmp"; fail "a script that ran must carry an empty skip reason"; }
  rm -rf "$tmp"
  pass "a script that actually ran records no skip reason"
}

test_live_guards_expect_a_capability_skip_class() {
  local tmp out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-liveclass.XXXXXX")
  out="$tmp/out.txt"
  # FM_LIVE=0 makes every live guard refuse without touching a harness, so this
  # exercises the real family through the real runner in bounded time.
  printf '#!/usr/bin/env bash\necho "ok - ran"\n' >"$tmp/ran.test.sh"
  chmod +x "$tmp/ran.test.sh"
  FM_LIVE=0 "$RUNNER" --json "$tmp/timing.json" \
    tests/fm-composer-matrix-live-e2e.test.sh "$tmp/ran.test.sh" >"$out" 2>"$tmp/err.txt" \
    || fail "a disabled live guard must not fail the runner: $(cat "$tmp/err.txt")"
  grep -q 'expected_gate_skip=live-capability' "$out" \
    || fail "the live-harness family must expect a capability skip: $(grep FM_TEST_BEGIN "$out")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
record = [r for r in doc["scripts"] if r["path"] == "tests/fm-composer-matrix-live-e2e.test.sh"][0]
assert record["expected_gate_skip"] == "live-capability", record
assert record["gate_skip"] is True, record
assert record["gate_skip_reason"].startswith("live: "), record
' "$tmp/timing.json" || { rm -rf "$tmp"; fail "the live guard record is wrong"; }
  rm -rf "$tmp"
  pass "live guards are recorded as a capability class, not a bare env opt-in"
}

test_fail_on_gate_skip_token() {
  local tmp skip_f out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fail-skip.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  out="$tmp/out.txt"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found"
exit 0
SH
  chmod +x "$skip_f"
  set +e
  "$RUNNER" --fail-on-gate-skip 'herdr not found' "$skip_f" >"$out" 2>"$tmp/err.txt"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "fail-on-gate-skip must make herdr-not-found a hard failure"
  grep -q 'FM_TEST_SUMMARY total=1 failed=1' "$out" \
    || fail "summary must report failed=1 under fail-on-gate-skip: $(grep FM_TEST_SUMMARY "$out")"
  grep -q 'required gate skip token' "$tmp/err.txt" \
    || fail "runner must log the required gate skip token"
  rm -rf "$tmp"
  pass "fail-on-gate-skip converts herdr-not-found into a hard failure"
}

test_exclude_family() {
  local listed
  listed=$("$RUNNER" --list --all --exclude-family real-herdr-gated)
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    && fail "exclude-family real-herdr-gated left a real-herdr script"
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-lint.test.sh' \
    || fail "exclude-family must retain pure-contract-unit scripts"
  # Explicit family mode still works; exclude of a different family is a no-op.
  listed=$("$RUNNER" --list --family real-herdr-gated)
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    || fail "family real-herdr-gated must list smoke test"
  pass "exclude-family drops the named primary family after selection"
}

test_tern_family_selection() {
  local listed families
  families=$("$RUNNER" --list-families)
  printf '%s\n' "$families" | grep -qx tern || fail "--list-families must name the tern family"
  listed=$("$RUNNER" --list --family tern)
  assert_contains "$listed" "tests/fm-backend-tern.test.sh" "family tern must select the fake-CLI suite"
  assert_contains "$listed" "tests/fm-backend-tern-smoke.test.sh" "family tern must select the real-binary smoke test"
  assert_not_contains "$listed" "tests/tern-test-safety.sh" "the safety helper is a shared library, not a runnable suite"
  assert_not_contains "$listed" "tests/fm-backend-cmux.test.sh" "family tern must not absorb the cmux suite"
  # The scripts are real members of the portable lanes, so the coverage guard
  # (every tests/*.test.sh belongs to exactly one lane) sees them.
  "$RUNNER" --list-lanes >/dev/null || fail "--list-lanes failed with the tern scripts present"
  pass "fm-test-run: family tern selects the tern suite and smoke test, and the lane coverage guard accepts them"
}

test_list_scheduled_proven_isolated_uses_serial_weights() {
  local tmp
  tmp=$(fm_test_tmproot fm-test-run-proven-schedule)
  "$RUNNER" --list --proven-isolated | LC_ALL=C sort >"$tmp/expected"
  "$RUNNER" --list-scheduled --proven-isolated >"$tmp/actual" \
    || fail "--list-scheduled --proven-isolated failed"
  cmp -s "$tmp/expected" "$tmp/actual" \
    || fail "proven-isolated scheduling must break serial-default ties by path"
  pass "proven-isolated scheduling ignores parallel hints"
}

test_list_scheduled_non_lane_selections_use_serial_weights() {
  local tmp repo script selection
  local -a scripts=(
    tests/fm-operational-input.test.sh
    tests/fm-lint.test.sh
    tests/fm-muse-harness.test.sh
    tests/fm-captain-hold-lifecycle.test.sh
    tests/fm-kimi-harness.test.sh
    tests/fm-brief.test.sh
  )
  tmp=$(fm_test_tmproot fm-test-run-non-lane-schedule)
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  for script in "${scripts[@]}"; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/$script"
    chmod +x "$repo/$script"
  done
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  for script in "${scripts[@]}"; do
    printf '\n' >>"$repo/$script"
  done
  printf '%s\n' \
    tests/fm-kimi-harness.test.sh \
    tests/fm-muse-harness.test.sh \
    tests/fm-brief.test.sh \
    tests/fm-captain-hold-lifecycle.test.sh \
    tests/fm-lint.test.sh \
    tests/fm-operational-input.test.sh >"$tmp/expected"
  for selection in family all changed scripts; do
    case "$selection" in
      family) set -- --family pure-contract-unit ;;
      all) set -- --all ;;
      changed) set -- --changed --base HEAD ;;
      scripts) set -- "${scripts[@]}" ;;
    esac
    "$repo/bin/fm-test-run.sh" --list-scheduled "$@" >"$tmp/actual" \
      || fail "--list-scheduled $selection failed"
    cmp -s "$tmp/expected" "$tmp/actual" \
      || fail "$selection scheduling must use serial hints and path-ordered default ties"
  done
  pass "family, all, changed, and script selections ignore parallel hints"
}

test_portable_shard_union_and_coverage_guard() {
  local s1 s2 proven serial herdr all_count union_count overlap lane
  s1=$("$RUNNER" --list --lane portable-parallel-1)
  s2=$("$RUNNER" --list --lane portable-parallel-2)
  proven=$("$RUNNER" --list --proven-isolated)
  serial=$("$RUNNER" --list --lane portable-serial)
  herdr=$("$RUNNER" --list --family real-herdr-gated)
  [ -n "$s1" ] && [ -n "$s2" ] || fail "portable parallel shards must be non-empty"
  # Shards disjoint.
  overlap=$(comm -12 <(printf '%s\n' "$s1" | LC_ALL=C sort) <(printf '%s\n' "$s2" | LC_ALL=C sort) || true)
  [ -z "$overlap" ] || fail "portable parallel shards overlap: $overlap"
  # Union of shards equals proven-isolated.
  [ "$(printf '%s\n' "$s1" "$s2" | LC_ALL=C sort -u)" = \
    "$(printf '%s\n' "$proven" | LC_ALL=C sort -u)" ] \
    || fail "shard union must equal proven-isolated set"
  # No herdr in portable lanes.
  printf '%s\n' "$s1" "$s2" "$serial" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    && fail "portable lanes must not include real-herdr-gated smoke"
  printf '%s\n' "$herdr" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    || fail "herdr family must include smoke"
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  union_count=$(printf '%s\n' "$s1" "$s2" "$serial" "$herdr" | LC_ALL=C sort -u | wc -l | tr -d ' ')
  [ "$union_count" = "$all_count" ] \
    || fail "union of lanes ($union_count) must equal --all ($all_count)"
  # No duplicates across the four partitions.
  [ "$(printf '%s\n' "$s1" "$s2" "$serial" "$herdr" | LC_ALL=C sort | uniq -d | wc -l | tr -d ' ')" = "0" ] \
    || fail "lanes must not duplicate scripts"
  # LPT execution order, asserted against the runner's own measured schedule
  # rather than against a script name: naming the current longest script here is
  # what let the recorded lane duration go stale unnoticed in the first place.
  for lane in portable-parallel-1 portable-parallel-2; do
    [ "$("$RUNNER" --list --lane "$lane")" = "$("$RUNNER" --list-scheduled --lane "$lane")" ] \
      || fail "$lane membership must be stored longest-measured-first"
  done
  pass "portable shard union and disjointness hold"
}

# The two parallel lanes are only "duration-balanced" while every member has a
# measured hint and the packing over those hints stays even. Both halves went
# unchecked until one lane grew past its CI job cap and was cancelled on every
# run, so assert them through the guard's own reported numbers.
test_portable_parallel_lanes_stay_duration_balanced() {
  local tmp repo out max imbalance unhinted
  tmp=$(fm_test_tmproot fm-test-run-parallel-balance)
  repo="$tmp/repo"
  seed_serial_packing_inventory "$repo"
  seed_serial_packing_fixture "$repo" 1
  out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage) \
    || fail "coverage guard failed with controlled serial hints"
  unhinted=$(printf '%s\n' "$out" | sed -n 's/.*parallel_unhinted=\([0-9]*\).*/\1/p')
  max=$(printf '%s\n' "$out" | sed -n 's/.*parallel_max_ms=\([0-9]*\).*/\1/p')
  imbalance=$(printf '%s\n' "$out" | sed -n 's/.*parallel_imbalance_ms=\([0-9]*\).*/\1/p')
  [ -n "$unhinted" ] && [ -n "$max" ] && [ -n "$imbalance" ] \
    || fail "coverage guard must report parallel_unhinted, parallel_max_ms, parallel_imbalance_ms: $out"
  [ "$unhinted" = "0" ] \
    || fail "$unhinted proven-isolated scripts have no measured parallel hint, so the lanes are packed on a guess"
  [ "$max" -gt 0 ] || fail "parallel_max_ms must be a positive packed duration, got $max"
  # 5% of the worst lane: wide enough that one script's growth does not trip it,
  # narrow enough that a lopsided partition cannot call itself balanced.
  [ "$((imbalance * 20))" -le "$max" ] \
    || fail "parallel lanes differ by ${imbalance}ms against a ${max}ms worst lane, more than 5%"
  pass "portable parallel lanes are fully hinted and packed within 5% of each other"
}

test_portable_serial_shards_partition_the_serial_lane() {
  local lanes count serial shard listed union dups shard_lane total cap
  lanes=$("$RUNNER" --list-lanes)
  count=$(printf '%s\n' "$lanes" | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  [ "$count" -ge 2 ] || fail "expected at least two portable serial shard lanes, got $count"
  printf '%s\n' "$lanes" | grep -q "^portable-serial-1of${count}\$" \
    || fail "shard lane names must carry the shard count ${count}: $lanes"

  serial=$("$RUNNER" --list --lane portable-serial | LC_ALL=C sort)
  union=""
  shard=1
  while [ "$shard" -le "$count" ]; do
    shard_lane="portable-serial-${shard}of${count}"
    listed=$("$RUNNER" --list --lane "$shard_lane")
    [ -n "$listed" ] || fail "$shard_lane selected no tests"
    union=$(printf '%s\n%s' "$union" "$listed")
    shard=$((shard + 1))
  done
  union=$(printf '%s\n' "$union" | grep -v '^$' || true)

  dups=$(printf '%s\n' "$union" | LC_ALL=C sort | uniq -d || true)
  [ -z "$dups" ] || fail "portable serial shards run the same script twice: $dups"
  [ "$(printf '%s\n' "$union" | LC_ALL=C sort)" = "$serial" ] \
    || fail "portable serial shards must exactly cover the portable serial lane"

  # Every shard carries a real share of the lane, so no degenerate partition
  # leaves one runner doing nearly all of the work the split exists to spread.
  total=$(printf '%s\n' "$serial" | wc -l | tr -d ' ')
  cap=$((total * 6 / 10))
  shard=1
  while [ "$shard" -le "$count" ]; do
    listed=$("$RUNNER" --list --lane "portable-serial-${shard}of${count}" | wc -l | tr -d ' ')
    # One expensive suite can legitimately occupy a whole runner. Non-empty
    # coverage is asserted above; script counts are not duration weights.
    [ "$listed" -le "$cap" ] \
      || fail "portable-serial-${shard}of${count} holds $listed of $total scripts"
    shard=$((shard + 1))
  done

  # Assignment is deterministic across invocations.
  [ "$("$RUNNER" --list --lane "portable-serial-1of${count}")" = \
    "$("$RUNNER" --list --lane "portable-serial-1of${count}")" ] \
    || fail "portable serial shard membership must be deterministic"
  pass "portable serial shards are a deterministic disjoint cover of the serial lane"
}

test_portable_serial_hint_coverage_is_reported_and_bounded() {
  local tmp repo out serial unhinted max budget rc
  tmp=$(fm_test_tmproot fm-test-run-hint-coverage)
  repo="$tmp/repo"
  seed_serial_packing_inventory "$repo"
  # Exactly three of twenty serial members are unhinted: the 15% boundary.
  # Keep live inventory and timing maintenance in CI's coverage-guard job.
  seed_serial_packing_fixture "$repo" 1 tests/fm-watch-triage.test.sh 1000 \
    tests/serial-1.test.sh - tests/serial-2.test.sh - tests/serial-3.test.sh -
  out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage) \
    || fail "coverage guard must accept exactly 15% unhinted"
  assert_contains "$out" "serial_unhinted=" "coverage guard must report the unmeasured serial share"
  serial=$(printf '%s\n' "$out" | sed -n 's/.*[^_]serial=\([0-9][0-9]*\).*/\1/p')
  unhinted=$(printf '%s\n' "$out" | sed -n 's/.*serial_unhinted=\([0-9][0-9]*\).*/\1/p')
  [ -n "$serial" ] && [ -n "$unhinted" ] \
    || fail "coverage summary must carry numeric serial counts: $out"
  [ "$serial" -eq 20 ] && [ "$unhinted" -eq 3 ] \
    || fail "coverage summary must report three unhinted of twenty serial members: $out"
  # A complete partition can still overflow a CI job. Assert the runner's
  # modeled packing target through its executable interface, not source hints.
  max=$(printf '%s\n' "$out" | sed -n 's/.*serial_max_ms=\([0-9][0-9]*\).*/\1/p')
  budget=$(printf '%s\n' "$out" | sed -n 's/.*serial_budget_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$max" ] && [ -n "$budget" ] \
    || fail "coverage summary must carry serial packing and budget: $out"
  [ "$budget" -eq 780000 ] || fail "packing must leave setup headroom below fifteen minutes"
  [ "$max" -gt 0 ] && [ "$max" -le "$budget" ] \
    || fail "largest serial shard packs ${max}ms above the ${budget}ms target"
  seed_serial_packing_fixture "$repo" 1 tests/fm-watch-triage.test.sh 1000 \
    tests/serial-1.test.sh - tests/serial-2.test.sh - tests/serial-3.test.sh - tests/serial-4.test.sh -
  out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
  expect_code 1 "$rc" "coverage guard must refuse more than 15% unhinted"
  assert_contains "$out" "4 of 20 portable serial scripts have no measured duration hint" \
    "unhinted refusal must report the measured share"
  assert_contains "$out" "tests/serial-4.test.sh" "unhinted refusal must name missing measurements"
  assert_not_contains "$out" "FM_TEST_COVERAGE ok" "unhinted refusal must not report success"
  pass "coverage guard bounds the unmeasured share and serial packing within thirteen minutes"
}

# Fixture runner whose serial hints are all zero except the "<path> <ms>"
# pairs given, packed into <shards> shards. A '-' omits a hint.
seed_serial_packing_fixture() {  # <repo> <shards> <path> <ms> [<path> <ms>...]
  local repo=$1 shards=$2
  shift 2
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  python3 - "$repo/bin/fm-test-run.sh" "$shards" "$@" <<'PY' \
    || fail "could not seed the fixture's measured timing input"
from pathlib import Path
import re, sys
runner = Path(sys.argv[1])
shards = sys.argv[2]
weights = dict(zip(sys.argv[3::2], sys.argv[4::2]))
text = runner.read_text()
text = re.sub(r"(?m)^PORTABLE_SERIAL_SHARDS=[0-9]+$", f"PORTABLE_SERIAL_SHARDS={shards}", text)
text = re.sub(r"(?m)^PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=[0-9]+$", "PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=0", text)
def table(m):
    rows = sorted(p.relative_to(runner.parent.parent).as_posix()
                  for p in (runner.parent.parent / "tests").glob("*.test.sh"))
    body = "".join(f"{row} {weights.get(row, 0)}\n" for row in rows
                   if weights.get(row) != "-")
    return m.group(1) + body + m.group(3)
text, n = re.subn(r"(portable_serial_weight_hints\(\) \{\n  cat <<'EOF'\n)(.*?)(^EOF\n)",
                  table, text, count=1, flags=re.S | re.M)
assert n == 1
runner.write_text(text)
PY
}

seed_serial_packing_inventory() {  # <repo>
  local script i
  mkdir -p "$1/bin" "$1/tests"
  # Keep the real parallel membership and policy, with twenty controlled
  # serial members and one Herdr member. No suite is executed here.
  while IFS= read -r script; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$1/$script"
  done < <("$RUNNER" --list --proven-isolated)
  for script in fm-watch-triage fm-supervision-host fm-backend-herdr-smoke; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$1/tests/$script.test.sh"
  done
  for ((i=1; i<=18; i++)); do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$1/tests/serial-$i.test.sh"
  done
}

test_portable_serial_packing_budget_boundary() {
  local tmp repo second out rc
  tmp=$(fm_test_tmproot fm-test-run-packing-boundary)
  repo="$tmp/repo"
  seed_serial_packing_inventory "$repo"

  # One shard holds every serial script, so two weighted scripts share it and
  # their sum is exactly the packed shard weight.
  for second in 390000 390001; do
    seed_serial_packing_fixture "$repo" 1 \
      tests/fm-watch-triage.test.sh 390000 tests/fm-supervision-host.test.sh "$second"
    out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
    if [ "$second" -eq 390000 ]; then
      expect_code 0 "$rc" "packing exactly at the budget must be accepted"
      assert_contains "$out" "FM_TEST_COVERAGE ok" "boundary coverage did not pass"
      assert_contains "$out" "serial_max_ms=780000" "fixture did not pack exactly at the budget"
      assert_contains "$out" "serial_budget_ms=780000" "fixture changed the packing budget"
      assert_contains "$out" "serial_oversized=0" "a multi-script shard was reported as indivisible"
    else
      expect_code 1 "$rc" "packing one millisecond above the budget must be refused"
      assert_contains "$out" "largest portable serial shard packs 780001ms above the 780000ms target" \
        "over-budget refusal did not explain the modeled excess"
      assert_not_contains "$out" "FM_TEST_COVERAGE ok" "over-budget packing reported success"
    fi
  done
  pass "serial packing accepts the exact budget and refuses one millisecond above it"
}

test_portable_serial_lone_script_over_budget_is_reported() {
  local tmp repo out rc
  tmp=$(fm_test_tmproot fm-test-run-packing-lone)
  repo="$tmp/repo"
  seed_serial_packing_inventory "$repo"

  # Longest-first packing gives the one over-budget script a shard of its own,
  # which no packing can shrink, so it is named rather than refused.
  seed_serial_packing_fixture "$repo" 2 tests/fm-watch-triage.test.sh 780001
  out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
  expect_code 0 "$rc" "a lone indivisible script over the budget must be accepted"
  assert_contains "$out" "FM_TEST_COVERAGE ok" "lone over-budget script failed coverage"
  assert_contains "$out" "shard 1 holds only tests/fm-watch-triage.test.sh at 780001ms" \
    "lone over-budget script was not named"
  assert_contains "$out" "serial_oversized=1" "lone over-budget script was not counted"
  assert_contains "$out" "serial_max_ms=0" "the indivisible shard leaked into the packed maximum"

  # The same weight shared with a second script is still a packing failure.
  seed_serial_packing_fixture "$repo" 1 \
    tests/fm-watch-triage.test.sh 780001 tests/fm-supervision-host.test.sh 1
  out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
  expect_code 1 "$rc" "an over-budget shard with two scripts must be refused"
  assert_not_contains "$out" "FM_TEST_COVERAGE ok" "over-budget shared shard reported success"
  pass "a lone indivisible script over the packing budget is reported, not refused"
}

test_portable_serial_shard_lane_refusals() {
  local tmp count rc other
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-shard-lane.XXXXXX")
  count=$("$RUNNER" --list-lanes | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  other=$((count + 1))

  # A lane built for a different shard count must refuse rather than run a
  # partial suite: this is what keeps a CI matrix from silently dropping tests.
  set +e
  "$RUNNER" --list --lane "portable-serial-1of${other}" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "mismatched shard count must refuse (exit 2), got $rc"
  [ ! -s "$tmp/out" ] || fail "mismatched shard count must not list tests"
  grep -Fq "configured for $count" "$tmp/err" \
    || fail "mismatch refusal must name the configured count: $(cat "$tmp/err")"

  set +e
  "$RUNNER" --list --lane "portable-serial-$((count + 1))of${count}" >"$tmp/out2" 2>"$tmp/err2"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "out-of-range shard index must refuse (exit 2), got $rc"
  grep -Fq "outside 1..$count" "$tmp/err2" \
    || fail "range refusal message missing: $(cat "$tmp/err2")"

  set +e
  "$RUNNER" --list --lane portable-serial-1 >"$tmp/out3" 2>"$tmp/err3"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "shard lane without a count must refuse (exit 2), got $rc"
  rm -rf "$tmp"
  pass "portable serial shard lanes refuse mismatched, out-of-range, and countless names"
}

test_jobs_requires_proven_isolated() {
  local tmp rc shard_lane
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs.XXXXXX")
  set +e
  "$RUNNER" --jobs 2 --lane portable-serial >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--jobs with portable-serial must refuse (exit 2), got $rc"
  grep -Fq 'portable serial lanes stay serial' "$tmp/err" \
    || fail "--jobs refusal message missing: $(cat "$tmp/err")"
  set +e
  "$RUNNER" --jobs 2 tests/fm-afk-inject-e2e.test.sh >"$tmp/out2" 2>"$tmp/err2"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--jobs on a family with no recorded proof must refuse, got $rc"
  # Sharding across runners never relaxes the serial rule inside one shard.
  shard_lane=$("$RUNNER" --list-lanes | grep -m1 '^portable-serial-[0-9]*of[0-9]*$')
  set +e
  "$RUNNER" --jobs 2 --lane "$shard_lane" >"$tmp/out3" 2>"$tmp/err3"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--jobs with a portable serial shard must refuse, got $rc"
  grep -Fq 'portable serial lanes stay serial' "$tmp/err3" \
    || fail "shard --jobs refusal message missing: $(cat "$tmp/err3")"
  rm -rf "$tmp"
  pass "--jobs refuses non-proven / stateful selections"
}

# The complement of the refusal above: a family carrying a recorded concurrent
# proof is admitted and actually scheduled, so the admission rule is two-sided
# rather than a blanket refusal that happens to pass its negative cases.
test_jobs_admits_a_concurrent_safe_family() {
  local tmp repo rc external script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs-admit.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  # --list exits before the admission guard, so this has to be a real run for
  # the assertion to mean anything. Use executable workloads in an admitted
  # family: admission must not depend on another behavior suite's result.
  for script in fm-supervision-events.test.sh fm-session-lock-ancestry.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
printf 'ran\n' > "$0.ran"
echo 'ok - admitted workload ran'
SH
    chmod +x "$repo/tests/$script"
  done
  set +e
  (cd "$repo" && bin/fm-test-run.sh --jobs 2 \
    tests/fm-supervision-events.test.sh tests/fm-session-lock-ancestry.test.sh) \
    >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "--jobs on a proven family must be admitted, got $rc: $(cat "$tmp/err") $(cat "$tmp/out")"
  grep -Fq 'FM_TEST_SUMMARY total=2 failed=0' "$tmp/out" \
    || fail "the admitted concurrent run did not report both scripts green: $(cat "$tmp/out")"
  for script in fm-supervision-events.test.sh fm-session-lock-ancestry.test.sh; do
    assert_equals ran "$(cat "$repo/tests/$script.ran")" "the runner must execute $script"
  done

  set +e
  (cd "$repo" && bin/fm-test-run.sh --jobs 5 tests/fm-session-lock-ancestry.test.sh) \
    >"$tmp/over-cap.out" 2>"$tmp/over-cap.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "a family run above its proven four-worker cap must be refused, got $rc"

  external="$tmp/fm-session-lock-ancestry.test.sh"
  printf '#!/usr/bin/env bash\necho "ok - colliding external fixture"\n' >"$external"
  chmod +x "$external"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --jobs 2 "$external") >"$tmp/external.out" 2>"$tmp/external.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] \
    || fail "an external script colliding with a proven family member must be refused, got $rc"
  rm -rf "$tmp"
  pass "--jobs admits and schedules a family with a recorded concurrent proof"
}

# The residual `standalone` family carries a concurrent proof, but the `*)`
# catch-all it was split out of must not: a test nobody has classified yet is
# exactly the one with no proof, so it has to stay serial rather than inherit
# concurrency from the family map's default arm.
test_unmapped_new_test_never_inherits_family_concurrency() {
  local tmp repo rc script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-unmapped.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  # Two members of the proven residual family, plus a test basename the family
  # map has never seen - the shape of any test added tomorrow.
  for script in fm-procevent.test.sh fm-quota-choose.test.sh fm-zz-unmapped-fixture.test.sh; do
    printf '#!/usr/bin/env bash\necho "ok - %s fixture"\n' "$script" >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done

  set +e
  (cd "$repo" && bin/fm-test-run.sh --jobs 2 \
    tests/fm-procevent.test.sh tests/fm-quota-choose.test.sh) \
    >"$tmp/family.out" 2>"$tmp/family.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "two members of the proven residual family must be admitted, got $rc: $(cat "$tmp/family.err")"
  grep -Fq 'FM_TEST_SUMMARY total=2 failed=0' "$tmp/family.out" \
    || fail "the admitted residual-family run did not report both scripts green: $(cat "$tmp/family.out")"

  set +e
  (cd "$repo" && bin/fm-test-run.sh --jobs 2 \
    tests/fm-procevent.test.sh tests/fm-zz-unmapped-fixture.test.sh) \
    >"$tmp/unmapped.out" 2>"$tmp/unmapped.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] \
    || fail "an unclassified new test must not be admitted under --jobs, got $rc: $(cat "$tmp/unmapped.out")"
  grep -Fq 'fm-zz-unmapped-fixture.test.sh' "$tmp/unmapped.err" \
    || fail "the refusal did not name the unclassified script: $(cat "$tmp/unmapped.err")"

  # It is only concurrency that is refused: the same script still runs serially.
  set +e
  (cd "$repo" && bin/fm-test-run.sh tests/fm-zz-unmapped-fixture.test.sh) \
    >"$tmp/serial.out" 2>"$tmp/serial.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "an unclassified test must still run serially, got $rc: $(cat "$tmp/serial.err")"
  grep -Eq '^FM_TEST_BEGIN .+ family=unclassified expected_gate_skip=none$' "$tmp/serial.out" \
    || fail "the unmapped fixture did not land in the catch-all family: $(cat "$tmp/serial.out")"
  rm -rf "$tmp"
  pass "an unclassified new test stays serial while the proven residual family runs concurrently"
}

test_changed_shared_fixture_selects_its_readers() {
  local tmp repo listed rc script fixture
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fixture.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/tests/shared-probe-fixture.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" \
    "shared test fixture selects its pr-forge reader"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" \
    "shared test fixture selects its secondmate reader"
  case "$listed" in
    *fm-backend-orca.test.sh*)
      fail "shared test fixture selection widened past its readers: $listed" ;;
  esac
  git -C "$repo" add tests/shared-probe-fixture.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixture-change

  printf '\n' >>"$repo/tests/unread-thing.sh"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "an unread tests/ path must still fail with exit 2, got $rc"
  grep -Fq 'no changed-test mapping for source path: tests/unread-thing.sh' "$tmp/err" \
    || fail "the refusal did not name the unread tests/ path: $(cat "$tmp/err")"
  git -C "$repo" checkout -q -- tests/unread-thing.sh

  # A nested tests/fixtures/<dir>/<name>-fixture.sh still reaches the
  # directory-scan arm rather than the top-level fixture arm's basename scan.
  printf '\n' >>"$repo/tests/fixtures/demo/demo-fixture.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend-orca.test.sh" \
    "a nested fixture selects the suite that reads its directory"

  git -C "$repo" add tests/fixtures/demo/demo-fixture.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm nested-fixture-change
  for script in fm-supervision-host.test.sh fm-supervision-host-fork.test.sh; do
    printf '#!/usr/bin/env bash\n. "%s/tests/supervision-host-helpers.sh"\n' "$repo" >"$repo/tests/$script"
  done
  printf '. "%s/tests/wake-helpers.sh"\n' "$repo" >"$repo/tests/supervision-host-helpers.sh"
  : >"$repo/tests/wake-helpers.sh"
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervision-fixtures
  for fixture in wake-helpers.sh supervision-host-helpers.sh; do
    printf '\n' >>"$repo/tests/$fixture"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
    for script in fm-supervision-host.test.sh fm-supervision-host-fork.test.sh; do
      assert_contains "$listed" "tests/$script" \
        "a changed $fixture selects the supervision suite that inherits it"
    done
    git -C "$repo" add "tests/$fixture"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervision-fixture-change
  done

  rm -rf "$tmp"
  pass "a changed shared test fixture selects its readers while an unread tests/ path still refuses"
}

# Suites outside backend-dispatch source the T3 fake and the T3 adapter, so a
# change to either selects the suites that read them as well.
test_changed_herdr_lab_helpers_select_owned_and_live_e2e() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-owned-xdg.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  : >"$repo/bin/fm-herdr-lab.sh"
  : >"$repo/tests/herdr-test-safety.sh"
  printf '#!/usr/bin/env bash\n# tests/herdr-test-safety.sh\n' >"$repo/tests/fm-herdr-owned-xdg.test.sh"
  printf '#!/usr/bin/env bash\n# tests/herdr-test-safety.sh\n' >"$repo/tests/fm-herdr-owned-xdg-live-e2e.test.sh"
  printf '#!/usr/bin/env bash\n# tests/herdr-test-safety.sh\n' >"$repo/tests/fm-herdr-secondmate-watch-live-e2e.test.sh"
  chmod +x "$repo/tests/fm-herdr-owned-xdg.test.sh" \
    "$repo/tests/fm-herdr-owned-xdg-live-e2e.test.sh" \
    "$repo/tests/fm-herdr-secondmate-watch-live-e2e.test.sh"
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm herdr-lab-helpers

  printf '\n' >>"$repo/tests/herdr-test-safety.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-herdr-owned-xdg.test.sh" \
    "tests/herdr-test-safety.sh must select the owned-xdg suite"
  assert_contains "$listed" "tests/fm-herdr-owned-xdg-live-e2e.test.sh" \
    "tests/herdr-test-safety.sh must select the owned-xdg live e2e"
  assert_contains "$listed" "tests/fm-herdr-secondmate-watch-live-e2e.test.sh" \
    "tests/herdr-test-safety.sh must select the secondmate live e2e"
  git -C "$repo" add tests/herdr-test-safety.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm helper-touch

  printf '\n' >>"$repo/bin/fm-herdr-lab.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-herdr-owned-xdg.test.sh" \
    "bin/fm-herdr-lab.sh must select the owned-xdg suite"
  assert_contains "$listed" "tests/fm-herdr-owned-xdg-live-e2e.test.sh" \
    "bin/fm-herdr-lab.sh must select the owned-xdg live e2e"
  assert_contains "$listed" "tests/fm-herdr-secondmate-watch-live-e2e.test.sh" \
    "bin/fm-herdr-lab.sh must select the secondmate live e2e, not only the basename fallback"
  rm -rf "$tmp"
  pass "herdr lab helper and wrapper changes select the owned-xdg suite, the owned-xdg live e2e, and the secondmate live e2e"
}

test_changed_t3_sources_select_their_readers() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-t3.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  mkdir -p "$repo/bin/backends"
  : >"$repo/bin/backends/t3code.sh"
  : >"$repo/tests/t3-fake-lib.sh"
  printf '#!/usr/bin/env bash\n# tests/lib.sh\n. tests/t3-fake-lib.sh\n' >"$repo/tests/fm-secondmate-restart.test.sh"
  chmod +x "$repo/tests/fm-secondmate-restart.test.sh"
  printf '# bin/backends/t3code.sh\n' >>"$repo/bin/fm-supervisor-target-lib.sh"
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm t3

  printf '\n' >>"$repo/tests/t3-fake-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-secondmate-restart.test.sh" \
    "a changed T3 fake selects the suite that sources it"
  git -C "$repo" checkout -q -- tests/t3-fake-lib.sh

  printf '\n' >>"$repo/bin/backends/t3code.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend.test.sh" \
    "a changed T3 adapter still selects backend-dispatch"
  assert_contains "$listed" "tests/fm-daemon.test.sh" \
    "a changed T3 adapter selects the curated family of a script that consumes it"

  rm -rf "$tmp"
  pass "a changed T3 fake or adapter selects the suites that read it beyond backend-dispatch"
}

# Workers are handed scripts in order, so the slowest script must start first or
# it runs alone at the tail and throws away most of the concurrency.
test_concurrent_runs_are_ordered_longest_first() {
  local tmp listed first
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-order.XXXXXX")
  set +e
  "$RUNNER" --jobs 2 --family watcher-wake-lock --list >"$tmp/serial" 2>&1
  set -e
  # The scheduler reorders the real run, so assert on the begin-marker order of
  # a real concurrent run over scripts whose hints differ by a wide margin.
  set +e
  "$RUNNER" --jobs 2 \
    tests/fm-session-lock-ancestry.test.sh tests/fm-task-inbox.test.sh \
    >"$tmp/out" 2>"$tmp/err"
  set -e
  first=$(grep -m1 '^FM_TEST_BEGIN' "$tmp/out" | awk '{print $3}')
  [ "$first" = tests/fm-task-inbox.test.sh ] \
    || fail "concurrent run did not start the longest script first, started: $first"
  rm -rf "$tmp"
  pass "a concurrent run starts the longest-hint script first"
}

# --max-wall-ms is checked after the run, so it cannot end a run that never
# finishes. A hung script has to become a bounded failure, because an unbounded
# suite is exactly what silently outruns its caller's invocation budget.
test_per_script_timeout_bounds_a_hang() {
  local tmp repo runner hang rc began ended grandchild_pid grandchild waited
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-hang.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  hang=tests/fm-hang-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/fm-bash-compat-lib.sh"
  grandchild_pid="$tmp/grandchild.pid"
  cat >"$repo/$hang" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture is about to hang"
sh -c 'trap "" TERM; echo $$ >"$1"; sleep 600' _ "$GRANDCHILD_PID" &
sleep 600
SH
  chmod +x "$runner" "$repo/$hang"

  began=$(date +%s)
  set +e
  GRANDCHILD_PID="$grandchild_pid" \
    "$runner" --per-script-timeout-secs 3 "$hang" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  ended=$(date +%s)

  [ "$rc" -ne 0 ] || fail "a terminated script must fail the run: $(cat "$tmp/out")"
  [ "$((ended - began))" -lt 120 ] \
    || fail "the per-script bound did not stop a 600s hang (took $((ended - began))s)"
  grep -Fq 'exceeded the per-script bound' "$tmp/out" \
    || fail "the terminated script was not named: $(cat "$tmp/out")"
  grep -Eq 'FM_TEST_END .* exit=124 ' "$tmp/out" \
    || fail "a terminated script must be recorded as exit 124: $(cat "$tmp/out")"
  # The run still completes and accounts for the script, rather than dying.
  grep -Fq 'FM_TEST_SUMMARY total=1 failed=1' "$tmp/out" \
    || fail "the bounded run did not report a complete summary: $(cat "$tmp/out")"
  [ -s "$grandchild_pid" ] || fail "the hanging fixture did not record its grandchild"
  grandchild=$(cat "$grandchild_pid")
  waited=0
  while kill -0 "$grandchild" 2>/dev/null && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  if kill -0 "$grandchild" 2>/dev/null; then
    kill -KILL "$grandchild" 2>/dev/null || true
    fail "the timed-out script left grandchild $grandchild running"
  fi

  # 0 keeps the historical unbounded behavior, so no existing caller changes.
  set +e
  "$runner" --per-script-timeout-secs nope "$hang" >"$tmp/o2" 2>"$tmp/e2"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--per-script-timeout-secs with a non-number must be refused, got $rc"

  rm -rf "$tmp"
  pass "--per-script-timeout-secs turns a hung script into a bounded failure"
}

# Build a fixture repo that holds a copy of the runner and print its path.
group_fixture_repo() {  # <tmp> [with-timeout-lib]
  local repo="$1/repo"
  mkdir -p "$repo/bin" "$repo/tests" "$1/evidence" "$1/tmp"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  if [ "${2:-}" = with-timeout-lib ]; then
    cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/"
  fi
  chmod +x "$repo/bin/fm-test-run.sh"
  printf '%s\n' "$repo"
}

# Run "$@" as the child of a stand-in caller that leads its own process group
# and records every TERM it receives. The stand-in is what a script's group
# signal reaches when the runner does not contain the script, so this suite and
# whatever started it stay out of range even when containment is broken.
# Leaves <dir>/caller.rc (the command's status, or "not-isolated"),
# <dir>/caller.signalled (present only when a TERM arrived), <dir>/out and
# <dir>/err.
run_under_group_caller() {  # <dir> <command...>
  local dir=$1
  shift
  rm -f "$dir/caller.rc" "$dir/caller.signalled"
  cat >"$dir/caller.sh" <<'SH'
#!/usr/bin/env bash
dir=$1
shift
own_group=$(ps -o pgid= -p $$ | tr -d '[:space:]')
if [ "$own_group" != "$$" ]; then
  echo not-isolated >"$dir/caller.rc"
  exit 3
fi
trap 'echo TERM >>"$dir/caller.signalled"' TERM
"$@" >"$dir/out" 2>"$dir/err"
echo "$?" >"$dir/caller.rc"
SH
  perl -e 'setpgrp(0, 0) or exit 125; exec @ARGV' \
    bash "$dir/caller.sh" "$dir" "$@" </dev/null || true
  [ "$(cat "$dir/caller.rc" 2>/dev/null)" != not-isolated ] \
    || fail "the stand-in caller could not lead its own process group"
}

# Wait until <pid> is gone, for at most <tenths> tenths of a second.
wait_for_pid_gone() {  # <pid> <tenths>
  local waited=0
  while kill -0 "$1" 2>/dev/null && [ "$waited" -lt "$2" ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  ! kill -0 "$1" 2>/dev/null
}

# Wait until every named file has content, for at most <tenths> tenths of a second.
wait_for_files() {  # <tenths> <file>...
  local limit=$1 waited=0 f missing
  shift
  while :; do
    missing=0
    for f in "$@"; do
      [ -s "$f" ] || missing=1
    done
    [ "$missing" -eq 1 ] || return 0
    [ "$waited" -lt "$limit" ] || return 1
    sleep 0.1
    waited=$((waited + 1))
  done
}

# A test whose cleanup signals its own process group must reach nothing but
# itself. When the script shares the runner's group, that signal also reaches
# the runner and whatever started the runner, which under a harness that does
# not isolate tool commands is the worker agent itself. Containment must not
# depend on a per-script bound being set.
test_a_script_that_signals_its_group_cannot_reach_the_caller() {
  local tmp repo signaller=tests/fm-group-signal-fixture.test.sh
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-group-signal.XXXXXX")
  repo=$(group_fixture_repo "$tmp" with-timeout-lib)
  cat >"$repo/$signaller" <<'SH'
#!/usr/bin/env bash
trap '' TERM
kill -TERM 0
echo "ok - fixture signalled only its own process group"
SH
  cp "$repo/$signaller" "$repo/tests/fm-brief.test.sh"
  cat >"$repo/tests/fm-composer-lib.test.sh" <<'SH'
#!/usr/bin/env bash
echo "ok - bystander fixture"
SH
  chmod +x "$repo/$signaller" "$repo/tests/fm-brief.test.sh" "$repo/tests/fm-composer-lib.test.sh"

  # Serial, no per-script bound: the live output path.
  run_under_group_caller "$tmp" env TMPDIR="$tmp/tmp" "$repo/bin/fm-test-run.sh" "$signaller"
  [ ! -e "$tmp/caller.signalled" ] \
    || fail "a script's own-group TERM reached the runner's caller: $(cat "$tmp/out" "$tmp/err")"
  assert_equals 0 "$(cat "$tmp/caller.rc")" "the serial run must finish green"
  grep -Fq 'ok - fixture signalled only its own process group' "$tmp/out" \
    || fail "the signalling script's output was lost: $(cat "$tmp/out" "$tmp/err")"
  grep -Fq 'FM_TEST_SUMMARY total=1 failed=0' "$tmp/out" \
    || fail "the serial run did not report a complete summary: $(cat "$tmp/out" "$tmp/err")"

  # Concurrent workers, no per-script bound: the captured output path.
  run_under_group_caller "$tmp" env TMPDIR="$tmp/tmp" "$repo/bin/fm-test-run.sh" --jobs 2 \
    tests/fm-brief.test.sh tests/fm-composer-lib.test.sh
  [ ! -e "$tmp/caller.signalled" ] \
    || fail "a concurrent script's own-group TERM reached the runner's caller: $(cat "$tmp/out" "$tmp/err")"
  assert_equals 0 "$(cat "$tmp/caller.rc")" "the concurrent run must finish green"
  grep -Fq 'FM_TEST_SUMMARY total=2 failed=0' "$tmp/out" \
    || fail "the concurrent run did not report a complete summary: $(cat "$tmp/out" "$tmp/err")"

  # With a per-script bound the caller is just as far out of range.
  run_under_group_caller "$tmp" env TMPDIR="$tmp/tmp" "$repo/bin/fm-test-run.sh" \
    --per-script-timeout-secs 120 "$signaller"
  [ ! -e "$tmp/caller.signalled" ] \
    || fail "a bounded script's own-group TERM reached the runner's caller: $(cat "$tmp/out" "$tmp/err")"
  grep -Fq 'FM_TEST_SUMMARY total=1 ' "$tmp/out" \
    || fail "the bounded run did not report a complete summary: $(cat "$tmp/out" "$tmp/err")"

  rm -rf "$tmp"
  pass "a script that signals its own process group cannot reach the runner's caller"
}

# Containment must cost the script nothing it had: its redirected stdin, its own
# exit status, and whatever it deliberately left running when it finished.
test_a_contained_script_keeps_stdin_status_and_leftovers() {
  local tmp repo evidence script=tests/fm-group-plain-fixture.test.sh rc leftover
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-group-plain.XXXXXX")
  repo=$(group_fixture_repo "$tmp")
  evidence="$tmp/evidence"
  cat >"$repo/$script" <<'SH'
#!/usr/bin/env bash
IFS= read -r line
echo "ok - stdin line: $line"
ps -o pgid= -p $$ | tr -d '[:space:]' >"$GROUP_EVIDENCE/script.pgid"
echo $$ >"$GROUP_EVIDENCE/script.pid"
sleep 600 >/dev/null 2>&1 &
echo $! >"$GROUP_EVIDENCE/leftover.pid"
exit 7
SH
  chmod +x "$repo/$script"

  set +e
  printf 'payload\n' | TMPDIR="$tmp/tmp" GROUP_EVIDENCE="$evidence" \
    "$repo/bin/fm-test-run.sh" "$script" >"$tmp/out" 2>"$tmp/err"
  rc=${PIPESTATUS[1]}
  set -e
  leftover=$(cat "$evidence/leftover.pid" 2>/dev/null || true)

  [ "$rc" -ne 0 ] || fail "a script that exits 7 must fail the run: $(cat "$tmp/out" "$tmp/err")"
  grep -Fq 'ok - stdin line: payload' "$tmp/out" \
    || fail "the script lost its redirected stdin: $(cat "$tmp/out" "$tmp/err")"
  grep -Eq 'FM_TEST_END .* exit=7 ' "$tmp/out" \
    || fail "the script's own exit status was not recorded: $(cat "$tmp/out" "$tmp/err")"
  [ -n "$leftover" ] || fail "the fixture did not record its leftover process"
  # Long enough for a cleanup that wrongly fired on a normal finish to land.
  sleep 2
  if ! kill -0 "$leftover" 2>/dev/null; then
    fail "a script that finished normally had its leftover process ended"
  fi
  kill -KILL "$leftover" 2>/dev/null || true
  assert_equals "$(cat "$evidence/script.pid")" "$(cat "$evidence/script.pgid")" \
    "an unbounded script must lead its own process group"

  rm -rf "$tmp"
  pass "a contained script keeps its stdin, exit status and leftover processes"
}

# A script in its own group no longer hears a signal sent to the runner, so the
# runner has to pass it on: ending the runner must still end the script.
test_a_terminated_runner_takes_its_script_with_it() {
  local tmp repo evidence script=tests/fm-group-term-fixture.test.sh runner_pid rc script_pid
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-group-term.XXXXXX")
  repo=$(group_fixture_repo "$tmp")
  evidence="$tmp/evidence"
  cat >"$repo/$script" <<'SH'
#!/usr/bin/env bash
trap 'echo TERM >"$GROUP_EVIDENCE/script.signalled"; exit 0' TERM
echo $$ >"$GROUP_EVIDENCE/script.pid"
while :; do sleep 1; done
SH
  chmod +x "$repo/$script"

  TMPDIR="$tmp/tmp" GROUP_EVIDENCE="$evidence" \
    "$repo/bin/fm-test-run.sh" "$script" >"$tmp/out" 2>"$tmp/err" &
  runner_pid=$!
  if ! wait_for_files 1200 "$evidence/script.pid"; then
    kill -KILL "$runner_pid" 2>/dev/null || true
    fail "the fixture script never started: $(cat "$tmp/out" "$tmp/err")"
  fi
  script_pid=$(cat "$evidence/script.pid")
  kill -TERM "$runner_pid"
  set +e
  wait "$runner_pid"
  rc=$?
  set -e
  if ! wait_for_files 100 "$evidence/script.signalled" || ! wait_for_pid_gone "$script_pid" 100; then
    kill -KILL "$script_pid" 2>/dev/null || true
    fail "TERM to the runner did not reach its running script"
  fi
  assert_equals 143 "$rc" "a terminated runner must end on that same signal"

  rm -rf "$tmp"
  pass "TERM to the runner is passed on to its running script"
}

test_a_terminated_runner_does_not_wait_forever_for_a_stubborn_script() {
  local tmp repo evidence script=tests/fm-group-term-stubborn-fixture.test.sh runner_pid script_pid stubborn_pid rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-group-term-stubborn.XXXXXX")
  repo=$(group_fixture_repo "$tmp")
  evidence="$tmp/evidence"
  cat >"$repo/$script" <<'SH'
#!/usr/bin/env bash
trap '' TERM
sh -c 'trap "" TERM; echo $$ >"$1"; while :; do sleep 1; done' _ "$GROUP_EVIDENCE/stubborn.pid" &
echo $$ >"$GROUP_EVIDENCE/script.pid"
while :; do sleep 1; done
SH
  chmod +x "$repo/$script"

  TMPDIR="$tmp/tmp" GROUP_EVIDENCE="$evidence" \
    "$repo/bin/fm-test-run.sh" "$script" >"$tmp/out" 2>"$tmp/err" &
  runner_pid=$!
  if ! wait_for_files 1200 "$evidence/script.pid" "$evidence/stubborn.pid"; then
    kill -KILL "$runner_pid" 2>/dev/null || true
    fail "the stubborn fixture script never started: $(cat "$tmp/out" "$tmp/err")"
  fi
  script_pid=$(cat "$evidence/script.pid")
  stubborn_pid=$(cat "$evidence/stubborn.pid")
  kill -TERM "$runner_pid"
  if ! wait_for_pid_gone "$runner_pid" 150; then
    kill -KILL "$runner_pid" 2>/dev/null || true
    wait "$runner_pid" 2>/dev/null || true
    kill -KILL -- "-$script_pid" 2>/dev/null || true
    fail "a terminated runner waited indefinitely for a script that ignores TERM"
  fi
  set +e
  wait "$runner_pid"
  rc=$?
  set -e
  assert_equals 143 "$rc" "a terminated runner must preserve TERM status even if its script ignores TERM"
  if ! wait_for_pid_gone "$script_pid" 150 || ! wait_for_pid_gone "$stubborn_pid" 150; then
    kill -KILL -- "-$script_pid" 2>/dev/null || true
    fail "a terminated runner left TERM-ignoring descendants running"
  fi

  rm -rf "$tmp"
  pass "a terminated runner bounds cleanup of TERM-ignoring descendants"
}

# Delay registration in the non-leader watchdog to drive the startup race.
# Inherited dispositions must already protect it while registration is delayed.
test_a_group_signal_before_watchdog_initialization_keeps_cleanup() {
  local tmp repo evidence script=tests/fm-group-watchdog-race-fixture.test.sh runner_pid script_pid rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-watchdog-race.XXXXXX")
  repo=$(group_fixture_repo "$tmp")
  evidence="$tmp/evidence"
  cat >"$repo/$script" <<'FIXTURE'
#!/usr/bin/env bash
trap '' TERM
echo $$ >"$GROUP_EVIDENCE/script.pid"
while [ ! -s "$GROUP_EVIDENCE/watchdog.starting" ]; do sleep 0.1; done
kill -TERM 0
echo sent >"$GROUP_EVIDENCE/script.signalled"
while :; do sleep 1; done
FIXTURE
  chmod +x "$repo/$script"
  (
    trap() {
      local pid pgid
      if [ "$#" -eq 4 ] && [ "$1" = '' ]; then
        pid=$(/bin/sh -c 'echo "$PPID"')
        pgid=$(ps -o pgid= -p "$pid" | tr -d '[:space:]')
        if [ "$pid" != "$pgid" ]; then
          echo starting >"$GROUP_EVIDENCE/watchdog.starting"
          while [ ! -f "$GROUP_EVIDENCE/watchdog.continue" ]; do sleep 0.1; done
        fi
      fi
      # shellcheck disable=SC2064 # Forward the existing trap arguments unchanged.
      builtin trap "$@"
    }
    export -f trap
    exec env TMPDIR="$tmp/tmp" GROUP_EVIDENCE="$evidence" \
      "$repo/bin/fm-test-run.sh" "$script"
  ) >"$tmp/out" 2>"$tmp/err" &
  runner_pid=$!
  if ! wait_for_files 300 "$evidence/script.pid" "$evidence/script.signalled"; then
    kill -KILL "$runner_pid" 2>/dev/null || true
    fail "the watchdog startup fixture did not signal its group: $(cat "$tmp/out" "$tmp/err")"
  fi
  script_pid=$(cat "$evidence/script.pid")
  sleep 0.3
  touch "$evidence/watchdog.continue"
  kill -TERM "$runner_pid"
  if ! wait_for_pid_gone "$runner_pid" 150; then
    kill -KILL "$runner_pid" 2>/dev/null || true
    wait "$runner_pid" 2>/dev/null || true
    kill -KILL -- "-$script_pid" 2>/dev/null || true
    fail "the signalled fixture prevented runner cancellation"
  fi
  set +e
  wait "$runner_pid"
  rc=$?
  set -e
  assert_equals 143 "$rc" "cancellation after an early group signal must preserve TERM status"
  if ! wait_for_pid_gone "$script_pid" 150; then
    kill -KILL -- "-$script_pid" 2>/dev/null || true
    fail "a group signal killed the watchdog before its handlers were installed"
  fi
  rm -rf "$tmp"
  pass "a group signal before watchdog initialization cannot disable cleanup"
}

# A hard kill gives the runner no chance to pass anything on. Without a
# per-script bound nothing else would ever end the script, so its group must
# end with the runner, including a process that ignores TERM.
test_a_killed_runner_does_not_orphan_its_script() {
  local tmp repo evidence script=tests/fm-group-kill-fixture.test.sh runner_pid script_pid stubborn_pid
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-group-kill.XXXXXX")
  repo=$(group_fixture_repo "$tmp")
  evidence="$tmp/evidence"
  cat >"$repo/$script" <<'SH'
#!/usr/bin/env bash
trap '' TERM
sh -c 'trap "" TERM; echo $$ >"$1"; while :; do sleep 1; done' _ "$GROUP_EVIDENCE/stubborn.pid" &
echo $$ >"$GROUP_EVIDENCE/script.pid"
while :; do sleep 1; done
SH
  chmod +x "$repo/$script"

  TMPDIR="$tmp/tmp" GROUP_EVIDENCE="$evidence" \
    "$repo/bin/fm-test-run.sh" "$script" >"$tmp/out" 2>"$tmp/err" &
  runner_pid=$!
  if ! wait_for_files 1200 "$evidence/script.pid" "$evidence/stubborn.pid"; then
    kill -KILL "$runner_pid" 2>/dev/null || true
    fail "the fixture script never started: $(cat "$tmp/out" "$tmp/err")"
  fi
  script_pid=$(cat "$evidence/script.pid")
  stubborn_pid=$(cat "$evidence/stubborn.pid")
  kill -KILL "$runner_pid"
  wait "$runner_pid" 2>/dev/null || true
  if ! wait_for_pid_gone "$script_pid" 600 || ! wait_for_pid_gone "$stubborn_pid" 600; then
    kill -KILL "$script_pid" "$stubborn_pid" 2>/dev/null || true
    fail "a killed runner left its script's process group running"
  fi

  rm -rf "$tmp"
  pass "a killed runner does not leave its script's process group running"
}

# The duration regression this guard exists for: a suite whose scripts are all
# green but whose wall clock outgrew its caller's invocation budget. The caller
# gets killed mid-run and retries invisibly, so an over-budget run has to be a
# failure, not a note in the log.
# tests/fm-watch-triage.test.sh is the slowest watcher-wake-lock member at about
# 593s under CI load (pause and wedge-defer siblings are 467s and 527s), so the
# --changed bounds must leave an allowlisted slow but healthy watcher-wake-lock
# script room while still bounding a genuinely hung one
# (upstream issue #3869). The stub records the bound the runner hands it.
# Build a git fixture repo holding the runner, a recording fm_run_timed stand-in,
# and the given test scripts, commit it, then touch each script so --changed
# selects them. The stand-in appends "<bound> <args...>" to $BOUND_LOG and runs
# the command, so a case reads which bound each script received.
changed_bound_fixture() {  # <repo> <script>...
  local repo=$1 script
  shift
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  # The changed-file selection runs through fm_run_timed_fn; it passes through
  # unrecorded, so the log holds only the bounds the scripts received.
  cat >"$repo/bin/fm-timeout-lib.sh" <<'SH'
fm_run_timed() {
  local args="$*"
  printf '%s\n' "${args//$'\n'/ }" >>"$BOUND_LOG"
  shift
  "$@"
}
fm_run_timed_fn() {
  shift
  "$@"
}
SH
  for script in "$@"; do
    printf '#!/usr/bin/env bash\necho "ok - %s"\n' "$script" >"$repo/$script"
    chmod +x "$repo/$script"
  done
  chmod +x "$repo/bin/fm-test-run.sh"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  for script in "$@"; do
    printf '\n' >>"$repo/$script"
  done
}

# Print the bound the recording stand-in received for <script>.
recorded_bound() {  # <log> <script>
  awk -v want="$2" '{ for (i = 2; i <= NF; i++) if ($i == want) { print $1; exit } }' "$1"
}

test_changed_bounds_and_long_script_allowlist() {
  local tmp repo short long weighted jobs bound rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed-bounds.XXXXXX")
  repo="$tmp/repo"
  # fm-calm-pi-extension runs well under 300s. fm-watch-triage has a recorded
  # runtime above 300s, so it is on the long-script allowlist. fm-supervision-host
  # carries a 550000 ms scheduling weight that docs/fm-test-portable-shards.md
  # records as a derived split estimate, not a runtime, so it stays off the
  # allowlist: a scheduling weight alone must never lift its bound.
  short=tests/fm-calm-pi-extension.test.sh
  long=tests/fm-watch-triage.test.sh
  weighted=tests/fm-supervision-host.test.sh
  changed_bound_fixture "$repo" "$short" "$long" "$weighted"
  for jobs in auto 1; do
    : >"$tmp/bounds"
    set +e
    if [ "$jobs" = auto ]; then
      (cd "$repo" && BOUND_LOG="$tmp/bounds" bin/fm-test-run.sh --changed --base HEAD) >"$tmp/out" 2>"$tmp/err"
    else
      (cd "$repo" && BOUND_LOG="$tmp/bounds" bin/fm-test-run.sh --changed --base HEAD --jobs 1) >"$tmp/out" 2>"$tmp/err"
    fi
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || fail "a healthy changed run (jobs=$jobs) must pass, got $rc: $(cat "$tmp/out" "$tmp/err")"
    bound=$(recorded_bound "$tmp/bounds" "$short")
    [ "$bound" = 300 ] \
      || fail "a --changed script measured under 300s must get the 300s default (jobs=$jobs), got '${bound}': $(cat "$tmp/bounds")"
    bound=$(recorded_bound "$tmp/bounds" "$weighted")
    [ "$bound" = 300 ] \
      || fail "an unlisted script with a high scheduling weight must get the 300s default (jobs=$jobs), got '${bound}': $(cat "$tmp/bounds")"
    bound=$(recorded_bound "$tmp/bounds" "$long")
    [ -n "$bound" ] && [ "$bound" -gt 300 ] && [ "$bound" -le 900 ] \
      || fail "an allowlisted long script must get the 900s suite bound as its own (jobs=$jobs), got '${bound}': $(cat "$tmp/bounds")"
  done
  : >"$tmp/bounds"
  queue_fixture_run FM_TEST_QUEUE_HELD="$tmp/ticket" BOUND_LOG="$tmp/bounds" \
    "$repo/bin/fm-test-run.sh" --changed --base HEAD --suite-timeout-secs 1200 \
    >"$tmp/out" 2>"$tmp/err" || fail "queued changed run failed: $(cat "$tmp/err")"
  [ "$(recorded_bound "$tmp/bounds" "$short")" = 900 ] || fail "queued changed run must use 900s"
  bound=$(recorded_bound "$tmp/bounds" "$long")
  [ "$bound" -gt 900 ] && [ "$bound" -le 1200 ] || fail "queued long script lost the suite bound"
  # An explicit per-script bound applies to every script alike.
  : >"$tmp/bounds"
  (cd "$repo" && BOUND_LOG="$tmp/bounds" bin/fm-test-run.sh --changed --base HEAD --per-script-timeout-secs 7) \
    >"$tmp/out" 2>"$tmp/err" || fail "an explicit per-script bound run failed: $(cat "$tmp/err")"
  [ "$(recorded_bound "$tmp/bounds" "$short")|$(recorded_bound "$tmp/bounds" "$long")|$(recorded_bound "$tmp/bounds" "$weighted")" = "7|7|7" ] \
    || fail "an explicit --per-script-timeout-secs must bound every script alike: $(cat "$tmp/bounds")"
  # A suite bound below a script's own bound gives it only the time left.
  : >"$tmp/bounds"
  (cd "$repo" && BOUND_LOG="$tmp/bounds" bin/fm-test-run.sh --changed --base HEAD --suite-timeout-secs 60) \
    >"$tmp/out" 2>"$tmp/err" || fail "an explicit suite bound run failed: $(cat "$tmp/err")"
  bound=$(recorded_bound "$tmp/bounds" "$short")
  [ -n "$bound" ] && [ "$bound" -le 60 ] && [ "$bound" -ge 1 ] \
    || fail "a script must get no more than the suite time left, got '${bound}': $(cat "$tmp/bounds")"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --suite-timeout-secs nope) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--suite-timeout-secs with a non-number must be refused, got $rc"
  rm -rf "$tmp"
  pass "--changed bounds every script at 300s, only an allowlisted long script at the 900s suite bound, and never beyond the time left"
}

test_suite_bound_interrupts_a_hang_and_starts_nothing_after() {
  local tmp repo runner first second rc began ended
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-suite-bound.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  first=tests/fm-suite-bound-first.test.sh
  second=tests/fm-suite-bound-second.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/"
  # Each fixture records that it started, then hangs well past the suite bound.
  for script in "$first" "$second"; do
    cat >"$repo/$script" <<'SH'
#!/usr/bin/env bash
echo "$0" >>"$STARTED_LOG"
echo "ok - suite bound fixture started"
sleep 600
SH
    chmod +x "$repo/$script"
  done
  chmod +x "$runner"
  began=$(date +%s)
  set +e
  STARTED_LOG="$tmp/started" "$runner" --jobs 1 --suite-timeout-secs 5 "$first" "$second" \
    >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  ended=$(date +%s)
  [ "$rc" -eq 1 ] || fail "a run stopped by its suite bound must exit 1, got $rc: $(cat "$tmp/out")"
  [ "$((ended - began))" -lt 60 ] \
    || fail "the suite bound did not stop a 600s hang (took $((ended - began))s)"
  [ "$(wc -l <"$tmp/started" | tr -d ' ')" = 1 ] \
    || fail "exactly one fixture must start before the suite bound: $(cat "$tmp/started")"
  grep -Fq "$first reached the suite bound of 5s and was terminated" "$tmp/out" \
    || fail "the interrupted script was not named: $(cat "$tmp/out")"
  grep -Fq "$second was not started: the suite bound of 5s was reached" "$tmp/out" \
    || fail "the script kept from starting was not named: $(cat "$tmp/out")"
  grep -Eq "^FM_TEST_END .+ $first exit=124 " "$tmp/out" \
    || fail "the interrupted script must be recorded as exit 124: $(cat "$tmp/out")"
  grep -Eq "^FM_TEST_END .+ $second exit=124 " "$tmp/out" \
    || fail "the script kept from starting must be recorded as exit 124: $(cat "$tmp/out")"
  grep -Fq 'FM_TEST_SUMMARY total=2 failed=2 skipped_gate=0' "$tmp/out" \
    || fail "the bounded run did not report a complete summary: $(cat "$tmp/out")"
  grep -Fq 'suite bound of 5s reached: 1 script(s) not started' "$tmp/err" \
    || fail "the runner did not report the scripts the suite bound kept from starting: $(cat "$tmp/err")"
  rm -rf "$tmp"
  pass "--suite-timeout-secs interrupts a hung script and starts nothing after the bound"
}

test_max_wall_ms_is_a_result_not_advice() {
  local tmp repo runner fast rc summary_duration budget_duration
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-budget.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  fast=tests/fm-budget-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$repo/$fast" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - budget fixture"
SH
  chmod +x "$runner" "$repo/$fast"

  # Comfortably inside budget: the run passes and states the budget it met.
  set +e
  "$runner" --max-wall-ms 60000 "$fast" >"$tmp/under" 2>"$tmp/under.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "a run inside its budget must pass, got $rc: $(cat "$tmp/under.err")"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=60000 duration_ms=[0-9]+$' "$tmp/under" \
    || fail "an inside-budget run did not report the budget: $(cat "$tmp/under")"

  # Same green script, budget it cannot meet: the run must FAIL.
  set +e
  "$runner" --max-wall-ms 500 "$fast" >"$tmp/over" 2>"$tmp/over.err"
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "an over-budget run must fail through the result path, got $rc"
  grep -Eq '^FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=[0-9]+$' "$tmp/over" \
    || fail "an over-budget run omitted its summary: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_SUMMARY_FAMILY .+$' "$tmp/over" \
    || fail "an over-budget run omitted its family summary: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_SLOWEST rank=1 .+$' "$tmp/over" \
    || fail "an over-budget run omitted its slowest result: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=500 duration_ms=[0-9]+$' "$tmp/over" \
    || fail "an over-budget run omitted its budget result: $(cat "$tmp/over")"
  summary_duration=$(awk '/^FM_TEST_SUMMARY / { for (i=1;i<=NF;i++) if ($i ~ /^duration_ms=/) { sub(/^duration_ms=/, "", $i); print $i } }' "$tmp/over")
  budget_duration=$(awk '/^FM_TEST_BUDGET / { for (i=1;i<=NF;i++) if ($i ~ /^duration_ms=/) { sub(/^duration_ms=/, "", $i); print $i } }' "$tmp/over")
  [ "$budget_duration" = "$summary_duration" ] \
    || fail "budget verdict used a different duration than the summary: $(cat "$tmp/over")"

  # A malformed budget is refused rather than silently ignored.
  set +e
  "$runner" --max-wall-ms 0 "$fast" >"$tmp/bad" 2>"$tmp/bad.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--max-wall-ms 0 must be refused (exit 2), got $rc"
  set +e
  "$runner" --max-wall-ms nope "$fast" >"$tmp/bad2" 2>"$tmp/bad2.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--max-wall-ms with a non-number must be refused (exit 2), got $rc"

  rm -rf "$tmp"
  pass "--max-wall-ms fails an over-budget run and refuses a malformed budget"
}

test_jobs_parallel_scheduler_and_failure_propagation() {
  local tmp repo runner evidence fake_bin a b c d rc begin_n end_n
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs-sched.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  evidence="$tmp/evidence"
  fake_bin="$tmp/fake-bin"
  a=tests/fm-brief.test.sh
  b=tests/fm-composer-lib.test.sh
  c=tests/fm-lint.test.sh
  d=tests/fm-supervision-instructions.test.sh
  mkdir -p "$repo/bin" "$repo/tests" "$evidence" "$fake_bin"
  cp "$RUNNER" "$runner"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$fake_bin/stat" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "-c" ] && [ "$2" = "%a" ]; then
  printf '700\n'
  exit 0
fi
if [ "$1" = "-f" ] && [ "$2" = "%Lp" ]; then
  printf '  File: "%s"\n    ID: fake Namelen: 255 Type: ext2/ext3\n700\n' "$3"
  exit 0
fi
exit 1
SH
  # The slow fixture blocks on the replacement fixture's own signal rather than
  # a wall-clock sleep, so a loaded machine cannot let it finish first and turn
  # a correct scheduler into a failure. The bounded deadline is only there so a
  # scheduler that really does wait for the oldest worker still reports instead
  # of hanging.
  cat >"$repo/$a" <<'SH'
#!/usr/bin/env bash
if [ -n "${SCHED_WAIT_FOR_REPLACEMENT:-}" ]; then
  waited=0
  while [ ! -e "$SCHED_EVIDENCE/replacement-started" ] && [ "$waited" -lt 600 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done
fi
touch "$SCHED_EVIDENCE/slow-done"
echo "ok - slow fixture"
SH
  cat >"$repo/$b" <<'SH'
#!/usr/bin/env bash
echo "ok - fast fixture"
SH
  cat >"$repo/$c" <<'SH'
#!/usr/bin/env bash
# Read the evidence before releasing the slow fixture, so the release can never
# race ahead of the check it is being used to make.
if [ -e "$SCHED_EVIDENCE/slow-done" ]; then
  touch "$SCHED_EVIDENCE/replacement-started"
  echo "not ok - scheduler waited for oldest worker"
  exit 1
fi
touch "$SCHED_EVIDENCE/replacement-started"
echo "ok - replacement fixture started before slow fixture finished"
SH
  chmod +x "$runner" "$repo/$a" "$repo/$b" "$repo/$c" "$fake_bin/stat"
  set +e
  PATH="$fake_bin:$PATH" SCHED_EVIDENCE="$evidence" SCHED_WAIT_FOR_REPLACEMENT=1 \
    "$runner" --jobs 2 --json "$tmp/timing.json" \
    "$a" "$b" "$c" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || { cat "$tmp/out" "$tmp/err"; rm -rf "$tmp"; fail "jobs=2 must refill the first completed slot"; }
  begin_n=$(grep -c '^FM_TEST_BEGIN ' "$tmp/out" || true)
  end_n=$(grep -c '^FM_TEST_END ' "$tmp/out" || true)
  [ "$begin_n" -eq 3 ] || fail "expected 3 BEGIN markers, got $begin_n"
  [ "$end_n" -eq 3 ] || fail "expected 3 END markers, got $end_n"
  grep -q 'FM_TEST_SUMMARY total=3 failed=0' "$tmp/out" \
    || fail "summary missing for jobs run: $(grep FM_TEST_SUMMARY "$tmp/out")"
  python3 -c '
import json,sys
doc=json.load(open(sys.argv[1]))
assert doc["summary"]["total"]==3
assert doc["summary"]["failed"]==0
assert "jobs=2" in doc["selection"]
' "$tmp/timing.json" || { rm -rf "$tmp"; fail "jobs JSON artifact wrong"; }

  # Non-proven path is refused before any worker starts (no race masking).
  cat >"$tmp/fail.test.sh" <<'SH'
#!/usr/bin/env bash
echo "not ok - deliberate fail"
exit 1
SH
  chmod +x "$tmp/fail.test.sh"
  set +e
  "$runner" --jobs 2 "$a" "$tmp/fail.test.sh" >"$tmp/out3" 2>"$tmp/err3"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "jobs with non-proven fail fixture must refuse before run, got $rc"

  # Parallel failure propagation stays inside the private runner fixture.
  cat >"$repo/$b" <<'SH'
#!/usr/bin/env bash
echo "not ok - deliberate proven-set fail"
exit 1
SH
  chmod +x "$repo/$b"
  set +e
  SCHED_EVIDENCE="$evidence" "$runner" --jobs 2 "$a" "$b" >"$tmp/out4" 2>"$tmp/err4"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "jobs aggregate must be non-zero when a proven worker fails"; }
  grep -q 'FM_TEST_SUMMARY total=2 failed=1' "$tmp/out4" \
    || { rm -rf "$tmp"; fail "jobs failure summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out4")"; }

  cat >"$repo/$d" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found" >&2
exit 0
SH
  chmod +x "$repo/$d"
  set +e
  "$runner" --jobs 2 --fail-on-gate-skip 'herdr not found' "$d" >"$tmp/out5" 2>"$tmp/err5"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "parallel stderr gate skip must hard-fail"; }
  grep -q 'FM_TEST_SUMMARY total=1 failed=1' "$tmp/out5" \
    || { rm -rf "$tmp"; fail "parallel stderr hard-fail summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out5")"; }

  # A run of only gate skips executed no test and cannot pass, so the skip runs
  # beside a proven script that executes.
  printf '#!/usr/bin/env bash\necho "ok - executed beside the gate skip"\n' >"$repo/$b"
  "$runner" --jobs 2 "$d" "$b" >"$tmp/out6" 2>"$tmp/err6" \
    || { rm -rf "$tmp"; fail "ordinary parallel stderr gate skip must remain successful"; }
  grep -Eq "^FM_TEST_END .+ $d exit=0 duration_ms=[0-9]+ gate_skip=true\$" "$tmp/out6" \
    || { rm -rf "$tmp"; fail "parallel stderr gate skip was not recorded"; }
  grep -q 'FM_TEST_SUMMARY total=2 failed=0 skipped_gate=1' "$tmp/out6" \
    || { rm -rf "$tmp"; fail "parallel stderr skip summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out6")"; }

  rm -rf "$tmp"
  pass "jobs scheduler runs proven scripts; failure propagates; non-proven refused"
}

test_herdr_ci_family_run_has_a_step_timeout() {
  # The required Herdr lane's hang tripwire is the family-run *step* bound, not
  # the 75-minute job cap. Parse the workflow as YAML so nested `with.name`
  # artifact keys cannot masquerade as the step contract.
  command -v ruby >/dev/null 2>&1 \
    || fail "ruby is required to parse .github/workflows/ci.yml as YAML"
  local json job_timeout step_timeout
  json=$(ruby -ryaml -rjson -e '
doc = YAML.load_file(ARGV[0])
job = doc.fetch("jobs").fetch("tests-herdr")
step = job.fetch("steps").find { |s|
  s.is_a?(Hash) && s["name"] == "Run real-Herdr family (serial, required)"
}
raise "missing family-run step" if step.nil?
raise "family-run step has no timeout-minutes" unless step.key?("timeout-minutes")
puts JSON.generate(
  "job_timeout" => job.fetch("timeout-minutes"),
  "step_timeout" => step.fetch("timeout-minutes")
)
' "$ROOT/.github/workflows/ci.yml") \
    || fail "could not parse tests-herdr timeouts from ci.yml"
  job_timeout=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["job_timeout"])' <<<"$json") \
    || fail "could not read job timeout from parsed workflow"
  step_timeout=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["step_timeout"])' <<<"$json") \
    || fail "could not read step timeout from parsed workflow"
  [ "$job_timeout" = 75 ] \
    || fail "tests-herdr job backstop must stay 75 minutes, got $job_timeout"
  [ "$step_timeout" = 20 ] \
    || fail "family-run step timeout must be 20 minutes, got $step_timeout"
  [ "$step_timeout" -lt "$job_timeout" ] \
    || fail "family-run step timeout must be below the job backstop"
  pass "Herdr CI family-run step times out at 20 min under a 75 min job backstop"
}

test_aggregate_json() {
  local tmp out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-aggjson.XXXXXX")
  cat >"$tmp/a.json" <<'JSON'
{
  "run_id": "a",
  "selection": "lane=portable-parallel-1",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:01:00Z",
  "summary": {"total": 1, "failed": 0, "skipped_gate": 0, "duration_ms": 1000},
  "scripts": [{"path": "tests/a.test.sh", "family": "pure-contract-unit", "duration_ms": 1000, "exit": 0, "gate_skip": false}]
}
JSON
  cat >"$tmp/b.json" <<'JSON'
{
  "run_id": "b",
  "selection": "lane=portable-serial",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:02:00Z",
  "summary": {"total": 2, "failed": 1, "skipped_gate": 0, "duration_ms": 2000},
  "scripts": [
    {"path": "tests/b.test.sh", "family": "afk", "duration_ms": 1500, "exit": 1, "gate_skip": false},
    {"path": "tests/c.test.sh", "family": "afk", "duration_ms": 500, "exit": 0, "gate_skip": false}
  ]
}
JSON
  out=$("$RUNNER" --aggregate-json "$tmp/out.json" "$tmp/a.json" "$tmp/b.json")
  assert_equals "FM_TEST_AGGREGATE lanes=2 total=3 failed=1 skipped_gate=0 critical_path_duration_ms=2000" "$out" "aggregate summary line"
  python3 -c '
import json,sys
doc=json.load(open(sys.argv[1]))
assert doc["kind"]=="aggregate"
assert "timed_out" not in doc["summary"]
assert doc["summary"]["lanes"]==2
assert doc["summary"]["total"]==3
assert doc["summary"]["failed"]==1
assert doc["summary"]["critical_path_duration_ms"]==2000
assert len(doc["scripts"])==3
' "$tmp/out.json" || { rm -rf "$tmp"; fail "aggregate JSON shape wrong"; }
  printf '%s\n' '{"summary":{"total":1,"failed":0,"timed_out":0}}' >"$tmp/queued.json"
  out=$("$RUNNER" --aggregate-json "$tmp/out.json" "$tmp/a.json" "$tmp/queued.json")
  assert_contains "$out" " timed_out=0 " "mixed aggregate omitted queued timeout count"
  python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["summary"]["timed_out"] == 0' "$tmp/out.json" \
    || fail "mixed aggregate dropped the queued zero count"
  rm -rf "$tmp"
  pass "aggregate-json merges lane timing artifacts"
}

test_real_repo_coverage_guard_and_live_e2e_family() {
  local tmp out listed unhinted max budget s
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-realcov.XXXXXX")
  out=$("$RUNNER" --check-coverage) || { rm -rf "$tmp"; fail "real repository --check-coverage failed: $out"; }
  assert_contains "$out" "FM_TEST_COVERAGE ok" "real repository coverage guard must report ok"
  unhinted=$(printf '%s\n' "$out" | sed -n 's/.*serial_unhinted=\([0-9][0-9]*\).*/\1/p')
  max=$(printf '%s\n' "$out" | sed -n 's/.*serial_max_ms=\([0-9][0-9]*\).*/\1/p')
  budget=$(printf '%s\n' "$out" | sed -n 's/.*serial_budget_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$unhinted" ] && [ -n "$max" ] && [ -n "$budget" ] \
    || { rm -rf "$tmp"; fail "real coverage summary missing serial metrics: $out"; }
  [ "$unhinted" -eq 0 ] \
    || { rm -rf "$tmp"; fail "real repository portable-serial lane must have 0 unhinted scripts, got $unhinted"; }
  [ "$max" -le "$budget" ] \
    || { rm -rf "$tmp"; fail "real repository largest serial shard (${max}ms) exceeds budget (${budget}ms)"; }

  listed=$("$RUNNER" --list --family live-harness-optin)
  for s in \
    tests/fm-codex-catalog-live-e2e.test.sh \
    tests/fm-hermes-gateway-coexistence-live-e2e.test.sh \
    tests/fm-hermes-profile-safety-live-e2e.test.sh \
    tests/fm-hermes-signals-live-e2e.test.sh \
    tests/fm-kiro-signals-live-e2e.test.sh \
    tests/fm-opencode-abs-cwd-rail-live-e2e.test.sh \
    tests/fm-stop-policy-live-e2e.test.sh \
    tests/fm-warm-compact-herdr-live-e2e.test.sh; do
    assert_contains "$listed" "$s" "family live-harness-optin must include $s"
  done

  # The disabled guard runs beside a script that executes, because a run of only
  # gate skips executed no test and cannot pass.
  printf '#!/usr/bin/env bash\necho "ok - ran"\n' >"$tmp/ran.test.sh"
  chmod +x "$tmp/ran.test.sh"
  FM_LIVE=0 FM_STOP_POLICY_LIVE_E2E=0 "$RUNNER" --json "$tmp/timing.json" \
    tests/fm-stop-policy-live-e2e.test.sh "$tmp/ran.test.sh" >"$tmp/out.txt" 2>"$tmp/err.txt" \
    || { local err; err=$(cat "$tmp/err.txt"); rm -rf "$tmp"; fail "disabled stop-policy live guard must exit 0: $err"; }
  grep -q 'family=live-harness-optin' "$tmp/out.txt" \
    || { local out_txt; out_txt=$(cat "$tmp/out.txt"); rm -rf "$tmp"; fail "stop-policy live guard must report family=live-harness-optin: $out_txt"; }
  grep -q 'expected_gate_skip=live-capability' "$tmp/out.txt" \
    || { local out_txt; out_txt=$(cat "$tmp/out.txt"); rm -rf "$tmp"; fail "stop-policy live guard must expect a capability skip: $out_txt"; }
  grep -q 'gate_skip=true' "$tmp/out.txt" \
    || { local out_txt; out_txt=$(cat "$tmp/out.txt"); rm -rf "$tmp"; fail "stop-policy live guard output must report gate_skip=true: $out_txt"; }
  grep -Eq '"gate_skip": *true' "$tmp/timing.json" \
    || { local json_txt; json_txt=$(cat "$tmp/timing.json"); rm -rf "$tmp"; fail "stop-policy live guard timing json must record gate_skip=true: $json_txt"; }
  rm -rf "$tmp"
  pass "real repository passes coverage guard and maps live-e2e guards to live-harness-optin"
}

test_bash32_reexecs_to_bash5_candidate() {
  local tmp out
  if [ ! -x /bin/bash ] || /bin/bash -c '[ "${BASH_VERSINFO[0]:-0}" -ge 5 ]' 2>/dev/null; then
    pass "bash 3.2 re-exec check skipped on host where /bin/bash is already bash 5+"
    return 0
  fi
  # The fake candidate must hand off to a real Bash 5+. This test's own
  # interpreter can be Bash 3.2 when PATH resolves bash to /bin/bash.
  local real_bash5='' candidate
  for candidate in "$BASH" /opt/homebrew/bin/bash /usr/local/bin/bash; do
    [ -x "$candidate" ] || continue
    # shellcheck disable=SC2016  # the candidate shell must expand BASH_VERSINFO
    if "$candidate" -c '[ "${BASH_VERSINFO[0]:-0}" -ge 5 ]' 2>/dev/null; then
      real_bash5=$candidate
      break
    fi
  done
  if [ -z "$real_bash5" ]; then
    pass "bash 3.2 re-exec check skipped on host with no bash 5+ to delegate to"
    return 0
  fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-reexec.XXXXXX")
  cat >"$tmp/fake-bash5" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-c" ]; then
  exec "$real_bash5" "\$@"
fi
printf 'reexec:%s\n' "\${FM_TEST_RUN_BASH_REEXEC:-0}" >"$tmp/reexec.marker"
exec "$real_bash5" "\$@"
EOF
  chmod +x "$tmp/fake-bash5"
  out=$(env -u FM_TEST_RUN_NO_REEXEC FM_TEST_SEAM=1 FM_TEST_RUN_BASH5_CANDIDATE="$tmp/fake-bash5" /bin/bash "$RUNNER" --list-families) \
    || { rm -rf "$tmp"; fail "runner invoked under /bin/bash 3.2 failed to re-exec into bash 5 candidate"; }
  assert_contains "$out" "pure-contract-unit" "re-execed runner must print families"
  [ -f "$tmp/reexec.marker" ] \
    || { rm -rf "$tmp"; fail "runner invoked under /bin/bash 3.2 did not exec FM_TEST_RUN_BASH5_CANDIDATE"; }
  assert_contains "$(cat "$tmp/reexec.marker")" "reexec:1" "re-exec must set FM_TEST_RUN_BASH_REEXEC=1"
  rm -f "$tmp/reexec.marker"
  FM_TEST_RUN_NO_REEXEC=1 FM_TEST_SEAM=1 FM_TEST_RUN_BASH5_CANDIDATE="$tmp/fake-bash5" /bin/bash "$RUNNER" --list-families >/dev/null \
    || { rm -rf "$tmp"; fail "runner with FM_TEST_RUN_NO_REEXEC=1 failed --list-families"; }
  [ ! -e "$tmp/reexec.marker" ] \
    || { rm -rf "$tmp"; fail "FM_TEST_RUN_NO_REEXEC=1 must suppress bash 5 re-exec"; }
  rm -rf "$tmp"
  pass "runner invoked under bash 3.2 re-execs into bash 5+ candidate unless suppressed"
}

# A fixture repository whose runner sits beside the real machine-wide queue,
# with six pure-contract-unit scripts that record the served ticket they saw
# and how many of them were running at once.
init_queue_admission_fixture_repo() {
  local repo=$1 probe=$2 script
  mkdir -p "$repo/bin" "$repo/tests" "$probe/active"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-test-queue.sh" "$ROOT/bin/fm-test-queue-remote.sh" "$repo/bin/"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm-test-queue.sh"
  for script in fm-kimi-harness.test.sh fm-muse-harness.test.sh fm-brief.test.sh \
    fm-captain-hold-lifecycle.test.sh fm-lint.test.sh fm-operational-input.test.sh; do
    cat >"$repo/tests/$script" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${FM_TEST_QUEUE_HELD:-}" >"$probe/held.$script"
: >"$probe/active/\$\$"
ls "$probe/active" | wc -l | tr -d ' ' >>"$probe/concurrency"
sleep 0.4
rm -f "$probe/active/\$\$"
echo "ok - queue admission fixture"
SH
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
}

# Run the fixture runner with only the admission inputs a case names; the outer
# suite's own ticket, inner-runner marker, CI marker, and a queued --json run's
# offload refusal never leak in.
queue_fixture_run() {
  env -u FM_TEST_QUEUE_HELD -u FM_TEST_QUEUE_PER_SCRIPT_TIMEOUT_SECS -u FM_TEST_RUN_INNER -u FM_TEST_RUN_ADMITTED -u GITHUB_ACTIONS \
    -u FM_TEST_RUN_QUEUE -u FM_TEST_QUEUE_REMOTE_DISABLE FM_TEST_SEAM=1 FM_TEST_QUEUE_POLL=0.1 "$@"
}

queue_fixture_selection() {
  python3 -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["selection"])' "$1"
}

# Wait up to 15 seconds for a background run; a run still going is killed and
# reported, so a wrongly queued targeted run fails instead of hanging the suite.
queue_fixture_wait() {
  local pid=$1 what=$2 i=0
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 150 ]; then
      kill -TERM "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      fail "$what did not finish within 15 seconds"
    fi
    sleep 0.1
  done
  wait "$pid"
}

test_broad_selections_wait_in_the_machine_wide_queue() {
  local tmp repo probe spool qenv pid blocker_pid blocker_ready blocker_release rc held f max status_out i=0
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-queue.XXXXXX")
  repo="$tmp/repo"
  probe="$tmp/probe"
  spool="$tmp/spool"
  blocker_ready="$tmp/blocker.ready"
  blocker_release="$tmp/blocker.release"
  init_queue_admission_fixture_repo "$repo" "$probe"
  mkdir -p "$spool"
  # Two slots so a blocker can occupy the reserved first slot while the second
  # slot obeys load_ceiling.
  printf 'slots=2\nload_ceiling=2\n' >"$spool/config"
  echo 5 >"$tmp/load"
  qenv=(FM_TEST_QUEUE_DIR="$spool" FM_TEST_QUEUE_LOAD_FILE="$tmp/load")

  # Occupy the reserved slot so load_ceiling gates the next queued run.
  # shellcheck disable=SC2016 # positional params expand in the blocker shell.
  queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-queue.sh" run --label "reserved-slot-blocker" -- \
    bash -c 'touch "$1"; n=0; while [ ! -e "$2" ] && [ "$n" -lt 1200 ] && kill -0 "$3" 2>/dev/null; do n=$((n + 1)); sleep 0.05; done' \
    _ "$blocker_ready" "$blocker_release" "$$" \
    >"$tmp/blocker.out" 2>"$tmp/blocker.err" &
  blocker_pid=$!
  i=0
  until [ -e "$blocker_ready" ]; do
    i=$((i + 1))
    [ "$i" -lt 150 ] || { : >"$blocker_release"; kill -TERM "$blocker_pid" 2>/dev/null || true; fail "blocker never took the reserved slot: $(cat "$tmp/blocker.err")"; }
    sleep 0.1
  done

  # Broad selection under a load above the ceiling: it takes a ticket and waits.
  queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-run.sh" --family pure-contract-unit --jobs 4 \
    --json "$tmp/broad.json" >"$tmp/broad.out" 2>"$tmp/broad.err" &
  pid=$!
  i=0
  until status_out=$(queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-queue.sh" status 2>&1) \
    && printf '%s\n' "$status_out" | grep -q '^waiting .*label=fm-test-run family=pure-contract-unit;jobs=4$'; do
    i=$((i + 1))
    [ "$i" -lt 150 ] || {
      : >"$blocker_release"
      kill -TERM "$pid" "$blocker_pid" 2>/dev/null || true
      fail "broad selection never joined the queue: $status_out"
    }
    sleep 0.1
  done
  for f in "$probe"/held.*; do
    [ ! -e "$f" ] || {
      : >"$blocker_release"
      kill -TERM "$pid" "$blocker_pid" 2>/dev/null || true
      fail "a queued broad selection ran a script before it was served"
    }
  done

  # A targeted selection under the same load runs at once, holding no ticket.
  queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-run.sh" tests/fm-brief.test.sh tests/fm-lint.test.sh \
    >"$tmp/targeted.out" 2>"$tmp/targeted.err" &
  queue_fixture_wait $! "a targeted selection behind a waiting broad suite" \
    || { : >"$blocker_release"; kill -TERM "$pid" "$blocker_pid" 2>/dev/null || true; fail "targeted fixture run failed: $(cat "$tmp/targeted.err")"; }
  [ -z "$(cat "$probe/held.fm-brief.test.sh")" ] \
    || { : >"$blocker_release"; kill -TERM "$pid" "$blocker_pid" 2>/dev/null || true; fail "a targeted selection must not hold a queue ticket"; }
  rm -f "$probe"/held.* "$probe/concurrency"

  # Lowering the load serves the ticket in the second slot; it runs at most two scripts.
  echo 0.5 >"$tmp/load"
  queue_fixture_wait "$pid" "the served broad selection" \
    || { : >"$blocker_release"; kill -TERM "$blocker_pid" 2>/dev/null || true; fail "served broad selection failed: $(cat "$tmp/broad.err")"; }
  for f in "$probe"/held.*; do
    held=$(cat "$f")
    case "$held" in
      "$spool"/*) ;;
      *) : >"$blocker_release"; kill -TERM "$blocker_pid" 2>/dev/null || true; fail "a served broad script saw no ticket from the private queue: '$held'" ;;
    esac
  done
  [ "$(find "$probe" -maxdepth 1 -name 'held.*' | wc -l | tr -d ' ')" -eq 6 ] \
    || { : >"$blocker_release"; kill -TERM "$blocker_pid" 2>/dev/null || true; fail "served broad selection did not run all six scripts"; }
  max=$(sort -n "$probe/concurrency" | tail -n 1)
  [ "$max" -le 2 ] \
    || { : >"$blocker_release"; kill -TERM "$blocker_pid" 2>/dev/null || true; fail "a served slot ran $max inner scripts at once (cap is 2)"; }
  [ "$(queue_fixture_selection "$tmp/broad.json")" = "family=pure-contract-unit;jobs=2" ] \
    || { : >"$blocker_release"; kill -TERM "$blocker_pid" 2>/dev/null || true; fail "served timing artifact must record the lowered worker count: $(queue_fixture_selection "$tmp/broad.json")"; }
  assert_contains "$(cat "$tmp/broad.err")" "lowering --jobs 4 to 2" "the per-slot cap was not reported"

  # off and a GitHub Actions runner under auto run at once with the full count,
  # even while the reserved slot is held and load is above the ceiling.
  echo 5 >"$tmp/load"
  for mode in off actions; do
    rm -f "$probe"/held.*
    if [ "$mode" = off ]; then
      queue_fixture_run "${qenv[@]}" FM_TEST_RUN_QUEUE=off "$repo/bin/fm-test-run.sh" \
        --family pure-contract-unit --jobs 4 --json "$tmp/$mode.json" >"$tmp/$mode.out" 2>"$tmp/$mode.err" &
    else
      queue_fixture_run "${qenv[@]}" GITHUB_ACTIONS=true "$repo/bin/fm-test-run.sh" \
        --family pure-contract-unit --jobs 4 --json "$tmp/$mode.json" >"$tmp/$mode.out" 2>"$tmp/$mode.err" &
    fi
    queue_fixture_wait $! "broad selection with admission $mode" \
      || { : >"$blocker_release"; kill -TERM "$blocker_pid" 2>/dev/null || true; fail "broad selection with admission $mode failed: $(cat "$tmp/$mode.err")"; }
    [ -z "$(cat "$probe/held.fm-brief.test.sh")" ] \
      || { : >"$blocker_release"; kill -TERM "$blocker_pid" 2>/dev/null || true; fail "admission $mode must not take a ticket"; }
    [ "$(queue_fixture_selection "$tmp/$mode.json")" = "family=pure-contract-unit;jobs=4" ] \
      || { : >"$blocker_release"; kill -TERM "$blocker_pid" 2>/dev/null || true; fail "admission $mode must keep the requested worker count"; }
  done

  : >"$blocker_release"
  queue_fixture_wait "$blocker_pid" "reserved-slot blocker" \
    || fail "reserved-slot blocker failed: $(cat "$tmp/blocker.err")"

  # Wrapping the runner in the queue itself takes one ticket and never waits on it.
  echo 0.5 >"$tmp/load"
  rm -f "$probe"/held.* "$probe/concurrency"
  queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-queue.sh" run -- \
    "$repo/bin/fm-test-run.sh" --family pure-contract-unit >"$tmp/nested.out" 2>"$tmp/nested.err" &
  queue_fixture_wait $! "a broad selection wrapped in the queue" \
    || fail "wrapped broad selection failed: $(cat "$tmp/nested.err")"
  [ "$(find "$probe" -maxdepth 1 -name 'held.*' | wc -l | tr -d ' ')" -eq 6 ] \
    || fail "wrapped broad selection did not run all six scripts"
  held=$(cat "$probe"/held.* | LC_ALL=C sort -u)
  [ "$(printf '%s\n' "$held" | wc -l | tr -d ' ')" -eq 1 ] \
    || fail "a wrapped broad selection must run under exactly one ticket"
  case "$held" in
    "$spool"/*) ;;
    *) fail "a wrapped broad selection saw no ticket from the private queue: '$held'" ;;
  esac

  # A runner started by another runner's script leaves the slot cap to the outer run.
  queue_fixture_run "${qenv[@]}" FM_TEST_QUEUE_HELD="$spool/tickets/outer" FM_TEST_RUN_INNER=1 \
    "$repo/bin/fm-test-run.sh" tests/fm-brief.test.sh tests/fm-lint.test.sh tests/fm-kimi-harness.test.sh \
    --jobs 4 --json "$tmp/inner.json" >/dev/null 2>"$tmp/inner.err" \
    || fail "inner runner failed: $(cat "$tmp/inner.err")"
  [ "$(queue_fixture_selection "$tmp/inner.json")" = "scripts;jobs=4" ] \
    || fail "an inner runner must not apply the slot cap: $(queue_fixture_selection "$tmp/inner.json")"
  queue_fixture_run "${qenv[@]}" FM_TEST_QUEUE_HELD="$spool/tickets/outer" \
    "$repo/bin/fm-test-run.sh" tests/fm-brief.test.sh tests/fm-lint.test.sh tests/fm-kimi-harness.test.sh \
    --jobs 4 --json "$tmp/held.json" >/dev/null 2>"$tmp/held.err" \
    || fail "held targeted runner failed: $(cat "$tmp/held.err")"
  [ "$(queue_fixture_selection "$tmp/held.json")" = "scripts;jobs=2" ] \
    || fail "a targeted run inside a served slot must also use at most two scripts"

  # An unknown admission value is a usage error; a missing queue refuses rather than bypassing.
  rc=0
  queue_fixture_run "${qenv[@]}" FM_TEST_RUN_QUEUE=bogus "$repo/bin/fm-test-run.sh" \
    --family pure-contract-unit >/dev/null 2>"$tmp/bogus.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "FM_TEST_RUN_QUEUE=bogus must exit 2, got $rc"
  rm "$repo/bin/fm-test-queue.sh"
  rm -f "$probe"/held.*
  rc=0
  queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-run.sh" --family pure-contract-unit \
    >/dev/null 2>"$tmp/missing.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "a broad selection must refuse when the queue is missing"
  assert_contains "$(cat "$tmp/missing.err")" "fm-test-queue.sh is missing" "missing-queue refusal did not name the queue"
  for f in "$probe"/held.*; do
    [ ! -e "$f" ] || fail "a refused broad selection still ran a script"
  done

  rm -rf "$tmp"
  pass "broad selections wait in the machine-wide queue with at most two inner scripts; targeted runs stay prompt"
}

# An offloaded broad selection must name its interpreter so the remote host
# resolves its own Bash, rewrite its own path even when invoked through a
# symlinked checkout, and keep runs given --json on this machine so the artifact
# lands where the caller asked. The fake ssh and rsync answer the queue's
# incremental mirror protocol against an isolated remote home, then record the
# served command without running it remotely.
test_offloaded_broad_selection_is_portable_and_json_runs_stay_local() {
  local tmp repo repo_link probe spool qenv exec_line f real_rsync
  tmp=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-offload.XXXXXX")" && pwd -P)
  repo="$tmp/repo"
  repo_link="$tmp/repo-link"
  probe="$tmp/probe"
  spool="$tmp/spool"
  real_rsync=$(command -v rsync) || fail "rsync is required for the offload admission test"
  init_queue_admission_fixture_repo "$repo" "$probe"
  ln -s "$repo" "$repo_link"
  git -C "$repo" remote add origin https://example.invalid/owner/firstmate.git
  mkdir -p "$spool" "$tmp/fakebin" "$tmp/remote-home"
  printf 'slots=1\nload_ceiling=150\nremote_hosts=builder\n' >"$spool/config"
  echo 9 >"$tmp/load"
  cat >"$tmp/fakebin/ssh" <<SH
#!/usr/bin/env bash
while [ "\${1:-}" = -o ]; do shift 2; done
shift
case "\$*" in
  *"exec env FM_HOME="*)
    printf '%s\n' "\$*" >>"$tmp/ssh-exec.log"
    exit 0 ;;
esac
export HOME="$tmp/remote-home"
mkdir -p "\$HOME"
unset FM_TEST_QUEUE_HELD FM_TEST_QUEUE_PER_SCRIPT_TIMEOUT_SECS
exec bash -c "\$*"
SH
  cat >"$tmp/fakebin/rsync" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != --server ] || exec "$real_rsync" "\$@"
args=()
while [ "\$#" -gt 1 ]; do
  if [ "\$1" = -e ]; then shift 2; else args+=("\$1"); shift; fi
done
dest=\${1#*:}
exec "$real_rsync" "\${args[@]}" "\$dest"
SH
  chmod +x "$tmp/fakebin/ssh" "$tmp/fakebin/rsync"
  qenv=(PATH="$tmp/fakebin:$PATH" FM_TEST_QUEUE_DIR="$spool" FM_TEST_QUEUE_LOAD_FILE="$tmp/load")

  # Invoke through a symlinked checkout path to prove ROOT/SELF canonicalizes to
  # LOCAL_ROOT and is rewritten into the verified remote snapshot.
  queue_fixture_run "${qenv[@]}" "$repo_link/bin/fm-test-run.sh" --family pure-contract-unit \
    >"$tmp/offload.out" 2>"$tmp/offload.err" &
  queue_fixture_wait $! "an offloaded broad selection" \
    || fail "offloaded broad selection failed: $(cat "$tmp/offload.err")"
  [ -s "$tmp/ssh-exec.log" ] || fail "broad selection above the offload threshold was not offloaded: $(cat "$tmp/offload.err")"
  exec_line=$(cat "$tmp/ssh-exec.log")
  case "$exec_line" in
    *"FM_TEST_QUEUE_REMOTE_PROJECT='example.invalid/owner/firstmate' bash "*"fm-test-queue.sh' run -- 'bash' '/tmp/fm-test-offload."*"/repo/bin/fm-test-run.sh' '--family' 'pure-contract-unit'"*) ;;
    *) fail "the offloaded command must name bash and the remote copy of the runner: $exec_line" ;;
  esac
  case "$exec_line" in
    *"$repo"*|*"$repo_link"*) fail "the offloaded command still names a local path: $exec_line" ;;
  esac
  for f in "$probe"/held.*; do
    [ ! -e "$f" ] || fail "an offloaded broad selection also ran a script locally"
  done

  rm -f "$tmp/ssh-exec.log"
  queue_fixture_run "${qenv[@]}" "$repo_link/bin/fm-test-run.sh" --family pure-contract-unit \
    --json "$tmp/local.json" >"$tmp/json.out" 2>"$tmp/json.err" &
  queue_fixture_wait $! "a broad selection given --json" \
    || fail "broad selection given --json failed: $(cat "$tmp/json.err")"
  [ ! -e "$tmp/ssh-exec.log" ] || fail "a broad selection given --json was offloaded: $(cat "$tmp/ssh-exec.log")"
  [ "$(queue_fixture_selection "$tmp/local.json")" = "family=pure-contract-unit" ] \
    || fail "a broad selection given --json must write its artifact locally"
  [ "$(find "$probe" -maxdepth 1 -name 'held.*' | wc -l | tr -d ' ')" -eq 6 ] \
    || fail "a broad selection given --json must run its scripts on this machine"
  for f in "$probe"/held.*; do
    case "$(cat "$f")" in
      "$spool"/*) ;;
      *) fail "a broad selection given --json must still wait in the local line" ;;
    esac
  done

  rm -rf "$tmp"
  pass "offloaded broad selections name bash portably; runs given --json stay local"
}

test_queued_runs_default_to_900s_per_script_timeout_and_label_timeouts() {
  local tmp repo probe spool qenv bound rc jobs
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-queue-timeout.XXXXXX")
  repo="$tmp/repo"
  probe="$tmp/probe"
  spool="$tmp/spool"
  mkdir -p "$repo/bin" "$repo/tests" "$probe" "$spool"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-test-queue.sh" "$ROOT/bin/fm-test-queue-remote.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm-test-queue.sh"

  # Recording timeout helper: logs the bound passed to fm_run_timed.
  cat >"$repo/bin/fm-timeout-lib.sh" <<'SH'
fm_run_timed() {
  local args="$*"
  printf '%s\n' "${args//$'\n'/ }" >>"$BOUND_LOG"
  shift
  "$@"
}
fm_run_timed_fn() {
  shift
  "$@"
}
SH
  cat >"$repo/tests/fm-brief.test.sh" <<'SH'
#!/usr/bin/env bash
echo "ok - queued timeout fixture"
SH
  chmod +x "$repo/tests/fm-brief.test.sh"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline

  printf 'slots=2\nload_ceiling=100\n' >"$spool/config"
  echo 0.5 >"$tmp/load"
  qenv=(FM_TEST_QUEUE_DIR="$spool" FM_TEST_QUEUE_LOAD_FILE="$tmp/load" BOUND_LOG="$tmp/bounds")

  # 1. Auto-queued broad run receives the 900s default per-script timeout.
  : >"$tmp/bounds"
  queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-run.sh" --family pure-contract-unit \
    >"$tmp/auto.out" 2>"$tmp/auto.err" \
    || fail "auto-queued default timeout run failed: $(cat "$tmp/auto.err")"
  bound=$(recorded_bound "$tmp/bounds" "tests/fm-brief.test.sh")
  [ "$bound" = 900 ] \
    || fail "auto-queued run must get the 900s default per-script limit, got '${bound}': $(cat "$tmp/bounds")"

  # 2. Explicit --per-script-timeout-secs on fm-test-run.sh overrides 900s.
  : >"$tmp/bounds"
  queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-run.sh" --family pure-contract-unit \
    --per-script-timeout-secs 45 >"$tmp/override.out" 2>"$tmp/override.err" \
    || fail "auto-queued explicit override run failed: $(cat "$tmp/override.err")"
  bound=$(recorded_bound "$tmp/bounds" "tests/fm-brief.test.sh")
  [ "$bound" = 45 ] \
    || fail "explicit --per-script-timeout-secs on runner must win, got '${bound}': $(cat "$tmp/bounds")"

  # 3. Explicit --per-script-timeout-secs 0 disables the per-script timeout.
  : >"$tmp/bounds"
  queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-run.sh" --family pure-contract-unit \
    --per-script-timeout-secs 0 >"$tmp/zero.out" 2>"$tmp/zero.err" \
    || fail "auto-queued --per-script-timeout-secs 0 failed: $(cat "$tmp/zero.err")"
  [ ! -s "$tmp/bounds" ] \
    || fail "explicit --per-script-timeout-secs 0 must disable the per-script limit: $(cat "$tmp/bounds")"

  # 4. Direct invocation through fm-test-queue.sh run -- gets 900s by default.
  : >"$tmp/bounds"
  queue_fixture_run "${qenv[@]}" "$repo/bin/fm-test-queue.sh" run -- \
    "$repo/bin/fm-test-run.sh" tests/fm-brief.test.sh >"$tmp/qdef.out" 2>"$tmp/qdef.err" \
    || fail "queue-wrapped default timeout run failed: $(cat "$tmp/qdef.err")"
  bound=$(recorded_bound "$tmp/bounds" "tests/fm-brief.test.sh")
  [ "$bound" = 900 ] \
    || fail "queue-wrapped run must get the 900s default per-script limit, got '${bound}': $(cat "$tmp/bounds")"

  # 5. Real timeout under the queue labels timed-out scripts as timed_out,
  #    distinct from failed, in markers, summary, family summary, and JSON.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/"
  cat >"$repo/tests/fm-brief.test.sh" <<'SH'
#!/usr/bin/env bash
echo "ok - passed"
SH
  cat >"$repo/tests/fm-kimi-harness.test.sh" <<'SH'
#!/usr/bin/env bash
echo "not ok - assertion failure"
exit 1
SH
  printf 'exit 124\n' >"$repo/tests/fm-lint.test.sh"
  cat >"$repo/tests/fm-muse-harness.test.sh" <<'SH'
#!/usr/bin/env bash
echo "ok - hanging"
sleep 600
SH
  chmod +x "$repo/tests/fm-lint.test.sh" "$repo/tests/fm-brief.test.sh" "$repo/tests/fm-kimi-harness.test.sh" "$repo/tests/fm-muse-harness.test.sh"
  for jobs in 1 2; do
    set +e
    queue_fixture_run FM_TEST_QUEUE_DIR="$spool" FM_TEST_QUEUE_LOAD_FILE="$tmp/load" \
      "$repo/bin/fm-test-queue.sh" run -- \
      "$repo/bin/fm-test-run.sh" --per-script-timeout-secs 2 --jobs "$jobs" --json "$tmp/mixed.json" \
      tests/fm-brief.test.sh tests/fm-kimi-harness.test.sh tests/fm-lint.test.sh tests/fm-muse-harness.test.sh \
      >"$tmp/mixed.out" 2>"$tmp/mixed.err"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "a run with a failure and a timeout must exit non-zero"
    grep -Eq '^FM_TEST_END .+ tests/fm-brief\.test\.sh exit=0 duration_ms=[0-9]+ gate_skip=false timed_out=false$' "$tmp/mixed.out" \
      || fail "passing script END line wrong: $(cat "$tmp/mixed.out")"
    grep -Eq '^FM_TEST_END .+ tests/fm-kimi-harness\.test\.sh exit=1 duration_ms=[0-9]+ gate_skip=false timed_out=false$' "$tmp/mixed.out" \
      || fail "failing script END line wrong: $(cat "$tmp/mixed.out")"
    grep -Eq '^FM_TEST_END .+ tests/fm-lint\.test\.sh exit=124 .* timed_out=false$' "$tmp/mixed.out" \
      || fail "a script's own exit 124 must remain a failure: $(cat "$tmp/mixed.out")"
    grep -Eq '^FM_TEST_END .+ tests/fm-muse-harness\.test\.sh exit=124 duration_ms=[0-9]+ gate_skip=false timed_out=true$' "$tmp/mixed.out" \
      || fail "timed-out script END line must say timed_out=true: $(cat "$tmp/mixed.out")"
    grep -Fq 'FM_TEST_SUMMARY total=4 failed=2 skipped_gate=0 timed_out=1' "$tmp/mixed.out" \
      || fail "mixed run summary did not separate timed_out from failed: $(cat "$tmp/mixed.out")"
    grep -Fq 'FM_TEST_SUMMARY_FAMILY family=pure-contract-unit count=4 ' "$tmp/mixed.out" \
      || fail "family summary missing: $(cat "$tmp/mixed.out")"
    grep -Eq 'FM_TEST_SUMMARY_FAMILY family=pure-contract-unit count=4 duration_ms=[0-9]+ failed=2 timed_out=1$' "$tmp/mixed.out" \
      || fail "family summary did not separate timed_out from failed: $(cat "$tmp/mixed.out")"
    python3 - "$tmp/mixed.json" <<'PY' || fail "mixed run JSON timed_out accounting is wrong"
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["summary"]["total"] == 4, doc["summary"]
assert doc["summary"]["failed"] == 2, doc["summary"]
assert doc["summary"]["timed_out"] == 1, doc["summary"]
by_path = {s["path"]: s for s in doc["scripts"]}
assert by_path["tests/fm-brief.test.sh"]["timed_out"] is False
assert by_path["tests/fm-kimi-harness.test.sh"]["timed_out"] is False
assert by_path["tests/fm-lint.test.sh"]["exit"] == 124
assert by_path["tests/fm-lint.test.sh"]["timed_out"] is False
assert by_path["tests/fm-muse-harness.test.sh"]["timed_out"] is True
assert by_path["tests/fm-muse-harness.test.sh"]["exit"] == 124
assert doc["families"][0]["failed"] == 2
assert doc["families"][0]["timed_out"] == 1
PY
  done

  rm -rf "$tmp"
  pass "queued runs default to 900s per-script timeout, explicit overrides win, and timed-out scripts are reported distinct from failed"
}

test_list_all_exact_suite_coverage
test_broad_selections_wait_in_the_machine_wide_queue
test_queued_runs_default_to_900s_per_script_timeout_and_label_timeouts
test_offloaded_broad_selection_is_portable_and_json_runs_stay_local
test_family_selection
test_single_script_selection
test_changed_file_selection_is_conservative
test_task_marker_refuses_the_primary_checkout
test_changed_runner_surfaces_select_their_family
test_shell_line_ending_policy_selects_runner_contract
test_changed_remote_inheritance_selects_generation_contract
test_changed_dependency_selection_and_unmapped_failure
test_changed_cursor_overlay_mapping_is_narrow
test_changed_ci_select_selects_its_contract_tests
test_changed_bin_reference_selects_per_script_not_per_family
test_changed_uses_bounded_automatic_concurrency
test_windows_posix_mode_emulation_does_not_fail_parallel_runs
test_script_list_uses_bounded_automatic_concurrency
test_family_proofs_run_in_separate_concurrent_phases
test_empty_selection_emits_summary
test_docs_only_change_passes_with_one_line
test_changed_selection_runs_under_the_suite_bound
test_bounded_script_receives_int_by_default
test_changed_primary_check_runs_under_the_suite_bound
test_changed_failed_git_listing_stops_the_run
test_timing_markers_and_json
test_aggregate_exit_behavior
test_gate_skip_accounting
test_gate_skip_reason_is_recorded
test_a_run_that_ran_records_no_skip_reason
test_live_guards_expect_a_capability_skip_class
test_fail_on_gate_skip_token
test_exclude_family
test_tern_family_selection
test_list_scheduled_proven_isolated_uses_serial_weights
test_list_scheduled_non_lane_selections_use_serial_weights
test_portable_shard_union_and_coverage_guard
test_portable_parallel_lanes_stay_duration_balanced
test_portable_serial_shards_partition_the_serial_lane
test_portable_serial_hint_coverage_is_reported_and_bounded
test_portable_serial_packing_budget_boundary
test_portable_serial_lone_script_over_budget_is_reported
test_portable_serial_shard_lane_refusals
test_jobs_requires_proven_isolated
test_jobs_admits_a_concurrent_safe_family
test_unmapped_new_test_never_inherits_family_concurrency
test_changed_shared_fixture_selects_its_readers
test_changed_herdr_lab_helpers_select_owned_and_live_e2e
test_changed_t3_sources_select_their_readers
test_concurrent_runs_are_ordered_longest_first
test_per_script_timeout_bounds_a_hang
case "$(uname -s)" in
  MINGW*|MSYS*) pass "skip: POSIX process-group ownership is unavailable on native Windows" ;;
  *)
    test_a_script_that_signals_its_group_cannot_reach_the_caller
    test_a_contained_script_keeps_stdin_status_and_leftovers
    test_a_terminated_runner_takes_its_script_with_it
    test_a_terminated_runner_does_not_wait_forever_for_a_stubborn_script
    test_a_group_signal_before_watchdog_initialization_keeps_cleanup
    test_a_killed_runner_does_not_orphan_its_script
    ;;
esac
test_changed_bounds_and_long_script_allowlist
test_suite_bound_interrupts_a_hang_and_starts_nothing_after
test_max_wall_ms_is_a_result_not_advice
test_jobs_parallel_scheduler_and_failure_propagation
test_herdr_ci_family_run_has_a_step_timeout
test_aggregate_json
test_real_repo_coverage_guard_and_live_e2e_family
test_bash32_reexecs_to_bash5_candidate
