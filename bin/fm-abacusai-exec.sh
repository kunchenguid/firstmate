#!/usr/bin/env bash
# fm-abacusai-exec.sh - the launch boundary for an Abacus AI CLI worker or
# primary seat.
# Usage: fm-abacusai-exec.sh [--primary] <abacusai-executable> [abacusai-arguments...]
#
# Runs inside the worker's pane, so it sees the pane's own environment rather
# than the spawning process's, then replaces itself with abacusai (same pid,
# so process ancestry and liveness see abacusai, never this script).
# bin/fm-abacusai-primary.sh calls it with --primary for the primary seat,
# which changes exactly one thing below: the orchestrator setting is left to
# the captain.
#
# - Unsets CLAUDECODE and every CLAUDE_CODE_* variable. abacusai sets none of
#   them and passes an inherited one through to its hooks and tool commands
#   (verified, abacusai 2.10.23), where bin/fm-harness.sh would read a leaked
#   CLAUDECODE as Claude and Herdr's claude integration would claim the pane.
#   The family is open-ended, so it is cleared by name prefix here rather than
#   by a fixed `env -u` list in the launch template.
# - Sets ABACUS_ORCHESTRATOR_MODE=false, so the pinned model does all of the
#   work instead of planning while a cheaper model implements, and
#   ABACUS_AUTO_UPDATE=off, so the binary cannot change under a running worker
#   and invalidate the version-pinned screen read (bin/fm-abacusai-lib.sh).
#   With --primary only ABACUS_AUTO_UPDATE=off is set: Firstmate pins no model
#   for its own seat, so orchestrator mode stays whatever the captain's
#   abacusai settings or environment choose, while auto-update stays off
#   because a verified primary is pinned to the version it was checked on.
# - Removes nothing else. abacusai is not verified safe under `env -i` or any
#   scrubbed environment: it keeps its login in an encrypted keystore and has
#   set an unreadable one aside before, which ends the login, so as a
#   precaution nothing here scrubs (docs/verification/abacusai.md).
# - Unsets ABACUS_TRUST_WORKSPACE, which trusts the workspace for the run, so
#   an inherited value cannot answer the workspace-trust dialog: that dialog
#   is an operator decision, and the spawn gate fails the launch when it
#   renders.
set -eu
primary=0
if [ "${1:-}" = --primary ]; then
  primary=1
  shift
fi
case "${1:-}" in
  -h|--help)
    sed -n '2,/^set -eu/{ /^#/s/^# \{0,1\}//p; }' "$0"
    exit 0
    ;;
  '')
    echo 'usage: fm-abacusai-exec.sh [--primary] <abacusai-executable> [arguments...]' >&2
    exit 2
    ;;
esac
bin=$1
shift
while IFS= read -r name; do
  case "$name" in
    CLAUDECODE|CLAUDE_CODE_*) unset "$name" 2>/dev/null || true ;;
  esac
done < <(compgen -e)
unset ABACUS_TRUST_WORKSPACE
export ABACUS_AUTO_UPDATE=off
[ "$primary" -eq 1 ] || export ABACUS_ORCHESTRATOR_MODE=false
exec "$bin" "$@"
