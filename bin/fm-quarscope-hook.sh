#!/usr/bin/env bash
# QuarScope Harness lifecycle hook receiver for Firstmate workers.
# QuarScope runs this command on each interactive turn and sets
# QUARSCOPE_HOOK_EVENT (turn_start|turn_end) and QUARSCOPE_HOOK_REASON
# (complete|cancelled|error) in its environment, with a JSON line on stdin.
# Firstmate supplies FM_QUARSCOPE_STATE, FM_QUARSCOPE_ID, and
# FM_QUARSCOPE_GEN at launch. turn_start opens the generation-bound busy record;
# turn_end closes it idle, and a completed turn also makes the watcher's
# turn-ended notification. Every failure is swallowed so the hook can never
# break QuarScope's own turn lifecycle.
set -u
cat >/dev/null 2>&1 || true
event=${QUARSCOPE_HOOK_EVENT:-}
reason=${QUARSCOPE_HOOK_REASON:-}
state=${FM_QUARSCOPE_STATE:-}
id=${FM_QUARSCOPE_ID:-}
gen=${FM_QUARSCOPE_GEN:-}
[ -n "$state" ] && [ -n "$id" ] && [ -n "$gen" ] || exit 0
case "$id:$gen" in *[!A-Za-z0-9._:-]*) exit 0 ;; esac
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
busy="$SCRIPT_DIR/fm-busy-event.sh"
case "$event" in
  turn_start)
    "$busy" apply "$state" "$id" busy --gen "$gen" --source quarscope-hook --event user-prompt-submit >/dev/null 2>&1 || true
    ;;
  turn_end)
    case "$reason" in
      complete)
        "$busy" apply "$state" "$id" idle --gen "$gen" --source quarscope-hook --event stop --turn-ended >/dev/null 2>&1 || true
        ;;
      cancelled)
        "$busy" apply "$state" "$id" idle --gen "$gen" --source quarscope-hook --event interrupted >/dev/null 2>&1 || true
        ;;
      *)
        "$busy" apply "$state" "$id" idle --gen "$gen" --source quarscope-hook --event turn-error >/dev/null 2>&1 || true
        ;;
    esac
    ;;
esac
exit 0
