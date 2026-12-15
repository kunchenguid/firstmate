#!/usr/bin/env bash
# fm-osc7501.sh - worker-side OSC 7501 (Program Status Protocol) reporter.
#
# The protocol (revision 0.4, https://control-codes.page/proposals/osc-7501/)
# lets a program tell its terminal what it is doing: idle, working, blocked,
# done, or error, with a one-line reason. 7501-aware terminals - herdr-core
# (`hc`), the Herdr app, Ghostty, Rex - then show working/blocked/done with no
# screen inference; every other terminal ignores the unknown OSC unharmed.
#
# `arm` runs inside a task pane at launch (fm-spawn stages it into the launch
# command) and decides whether this worker may report:
#
#   1. the pane must have a writable controlling terminal
#   2. the terminal must be KNOWN 7501-aware by its environment
#      (HC_TERMINAL_ID = herdr-core, REX_BLOCK = Rex,
#      TERM_PROGRAM=ghostty); unknown terminals silently do nothing.
#      backend=herdr (old herdr has no protocol support) and backend=t3code
#      (no task tty) never report
#   3. config/osc7501-status must not say off (default on; an unrecognized
#      word warns once per value and reads as off). This gate is read only
#      after the writable-tty and known-aware-terminal checks pass
#   4. the launch must name the executable it runs (--agent-bin); a launch
#      that names none - a raw launch command whose agent fm-spawn cannot
#      establish - never reports
#   5. the harness must not already report natively: Claude Code >= 2.1.295
#      and Pi >= 1.1.0 (herdr discussions #5073/#5106, verified 2026-10-30),
#      codex-cli >= 0.163.0 (openai/codex#52725, first released in
#      rust-v0.163.0, verified 2026-11-01), and Grok >= 1.0.67, Muse Code
#      >= 1.4.11, and omp >= 19.4.6 (the lowest versions verified reporting
#      on Rex, docs/verification/runtime-backends.md) send their own root
#      records; a terminal keeps one root record per pane, so a firstmate
#      record would only replace theirs. The probe runs --agent-bin; one of
#      these harnesses whose version cannot be read counts as native, so no
#      unprobed build shares the root record
#
# `held` is called from inside a natively reporting harness. It is the only
# bridge write for that harness: one blocked root record while the worker
# waits on the captain, retired when that wait ends.
#
# When all of that holds, arm daemonizes `watch`, which polls firstmate's own
# durable signals for the task and emits records to /dev/tty. Activity comes
# from fm_busy_classify (bin/fm-busy-lib.sh owns every source: the busy-state
# record, Cursor's transcript / Muse's session log, or the rendered pane
# fm-backend.sh captures for Grok/Rovo/Agy). With known busy or idle activity,
# the mapping is, in order:
#
#   an open keyed needs-decision or blocked in state/<id>.status
#   (bin/fm-classify-lib.sh owns the fold):
#     needs-decision      -> blocked kind=question
#     blocked             -> blocked kind=permission (kind=auth when the note
#                            names a credential)
#   otherwise the latest status line is captain-held -> blocked kind=question
#   otherwise busy -> working
#   otherwise the latest status line, when it is terminal:
#     failed              -> error
#     done                -> done ("PR ready" when the note has a URL)
#   otherwise idle
#   A paused declaration has no separate mapping; activity decides as above.
#   Unknown activity proves nothing about the worker and nothing about who
#   owns the root record, so it never triggers a heartbeat. Once the bridge
#   has written a record of its own, though, the durable signals alone keep
#   it honest: they fold the same way with idle activity and the result is
#   written once per change - an open decision or standing captain hold
#   still reads blocked, a fresh terminal result reads done/error, and
#   anything else parks at idle - so a working/blocked record cannot
#   outlive the signals that produced it. A done/failed line only counts
#   when it was appended to the status file after the last reading that
#   proved a turn was running; one already standing then belongs to an
#   earlier phase and parks at idle while that turn is still in flight. The
#   exit write drops that check: the agent is gone, so its done/error stands.
#   arm's idle clear is the bridge's own first write, so the watcher it
#   starts owns the root record from launch;
#   a watcher with no write of its own stays silent instead: the root record
#   may belong to a native writer. Harnesses whose activity only resolves
#   busy or unknown (Rovo, Antigravity) thereby still reach idle, blocked,
#   done, and error through the signals.
#
# Records go to the ROOT record (no id) with app=firstmate-<harness> and a
# title of --title, the task's owner-aware tab title fm-spawn resolves
# (fm_backend_task_title, bin/fm-backend-hometag-lib.sh), else the bare task
# id, so `hc get .status` and the app sidebar name the worker. The title is
# display only: nothing reads it back to find a task. A watcher records it in
# its pidfile, so retiring it writes the same title; a pidfile without one was
# written by an older watcher that titled its records fm-<task>, so its
# retirement repeats that title rather than changing a done/error record;
# firstmate's own id=fm attention marks on Rex are a separate supervisor-side
# feature (bin/fm-rex-marks.sh) and compose unchanged. Rex's activity readers
# skip every app=firstmate-* record (bin/backends/rex.sh), so a record this
# bridge wrote never comes back as the activity it reads. The watcher re-emits
# only on change plus a heartbeat (records outlive resends, but a terminal
# that dropped one is repaired). Its lifetime is the agent incarnation: the
# launch runs `disarm` right after the agent command returns, and the watcher
# also exits when its recorded parent - the shell running the launch - dies.
# Either way a final emit keeps done/error and otherwise parks the record at
# idle - including when activity is unknown, provided the watcher has a
# prior write of its own; a TERM/HUP retires it the same way. A watcher can
# also be gone without that write - killed, or TERMed before its trap was
# installed - so retirement (disarm, or a relaunch's arm) always writes that
# same final record itself once the watcher is confirmed gone, before the
# pidfile goes, and a dead watcher's working/blocked record is retired even
# when the next launch arms nothing. One watcher per controlling terminal
# (<state>/.osc7501watch-<tty>): every arm retires the pane's previous
# watcher before any gate, so a relaunch rebinds to the new agent and a
# natively reporting agent never shares the pane with a stale writer. A
# leftover pidfile marks a watcher that may have died without its final
# write and without disarm having run, so once the pane's terminal proves
# 7501-aware arm writes one idle record to clear it - on every relaunch,
# including off and native ones; panes that never armed get no write. When
# all gates pass, that write (or a fresh one when there was nothing to
# clear) is the new watcher's own first record.
#
# Safety: the reporter never reads terminal input or changes terminal modes.
# Eligibility uses passive environment markers only. Every record write is
# one small write() to the
# pane's tty in the output direction - the same channel fm-rex-marks.sh uses -
# so it can never be read as typed input.
#
# Subcommands:
#   arm --task <id> --harness <h> --backend <b> --kind <k> --state <dir>
#       --config <dir> [--target <t>] [--agent-bin <exe>] [--title <text>]
#                                            detect + spawn watcher; exit 0
#   watch --task <id> --kind <k> --state <dir> --harness <h> --parent <pid>
#       [--backend <b> --target <t>] [--owned 1] [--title <text>]
#                                            reporter loop; owned carries
#                                            arm's successful write (internal)
#   held --task <id> --kind <k> --state <dir> --config <dir> --harness <h>
#       [--title <text>]                     waiting-on-the-captain record for
#                                            a natively reporting harness
#   disarm --state <dir>                     retire this terminal's watcher
#
# Test seams: FM_OSC7501_TTY replaces /dev/tty as the output device (a
# regular file then captures exactly what a terminal would receive), and
# FM_OSC7501_INTERVAL/_HEARTBEAT/_PROBE_SECS tune the loop and version probe.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

FM_OSC7501_MSG_MAX=${FM_OSC7501_MSG_MAX:-120}
FM_OSC7501_TITLE_MAX=${FM_OSC7501_TITLE_MAX:-64}
FM_OSC7501_INTERVAL=${FM_OSC7501_INTERVAL:-2}
FM_OSC7501_HEARTBEAT=${FM_OSC7501_HEARTBEAT:-45}
FM_OSC7501_PROBE_SECS=${FM_OSC7501_PROBE_SECS:-3}
FM_OSC7501_APP_MAX=32
FM_OSC7501_AUTH_RE='credential|login|log in|sign[ -]?in|auth|token|password|api key'
FM_OSC7501_CONFIG=osc7501-status
FM_OSC7501_UNKNOWN_PREFIX=.osc7501-gate-

usage() {
  {
    echo "usage: fm-osc7501.sh arm --task <id> --harness <h> --backend <b> --kind <k> --state <dir> --config <dir> [--target <t>] [--agent-bin <exe>] [--title <text>]"
    echo "       fm-osc7501.sh watch --task <id> --kind <k> --state <dir> --harness <h> --parent <pid> [--backend <b> --target <t>] [--title <text>]"
    echo "       fm-osc7501.sh held --task <id> --kind <k> --state <dir> --config <dir> --harness <h> [--title <text>]"
    echo "       fm-osc7501.sh disarm --state <dir>"
  } >&2
  exit 2
}

warn() { printf 'warning: osc7501: %s\n' "$*" >&2; }

task_ok() { # <id>
  case "$1" in '' | .* | *[!A-Za-z0-9._-]*) return 1 ;; esac
  [ "${#1}" -le 64 ]
}

# --- record formatting --------------------------------------------------------

osc_clean() { # <text> -> one line, control characters as spaces
  printf '%s' "$1" | tr '\000-\037\177' ' '
}

osc_b64() { # <text> -> base64 on one line
  printf '%s' "$1" | base64 | tr -d '\n'
}

# osc_seq <state> [kind] [title] [msg] -> one OSC 7501 root report.
# msg/title are clipped and base64-encoded. FM_OSC_APP must name the
# reporting program.
osc_seq() {
  local f="state=$1"
  case "${2:-}" in '') ;; *) f="$f:kind=$2" ;; esac
  f="$f:app=$FM_OSC_APP"
  case "${3:-}" in '') ;; *)
    local t
    t=$(osc_clean "${3:0:$FM_OSC7501_TITLE_MAX}")
    f="$f:title=$(osc_b64 "$t")" ;;
  esac
  case "${4:-}" in '') ;; *)
    local m
    m=$(osc_clean "${4:0:$FM_OSC7501_MSG_MAX}")
    f="$f:msg=$(osc_b64 "$m")" ;;
  esac
  printf '\033]7501;%s\033\134' "$f"
}

# --- gates --------------------------------------------------------------------

# config gate: first non-comment word of config/osc7501-status; absent -> on.
# An unrecognized word warns once per value (marker under the state dir).
osc_gate() { # <config> <state>
  local file="$1/$FM_OSC7501_CONFIG" line word marker
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line#"${line%%[![:space:]]*}"}
    case "$line" in '' | '#'*) continue ;; esac
    word=$(printf '%s' "${line%%[[:space:]]*}" | tr '[:upper:]' '[:lower:]')
    case "$word" in
      on) return 0 ;;
      off) return 1 ;;
    esac
    case "$word" in *[!a-z0-9_-]*) word=invalid ;; esac
    marker="$2/$FM_OSC7501_UNKNOWN_PREFIX$word"
    if [ ! -e "$marker" ]; then
      warn "$file: unknown value; using off (on or off)"
      : >"$marker" 2>/dev/null || true
    fi
    return 1
  done <"$file"
  return 0
}

# known-aware environment: the pane runs inside a terminal whose 7501 support
# is established by its own marker; unknown terminals never report.
osc_env_aware() {
  [ -n "${HC_TERMINAL_ID:-}" ] && return 0
  [ -n "${REX_BLOCK:-}" ] && return 0
  [ "${TERM_PROGRAM:-}" = ghostty ] && return 0
  return 1
}

# --- native reporting ---------------------------------------------------------

# osc_probe_version <bin> -> first x.y.z in `<bin> --version`, bounded by
# FM_OSC7501_PROBE_SECS and run at every launch.
osc_probe_version() { # <bin>
  local rp tmp ver
  rp=$(command -v "$1" 2>/dev/null) || rp=$1
  case "$rp" in /*) ;; *) return 1 ;; esac
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-osc7501.XXXXXX") || return 1
  if fm_run_timed "$FM_OSC7501_PROBE_SECS" "$rp" --version >"$tmp" 2>/dev/null; then
    ver=$(grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' "$tmp" 2>/dev/null | head -1)
  else
    ver=
  fi
  rm -f "$tmp"
  [ -n "${ver:-}" ] || return 1
  printf '%s' "$ver"
}

# osc_version_ge <ver> <floor>
osc_version_ge() {
  local v1 v2 v3 f1 f2 f3 rest
  IFS=. read -r v1 v2 v3 rest <<EOF
$1
EOF
  IFS=. read -r f1 f2 f3 rest <<EOF
$2
EOF
  case "$v1$v2" in *[!0-9]*) return 1 ;; esac
  v3=${v3:-0}; f3=${f3:-0}
  case "$v3$f3" in *[!0-9]*) return 1 ;; esac
  if [ "$v1" -ne "$f1" ]; then [ "$v1" -gt "$f1" ]; return; fi
  if [ "$v2" -ne "$f2" ]; then [ "$v2" -gt "$f2" ]; return; fi
  [ "$v3" -ge "$f3" ]
}

# osc_native <harness> <agent-bin>: 0 when the launched agent reports
# OSC 7501 itself at the probed version (floors: the header's gate 5). A
# harness with a native floor reads as native when its probe fails.
osc_native() {
  local floor ver
  case "$1" in
    claude) floor=2.1.295 ;;
    pi | pi-signed) floor=1.1.0 ;;
    codex) floor=0.163.0 ;;
    grok) floor=1.0.67 ;;
    muse) floor=1.4.11 ;;
    omp) floor=19.4.6 ;;
    *) return 1 ;;
  esac
  ver=$(osc_probe_version "$2") || return 0
  osc_version_ge "$ver" "$floor"
}

# --- signal -> state ----------------------------------------------------------

LIBS_LOADED=0
osc_load_libs() {
  [ "$LIBS_LOADED" = 1 ] && return 0
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh" || return 1
  # shellcheck source=bin/fm-busy-lib.sh
  . "$SCRIPT_DIR/fm-busy-lib.sh" || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh" || return 1
  LIBS_LOADED=1
}

# osc_activity -> busy or idle from fm_busy_classify; 1 when unknown. Backend
# and target let the classifier reach a harness whose only activity source is
# its rendered pane.
osc_activity() { # <harness> <task> <state> [backend] [target]
  local act
  act=$(fm_busy_classify "${4:-}" "${5:-}" "$1" "$2" "$3" 2>/dev/null) || return 1
  act=${act%% *}
  case "$act" in busy | idle) printf '%s' "$act" ;; *) return 1 ;; esac
}

# osc_mark <status-file> -> its line count, the append position a later
# line must pass to be newer than this reading; 0 when absent or empty.
osc_mark() {
  local n
  n=$(grep -c '' "$1" 2>/dev/null) || n=${n:-0}
  printf '%s' "${n:-0}"
}

# osc_plan sets W_STATE, W_KIND, W_MSG from the task's signals and its
# activity. act=unknown folds the same signals as idle - no unproven working
# claim - except that a terminal line then proves the worker finished only
# when it was appended past <busy-mark>, the status file's osc_mark taken
# just after the reading that last proved a turn was running: a done/failed
# standing by then can belong to an earlier phase while the turn that
# superseded it is still in flight. Append order, unlike a whole-second
# stamp, orders a line against a reading in the same second. 0 means no
# line preceded any busy reading.
osc_plan() { # <task> <kind> <state> <busy|idle|unknown> [busy-mark]
  local task=$1 kind=$2 state_dir=$3 act=$4 busy_mark=${5:-0} file line verb note held at
  file="$state_dir/$task.status"
  W_STATE=
  W_KIND=
  W_MSG=
  W_NOTE=
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  line=$(status_open_decisions "$file" "$kind" 2>/dev/null | tail -n 1)
  verb=$(printf '%s' "$line" | cut -f2)
  note=$(printf '%s' "$line" | cut -f3- | tr '\t\r\n' '   ')
  case "$verb" in
    needs-decision)
      W_STATE=blocked
      W_KIND=question
      W_NOTE=$note
      W_MSG="Needs your decision: $note"
      return 0
      ;;
    blocked)
      W_STATE=blocked
      W_KIND=permission
      if printf '%s' "$note" | grep -Eiq "$FM_OSC7501_AUTH_RE"; then W_KIND=auth; fi
      W_NOTE=$note
      W_MSG="Blocked: $note"
      return 0
      ;;
  esac
  line=$(last_status_line "$file" 2>/dev/null)
  verb=$(status_line_verb "$line" 2>/dev/null) || verb=
  note=$(status_line_note "$line" 2>/dev/null) || note=
  note=$(printf '%s' "$note" | tr '\t\r\n' '   ')
  if [ "$verb" = "$held" ]; then
    W_STATE=blocked
    W_KIND=question
    W_NOTE=$note
    W_MSG="Needs your decision: $note"
    return 0
  fi
  if [ "$act" = busy ]; then
    W_STATE=working
    return 0
  fi
  case "$verb" in
    failed | done)
      if [ "$act" = unknown ] && [ "$busy_mark" -gt 0 ] 2>/dev/null; then
        at=$(grep -nxF -- "$line" "$file" 2>/dev/null | tail -n 1 | cut -d: -f1)
        [ "${at:-0}" -gt "$busy_mark" ] 2>/dev/null || { W_STATE=idle; return 0; }
      fi
      if [ "$verb" = failed ]; then
        W_STATE=error
        W_MSG="Failed: $note"
      else
        W_STATE='done'
        case "$note" in
          *https://*) W_MSG="PR ready: $note" ;;
          *) W_MSG="Done: $note" ;;
        esac
      fi
      return 0
      ;;
  esac
  W_STATE=idle
}

# --- watcher ------------------------------------------------------------------

# final record before exit: the agent is gone, so no turn is in flight and
# its latest done/error is its outcome whatever activity last read; keep that
# result and park everything else at idle. Unknown activity does not silence
# it - its own working/blocked must never outlive the agent - but a watcher
# that never wrote stays silent, leaving a possible native owner of the root
# record untouched.
osc_final() {
  if [ -z "${last:-}" ] \
    && ! osc_activity "$WATCH_HARNESS" "$WATCH_TASK" "$WATCH_STATE" "$WATCH_BACKEND" "$WATCH_TARGET" >/dev/null; then
    return 0
  fi
  osc_plan "$WATCH_TASK" "$WATCH_KIND" "$WATCH_STATE" idle
  case "$W_STATE" in
    done | error) ;;
    *) W_STATE=idle W_KIND='' W_MSG='' ;;
  esac
  printf '%s' "$(osc_seq "$W_STATE" "$W_KIND" "$WATCH_TITLE" "$W_MSG")" >&3 2>/dev/null
}

osc_watch() { # --task --kind --state --harness [--backend] [--target] [--owned 1] [--title] --parent
  local opt title=''
  WATCH_TASK=
  WATCH_KIND=
  WATCH_STATE=
  WATCH_HARNESS=
  WATCH_BACKEND=
  WATCH_TARGET=
  WATCH_PARENT=
  WATCH_OWNED=
  while [ $# -gt 0 ]; do
    opt=$1
    shift
    case "$opt" in
      --task) WATCH_TASK=$1 ;;
      --kind) WATCH_KIND=$1 ;;
      --state) WATCH_STATE=$1 ;;
      --harness) WATCH_HARNESS=$1 ;;
      --backend) WATCH_BACKEND=$1 ;;
      --target) WATCH_TARGET=$1 ;;
      --parent) WATCH_PARENT=$1 ;;
      --owned) WATCH_OWNED=$1 ;;
      --title) title=$1 ;;
      *) usage ;;
    esac
    shift
  done
  task_ok "$WATCH_TASK" || exit 0
  case "$WATCH_PARENT" in '' | *[!0-9]*) exit 0 ;; esac
  [ -d "$WATCH_STATE" ] || exit 0
  WATCH_KIND=${WATCH_KIND:-ship}
  FM_OSC_APP="firstmate-$WATCH_HARNESS"
  FM_OSC_APP="${FM_OSC_APP:0:$FM_OSC7501_APP_MAX}"
  WATCH_TITLE=${title:-$WATCH_TASK}
  local dev=${FM_OSC7501_TTY:-/dev/tty} hb=0 hb_ticks last='' seq act busy_mark=0
  [ "$WATCH_OWNED" = 1 ] && last=$(osc_seq idle '' "$WATCH_TITLE" '')
  exec 3>>"$dev" 2>/dev/null || exit 0
  osc_load_libs || exit 0
  trap 'osc_final; exit 0' TERM INT HUP
  [ "${FM_OSC7501_INTERVAL:-1}" -ge 1 ] 2>/dev/null || FM_OSC7501_INTERVAL=1
  hb_ticks=$((FM_OSC7501_HEARTBEAT / FM_OSC7501_INTERVAL))
  [ "$hb_ticks" -ge 1 ] || hb_ticks=1
  while :; do
    if ! kill -0 "$WATCH_PARENT" 2>/dev/null; then
      osc_final
      break
    fi
    if act=$(osc_activity "$WATCH_HARNESS" "$WATCH_TASK" "$WATCH_STATE" "$WATCH_BACKEND" "$WATCH_TARGET"); then
      [ "$act" = busy ] && busy_mark=$(osc_mark "$WATCH_STATE/$WATCH_TASK.status")
      osc_plan "$WATCH_TASK" "$WATCH_KIND" "$WATCH_STATE" "$act"
      seq=$(osc_seq "$W_STATE" "$W_KIND" "$WATCH_TITLE" "$W_MSG")
      if [ "$seq" != "$last" ]; then
        printf '%s' "$seq" >&3 2>/dev/null
        last=$seq
        hb=0
      else
        hb=$((hb + 1))
        if [ "$hb" -ge "$hb_ticks" ]; then
          printf '%s' "$seq" >&3 2>/dev/null
          hb=0
        fi
      fi
    else
      hb=0
      # Unknown activity cannot prove the root record is still the bridge's,
      # so there is no hold and no heartbeat. While the bridge's own last
      # write stands, keep it honest: fold the durable signals alone (no
      # unproven working claim) and write the result once per change,
      # retiring whatever they no longer justify. A done/failed line still
      # has to be appended after the last reading that proved a turn was
      # running.
      if [ -n "$last" ]; then
        osc_plan "$WATCH_TASK" "$WATCH_KIND" "$WATCH_STATE" unknown "$busy_mark"
        seq=$(osc_seq "$W_STATE" "$W_KIND" "$WATCH_TITLE" "$W_MSG")
        if [ "$seq" != "$last" ]; then
          printf '%s' "$seq" >&3 2>/dev/null
          last=$seq
        fi
      fi
    fi
    sleep "$FM_OSC7501_INTERVAL" 2>/dev/null &
    wait $! 2>/dev/null
  done
}

# --- arm / disarm -------------------------------------------------------------

# osc_tty_key -> pidfile key naming this process's controlling terminal (the
# device /dev/tty opens), or the FM_OSC7501_TTY stand-in; 1 without one.
osc_tty_key() {
  local key
  if [ -n "${FM_OSC7501_TTY:-}" ]; then
    key=$FM_OSC7501_TTY
  else
    key=$(ps -o tty= -p "$$" 2>/dev/null) || return 1
    key=${key//[[:space:]]/}
  fi
  case "$key" in '' | *'?'*) return 1 ;; esac
  key=${key#/dev/}
  printf '%s' "${key//\//_}"
}

# osc_gone <pid> <ticks>: 0 once <pid> has exited, polling every 0.1s.
osc_gone() {
  local i=0
  while kill -0 "$1" 2>/dev/null; do
    [ "$i" -ge "$2" ] && return 1
    sleep 0.1
    i=$((i + 1))
  done
}

# The final record retirement writes for a watcher it has confirmed gone -
# exactly osc_final's emit: the signals fold with idle activity, done/error
# survive, everything else parks at idle. The pidfile proves the record is
# the bridge's own.
osc_dead_final() { # <task> <kind> <harness> <state> [title]
  local wtask=$1 wkind=$2 wharness=$3 wstate=$4 wtitle=${5:-} dev
  task_ok "$wtask" || return 0
  osc_load_libs || return 0
  FM_OSC_APP="firstmate-$wharness"
  FM_OSC_APP="${FM_OSC_APP:0:$FM_OSC7501_APP_MAX}"
  FM_OSC_APP="${FM_OSC_APP%-}"
  osc_plan "$wtask" "${wkind:-ship}" "$wstate" idle
  case "$W_STATE" in
    done | error) ;;
    *) W_STATE=idle W_KIND='' W_MSG='' ;;
  esac
  dev=${FM_OSC7501_TTY:-/dev/tty}
  printf '%s' "$(osc_seq "$W_STATE" "$W_KIND" "${wtitle:-$wtask}" "$W_MSG")" >>"$dev" 2>/dev/null || true
}

# osc_retire <pidfile> <state>: stop the watcher it records - TERM a live
# one, killing it when it is still busy past the grace so it can never write
# after the next owner - and once it is confirmed gone, by whatever route,
# write its final record and forget it. Whether the watcher managed its own
# final write is never inferred: a repeat of it is identical and harmless.
# Returns 1, keeping the pidfile, when the watcher survives.
osc_retire() {
  local opid='' wtask='' wharness='' wkind='' wtitle=''
  [ -f "$1" ] || return 0
  read -r opid wtask _ wharness wkind wtitle <"$1" 2>/dev/null || true
  [ -n "$wtitle" ] || wtitle="fm-$wtask"
  case "$opid" in '' | *[!0-9]*) opid='' ;; esac
  if [ -n "$opid" ] && kill -0 "$opid" 2>/dev/null \
    && ps -o command= -p "$opid" 2>/dev/null | grep -q 'fm-osc7501\.sh'; then
    kill "$opid" 2>/dev/null || true
    if ! osc_gone "$opid" 50; then
      kill -KILL "$opid" 2>/dev/null || true
      osc_gone "$opid" 10 || return 1
    fi
  fi
  osc_dead_final "$wtask" "$wkind" "$wharness" "$2" "$wtitle"
  rm -f "$1"
}

osc_disarm() { # --state <dir>
  local opt state=''
  while [ $# -gt 0 ]; do
    opt=$1
    shift
    case "$opt" in
      --state) state=$1 ;;
      *) usage ;;
    esac
    shift
  done
  [ -d "$state" ] || exit 0
  local key
  key=$(osc_tty_key) || exit 0
  osc_retire "$state/.osc7501watch-$key" "$state"
  exit 0
}

osc_arm() { # --task --harness --backend --kind --state --config [--target] [--agent-bin] [--title]
  local opt task='' harness='' backend='' kind='' state='' config='' target='' agent_bin='' title=''
  while [ $# -gt 0 ]; do
    opt=$1
    shift
    case "$opt" in
      --task) task=$1 ;;
      --harness) harness=$1 ;;
      --backend) backend=$1 ;;
      --kind) kind=$1 ;;
      --state) state=$1 ;;
      --config) config=$1 ;;
      --target) target=$1 ;;
      --agent-bin) agent_bin=$1 ;;
      --title) title=$1 ;;
      *) usage ;;
    esac
    shift
  done
  task_ok "$task" || exit 0
  [ -d "$state" ] || exit 0
  title=${title:-$task}
  kind=${kind:-ship}
  local key pidfile
  key=$(osc_tty_key) || exit 0
  pidfile="$state/.osc7501watch-$key"
  # a leftover pidfile marks a watcher that may have died without its final
  # write, leaving its record standing on this pane
  local had_watcher=''
  [ -f "$pidfile" ] && had_watcher=1
  osc_retire "$pidfile" "$state" || exit 0
  # a pane without a writable tty can never report
  local dev=${FM_OSC7501_TTY:-/dev/tty}
  [ -w "$dev" ] || exit 0
  case "$backend" in herdr | t3code) exit 0 ;; esac
  osc_env_aware || exit 0
  FM_OSC_APP="firstmate-$harness"
  FM_OSC_APP="${FM_OSC_APP:0:$FM_OSC7501_APP_MAX}"
  # a leftover only a previous watcher could have written is the bridge's
  # own to retire, whatever the new launch is - a fresh worker, a natively
  # reporting agent, or reporting switched off. Panes that never armed stay
  # untouched.
  local owned=''
  if [ -n "$had_watcher" ]; then
    printf '%s' "$(osc_seq idle '' "$title" '')" >>"$dev" 2>/dev/null && owned=1
  fi
  osc_gate "$config" "$state" || exit 0
  # a natively reporting agent never sees a competing record
  [ -n "$agent_bin" ] || exit 0
  osc_native "$harness" "$agent_bin" && exit 0
  # every gate passed, so this pane's reporting belongs to the bridge: this
  # write is the one the new watcher inherits as its own first record
  if [ -z "$owned" ]; then
    printf '%s' "$(osc_seq idle '' "$title" '')" >>"$dev" 2>/dev/null && owned=1
  fi
  FM_OSC7501_WATCHER=1 nohup bash "$SCRIPT_DIR/fm-osc7501.sh" watch \
    --task "$task" --kind "$kind" --state "$state" --harness "$harness" \
    --backend "$backend" --target "$target" --owned "$owned" --title "$title" \
    --parent "$PPID" </dev/null >/dev/null 2>&1 &
  # the title is last: it may hold spaces, and read gives the rest of the line
  # to its last name
  printf '%s %s %s %s %s %s\n' "$!" "$task" "$$" "$harness" "$kind" "$title" >"$pidfile" 2>/dev/null || true
  exit 0
}

# osc_held: the only bridge write for a harness that reports OSC 7501 itself.
# One blocked root record while the worker waits on the captain, retired when
# that wait ends. Calls for one task serialize on a per-task lock, so an older
# call cannot write blocked after a newer one retired the record. Always exits 0.
osc_held() { # --task --kind --state --config --harness [--title]
  local opt task='' kind='' state='' config='' harness='' title='' line lock
  local backend=tmux window='' dev marker seq act i got recs key
  while [ $# -gt 0 ]; do
    opt=$1
    shift
    case "$opt" in
      --task) task=$1 ;;
      --kind) kind=$1 ;;
      --state) state=$1 ;;
      --config) config=$1 ;;
      --harness) harness=$1 ;;
      --title) title=$1 ;;
      *) usage ;;
    esac
    shift
  done
  task_ok "$task" || exit 0
  [ -d "$state" ] || exit 0
  title=${title:-$task}
  if [ -f "$state/$task.meta" ] && [ ! -L "$state/$task.meta" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        backend=*) backend=${line#backend=} ;;
        window=*) window=${line#window=} ;;
      esac
    done <"$state/$task.meta"
  fi
  case "$backend" in herdr | t3code) exit 0 ;; esac
  osc_env_aware || exit 0
  osc_gate "$config" "$state" || exit 0
  dev=${FM_OSC7501_TTY:-/dev/tty}
  [ -w "$dev" ] || exit 0
  # Below the native floor the bridge watcher armed for this pane owns its
  # root record, so a second writer would only compete with it.
  key=$(osc_tty_key) || exit 0
  [ ! -f "$state/.osc7501watch-$key" ] || exit 0
  osc_load_libs || exit 0
  # shellcheck source=bin/fm-wake-lib.sh
  FM_STATE_OVERRIDE="$state" . "$SCRIPT_DIR/fm-wake-lib.sh" || exit 0
  lock="$state/.osc7501held-$task.lock"
  fm_lock_acquire_wait_bounded "$lock" 10 || exit 0
  trap 'fm_lock_release "$lock"' EXIT
  FM_OSC_APP="firstmate-$harness"
  FM_OSC_APP="${FM_OSC_APP:0:$FM_OSC7501_APP_MAX}"
  osc_plan "$task" "${kind:-ship}" "$state" idle
  marker="$state/.osc7501held-$task"
  if [ "$W_STATE" = blocked ]; then
    W_NOTE=${W_NOTE%"${W_NOTE##*[![:space:]]}"}
    seq=$(osc_seq blocked "$W_KIND" "$title" "$task: $W_NOTE")
    : >"$marker" 2>/dev/null || true
    printf '%s' "$seq" >>"$dev" 2>/dev/null || { rm -f "$marker"; exit 0; }
    if [ "$backend" = rex ] && fm_backend_source rex && fm_backend_rex_parse_target "$window"; then
      i=0
      while [ "$i" -lt 3 ]; do
        sleep 0.5
        recs=$(fm_backend_rex_status_records "$window" 2>/dev/null) || break
        got=$(printf '%s' "$recs" | jq -r '[.[] | select(.id == null)] | first | "\(.state // "")\t\(.app // "")"' 2>/dev/null) || break
        [ "$got" = "blocked"$'\t'"$FM_OSC_APP" ] && break
        # the decision may have been answered, or a newer call retired this
        # record, while the retry waited: write only what is still open
        [ -f "$marker" ] || break
        osc_plan "$task" "${kind:-ship}" "$state" idle
        [ "$W_STATE" = blocked ] || break
        W_NOTE=${W_NOTE%"${W_NOTE##*[![:space:]]}"}
        seq=$(osc_seq blocked "$W_KIND" "$title" "$task: $W_NOTE")
        printf '%s' "$seq" >>"$dev" 2>/dev/null || break
        i=$((i + 1))
      done
    fi
  elif [ -f "$marker" ]; then
    rm -f "$marker"
    act=$(osc_activity "$harness" "$task" "$state" "$backend" "$window") || act=
    if [ "$act" != busy ]; then
      printf '%s' "$(osc_seq idle '' "$title" '')" >>"$dev" 2>/dev/null || true
    fi
  fi
  exit 0
}

case "${1:-}" in
  -h | --help | help)
    sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'
    exit 0 ;;
  arm)
    shift
    osc_arm "$@" ;;
  watch)
    shift
    osc_watch "$@" ;;
  disarm)
    shift
    osc_disarm "$@" ;;
  held)
    shift
    osc_held "$@" ;;
  *) usage ;;
esac
