#!/usr/bin/env bash
# Behavior tests for bin/fm-delivery-tier.sh: the FULL / LIGHT / DIRECT tier a
# ship's final diff gets, the reasons it prints, the never-fall floor from
# --expected, and the bundle limits for stacked FULL slices. Each case builds a
# throwaway repository and classifies a real diff through the executable.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-delivery-tier)
TIER="$ROOT/bin/fm-delivery-tier.sh"
fm_git_identity

# new_repo <name>: a repo on main with one commit, checked out on branch work.
new_repo() {
  local dir="$TMP_ROOT/$1"
  fm_git_init_commit "$dir"
  git -C "$dir" checkout -qb work
  printf '%s\n' "$dir"
}

# put <repo> <path> <lines>: write <lines> numbered lines to <path>.
put() {
  mkdir -p "$(dirname "$1/$2")"
  seq 1 "$3" > "$1/$2"
}

commit() {
  git -C "$1" add -A
  git -C "$1" commit -qm "${2:-change}"
}

run_tier() {
  OUT=$(bash "$TIER" "$@" 2>&1) && RC=0 || RC=$?
}

test_docs_and_tests_only_are_direct_only_with_target_ci() {
  local repo
  repo=$(new_repo docs)
  put "$repo" docs/guide.md 500
  put "$repo" docs/auth-flow.md 20
  commit "$repo"
  run_tier -C "$repo" --target-ci yes main HEAD
  expect_code 0 "$RC" 'docs-only classify'
  assert_contains "$OUT" 'tier: DIRECT' 'docs-only diff is DIRECT'
  assert_contains "$OUT" 'reason: DIRECT: docs-only' 'docs-only reason printed'
  assert_contains "$OUT" 'production-lines: 0' 'docs lines are not production lines'
  run_tier -C "$repo" main HEAD
  assert_contains "$OUT" 'tier: LIGHT' 'docs-only without a CI-backed target falls to LIGHT'
  assert_contains "$OUT" 'not known to run CI' 'missing target CI is the stated reason'

  repo=$(new_repo tests)
  put "$repo" apps/web/src/list.component.spec.ts 300
  put "$repo" apps/web-e2e/src/list.cy.ts 200
  commit "$repo"
  run_tier -C "$repo" --target-ci yes main HEAD
  assert_contains "$OUT" 'tier: DIRECT' 'tests-only diff is DIRECT'
  assert_contains "$OUT" 'reason: DIRECT: tests-only' 'tests-only reason printed'
  pass 'docs-only and tests-only diffs are DIRECT only when the target runs CI'
}

test_small_and_medium_production_changes() {
  local repo
  repo=$(new_repo small)
  put "$repo" apps/web/src/list.component.ts 39
  commit "$repo"
  run_tier -C "$repo" --target-ci yes main HEAD
  assert_contains "$OUT" 'tier: DIRECT' 'under 40 production lines is DIRECT'
  assert_contains "$OUT" 'production-lines: 39' 'production lines counted'

  repo=$(new_repo shared)
  put "$repo" libs/shared/ui/src/button.ts 10
  commit "$repo"
  run_tier -C "$repo" --target-ci yes main HEAD
  assert_contains "$OUT" 'tier: LIGHT' 'a small shared-library change is LIGHT'
  assert_contains "$OUT" 'shared library or BFF path changed: libs/shared/ui/src/button.ts' 'shared path named'

  repo=$(new_repo bff)
  put "$repo" apps/carry-bff/src/letters.controller.ts 5
  commit "$repo"
  run_tier -C "$repo" --target-ci yes main HEAD
  assert_contains "$OUT" 'tier: LIGHT' 'a small BFF controller change is LIGHT'

  repo=$(new_repo medium)
  put "$repo" apps/web/src/list.component.ts 399
  put "$repo" apps/web/src/list.component.spec.ts 900
  commit "$repo"
  run_tier -C "$repo" --target-ci yes main HEAD
  assert_contains "$OUT" 'tier: LIGHT' '40 to 399 production lines are LIGHT'
  assert_contains "$OUT" 'production-lines: 399' 'test lines excluded from production lines'
  pass 'small production changes are DIRECT, shared or medium ones LIGHT'
}

test_full_rules_each_fire_with_a_reason() {
  local repo
  repo=$(new_repo size)
  put "$repo" apps/web/src/big.ts 400
  commit "$repo"
  run_tier -C "$repo" --target-ci yes main HEAD
  assert_contains "$OUT" 'tier: FULL' '400 production lines are FULL'
  assert_contains "$OUT" 'reason: FULL: 400 production lines (threshold 400)' 'size reason'

  repo=$(new_repo paths)
  put "$repo" libs/db/migrations/0042_add.ts 3
  put "$repo" sql/grants.sql 2
  put "$repo" apps/api/src/msal.config.ts 1
  put "$repo" package.json 1
  put "$repo" pnpm-lock.yaml 900
  put "$repo" infra/main.bicep 1
  put "$repo" azure-pipelines.yml 1
  commit "$repo"
  run_tier -C "$repo" --target-ci yes main HEAD
  assert_contains "$OUT" 'tier: FULL' 'risky paths are FULL'
  assert_contains "$OUT" 'reason: FULL: migration or SQL path: libs/db/migrations/0042_add.ts (+1 more)' 'migration reason'
  assert_contains "$OUT" 'reason: FULL: auth or security path: apps/api/src/msal.config.ts (+1 more)' 'auth reason'
  assert_contains "$OUT" 'reason: FULL: dependency file: package.json (+1 more)' 'deps reason'
  assert_contains "$OUT" 'reason: FULL: pipeline or infrastructure path: azure-pipelines.yml (+1 more)' 'infra reason'
  assert_contains "$OUT" 'production-lines: 9' 'the lockfile is not production lines'

  repo=$(new_repo deps-only)
  put "$repo" package.json 7
  commit "$repo"
  run_tier -C "$repo" --target-ci yes main HEAD
  assert_contains "$OUT" 'tier: FULL' 'a seven-line dependency change is FULL despite its size'
  pass 'every FULL rule fires with its own reason'
}

test_merge_commit_is_a_sync_pr() {
  local repo
  repo=$(new_repo sync)
  put "$repo" apps/web/src/a.ts 5
  commit "$repo"
  git -C "$repo" checkout -q main
  put "$repo" apps/web/src/b.ts 5
  commit "$repo" mainline
  git -C "$repo" checkout -q work
  git -C "$repo" merge -q --no-edit main
  run_tier -C "$repo" --target-ci yes main~1 HEAD
  assert_contains "$OUT" 'tier: FULL' 'a merge commit with production lines is FULL'
  assert_contains "$OUT" '(merge or sync PR)' 'sync reason'

  repo=$(new_repo sync-flag)
  put "$repo" apps/web/src/a.ts 5
  commit "$repo"
  run_tier -C "$repo" --target-ci yes --sync main HEAD
  assert_contains "$OUT" 'reason: FULL: merge or sync PR (--sync)' '--sync marks a sync PR'

  repo=$(new_repo sync-docs)
  put "$repo" docs/a.md 5
  commit "$repo"
  run_tier -C "$repo" --target-ci yes --sync main HEAD
  assert_contains "$OUT" 'tier: DIRECT' 'a sync with no production lines stays DIRECT'
  pass 'a merge or sync PR with production lines is FULL'
}

test_tier_never_falls_below_expected() {
  local repo
  repo=$(new_repo floor)
  put "$repo" docs/a.md 3
  commit "$repo"
  run_tier -C "$repo" --target-ci yes --expected light main HEAD
  assert_contains "$OUT" 'tier: LIGHT' 'expected LIGHT holds over a computed DIRECT'
  assert_contains "$OUT" 'computed: DIRECT' 'computed tier still reported'
  assert_contains "$OUT" 'rose: no' 'no rise'
  assert_contains "$OUT" 'a tier never falls after intake' 'floor reason'
  put "$repo" apps/web/src/a.ts 120
  commit "$repo"
  run_tier -C "$repo" --target-ci yes --expected direct main HEAD
  assert_contains "$OUT" 'tier: LIGHT' 'a larger diff moves DIRECT up'
  assert_contains "$OUT" 'rose: yes' 'rise reported'
  pass 'the tier only moves toward FULL after intake'
}

test_usage_errors_exit_two() {
  local repo
  repo=$(new_repo errors)
  run_tier -C "$repo" main work
  expect_code 2 "$RC" 'empty diff'
  assert_contains "$OUT" 'no changed paths' 'empty diff named'
  run_tier -C "$repo" --expected huge main work
  expect_code 2 "$RC" 'bad tier'
  run_tier -C "$repo" --target-ci maybe main work
  expect_code 2 "$RC" 'bad target-ci'
  run_tier -C "$repo" main nope
  expect_code 2 "$RC" 'unknown head'
  run_tier -C "$repo" main
  expect_code 2 "$RC" 'missing head'
  pass 'usage errors and empty diffs exit 2'
}

test_bundle_limits() {
  local repo s1 s2 s3 s4
  repo=$(new_repo bundle)
  put "$repo" libs/db/migrations/0001.ts 200; commit "$repo" s1; s1=$(git -C "$repo" rev-parse HEAD)
  put "$repo" libs/db/migrations/0002.ts 200; commit "$repo" s2; s2=$(git -C "$repo" rev-parse HEAD)
  run_tier -C "$repo" --target-ci yes --bundle "$s1,$s2" main HEAD
  assert_contains "$OUT" 'bundle-limits: slices<=3 changed-lines<=1500' 'limits reported'
  assert_contains "$OUT" 'bundle-slice: 2 ' 'each slice reported'
  assert_contains "$OUT" 'bundle: allowed' 'two FULL slices within limits bundle'

  put "$repo" libs/db/migrations/0003.ts 200; commit "$repo" s3; s3=$(git -C "$repo" rev-parse HEAD)
  put "$repo" libs/db/migrations/0004.ts 200; commit "$repo" s4; s4=$(git -C "$repo" rev-parse HEAD)
  run_tier -C "$repo" --target-ci yes --bundle "$s1,$s2,$s3,$s4" main HEAD
  assert_contains "$OUT" 'bundle: refused' 'four slices refused'
  assert_contains "$OUT" 'bundle-reason: 4 slices exceed the limit of 3' 'slice limit named'

  repo=$(new_repo bundle-lines)
  put "$repo" apps/web/src/a.ts 900; commit "$repo" s1; s1=$(git -C "$repo" rev-parse HEAD)
  put "$repo" apps/web/src/b.ts 700; commit "$repo" s2; s2=$(git -C "$repo" rev-parse HEAD)
  run_tier -C "$repo" --target-ci yes --bundle "$s1,$s2" main HEAD
  assert_contains "$OUT" 'bundle: refused' 'over 1500 lines refused'
  assert_contains "$OUT" '1600 combined changed lines exceed the limit of 1500' 'line limit named'

  repo=$(new_repo bundle-tests)
  put "$repo" libs/db/migrations/0001.ts 100
  put "$repo" libs/db/migrations/0001.spec.ts 1450
  commit "$repo" s1; s1=$(git -C "$repo" rev-parse HEAD)
  run_tier -C "$repo" --target-ci yes --bundle "$s1" main HEAD
  assert_contains "$OUT" 'changed-lines: 1550' 'test lines count as changed lines'
  assert_contains "$OUT" 'bundle: refused' 'the bundle limit counts every changed line, not only production lines'

  repo=$(new_repo bundle-light)
  put "$repo" libs/db/migrations/0001.ts 10; commit "$repo" s1; s1=$(git -C "$repo" rev-parse HEAD)
  put "$repo" apps/web/src/a.ts 100; commit "$repo" s2; s2=$(git -C "$repo" rev-parse HEAD)
  run_tier -C "$repo" --target-ci yes --bundle "$s1,$s2" main HEAD
  assert_contains "$OUT" 'tier: FULL' 'the combined diff is FULL'
  assert_contains "$OUT" 'bundle: refused' 'a LIGHT slice is not bundled'
  assert_contains "$OUT" 'slice 2 is LIGHT on its own; only work that is FULL anyway may be bundled' 'non-FULL slice named'
  pass 'bundles are limited to 3 FULL slices and 1500 changed lines'
}

test_rename_is_classified_on_both_paths() {
  local repo
  repo=$(new_repo rename)
  put "$repo" libs/db/migrations/0001.ts 50
  commit "$repo" base
  git -C "$repo" branch -f main HEAD
  mkdir -p "$repo/apps/web/src"
  git -C "$repo" mv libs/db/migrations/0001.ts apps/web/src/moved.ts
  commit "$repo" move
  run_tier -C "$repo" --target-ci yes main HEAD
  assert_contains "$OUT" 'tier: FULL' 'moving a file out of migrations is FULL'
  assert_contains "$OUT" 'production-lines: 0' 'a pure rename has no changed lines'
  pass 'a rename is classified on both its old and new path'
}

fm_test_run \
  test_docs_and_tests_only_are_direct_only_with_target_ci \
  test_small_and_medium_production_changes \
  test_full_rules_each_fire_with_a_reason \
  test_merge_commit_is_a_sync_pr \
  test_tier_never_falls_below_expected \
  test_usage_errors_exit_two \
  test_bundle_limits \
  test_rename_is_classified_on_both_paths
