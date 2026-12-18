#!/usr/bin/env bash
# CI must install Pi and tasks-axi from the committed lockfile.
# Origin: kunchenguid/firstmate#9201. An unpinned npm install -g resolved a
# transitive that was not on the registry yet and failed the job.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

INSTALLER="$ROOT/bin/fm-install-ci-npm.sh"
LOCKFILE="$ROOT/.github/ci-npm/package-lock.json"

write_stub_npm() {
  local fakebin=$1
  cat > "$fakebin/npm" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${NPM_ARGV:?}"
if [ "${NPM_RC:-0}" -ne 0 ]; then
  exit "$NPM_RC"
fi
exit 0
SH
  chmod +x "$fakebin/npm"
}

test_installer_runs_npm_ci_on_the_committed_lockfile() {
  local tmp fakebin dest argv rc
  tmp=$(fm_test_tmproot fm-ci-npm-ci)
  fakebin=$(fm_fakebin "$tmp")
  dest="$tmp/prefix"
  argv="$tmp/npm-argv"
  : >"$argv"
  write_stub_npm "$fakebin"
  rc=0
  PATH="$fakebin:$PATH" NPM_ARGV="$argv" "$INSTALLER" "$dest" >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "installer exited $rc"$'\n'"$(cat "$tmp/err")"
  grep -q '^ci --prefix ' "$argv" || fail "installer did not run npm ci --prefix"$'\n'"$(cat "$argv")"
  grep -q 'install -g' "$argv" && fail "installer ran an unpinned global install"$'\n'"$(cat "$argv")"
  cmp -s "$LOCKFILE" "$dest/package-lock.json" \
    || fail "installer did not give npm ci the committed lockfile"
  cmp -s "$ROOT/.github/ci-npm/package.json" "$dest/package.json" \
    || fail "installer did not give npm ci the committed package.json"
  pass "installer runs npm ci on the committed lockfile"
}

test_installer_fails_when_npm_ci_fails() {
  local tmp fakebin dest rc
  tmp=$(fm_test_tmproot fm-ci-npm-fail)
  fakebin=$(fm_fakebin "$tmp")
  dest="$tmp/prefix"
  write_stub_npm "$fakebin"
  rc=0
  PATH="$fakebin:$PATH" NPM_ARGV="$tmp/npm-argv" NPM_RC=1 \
    "$INSTALLER" "$dest" >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -ne 0 ] || fail "installer reported success after npm ci failed"
  pass "installer fails when npm ci fails"
}

test_copy_without_lockfile_fails() {
  local tmp rc
  tmp=$(fm_test_tmproot fm-ci-npm-nolock)
  mkdir -p "$tmp/bin" "$tmp/.github/ci-npm"
  cp "$INSTALLER" "$tmp/bin/fm-install-ci-npm.sh"
  chmod +x "$tmp/bin/fm-install-ci-npm.sh"
  cp "$ROOT/.github/ci-npm/package.json" "$tmp/.github/ci-npm/package.json"
  rc=0
  "$tmp/bin/fm-install-ci-npm.sh" "$tmp/prefix" >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 1 ] || fail "missing lockfile expected exit 1, got $rc"$'\n'"$(cat "$tmp/err")"
  grep -q 'package-lock.json' "$tmp/err" \
    || fail "missing lockfile did not name package-lock.json"$'\n'"$(cat "$tmp/err")"
  pass "installer refuses to run without the committed lockfile"
}

fm_test_run \
  test_installer_runs_npm_ci_on_the_committed_lockfile \
  test_installer_fails_when_npm_ci_fails \
  test_copy_without_lockfile_fails
