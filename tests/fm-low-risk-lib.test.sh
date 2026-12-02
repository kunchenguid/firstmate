#!/usr/bin/env bash
# Tests for bin/fm-low-risk-lib.sh: a pull request is low-risk only when one
# opted-in class covers every changed path, and any doubt is not low-risk.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-low-risk-lib.sh
. "$ROOT/bin/fm-low-risk-lib.sh"

# <expected class or "-"> <files-json> [changed_files] -- <classes>...
expect_class() {
  local want=$1 files=$2 count got
  shift 2
  count=$(printf '%s' "$files" | jq 'length')
  if [ "${1:-}" != -- ]; then count=$1; shift; fi
  shift
  got=$(fm_low_risk_classify "{\"changed_files\":$count,\"files\":$files}" "$@" 2>/dev/null) || got=-
  [ "$got" = "$want" ] || fail "expected '$want' for $files with classes $*, got '$got'"
}

expect_class test-only '[{"filename":"tests/fm-x.test.sh","status":"modified"},{"filename":"pkg/a_test.go","status":"added"},{"filename":"app/spec/models/user_spec.rb","status":"removed"}]' -- test-only
expect_class - '[{"filename":"bin/fm-x.sh","status":"modified"}]' -- test-only docs-only check-only
expect_class - '[{"filename":".github/workflows/tests/ci.yml","status":"modified"}]' -- test-only
expect_class - '[{"filename":".buildkite/tests/pipeline.sh","status":"modified"}]' -- test-only
expect_class - '[{"filename":".gitlab/ci/tests/setup.sh","status":"modified"}]' -- test-only
expect_class - '[{"filename":".husky/test/pre-push.sh","status":"modified"}]' -- test-only
expect_class - '[{"filename":"api/spec/openapi.yaml","status":"modified"}]' -- test-only
expect_class - '[{"filename":"specs/protocol.json","status":"added"}]' -- test-only
expect_class - '[{"filename":"api/openapi.spec.yaml","status":"modified"}]' -- test-only
expect_class - '[{"filename":"spec/openapi.spec.json","status":"modified"}]' -- test-only
expect_class - '[{"filename":"schemas/user.spec.json","status":"modified"}]' -- test-only
expect_class - '[{"filename":"spec/support/helpers.rb","status":"modified"}]' -- test-only
expect_class test-only '[{"filename":"src/__tests__/a.tsx","status":"added"},{"filename":"test/helpers.sh","status":"modified"},{"filename":"web/specs/b.spec.ts","status":"added"}]' -- test-only
expect_class - '[{"filename":"test/deploy/fixture.yaml","status":"modified"}]' -- test-only
expect_class - '[{"filename":"tests/Makefile","status":"modified"}]' -- test-only
expect_class check-only '[{"filename":".shellcheckrc","status":"modified"},{"filename":"web/.eslintrc.json","status":"added"}]' -- check-only
expect_class - '[{"filename":"eslint.config.js","status":"modified"}]' -- check-only
expect_class - '[{"filename":".pylintrc","status":"modified"}]' -- check-only
expect_class - '[{"filename":".rubocop.yml","status":"modified"}]' -- check-only
expect_class - '[{"filename":".rubocop_todo.yml","status":"modified"}]' -- check-only
expect_class docs-only '[{"filename":"docs/a.md","status":"modified"}]' -- test-only docs-only
expect_class - '[{"filename":"docs/intro.mdx","status":"modified"}]' -- docs-only
expect_class - '[{"filename":".agents/skills/x/notes.md","status":"modified"}]' -- docs-only
expect_class - '[{"filename":"skills/x/README.md","status":"modified"}]' -- docs-only
expect_class - '[{"filename":".greptile/rules.md","status":"modified"}]' -- docs-only
expect_class - '[{"filename":"GROK_BOT.md","status":"modified"}]' -- docs-only
expect_class - '[{"filename":"docs/GROK_BOT.md","status":"modified"}]' -- docs-only
expect_class - '[{"filename":"pkg/.cursor/rules/x.md","status":"modified"}]' -- docs-only
expect_class - '[{"filename":".github/PULL_REQUEST_TEMPLATE.md","status":"modified"}]' -- docs-only
expect_class - '[{"filename":"docs/new.md","status":"renamed","previous_filename":"bin/old.sh"}]' -- docs-only
expect_class - '[{"filename":"docs/a.md","status":"copied","previous_filename":"docs/b.md"}]' -- docs-only
expect_class - '[{"filename":"docs/a.md","status":"modified"}]' 2 -- docs-only
expect_class - '[]' -- docs-only
expect_class - '[{"filename":"docs/a.md","status":"modified"}]' --
pass "fm-low-risk-lib classifies only a diff wholly inside one class and refuses any doubt"
