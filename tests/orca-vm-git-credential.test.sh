#!/usr/bin/env bash
# Behavior tests for the Orca VM Git credential scope. The helper must hand the
# token to git only for https://github.com, and the recipe must refuse any clone
# or fetch URL that is not plain GitHub HTTPS before a credential is offered.
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
HELPER="$ROOT/scripts/orca-vm/git-credential-github.sh"
TOKEN='orca-test-token-not-real'
failures=0

fail() { printf 'not ok - %s\n' "$1"; failures=$((failures + 1)); }
pass() { printf 'ok - %s\n' "$1"; }

helper_get() {
  printf 'protocol=%s\nhost=%s\n\n' "$1" "$2" | GH_TOKEN="$TOKEN" sh "$HELPER" get
}

out="$(helper_get https github.com)"
expected="$(printf 'username=x-access-token\npassword=%s' "$TOKEN")"
if [ "$out" = "$expected" ]; then pass 'helper answers https github.com'; else fail 'helper answers https github.com'; fi

for request in 'https gitlab.com' 'https github.com.evil.example' 'https evilgithub.com' 'http github.com' 'https api.github.com'; do
  # shellcheck disable=SC2086
  out="$(helper_get $request)"
  if [ -z "$out" ]; then pass "helper silent for $request"; else fail "helper leaked token for $request"; fi
done

out="$(printf 'protocol=https\nhost=github.com\n\n' | GH_TOKEN="$TOKEN" sh "$HELPER" store)"
if [ -z "$out" ]; then pass 'helper ignores store'; else fail 'helper answered store'; fi

out="$(printf 'protocol=https\nhost=github.com\n\n' | env -u GH_TOKEN sh "$HELPER" get)"
if [ -z "$out" ]; then pass 'helper silent without GH_TOKEN'; else fail 'helper answered without GH_TOKEN'; fi

# Real git consumer: the helper configured the way the recipe configures it.
GIT_HOME="$(mktemp -d)"
trap 'rm -rf "$GIT_HOME"' EXIT
git_fill() {
  printf 'protocol=https\nhost=%s\n\n' "$1" |
    HOME="$GIT_HOME" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 GH_TOKEN="$TOKEN" \
      git -c credential.helper= -c "credential.https://github.com.helper=$HELPER" credential fill 2>/dev/null
}
out="$(git_fill github.com || true)"
case "$out" in *"password=$TOKEN"*) pass 'git credential fill gets token for github.com' ;; *) fail 'git credential fill missing token for github.com' ;; esac
for host in gitlab.com github.com.evil.example; do
  out="$(git_fill "$host" || true)"
  case "$out" in *"$TOKEN"*) fail "git credential fill leaked token to $host" ;; *) pass "git credential fill gives $host nothing" ;; esac
done

# URL gate used before every clone and fetch.
check_url() {
  (
    # shellcheck source=scripts/orca-vm/multipass-lib.sh
    . "$ROOT/scripts/orca-vm/multipass-lib.sh"
    orca_vm_require_github_url "$1"
  ) >/dev/null 2>&1
}
if check_url https://github.com/Lakescape/firstmate.git; then pass 'GitHub HTTPS URL accepted'; else fail 'GitHub HTTPS URL rejected'; fi
for url in https://github.com.evil.example/x.git https://user@github.com/x.git http://github.com/x.git git@github.com:x/y.git https://gitlab.com/x.git https://github.com/ ''; do
  if check_url "$url"; then fail "URL accepted: $url"; else pass "URL refused: $url"; fi
done

[ "$failures" -eq 0 ] || { printf '%s failure(s)\n' "$failures"; exit 1; }
