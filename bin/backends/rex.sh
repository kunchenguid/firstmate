#!/usr/bin/env bash
# bin/backends/rex.sh - the Rex session-provider adapter (EXPERIMENTAL).
#
# Rex (https://www.superlogical.com/rex) is a terminal multiplexer whose
# hierarchy is server > session > window (a tab) > block (a pane). Rex is a
# session provider ONLY: the worktree provider stays treehouse. Modeled on
# bin/backends/paseo.sh for CLI mechanics and home-scoped names, with the
# Herdr adapter's recovery-grade control plane. Sourced only through
# bin/fm-backend.sh's fm_backend_source in normal operation; the unit tests
# source it directly. docs/rex-backend.md owns the user-facing contract and
# docs/verification/runtime-backends.md#rex the live evidence.
#
# Container shape: ONE window (tab) PER TASK, created focus-safe with
# `window new --focus=false`. When Firstmate itself runs directly inside a Rex
# block (TERM_PROGRAM=rex with REX_BLOCK, resolved by the server), every task
# tab goes into that launcher session. Otherwise, and for a secondmate's own
# home, the tab goes into ONE session per home labeled with the home tag
# (bin/fm-backend-hometag-lib.sh), adopted when exactly one session carries
# that label, created once when none does, and refused when several do. A
# created session's first window becomes the first task's tab, and cleanup
# kills that per-home session once its last window closes. `rex window new`
# rather than `rex run` opens the tab because `rex run` requires a command
# and a task tab is an ordinary login shell that spawn then drives.
#
# Target string shape: "<session-uuid>:<block-uuid>". Rex ids carry their own
# colon (`session:<uuid>`, `block:<uuid>`), so the recorded target strips both
# prefixes and the adapter re-adds them for every CLI call. The prefixed ids
# are also recorded as rex_session_id/rex_window_id/rex_block_id, plus the
# server endpoint as rex_server (bin/fm-spawn.sh writes them; bin/fm-backend.sh
# validates them).
#
# ROUTING AUTHORITY: the immutable block id. Rex never reuses an id, so the
# recorded id names exactly one block for its whole life and nothing else
# afterwards; labels are mutable and non-unique and are used only for the
# human (`fm-<id>` window labels), for duplicate refusal, and for list_live
# discovery (the home-scoped block label). Every call passes an explicit
# `-s <session-id>` and `-b <block-id>`: without -s the CLI defaults to the
# session containing the caller's block.
#
# Exit codes (verified live, docs/rex-backend.md): 0 ok, 2 invalid command
# line, 3 target not found (or an ambiguous label, which full ids never are),
# 4 server unreachable. Passive reads pass --autostart=false so a probe never
# starts a server; spawn, cleanup, and the control plane's absence recheck let
# the CLI start a missing personal server so it can prove whether the recorded
# block restored as a shell or is authoritatively missing.
# FM_BACKEND_REX_NO_AUTOSTART=1 withholds that start (fm_backend_rex_cli).
#
# Viewport: Rex has no viewport-only read, so the visible viewport is DERIVED
# as the last `size.rows` lines of the styled `format` read, which always ends
# with the full screen grid (blank rows included); an alternate-screen
# program's grid is the screen alone, so the derivation holds on both screens;
# a resize landing between the two reads can skew it by the size difference.
# The same read carries the cursor position (fm_backend_rex_screen_read).
#
# Requires: rex (the CLI shipped inside the Rex server bundle, which Rex puts
# on REX_BIN_DIR rather than PATH; see fm_backend_rex_bin) and jq. Bootstrap
# checks them through fm_backend_required_tools only when rex is the resolved
# backend; this adapter gates them again, plus the server API revision,
# before spawning.

FM_BACKEND_REX_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_BACKEND_REX_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# shellcheck source=bin/fm-backend-hometag-lib.sh
. "$FM_BACKEND_REX_ROOT/bin/fm-backend-hometag-lib.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$FM_BACKEND_REX_ROOT/bin/fm-composer-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$FM_BACKEND_REX_ROOT/bin/fm-agent-process-lib.sh"
# shellcheck source=bin/fm-transition-lib.sh
. "$FM_BACKEND_REX_ROOT/bin/fm-transition-lib.sh"

# Verified floor: the API revision the live verification ran against.
FM_BACKEND_REX_MIN_API=5
# An unviewed block is 80x24, which wraps harness TUIs far more than any real
# viewer; every task block is resized to this right after it is created. A
# client that later views the block takes ownership and applies its own size.
FM_BACKEND_REX_COLUMNS=${FM_BACKEND_REX_COLUMNS:-200}
FM_BACKEND_REX_ROWS=${FM_BACKEND_REX_ROWS:-50}
FM_BACKEND_REX_BUNDLE_BIN="${FM_BACKEND_REX_BUNDLE_BIN:-$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex}"

# fm_backend_rex_bin: the running server's own CLI first. Rex exports
# REX_BIN_DIR into every block and prepends it only for --shell=none commands,
# because shell startup files commonly reset PATH; then PATH, then the server
# bundle path.
fm_backend_rex_bin() {
  local found
  if [ -n "${REX_BIN_DIR:-}" ] && [ -x "$REX_BIN_DIR/rex" ]; then
    printf '%s' "$REX_BIN_DIR/rex"
    return 0
  fi
  if found=$(command -v rex 2>/dev/null) && [ -n "$found" ]; then
    printf '%s' "$found"
    return 0
  fi
  if [ -x "$FM_BACKEND_REX_BUNDLE_BIN" ]; then
    printf '%s' "$FM_BACKEND_REX_BUNDLE_BIN"
    return 0
  fi
  return 1
}

fm_backend_rex_tool_check() {
  fm_backend_rex_bin >/dev/null 2>&1 || {
    echo "error: backend=rex selected but the 'rex' CLI was not found at \$REX_BIN_DIR/rex, on PATH, or at $FM_BACKEND_REX_BUNDLE_BIN (https://www.superlogical.com/rex)" >&2
    return 1
  }
  command -v jq >/dev/null 2>&1 || {
    echo "error: backend=rex selected but 'jq' is not installed (required to parse rex's JSON output)" >&2
    return 1
  }
  return 0
}

# fm_backend_rex_cli: one CLI call that may start a missing personal server,
# unless FM_BACKEND_REX_NO_AUTOSTART=1 prevents calls from starting one. A remote second mate's host-local control plane sets it
# (bin/fm-remote-secondmate-control.sh): there an automatic start creates an
# exit-empty server, and only remote readiness may start the persistent one.
fm_backend_rex_cli() {  # <rex-args...>
  local bin
  bin=$(fm_backend_rex_bin) || return 1
  if [ "${FM_BACKEND_REX_NO_AUTOSTART:-}" = 1 ]; then
    "$bin" --autostart=false "$@"
  else
    "$bin" "$@"
  fi
}

# fm_backend_rex_read: one CLI call that never starts a server; an unreachable
# server exits 4 instead.
fm_backend_rex_read() {  # <rex-args...>
  local bin
  bin=$(fm_backend_rex_bin) || return 1
  "$bin" --autostart=false "$@"
}

# fm_backend_rex_failure_class: classify a failed call from its exit status
# and stderr. `missing` is a structured not-found; an ambiguous match (also
# exit 3) cannot happen for a full id and reads as an error.
fm_backend_rex_failure_class() {  # <rc> <stderr> -> missing|unreachable|error
  case "$1" in
    3)
      case "$2" in
        *"not found"*) printf 'missing' ;;
        *) printf 'error' ;;
      esac
      ;;
    4) printf 'unreachable' ;;
    *) printf 'error' ;;
  esac
}

# fm_backend_rex_version_check: refuse a missing CLI, or a CLI or server below
# the verified API revision. With `start` (the default, spawn path only) the
# server read may start a missing personal server; with `read` it never does.
fm_backend_rex_version_check() {  # [start|read]
  local raw client_api status server_api call=fm_backend_rex_cli
  [ "${1:-start}" != read ] || call=fm_backend_rex_read
  fm_backend_rex_tool_check || return 1
  raw=$("$call" version 2>/dev/null) || {
    echo "error: 'rex version' failed; is Rex installed correctly?" >&2
    return 1
  }
  client_api=$(printf '%s\n' "$raw" | sed -n 's/^api: revision \([0-9][0-9]*\).*/\1/p' | head -1)
  case "$client_api" in
    ''|*[!0-9]*)
      echo "error: could not parse an API revision from 'rex version'; refusing to use an unverified rex build" >&2
      return 1
      ;;
  esac
  if [ "$client_api" -lt "$FM_BACKEND_REX_MIN_API" ]; then
    echo "error: the rex CLI speaks API revision $client_api, older than the verified minimum $FM_BACKEND_REX_MIN_API; update Rex before using backend=rex" >&2
    return 1
  fi
  status=$("$call" api call server.status 2>/dev/null) || {
    echo "error: the Rex server could not be reached or started ('rex api call server.status' failed); see docs/rex-backend.md 'Setup'" >&2
    return 1
  }
  server_api=$(printf '%s' "$status" | jq -r '.api_revision // empty' 2>/dev/null)
  case "$server_api" in
    ''|*[!0-9]*)
      echo "error: could not read the Rex server's API revision; refusing to use an unverified rex server" >&2
      return 1
      ;;
  esac
  if [ "$server_api" -lt "$FM_BACKEND_REX_MIN_API" ]; then
    echo "error: the Rex server speaks API revision $server_api, older than the verified minimum $FM_BACKEND_REX_MIN_API; update Rex before using backend=rex" >&2
    return 1
  fi
  return 0
}

# fm_backend_rex_local_server_ensure: Rex's process and cwd views are only
# authoritative on the machine running Firstmate. A Unix socket endpoint is
# local to this machine; other endpoint transports do not prove locality and
# are refused conservatively before spawn leases a worktree or opens a tab.
fm_backend_rex_local_server_ensure() {
  local endpoint
  endpoint=$(fm_backend_rex_server_endpoint) || {
    echo "error: could not determine the Rex server endpoint; Rex workers need a Rex server on this machine. For work on another host, use remote second mates (docs/remote-secondmates.md)" >&2
    return 1
  }
  case "$endpoint" in
    unix://*) return 0 ;;
  esac
  echo "error: Rex server endpoint '$endpoint' is not proven to be on this machine; Rex workers need a Rex server on this machine. For work on another host, use remote second mates (docs/remote-secondmates.md)" >&2
  return 1
}

# fm_backend_rex_container_ensure: the spawn-time gate (tool, CLI, server).
# The container itself is chosen inside fm_backend_rex_create_task, under the
# session lock.
fm_backend_rex_container_ensure() {
  fm_backend_rex_version_check
}

# fm_backend_rex_server_endpoint: the server address the CLI resolves from this
# process, as `rex whoami` reports it. Recorded at spawn as rex_server so the
# control plane can refuse an absence claim read from a different server.
fm_backend_rex_server_endpoint() {
  local out endpoint
  out=$(fm_backend_rex_cli whoami --json 2>/dev/null) || return 1
  endpoint=$(printf '%s' "$out" | jq -r '.endpoint // empty' 2>/dev/null)
  case "$endpoint" in
    ''|*[[:space:]]*) return 1 ;;
  esac
  printf '%s' "$endpoint"
}

fm_backend_rex_uuid_valid() {  # <uuid>
  case "$1" in
    ''|*[!0-9a-f-]*) return 1 ;;
  esac
}

# fm_backend_rex_id_valid: a full prefixed Rex id of the given kind.
fm_backend_rex_id_valid() {  # <kind> <id>
  case "$2" in
    "$1":*) fm_backend_rex_uuid_valid "${2#"$1":}" ;;
    *) return 1 ;;
  esac
}

# fm_backend_rex_parse_target: split "<session-uuid>:<block-uuid>" and restore
# the prefixes. Sets FM_BACKEND_REX_SESSION and FM_BACKEND_REX_BLOCK.
fm_backend_rex_parse_target() {  # <target>
  local target=$1 left right
  FM_BACKEND_REX_SESSION=
  FM_BACKEND_REX_BLOCK=
  case "$target" in
    *:*:*|'') return 1 ;;
    *:*) ;;
    *) return 1 ;;
  esac
  left=${target%%:*}
  right=${target#*:}
  fm_backend_rex_uuid_valid "$left" && fm_backend_rex_uuid_valid "$right" || return 1
  FM_BACKEND_REX_SESSION="session:$left"
  FM_BACKEND_REX_BLOCK="block:$right"
}

# fm_backend_rex_target: the recorded target string for a session and block id.
fm_backend_rex_target() {  # <session-id> <block-id>
  printf '%s:%s' "${1#session:}" "${2#block:}"
}

# fm_backend_rex_home_label: the per-home session label, home-scoped so two
# Firstmate homes sharing one Rex server never adopt each other's session.
fm_backend_rex_home_label() {
  fm_backend_hometag
}

# fm_backend_rex_scoped_name: the home-scoped BLOCK label for an fm-<id> task
# label, used for duplicate refusal and list_live; never for routing.
fm_backend_rex_scoped_name() {  # <fm-task-label>
  local label=$1 rest
  case "$label" in
    fm-*) rest=${label#fm-} ;;
    *) rest=$label ;;
  esac
  printf 'fm-%s-%s' "$(fm_backend_rex_home_label)" "$rest"
}

# fm_backend_rex_session_view: one session's structured view (windows, their
# layers, and blocks with labels).
fm_backend_rex_session_view() {  # <session-id>
  fm_backend_rex_read api call -s "$1" session.view 2>/dev/null
}

# fm_backend_rex_view_holds_block: <view> names session <session-id> as its
# session_id and holds <block-id> exactly once.
fm_backend_rex_view_holds_block() {  # <view-json> <session-id> <block-id>
  printf '%s' "$1" | jq -e --arg s "$2" --arg b "$3" \
    '.session_id == $s
      and ([.windows[]?.layers[]?.blocks[]? | select(.block_id == $b)] | length == 1)' >/dev/null 2>&1
}

# fm_backend_rex_sessions_holding_block: walk the live session inventory and
# print, one per line, every session whose view holds <block-id> exactly once.
# Returns 3 when the inventory itself cannot be read; 1 when a listed
# session's view fails for any reason but a structured not-found (a session
# that closed mid-walk), or answers with something that is not that session's
# view, because an unread session could hide a second match.
fm_backend_rex_sessions_holding_block() {  # <block-id>
  local block=$1 list sid view err rc
  list=$(fm_backend_rex_read ls --json 2>/dev/null) || return 3
  printf '%s' "$list" | jq -e '.sessions | type == "array"' >/dev/null 2>&1 || return 3
  err=$(mktemp "${TMPDIR:-/tmp}/fm-rex-err.XXXXXX") || return 1
  while IFS= read -r sid; do
    fm_backend_rex_id_valid session "$sid" || { rm -f "$err"; return 1; }
    view=$(fm_backend_rex_read api call -s "$sid" session.view 2>"$err")
    rc=$?
    if [ "$rc" -ne 0 ]; then
      [ "$(fm_backend_rex_failure_class "$rc" "$(cat "$err" 2>/dev/null)")" = missing ] && continue
      rm -f "$err"
      return 1
    fi
    printf '%s' "$view" | jq -e --arg s "$sid" '.session_id == $s' >/dev/null 2>&1 || { rm -f "$err"; return 1; }
    ! fm_backend_rex_view_holds_block "$view" "$sid" "$block" || printf '%s\n' "$sid"
  done < <(printf '%s' "$list" | jq -r '.sessions[].session_id // ""')
  rm -f "$err"
  return 0
}

# fm_backend_rex_launcher_refusal: the one refusal for an unresolved launcher
# block, naming the reason and what to do next.
fm_backend_rex_launcher_refusal() {  # <reason>
  echo "error: could not resolve Rex block '$REX_BLOCK' to its launcher session: $1. Firstmate places nothing in Rex without that proof. Next: check that this terminal's Rex server answers ('rex whoami') and that REX_SESSION, when set, names the session holding this terminal; or unset TERM_PROGRAM to run Firstmate with the default backend instead (an expected fallback, not a bug)" >&2
}

# fm_backend_rex_launcher_session: the Rex session this process runs directly
# inside. Returns 2 when this process is not directly inside Rex (nested tmux
# or Herdr rewrites TERM_PROGRAM). Otherwise returns 0 and prints the session
# only once the server shows REX_BLOCK exactly once inside it, and 1 with the
# launcher refusal when that cannot be proven:
#   - REX_SESSION set: that session alone is checked; a view that does not
#     hold REX_BLOCK refuses, never falling through to the walk below.
#   - REX_SESSION unset: the single session in the live inventory whose view
#     holds REX_BLOCK; zero or several matches refuse.
#   - Only when that inventory cannot be read, the legacy `session.view`
#     call with the block id as its target, still subject to the same
#     exactly-once check. Rex build 1758 (commit d018d2d) rejects a block
#     id as a session.view target and exports REX_SESSION; build 2181
#     (0.1.0-preview.25, commit b070aae) accepts block targets again and
#     does not export REX_SESSION.
fm_backend_rex_launcher_session() {
  local view sid matches rc=0
  [ "${TERM_PROGRAM:-}" = rex ] && [ -n "${REX_BLOCK:-}" ] || return 2
  if ! fm_backend_rex_id_valid block "$REX_BLOCK"; then
    fm_backend_rex_launcher_refusal "REX_BLOCK is not a valid Rex block id"
    return 1
  fi
  if [ -n "${REX_SESSION:-}" ]; then
    if ! fm_backend_rex_id_valid session "$REX_SESSION"; then
      fm_backend_rex_launcher_refusal "REX_SESSION '$REX_SESSION' is not a valid Rex session id"
      return 1
    fi
    if view=$(fm_backend_rex_session_view "$REX_SESSION") \
      && fm_backend_rex_view_holds_block "$view" "$REX_SESSION" "$REX_BLOCK"; then
      printf '%s' "$REX_SESSION"
      return 0
    fi
    fm_backend_rex_launcher_refusal "REX_SESSION '$REX_SESSION' could not be read or does not hold that block exactly once"
    return 1
  fi
  matches=$(fm_backend_rex_sessions_holding_block "$REX_BLOCK") || rc=$?
  case "$rc" in
    0)
      case "$(printf '%s' "$matches" | grep -c .)" in
        1)
          printf '%s' "$matches"
          return 0
          ;;
        0) fm_backend_rex_launcher_refusal "no live session holds it" ;;
        *) fm_backend_rex_launcher_refusal "several live sessions claim it" ;;
      esac
      return 1
      ;;
    3) ;;
    *)
      fm_backend_rex_launcher_refusal "a live session's view could not be read"
      return 1
      ;;
  esac
  if view=$(fm_backend_rex_read api call -s "$REX_BLOCK" session.view 2>/dev/null) \
    && sid=$(printf '%s' "$view" | jq -r '.session_id // empty' 2>/dev/null) \
    && fm_backend_rex_id_valid session "$sid" \
    && fm_backend_rex_view_holds_block "$view" "$sid" "$REX_BLOCK"; then
    printf '%s' "$sid"
    return 0
  fi
  fm_backend_rex_launcher_refusal "the session inventory could not be read and the block-target fallback did not resolve it"
  return 1
}

# fm_backend_rex_session_lock / _unlock: one home-wide lock (the shared
# stale-owner lock from bin/fm-wake-lib.sh, loaded on demand) that serializes
# choosing or creating the per-home session plus opening a tab against killing
# an emptied per-home session, so cleanup can never kill a session a
# concurrent spawn has just opened a tab in, and two spawns never both create
# the per-home session. Bounded: a spawn that cannot get it refuses, cleanup
# skips the session retirement.
FM_BACKEND_REX_LOCK_ATTEMPTS="${FM_BACKEND_REX_LOCK_ATTEMPTS:-300}"
fm_backend_rex_session_lock_path() {
  printf '%s/.rex-session.lock' "${STATE:-$FM_HOME/state}"
}
fm_backend_rex_session_lock() {
  local attempt=0 lock
  if ! declare -F fm_lock_try_acquire >/dev/null 2>&1; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$FM_BACKEND_REX_ROOT/bin/fm-wake-lib.sh"
  fi
  lock=$(fm_backend_rex_session_lock_path)
  mkdir -p "${lock%/*}" 2>/dev/null || return 1
  while [ "$attempt" -lt "$FM_BACKEND_REX_LOCK_ATTEMPTS" ]; do
    fm_lock_try_acquire "$lock" && return 0
    sleep 0.1
    attempt=$((attempt + 1))
  done
  return 1
}
fm_backend_rex_session_unlock() {
  fm_lock_release "$(fm_backend_rex_session_lock_path)" || true
}

# fm_backend_rex_home_sessions: ids of the live sessions labeled <label>, one
# per line. Fails when the inventory cannot be read, so a caller about to
# create a session never mistakes an unreadable list for "none".
fm_backend_rex_home_sessions() {  # <label>
  local list
  list=$(fm_backend_rex_cli ls --json 2>/dev/null) || return 1
  printf '%s' "$list" | jq -e '.sessions | type == "array"' >/dev/null 2>&1 || return 1
  printf '%s' "$list" | jq -r --arg want "$1" '.sessions[] | select(.label == $want) | .session_id'
}

# fm_backend_rex_create_task: open the task's tab and print
# "<session-id> <window-id> <block-id>". <relationship> is launcher-home for a
# crewmate or scout of THIS home (the launcher's own Rex session when there is
# one) and other-home for a --secondmate launch, which always uses that other
# home's own per-home session (the caller shadows FM_HOME, FM_ROOT, and STATE).
# The window label
# is the task label the captain reads in the tab bar; the block label is the
# home-scoped name. <mode> is spawn or reclaim and decides what a block
# already carrying that name in the chosen session means
# (fm_backend_rex_open_tab_locked).
fm_backend_rex_create_task() {  # <label> <cwd> [launcher-home|other-home] [spawn|reclaim]
  local label=$1 cwd=$2 relationship=${3:-launcher-home} mode=${4:-spawn} home_label sid wid bid
  local sessions count out launcher_sid launcher_rc=2
  home_label=$(fm_backend_rex_home_label)
  fm_backend_rex_session_lock || {
    echo "error: could not take the rex session lock; refusing to create '$label'" >&2
    return 1
  }
  sid=
  if [ "$relationship" = launcher-home ]; then
    sid=$(fm_backend_rex_launcher_session) || launcher_rc=$?
    [ -z "$sid" ] || launcher_rc=0
    if [ "$launcher_rc" -eq 1 ]; then
      fm_backend_rex_session_unlock
      return 1
    fi
  fi
  wid=
  bid=
  if [ -z "$sid" ]; then
    if ! sessions=$(fm_backend_rex_home_sessions "$home_label"); then
      fm_backend_rex_session_unlock
      echo "error: could not read the rex session inventory; refusing to create '$label'" >&2
      return 1
    fi
    count=$(printf '%s' "$sessions" | grep -c . || true)
    case "$count" in
      0)
        if ! out=$(fm_backend_rex_cli new "$home_label" --window "$label" --cwd "$cwd" --json); then
          fm_backend_rex_session_unlock
          echo "error: rex could not create the '$home_label' session for '$label'" >&2
          return 1
        fi
        sid=$(printf '%s' "$out" | jq -r '.session_id // empty' 2>/dev/null)
        wid=$(printf '%s' "$out" | jq -r '.initial_windows[0].window_id // empty' 2>/dev/null)
        bid=$(printf '%s' "$out" | jq -r '.initial_windows[0].block_ids[0] // empty' 2>/dev/null)
        if [ "$relationship" = other-home ]; then
          launcher_rc=0
          launcher_sid=$(fm_backend_rex_launcher_session 2>/dev/null) || launcher_rc=$?
          if [ "$launcher_rc" -eq 1 ] \
            || { [ "$launcher_rc" -eq 0 ] && ! fm_backend_rex_cli session move "$sid" --after "$launcher_sid" >/dev/null 2>&1; }; then
            echo "warning: could not place Rex secondmate session $sid after its launcher session" >&2
          fi
        fi
        ;;
      1) sid=$sessions ;;
      *)
        fm_backend_rex_session_unlock
        echo "error: $count rex sessions are labeled '$home_label'; refusing to guess which one belongs to this home" >&2
        return 1
        ;;
    esac
  fi
  if [ -z "$bid" ]; then
    fm_backend_rex_open_tab_locked "$sid" "$label" "$cwd" "$mode" || {
      [ "$?" -ne 2 ] || echo "error: rex session $sid disappeared before a tab for '$label' could be opened" >&2
      fm_backend_rex_session_unlock
      return 1
    }
    wid=$FM_BACKEND_REX_NEW_WINDOW
    bid=$FM_BACKEND_REX_NEW_BLOCK
    if [ "$relationship" = other-home ] && [ "$count" -ne 0 ]; then
      fm_backend_rex_cli window move -s "$sid" "$wid" --index 1 >/dev/null 2>&1 \
        || echo "warning: could not move the respawned Rex secondmate tab $wid to the first position" >&2
    fi
  fi
  fm_backend_rex_session_unlock
  fm_backend_rex_finish_tab "$sid" "$wid" "$bid" "$label"
}

# fm_backend_rex_create_task_in_session: open a fresh tab for a task in an
# EXACT existing session, the relaunch reclaim path for a task whose recorded
# block is proven gone. Prints the same triple. Returns 2, creating nothing,
# when that session is itself gone (a structured not-found), and 1 on any
# other failure.
fm_backend_rex_create_task_in_session() {  # <session-id> <label> <cwd>
  local sid=$1 label=$2 cwd=$3 rc=0
  fm_backend_rex_id_valid session "$sid" || return 1
  fm_backend_rex_session_lock || {
    echo "error: could not take the rex session lock; refusing to reclaim '$label'" >&2
    return 1
  }
  fm_backend_rex_open_tab_locked "$sid" "$label" "$cwd" reclaim || rc=$?
  fm_backend_rex_session_unlock
  [ "$rc" -eq 0 ] || return "$rc"
  fm_backend_rex_finish_tab "$sid" "$FM_BACKEND_REX_NEW_WINDOW" "$FM_BACKEND_REX_NEW_BLOCK" "$label"
}

# fm_backend_rex_open_tab_locked: the one tab-opening boundary, run under the
# session lock. Opens the task's tab focus-safe in EXACT session <sid> and sets
# FM_BACKEND_REX_NEW_WINDOW and FM_BACKEND_REX_NEW_BLOCK. Returns 2, creating
# nothing, when that session is gone (a structured not-found), and 1 on any
# other failure. A block already carrying the task's scoped label refuses a
# spawn. On reclaim it is the husk of an earlier reclaim that refused before
# its record was republished, wherever that reclaim placed it: a bare shell
# there is closed first, and anything else refuses. Call it directly, not in a
# command substitution, so the globals reach the caller.
fm_backend_rex_open_tab_locked() {  # <session-id> <label> <cwd> <spawn|reclaim>
  local sid=$1 label=$2 cwd=$3 mode=$4 name view err rc husk state out
  FM_BACKEND_REX_NEW_WINDOW=
  FM_BACKEND_REX_NEW_BLOCK=
  name=$(fm_backend_rex_scoped_name "$label")
  err=$(mktemp "${TMPDIR:-/tmp}/fm-rex-err.XXXXXX") || return 1
  view=$(fm_backend_rex_cli api call -s "$sid" session.view 2>"$err")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$(fm_backend_rex_failure_class "$rc" "$(cat "$err" 2>/dev/null)")" = missing ]; then
      rm -f "$err"
      return 2
    fi
    rm -f "$err"
    echo "error: could not read rex session $sid" >&2
    return 1
  fi
  rm -f "$err"
  printf '%s' "$view" | jq -e '.session_id != null and .label != null' >/dev/null 2>&1 || {
    echo "error: could not read rex session $sid" >&2
    return 1
  }
  while IFS= read -r husk; do
    [ -n "$husk" ] || continue
    if [ "$mode" != reclaim ]; then
      echo "error: rex block '$name' already exists in session $sid" >&2
      return 1
    fi
    state=$(fm_backend_rex_agent_state "$(fm_backend_rex_target "$sid" "$husk")")
    case "$state" in
      missing) continue ;;
      dead) ;;
      *)
        echo "error: rex block $husk already carries '$name' and is not a bare shell ($state); refusing to open a second tab for it" >&2
        return 1
        ;;
    esac
    fm_backend_rex_cli block close -s "$sid" "$husk" >/dev/null 2>&1 || true
    if [ "$(fm_backend_rex_block_presence "$(fm_backend_rex_target "$sid" "$husk")")" != missing ]; then
      echo "error: could not close the leftover rex block $husk carrying '$name'" >&2
      return 1
    fi
  done <<EOF
$(printf '%s' "$view" | jq -r --arg n "$name" '(.windows // [])[]?.layers[]?.blocks[]? | select(.label == $n) | .block_id' 2>/dev/null)
EOF
  out=$(fm_backend_rex_cli window new -s "$sid" "$label" --focus=false --cwd "$cwd" --json) || {
    echo "error: rex could not open a tab for '$label' in session $sid" >&2
    return 1
  }
  FM_BACKEND_REX_NEW_WINDOW=$(printf '%s' "$out" | jq -r '.window_id // empty' 2>/dev/null)
  FM_BACKEND_REX_NEW_BLOCK=$(printf '%s' "$out" | jq -r '.block_ids[0] // empty' 2>/dev/null)
}

# fm_backend_rex_finish_tab: validate a freshly opened tab's ids, label its
# block with the home-scoped name, size it, and print
# "<session-id> <window-id> <block-id>".
fm_backend_rex_finish_tab() {  # <session-id> <window-id> <block-id> <label>
  local sid=$1 wid=$2 bid=$3 label=$4 name
  if ! fm_backend_rex_id_valid session "$sid" || ! fm_backend_rex_id_valid window "$wid" \
    || ! fm_backend_rex_id_valid block "$bid"; then
    echo "error: rex did not return session, window, and block ids for '$label'" >&2
    return 1
  fi
  name=$(fm_backend_rex_scoped_name "$label")
  fm_backend_rex_cli block rename -s "$sid" "$bid" "$name" >/dev/null 2>&1 \
    || echo "warning: could not label rex block $bid '$name'; routing uses its id, but duplicate detection cannot see it" >&2
  fm_backend_rex_cli block call -s "$sid" -b "$bid" resize \
    "{\"columns\":$FM_BACKEND_REX_COLUMNS,\"rows\":$FM_BACKEND_REX_ROWS}" >/dev/null 2>&1 \
    || echo "warning: could not resize rex block $bid to ${FM_BACKEND_REX_COLUMNS}x$FM_BACKEND_REX_ROWS; harness screens may wrap" >&2
  printf '%s %s %s' "$sid" "$wid" "$bid"
}

# fm_backend_rex_block_call: one read-only block method on the target.
fm_backend_rex_block_call() {  # <target> <method>
  fm_backend_rex_parse_target "$1" || return 1
  fm_backend_rex_read block call -s "$FM_BACKEND_REX_SESSION" -b "$FM_BACKEND_REX_BLOCK" "$2" 2>/dev/null
}

# fm_backend_rex_target_ready: the recorded block exists. The id is the routing
# authority (never reused), so an optional expected label adds nothing a live
# id does not already prove; it is accepted for the shared call shape.
fm_backend_rex_target_ready() {  # <target> [expected-label]
  fm_backend_rex_block_call "$1" size >/dev/null
}

# fm_backend_rex_current_path: the block's foreground process cwd, which
# follows a nested subshell such as `treehouse get` (verified live). Empty on
# any error.
fm_backend_rex_current_path() {  # <target> [expected-label]
  local out
  out=$(fm_backend_rex_block_call "$1" process) || return 0
  printf '%s' "$out" | jq -r '.foreground.cwd // empty' 2>/dev/null
}

# --- literal input: chunked writes and a read-back verdict -------------------
#
# Rex delivers one `send` as ONE pty write into the block, and one large write
# loses its HEAD on this backend: an 86-character brief pointer typed as a
# single write arrived at a model endpoint as its last five characters while the
# send reported success, and a ~230-character launch line typed into a plain
# shell block lost the first two characters of `env`. It is intermittent, and it
# is the block's terminal rather than any one harness, so every steer, brief
# pointer and pane launch line is exposed to it. The same 86-character payload
# lands whole when written in 8- or 16-character chunks, which is why literal
# input is written in chunks here.
#
# Trusting the send is what made the old behaviour dangerous: a truncated write
# that reports success is worse than a failed one, because nothing retries it.
# So the submit seam also reads the composer back and treats only content that
# still holds the whole payload as proof of delivery. A truncated write lands as
# a SUFFIX of the payload (`ef.md` for the 86-character path), so a mere suffix
# is never accepted as a scrolled or wrapped tail: that shape is reported as a
# fragment and no Enter is pressed.
#
# This is tmux's shape (bin/fm-tmux-lib.sh fm_tmux_type_literal and its submit
# read-back) at the two rex seams that carry literal input, with one documented
# difference: tmux accepts a row-filling suffix as proof that a payload wider
# than the composer row landed, while this read accepts no suffix at all and
# reports such a payload send-failed. A payload wider than the visible row is a
# known gap on both backends rather than a covered case.
# fm_backend_rex_type_literal is the chunked writer behind
# fm_backend_rex_send_literal, and fm_backend_rex_send_text_submit is the
# verified submit. The pane launch line goes through send_literal too
# (fm_backend_rex_send_text_line), so it is chunked for free.
#
# Operator knobs, sized from the measured payloads above (the tmux constants are
# a chunk of 8 characters with a 50 ms gap):
#   FM_BACKEND_REX_TYPE_CHUNK     characters per write, default 8. A plain `0`
#                                writes the payload in one go (the old shape, an
#                                escape hatch); anything that is not a plain
#                                decimal integer, or a zero-padded one that
#                                arithmetic would read as octal, falls back to 8.
#   FM_BACKEND_REX_TYPE_INTERVAL  seconds between writes, default 0.05.
#   FM_BACKEND_REX_TYPE_ATTEMPTS  bursts per verified submit, default 3. A burst
#                                is replayed only when the composer provably
#                                holds nothing of it, so a replay cannot
#                                duplicate text.
#
# What the read-back will not do is guess. Each burst is judged against the
# composer text read before the first key, which is empty only when the composer
# verdict itself was empty: a draft already in the composer is that draft, so
# the read expects it to still be there with our payload beside it. Content that
# is neither that baseline nor the baseline plus the whole payload is a fragment
# and refuses the submit. A composer that cannot be read back at all answers
# `unknown` rather than empty, because a replay on an empty assumption could
# type the text twice.
#
# One limitation is known and not covered: a payload wider than the visible
# composer row scrolls, so the read sees only its tail and reports the burst as
# a fragment. The tmux read meets the same shape and accepts a tail that fills
# the row as proof, which is the known gap there.

# fm_backend_rex_type_chunk: the validated chunk size, from
# FM_BACKEND_REX_TYPE_CHUNK.
fm_backend_rex_type_chunk() {
  local chunk=${FM_BACKEND_REX_TYPE_CHUNK:-8}
  case "$chunk" in
    '' | *[!0-9]* | 0?*) chunk=8 ;;
  esac
  printf '%s' "$chunk"
}

# fm_backend_rex_type_interval: the validated inter-write gap, from
# FM_BACKEND_REX_TYPE_INTERVAL.
fm_backend_rex_type_interval() {
  local interval=${FM_BACKEND_REX_TYPE_INTERVAL:-0.05}
  case "$interval" in
    '' | *[!0-9.]*) interval=0.05 ;;
  esac
  printf '%s' "$interval"
}

# fm_backend_rex_type_literal: write <text> into <target> as literal,
# UNSUBMITTED input, in writes of at most <chunk> characters spaced by
# <interval>. <chunk> of 0 (or a payload that already fits one chunk) keeps the
# single one-shot write, which is all a short payload needs. `--` guards an
# option-shaped payload - including a chunk that happens to begin with `-`,
# which is why it is passed on every write rather than only the first. Rex
# refuses empty input, which has nothing to send.
fm_backend_rex_type_literal() {  # <target> <text> [chunk] [interval]
  local target=$1 text=$2 chunk=${3:-0} interval=${4:-} n i=0 end=0 byte probe
  [ -n "$text" ] || return 0
  case "$chunk" in '' | *[!0-9]*) chunk=0 ;; esac
  n=${#text}
  fm_backend_rex_parse_target "$target" || return 1
  if [ "$chunk" -le 0 ] || [ "$n" -le "$chunk" ]; then
    fm_backend_rex_read send -s "$FM_BACKEND_REX_SESSION" -b "$FM_BACKEND_REX_BLOCK" \
      -- "$text" >/dev/null 2>&1
    return
  fi
  while [ "$i" -lt "$n" ]; do
    end=$((i + chunk))
    # A chunk boundary must never land INSIDE a UTF-8 character: under a C
    # locale the substring below cuts bytes, and half a character would corrupt
    # the payload the block receives. The boundary is examined as one byte in
    # either locale (a multibyte character reports its first byte, which is
    # never a continuation byte), and a printable character at the boundary is
    # already a whole one, which settles the common path without a fork.
    while [ "$end" -lt "$n" ]; do
      probe=${text:end:1}
      case "$probe" in
        [[:print:]]) break ;;
      esac
      byte=$(printf '%d' "'$probe" 2>/dev/null) || break
      byte=$(((byte % 256 + 256) % 256))
      { [ "$byte" -ge 128 ] && [ "$byte" -le 191 ]; } || break
      end=$((end + 1))
    done
    [ "$end" -gt "$n" ] && end=$n
    fm_backend_rex_read send -s "$FM_BACKEND_REX_SESSION" -b "$FM_BACKEND_REX_BLOCK" \
      -- "${text:i:end-i}" >/dev/null 2>&1 || return 1
    i=$end
    [ "$i" -ge "$n" ] || sleep "$interval"
  done
}

# fm_backend_rex_send_literal: literal, UNSUBMITTED input, in chunks (see the
# block comment above). Fails when any write fails, so a caller that presses
# Enter next knows the payload is at least on its way.
fm_backend_rex_send_literal() {  # <target> <text> [expected-label]
  fm_backend_rex_type_literal "$1" "$2" "$(fm_backend_rex_type_chunk)" "$(fm_backend_rex_type_interval)"
}

# fm_backend_rex_composer_text: what the composer holds right now, read back
# through the same styled viewport the composer classifier reads, so line
# wrapping, ghost text and harness furniture are the shared extractor's problem
# rather than a second opinion here. Fails when the composer shape cannot be
# extracted, which is the signal that this pane cannot be verified at all.
fm_backend_rex_composer_text() {  # <target> [expected-label]
  local screen
  screen=$(fm_backend_rex_visible_capture_vt "$1") || return 1
  fm_composer_extract_selected_content 'styled=1' "$screen"
}

# _fm_backend_rex_squeeze: <text> with every run of whitespace removed, in the
# shared locale-independent normalization, so a comparison ignores the newline
# or space a wrapped row contributes at a wrap point.
_fm_backend_rex_squeeze() {  # <text>
  local text=$1
  fm_composer_normalize_spaces_var text
  text=${text//[[:space:]]/}
  printf '%s' "$text"
}

# fm_backend_rex_typed_state: what the composer holds against the burst just
# written - `held` when it holds exactly the baseline <before> plus <text>,
# `nothing` when it still holds only that baseline (the burst never landed, so
# replaying it cannot duplicate anything), `other` for content that is neither
# (a truncated write, a fragment, or someone else's text), and `unknown` when
# the composer cannot be read back at all.
# A proper suffix of <text> is `other`, never `held`: a head-truncated write and
# a scrolled tail are the same shape. A payload wider than the visible composer
# row is therefore judged on the tail it leaves behind, which reads `other`
# here: that is the known limitation of this read, on this backend and on tmux,
# not a covered case.
fm_backend_rex_typed_state() {  # <target> <before> <text> [expected-label]
  local held before_n expect_n
  # An `empty` verdict is the classifier's own positive proof that nothing is
  # held; the raw row it reads there is the harness's idle placeholder, not a
  # draft. Without this the baseline would carry that placeholder and every
  # burst written over it would read as a fragment.
  case "$(fm_backend_rex_composer_state "$1" "${4:-}")" in
    empty) held='' ;;
    *)
      held=$(fm_backend_rex_composer_text "$1" "${4:-}") || { printf 'unknown'; return 0; }
      # A composer the classifier calls a draft but the extractor reads as
      # nothing is a read this seam cannot judge, never proof that the burst
      # was lost: replaying on it would type a payload that is already there.
      # That shape is the measured double delivery this verdict exists to stop.
      [ -n "$(_fm_backend_rex_squeeze "$held")" ] || { printf 'unknown'; return 0; }
      ;;
  esac
  held=$(_fm_backend_rex_squeeze "$held")
  before_n=$(_fm_backend_rex_squeeze "$2")
  expect_n=$(_fm_backend_rex_squeeze "$2$3")
  if [ "$held" = "$expect_n" ]; then
    printf 'held'
  elif [ "$held" = "$before_n" ]; then
    printf 'nothing'
  else
    printf 'other'
  fi
}

fm_backend_rex_key_name() {  # <key>
  case "$1" in
    Enter) printf 'enter' ;;
    Escape) printf 'escape' ;;
    Tab) printf 'tab' ;;
    C-c) printf 'ctrl+c' ;;
    C-u) printf 'ctrl+u' ;;
    *) return 1 ;;
  esac
}

fm_backend_rex_send_key() {  # <target> <key> [expected-label]
  local key
  key=$(fm_backend_rex_key_name "$2") || {
    echo "error: unsupported rex key '$2'" >&2
    return 1
  }
  fm_backend_rex_parse_target "$1" || return 1
  fm_backend_rex_read send-key -s "$FM_BACKEND_REX_SESSION" -b "$FM_BACKEND_REX_BLOCK" "$key" >/dev/null 2>&1
}

# fm_backend_rex_send_text_line: send one line then submit it.
fm_backend_rex_send_text_line() {  # <target> <text> [expected-label]
  fm_backend_rex_send_literal "$1" "$2" || return 1
  fm_backend_rex_send_key "$1" Enter && return 0
  fm_backend_rex_send_key "$1" C-c >/dev/null 2>&1 && return 1
  return 2
}

# fm_backend_rex_screen_read: one styled read of the block's screen and its
# cursor, from the `format` block method (vt with extra_cursor), which returns
# the scrollback plus the full screen grid with rows joined by CRLF and then
# the cursor position as one trailing `ESC[<row>;<col>H` (verified live). An
# empty bottom row leaves the content ending in CRLF with that row implicit,
# so a final newline restores it. Sets FM_BACKEND_REX_SCREEN to the derived
# viewport (the last size.rows rows, SGR kept, carriage returns stripped) and
# FM_BACKEND_REX_CURSOR_Y to the cursor's 0-based viewport row, empty when the
# position is absent or outside the viewport. Call it directly, not in a
# command substitution, so the globals reach the caller.
fm_backend_rex_screen_read() {  # <target>
  local rows out cup row
  FM_BACKEND_REX_SCREEN=
  FM_BACKEND_REX_CURSOR_Y=
  rows=$(fm_backend_rex_rows "$1") || return 1
  fm_backend_rex_parse_target "$1" || return 1
  out=$(fm_backend_rex_read block call -s "$FM_BACKEND_REX_SESSION" -b "$FM_BACKEND_REX_BLOCK" \
    format '{"format":"vt","extra_cursor":true}' 2>/dev/null | jq -j '.content // empty' 2>/dev/null && printf x) || return 1
  out=${out%x}
  [ -n "$out" ] || return 1
  cup=$(printf '%s' "$out" | LC_ALL=C sed -n '$s/.*\(\[[0-9][0-9]*;[0-9][0-9]*H\)$/\1/p')
  if [ -n "$cup" ]; then
    out=${out%$'\033'"$cup"}
    row=${cup#[}
    row=${row%%;*}
    if [ "$row" -ge 1 ] && [ "$row" -le "$rows" ]; then
      FM_BACKEND_REX_CURSOR_Y=$((row - 1))
    fi
  fi
  FM_BACKEND_REX_SCREEN=$(printf '%s\n' "$out" | tr -d '\r' | tail -n "$rows" && printf x)
  FM_BACKEND_REX_SCREEN=${FM_BACKEND_REX_SCREEN%x}
}

# fm_backend_rex_capture: bounded plain-text capture. Rex returns scrollback
# plus the screen, so trailing blank rows are trimmed by --trim and the tail is
# taken locally.
fm_backend_rex_capture() {  # <target> <lines> [expected-label]
  local lines=${2:-200} out
  case "$lines" in ''|*[!0-9]*) lines=200 ;; esac
  fm_backend_rex_parse_target "$1" || return 1
  out=$(fm_backend_rex_read capture -s "$FM_BACKEND_REX_SESSION" -b "$FM_BACKEND_REX_BLOCK" \
    --trim 2>/dev/null) || return 1
  printf '%s\n' "$out" | tr -d '\r' | tail -n "$lines"
}

# fm_backend_rex_rows: the block's current row count.
fm_backend_rex_rows() {  # <target>
  local out rows
  out=$(fm_backend_rex_block_call "$1" size) || return 1
  rows=$(printf '%s' "$out" | jq -r '.rows // empty' 2>/dev/null)
  case "$rows" in ''|0|*[!0-9]*) return 1 ;; esac
  printf '%s' "$rows"
}

# fm_backend_rex_visible_capture_vt: the derived viewport (see the header) with
# SGR styling preserved, so the composer classifier can strip ghost text.
fm_backend_rex_visible_capture_vt() {  # <target>
  fm_backend_rex_screen_read "$1" || return 1
  printf '%s' "$FM_BACKEND_REX_SCREEN"
}

# fm_backend_rex_visible_capture: the same derived viewport as plain text.
fm_backend_rex_visible_capture() {  # <target> [expected-label]
  local screen
  screen=$(fm_backend_rex_visible_capture_vt "$1" && printf x) || return 1
  printf '%s' "${screen%x}" | fm_composer_strip_ansi
}

# fm_backend_rex_process_chain: read the block's process view into
# FM_BACKEND_REX_CHAIN, one "<role>\t<pid>\t<name>\t<path>\t<argv0>" line per
# process, foreground first then each ancestor; empty for a block with no
# foreground process. FM_BACKEND_REX_LAST_EXIT is `exited` once the terminal
# child has exited. Fails, with FM_BACKEND_REX_READ_CLASS set to
# missing|unreachable|error, when the block cannot be read. Call it directly,
# not in a command substitution, so the globals reach the caller.
fm_backend_rex_process_chain() {  # <target>
  local out err rc
  FM_BACKEND_REX_CHAIN=
  FM_BACKEND_REX_READ_CLASS=
  FM_BACKEND_REX_LAST_EXIT=
  fm_backend_rex_parse_target "$1" || { FM_BACKEND_REX_READ_CLASS=error; return 1; }
  err=$(mktemp "${TMPDIR:-/tmp}/fm-rex-err.XXXXXX") || { FM_BACKEND_REX_READ_CLASS=error; return 1; }
  out=$(fm_backend_rex_read block call -s "$FM_BACKEND_REX_SESSION" -b "$FM_BACKEND_REX_BLOCK" process 2>"$err")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    FM_BACKEND_REX_READ_CLASS=$(fm_backend_rex_failure_class "$rc" "$(cat "$err" 2>/dev/null)")
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  printf '%s' "$out" | jq -e 'type == "object"' >/dev/null 2>&1 || { FM_BACKEND_REX_READ_CLASS=error; return 1; }
  FM_BACKEND_REX_LAST_EXIT=$(printf '%s' "$out" | jq -r 'if .last_exit == null then "" else "exited" end' 2>/dev/null)
  FM_BACKEND_REX_CHAIN=$(printf '%s' "$out" | jq -r '
    def row($role): [$role, ((.pid // "") | tostring), (.name // ""), (.path // ""), (.argv0 // "")] | join("\t");
    (if .foreground then (.foreground | row("foreground")) else empty end),
    (.ancestors[]? | row("ancestor"))' 2>/dev/null) || { FM_BACKEND_REX_READ_CLASS=error; return 1; }
}

# fm_backend_rex_process_kind: agent|shell|other for one process, from its
# name, install path, argv[0], and live pid through the shared classifier.
fm_backend_rex_process_kind() {  # <pid> <name> <path> <argv0>
  local pid=$1 name=$2 path=$3 argv0=$4 kind
  kind=$(fm_agent_process_classify "$name" "$argv0" '' "$pid")
  [ "$kind" != agent ] || { printf 'agent'; return 0; }
  if [ -n "$path" ] && [ "$(fm_agent_process_classify_name "$path" "$argv0")" = agent ]; then
    printf 'agent'
    return 0
  fi
  printf '%s' "$kind"
}

# fm_backend_rex_descendant_harness_pids: the pids of <pid>'s live
# descendants that the shared classifier names a verified harness, one per
# line, from the local process table; fails when the table cannot be read.
# Rex reports a block's foreground process and its ancestors only, so a
# harness a login shell launched through a wrapper in the shell's own process
# group (a fish function, a bash shim) sits below a shell foreground.
fm_backend_rex_descendant_harness_pids() {  # <pid>
  local root=$1 comms args pid name line
  comms=$(LC_ALL=C ps -axo pid=,ppid=,comm= 2>/dev/null) && [ -n "$comms" ] || return 1
  args=$(LC_ALL=C ps -axo pid=,args= 2>/dev/null) || return 1
  while IFS=$'\t' read -r pid name line; do
    [ -n "$pid" ] || continue
    [ "$(fm_agent_process_classify "$name" "${line%%[[:space:]]*}" "$line" "$pid")" != agent ] || printf '%s\n' "$pid"
  done <<EOF
$({ printf '%s\n--\n' "$comms"; printf '%s\n' "$args"; } | awk -v root="$root" '
  $0 == "--" { phase = 2; next }
  {
    line = $0
    gsub(/\t/, " ", line)
    if (phase != 2) {
      n++; pid[n] = $1; ppid[n] = $2
      sub(/^[ ]*[0-9]+[ ]+[0-9]+[ ]+/, "", line)
      comm[n] = line
    } else {
      p = $1
      sub(/^[ ]*[0-9]+[ ]*/, "", line)
      argv[p] = line
    }
  }
  END {
    want[root] = 1
    changed = 1
    while (changed) {
      changed = 0
      for (i = 1; i <= n; i++) {
        if ((ppid[i] in want) && !(pid[i] in want)) { want[pid[i]] = 1; changed = 1 }
      }
    }
    for (i = 1; i <= n; i++) {
      if ((pid[i] in want) && pid[i] != root) printf "%s\t%s\t%s\n", pid[i], comm[i], argv[pid[i]]
    }
  }')
EOF
}

# fm_backend_rex_shell_harness_pids: after fm_backend_rex_process_chain, the
# harness pids running below a shell foreground (see
# fm_backend_rex_descendant_harness_pids); nothing for any other foreground.
# Fails when the foreground is a shell and the process table cannot be read.
fm_backend_rex_shell_harness_pids() {
  local role pid name path argv0
  while IFS=$'\t' read -r role pid name path argv0; do
    [ "$role" = foreground ] || continue
    case "$pid" in ''|*[!0-9]*) return 0 ;; esac
    [ "$(fm_backend_rex_process_kind "$pid" "$name" "$path" "$argv0")" = shell ] || return 0
    fm_backend_rex_descendant_harness_pids "$pid"
    return
  done <<EOF
$FM_BACKEND_REX_CHAIN
EOF
}

# fm_backend_rex_agent_state: the recovery-grade agent/endpoint state (the
# vocabulary is owned by bin/fm-backend.sh's fm_backend_agent_state), from
# Rex's structured process view. A verified harness anywhere in the
# foreground process or its ancestors is `alive` (a harness running a pager
# or an interactive shell escape is still there), and so is one running below
# a shell foreground; a shell foreground with no harness above or below it is
# `dead`; anything else is `ambiguous`. A structured not-found is `missing`;
# an unreachable server or a bad read is `unreadable`. Read-only: it never
# starts a server.
fm_backend_rex_agent_state() {  # <target>
  local role pid name path argv0 kind fg_kind='' seen=0 below
  if ! fm_backend_rex_process_chain "$1"; then
    case "$FM_BACKEND_REX_READ_CLASS" in
      missing) printf 'missing' ;;
      *) printf 'unreadable' ;;
    esac
    return 0
  fi
  while IFS=$'\t' read -r role pid name path argv0; do
    [ -n "$role" ] || continue
    seen=1
    kind=$(fm_backend_rex_process_kind "$pid" "$name" "$path" "$argv0")
    if [ "$kind" = agent ]; then
      printf 'alive'
      return 0
    fi
    [ "$role" != foreground ] || fg_kind=$kind
  done <<EOF
$FM_BACKEND_REX_CHAIN
EOF
  if [ "$seen" -eq 0 ]; then
    # No foreground process: the terminal child exited (a kept-open block) or
    # the block is still starting.
    if [ "$FM_BACKEND_REX_LAST_EXIT" = exited ]; then
      printf 'dead'
    else
      printf 'ambiguous'
    fi
    return 0
  fi
  [ "$fg_kind" = shell ] || { printf 'ambiguous'; return 0; }
  below=$(fm_backend_rex_shell_harness_pids) || { printf 'ambiguous'; return 0; }
  if [ -n "$below" ]; then
    printf 'alive'
  else
    printf 'dead'
  fi
}

# fm_backend_rex_live_pids: the block's foreground pid, its ancestors' pids,
# and any harness pids below a shell foreground, as a JSON array, from the
# process view; fails when the block cannot be read.
fm_backend_rex_live_pids() {  # <target>
  local below
  fm_backend_rex_process_chain "$1" || return 1
  below=$(fm_backend_rex_shell_harness_pids) || below=
  { printf '%s\n' "$FM_BACKEND_REX_CHAIN" | cut -f2; printf '%s\n' "$below"; } \
    | jq -Rsc 'split("\n") | map(select(test("^[0-9]+$")) | tonumber)' 2>/dev/null
}

# fm_backend_rex_owner_trusted: THE trust rule for an OSC 7501 record. A record
# counts only while its reporting process is the block's foreground process,
# one of its ancestors, or a harness running below a shell foreground: without
# shell integration a `working` record outlives the command that reported it
# (verified live), so no self-report outranks the process view.
fm_backend_rex_owner_trusted() {  # <target> <owner-pid>
  local live
  case "$2" in ''|*[!0-9]*) return 1 ;; esac
  live=$(fm_backend_rex_live_pids "$1") || return 1
  jq -en --argjson live "$live" --argjson pid "$2" '$live | index($pid) != null' >/dev/null 2>&1
}

# fm_backend_rex_trusted_record: the block's governing trusted OSC 7501 record
# as "<state>\t<kind>\t<app>\t<msg>" (working, then blocked, error, done,
# idle), or nothing when no record passes fm_backend_rex_owner_trusted.
fm_backend_rex_trusted_record() {  # <target>
  local status live
  status=$(fm_backend_rex_block_call "$1" program_status) || return 0
  live=$(fm_backend_rex_live_pids "$1") || return 0
  jq -rn --argjson s "$status" --argjson live "$live" --arg mark "$FM_BACKEND_REX_MARK_APP" '
    def clean: tostring | gsub("[\t\r\n]"; " ");
    [$s.records[]? | select((.app // "") as $a | $a != $mark and ($a | startswith($mark + "-") | not)
      and (.owner.pid as $p | $p != null and ($live | index($p)) != null))] as $trusted
    | first(("working", "blocked", "error", "done", "idle") as $want
        | $trusted[] | select(.state == $want)
        | [.state, (.kind // ""), (.app // ""), (.msg // "")] | map(clean) | join("\t"))
    // empty' 2>/dev/null || true
}

# fm_backend_rex_native_state: the state of the block's trusted OSC 7501 record
# (working|blocked|idle|done|error), or empty when none can be trusted.
fm_backend_rex_native_state() {  # <target>
  fm_backend_rex_trusted_record "$1" | cut -f1
}

# fm_backend_rex_busy_state: busy|idle|unknown from the trusted native state.
# Only harnesses that report OSC 7501 ever read busy; callers treat a native
# busy as positive activity evidence only (bin/fm-busy-lib.sh).
fm_backend_rex_busy_state() {  # <target>
  case "$(fm_backend_rex_native_state "$1")" in
    working) printf 'busy' ;;
    idle|done|blocked|error) printf 'idle' ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_rex_rendered_busy_state: busy|idle|unknown from the rendered busy
# footer, the same delivery-only signal the herdr adapter reads, for harnesses
# that do not report OSC 7501.
fm_backend_rex_rendered_busy_state() {  # <target> [harness]
  local cap visible
  cap=$(fm_backend_rex_capture "$1" 40) || { printf 'unknown'; return 0; }
  visible=$(printf '%s' "$cap" | grep -v '^[[:space:]]*$' | tail -12)
  [ -n "$visible" ] || { printf 'unknown'; return 0; }
  if printf '%s' "$visible" | fm_busy_lines_match "${2:-}"; then
    printf 'busy'
  else
    printf 'idle'
  fi
}

# fm_backend_rex_foreground_owner: the composer owner named by the block's
# FOREGROUND process, or nothing when it is not one of the harnesses whose
# composer needs its own identity. Wintermolt is included because its TUI draws
# its own reverse-video cursor cell and parks the terminal cursor on its keybind
# row, so only its anchored process name can scope its placeholder rule; the
# same word reaches the delivery and submit se reads below.
fm_backend_rex_foreground_owner() {  # <target>
  local role pid name path argv0 owner='' base
  fm_backend_rex_process_chain "$1" || return 1
  while IFS=$'\t' read -r role pid name path argv0; do
    [ "$role" = foreground ] || continue
    for base in "${name##*/}" "${argv0##*/}" "${path##*/}"; do
      case "${base#-}" in
        pi|pi-signed|pi-launcher|Pi) owner=pi ;;
        polytoken) owner=polytoken ;;
        command-code) owner=commandcode ;;
        wintermolt) owner=wintermolt ;;
      esac
      [ -z "$owner" ] || break
    done
  done <<EOF
$FM_BACKEND_REX_CHAIN
EOF
  [ -n "$owner" ] || return 1
  printf '%s' "$owner"
}

# fm_backend_rex_composer_identity: the identity probe behind the separated
# (pi, polytoken) composer shape and Command Code's placeholder ceiling.
# Prints "<owner>\t<status>" when the foreground process is one of those
# owners; status is the trusted native state, else the owner's own rendered
# busy footer.
fm_backend_rex_composer_identity() {  # <target>
  local owner native rendered
  owner=$(fm_backend_rex_foreground_owner "$1") || return 1
  native=$(fm_backend_rex_native_state "$1")
  case "$native" in
    working|blocked|idle|done) printf '%s\t%s' "$owner" "$native"; return 0 ;;
  esac
  rendered=$(fm_backend_rex_rendered_busy_state "$1" "$owner")
  case "$rendered" in
    busy) printf '%s\tworking' "$owner" ;;
    idle) printf '%s\tidle' "$owner" ;;
    *) return 1 ;;
  esac
}

# fm_backend_rex_composer_caps: capability facts for the shared classifier
# (bin/fm-composer-lib.sh); the cursor is declared only when the read
# reported one.
fm_backend_rex_composer_caps() {  # <rows> [cursor]
  printf 'styled=1\ncursor=%s\nidentity=1\nrows=%s\n' "${2:-0}" "${1:-0}"
}

# fm_backend_rex_composer_classify: one shared-classifier verdict for the
# screen and cursor row (empty for a cursorless read), fetching identity
# lazily, only when the verdict depends on it.
fm_backend_rex_composer_classify() {  # <target> <screen> <cursor-row>
  local target=$1 screen=$2 cy=$3 caps verdict identity
  caps=$(fm_backend_rex_composer_caps "$(printf '%s\n' "$screen" | wc -l | tr -d '[:space:]')" "${cy:+1}")
  verdict=$(fm_composer_classify_screen "$caps" "$screen" "$cy")
  if [ "$verdict" = need-identity ]; then
    if ! identity=$(fm_backend_rex_composer_identity "$target" 2>/dev/null) || [ -z "$identity" ]; then
      identity='probe-absent'
    fi
    verdict=$(fm_composer_classify_screen "$caps" "$screen" "$cy" "$identity")
    [ "$verdict" != need-identity ] || verdict=unknown
  fi
  printf '%s' "$verdict"
}

# fm_backend_rex_composer_state: thin adapter - the styled derived viewport
# and the cursor row in, the shared verdict out. The whole viewport is read,
# never a bounded tail, so an overlay drawn below the composer cannot push it
# out of view. The cursor-anchored read is tmux's: the shape holding the
# cursor is the composer, so furniture a harness draws below its composer
# (OpenCode 1.19's status line) cannot decide the verdict. Where that read is
# `unknown` - a harness that parks its cursor outside its composer, such as
# Cursor Agent or Command Code, or no cursor at all - the cursorless read
# that picks the bottom-most shape decides, exactly as Rex classified every
# screen before it read the cursor.
fm_backend_rex_composer_state() {  # <target> [expected-label] -> empty|pending|pending-unproven|unknown
  local target=$1 owner verdict=unknown
  fm_backend_rex_screen_read "$target" 2>/dev/null || { printf 'unknown'; return 0; }
  owner=$(fm_backend_rex_foreground_owner "$target" 2>/dev/null || true)
  # Wintermolt draws its own reverse-video cursor cell and parks the terminal
  # cursor on its keybind row (verified live, wintermolt 0.7.0 on rex), so only
  # the cursorless read can name its composer, and its palette-dim placeholder
  # row resolves only under the wintermolt composer scope in
  # bin/fm-composer-lib.sh. Read it that way whenever the foreground process is
  # wintermolt, mirroring bin/fm-tmux-lib.sh's wintermolt reclassification; every
  # other pane keeps the cursor-anchored read and its `unknown` fallback below.
  if [ "$owner" = wintermolt ]; then
    verdict=$(FM_COMPOSER_HARNESS=wintermolt \
      fm_backend_rex_composer_classify "$target" "$FM_BACKEND_REX_SCREEN" '')
    printf '%s' "$verdict"
    return 0
  fi
  if [ -n "$FM_BACKEND_REX_CURSOR_Y" ]; then
    verdict=$(fm_backend_rex_composer_classify "$target" "$FM_BACKEND_REX_SCREEN" "$FM_BACKEND_REX_CURSOR_Y")
  fi
  if [ "$verdict" = unknown ]; then
    verdict=$(fm_backend_rex_composer_classify "$target" "$FM_BACKEND_REX_SCREEN" '')
  fi
  printf '%s' "$verdict"
}

# fm_backend_rex_delivery_busy: busy|idle|unknown for the queued-Enter
# conversion: a trusted native working state, else the rendered busy footer,
# scoped to wintermolt's own pinned footer row when the foreground process is
# wintermolt, so that agreement is evidence rather than a borrowed wording.
fm_backend_rex_delivery_busy() {  # <target>
  local harness=''
  [ "$(fm_backend_rex_busy_state "$1")" != busy ] || { printf 'busy'; return 0; }
  [ "$(fm_backend_rex_foreground_owner "$1" 2>/dev/null || true)" != wintermolt ] || harness=wintermolt
  fm_backend_rex_rendered_busy_state "$1" "$harness"
}

# fm_backend_rex_submit_busy_confirm: poll wintermolt's own rendered footer
# across the budget the caller grants, and report success only when the pane
# proves busy under that scoped signature. A wintermolt footer renders well
# after the shared Enter budget, so the confirmation that follows a submitted
# turn ([footer-budget] = 1) uses the same poll budget the adapter's spawn gate
# already grants that verdict (FM_WINTERMOLT_DELIVERY_POLLS and
# FM_WINTERMOLT_POLL_INTERVAL), exactly as bin/fm-tmux-lib.sh's
# fm_tmux_submit_busy_confirm does. Every other read keeps the caller's retries.
fm_backend_rex_submit_busy_confirm() {  # <target> <retries> <enter-sleep> [footer-budget]
  local target=$1 retries=$2 sleep_s=$3 footer_budget=${4:-} j=0
  if [ "$footer_budget" = 1 ]; then
    retries=${FM_WINTERMOLT_DELIVERY_POLLS:-60}
    sleep_s=${FM_WINTERMOLT_POLL_INTERVAL:-0.5}
  fi
  while [ "$j" -lt "$retries" ]; do
    [ "$(fm_backend_rex_rendered_busy_state "$target" wintermolt)" != busy ] || return 0
    j=$((j + 1))
    [ "$j" -ge "$retries" ] || sleep "$sleep_s"
  done
  return 1
}

# fm_backend_rex_send_text_submit: write <text> in chunks, read the composer
# back, and only then drive the shared verify-and-retry-Enter loop
# (fm_composer_submit_retry_core) against the shared composer verdict, converting
# a still-pending composer whose agent is visibly busy into a queued delivery
# (fm_composer_queued_enter_verdict).
# Echoes empty|pending|pending-unproven|unknown|send-failed.
# The read-back is what makes this safe on rex: `send-failed` means the payload
# provably did not land whole, and it is returned WITHOUT pressing Enter,
# because submitting a fragment would run a truncated steer, brief pointer, or
# command. A burst is replayed (up to FM_BACKEND_REX_TYPE_ATTEMPTS) only when
# the composer provably holds nothing of it; content that is neither the
# pre-typing baseline nor that baseline plus the whole payload is a fragment and
# stops there (`send-failed`, fragment left visible for the supervisor rather
# than typed over). A composer that cannot be read back at all keeps the pre-fix
# best effort - the chunked write is the only protection there - because
# guessing a failure from an unreadable pane would refuse deliveries that did
# land.
fm_backend_rex_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle> [expected-label]
  local target=$1 text=$2 retries=$3 sleep_s=$4 settle=$5 expected_label=${6:-} verdict
  local chunk interval max_attempts attempts=0 typed before=''
  local owner='' baseline_idle=''
  fm_backend_rex_parse_target "$target" || { printf 'unknown'; return 0; }
  owner=$(fm_backend_rex_foreground_owner "$target" 2>/dev/null || true)
  # A wintermolt submit needs the pane's pre-typing idle state: its working row
  # reads `pending-unproven` for the whole turn, so only a pane that provably
  # stood idle before the write may be confirmed through the turn-started
  # transition below, never through a guess.
  if [ "$owner" = wintermolt ] \
     && [ "$(fm_backend_rex_rendered_busy_state "$target" wintermolt)" = idle ]; then
    baseline_idle=1
  fi
  chunk=$(fm_backend_rex_type_chunk)
  interval=$(fm_backend_rex_type_interval)
  max_attempts=${FM_BACKEND_REX_TYPE_ATTEMPTS:-3}
  case "$max_attempts" in '' | *[!0-9]* | 0*) max_attempts=3 ;; esac
  # The baseline is read before the first key, exactly as the function contract
  # says: the words our burst adds are judged against what the composer already
  # held. An `empty` verdict is the one positive proof that it held nothing, and
  # there the baseline is empty rather than the idle placeholder the raw row
  # carries - the same rule the tmux wintermolt path applies. A pane whose
  # composer cannot be read falls back to an empty baseline, and the read-back
  # then answers `unknown` for it instead of empty, so nothing is replayed on
  # that assumption.
  if [ "$(fm_backend_rex_composer_state "$target" "$expected_label")" = empty ]; then
    before=''
  elif before=$(fm_backend_rex_composer_text "$target" "$expected_label"); then
    :
  else
    before=''
  fi
  while :; do
    fm_backend_rex_type_literal "$target" "$text" "$chunk" "$interval" || {
      printf 'send-failed'
      return 0
    }
    sleep "$settle"
    typed=$(fm_backend_rex_typed_state "$target" "$before" "$text" "$expected_label")
    case "$typed" in
      held) break ;;
      nothing)
        # A render can trail the keys; re-read before deciding the burst is
        # missing, so a slow echo never replays text that already landed.
        sleep "$sleep_s"
        typed=$(fm_backend_rex_typed_state "$target" "$before" "$text" "$expected_label")
        case "$typed" in
          held) break ;;
          nothing) ;;
          *) printf 'send-failed'; return 0 ;;
        esac
        attempts=$((attempts + 1))
        [ "$attempts" -lt "$max_attempts" ] || { printf 'send-failed'; return 0; }
        continue
        ;;
      unknown) break ;;
      *)
        # A render can trail the keys by a moment, exactly as the tmux read-back
        # documents, so one grace re-read decides an `other` verdict. Content
        # that is still neither ours nor the pre-typing baseline after that
        # grace is a fragment and is never submitted.
        sleep "$sleep_s"
        [ "$(fm_backend_rex_typed_state "$target" "$before" "$text" "$expected_label")" = held ] && break
        printf 'send-failed'
        return 0
        ;;
    esac
  done
  verdict=$(fm_composer_submit_retry_core fm_backend_rex_send_key fm_backend_rex_composer_state \
    "$target" "$retries" "$sleep_s" "$expected_label")
  # Wintermolt's composer never proves empty after a submitted turn: its working
  # row reads `pending-unproven` whatever the turn is doing. A pane that stood
  # idle before the write and now renders its own busy footer has started the
  # turn, which is exactly the delivery the caller asked to confirm. This is the
  # conversion bin/fm-tmux-lib.sh's enter core makes for the same pane; every
  # other harness keeps `pending-unproven` unproven.
  if [ "$verdict" = pending-unproven ] && [ "$owner" = wintermolt ] && [ "$baseline_idle" = 1 ] \
     && fm_backend_rex_submit_busy_confirm "$target" "$retries" "$sleep_s" 1; then
    verdict=empty
  fi
  if [ "$verdict" = pending ]; then
    verdict=$(fm_composer_queued_enter_verdict "$verdict" "$(fm_backend_rex_delivery_busy "$target")")
  fi
  printf '%s' "$verdict"
}

# fm_backend_rex_block_presence: present|missing|unknown for the target block,
# read through a call that may start a missing personal server, so a stopped
# server resolves to the authoritative not-found its fresh start returns.
fm_backend_rex_block_presence() {  # <target>
  local err rc
  fm_backend_rex_parse_target "$1" || { printf 'unknown'; return 0; }
  err=$(mktemp "${TMPDIR:-/tmp}/fm-rex-err.XXXXXX") || { printf 'unknown'; return 0; }
  fm_backend_rex_cli block call -s "$FM_BACKEND_REX_SESSION" -b "$FM_BACKEND_REX_BLOCK" size >/dev/null 2>"$err"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    rm -f "$err"
    printf 'present'
    return 0
  fi
  if [ "$(fm_backend_rex_failure_class "$rc" "$(cat "$err" 2>/dev/null)")" = missing ]; then
    printf 'missing'
  else
    printf 'unknown'
  fi
  rm -f "$err"
}

# fm_backend_rex_kill: close the task's block (its tab closes with its last
# block) and PROVE it gone: an exact not-found after the close is the proof,
# so a close that failed or left the block alive returns nonzero and the
# caller keeps its records. An already-gone block is success. A per-home
# session left with no windows is then retired.
fm_backend_rex_kill() {  # <target> [unused] [expected-label]
  local sid
  fm_backend_rex_parse_target "$1" || {
    echo "error: malformed rex target '$1'; cannot close it" >&2
    return 1
  }
  sid=$FM_BACKEND_REX_SESSION
  fm_backend_rex_cli block close -s "$sid" "$FM_BACKEND_REX_BLOCK" >/dev/null 2>&1 || true
  case "$(fm_backend_rex_block_presence "$1")" in
    missing) ;;
    present)
      echo "error: rex block $FM_BACKEND_REX_BLOCK is still open after its close" >&2
      return 1
      ;;
    *)
      echo "error: could not confirm rex block $FM_BACKEND_REX_BLOCK closed" >&2
      return 1
      ;;
  esac
  fm_backend_rex_retire_session "$sid"
  return 0
}

# fm_backend_rex_retire_session: kill a per-home session once it holds no
# window. Only a session labeled with THIS home's label is ever killed, never
# the launcher's own session. An unconfirmed launcher claim or unreadable
# view skips the cleanup. Runs under the session lock so a concurrent spawn
# cannot open a tab between the empty check and the kill.
fm_backend_rex_retire_session() {  # <session-id>
  local sid=$1 view launcher_sid launcher_rc=0
  [ -n "$sid" ] || return 0
  launcher_sid=$(fm_backend_rex_launcher_session) || launcher_rc=$?
  [ "$launcher_rc" -ne 1 ] && [ "$sid" != "$launcher_sid" ] || return 0
  fm_backend_rex_session_lock || return 0
  if view=$(fm_backend_rex_session_view "$sid") \
    && printf '%s' "$view" | jq -e --arg want "$(fm_backend_rex_home_label)" \
      '.label == $want and ((.windows // []) | type == "array" and length == 0)' >/dev/null 2>&1; then
    fm_backend_rex_cli kill "$sid" >/dev/null 2>&1 || true
  fi
  fm_backend_rex_session_unlock
  return 0
}

# fm_backend_rex_endpoint_absence_recheck: the control plane's absence proof
# (bin/fm-control-lib.sh's fm_control_endpoint_absence_verdict owns the
# argument). Rex ids are never reused and a session never survives its
# server, so a structured not-found from the server the task was created on
# proves the block is gone. The proof therefore requires the endpoint this
# process reaches (starting a stopped personal server) to equal the recorded
# one. Prints missing|dead|alive|unproven.
fm_backend_rex_endpoint_absence_recheck() {  # <target> <recorded-server>
  local target=$1 recorded=${2:-} now state
  [ -n "$recorded" ] || { printf 'unproven'; return 0; }
  now=$(fm_backend_rex_server_endpoint) || { printf 'unproven'; return 0; }
  [ "$now" = "$recorded" ] || { printf 'unproven'; return 0; }
  case "$(fm_backend_rex_block_presence "$target")" in
    missing) printf 'missing' ;;
    present)
      state=$(fm_backend_rex_agent_state "$target")
      case "$state" in
        dead|alive) printf '%s' "$state" ;;
        *) printf 'unproven' ;;
      esac
      ;;
    *) printf 'unproven' ;;
  esac
}

# fm_backend_rex_list_live: recovery/orphan discovery. One
# "<session-uuid>:<block-uuid>\tfm-<id>" line per live block whose label is
# scoped to this home, read from the live inventory. Read-only: an
# unreachable server lists nothing.
fm_backend_rex_list_live() {
  local list sid prefix view
  prefix="fm-$(fm_backend_rex_home_label)-"
  list=$(fm_backend_rex_read ls --json 2>/dev/null) || return 0
  while IFS= read -r sid; do
    [ -n "$sid" ] || continue
    view=$(fm_backend_rex_session_view "$sid") || continue
    printf '%s' "$view" | jq -r --arg prefix "$prefix" '
      .session_id as $s
      | .windows[]?.layers[]?.blocks[]?
      | select((.label // "") | startswith($prefix))
      | "\($s | sub("^session:"; "")):\(.block_id | sub("^block:"; ""))\tfm-\(.label | ltrimstr($prefix))"' 2>/dev/null
  done <<EOF
$(printf '%s' "$list" | jq -r '.sessions[]?.session_id' 2>/dev/null)
EOF
}

# --- native event push: program_status_changed reader ------------------------
#
# The Rex half of the immediate blocked-state escalation, mirroring the herdr
# subscriber. fm_backend_rex_wait_transition replaces the watcher's blind sleep
# with a bounded `rex do` Lua reader (bin/backends/rex-eventwait.lua) that
# streams program_status_changed, child_exited, and block_closed for the
# watched blocks. Every edge is normalized through fm_transition_record and
# routed through the shared policy and dedupe (bin/fm-transition-lib.sh); a
# status edge counts only when fm_backend_rex_owner_trusted accepts its owner.
# Polling stays the permanent fallback: an incapable Rex, a reader that cannot
# start, or one that ends early all return 2 and the caller sleeps the budget.

# Per-pane escalation dedupe marker prefix, under the state dir
# (bin/fm-transition-lib.sh owns the dedupe contract).
FM_BACKEND_REX_ESCALATED_PREFIX=".rex-escalated-"
# Longest OSC 7501 message carried into a wake reason; the rest is cut.
FM_BACKEND_REX_DETAIL_MAX=${FM_BACKEND_REX_DETAIL_MAX:-160}

# fm_backend_rex_events_capable: the push path's gate - the CLI and jq present
# and both the CLI and the running server at the verified API revision, read
# without starting a server. FM_BACKEND_REX_EVENTS_FORCE overrides the verdict
# for tests (1 = capable, 0 = incapable).
fm_backend_rex_events_capable() {  # <session>
  case "${FM_BACKEND_REX_EVENTS_FORCE:-}" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  fm_backend_rex_version_check read >/dev/null 2>&1
}

# fm_backend_rex_event_reader: run the bounded Lua reader for <session-id> and
# the watched <block-id...> until <timeout> seconds pass. Exits 0 at the
# deadline; nonzero when the reader cannot start. FM_BACKEND_REX_EVENT_READER
# substitutes a whitespace-split command taking the same arguments, so tests
# can replay canned stream lines.
fm_backend_rex_event_reader() {  # <session-id> <timeout> <block-id...>
  local sid=$1 timeout=$2 word blocks
  shift 2
  if [ -n "${FM_BACKEND_REX_EVENT_READER:-}" ]; then
    local cmd=()
    for word in $FM_BACKEND_REX_EVENT_READER; do
      cmd+=("$word")
    done
    "${cmd[@]}" "$sid" "$timeout" "$@"
    return
  fi
  blocks=$(printf '%s\n' "$@" | jq -Rsc '{blocks: split("\n") | map(select(length > 0))}') || return 1
  fm_backend_rex_read 'do' -s "$sid" --for "${timeout}s" \
    "$FM_BACKEND_REX_ROOT/bin/backends/rex-eventwait.lua" --args "$blocks"
}

# fm_backend_rex_edge_detail: the human-readable cause of a blocked edge, from
# Rex's blocked kind (permission|question|auth) and the program's message.
fm_backend_rex_edge_detail() {  # <kind> <msg>
  local kind=$1 msg=$2
  if [ "${#msg}" -gt "$FM_BACKEND_REX_DETAIL_MAX" ]; then
    msg="${msg:0:$FM_BACKEND_REX_DETAIL_MAX}..."
  fi
  if [ -n "$kind" ] && [ -n "$msg" ]; then
    printf '%s: %s' "$kind" "$msg"
  else
    printf '%s' "$kind$msg"
  fi
}

fm_backend_rex_commit_transition() {  # <state_dir> <session> <record>
  fm_transition_commit "$1" "$FM_BACKEND_REX_ESCALATED_PREFIX" "$2" "$3"
}

fm_backend_rex_clear_transition() {  # <state_dir> <window>
  fm_transition_clear "$1" "$FM_BACKEND_REX_ESCALATED_PREFIX" "$2"
}

# fm_backend_rex_wait_transition: the bounded event wait. <session> is the
# recorded session uuid and each <window> a recorded
# "<session-uuid>:<block-uuid>" target. Blocks up to <timeout_secs> for a fresh
# trusted `blocked` edge on a watched block, then prints its normalized record
# (the block uuid as pane_id, Rex's app as agent, kind and message as detail)
# and returns 0. Returns 1 on a clean full-budget wait, and also at once when a
# watched block's program exits or the block closes, so the watcher's poll
# cycle reconciles that task now. Returns 2 when the event path is unusable or
# the reader ended early (the caller sleeps the budget itself).
fm_backend_rex_wait_transition() {  # <session> <timeout_secs> <state_dir> <window...>
  local session=$1 timeout=$2 state=$3
  shift 3
  local w sid='' blocks=() windows=()
  case "$timeout" in ''|*[!0-9]*|0) return 2 ;; esac
  for w in "$@"; do
    fm_backend_rex_parse_target "$w" || continue
    [ "${FM_BACKEND_REX_SESSION#session:}" = "$session" ] || continue
    sid=$FM_BACKEND_REX_SESSION
    blocks+=("$FM_BACKEND_REX_BLOCK")
    windows+=("$w")
  done
  [ "${#blocks[@]}" -gt 0 ] || return 2
  if [ "${FM_BACKEND_EVENTS_CAPABILITY_CONFIRMED:-0}" != 1 ]; then
    fm_backend_rex_events_capable "$session" || return 2
  fi

  local fifo_dir fifo reader_pid line block to kind app owner msg record hit apply_rc
  local rc=1 reader_rc=0 started=$SECONDS level
  fifo_dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-rex-eventwait.XXXXXX") || return 2
  fifo="$fifo_dir/events"
  if ! mkfifo "$fifo" 2>/dev/null; then
    rm -rf "$fifo_dir" 2>/dev/null || true
    return 2
  fi
  fm_backend_rex_event_reader "$sid" "$timeout" "${blocks[@]}" > "$fifo" 2>/dev/null &
  reader_pid=$!
  if ! exec 9< "$fifo"; then
    kill "$reader_pid" 2>/dev/null || true
    wait "$reader_pid" 2>/dev/null || true
    rm -rf "$fifo_dir" 2>/dev/null || true
    return 2
  fi
  if ! IFS= read -r -t "$((timeout + 15))" -u 9 line || [ "$line" != "@subscribed" ]; then
    rc=2
  fi

  # Level reconcile once the reader is listening: a block already blocked
  # since the last wait is returned now, once, and a working one clears its
  # marker, while newer edges queue in the live stream.
  if [ "$rc" -eq 1 ]; then
    for w in "${windows[@]}"; do
      level=$(fm_backend_rex_trusted_record "$w")
      [ -n "$level" ] || continue
      to=$(printf '%s' "$level" | cut -f1)
      kind=$(printf '%s' "$level" | cut -f2)
      app=$(printf '%s' "$level" | cut -f3)
      msg=$(printf '%s' "$level" | cut -f4)
      record=$(fm_transition_record "${w#*:}" "" "" "$to" "$app" "$(fm_backend_rex_edge_detail "$kind" "$msg")")
      if hit=$(fm_transition_apply "$state" "$FM_BACKEND_REX_ESCALATED_PREFIX" "$session" "$record"); then
        printf '%s' "$hit"
        rc=0
        break
      fi
    done
  fi

  # Drain stream edges until a fresh blocked edge, an endpoint-gone edge, or
  # the deadline. Fields are split with cut, not `IFS=$'\t' read`, which would
  # collapse an empty middle field.
  while [ "$rc" -eq 1 ] && IFS= read -r line <&9; do
    [ -n "$line" ] || continue
    block=$(printf '%s' "$line" | cut -f1)
    to=$(printf '%s' "$line" | cut -f2)
    kind=$(printf '%s' "$line" | cut -f3)
    app=$(printf '%s' "$line" | cut -f4)
    owner=$(printf '%s' "$line" | cut -f5)
    msg=$(printf '%s' "$line" | cut -f6)
    fm_backend_rex_id_valid block "$block" || continue
    # Firstmate's own records (bin/fm-rex-marks.sh, the wedge alarm, and the
    # bin/fm-osc7501.sh bridge's app=firstmate-<harness> root record) are
    # never the worker's state; rex-eventwait.lua drops them too.
    case "$app" in "$FM_BACKEND_REX_MARK_APP" | "$FM_BACKEND_REX_MARK_APP"-*) continue ;; esac
    case "$(fm_transition_policy "$to")" in
      actionable|absorb)
        fm_backend_rex_owner_trusted "$session:${block#block:}" "$owner" || continue
        ;;
    esac
    record=$(fm_transition_record "${block#block:}" "" "" "$to" "$app" "$(fm_backend_rex_edge_detail "$kind" "$msg")")
    apply_rc=0
    hit=$(fm_transition_apply "$state" "$FM_BACKEND_REX_ESCALATED_PREFIX" "$session" "$record") || apply_rc=$?
    case "$apply_rc" in
      0) printf '%s' "$hit"; rc=0 ;;
      3) rc=3 ;;
    esac
  done
  [ "$rc" -eq 1 ] || kill "$reader_pid" 2>/dev/null || true
  wait "$reader_pid" 2>/dev/null || reader_rc=$?
  exec 9<&-
  rm -rf "$fifo_dir" 2>/dev/null || true
  case "$rc" in
    0) return 0 ;;
    2) return 2 ;;
    3) return 1 ;;
  esac
  # No edge: a reader that ran the whole budget is a clean wait; one that
  # failed or ended early (its session destroyed) is not, so the caller
  # sleeps rather than spinning.
  [ "$reader_rc" -eq 0 ] && [ $((SECONDS - started)) -ge $((timeout - 1)) ] && return 1
  return 2
}

# --- program status: attention records -----------------------------------------
# Rex shows program status (OSC 7501) as tab spinners and blocked symbols,
# session-picker indicators, the Activity sidebar, the Dock badge, sounds, and
# notifications, and streams every change as `program_status_changed`. A
# record is `ESC ] 7501 ; state=<s>[:kind=<k>][:app=<a>][:id=<i>][:msg=<b64>]
# ESC \`; a record with an id is independent of the pane's root record, so
# Firstmate's own records (app=firstmate, id=fm and its validation-progress
# child id=fm/validate on a worker pane, id=fm-wedge on the supervisor pane)
# never overwrite a harness's report and a harness never overwrites them.
# Those records, and the worker-side bridge's app=firstmate-<harness> root
# record (bin/fm-osc7501.sh), never count as the worker's own state.
# Clearing id=fm also removes id=fm/validate. A worker record's title is the
# task's tab label, which Rex shows as the record's label. Rex drops a `working` or `blocked` record when its
# owning process exits or at the next OSC 133 prompt mark, while `done` and
# `error` persist, so bin/fm-rex-marks.sh re-reads and repairs rather than
# writing once. Since Rex preview.16 the app's sounds and notifications follow
# a pane's main (root) program status only, so a child record badges the tab
# and the Activity sidebar but does not notify; a new mark therefore carries
# an OSC 777 desktop notification in the same write, which Rex streams as
# `desktop_notification` and the app shows as a notification that returns to
# the pane. No API sets a record: it is written to the pane's tty as one small
# write, so it cannot split inside the program's own output.
FM_BACKEND_REX_MARK_APP=firstmate
FM_BACKEND_REX_MARK_ID=fm
FM_BACKEND_REX_PROGRESS_ID=fm/validate
FM_BACKEND_REX_ALERT_ID=fm-wedge
FM_BACKEND_REX_MSG_MAX=120
FM_BACKEND_REX_TITLE_MAX=64
FM_BACKEND_REX_DEV_DIR=${FM_BACKEND_REX_DEV_DIR:-/dev}

# fm_backend_rex_tty: the device path of <target>'s terminal, from its
# foreground process (else its child); fails when it cannot be named.
fm_backend_rex_tty() { # <target>
  local out pid tty
  out=$(fm_backend_rex_block_call "$1" process) || return 1
  pid=$(printf '%s' "$out" | jq -r '.foreground.pid // .child.pid // empty' 2>/dev/null)
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  tty=$(ps -o tty= -p "$pid" 2>/dev/null | tr -d '[:space:]')
  case "$tty" in '' | '?' | '??') return 1 ;; esac
  printf '%s/%s' "$FM_BACKEND_REX_DEV_DIR" "${tty#/dev/}"
}

# fm_backend_rex_status_text: <text> as one record line: control characters
# become spaces and the result is clipped to <max> characters.
fm_backend_rex_status_text() { # <text> <max>
  local text
  text=$(printf '%s' "$1" | tr '\000-\037\177' ' ')
  printf '%s' "${text:0:$2}"
}

# fm_backend_rex_status_sequence: one OSC 7501 report. <msg> and <title> are
# clipped to FM_BACKEND_REX_MSG_MAX and FM_BACKEND_REX_TITLE_MAX characters
# and base64-encoded on one line; <progress> (0-100) is kept only for
# working and blocked.
fm_backend_rex_status_sequence() { # <state> <id> [kind] [msg] [title] [progress]
  local fields="state=$1" msg=${4:-} title=${5:-} progress=${6:-}
  [ -z "${3:-}" ] || fields="$fields:kind=$3"
  fields="$fields:app=$FM_BACKEND_REX_MARK_APP:id=$2"
  if [ "$1" != clear ]; then
    case "$1:$progress" in
      working:[0-9] | working:[1-9][0-9] | working:100 | blocked:[0-9] | blocked:[1-9][0-9] | blocked:100)
        fields="$fields:progress=$progress"
        ;;
    esac
    if [ -n "$title" ]; then
      title=$(fm_backend_rex_status_text "$title" "$FM_BACKEND_REX_TITLE_MAX")
      fields="$fields:title=$(printf '%s' "$title" | base64 | tr -d '\n')"
    fi
    if [ -n "$msg" ]; then
      msg=$(fm_backend_rex_status_text "$msg" "$FM_BACKEND_REX_MSG_MAX")
      fields="$fields:msg=$(printf '%s' "$msg" | base64 | tr -d '\n')"
    fi
  fi
  printf '\033]7501;%s\033\134' "$fields"
}

# fm_backend_rex_notify_sequence: one OSC 777 desktop notification. The
# sequence's own separators and control characters are removed from both
# fields.
fm_backend_rex_notify_sequence() { # <title> <body>
  local title body
  title=$(printf '%s' "$1" | tr ';\a\033\r\n' ',    ')
  body=$(printf '%s' "$2" | tr ';\a\033\r\n' ',    ')
  body=${body:0:$FM_BACKEND_REX_MSG_MAX}
  printf '\033]777;notify;%s;%s\a' "$title" "$body"
}

# fm_backend_rex_tty_write: write <bytes> to <target>'s tty in one write. The
# device is opened for append, which a tty ignores, so a regular file standing
# in for it keeps every write.
fm_backend_rex_tty_write() { # <target> <bytes>
  local dev
  dev=$(fm_backend_rex_tty "$1") || return 1
  [ -w "$dev" ] || return 1
  { printf '%s' "$2" >>"$dev"; } 2>/dev/null
}

# fm_backend_rex_mark: set (or with state `clear`, remove) Firstmate's own
# attention record on a task pane. <state> is blocked|error|done|clear; <kind>
# is permission|question|auth for blocked; <title> is the record's label (the
# task's tab label). Refuses a block that does not carry the task's scoped
# label, so a mark can never land on another pane. With <notify-title>, the
# same write raises a desktop notification whose body is <msg>.
fm_backend_rex_mark() { # <target> <state> [kind] [msg] [expected-label] [notify-title] [title]
  local bytes
  fm_backend_rex_target_ready "$1" "${5:-}" || return 1
  bytes=$(fm_backend_rex_status_sequence "$2" "$FM_BACKEND_REX_MARK_ID" "${3:-}" "${4:-}" "${7:-}")
  [ -z "${6:-}" ] || bytes="$bytes$(fm_backend_rex_notify_sequence "$6" "${4:-}")"
  fm_backend_rex_tty_write "$1" "$bytes"
}

# fm_backend_rex_progress: set Firstmate's validation-progress record
# (id=fm/validate, state working) on a task pane, or with <percent> `clear`
# remove it. An empty <percent> is indeterminate. Rex shows the record's
# progress and message in the tab and pane hover cards. Same label check as
# fm_backend_rex_mark.
fm_backend_rex_progress() { # <target> <percent|clear> [msg] [expected-label] [title]
  local bytes
  fm_backend_rex_target_ready "$1" "${4:-}" || return 1
  if [ "$2" = clear ]; then
    bytes=$(fm_backend_rex_status_sequence clear "$FM_BACKEND_REX_PROGRESS_ID")
  else
    bytes=$(fm_backend_rex_status_sequence working "$FM_BACKEND_REX_PROGRESS_ID" "" "${3:-}" "${5:-}" "$2")
  fi
  fm_backend_rex_tty_write "$1" "$bytes"
}

# --- state tint -----------------------------------------------------------------
# Rex's set_theme is not applied while a client owns the pane, and the app owns
# every pane it shows, so the only tint that works is in-band: OSC 11 sets the
# pane's default background and OSC 111 restores the theme's. The tint only
# changes cells the program leaves at the default background, a harness that
# chose its theme from the background at startup keeps that theme, and it
# persists until reset. Firstmate never sends an OSC 11 query: the terminal
# answers it on the pane's input, which the harness would read as typed text.

# fm_backend_rex_tint_sequence: OSC 11 for <#rrggbb>, or OSC 111 for `reset`.
fm_backend_rex_tint_sequence() { # <#rrggbb|reset>
  case "$1" in
    reset) printf '\033]111\033\134' ;;
    \#[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) printf '\033]11;%s\033\134' "$1" ;;
    *) return 1 ;;
  esac
}

# fm_backend_rex_tint: tint a task pane's background, or with `reset` restore
# it. Same label check as fm_backend_rex_mark.
fm_backend_rex_tint() { # <target> <#rrggbb|reset> [expected-label]
  local bytes
  bytes=$(fm_backend_rex_tint_sequence "$2") || return 1
  fm_backend_rex_target_ready "$1" "${3:-}" || return 1
  fm_backend_rex_tty_write "$1" "$bytes"
}

# fm_backend_rex_status_records: the pane's program-status records as one JSON
# array; fails when the pane cannot be read.
fm_backend_rex_status_records() { # <target>
  local out
  out=$(fm_backend_rex_block_call "$1" program_status) || return 1
  printf '%s' "$out" | jq -ce '.records | if type == "array" then . else error("no records") end' 2>/dev/null
}

# fm_backend_rex_mark_read: "<state>\t<kind>\t<msg>\t<title>\t<progress>" of
# Firstmate's own record <id> (default the attention mark, id=fm) on the pane
# (empty fields when it has none, which reads as `clear`); fails when the pane
# cannot be read.
fm_backend_rex_mark_read() { # <target> [id]
  local records
  records=$(fm_backend_rex_status_records "$1") || return 1
  printf '%s' "$records" | jq -r --arg app "$FM_BACKEND_REX_MARK_APP" --arg id "${2:-$FM_BACKEND_REX_MARK_ID}" '
    ([.[] | select(.id == $id and .app == $app)] | first) as $r
    | if $r == null then "clear\t\t\t\t"
      else "\($r.state // "")\t\($r.kind // "")\t\($r.msg // "")\t\($r.title // "")\t\($r.progress // "")" end' 2>/dev/null
}

# fm_backend_rex_alert: the away daemon's wedge alarm on Firstmate's own pane:
# a blocked record (id=fm-wedge, kind permission) plus an OSC 777 desktop
# notification, in one write. fm_backend_rex_alert_clear removes the record.
fm_backend_rex_alert() { # <target> <title> <body>
  fm_backend_rex_parse_target "$1" || return 1
  fm_backend_rex_tty_write "$1" \
    "$(fm_backend_rex_status_sequence blocked "$FM_BACKEND_REX_ALERT_ID" permission "$3")$(fm_backend_rex_notify_sequence "$2" "$3")"
}
fm_backend_rex_alert_clear() { # <target>
  fm_backend_rex_parse_target "$1" || return 1
  fm_backend_rex_tty_write "$1" "$(fm_backend_rex_status_sequence clear "$FM_BACKEND_REX_ALERT_ID")"
}
