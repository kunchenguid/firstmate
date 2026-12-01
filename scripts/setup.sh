#!/usr/bin/env bash
# Provision an Orca per-workspace Ubuntu VM: system packages, ShellCheck, the
# Claude CLI and the Orca server. Safe to re-run.
#
# Usage: scripts/setup.sh [repo-root]
# The optional repo root lets the VM lifecycle scripts run this file from /tmp
# without dirtying the workspace checkout.
set -euo pipefail

if [ "${1:-}" != "" ]; then
  ROOT="$1"
  [ -d "$ROOT" ] || { printf 'setup.sh: repo root is not a directory: %s\n' "$ROOT" >&2; exit 1; }
  ROOT="$(cd "$ROOT" && pwd -P)"
else
  ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
fi
export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
export DEBIAN_FRONTEND=noninteractive

# Local workspaces of this repo also run scripts.setup. Anything to install here
# is VM-only, so the host checkout is a clean no-op instead of a failed setup.
if [ "$(uname -s)" != "Linux" ]; then
  printf 'setup.sh: nothing to provision on %s; this script targets the Multipass Ubuntu workspace VM.\n' "$(uname -s)" >&2
  exit 0
fi

available_kb="$(df -Pk "$ROOT" | awk 'NR == 2 { print $4 }')"
if [ "${available_kb:-0}" -lt 4194304 ]; then
  printf 'At least 4 GiB free is required before setup; only %s KiB is available.\n' "$available_kb" >&2
  exit 1
fi

packages=(
  build-essential
  ca-certificates
  curl
  gh
  git
  jq
  nodejs
  npm
  python3
  xz-utils
)
missing=()
for package in "${packages[@]}"; do
  if ! dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -q 'ok installed'; then
    missing+=("$package")
  fi
done
if [ "${#missing[@]}" -gt 0 ]; then
  sudo apt-get -o Acquire::Retries=3 update
  sudo apt-get -o Acquire::Retries=3 install -y --no-install-recommends "${missing[@]}"
fi

node_major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || printf '0')"
if [ "${node_major:-0}" -lt 18 ]; then
  printf 'Node.js 18 or newer is required; the packages installed Node.js %s. Install a newer Node.js and re-run setup.\n' "$(node --version 2>/dev/null || printf 'none')" >&2
  exit 1
fi

mkdir -p "$HOME/.local/bin"
if [ -x "$ROOT/bin/fm-install-shellcheck.sh" ]; then
  "$ROOT/bin/fm-install-shellcheck.sh" "$HOME/.local/bin" >&2
else
  printf 'setup.sh: %s/bin/fm-install-shellcheck.sh is missing on this checkout; skipping the pinned ShellCheck install.\n' "$ROOT" >&2
fi

if ! command -v claude >/dev/null 2>&1; then
  claude_installer="$(mktemp)"
  curl -fsSL --retry 3 https://claude.ai/install.sh -o "$claude_installer"
  bash "$claude_installer" >&2
  rm -f "$claude_installer"
fi

if ! command -v orca-ide >/dev/null 2>&1; then
  case "$(uname -m)" in
    x86_64|amd64) orca_arch=x64 ;;
    aarch64|arm64) orca_arch=arm64 ;;
    *) printf 'Unsupported Orca server architecture: %s\n' "$(uname -m)" >&2; exit 1 ;;
  esac
  orca_tmp="$(mktemp -d)"
  trap 'rm -rf "$orca_tmp"' EXIT
  archive="orca-server-linux-${orca_arch}.tar.gz"
  base_url="https://github.com/stablyai/orca/releases/latest/download"
  curl -fsSL --retry 3 "$base_url/$archive" -o "$orca_tmp/$archive"
  curl -fsSL --retry 3 "$base_url/orca-server-sha256sums.txt" -o "$orca_tmp/orca-server-sha256sums.txt"
  grep -F "  ${archive}" "$orca_tmp/orca-server-sha256sums.txt" > "$orca_tmp/expected.sha256" || true
  [ -s "$orca_tmp/expected.sha256" ] || { printf 'No published checksum for %s.\n' "$archive" >&2; exit 1; }
  ( cd "$orca_tmp" && sha256sum -c expected.sha256 ) >&2
  sudo mkdir -p /opt/orca
  sudo tar -xzf "$orca_tmp/$archive" -C /opt/orca --strip-components=1
  rm -rf "$orca_tmp"
  trap - EXIT
  [ -x /opt/orca/bin/orca-ide ] || { printf 'The Orca server archive did not contain bin/orca-ide.\n' >&2; exit 1; }
  sudo ln -sf /opt/orca/bin/orca-ide /usr/local/bin/orca-ide
fi

if ! command -v orca >/dev/null 2>&1; then
  sudo ln -s /usr/local/bin/orca-ide /usr/local/bin/orca
elif [ "$(readlink -f "$(command -v orca)")" != "$(readlink -f "$(command -v orca-ide)")" ]; then
  printf 'The existing orca command is not Orca; refusing to replace it.\n' >&2
  exit 1
fi

printf 'git: '; git --version
printf 'gh: '; gh --version | awk 'NR == 1 { print }'
if command -v shellcheck >/dev/null 2>&1; then
  printf 'shellcheck: '; shellcheck --version | awk '/^version:/ { print $2 }'
else
  printf 'shellcheck: not installed (linting will be unavailable in this workspace)\n' >&2
fi
printf 'claude: '; claude --version
printf 'orca: '; orca --version
