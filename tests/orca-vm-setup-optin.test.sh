#!/usr/bin/env bash
# Behavior tests for scripts/setup.sh, which orca.yaml runs in every workspace.
# Without the recipe-only ORCA_VM_SETUP=1 opt-in it must exit 0 without calling
# any package manager or installer, even on Linux.
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SETUP="$ROOT/scripts/setup.sh"
failures=0

fail() { printf 'not ok - %s\n' "$1"; failures=$((failures + 1)); }
pass() { printf 'ok - %s\n' "$1"; }

STUBS="$(mktemp -d)"
trap 'rm -rf "$STUBS"' EXIT
CALLS="$STUBS/calls.log"
: > "$CALLS"
for tool in sudo apt-get dpkg-query curl node claude orca orca-ide gh; do
  printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit 0\n' "$tool" "$CALLS" > "$STUBS/$tool"
  chmod +x "$STUBS/$tool"
done
printf '#!/bin/sh\necho Linux\n' > "$STUBS/uname"
printf '#!/bin/sh\necho "Filesystem 1024-blocks Used Available Capacity Mounted"\necho "/dev/x 100 99 1 99 /"\n' > "$STUBS/df"
chmod +x "$STUBS/uname" "$STUBS/df"

run_setup() {
  env -u ORCA_VM_SETUP PATH="$STUBS:/usr/bin:/bin" HOME="$STUBS" "$@" bash "$SETUP" "$ROOT"
}

for optin in unset '' 0 true; do
  : > "$CALLS"
  status=0
  if [ "$optin" = unset ]; then
    err="$(run_setup 2>&1 >/dev/null)" || status=$?
  else
    err="$(run_setup ORCA_VM_SETUP="$optin" 2>&1 >/dev/null)" || status=$?
  fi
  if [ "$status" -eq 0 ]; then pass "ORCA_VM_SETUP=$optin exits 0"; else fail "ORCA_VM_SETUP=$optin exited $status"; fi
  if [ ! -s "$CALLS" ]; then pass "ORCA_VM_SETUP=$optin calls no installer"; else fail "ORCA_VM_SETUP=$optin called: $(tr '\n' ';' < "$CALLS")"; fi
  case "$err" in *skipping*) pass "ORCA_VM_SETUP=$optin explains the skip" ;; *) fail "ORCA_VM_SETUP=$optin gave no skip message" ;; esac
done

: > "$CALLS"
status=0
err="$(run_setup ORCA_VM_SETUP=1 2>&1 >/dev/null)" || status=$?
case "$err" in
  *'At least 4 GiB free'*) pass 'ORCA_VM_SETUP=1 proceeds to provisioning checks' ;;
  *) fail "ORCA_VM_SETUP=1 did not reach provisioning (status $status): $err" ;;
esac
if [ ! -s "$CALLS" ]; then pass 'low-disk refusal happens before any installer'; else fail "low disk still called: $(tr '\n' ';' < "$CALLS")"; fi

[ "$failures" -eq 0 ] || { printf '%s failure(s)\n' "$failures"; exit 1; }
