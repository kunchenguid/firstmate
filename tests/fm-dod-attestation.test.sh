#!/usr/bin/env bash
# Offline contract tests for bin/fm-dod-lib.sh's no-mistakes readiness guard.
#
# The guard decides one thing: whether the live pull request body's pipeline
# attestation names the live pull request head. Every case here is decided from
# those two strings with fixtures, so the suite needs no network, no curl and no
# interpreter - the properties that let this guard run on the readiness and merge
# path without a transient outage refusing a sound pull request.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=bin/fm-pr-lib.sh disable=SC1091
. "$ROOT/bin/fm-pr-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh disable=SC1091
. "$ROOT/bin/fm-dod-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-dod-attestation)
HEAD=2222222222222222222222222222222222222222
STALE=1111111111111111111111111111111111111111
HEAD256=2222222222222222222222222222222222222222222222222222222222222222
SIGNATURE='Updates from [git push no-mistakes](https://github.com/kunchenguid/no-mistakes)'
STEPS='[{"step":"review","status":"completed"},{"step":"test","status":"completed"},{"step":"document","status":"completed"}]'

attestation_body() {  # <head-sha>
  printf '%s\n\n<!-- no-mistakes-pipeline-attestation:v1 {"head_sha":"%s","steps":%s} -->\n' \
    "$SIGNATURE" "$1" "$STEPS"
}

# Run the guard and print "<rc>|<outcome>|<detail>".
run_guard() {  # <head> <body>
  local head=$1 body=$2 rc=0
  fm_dod_nm_attestation_binds "$head" "$body" >/dev/null 2>&1 || rc=$?
  printf '%s|%s|%s\n' "$rc" "$FM_DOD_NM_ATTESTATION" "$FM_DOD_NM_ATTESTATION_DETAIL"
}

expect_outcome() {  # <expected-outcome> <result> <message>
  local want=$1 result=$2 message=$3
  case "$result" in
    *\|"$want"\|*) ;;
    *) fail "$message (got: $result)" ;;
  esac
}

test_a_record_at_the_live_head_is_bound() {
  local result
  result=$(run_guard "$HEAD" "$(attestation_body "$HEAD")")
  expect_outcome bound "$result" "a body stamped at the live head was not bound"
  case "$result" in
    0\|bound\|*) ;;
    *) fail "a bound record must report return 0 (got: $result)" ;;
  esac
  pass "a pipeline record naming the live head is bound"
}

test_a_record_at_a_sha256_head_is_bound() {
  local result
  result=$(run_guard "$HEAD256" "$(attestation_body "$HEAD256")")
  expect_outcome bound "$result" "a SHA-256 body stamped at the live head was not bound"
  pass "a pipeline record naming a 64-digit live head is bound"
}

test_a_record_stamped_for_an_earlier_head_is_refused() {
  local result
  result=$(run_guard "$HEAD" "$(attestation_body "$STALE")")
  expect_outcome refused "$result" "a body stamped for another head was not refused"
  case "$result" in
    1\|refused\|*) ;;
    *) fail "a refused record must report return 1 (got: $result)" ;;
  esac
  assert_contains "$result" "$STALE" \
    "the refusal did not name the commit the attestation binds"
  assert_contains "$result" "$HEAD" \
    "the refusal did not name the head the pull request holds"
  pass "a pipeline record stamped for an earlier head is refused and names both commits"
}

test_no_attestation_is_unverified() {
  local result
  result=$(run_guard "$HEAD" "$SIGNATURE")
  expect_outcome unverified "$result" "a body with no attestation did not read as unverified"
  case "$result" in
    2\|unverified\|*) ;;
    *) fail "an unverified record must report return 2 (got: $result)" ;;
  esac
  # An absence test removes the field first, then asserts it is absent: this
  # body holds a bare head_sha with no pipeline marker, which must still be
  # unverified rather than silently read as an attestation.
  result=$(run_guard "$HEAD" "head_sha: $HEAD")
  expect_outcome unverified "$result" "a bare head_sha without the attestation marker was trusted"
  pass "a body with no pipeline attestation is unverified, marker or not"
}

test_an_attestation_without_a_readable_head_is_unverified() {
  local result
  result=$(run_guard "$HEAD" "$SIGNATURE
<!-- no-mistakes-pipeline-attestation:v1 {\"steps\":$STEPS} -->")
  expect_outcome unverified "$result" "an attestation naming no head did not read as unverified"
  pass "an attestation that names no head is unverified"
}

test_a_missing_body_or_head_is_unverified() {
  local result
  result=$(run_guard "$HEAD" "")
  expect_outcome unverified "$result" "a body that could not be read did not read as unverified"
  result=$(run_guard "" "$(attestation_body "$HEAD")")
  expect_outcome unverified "$result" "a head that could not be read did not read as unverified"
  result=$(run_guard "not-a-commit" "$(attestation_body "$HEAD")")
  expect_outcome unverified "$result" "a malformed head did not read as unverified"
  pass "a missing or malformed body or head reads as unverified"
}

# The forge's own verifier reads head_sha only inside the attestation comment,
# so prose quoting a head must never decide this view: a body that mentions the
# live head before a stale record is exactly the reads-green-but-cannot-pass
# case this guard exists to close.
test_prose_quoting_a_head_never_decides_the_binding() {
  local result
  result=$(run_guard "$HEAD" "The pipeline validated $HEAD before the merge.

$(attestation_body "$STALE")")
  expect_outcome refused "$result" "prose quoting the live head overrode the record's own head"
  assert_contains "$result" "$STALE" "the refusal did not name the commit the record binds"
  pass "a head quoted in prose before the record decides nothing"
}

test_the_first_attestation_comment_decides() {
  local result first_stale first_live
  first_stale=$(attestation_body "$STALE")
  first_live=$(attestation_body "$HEAD")
  result=$(run_guard "$HEAD" "$first_live
$first_stale")
  expect_outcome bound "$result" "the first of two records did not decide the binding"
  result=$(run_guard "$HEAD" "$first_stale
$first_live")
  expect_outcome refused "$result" "a later record naming the live head overrode the first"
  pass "the first attestation comment decides, as the forge's verifier does"
}

test_a_bare_head_outside_the_record_never_binds() {
  local result
  result=$(run_guard "$HEAD" "head_sha: $HEAD

$(attestation_body "$STALE")")
  expect_outcome refused "$result" "a bare head_sha equal to the live head bound the body"
  # Text after the comment closed is outside the slice the verifier reads, so a
  # hand-pushed fix quoting its own head_sha cannot override the record - and a
  # second record on the same line cannot either.
  # The slice starts at the marker, not at the start of its line, so a head
  # quoted before the marker on that same line is outside it too.
  result=$(run_guard "$HEAD" "See \"head_sha\":\"$HEAD\" <!-- no-mistakes-pipeline-attestation:v1 {\"head_sha\":\"$STALE\",\"steps\":[]} -->")
  expect_outcome refused "$result" "a head quoted before the marker on its line decided the binding"
  result=$(run_guard "$HEAD" "<!-- no-mistakes-pipeline-attestation:v1 {\"head_sha\":\"$STALE\"} --> hand-pushed fix \"head_sha\":\"$HEAD\"")
  expect_outcome refused "$result" "text after the record's close was read as its head"
  result=$(run_guard "$HEAD" "<!-- no-mistakes-pipeline-attestation:v1 {\"head_sha\":\"$STALE\"} --> <!-- no-mistakes-pipeline-attestation:v1 {\"head_sha\":\"$HEAD\"} -->")
  expect_outcome refused "$result" "a second record on the same line overrode the first"
  # An unterminated comment is not a record the verifier could read either.
  result=$(run_guard "$HEAD" "<!-- no-mistakes-pipeline-attestation:v1 {\"head_sha\":\"$HEAD\"")
  expect_outcome unverified "$result" "an unterminated record was trusted"
  # A terminator before the marker on its line is outside the verifier's slice,
  # so it cannot close the record the marker starts.
  result=$(run_guard "$HEAD" "<!-- note --> <!-- no-mistakes-pipeline-attestation:v1 {\"head_sha\":\"$HEAD\"")
  expect_outcome unverified "$result" "a terminator before the marker closed the record"
  pass "a bare head outside the record never binds, and an unterminated record is unverified"
}

test_the_attested_head_is_exposed_for_callers() {
  local body head
  body=$(attestation_body "$STALE")
  head=$(fm_dod_nm_attestation_head "$body")
  assert_equals "$STALE" "$head" "the attestation parser did not return the head the body names"
  assert_equals "" "$(fm_dod_nm_attestation_head "$SIGNATURE")" \
    "the attestation parser invented a head for a body with no attestation"
  fm_dod_nm_attestation_binds "$HEAD" "$body" >/dev/null 2>&1 || :
  assert_equals "$STALE" "$FM_DOD_NM_ATTESTATION_HEAD" \
    "the guard did not publish the attested head for its caller"
  pass "the guard publishes the attested head and the parser returns only a marker-bearing head"
}

test_guard_never_reports_a_second_outcome() {
  local result outcome
  for result in \
    "$(run_guard "$HEAD" "$(attestation_body "$HEAD")")" \
    "$(run_guard "$HEAD" "$(attestation_body "$STALE")")" \
    "$(run_guard "$HEAD" "")"; do
    outcome=${result#*|}
    outcome=${outcome%%|*}
    case "$outcome" in
      bound|refused|unverified) ;;
      *) fail "the guard reported an outcome outside its closed set: $result" ;;
    esac
  done
  pass "the guard always reports exactly one of bound, refused, or unverified"
}

test_the_guard_needs_no_network_or_interpreter() {
  local restricted result
  # One directory holding only the tools the guard itself may use: no curl, no
  # python, no network client of any kind.
  mkdir -p "$TMP_ROOT/bin-offline"
  ln -sf "$(command -v bash)" "$TMP_ROOT/bin-offline/bash"
  ln -sf "$(command -v sed)" "$TMP_ROOT/bin-offline/sed"
  ln -sf "$(command -v grep)" "$TMP_ROOT/bin-offline/grep"
  ln -sf "$(command -v head)" "$TMP_ROOT/bin-offline/head"
  restricted=$TMP_ROOT/bin-offline
  # shellcheck disable=SC2016  # The inner script expands in the restricted shell.
  result=$(PATH="$restricted" "$restricted/bash" -c '
    . "$1"
    rc=0
    fm_dod_nm_attestation_binds "$2" "$3" >/dev/null 2>&1 || rc=$?
    printf "%s|%s|\n" "$rc" "$FM_DOD_NM_ATTESTATION"
  ' _ "$ROOT/bin/fm-dod-lib.sh" "$HEAD" "$(attestation_body "$HEAD")")
  expect_outcome bound "$result" "the guard needed a tool outside plain shell text handling"
  pass "the guard decides bound, refused and unverified with no network and no interpreter"
}

fm_test_run \
  test_a_record_at_the_live_head_is_bound \
  test_a_record_at_a_sha256_head_is_bound \
  test_a_record_stamped_for_an_earlier_head_is_refused \
  test_no_attestation_is_unverified \
  test_an_attestation_without_a_readable_head_is_unverified \
  test_a_missing_body_or_head_is_unverified \
  test_prose_quoting_a_head_never_decides_the_binding \
  test_the_first_attestation_comment_decides \
  test_a_bare_head_outside_the_record_never_binds \
  test_the_attested_head_is_exposed_for_callers \
  test_guard_never_reports_a_second_outcome \
  test_the_guard_needs_no_network_or_interpreter
