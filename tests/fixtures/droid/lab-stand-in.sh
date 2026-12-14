#!/bin/bash
# Stand-in Droid for tests/fm-droid-secondmate-orca-live-e2e.test.sh: draws
# Droid 1.28.0's borderless idle composer and fires the task-local hooks from
# --settings. The zero-spend rehearsal also drains and acknowledges wakes the way the protocol
# asks a model to. A file named no-stop beside this script makes it never fire
# Stop, which is the failed readiness handshake case; it is a file rather than
# an environment variable because a relaunch runs in the Orca terminal, whose
# environment the caller of fm-control does not reach. FAKE_DROID_LAUNCH_SLEEP
# holds the launch turn busy.
[ "${1:-}" = --version ] && { echo 1.28.0-stand-in; exit 0; }
[ "${1:-}" = exec ] && { echo "Available tools for Lab Stand-in"; exit 0; }
settings='' prompt='' NO_STOP="$(dirname "$0")/no-stop"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --settings) settings=$2; shift 2 ;;
    --auto) shift 2 ;;
    *) prompt=$1; shift ;;
  esac
done
hook() {  # <event> <json>
  local cmd
  cmd=$(jq -r --arg e "$1" '.hooks[$e][0].hooks[0].command // empty' "$settings")
  [ -n "$cmd" ] && printf '%s' "$2" | bash -c "$cmd" >/dev/null 2>&1
}
screen() {  # Droid 1.28.0's borderless composer; after a turn the help row carries the turn timer
  printf '\033[2J\033[H'
  printf ' Auto (High) · allow all commands                            Lab Stand-in (Low)\n\n'
  printf ' >\n\n'
  if [ "${TURNS:-0}" -gt 0 ]; then printf '[⏱ 1s] ? for help\n'; else printf '? for help\n'; fi
  printf 'firstmate\n'
}
turn() {  # <prompt>
  hook UserPromptSubmit "$(jq -nc --arg p "$1" '{hook_event_name:"UserPromptSubmit",prompt:$p}')"
  case "$1" in
    *'Firstmate wake waiting'*) handle_wake ;;
  esac
  sleep 1
  [ "${FIRST:-0}" != 1 ] || sleep "${FAKE_DROID_LAUNCH_SLEEP:-0}"
  TURNS=$(( ${TURNS:-0} + 1 ))
  [ -e "$NO_STOP" ] || hook Stop '{"hook_event_name":"Stop"}'
  screen
}
handle_wake() {
  local err ack inbox
  err=$(bin/fm-wake-drain.sh 2>&1 >>data/wake-log.md) || true
  printf '%s\n' "$err" >> data/wake-log.md
  inbox=$(sed -n "s/^parent_home=//p" .fm-secondmate-parent)/state/$(tr -d "[:space:]" < .fm-secondmate-home).inbox
  mkdir -p "$inbox/handled"
  for m in "$inbox"/*.msg; do [ -e "$m" ] && mv "$m" "$inbox/handled/"; done
  ack=$(printf '%s\n' "$err" | sed -n 's/^WAKE_ACK_REQUIRED:.*\(--ack-through .*\)$/bin\/fm-wake-drain.sh \1/p' | tail -1)
  [ -n "$ack" ] && eval "$ack" >> data/wake-log.md 2>&1
}
screen
[ -n "$prompt" ] && { FIRST=1; turn "$prompt"; FIRST=0; }
while IFS= read -r line; do
  case "$line" in
    /exit) hook SessionEnd '{"hook_event_name":"SessionEnd","reason":"other"}'; exit 0 ;;
    '') screen ;;
    *) turn "$line" ;;
  esac
done
