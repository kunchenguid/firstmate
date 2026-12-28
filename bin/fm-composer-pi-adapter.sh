#!/usr/bin/env bash
# fm-composer-pi-adapter.sh - named, version-pinned Pi rendered-screen adapter.
#
# VISION.md: a vendor rendered surface may be read only as a named, quarantined,
# version-pinned adapter that carries its own verification and is expected to
# break on that vendor's next release. This file owns Pi's Codex usage-limit
# banner recognition for composer classification (issue #5000).
#
# Verified pins (refresh via tests/fm-composer-pi-codex-banner-live-e2e.test.sh
# and docs/verification/runtime-backends.md "Pi Codex usage-limit banner"):
#   - pi 0.85.1: banner alone above the separator pair
#   - pi 0.87.1: banner plus one fixed "/bug sends a report" hint row
#   - pi 0.99.2, 1.0.0, 1.3.0: same banner plus hint-row shape as 0.87.1
#
# FM_COMPOSER_HARNESS selects `pi` or `pi-signed` from the task record.
# With any other value or no value, at least one of those executables must
# exist on PATH and all that exist must be pinned.
# The check reads the Pi release from PATH and caches it per process.
# After a Pi update, the check can use the wrong release for a worker until
# that worker restarts.
#
# A caller that cannot prove the pane is on this host sets
# FM_COMPOSER_PI_REMOTE_TARGET=1. The adapter then refuses the banner
# exception. bin/backends/rex.sh sets it for every Rex server whose locality
# it cannot prove.
# Sourced only from bin/fm-composer-lib.sh. Not a standalone entrypoint.

# shellcheck shell=bash

# Pinned releases whose rendered banner shape has a live guard record.
# Space-separated exact `pi --version` first-line values (no "pi " prefix).
FM_COMPOSER_PI_BANNER_PINNED_VERSIONS='0.85.1 0.87.1 0.99.2 1.0.0 1.3.0'

# The terminal provider-error banner pi draws directly above its composer once
# a turn has ended on Codex's usage limit. Why it may relax the separated
# shape's idle/done status requirement (issue #5000): herdr learns pi's status
# only from pi's own lifecycle integration, so a status that never followed the
# failed turn parks at `working` or at herdr's `unknown` placeholder for as long
# as the worker sits on the banner, and every lifecycle verb then refuses a
# composer that is provably empty. The banner is structural evidence that the
# turn ENDED: a running pi retitles its opening rule (`── ⠏ Working ──`), which
# is no longer a solid separator and dissolves the pair, and a new prompt pushes
# transcript rows between the banner and the rule. The match is exact and
# case-sensitive, so a similar message from another provider, a worker
# discussing this text, or a wrapped copy of it never qualifies.
# From pi 0.87.1 on, pi draws the fixed bug-report hint directly below EVERY
# error banner. It is vendor boilerplate attached to the banner, not a
# transcript row proving a new turn, so the scan skips at most one occurrence.
# Fixed banner Pi draws once a turn ended on Codex's usage limit.
FM_COMPOSER_PI_TERMINAL_ERROR_RE_DEFAULT='^Error: Codex error: The usage limit has been reached$'
# Fixed bug-report hint row pi 0.87.1 draws under every error banner.
FM_COMPOSER_PI_ERROR_HINT_RE_DEFAULT='^If this looks like a pi bug, /bug sends a report to the developers\.$'

# 0 when $1 is one of the pinned version strings (exact match after trim).
fm_composer_pi_adapter_version_pinned() {  # <version>
  local v=${1:-} pin
  v=${v#"${v%%[![:space:]]*}"}
  v=${v%"${v##*[![:space:]]}"}
  for pin in $FM_COMPOSER_PI_BANNER_PINNED_VERSIONS; do
    [ "$v" = "$pin" ] && return 0
  done
  return 1
}

fm_composer_pi_adapter_read_version() {  # <executable>
  local output
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$FM_COMPOSER_LIB_DIR/fm-timeout-lib.sh" || return 1
  output=$(fm_run_timed 2 "$1" --version </dev/null 2>/dev/null) || return 1
  printf '%s' "${output%%$'\n'*}"
}

fm_composer_pi_adapter_installed_pinned() {
  local exe found=0 v candidates='pi pi-signed'
  [ "${FM_COMPOSER_PI_REMOTE_TARGET:-}" != 1 ] || return 1
  case "${FM_COMPOSER_HARNESS:-}" in
    pi|pi-signed) candidates=$FM_COMPOSER_HARNESS ;;
  esac
  for exe in $candidates; do
    command -v "$exe" >/dev/null 2>&1 || continue
    found=1
    if [ "$exe" = pi ]; then
      if [ -z "${_FM_COMPOSER_PI_VERSION_PI+x}" ]; then
        _FM_COMPOSER_PI_VERSION_PI=$(fm_composer_pi_adapter_read_version "$exe") || _FM_COMPOSER_PI_VERSION_PI=
      fi
      v=$_FM_COMPOSER_PI_VERSION_PI
    else
      if [ -z "${_FM_COMPOSER_PI_VERSION_SIGNED+x}" ]; then
        _FM_COMPOSER_PI_VERSION_SIGNED=$(fm_composer_pi_adapter_read_version "$exe") || _FM_COMPOSER_PI_VERSION_SIGNED=
      fi
      v=$_FM_COMPOSER_PI_VERSION_SIGNED
    fi
    fm_composer_pi_adapter_version_pinned "$v" || return 1
  done
  [ "$found" = 1 ]
}

# 0 when the last non-blank row above the scanned pair's opening separator is
# pi's terminal provider-error banner, tolerating at most one occurrence of
# pi's fixed bug-report hint row directly beneath it. Rows are read plain.
# Returns 1 when the adapter version is unpinned or outside the pin set, so an
# unpinned Pi rendering cannot prove emptiness through this path.
fm_composer_pi_adapter_terminal_banner_above() {  # <screen>
  local screen=$1 row raw trimmed hint_seen=0
  # Requires the shared scan context from fm-composer-lib.sh.
  [ -n "${FM_COMPOSER_SCAN_PI_OPEN:-}" ] || return 1
  row=$((FM_COMPOSER_SCAN_PI_OPEN - 1))
  while [ "$row" -ge 0 ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    trimmed=$(_fm_composer_row_content "$raw" 0)
    if [ -n "$trimmed" ]; then
      if fm_composer_idle_matches "$trimmed" \
        "$FM_COMPOSER_PI_TERMINAL_ERROR_RE_DEFAULT" sensitive; then
        fm_composer_pi_adapter_installed_pinned
        return
      fi
      if [ "$hint_seen" = 0 ] && fm_composer_idle_matches "$trimmed" \
        "$FM_COMPOSER_PI_ERROR_HINT_RE_DEFAULT" sensitive; then
        hint_seen=1
        row=$((row - 1))
        continue
      fi
      return 1
    fi
    row=$((row - 1))
  done
  return 1
}
