#!/usr/bin/env bash
# fm-abacusai-primary.sh - launch the Abacus AI CLI (`abacusai`) as this home's
# primary firstmate seat, with Firstmate's hooks loaded for the run.
#
# Usage: fm-abacusai-primary.sh [abacusai-options...]
#   fm-abacusai-primary.sh                  start a new primary session
#   fm-abacusai-primary.sh -c               continue the newest session here
#   fm-abacusai-primary.sh --resume <id>    resume one session by id
#
# Off by default: a home has an Abacus primary only when the captain starts
# one through this script. A bare `abacusai` in the home gets no hooks, and
# bin/fm-session-start.sh reports `ABACUSAI_PRIMARY_HOOKS: not loaded` for it.
# Options pass through to abacusai unchanged; the launch prompt is this
# script's, so pass no prompt of your own. Interactive sessions only.
#
# In order, it:
# 1. Refuses inside a task worker (FM_TASK_ID) and outside a genuine primary
#    root (fm_primary_root_matches in bin/fm-primary-scope-lib.sh).
# 2. Resolves the executable from FM_ABACUSAI_BIN, else `abacusai` on PATH,
#    and refuses when neither resolves. A relative path is made absolute
#    first, because the launch runs from the checkout root.
# 3. Writes the per-run hook settings to state/.abacusai-primary-settings.json
#    (fm_abacusai_write_primary_settings in bin/fm-abacusai-lib.sh): the Stop
#    turn-end guard, the PreToolUse arm and cd seatbelts, and the project-write
#    deny. A project .abacusai/ config would raise the workspace-trust dialog,
#    and the captain's own abacusai config is never edited.
# 4. Records `abacusai_version=` in state/.abacusai-primary and warns when it
#    is not the verified FM_ABACUSAI_PRIMARY_VERSION; bin/fm-session-start.sh
#    repeats that warning in the digest.
# 5. Exports FM_ABACUSAI_PRIMARY_SETTINGS, which bin/fm-session-start.sh reads
#    as proof the hooks loaded.
# 6. Takes the launch prompt from bin/fm-sessionstart-nudge.sh (the U+2063
#    session-start instruction), on a new session and on -c or --resume alike:
#    a resumed process holds no home lock yet. SessionStart hook context does
#    not reach an Abacus-hosted model, so this prompt plus AGENTS.md section 3
#    is the session-start path (docs/sessionstart-nudge.md, nudge tier).
# 7. Changes to the checkout root and execs bin/fm-abacusai-exec.sh --primary,
#    which clears CLAUDECODE and CLAUDE_CODE_*, unsets ABACUS_TRUST_WORKSPACE,
#    and sets ABACUS_AUTO_UPDATE=off.
#
# Evidence: docs/verification/abacusai-primary.md. Adapter record:
# .agents/skills/harness-adapters/references/harness/abacusai.md.
set -eu

case "${1:-}" in
  -h|--help)
    sed -n '2,/^set -eu/{ /^#/s/^# \{0,1\}//p; }' "$0"
    exit 0
    ;;
esac

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)}
FM_HOME=${FM_HOME:-$FM_ROOT}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-abacusai-lib.sh
. "$SCRIPT_DIR/fm-abacusai-lib.sh"

if [ -n "${FM_TASK_ID:-}" ]; then
  echo 'error: fm-abacusai-primary.sh launches a primary seat; refusing inside a task worker (FM_TASK_ID is set)' >&2
  exit 1
fi
if ! fm_primary_root_matches "$FM_ROOT"; then
  echo "error: $FM_ROOT is not a firstmate primary root (a plain checkout or a marked secondmate home)" >&2
  exit 1
fi
command -v jq >/dev/null 2>&1 || { echo 'error: jq is required to write the hook settings' >&2; exit 1; }

exe=${FM_ABACUSAI_BIN:-}
if [ -z "$exe" ]; then
  exe=$(command -v abacusai 2>/dev/null) || exe=
fi
if [ -z "$exe" ] || [ ! -x "$exe" ]; then
  echo 'error: abacusai not found; install the Abacus AI CLI or set FM_ABACUSAI_BIN to its executable' >&2
  exit 1
fi
# The launch below runs from FM_ROOT, so a relative path must be made absolute
# against the caller's directory first.
case "$exe" in
  /*) ;;
  *) exe="$(CDPATH='' cd -- "$(dirname -- "$exe")" && pwd -P)/${exe##*/}" ;;
esac

mkdir -p "$STATE"
fm_abacusai_write_primary_settings "$SCRIPT_DIR" "$STATE" || {
  echo 'error: could not write the abacusai hook settings' >&2
  exit 1
}
settings=$(fm_abacusai_primary_settings_path "$(cd "$STATE" && pwd -P)")

version=$(fm_abacusai_version "$exe")
record="$STATE/.abacusai-primary"
temp=$(umask 077 && mktemp "$STATE/.abacusai-primary.XXXXXX")
printf 'abacusai_version=%s\nexecutable=%s\n' "$version" "$exe" > "$temp"
mv -f "$temp" "$record"
if [ "$version" != "$FM_ABACUSAI_PRIMARY_VERSION" ]; then
  printf 'warning: abacusai %s is not the verified primary version %s; the turn-end, pre-tool, and resume behavior in docs/verification/abacusai-primary.md may differ\n' \
    "${version:-(unreadable)}" "$FM_ABACUSAI_PRIMARY_VERSION" >&2
fi

export FM_ABACUSAI_PRIMARY_SETTINGS=$settings
prompt=$(FM_HOME=$FM_HOME "$SCRIPT_DIR/fm-sessionstart-nudge.sh" 2>/dev/null) || prompt=

cd "$FM_ROOT"
if [ -n "$prompt" ]; then
  exec "$SCRIPT_DIR/fm-abacusai-exec.sh" --primary "$exe" "$@" --settings "$settings" "$prompt"
fi
exec "$SCRIPT_DIR/fm-abacusai-exec.sh" --primary "$exe" "$@" --settings "$settings"
