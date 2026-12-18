#!/usr/bin/env bash
# fm-install-ci-npm.sh - install CI's frozen Pi and tasks-axi tree.
#
# Copies the committed .github/ci-npm package.json and package-lock.json into
# <destination> and runs npm ci there. npm ci installs that lockfile only, so a
# package published after the lockfile was written cannot enter the tree.
# The lockfile is the npm 10 tree, which is what the Ubuntu CI image installs.
# Bins are at <destination>/node_modules/.bin. Callers add that directory to
# PATH. The Pi package is
# <destination>/node_modules/@earendil-works/pi-coding-agent.
#
# Usage:
#   fm-install-ci-npm.sh <destination-directory>
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$ROOT/.github/ci-npm"

die() {
  printf 'fm-install-ci-npm.sh: %s\n' "$*" >&2
  exit 1
}

DESTINATION=${1:?usage: fm-install-ci-npm.sh <destination-directory>}

[ -f "$SOURCE/package.json" ] || die "missing $SOURCE/package.json"
[ -f "$SOURCE/package-lock.json" ] || die "missing $SOURCE/package-lock.json"
command -v npm >/dev/null 2>&1 || die "npm is required"

mkdir -p "$DESTINATION"
cp "$SOURCE/package.json" "$SOURCE/package-lock.json" "$DESTINATION/"
npm ci --prefix "$DESTINATION"
