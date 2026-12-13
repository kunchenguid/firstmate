#!/usr/bin/env bash
# Keep one home-scoped watcher arm owned by a process manager, independently of
# the primary harness's turn-end hook. Run this as a foreground user service;
# launchd/systemd owns restarting this process if it itself is killed.
# Usage: FM_HOME=<absolute-home> fm-monitor-watchdog.sh
#   run|status|manager-name|manager-status|render-launchd|render-systemd
#
# Opt-in. config/monitor-watchdog restart-budget=on enables the restart budget.
# Absent file or any other value keeps the one-second re-arm loop with no cap.
# Inline # comments in that file are honoured.
#
# Delays. state/.monitor-watchdog-budget is count=<n> and window_start=<epoch>,
# rewritten atomically. Delays for count 0..4 are 15, 30, 60, 120, 240 seconds
# (465 total). The first arm is free.
#
# Exhaustion. When the fifth delayed re-arm is also unhealthy the guard reports
# outer-guard-restarts budget-exhausted through bin/fm-escalate.sh without --wake
# and then writes state/.monitor-watchdog-escalated (at= and reason=). A failed
# send is not retried. Before a new exhaustion this process climbed to, a
# new persist hold, or a corrupt exhaustion with no marker or after recovery,
# it reports cleared and then budget-exhausted to close a leftover open episode
# first. For a corrupt exhaustion, once any prior episode is closed it records
# the corrupt budget fingerprint in state/.monitor-watchdog-corrupt-pending
# before reporting and removes it once state/.monitor-watchdog-escalated is
# written (or when the budget is cleared or recovers); a relaunch seeing the
# same corrupt budget with that pending file replays the exhaustion without
# closing and reopening the incident. If that cleared report fails before the
# incident ledger records it, the guard stays idle without writing a new
# exhaustion marker, persists the pending exhaustion reason, marker fingerprint
# (or none when no marker exists), and last clearance retry timestamp in
# state/.monitor-watchdog-exhaust-pending so a process relaunch preserves the
# deferred exhaustion and retry bound without re-arming, retries cleared at
# most once per 60 seconds, and emits the new budget-exhausted page and marker
# once cleared succeeds (unless a healthy watcher, window expiry, or removing
# both budget and escalated files cancels it first). If the guard stops after
# removing the old marker and before clearing exhaust-pending, relaunch still
# completes closure and emits the pending page without re-arming. Invalid,
# symlink, directory, corrupt, or mismatched exhaust-pending state fails closed
# and idles without arming or paging until healthy recovery, window expiry (for
# non-directory files), or manual removal. A corrupt budget file is
# exhausted with reason=corrupt unless a healthy watcher is already present, in
# which case the file is dropped with no page. A new marker or persist hold
# makes a leftover marker idle the guard again. While idling on a marker the
# guard prints a rate-limited log line and does not page or wake.
#
# Recovery. budget_reset reports cleared, then removes the marker, then the
# budget file. A healthy watcher still resets the budget count and re-arm
# eligibility when that cleared report fails. The marker stays until cleared
# succeeds, retried at most once per 60 seconds while recovery is observed.
# When recovery leaves a marker behind because cleared failed, the marker
# fingerprint and last clearance retry timestamp are persisted in
# state/.monitor-watchdog-clear-pending so a process relaunch preserves re-arm
# eligibility and the 60-second clearance retry bound. Missing, symlink,
# directory, corrupt, or mismatched pending state fails closed so a relaunch
# with an unexpired marker and no recorded recovery still idles again.
# state/.monitor-watchdog-clear-pending is removed once cleared succeeds, a
# new exhaustion marker is written, a persist hold begins, or the marker is
# removed. A marker with no budget file expires from its at= after 7200
# seconds.
#
# Persist failure. A save or marker write failure sets an in-process hold.
# The guard idles, pages once per hold, prints at most once per 60 seconds,
# and clears the hold on a healthy watcher or a process restart. A healthy
# watcher reports cleared when that hold had paged. A directory at the budget
# path with a healthy watcher does not hold or page. budget_reset does not
# remove a directory at the budget path. A directory at the marker path is a
# write failure. In hold mode the page rate follows how often the watcher flaps.
#
# Clock. A clock that jumps backward by at most 7200 seconds keeps state. A
# window_start or marker at= at most 7200 seconds ahead of now is kept. A start
# more than 7200 seconds ahead is elapsed.
#
# Test seams. FM_TEST_SEAM=1 skips the backoff sleep unless FM_BUDGET_TEST_DELAY
# is set. FM_NOW pins fm_now. FM_BUDGET_CLEAR_RETRY_SECS shortens the cleared
# retry. FM_BUDGET_SAVE_FAIL=1 or state/.budget-save-fail forces a save failure.
# FM_BUDGET_REPORT_FAIL=<state> fails that report unless state/.budget-cleared-ok
# exists. FM_BUDGET_CRASH_AT=after-report exits after the exhaustion report.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME=${FM_HOME:?FM_HOME must name the home this owner watches}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-clock-lib.sh
. "$SCRIPT_DIR/fm-clock-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

WATCH="$SCRIPT_DIR/fm-watch.sh"
ARM="$SCRIPT_DIR/fm-watch-arm.sh"
if [ "${FM_GATE_REFUSE_BYPASS:-}" = 1 ] && [ -n "${FM_TEST_WATCHDOG_ARM:-}" ]; then
  ARM=$FM_TEST_WATCHDOG_ARM
fi
LOCK="$STATE/.monitor-watchdog.lock"
ALERT="$STATE/.monitor-watchdog-alert"
BUDGET="$STATE/.monitor-watchdog-budget"
ESCALATED="$STATE/.monitor-watchdog-escalated"
CORRUPT_PENDING="$STATE/.monitor-watchdog-corrupt-pending"
CLEAR_PENDING="$STATE/.monitor-watchdog-clear-pending"
EXHAUST_PENDING="$STATE/.monitor-watchdog-exhaust-pending"
BUDGET_MAX=5
BUDGET_WINDOW_SECS=7200
BUDGET_COUNT=0
BUDGET_WINDOW_START=
BUDGET_NOTE_AT=0
BUDGET_NOTE_MSG=
BUDGET_HOLD=
BUDGET_HOLD_PAGED=
BUDGET_CLEAR_RETRY_AT=0
BUDGET_CLEAR_PENDING=
BUDGET_EXHAUST_PENDING=
BUDGET_RECOVERED=
BUDGET_CLIMBED=
CHILD=
SLEEP_PID=
CAPTURE=

canonical_home() {
  case "$FM_HOME" in /*) ;; *) echo 'watchdog: FM_HOME must be absolute' >&2; return 2 ;; esac
  (cd -P -- "$FM_HOME" && pwd -P)
}

manager_name() {
  local home sum _
  home=$(canonical_home) || return
  read -r sum _ <<EOF
$(printf '%s' "$home" | cksum)
EOF
  printf 'firstmate-monitor-watchdog-%s\n' "$sum"
}

xml_escape() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
    -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

systemd_escape() {
  sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/%/%%/g'
}

render_launchd() {
  local home label script
  home=$(canonical_home) || return
  label=$(manager_name) || return
  script=$(printf '%s' "$SCRIPT_DIR/fm-monitor-watchdog.sh" | xml_escape)
  home=$(printf '%s' "$home" | xml_escape)
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array>
    <string>/bin/bash</string><string>$script</string><string>run</string>
  </array>
  <key>EnvironmentVariables</key><dict><key>FM_HOME</key><string>$home</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>1</integer>
</dict></plist>
EOF
}

render_systemd() {
  local home name script
  home=$(canonical_home) || return
  name=$(manager_name) || return
  script=$(printf '%s' "$SCRIPT_DIR/fm-monitor-watchdog.sh" | systemd_escape)
  home=$(printf '%s' "$home" | systemd_escape)
  cat <<EOF
[Unit]
Description=Firstmate home watcher owner ($name)
StartLimitIntervalSec=0

[Service]
Type=simple
Environment="FM_HOME=$home"
ExecStart=/bin/bash "$script" run
Restart=always
RestartSec=1s

[Install]
WantedBy=default.target
EOF
}

manager_status() {
  local name unit
  name=$(manager_name) || return
  case "$(uname -s)" in
    Darwin)
      unit="$HOME/Library/LaunchAgents/$name.plist"
      if [ ! -f "$unit" ]; then echo 'manager: uncovered (unit not installed)'; return 1; fi
      if launchctl print "gui/$(id -u)/$name" >/dev/null 2>&1; then
        echo "manager: enabled ($name)"; return 0
      fi ;;
    Linux)
      unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$name.service"
      if [ ! -f "$unit" ]; then echo 'manager: uncovered (unit not installed)'; return 1; fi
      if systemctl --user is-enabled --quiet "$name.service" \
        && systemctl --user is-active --quiet "$name.service"; then
        echo "manager: enabled ($name)"; return 0
      fi ;;
    *) echo 'manager: uncovered (unsupported platform)'; return 1 ;;
  esac
  echo "manager: disabled ($name)"
  return 1
}

watchdog_help() {
  cat <<'EOF'
Usage: FM_HOME=<absolute-home> fm-monitor-watchdog.sh <command>
  run              Foreground home owner; launchd or user systemd restarts it.
  status           Check the identity-matched watcher and fresh beacon.
  manager-name     Print this home's stable service label.
  manager-status   Report enabled, disabled, or uncovered native service.
  render-launchd   Print this home's macOS LaunchAgent plist.
  render-systemd   Print this home's Linux user service.

Install one rendered unit for this home only. On macOS, save render-launchd
as ~/Library/LaunchAgents/$(manager-name).plist, then use launchctl bootstrap
gui/$(id -u) <plist>. On Linux, save render-systemd as
~/.config/systemd/user/$(manager-name).service, run systemctl --user
daemon-reload, then systemctl --user enable --now <unit>. Use manager-status
after installation. Disable only this home's unit with launchctl bootout
gui/$(id -u)/<label> or systemctl --user disable --now <unit>.

Restart budget is off unless config/monitor-watchdog contains restart-budget=on.
The script header owns the delays, window, state files, and escalation path.
EOF
}

budget_trim() {
  local s=$1
  s=${s%%#*}
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

budget_enabled() {
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  local file=$config/monitor-watchdog line key val found=
  [ -f "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(budget_trim "$line")
    [ -n "$line" ] || continue
    case "$line" in
      *=*) ;;
      *) continue ;;
    esac
    key=$(budget_trim "${line%%=*}")
    val=$(budget_trim "${line#*=}")
    case "$key" in
      restart-budget) found=$val ;;
    esac
  done < "$file"
  [ "$found" = on ]
}

budget_uint() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 10 ] || return 1
  printf '%s\n' "$((10#$1))"
}

budget_note() {
  local msg=$1 mode=${2:-rate} now
  now=$(fm_now) || now=0
  now=$(budget_uint "$now") || now=0
  if [ "$BUDGET_NOTE_MSG" = "$msg" ]; then
    if [ "$mode" = once ]; then
      return 0
    fi
    if [ "$now" -ge "$BUDGET_NOTE_AT" ] && [ $((now - BUDGET_NOTE_AT)) -lt 60 ]; then
      return 0
    fi
  fi
  echo "$msg" >&2
  BUDGET_NOTE_MSG=$msg
  BUDGET_NOTE_AT=$now
}

budget_idle_note() {
  local hint=${1:-'remove state/.monitor-watchdog-escalated and state/.monitor-watchdog-budget to clear'}
  local now start=0 at until_at
  now=$(fm_now) || now=0
  now=$(budget_uint "$now") || now=0
  if [ -n "$BUDGET_WINDOW_START" ]; then
    start=$BUDGET_WINDOW_START
  elif [ -f "$ESCALATED" ]; then
    at=$(sed -n 's/^at=//p' "$ESCALATED" | head -n 1)
    start=$(budget_uint "$at") || start=0
  fi
  if [ "$start" -eq 0 ]; then
    start=$now
  fi
  until_at=$((start + BUDGET_WINDOW_SECS))
  budget_note "watchdog: restart budget exhausted; idling until $until_at; $hint" rate
}

budget_delay_secs() {
  local n
  n=$(budget_uint "$1") || n=0
  case "$n" in
    0) printf '15\n' ;;
    1) printf '30\n' ;;
    2) printf '60\n' ;;
    3) printf '120\n' ;;
    4) printf '240\n' ;;
    *) printf '0\n' ;;
  esac
}

budget_load() {
  local count='' window_start='' line key val
  BUDGET_COUNT=0
  BUDGET_WINDOW_START=
  if [ -e "$BUDGET" ] && [ ! -f "$BUDGET" ]; then
    return 1
  fi
  [ -f "$BUDGET" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '') continue ;;
    esac
    case "$line" in
      *=*) ;;
      *) return 2 ;;
    esac
    key=${line%%=*}
    val=${line#*=}
    case "$key" in
      count) count=$val ;;
      window_start) window_start=$val ;;
      *) return 2 ;;
    esac
  done < "$BUDGET"
  count=$(budget_uint "$count") || return 2
  window_start=$(budget_uint "$window_start") || return 2
  BUDGET_COUNT=$count
  BUDGET_WINDOW_START=$window_start
}

budget_clear_retry_secs() {
  local retry=60
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_BUDGET_CLEAR_RETRY_SECS:-}" ]; then
    retry=$(budget_uint "$FM_BUDGET_CLEAR_RETRY_SECS") || retry=60
  fi
  printf '%s\n' "$retry"
}

budget_close_pending() {
  local now retry
  now=$(fm_now) || now=0
  now=$(budget_uint "$now") || now=0
  retry=$(budget_clear_retry_secs)
  if [ "$BUDGET_CLEAR_RETRY_AT" -ne 0 ] \
    && [ "$now" -ge "$BUDGET_CLEAR_RETRY_AT" ] \
    && [ $((now - BUDGET_CLEAR_RETRY_AT)) -lt "$retry" ]; then
    return 1
  fi
  if ! budget_report cleared; then
    BUDGET_CLEAR_RETRY_AT=$now
    BUDGET_CLEAR_PENDING=1
    if [ -f "$ESCALATED" ] && [ ! -L "$ESCALATED" ]; then
      if [ -n "$BUDGET_RECOVERED" ] || budget_read_clear_pending >/dev/null 2>&1; then
        budget_write_clear_pending "$now" || true
      fi
    fi
    budget_note 'watchdog: could not close restart-budget incident' rate
    return 1
  fi
  BUDGET_CLEAR_RETRY_AT=0
  BUDGET_CLEAR_PENDING=
  if [ ! -d "$ESCALATED" ]; then
    rm -f -- "$ESCALATED"
  fi
  budget_clear_clear_pending
  return 0
}

budget_clear_hold() {
  if [ "$BUDGET_HOLD_PAGED" = 1 ]; then
    if budget_report cleared; then
      BUDGET_CLEAR_PENDING=
    else
      BUDGET_CLEAR_PENDING=1
    fi
  fi
  BUDGET_HOLD=
  BUDGET_HOLD_PAGED=
}

budget_hold() {
  local msg=${1:-watchdog: cannot persist restart budget}
  BUDGET_EXHAUST_PENDING=
  budget_clear_exhaust_pending
  BUDGET_RECOVERED=
  budget_clear_clear_pending
  BUDGET_HOLD=persist-failed
  if [ "$BUDGET_HOLD_PAGED" = 1 ]; then
    budget_note "$msg" rate
    return 0
  fi
  if [ -f "$ESCALATED" ] || [ -n "$BUDGET_CLEAR_PENDING" ]; then
    if ! budget_close_pending; then
      return 0
    fi
  else
    budget_report cleared || true
  fi
  budget_note "$msg" rate
  BUDGET_HOLD_PAGED=1
  budget_report budget-exhausted "monitor restart budget persist failed for $FM_HOME" || true
}

budget_save() {
  local tmp
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    if [ "${FM_BUDGET_SAVE_FAIL:-}" = 1 ] || [ -f "$STATE/.budget-save-fail" ]; then
      return 1
    fi
  fi
  if [ -e "$BUDGET" ] && [ ! -f "$BUDGET" ]; then
    return 1
  fi
  tmp=$(mktemp "$STATE/.monitor-watchdog-budget.XXXXXX") || return 1
  if ! printf 'count=%s\nwindow_start=%s\n' "$1" "$2" > "$tmp" \
    || ! mv -f -- "$tmp" "$BUDGET" || [ ! -f "$BUDGET" ]; then
    rm -f -- "$tmp"
    return 1
  fi
}

budget_write_marker() {
  local now=$1 reason=$2 tmp
  if [ -d "$ESCALATED" ]; then
    return 1
  fi
  tmp=$(mktemp "$STATE/.monitor-watchdog-escalated.XXXXXX") || return 1
  if ! printf 'at=%s\nreason=%s\n' "$now" "$reason" > "$tmp" \
    || ! mv -f -- "$tmp" "$ESCALATED" || [ ! -f "$ESCALATED" ]; then
    rm -f -- "$tmp"
    return 1
  fi
}

budget_file_stat() {
  case "$(uname -s)" in
    Darwin) /usr/bin/stat -L -f '%d:%i:%z:%m' "$1" 2>/dev/null ;;
    *) stat -L -c '%d:%i:%s:%Y' "$1" 2>/dev/null ;;
  esac
}

budget_file_fingerprint() {
  local path=$1 st sum='' bytes='' _
  [ -f "$path" ] || return 1
  st=$(budget_file_stat "$path") || return 1
  read -r sum bytes _ <<EOF
$(cksum < "$path" 2>/dev/null)
EOF
  [ -n "$sum" ] && [ -n "$bytes" ] || return 1
  printf '%s:%s:%s\n' "$st" "$sum" "$bytes"
}

budget_corrupt_fingerprint() {
  budget_file_fingerprint "$BUDGET"
}

budget_write_clear_pending() {
  local retry_at=$1 fp tmp
  [ -f "$ESCALATED" ] && [ ! -L "$ESCALATED" ] || return 1
  if budget_is_dir "$CLEAR_PENDING"; then
    return 1
  fi
  retry_at=$(budget_uint "$retry_at") || return 1
  [ "$retry_at" -gt 0 ] || return 1
  fp=$(budget_file_fingerprint "$ESCALATED") || return 1
  tmp=$(mktemp "$STATE/.monitor-watchdog-clear-pending.XXXXXX") || return 1
  if ! printf 'marker=%s\nretry_at=%s\n' "$fp" "$retry_at" > "$tmp" \
    || ! mv -f -- "$tmp" "$CLEAR_PENDING" || [ ! -f "$CLEAR_PENDING" ] || [ -L "$CLEAR_PENDING" ]; then
    rm -f -- "$tmp"
    return 1
  fi
}

budget_clear_clear_pending() {
  if [ -L "$CLEAR_PENDING" ] || { [ -e "$CLEAR_PENDING" ] && [ ! -d "$CLEAR_PENDING" ]; }; then
    rm -f -- "$CLEAR_PENDING"
  fi
}

budget_read_clear_pending() {
  local want st size='' line key val marker='' retry_at='' lines=0 seen_marker=0 seen_retry=0
  [ -f "$ESCALATED" ] && [ ! -L "$ESCALATED" ] || return 1
  [ -f "$CLEAR_PENDING" ] && [ ! -L "$CLEAR_PENDING" ] || return 1
  st=$(budget_file_stat "$CLEAR_PENDING") || return 1
  IFS=: read -r _ _ size _ <<EOF
$st
EOF
  size=$(budget_uint "$size") || return 1
  [ "$size" -gt 0 ] && [ "$size" -le 512 ] || return 1
  want=$(budget_file_fingerprint "$ESCALATED") || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    lines=$((lines + 1))
    [ "$lines" -le 2 ] || return 1
    case "$line" in
      *=*) ;;
      *) return 1 ;;
    esac
    key=${line%%=*}
    val=${line#*=}
    case "$key" in
      marker)
        [ "$seen_marker" -eq 0 ] || return 1
        seen_marker=1
        marker=$val
        ;;
      retry_at)
        [ "$seen_retry" -eq 0 ] || return 1
        seen_retry=1
        retry_at=$val
        ;;
      *) return 1 ;;
    esac
  done < "$CLEAR_PENDING"
  [ "$seen_marker" -eq 1 ] && [ "$seen_retry" -eq 1 ] || return 1
  [ -n "$marker" ] && [ "$marker" = "$want" ] || return 1
  retry_at=$(budget_uint "$retry_at") || return 1
  [ "$retry_at" -gt 0 ] || return 1
  printf '%s\n' "$retry_at"
}

budget_load_clear_pending() {
  local retry_at
  retry_at=$(budget_read_clear_pending) || return 1
  BUDGET_RECOVERED=1
  BUDGET_CLEAR_PENDING=1
  if [ "$BUDGET_CLEAR_RETRY_AT" -eq 0 ] || [ "$retry_at" -gt "$BUDGET_CLEAR_RETRY_AT" ]; then
    BUDGET_CLEAR_RETRY_AT=$retry_at
  fi
}

budget_sync_clear_pending() {
  if [ ! -f "$ESCALATED" ] || [ -L "$ESCALATED" ]; then
    budget_clear_clear_pending
    return 0
  fi
  if [ -n "$BUDGET_RECOVERED" ]; then
    return 0
  fi
  budget_load_clear_pending || true
}

budget_is_dir() {
  [ -d "$1" ] && [ ! -L "$1" ]
}

budget_valid_marker_token() {
  local token=$1 a='' b='' c='' d='' e='' f='' extra='' part
  if [ "$token" = none ]; then
    return 0
  fi
  case "$token" in
    :*|*:) return 1 ;;
  esac
  IFS=: read -r a b c d e f extra <<EOF
$token
EOF
  [ -z "$extra" ] || return 1
  for part in "$a" "$b" "$c" "$d" "$e" "$f"; do
    case "$part" in
      ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#part}" -le 20 ] || return 1
  done
}

# Threat model: $STATE is single-owner 0700 (umask 077), so pre-check -L/-d
# guards plus post-rename -f/!-L checks suffice without GNU-only mv -T.
budget_write_exhaust_pending() {
  local reason=$1 retry_at=$2 marker=none tmp
  case "$reason" in
    exhausted|corrupt) ;;
    *) return 1 ;;
  esac
  if [ -L "$ESCALATED" ] || [ -d "$ESCALATED" ]; then
    return 1
  fi
  if [ -f "$ESCALATED" ]; then
    marker=$(budget_file_fingerprint "$ESCALATED") || return 1
  elif [ -e "$ESCALATED" ]; then
    return 1
  fi
  if [ -d "$EXHAUST_PENDING" ] || [ -L "$EXHAUST_PENDING" ]; then
    return 1
  fi
  retry_at=$(budget_uint "$retry_at") || return 1
  [ "$retry_at" -gt 0 ] || return 1
  tmp=$(mktemp "$STATE/.monitor-watchdog-exhaust-pending.XXXXXX") || return 1
  if ! printf 'reason=%s\nmarker=%s\nretry_at=%s\n' "$reason" "$marker" "$retry_at" > "$tmp" \
    || ! mv -f -- "$tmp" "$EXHAUST_PENDING" || [ ! -f "$EXHAUST_PENDING" ] || [ -L "$EXHAUST_PENDING" ]; then
    rm -f -- "$tmp"
    return 1
  fi
}

budget_clear_exhaust_pending() {
  if [ -L "$EXHAUST_PENDING" ] || { [ -e "$EXHAUST_PENDING" ] && [ ! -d "$EXHAUST_PENDING" ]; }; then
    rm -f -- "$EXHAUST_PENDING"
  fi
}

budget_parse_exhaust_pending() {
  local st size='' line key val reason='' marker='' retry_at='' lines=0
  local seen_reason=0 seen_marker=0 seen_retry=0
  [ -f "$EXHAUST_PENDING" ] && [ ! -L "$EXHAUST_PENDING" ] || return 1
  st=$(budget_file_stat "$EXHAUST_PENDING") || return 1
  IFS=: read -r _ _ size _ <<EOF
$st
EOF
  size=$(budget_uint "$size") || return 1
  [ "$size" -gt 0 ] && [ "$size" -le 512 ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    lines=$((lines + 1))
    [ "$lines" -le 3 ] || return 1
    case "$line" in
      *=*) ;;
      *) return 1 ;;
    esac
    key=${line%%=*}
    val=${line#*=}
    case "$key" in
      reason)
        [ "$seen_reason" -eq 0 ] || return 1
        seen_reason=1
        reason=$val
        ;;
      marker)
        [ "$seen_marker" -eq 0 ] || return 1
        seen_marker=1
        marker=$val
        ;;
      retry_at)
        [ "$seen_retry" -eq 0 ] || return 1
        seen_retry=1
        retry_at=$val
        ;;
      *) return 1 ;;
    esac
  done < "$EXHAUST_PENDING"
  [ "$seen_reason" -eq 1 ] && [ "$seen_marker" -eq 1 ] && [ "$seen_retry" -eq 1 ] || return 1
  case "$reason" in
    exhausted|corrupt) ;;
    *) return 1 ;;
  esac
  budget_valid_marker_token "$marker" || return 1
  retry_at=$(budget_uint "$retry_at") || return 1
  [ "$retry_at" -gt 0 ] || return 1
  printf '%s:%s:%s\n' "$reason" "$retry_at" "$marker"
}

budget_read_exhaust_pending() {
  local want='' parsed reason retry_at marker
  if [ -L "$ESCALATED" ] || [ -d "$ESCALATED" ]; then
    return 1
  fi
  if [ -f "$ESCALATED" ]; then
    want=$(budget_file_fingerprint "$ESCALATED") || return 1
  elif [ -e "$ESCALATED" ]; then
    return 1
  fi
  parsed=$(budget_parse_exhaust_pending) || return 1
  IFS=: read -r reason retry_at marker <<EOF
$parsed
EOF
  if [ -n "$want" ]; then
    [ "$marker" = "$want" ] || return 1
  fi
  printf '%s:%s\n' "$reason" "$retry_at"
}

budget_persist_exhaust_pending() {
  local reason=$1 retry_at=$2 saved=''
  saved=$(budget_read_exhaust_pending 2>/dev/null || true)
  if [ "$saved" = "$reason:$retry_at" ]; then
    return 0
  fi
  budget_write_exhaust_pending "$reason" "$retry_at"
}

budget_sync_exhaust_pending() {
  local parsed reason retry_at clear_retry=''
  if [ -n "$BUDGET_EXHAUST_PENDING" ]; then
    return 0
  fi
  if [ ! -e "$EXHAUST_PENDING" ] && [ ! -L "$EXHAUST_PENDING" ]; then
    return 0
  fi
  if [ ! -e "$BUDGET" ] && [ ! -L "$BUDGET" ] \
    && [ ! -e "$ESCALATED" ] && [ ! -L "$ESCALATED" ]; then
    if budget_is_dir "$EXHAUST_PENDING"; then
      return 1
    fi
    budget_clear_exhaust_pending
    budget_clear_clear_pending
    return 0
  fi
  parsed=$(budget_read_exhaust_pending) || return 1
  IFS=: read -r reason retry_at <<EOF
$parsed
EOF
  BUDGET_EXHAUST_PENDING=$reason
  BUDGET_CLEAR_PENDING=1
  if [ "$BUDGET_CLEAR_RETRY_AT" -eq 0 ] || [ "$retry_at" -gt "$BUDGET_CLEAR_RETRY_AT" ]; then
    BUDGET_CLEAR_RETRY_AT=$retry_at
  fi
  clear_retry=$(budget_read_clear_pending 2>/dev/null || true)
  if [ -n "$clear_retry" ] && [ "$clear_retry" -gt "$BUDGET_CLEAR_RETRY_AT" ]; then
    BUDGET_CLEAR_RETRY_AT=$clear_retry
  fi
}

budget_corrupt_is_replay() {
  local want=$1 saved
  [ -n "$want" ] && [ -f "$CORRUPT_PENDING" ] && [ ! -L "$CORRUPT_PENDING" ] || return 1
  saved=$(sed -n 's/^fingerprint=//p' "$CORRUPT_PENDING" | head -n 1)
  [ -n "$saved" ] && [ "$saved" = "$want" ]
}

budget_write_corrupt_pending() {
  local fp=$1 tmp
  if [ -d "$CORRUPT_PENDING" ]; then
    return 1
  fi
  tmp=$(mktemp "$STATE/.monitor-watchdog-corrupt-pending.XXXXXX") || return 1
  if ! printf 'fingerprint=%s\n' "$fp" > "$tmp" \
    || ! mv -f -- "$tmp" "$CORRUPT_PENDING" || [ ! -f "$CORRUPT_PENDING" ]; then
    rm -f -- "$tmp"
    return 1
  fi
}

budget_clear_corrupt_pending() {
  if [ -L "$CORRUPT_PENDING" ] || { [ -e "$CORRUPT_PENDING" ] && [ ! -d "$CORRUPT_PENDING" ]; }; then
    rm -f -- "$CORRUPT_PENDING"
  fi
}

budget_report() {
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config} state=$1 out rc=0 tmp send=none
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    if [ "${FM_BUDGET_REPORT_FAIL:-}" = "$state" ] \
      && [ ! -f "$STATE/.budget-cleared-ok" ]; then
      printf 'watchdog: escalate %s rc=1 send=failed\n' "$state" >&2
      return 1
    fi
  fi
  tmp=$(mktemp "$STATE/.monitor-watchdog-esc.XXXXXX") || return 1
  if [ "$#" -gt 1 ]; then
    set -- report --subject monitor --signal outer-guard-restarts --state "$state" \
      --text "$2" --detail "home=$FM_HOME"
  else
    set -- report --subject monitor --signal outer-guard-restarts --state "$state" \
      --detail "home=$FM_HOME"
  fi
  FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$config" \
    fm_run_timed 30 bash "$SCRIPT_DIR/fm-escalate.sh" "$@" \
      </dev/null >"$tmp" 2>"$tmp.err" || rc=$?
  out=$(cat "$tmp" 2>/dev/null || true)
  if [ -s "$tmp.err" ]; then
    cat "$tmp.err" >&2
  fi
  rm -f -- "$tmp" "$tmp.err"
  case "$out" in
    *" send="*) send=${out##* send=}; send=${send%% *} ;;
  esac
  if [ "$rc" -eq 124 ]; then
    send=timeout
  fi
  printf 'watchdog: escalate %s rc=%s send=%s %s\n' "$state" "$rc" "$send" "$out" >&2
  [ "$rc" -eq 0 ]
}

budget_reset() {
  local pending=0
  budget_clear_hold
  if [ -f "$ESCALATED" ]; then
    if ! budget_close_pending; then
      pending=1
    fi
  else
    budget_clear_clear_pending
  fi
  if [ ! -d "$BUDGET" ]; then
    rm -f -- "$BUDGET"
  fi
  budget_clear_corrupt_pending
  BUDGET_COUNT=0
  BUDGET_WINDOW_START=
  [ "$pending" -eq 0 ]
}

budget_recover() {
  local saved_retry=''
  BUDGET_EXHAUST_PENDING=
  budget_clear_exhaust_pending
  BUDGET_RECOVERED=1
  BUDGET_CLIMBED=
  budget_reset || true
  if [ -f "$ESCALATED" ] && [ ! -L "$ESCALATED" ] && [ "$BUDGET_CLEAR_RETRY_AT" -gt 0 ]; then
    if ! budget_is_dir "$CLEAR_PENDING"; then
      saved_retry=$(budget_read_clear_pending 2>/dev/null || true)
      if [ "$saved_retry" != "$BUDGET_CLEAR_RETRY_AT" ]; then
        budget_write_clear_pending "$BUDGET_CLEAR_RETRY_AT" || true
      fi
    fi
  fi
}

budget_window_elapsed() {
  local now start
  now=$(fm_now) || return 1
  now=$(budget_uint "$now") || return 1
  start=$(budget_uint "$1") || return 0
  if [ "$now" -lt "$start" ]; then
    [ $((start - now)) -gt "$BUDGET_WINDOW_SECS" ]
    return
  fi
  [ $((now - start)) -ge "$BUDGET_WINDOW_SECS" ]
}

budget_expire_if_needed() {
  local at
  if [ -n "$BUDGET_WINDOW_START" ]; then
    if budget_window_elapsed "$BUDGET_WINDOW_START"; then
      budget_recover
    fi
    return 0
  fi
  if [ -f "$ESCALATED" ]; then
    at=$(sed -n 's/^at=//p' "$ESCALATED" | head -n 1)
    if budget_window_elapsed "$at"; then
      budget_recover
    fi
  fi
}

budget_exhaust() {
  local reason=${1:-exhausted} now need_clear='' corrupt_fp='' corrupt_replay=''
  if [ -f "$ESCALATED" ] && [ -z "$BUDGET_CLIMBED" ] && [ -z "$BUDGET_EXHAUST_PENDING" ] && [ -z "$BUDGET_RECOVERED" ]; then
    budget_clear_corrupt_pending
    return 0
  fi
  if [ "$reason" = corrupt ]; then
    corrupt_fp=$(budget_corrupt_fingerprint) || corrupt_fp=
    if [ ! -f "$ESCALATED" ] && [ -z "$BUDGET_CLIMBED" ] \
      && [ -z "$BUDGET_EXHAUST_PENDING" ] && [ -z "$BUDGET_CLEAR_PENDING" ] \
      && [ -z "$BUDGET_RECOVERED" ] \
      && budget_corrupt_is_replay "$corrupt_fp"; then
      corrupt_replay=1
    fi
  fi
  if [ -n "$BUDGET_CLIMBED" ] || [ -n "$BUDGET_EXHAUST_PENDING" ] \
    || [ -f "$ESCALATED" ] || [ -n "$BUDGET_CLEAR_PENDING" ]; then
    need_clear=1
  elif [ "$reason" = corrupt ] && [ ! -f "$ESCALATED" ] && [ -z "$corrupt_replay" ]; then
    need_clear=1
  fi
  if [ -n "$need_clear" ]; then
    if [ "$BUDGET_CLEAR_RETRY_AT" -gt 0 ]; then
      if ! budget_persist_exhaust_pending "$reason" "$BUDGET_CLEAR_RETRY_AT"; then
        BUDGET_EXHAUST_PENDING=
        budget_clear_corrupt_pending
        budget_hold 'watchdog: cannot persist restart-budget marker'
        return 1
      fi
    fi
    if ! budget_close_pending; then
      BUDGET_EXHAUST_PENDING=$reason
      if ! budget_persist_exhaust_pending "$reason" "$BUDGET_CLEAR_RETRY_AT"; then
        BUDGET_EXHAUST_PENDING=
        budget_clear_corrupt_pending
        budget_hold 'watchdog: cannot persist restart-budget marker'
        return 1
      fi
      budget_note "watchdog: exhaustion deferred until clearance; next retry at $((BUDGET_CLEAR_RETRY_AT + $(budget_clear_retry_secs)))" rate
      return 1
    fi
    BUDGET_CLIMBED=
    BUDGET_EXHAUST_PENDING=
    budget_clear_exhaust_pending
  fi
  if [ "$reason" = corrupt ] && [ -z "$corrupt_replay" ]; then
    if [ ! -f "$BUDGET" ]; then
      budget_clear_corrupt_pending
      return 1
    fi
    corrupt_fp=$(budget_corrupt_fingerprint) || corrupt_fp=
    if [ -z "$corrupt_fp" ] || ! budget_write_corrupt_pending "$corrupt_fp"; then
      budget_hold 'watchdog: cannot persist restart-budget marker'
      return 1
    fi
  fi
  now=$(fm_now) || now=0
  now=$(budget_uint "$now") || now=0
  case "$reason" in
    corrupt)
      budget_note 'watchdog: budget file corrupt' once
      budget_report budget-exhausted "monitor restart budget corrupt for $FM_HOME" || true
      ;;
    *)
      echo 'watchdog: restart budget exhausted' >&2
      budget_report budget-exhausted "monitor restart budget exhausted for $FM_HOME" || true
      ;;
  esac
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ "${FM_BUDGET_CRASH_AT:-}" = after-report ]; then
    echo 'watchdog: crash after exhaustion report' >&2
    exit 1
  fi
  if ! budget_write_marker "$now" "$reason"; then
    BUDGET_HOLD_PAGED=1
    budget_hold 'watchdog: cannot persist restart-budget marker'
    return 1
  fi
  budget_clear_corrupt_pending
  budget_clear_clear_pending
  budget_clear_exhaust_pending
  BUDGET_RECOVERED=
}

budget_backoff_wait() {
  local delay=$1 left
  if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
    budget_recover
    return 0
  fi
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    if [ -n "${FM_BUDGET_TEST_DELAY:-}" ]; then
      delay=$(budget_uint "$FM_BUDGET_TEST_DELAY") || delay=1
    else
      return 0
    fi
  fi
  left=$delay
  while [ "$left" -gt 0 ]; do
    if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
      budget_recover
      return 0
    fi
    sleep 1 &
    SLEEP_PID=$!
    wait "$SLEEP_PID" || true
    SLEEP_PID=
    left=$((left - 1))
  done
}

budget_should_arm() {
  local rc=0
  budget_enabled || return 0
  if [ -n "$BUDGET_HOLD" ]; then
    if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
      budget_clear_hold
    else
      if [ "$BUDGET_HOLD_PAGED" != 1 ]; then
        budget_hold
      else
        budget_note 'watchdog: cannot persist restart budget' rate
      fi
      return 1
    fi
  fi
  if ! budget_sync_exhaust_pending; then
    if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
      if [ -f "$ESCALATED" ]; then
        budget_recover
      else
        budget_clear_exhaust_pending
        budget_clear_clear_pending
      fi
      return 0
    fi
    if ! budget_is_dir "$EXHAUST_PENDING"; then
      budget_load || rc=$?
      case "$rc" in
        1)
          budget_clear_corrupt_pending
          budget_hold
          return 1
          ;;
        2)
          if [ -f "$ESCALATED" ] || [ -L "$ESCALATED" ]; then
            budget_expire_if_needed || return 1
            if [ ! -e "$EXHAUST_PENDING" ] && [ ! -L "$EXHAUST_PENDING" ]; then
              return 0
            fi
          else
            budget_clear_exhaust_pending
            budget_exhaust corrupt || true
            return 1
          fi
          ;;
        0)
          budget_expire_if_needed || return 1
          if [ ! -e "$EXHAUST_PENDING" ] && [ ! -L "$EXHAUST_PENDING" ]; then
            return 0
          fi
          ;;
      esac
    fi
    if budget_is_dir "$EXHAUST_PENDING"; then
      if [ -f "$ESCALATED" ] || [ -L "$ESCALATED" ]; then
        budget_idle_note 'remove state/.monitor-watchdog-escalated, state/.monitor-watchdog-budget, and directory state/.monitor-watchdog-exhaust-pending to clear'
      else
        budget_note 'watchdog: invalid directory state/.monitor-watchdog-exhaust-pending; idling; remove state/.monitor-watchdog-exhaust-pending to clear' rate
      fi
    elif [ -f "$ESCALATED" ] || [ -L "$ESCALATED" ]; then
      budget_idle_note
    else
      budget_note 'watchdog: invalid state/.monitor-watchdog-exhaust-pending; idling; remove state/.monitor-watchdog-exhaust-pending and state/.monitor-watchdog-budget to clear' rate
    fi
    return 1
  fi
  if [ -n "$BUDGET_EXHAUST_PENDING" ]; then
    if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
      budget_recover
      return 0
    fi
    budget_load || rc=$?
    case "$rc" in
      1)
        BUDGET_EXHAUST_PENDING=
        budget_clear_exhaust_pending
        budget_clear_corrupt_pending
        budget_hold
        return 1
        ;;
      2)
        if [ -f "$ESCALATED" ]; then
          budget_expire_if_needed || return 1
          if [ -z "$BUDGET_EXHAUST_PENDING" ]; then
            return 0
          fi
        fi
        ;;
      0)
        budget_clear_corrupt_pending
        if [ ! -f "$BUDGET" ] && [ ! -f "$ESCALATED" ]; then
          BUDGET_EXHAUST_PENDING=
          BUDGET_CLIMBED=
          budget_clear_exhaust_pending
          budget_clear_clear_pending
          return 0
        fi
        budget_expire_if_needed || return 1
        if [ -z "$BUDGET_EXHAUST_PENDING" ]; then
          return 0
        fi
        ;;
    esac
    budget_exhaust "$BUDGET_EXHAUST_PENDING" || true
    return 1
  fi
  budget_sync_clear_pending
  if [ -f "$ESCALATED" ] \
    && fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
    budget_recover
  fi
  budget_load || rc=$?
  case "$rc" in
    1)
      budget_clear_corrupt_pending
      if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
        return 0
      fi
      budget_hold
      return 1
      ;;
    2)
      if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
        if [ -f "$ESCALATED" ]; then
          budget_recover
        else
          rm -f -- "$BUDGET"
          budget_clear_corrupt_pending
          BUDGET_COUNT=0
          BUDGET_WINDOW_START=
          BUDGET_RECOVERED=1
          BUDGET_CLIMBED=
        fi
        return 0
      fi
      if [ -f "$ESCALATED" ] && [ -z "$BUDGET_RECOVERED" ]; then
        budget_clear_corrupt_pending
        budget_expire_if_needed || return 1
      else
        budget_exhaust corrupt || true
      fi
      if [ -f "$ESCALATED" ] && [ -z "$BUDGET_RECOVERED" ] && [ -z "$BUDGET_EXHAUST_PENDING" ]; then
        budget_idle_note
      fi
      return 1
      ;;
  esac
  budget_clear_corrupt_pending
  budget_expire_if_needed || return 1
  if [ -f "$ESCALATED" ] && [ -z "$BUDGET_RECOVERED" ]; then
    budget_idle_note
    return 1
  fi
  return 0
}

budget_after_unhealthy() {
  local delay now window_start new_count rc=0
  budget_enabled || return 0
  budget_load || rc=$?
  case "$rc" in
    1)
      budget_clear_corrupt_pending
      budget_hold
      return 1
      ;;
    2)
      budget_exhaust corrupt || true
      return 1
      ;;
  esac
  budget_clear_corrupt_pending
  budget_expire_if_needed || return 1
  if [ "$BUDGET_COUNT" -ge "$BUDGET_MAX" ]; then
    budget_exhaust || true
    return 1
  fi
  if [ -f "$ESCALATED" ] && [ -z "$BUDGET_RECOVERED" ]; then
    budget_exhaust || true
    return 1
  fi
  delay=$(budget_delay_secs "$BUDGET_COUNT")
  now=$(fm_now) || return 1
  now=$(budget_uint "$now") || return 1
  window_start=${BUDGET_WINDOW_START:-$now}
  new_count=$((BUDGET_COUNT + 1))
  if ! budget_save "$new_count" "$window_start"; then
    budget_hold
    return 1
  fi
  BUDGET_CLIMBED=1
  printf 'watchdog: restart backoff %ss\n' "$delay" >&2
  budget_backoff_wait "$delay"
}

watchdog_alert() {  # <arm-exit-code>
  local arm_rc=$1 page_state=failed tmp prior retry=${FM_MONITOR_ALERT_RETRY_SECS:-60}
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config} summary="Firstmate watcher recovery failed for $FM_HOME"
  case "$retry" in ''|0*|*[!0-9]*) echo 'watchdog: invalid alert retry interval' >&2; return 1 ;; esac
  [ "${#retry}" -le 9 ] || return 1
  if [ -f "$ALERT" ]; then
    prior=$(sed -n 's/.* page=\([^ ]*\).*/\1/p' "$ALERT")
    [ "$prior" != sent ] || return 0
    [ "$(fm_path_age "$ALERT")" -ge "$retry" ] || return 0
  fi
  page_state=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_CONFIG_OVERRIDE="$config" \
    bash "$SCRIPT_DIR/fm-supervise-daemon.sh" page \
      "$summary" "$ALERT" 2>/dev/null) || true
  page_state=${page_state#page: }
  case "$page_state" in sent|failed|pending) ;; *) page_state=failed ;; esac
  tmp=$(mktemp "$STATE/.monitor-watchdog-alert.XXXXXX") || return 1
  if ! printf 'at=%s arm_exit=%s page=%s\n' "$(date +%s)" "$arm_rc" "$page_state" > "$tmp" \
    || ! mv -f -- "$tmp" "$ALERT"; then
    rm -f -- "$tmp"
    return 1
  fi
}

watchdog_cleanup() {
  if [ -n "$SLEEP_PID" ]; then
    kill -TERM "$SLEEP_PID" 2>/dev/null || true
    wait "$SLEEP_PID" 2>/dev/null || true
  fi
  if [ -n "$CHILD" ]; then
    kill -TERM "$CHILD" 2>/dev/null || true
    wait "$CHILD" 2>/dev/null || true
  fi
  [ -z "$CAPTURE" ] || rm -f -- "$CAPTURE"
  fm_lock_release "$LOCK" 2>/dev/null || true
}

watchdog_run() {
  local rc=0 failures=0
  umask 077
  mkdir -p "$STATE" || return 1
  if ! fm_lock_try_acquire "$LOCK"; then
    echo 'watchdog: another owner holds this home' >&2
    return 1
  fi
  trap watchdog_cleanup EXIT
  trap 'exit 0' TERM INT
  while :; do
    if ! budget_should_arm; then
      sleep 1
      continue
    fi
    CAPTURE=$(mktemp "$STATE/.monitor-watchdog-arm.XXXXXX") || return 1
    # This child is never fire-and-forget: the service waits for its complete
    # arm cycle and owns the next one. The watch lock still elects one watcher
    # if a Stop-hook arm or supervision host is active at the same time.
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_WATCH_MANAGED_HOLD=1 \
      bash "$ARM" >"$CAPTURE" 2>&1 &
    CHILD=$!
    while kill -0 "$CHILD" 2>/dev/null; do
      if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
        failures=0
        [ ! -f "$ALERT" ] || rm -f -- "$ALERT"
        if budget_enabled; then
          budget_recover
        fi
      fi
      sleep 1
    done
    wait "$CHILD" || rc=$?
    CHILD=
    if ! fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
      failures=$((failures + 1))
      if [ "$failures" -ge 2 ]; then
        printf 'watchdog: arm exited %s without a healthy successor: %s\n' "$rc" "$(tail -n 1 "$CAPTURE")" >&2
        watchdog_alert "$rc" || echo 'watchdog: could not persist recovery alert' >&2
      fi
      if ! budget_after_unhealthy; then
        rm -f -- "$CAPTURE"
        CAPTURE=
        rc=0
        sleep 1
        continue
      fi
    else
      failures=0
      [ ! -f "$ALERT" ] || rm -f -- "$ALERT"
      if budget_enabled; then
        budget_recover
      fi
    fi
    rm -f -- "$CAPTURE"
    CAPTURE=
    rc=0
    sleep 1
  done
}

watchdog_status() {
  if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
    printf 'watchdog: watcher healthy pid=%s\n' "$FM_WATCHER_HEALTHY_PID"
    return 0
  fi
  echo 'watchdog: no live watcher with a fresh beacon' >&2
  return 1
}

case "${1:-}" in
  run) [ "$#" -eq 1 ] || exit 2; watchdog_run ;;
  status) [ "$#" -eq 1 ] || exit 2; watchdog_status ;;
  manager-name) [ "$#" -eq 1 ] || exit 2; manager_name ;;
  manager-status) [ "$#" -eq 1 ] || exit 2; manager_status ;;
  render-launchd) [ "$#" -eq 1 ] || exit 2; render_launchd ;;
  render-systemd) [ "$#" -eq 1 ] || exit 2; render_systemd ;;
  help|--help|-h) watchdog_help ;;
  *) echo 'usage: FM_HOME=<absolute-home> fm-monitor-watchdog.sh run|status|manager-name|manager-status|render-launchd|render-systemd' >&2; exit 2 ;;
esac
