#!/usr/bin/env bash
# Shared host-side helpers for the multipass-ubuntu-lts Orca recipe.
#
# Every recipe step keeps stdout for its single result JSON object. Progress and
# errors go to stderr. Remote snippets are single-quoted on purpose: they run in
# the VM, not on the desktop.
# shellcheck disable=SC2016

set -euo pipefail

ORCA_VM_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ORCA_VM_STATE_FILE="${ORCA_MULTIPASS_STATE_FILE:-$ORCA_VM_LIB_DIR/multipass-state.json}"
ORCA_VM_ASKPASS="$ORCA_VM_LIB_DIR/git-askpass.sh"

orca_vm_require_host() {
  if ! command -v multipass >/dev/null 2>&1; then
    case "$(uname -s)" in
      Darwin) hint='brew install --cask multipass' ;;
      *) hint='sudo snap install multipass' ;;
    esac
    printf 'multipass is required on the host; install it with: %s\n' "$hint" >&2
    exit 127
  fi
  command -v node >/dev/null 2>&1 || {
    printf 'node is required on the host to read and write the recipe state file.\n' >&2
    exit 127
  }
  [ -r "$ORCA_VM_STATE_FILE" ] || {
    printf 'Recipe state file is missing or unreadable: %s\n' "$ORCA_VM_STATE_FILE" >&2
    exit 1
  }
}

orca_vm_json_value() {
  node -e '
    const fs = require("fs");
    const value = JSON.parse(fs.readFileSync(0, "utf8"))[process.argv[1]];
    if (value !== undefined && value !== null) process.stdout.write(String(value));
  ' "$1" < "$ORCA_VM_STATE_FILE"
}

orca_vm_value() {
  local env_name=$1 state_key=$2 fallback=${3-} value
  value=${!env_name-}
  if [ -z "$value" ]; then value="$(orca_vm_json_value "$state_key")"; fi
  if [ -z "$value" ]; then value=$fallback; fi
  printf '%s\n' "$value"
}

orca_vm_exists() {
  multipass info --format json "$1" >/dev/null 2>&1
}

# Read one field of `multipass info --format json`, whose shape is
# {"errors":[],"info":{"<name>":{"state":...,"ipv4":[...]}}}. Older releases
# keyed the same value to an array, so accept both shapes. Unknown instances and
# unparsable output print nothing instead of failing the caller.
orca_vm_field() {
  local name=$1 field=$2
  { multipass info --format json "$name" 2>/dev/null || true; } | node -e '
    let raw = "";
    try { raw = require("fs").readFileSync(0, "utf8"); } catch { raw = ""; }
    try {
      const name = process.argv[1];
      const field = process.argv[2];
      const entry = JSON.parse(raw).info?.[name];
      const record = Array.isArray(entry) ? entry[0] : entry;
      const value = record?.[field];
      if (Array.isArray(value)) process.stdout.write(value[0] ?? "");
      else if (value !== undefined && value !== null) process.stdout.write(String(value));
    } catch { /* unknown instance or malformed output */ }
  ' "$name" "$field"
}

orca_vm_state() {
  orca_vm_field "$1" state
}

orca_vm_ipv4() {
  local name=$1 address
  for _ in $(seq 1 30); do
    address="$(orca_vm_field "$name" ipv4)"
    if [ -n "$address" ]; then printf '%s\n' "$address"; return 0; fi
    sleep 2
  done
  printf 'No IPv4 address is available for Multipass VM %s.\n' "$name" >&2
  return 1
}

# Multipass instance names must be lowercase alphanumerics and hyphens, start
# with a letter and end alphanumerically, in at most 63 characters. Keep the
# unique instance suffix and shrink the recipe id instead of the suffix.
orca_vm_name() {
  local instance_id=${1:-} recipe prefix suffix max_prefix
  [ -n "$instance_id" ] || { printf 'ORCA_VM_INSTANCE_ID is required to name a per-workspace VM.\n' >&2; return 1; }
  prefix='orca-'
  recipe="${ORCA_RECIPE_ID:-multipass-ubuntu-lts}"
  suffix="$(printf '%s' "$instance_id" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g; s/--*/-/g; s/^-*//; s/-*$//')"
  [ -n "$suffix" ] || { printf 'ORCA_VM_INSTANCE_ID %s has no characters usable in a VM name.\n' "$instance_id" >&2; return 1; }
  [ "${#suffix}" -le 48 ] || suffix="$(printf '%s' "$suffix" | cut -c1-48)"
  recipe="$(printf '%s' "$recipe" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g; s/--*/-/g; s/^-*//; s/-*$//')"
  [ -n "$recipe" ] || recipe='vm'
  max_prefix=$((63 - ${#prefix} - 1 - ${#suffix}))
  [ "$max_prefix" -ge 1 ] || { printf 'ORCA_VM_INSTANCE_ID is too long for a Multipass instance name.\n' >&2; return 1; }
  recipe="$(printf '%s' "$recipe" | cut -c1-"$max_prefix")"
  recipe="${recipe%-}"
  [ -n "$recipe" ] || recipe='vm'
  printf '%s\n' "${prefix}${recipe}-${suffix}"
}

# The lifecycle payload carries recipeResult.userData.resourceId. A destroy for a
# create that never returned a result has only instanceId, so rebuild the name.
orca_vm_resource_id() {
  local payload=$1 resource_id instance_id
  resource_id="$(node -e 'const data=JSON.parse(process.argv[1]); process.stdout.write(data.recipeResult?.userData?.resourceId ?? "");' "$payload" 2>/dev/null || true)"
  if [ -n "$resource_id" ]; then printf '%s\n' "$resource_id"; return 0; fi
  instance_id="$(node -e 'const data=JSON.parse(process.argv[1]); process.stdout.write(data.instanceId ?? "");' "$payload" 2>/dev/null || true)"
  orca_vm_name "$instance_id"
}

orca_vm_git_token() {
  local token=${GH_TOKEN:-}
  [ -n "$token" ] || token=${GITHUB_TOKEN:-}
  if [ -z "$token" ] && command -v gh >/dev/null 2>&1; then
    token="$(gh auth token --hostname github.com 2>/dev/null || true)"
  fi
  [ -n "$token" ] || { printf 'No Git token available: set GH_TOKEN or GITHUB_TOKEN, or run gh auth login on the host.\n' >&2; return 1; }
  printf '%s\n' "$token"
}

# Clone or fetch inside the VM with a throwaway GIT_ASKPASS helper. The token is
# never written into a URL, a file the VM keeps, or the repo.
orca_vm_with_git_askpass() {
  local name=$1 remote_script=$2 token=$3
  [ -n "$token" ] || { printf 'Refusing to run git in the VM without a token.\n' >&2; return 1; }
  multipass transfer "$ORCA_VM_ASKPASS" "$name:/tmp/orca-git-askpass" >&2
  printf '%s\n' "$token" | multipass exec "$name" -- bash -lc '
    set -euo pipefail
    export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
    IFS= read -r GH_TOKEN
    [ -n "$GH_TOKEN" ] || { printf "No Git token reached the VM.\n" >&2; exit 1; }
    export GH_TOKEN GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/tmp/orca-git-askpass
    trap "rm -f /tmp/orca-git-askpass" EXIT
    chmod 700 /tmp/orca-git-askpass
    bash -c "$1"
  ' orca-vm-git "$remote_script"
}

# Install the non-secret GIT_ASKPASS helper and point git at it. The helper
# reads GH_TOKEN from the process environment at git runtime, so no credential is
# ever written to a file, git config, argv, logs or the state file; the token
# reaches git only through the Orca server's environment.
orca_vm_install_git_askpass() {
  local name=$1
  multipass exec "$name" -- bash -c 'set -euo pipefail; mkdir -p "$HOME/.orca"; cat > "$HOME/.orca/git-askpass.sh"' < "$ORCA_VM_ASKPASS" >&2
  multipass exec "$name" -- bash -c 'set -euo pipefail; chmod 700 "$HOME/.orca" "$HOME/.orca/git-askpass.sh"; export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"; git config --global core.askpass "$HOME/.orca/git-askpass.sh"' >&2
}

orca_vm_update_state() {
  local temporary="${ORCA_VM_STATE_FILE}.tmp.$$"
  node -e 'const fs=require("fs"); const file=process.argv[1]; const pairs=process.argv.slice(2); const state=JSON.parse(fs.readFileSync(0,"utf8")); for(let i=0;i<pairs.length;i+=2) state[pairs[i]]=pairs[i+1]; fs.writeFileSync(file,JSON.stringify(state,null,2)+"\n");' "$temporary" "$@" < "$ORCA_VM_STATE_FILE"
  mv "$temporary" "$ORCA_VM_STATE_FILE"
}

orca_vm_print_state() {
  node -e 'const fs=require("fs"); process.stdout.write(JSON.stringify(JSON.parse(fs.readFileSync(0,"utf8")),null,2)+"\n");' < "$ORCA_VM_STATE_FILE"
}

orca_vm_delete() {
  local name=$1 state
  if ! orca_vm_exists "$name"; then return 0; fi
  state="$(orca_vm_state "$name")"
  if [ "$state" = "Deleted" ]; then return 0; fi
  multipass stop "$name" >/dev/null 2>&1 || true
  multipass delete --force "$name" >&2
  orca_vm_purge_owned_deleted
}

# `multipass purge` is global: it reclaims every instance in Deleted state. Only
# run it when every such instance is ours (`orca-`); otherwise leave them alone
# and say why, so an unrelated deleted VM is never destroyed.
orca_vm_purge_owned_deleted() {
  local listing unrelated
  if ! listing="$(multipass list --format json 2>/dev/null)"; then
    printf 'Not purging deleted Multipass instances: multipass list failed; deleted VMs were left in place.\n' >&2
    return 0
  fi
  unrelated="$(printf '%s' "$listing" | node -e '
    let raw = "";
    try { raw = require("fs").readFileSync(0, "utf8"); } catch { raw = ""; }
    let names = null;
    try {
      const list = JSON.parse(raw).list || [];
      names = list
        .filter((entry) => String(entry.state || "").toLowerCase() === "deleted")
        .map((entry) => String(entry.name))
        .filter((name) => !name.startsWith("orca-"));
    } catch { names = null; }
    process.stdout.write(names === null ? "__unparsable__" : names.join(" "));
  ')"
  case "$unrelated" in
    "") ;;
    __unparsable__)
      printf 'Not purging deleted Multipass instances: could not read multipass list output; deleted VMs were left in place.\n' >&2
      return 0
      ;;
    *)
      printf 'Not purging deleted Multipass instances: unrelated deleted VM(s) present: %s. Delete them explicitly if they are safe to remove.\n' "$unrelated" >&2
      return 0
      ;;
  esac
  multipass purge >&2
}

# This recipe emits Orca schema version 1 (Orca owns the linked worktree). A
# provisioned-root request must fail instead of silently changing checkout mode.
orca_vm_assert_result_schema() {
  local requested=${ORCA_RECIPE_RESULT_SCHEMA_VERSION:-1}
  if [ -n "$requested" ] && [ "$requested" != "1" ]; then
    printf 'This recipe emits recipe schema version 1, but Orca requested %s.\n' "$requested" >&2
    return 1
  fi
}

# Stop whatever serves the workspace port. `orca serve --recipe-json` prints its
# JSON and exits, leaving a detached server behind, so the launcher PID written
# while starting is only a fallback; the listening socket is the real handle.
orca_vm_stop_server() {
  local name=$1 port=$2
  multipass exec "$name" -- bash -c '
    set -u
    port=$1
    pids=""
    if command -v ss >/dev/null 2>&1; then
      pids="$(ss -ltnp "sport = :$port" 2>/dev/null | sed -n "s/.*pid=\([0-9][0-9]*\).*/\1/p" | sort -u)"
    fi
    if [ -z "$pids" ] && [ -s /tmp/orca-recipe-serve.pid ]; then
      candidate="$(cat /tmp/orca-recipe-serve.pid 2>/dev/null || true)"
      if [ -n "$candidate" ] && kill -0 "$candidate" 2>/dev/null && grep -qa orca "/proc/$candidate/cmdline" 2>/dev/null; then
        pids="$candidate"
      fi
    fi
    for pid in $pids; do kill "$pid" 2>/dev/null || true; done
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      alive=0
      for pid in $pids; do kill -0 "$pid" 2>/dev/null && alive=1; done
      [ "$alive" -eq 0 ] && break
      sleep 0.3
    done
    for pid in $pids; do kill -9 "$pid" 2>/dev/null || true; done
    rm -f /tmp/orca-recipe-serve.pid /tmp/orca-recipe.json
  ' orca-vm-stop "$port" >&2 || true
}

# Merge our userData into the object `orca serve --recipe-json` printed, which is
# already the legacy recipe-result shape without userData. Never rebuild it.
orca_vm_emit_result() {
  local file=$1 name=$2 ip=$3 project_root=$4
  node -e '
    const fs = require("fs");
    const [file, name, ip, projectRoot] = process.argv.slice(1);
    const result = JSON.parse(fs.readFileSync(file, "utf8"));
    // The documented serve output is the legacy top-level shape. Never add a
    // top-level projectRoot beside a connection block: the result schema is strict.
    if (!result.projectRoot && !result.connection) result.projectRoot = projectRoot;
    result.schemaVersion = 1;
    result.userData = { ...(result.userData || {}), provider: "multipass", resourceId: name, host: ip };
    process.stdout.write(JSON.stringify(result) + "\n");
  ' "$file" "$name" "$ip" "$project_root"
}

# True only when a failure is definitive: something was logged, the short-lived
# launcher is gone, and nothing listens on the workspace port. A launcher that
# exits normally leaves valid recipe JSON behind, so it must never end the poll
# by itself; if any signal is unavailable the answer is "keep waiting".
orca_vm_server_failed() {
  local name=$1 port=$2
  multipass exec "$name" -- bash -c '
    port=$1
    [ -s /tmp/orca-serve.stderr ] || exit 1
    if [ -f /tmp/orca-recipe-serve.pid ]; then
      pid="$(cat /tmp/orca-recipe-serve.pid 2>/dev/null || true)"
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then exit 1; fi
    fi
    command -v ss >/dev/null 2>&1 || exit 1
    listeners="$(ss -ltn "sport = :$port" 2>/dev/null | tail -n +2 | grep -c . || true)"
    [ "${listeners:-0}" -eq 0 ] || exit 1
    exit 0
  ' orca-vm-failed "$port" >/dev/null 2>&1
}

# Start or restart the Orca server in the VM and print one recipe result object.
# The Git token arrives on stdin and is exported into the server's environment so
# the agent terminals it spawns inherit it; it is never written to argv, a file,
# git config, userData, logs or the recipe JSON.
orca_vm_start_server() {
  local name=$1 project_root=$2 port=$3 token=${4:-} ip pairing_address remote_start remote_command temporary attempt
  orca_vm_assert_result_schema
  [ -n "$project_root" ] || { printf 'projectRoot is required to start the Orca server.\n' >&2; return 1; }
  [ -n "$token" ] || { printf 'A Git token is required to start the Orca server.\n' >&2; return 1; }
  orca_vm_install_git_askpass "$name"
  ip="$(orca_vm_ipv4 "$name")"
  pairing_address="ws://${ip}:${port}"
  orca_vm_stop_server "$name" "$port"
  remote_start='set -euo pipefail
export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
IFS= read -r GH_TOKEN || true
[ -n "${GH_TOKEN:-}" ] || { printf "No Git token reached the Orca server.\n" >&2; exit 1; }
export GH_TOKEN GIT_TERMINAL_PROMPT=0 GIT_ASKPASS="$HOME/.orca/git-askpass.sh"
cd "$project_root"
export ORCA_INSTANCE_ID="$instance_id"
: > /tmp/orca-serve.stderr
if command -v setsid >/dev/null 2>&1; then
  setsid nohup orca serve --port "$port" --bind 0.0.0.0 --project-root "$project_root" --pairing-address "$pairing_address" --recipe-json > /tmp/orca-recipe.json 2>> /tmp/orca-serve.stderr < /dev/null &
else
  nohup orca serve --port "$port" --bind 0.0.0.0 --project-root "$project_root" --pairing-address "$pairing_address" --recipe-json > /tmp/orca-recipe.json 2>> /tmp/orca-serve.stderr < /dev/null &
fi
printf "%s\n" "$!" > /tmp/orca-recipe-serve.pid'
  remote_command="$(printf 'project_root=%q port=%q pairing_address=%q instance_id=%q bash -c %q' "$project_root" "$port" "$pairing_address" "$name" "$remote_start")"
  printf '%s\n' "$token" | multipass exec "$name" -- bash -lc "$remote_command" >&2
  temporary="$(mktemp)"
  attempt=0
  while [ "$attempt" -lt 90 ]; do
    attempt=$((attempt + 1))
    if multipass exec "$name" -- test -s /tmp/orca-recipe.json >/dev/null 2>&1 &&
      multipass exec "$name" -- cat /tmp/orca-recipe.json > "$temporary" 2>/dev/null &&
      node -e 'JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));' "$temporary" >/dev/null 2>&1; then
      orca_vm_emit_result "$temporary" "$name" "$ip" "$project_root"
      rm -f "$temporary"
      return 0
    fi
    if orca_vm_server_failed "$name" "$port"; then
      printf 'orca serve failed before it produced recipe JSON.\n' >&2
      multipass exec "$name" -- cat /tmp/orca-serve.stderr >&2 || true
      rm -f "$temporary"
      return 1
    fi
    sleep 1
  done
  printf 'Timed out waiting for orca serve recipe JSON.\n' >&2
  multipass exec "$name" -- cat /tmp/orca-serve.stderr >&2 || true
  rm -f "$temporary"
  return 1
}
