#!/usr/bin/env bash
# GraphQL reads that pass a repository or owner name to `gh api graphql` must
# send it as a string. `gh api -F` types a numeric-looking value as a JSON
# number, so a repository named 2026 fails GitHub's String! variable check.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-gh-graphql-string-vars)
mkdir -p "$TMP_ROOT/bin"

# A gh stand-in that applies GitHub's rule: a -F value that looks like an
# integer is a JSON number, and a String! owner or repo variable refuses it.
cat > "$TMP_ROOT/bin/gh" <<'STUB'
#!/usr/bin/env bash
[[ ${1-} == api && ${2-} == graphql ]] || exit 1
shift 2
owner=0 repo=0 number=0
while [ "$#" -ge 2 ]; do
  case "$1:$2" in
    -f:owner=2026) owner=$((owner + 1)) ;;
    -f:repo=2026) repo=$((repo + 1)) ;;
    -F:number=7) number=$((number + 1)) ;;
    -f:query=* | --jq:*) ;;
    *) exit 1 ;;
  esac
  shift 2
done
[[ $# == 0 && $owner == 1 && $repo == 1 && $number == 1 ]] || exit 1
printf 'state=OPEN\nmerged=false\n'
STUB
chmod +x "$TMP_ROOT/bin/gh"

test_the_pr_record_read_sends_a_numeric_repository_name_as_a_string() {
  (
    export PATH="$TMP_ROOT/bin:$PATH"
    # shellcheck source=bin/fm-pr-lib.sh
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_github_read_record_with_gh github.com 2026 2026 7 \
      || fail "the record read did not send string owner/repo and integer PR number"
    [ "$FM_PR_RECORD_STATE" = OPEN ] || fail "expected PR state OPEN, got $FM_PR_RECORD_STATE"
    [ "$FM_PR_RECORD_MERGED" = false ] || fail "expected PR merged=false, got $FM_PR_RECORD_MERGED"
    pass "the PR record read sends a numeric repository name as a string"
  ) || exit 1
}

fm_test_run test_the_pr_record_read_sends_a_numeric_repository_name_as_a_string
