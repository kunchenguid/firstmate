#!/usr/bin/env bash
# fm-prompt-alert.sh - Claude Notification hook for a primary permission prompt.
#
# Opt in by creating the home-local config/primary-prompt-alert file.
# Absent means off. docs/configuration.md "Primary permission-prompt alert"
# owns that gate. This header owns the payload checks, the repeat-delivery
# record, and the alert text.
#
# The file's presence is the whole switch. Its contents are ignored.
# Remove the file to turn the alert off.
#
# The hook reads one Claude Notification payload on stdin. It alerts only for
# notification_type permission_prompt. It prints nothing and never returns a
# permission decision, so it cannot answer or approve the prompt.
#
# It runs for a plain primary checkout of this home. It stays silent for a
# task worker (FM_TASK_ID), for Grok, for a Cursor-delivered payload, in a
# marked secondmate home, and outside a plain primary checkout.
#
# Claude sends no per-prompt id, and its message repeats for each prompt on the
# same tool. A repeat of one session_id + message pair therefore stays quiet only
# for 5 seconds, which is shorter than the roughly 6 seconds Claude waits before
# it notifies. The record is a directory under state/.primary-prompt-alert/,
# created before the alert so two deliveries of one prompt do not both send.
#
# Delivery is one executed call:
#   fm-supervise-daemon.sh --emit-alarm <summary> <marker>
# That posts the fixed summary through the away-mode wedge-alarm channels and
# exits. The summary does not include the hook payload. A delivery failure
# still exits 0, so this hook cannot hold the session.
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh" || exit 0
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh" || exit 0
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh" || exit 0

usage() {
  cat <<'EOF'
usage: fm-prompt-alert.sh

Claude Notification hook. Reads the hook payload on stdin.
Create config/primary-prompt-alert to enable it. See the script header.
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  "") ;;
  *) usage >&2; exit 2 ;;
esac

if [ -n "${FM_TASK_ID:-}" ]; then
  exit 0
fi

if [ -n "${GROK_AGENT:-}${GROK_HOOK_EVENT:-}" ]; then
  exit 0
fi

if [ -t 0 ]; then
  usage
  exit 0
fi

payload=$(cat || true)
[ -n "$payload" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

if ! jq -e . >/dev/null 2>&1 <<<"$payload"; then
  exit 0
fi

if fm_hook_payload_is_foreign_host "$payload"; then
  exit 0
fi

note_type=$(jq -r '.notification_type // empty' <<<"$payload" 2>/dev/null || true)
[ "$note_type" = permission_prompt ] || exit 0

fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
fm_root_is_secondmate_home "$FM_ROOT" && exit 0
[ -f "$CONFIG/primary-prompt-alert" ] || exit 0

session=$(jq -r '.session_id // empty' <<<"$payload" 2>/dev/null || true)
message=$(jq -r '.message // empty' <<<"$payload" 2>/dev/null || true)
ident=$(printf '%s\n%s' "$session" "$message" | cksum | awk '{print $1 "-" $2}')
case "$ident" in
  ''|*[!0-9-]*) exit 0 ;;
esac

record="$STATE/.primary-prompt-alert"
mkdir -p "$record" || exit 0
if mtime=$(fm_lock_path_mtime "$record/$ident") && [ "$(($(date +%s) - mtime))" -ge 5 ]; then
  rmdir "$record/$ident" 2>/dev/null || true
fi
if ! mkdir "$record/$ident" 2>/dev/null; then
  exit 0
fi

summary='Claude primary is waiting on a permission prompt'
"$SCRIPT_DIR/fm-supervise-daemon.sh" --emit-alarm "$summary" "$record/$ident" >/dev/null 2>&1 || true
exit 0
