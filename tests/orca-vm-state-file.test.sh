#!/usr/bin/env bash
# Behavior tests for where the Orca Multipass recipe keeps its mutable template
# state: a per-user file under XDG_STATE_HOME (or ~/.local/state), created on
# first use, never inside the checkout, with ORCA_MULTIPASS_STATE_FILE as the
# override every lifecycle step honours.
# shellcheck disable=SC2016 # Snippets are single-quoted so the lib subshell expands them.
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
LIB="$ROOT/scripts/orca-vm/multipass-lib.sh"
failures=0

fail() { printf 'not ok - %s\n' "$1"; failures=$((failures + 1)); }
pass() { printf 'ok - %s\n' "$1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/multipass"
chmod +x "$TMP/bin/multipass"

# Runs the lib as a lifecycle step would: host check, then the given commands.
in_lib() {
  env -u ORCA_MULTIPASS_STATE_FILE -u XDG_STATE_HOME -u ORCA_MULTIPASS_BASE_NAME \
    PATH="$TMP/bin:$PATH" "$@" bash -c '
      . "$1"; shift
      orca_vm_require_host
      eval "$*"
    ' _ "$LIB" "${CMD:?}"
}

CMD='printf "%s" "$ORCA_VM_STATE_FILE"'
path="$(in_lib HOME="$TMP/home")"
expected="$TMP/home/.local/state/firstmate/orca-vm/multipass-state.json"
if [ "$path" = "$expected" ]; then pass 'default state path is under ~/.local/state'; else fail "default state path was $path"; fi
if [ -f "$expected" ] && [ "$(node -e 'process.stdout.write(JSON.stringify(require(process.argv[1])))' "$expected")" = '{}' ]; then
  pass 'state file is created empty on first use'
else
  fail 'state file was not created as {}'
fi

path="$(in_lib HOME="$TMP/home" XDG_STATE_HOME="$TMP/xdg")"
if [ "$path" = "$TMP/xdg/firstmate/orca-vm/multipass-state.json" ] && [ -f "$path" ]; then pass 'XDG_STATE_HOME is honoured'; else fail "XDG state path was $path"; fi

CMD='orca_vm_value ORCA_MULTIPASS_BASE_NAME baseName orca-firstmate-base'
value="$(in_lib HOME="$TMP/fresh")"
if [ "$value" = orca-firstmate-base ]; then pass 'empty state falls back to code defaults'; else fail "default baseName was $value"; fi

override="$TMP/override/state.json"
mkdir -p "$TMP/override"
CMD='orca_vm_update_state snapshotId tmpl-auth authSourceSnapshotId tmpl-base; orca_vm_json_value snapshotId'
value="$(in_lib HOME="$TMP/home" ORCA_MULTIPASS_STATE_FILE="$override")"
if [ "$value" = tmpl-auth ]; then pass 'override file round-trips template state'; else fail "override round-trip gave $value"; fi
CMD='orca_vm_json_value snapshotId'
value="$(in_lib HOME="$TMP/home")"
if [ -z "$value" ]; then pass 'override writes do not touch the per-user file'; else fail "per-user file saw $value"; fi

if [ ! -e "$ROOT/scripts/orca-vm/multipass-state.json" ]; then pass 'no mutable state file inside the checkout'; else fail 'checkout still ships multipass-state.json'; fi

[ "$failures" -eq 0 ] || { printf '%s failure(s)\n' "$failures"; exit 1; }
