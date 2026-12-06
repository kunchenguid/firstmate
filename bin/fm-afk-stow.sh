#!/usr/bin/env bash
# fm-afk-stow.sh - the opt-in end-of-away stow: decide when an away window's
# work has finished, claim the one stow that window gets, and keep its outcome
# for the return brief.
#
# WHY. Stowing (the stow skill) re-reads the session, so it costs far more once
# the long session's prompt cache has expired. The captain who is away overnight
# would otherwise stow the next evening. Running it the moment the away window's
# work finishes keeps the cache warm. docs/configuration.md "End-of-away stow"
# owns the opt-in flag (config/afk-stow, default off); the supervision host
# (bin/fm-supervision-host.sh) is the only caller of `claim`, and the afk skill
# owns what main does with the hand-off it prints.
#
# IDLE, as this script reads it, means every one of these holds:
#   - config/afk-stow exists;
#   - a valid away record exists (a quiet record is a present captain);
#   - no ordinary worker record is live (bin/fm-afk-contract.sh live-workers);
#   - the wake queue holds no row;
#   - the structured backlog lists no dispatchable queued task
#     (bin/fm-tasks-axi.sh ready). A manual backlog backend, or a read that
#     fails, can never prove that, so it is never idle.
# It never widens authority: it dispatches, merges, and steers nothing, and the
# stow skill itself stays the only owner of what a stow may write.
#
# ONCE PER WINDOW. The per-window marker state/.afk-stow-<entered_epoch> is
# created by `claim` with exclusive-create semantics, so two callers cannot both
# win and a window never stows twice, even when the stow's own turn fails.
# A replaced mandate keeps the original entered_epoch, so it keeps the marker.
# Claiming a new window removes every other window's marker.
#
# Usage:
#   fm-afk-stow.sh due             exit 0 when the window is idle and unclaimed;
#                                  exit 1 otherwise, printing one `not due: <why>`
#                                  line. Changes nothing.
#   fm-afk-stow.sh claim           `due`, then create the marker; exit 0 only for
#                                  the one caller that created it, else exit 1.
#   fm-afk-stow.sh record <text>   add the stow's one-line outcome to the live
#                                  window's marker; exit 1 without a claim.
#   fm-afk-stow.sh outcome <entered_epoch>
#                                  print that window's recorded outcome line, or
#                                  nothing; exit 0 always (the return brief reads it).
# Exit 2 on a usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
HOME_DIR=$(dirname "$STATE")
DATA="${FM_DATA_OVERRIDE:-$HOME_DIR/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$HOME_DIR/config}"
FM_WAKE_QUEUE="${FM_WAKE_QUEUE:-$STATE/.wake-queue}"

# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"

usage() {
  sed -n '/^# Usage:/,/^# Exit 2/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

NOT_DUE=
not_due() {  # <why>
  NOT_DUE=$1
  return 1
}

marker_path() {  # <entered_epoch>
  printf '%s/.afk-stow-%s\n' "$STATE" "$1"
}

# Sets EPOCH to the live away window's entered_epoch; returns 1 with NOT_DUE set
# when there is no valid away record.
window_epoch() {
  fm_afk_contract_away_present "$STATE" || not_due "no away record" || return 1
  "$SCRIPT_DIR/fm-afk-contract.sh" validate >/dev/null 2>&1 || not_due "the away record is unreadable" || return 1
  EPOCH=$("$SCRIPT_DIR/fm-afk-contract.sh" field entered_epoch 2>/dev/null)
  case "$EPOCH" in ''|*[!0-9]*) not_due "the away record has no entry time" || return 1 ;; esac
}

check_due() {
  local ready
  [ -e "$CONFIG/afk-stow" ] || not_due "config/afk-stow is absent" || return 1
  window_epoch || return 1
  [ ! -e "$(marker_path "$EPOCH")" ] || not_due "this window already stowed" || return 1
  [ "$(fm_afk_contract_live_ordinary_workers "$STATE")" = 0 ] || not_due "a worker is live" || return 1
  if [ -e "$FM_WAKE_QUEUE" ]; then
    [ ! -s "$FM_WAKE_QUEUE" ] || not_due "the wake queue holds a row" || return 1
  fi
  fm_backlog_backend_manual "$CONFIG" && { not_due "the backlog is manual, so queued work cannot be read"; return 1; }
  ready=$(FM_HOME="$HOME_DIR" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-tasks-axi.sh" ready 2>/dev/null) \
    || not_due "the backlog could not be read" || return 1
  printf '%s\n' "$ready" | grep -q '^ready: 0 ' || not_due "queued work is dispatchable" || return 1
}

report_not_due() {
  printf 'not due: %s\n' "$NOT_DUE"
  return 1
}

cmd_claim() {
  local marker other
  check_due || report_not_due || return 1
  marker=$(marker_path "$EPOCH")
  for other in "$STATE"/.afk-stow-*; do
    [ -e "$other" ] && [ "$other" != "$marker" ] && rm -f "$other"
  done
  # Exclusive create: the one caller that creates it wins.
  if ! ( set -C; printf 'claimed: %s\n' "$(date +%s)" > "$marker" ) 2>/dev/null; then
    printf 'not due: this window already stowed\n'
    return 1
  fi
}

cmd_record() {
  local marker text
  [ "$#" -eq 1 ] || usage
  window_epoch || { printf 'no away window: %s\n' "$NOT_DUE" >&2; return 1; }
  marker=$(marker_path "$EPOCH")
  [ -f "$marker" ] || { printf 'this window holds no stow claim\n' >&2; return 1; }
  text=$(printf '%s' "$1" | tr '\r\n\t' '   ')
  printf 'outcome: %s\n' "$text" >> "$marker"
}

cmd_outcome() {
  local marker
  [ "$#" -eq 1 ] || usage
  case "$1" in ''|*[!0-9]*) usage ;; esac
  marker=$(marker_path "$1")
  [ -f "$marker" ] && sed -n 's/^outcome: //p' "$marker" | tail -n 1
  return 0
}

main() {
  local cmd=${1:-}
  [ "$#" -gt 0 ] && shift
  case "$cmd" in
    due) [ "$#" -eq 0 ] || usage; check_due || report_not_due ;;
    claim) [ "$#" -eq 0 ] || usage; cmd_claim ;;
    record) cmd_record "$@" ;;
    outcome) cmd_outcome "$@" ;;
    *) usage ;;
  esac
}

main "$@"
