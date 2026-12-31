#!/usr/bin/env bash
# Restore an opted-in Linux home's Claude primary in an explicit Herdr or hc session.
# Usage: fm-primary-boot.sh <absolute-home> <session>
# Internal pane entry: fm-primary-boot.sh --pane <absolute-home>
# Install a private copy under <home>/config/monitoring-autostart/launch.sh.
# Run from a user oneshot service with KillMode=process and TimeoutStartSec=360.
# A live primary is an immediate successful stand-down, before any backend call.
# Unknown locks fail closed. Only fm-session-start.sh acquires the primary lock.
# The boot-id attempt record prevents a failed/ambiguous launch from being
# repeated in the same boot; inspect it manually before authorizing a retry.
# No endpoint is adopted, stopped, closed or deleted. Existing Herdr server
# ownership markers are honored by the backend's normal server-ensure path.
# Success after a launch requires a live primary and an identity-matched watcher
# with a fresh beat. Registered checks remain owned by that normal watcher.
set -eu

[ "$#" -eq 2 ] || {
  printf 'usage: %s <absolute-home> <session>\n       %s --pane <absolute-home>\n' "$0" "$0" >&2
  exit 2
}
pane_mode=0
if [ "$1" = --pane ]; then
  pane_mode=1
  shift
else
  session=$2
  [[ "$session" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || { echo 'invalid session' >&2; exit 2; }
fi
case "$1" in /*) ;; *) echo 'home must be absolute' >&2; exit 2 ;; esac
FM_HOME=$(cd -P -- "$1" && pwd -P)
export FM_HOME
FM_ROOT=$FM_HOME
STATE="$FM_HOME/state"
private="$FM_HOME/config/monitoring-autostart"
self="$private/launch.sh"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE
unset FM_TASK_ID FM_TASK_INBOX FM_BACKEND
if [ "$pane_mode" = 0 ]; then
  unset HERDR_SOCKET_PATH HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID
fi
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$FM_HOME/bin/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_HOME" "$STATE" || { echo 'not a primary home' >&2; exit 1; }
# shellcheck source=bin/fm-backend.sh
. "$FM_HOME/bin/fm-backend.sh"
backend=$(fm_backend_explicit_name || true)
case "$backend" in
  herdr|hc) ;;
  *) echo 'home backend must be herdr or hc' >&2; exit 1 ;;
esac
# shellcheck source=bin/fm-session-lock-lib.sh
. "$FM_HOME/bin/fm-session-lock-lib.sh"

stand_down_or_refuse() {
  fm_session_lock_inspect "$STATE"
  case "$FM_LOCK_INSPECT_STATE" in
    held) echo "stand-down: primary pid=$FM_LOCK_INSPECT_PID already owns $FM_HOME"; exit 0 ;;
    free|stale) ;;
    *) echo "refused: primary lock is $FM_LOCK_INSPECT_STATE; inspect $STATE/.lock" >&2; exit 1 ;;
  esac
}
stand_down_or_refuse

if [ "$pane_mode" = 1 ]; then
  # A manually opened session may have won after workspace creation.
  # The native SessionStart hook performs the final atomic acquisition.
  (cd "$FM_HOME" && exec claude 'Restore this home after boot. Read the native session-start digest, reconcile only recorded work, and let the normal Stop hook arm monitoring and registered checks. Do not invent new work. If this session did not acquire the home lock, remain read-only and end this turn.')
  exit "$?"
fi

mkdir -p "$private"
exec 9>"$private/activation.lock"
flock -n -E 75 9 || {
  status=$?
  if [ "$status" -eq 75 ]; then
    echo 'stand-down: boot activation already running'
    exit 0
  fi
  exit "$status"
}
stand_down_or_refuse
boot_id=$(cat /proc/sys/kernel/random/boot_id)
if [ -f "$private/attempt" ] && [ "$(head -n 1 "$private/attempt")" = "$boot_id" ]; then
  echo "refused: this boot already attempted a primary launch; inspect $private/attempt" >&2
  exit 1
fi

fm_backend_source "$backend"
if [ "$backend" = hc ]; then
  export HC_SESSION="$session"
  fm_backend_hc_container_ensure 9>&- >/dev/null
else
  fm_backend_herdr_server_ensure "$session" 9>&-
fi
stand_down_or_refuse
# Publish before the first endpoint mutation, including an ambiguous response.
(umask 077; printf '%s\nstarted=%s\nsession=%s\n' "$boot_id" "$(date -Is)" "$session" > "$private/attempt")
if [ "$backend" = hc ]; then
  # Start the launcher as the terminal program. Never send input to an
  # address that might have been reassigned after a core restart.
  home=$(fm_backend_hometag)
  created=$(fm_backend_hc_cli "$session" run --bg --json --no-parent --outlive-parent --no-notify \
    --cwd "$FM_HOME" --label "firstmate.home=$home" \
    --label "herdr.space=${FM_HC_SPACE:-fm-$home}" --label "herdr.tab=$home-boot" \
    -- "$self" --pane "$FM_HOME" 9>&-)
  pane=$(printf '%s' "$created" | jq -er '.address')
  fm_backend_hc_address_valid "$pane" || { echo 'invalid hc terminal address' >&2; exit 1; }
  printf 'terminal=%s\n' "$pane" >> "$private/attempt"
else
  created=$(fm_backend_herdr_cli "$session" workspace create --cwd "$FM_HOME" \
    --label firstmate-boot --env "FM_HOME=$FM_HOME" --no-focus)
  pane=$(printf '%s' "$created" | jq -er '.result.root_pane.pane_id')
  printf 'pane=%s\n' "$pane" >> "$private/attempt"
  printf -v launch '%q --pane %q' "$self" "$FM_HOME"
  fm_backend_herdr_cli "$session" pane run "$pane" "$launch" >/dev/null
fi

# shellcheck source=bin/fm-wake-lib.sh
. "$FM_HOME/bin/fm-wake-lib.sh"
for _ in $(seq 1 300); do
  fm_session_lock_inspect "$STATE"
  if [ "$FM_LOCK_INSPECT_STATE" = held ] && \
    fm_watcher_healthy "$STATE" "${FM_HOME%/}/bin/fm-watch.sh" 60 "$FM_HOME"; then
    beat=$FM_WATCHER_HEALTHY_BEAT_EPOCH
    printf 'primary=%s\nwatcher=%s\nfirst_observed_beat_epoch=%s\nready_at=%s\n' \
      "$FM_LOCK_INSPECT_PID" "$FM_WATCHER_HEALTHY_PID" "$beat" "$(date -Is)" >> "$private/attempt"
    echo "ready: primary=$FM_LOCK_INSPECT_PID watcher=$FM_WATCHER_HEALTHY_PID beat=$beat boot=$boot_id pane=$pane"
    exit 0
  fi
  sleep 1
done
echo "failed: no live primary plus fresh watcher within 300s; inspect $private/attempt and the primary pane" >&2
exit 1
