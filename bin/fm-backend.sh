#!/usr/bin/env bash
# fm-backend.sh - runtime-backend selection, meta helpers, selector resolution,
# and dispatch for firstmate's session-provider abstraction.
#
# Design: data/fm-backend-design-d7/report.md ("Backend Interface") and
# data/fm-backend-design-d7/herdr-addendum.md ("Events as the core
# abstraction"). P1 extracted the tmux command sequences that fm-send.sh,
# fm-peek.sh, fm-watch.sh, fm-spawn.sh, and fm-teardown.sh already ran inline
# into bin/backends/tmux.sh, with those SAME command sequences, so the default
# (tmux) path stays byte-identical. P2 adds bin/backends/herdr.sh, a verified
# spawn-capable backend with its own required CI lane, behind `--backend
# herdr`/`FM_BACKEND=herdr`/`config/backend`, and behind runtime auto-detection
# when firstmate itself is running inside herdr with no explicit backend setting;
# see herdr-addendum.md and data/fm-backend-design-d7/herdr-verification-p2.md for
# its empirical basis.
# P3 adds bin/backends/zellij.sh, also EXPERIMENTAL and spawn-capable, behind
# `--backend zellij`/`FM_BACKEND=zellij`/`config/backend` - NOT behind runtime
# auto-detection (report.md's Open Question #2: start with a dedicated
# background session for predictability, unlike tmux's/herdr's ambient-session
# reuse); see report.md's "Zellij Backend" section and docs/zellij-backend.md
# for its empirical basis. P4 makes Orca spawn-capable: Orca owns both the
# task worktree and the terminal endpoint. P5 adds bin/backends/cmux.sh, also
# EXPERIMENTAL and spawn-capable, behind `--backend cmux`/`FM_BACKEND=cmux`/
# `config/backend`, and behind runtime auto-detection when firstmate itself is
# running inside a cmux-spawned terminal (primary CMUX_WORKSPACE_ID marker, or
# the documented macOS fallback signals when cmux's claude wrapper strips that
# marker) with no explicit backend setting - unlike Orca, which stays
# never-auto-detected because it also owns the task worktree; see
# docs/cmux-backend.md for its empirical basis. P6 adds bin/backends/paseo.sh,
# also EXPERIMENTAL and spawn-capable, EXPLICIT-ONLY like zellij and orca:
# `--backend paseo`, `FM_BACKEND=paseo`, or config/backend, never runtime
# auto-detection. Paseo stamps PASEO_* markers into every descendant process
# (a tmux server started from a Paseo tab inherits them), so an inherited
# marker is not a selection; see docs/paseo-backend.md. P7 adds
# bin/backends/rex.sh, also EXPERIMENTAL and spawn-capable, behind `--backend
# rex`/`FM_BACKEND=rex`/config/backend, and behind runtime auto-detection when
# firstmate itself runs directly inside a Rex block (TERM_PROGRAM=rex with
# REX_BLOCK); see docs/rex-backend.md.
# The experimental T3 Code adapter owns agent sessions over T3's /mcp while
# Treehouse owns task worktrees. It is selected explicitly only.
# P8 adds bin/backends/tern.sh (Stencil Tern), also EXPERIMENTAL, spawn-capable,
# and session-provider-only, EXPLICIT-ONLY like zellij, orca, and paseo:
# `--backend tern`, `FM_BACKEND=tern`, or config/backend, never runtime
# auto-detection. Tern stamps TERM_PROGRAM=tern and TERN_PANE into every block
# it spawns (a tmux server or Herdr client started inside a block inherits
# them), so an inherited marker is not a selection; see docs/tern-backend.md.
# bin/backends/hc.sh adds herdr-core (`hc`, the core under Herdr.app), also
# EXPERIMENTAL, spawn-capable, and session-provider-only; see
# docs/hc-backend.md "Runtime auto-detection" for its selection contract.
# Codex App is intentionally not in the known set yet.
# docs/codex-app-backend.md owns that blocked backend contract.
#
# Compatibility contract: a task's meta may omit `backend=`; every reader here
# treats that as `tmux` (fm_backend_of_meta), and fm-spawn.sh does not write
# `backend=tmux` for a default-backend task, so existing and newly spawned
# default-path metas stay byte-identical. Only a task spawned on a non-tmux
# spawn-capable backend, currently herdr, zellij, orca, cmux, paseo, rex, or
# t3code, tern, or hc, carries an explicit `backend=` line.
#
# Event-source framing (herdr-addendum "Events as the core abstraction"): a
# backend's supervision surface is conceptually an EVENT SOURCE - it produces
# task events (status-changed, went-stale, exited) that map onto firstmate's
# existing signal/stale/check/heartbeat wake vocabulary. The tmux adapter has
# no native event push, so fm-watch.sh's poll loop over the pull primitives
# below (capture, list-live, busy-state via regex) IS the default event-source
# implementation that synthesizes those events; P1 only names that seam, it
# does not change the loop's behavior. The pull primitives also stay available
# on their own for on-demand reads (fm-peek.sh, fm-crew-state.sh).

FM_BACKEND_SCRIPT=${BASH_SOURCE[0]:-$0}
FM_BACKEND_LIB_DIR="$(d=${FM_BACKEND_SCRIPT%/*}; [ "$d" != "$FM_BACKEND_SCRIPT" ] || d=.; cd "${d:-/}" && pwd)"
unset FM_BACKEND_SCRIPT
FM_BACKEND_DEFAULT_ROOT="$(cd "$FM_BACKEND_LIB_DIR/.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_BACKEND_DEFAULT_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
FM_BACKEND_CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# Verified backend adapters. Extend only after a backend gets its own
# bin/backends/<name>.sh and empirical verification, mirroring AGENTS.md
# section 4's harness-verification discipline. herdr is verified (P2;
# data/fm-backend-design-d7/herdr-addendum.md) and has its own required CI lane,
# with current coverage in docs/herdr-backend.md and
# docs/verification/runtime-backends.md. zellij is EXPERIMENTAL (P3;
# data/fm-backend-design-d7/report.md "Zellij Backend") - verified against the
# real 0.44.0 binary (docs/zellij-backend.md). orca is EXPERIMENTAL and
# spawn-capable; unlike tmux/herdr/zellij it is also the worktree provider.
# cmux is EXPERIMENTAL and spawn-capable, session-provider-only like
# herdr/zellij - verified against the real 0.64.17 binary (docs/cmux-backend.md).
# paseo is EXPERIMENTAL and spawn-capable, session-provider-only like
# herdr/zellij/cmux - verified against the real Paseo daemon on 127.0.0.1:6767
# (docs/paseo-backend.md).
# rex is EXPERIMENTAL and spawn-capable, session-provider-only like herdr -
# verified against the real Rex server at API revision 5 (docs/rex-backend.md).
# t3code is EXPERIMENTAL and spawn-capable: T3 Code owns the
# agent session over T3's /mcp endpoint while Treehouse keeps the worktree
# (docs/t3code-backend.md).
# tern is EXPERIMENTAL and spawn-capable, session-provider-only like cmux
# (docs/tern-backend.md); docs/verification/runtime-backends.md records what
# was exercised against a real Tern.
# codex-app remains deliberately absent; see docs/codex-app-backend.md.
# hc is EXPERIMENTAL and spawn-capable, session-provider-only like tmux
# (docs/hc-backend.md).
FM_BACKEND_KNOWN="tmux herdr zellij orca cmux paseo rex t3code tern hc"
FM_BACKEND_SPAWN="tmux herdr zellij orca cmux paseo rex t3code tern hc"

# fm_backend_list_contains: whitespace-delimited membership without relying on
# shell word splitting. fm-backend.sh is normally sourced by bash scripts, but
# zsh diagnostics can source it too, so backend-name matching must stay portable.
fm_backend_list_contains() {  # <list> <name>
  local list=$1 name=$2
  case "$name" in
    *[[:space:]]*) return 1 ;;
  esac
  case " $list " in
    *" $name "*) return 0 ;;
  esac
  return 1
}

fm_backend_is_known() {  # <name>
  fm_backend_list_contains "$FM_BACKEND_KNOWN" "$1"
}

# fm_backend_detect: detect the runtime firstmate itself is CURRENTLY executing
# inside, from verified environment markers (mirrors bin/fm-harness.sh's
# env-marker detection layer for harnesses). Prints the detected backend name
# and returns 0, or returns 1 when nothing is detected. Nesting resolves
# INNERMOST-first: tmux sets $TMUX in every process running inside it, even a
# tmux started inside a herdr pane, so $TMUX is checked first and wins over
# HERDR_ENV=1 in that nested case. herdr injects HERDR_ENV=1 (plus
# HERDR_SOCKET_PATH/HERDR_PANE_ID) into every process it manages a pane for;
# HERDR_ENV=1 alone (no $TMUX) selects herdr. cmux injects CMUX_WORKSPACE_ID
# (plus CMUX_SURFACE_ID/CMUX_SOCKET_PATH and the legacy CMUX_TAB_ID/
# CMUX_PANEL_ID aliases) into every terminal surface it spawns - verified from
# the shipped source (`TerminalSurface+StartupEnvironment.swift`'s
# `applyManagedCmuxContextEnvironment`, which marks all five keys
# `protectedKeys`, i.e. non-overridable) and corroborated by cmux's own CLI
# (`cmux_open.swift`) reading `CMUX_WORKSPACE_ID`/`CMUX_SURFACE_ID` as its own
# ambient-target fallback, exactly how `$TMUX` and `HERDR_ENV` work for their
# backends. CMUX_WORKSPACE_ID, not CMUX_SOCKET_PATH, is the chosen marker:
# CMUX_SOCKET_PATH is independently documented as a user-settable override for
# pointing the CLI at a non-default socket, so its mere presence would not
# reliably mean "running inside a cmux-spawned terminal" the way
# CMUX_WORKSPACE_ID does. cmux is checked after tmux and herdr because it is
# a terminal application (the outermost layer, like iTerm2/Terminal.app), not
# a session multiplexer - both tmux and herdr can run nested inside a
# cmux-provided shell, but cmux cannot run nested inside either of them, so a
# tmux or herdr marker set alongside CMUX_WORKSPACE_ID always means that
# multiplexer is the innermost, currently-executing layer and must win.
# Rex injects TERM_PROGRAM=rex plus REX_BLOCK/REX_SERVER/REX_BIN_DIR
# into every block's process tree (verified live, docs/rex-backend.md
# "Runtime auto-detection"). Both are required: REX_* survive into a tmux or
# Herdr started inside a Rex block, while TERM_PROGRAM is rewritten by the
# nested multiplexer, so TERM_PROGRAM=rex with REX_BLOCK means Rex is the
# innermost layer. It is checked after tmux and herdr, which already win in
# that nested case through their own markers, and before cmux, whose markers
# a Rex server started from a cmux tab could have inherited.
#
# cmux FALLBACK signals (docs/cmux-backend.md "Runtime auto-detection" owns
# the empirical record): cmux's bundled `claude` PATH shim routes through
# cmux-claude-wrapper, whose passthrough path unsets every CMUX_* variable
# before exec'ing the real binary - so a claude-harness firstmate launched in
# a cmux tab can have NO CMUX_WORKSPACE_ID at all. When that primary marker is
# absent (and only then), two macOS-only fallback signals are consulted:
#   1. __CFBundleIdentifier == com.cmuxterm.app - LaunchServices' app-identity
#      env var, inherited by every process a cmux tab spawns and NOT stripped
#      by the wrapper (it only unsets CMUX_*, TERMINFO, and CLAUDECODE).
#      Authoritative in the common wrapper-strip case, but also inherited into
#      every pane of a tmux server started from a cmux tab - the $TMUX check
#      winning FIRST is what keeps that false positive absorbed.
#   2. Process ancestry reaching the running cmux app (resolved by bundle id
#      via lsappinfo, plus a bundle-shaped `ps` comm match so the install
#      location is never hardcoded). Authoritative when the environment was
#      scrubbed entirely (no bundle id to inherit); NOT usable from inside
#      tmux, where the tmux server reparents to launchd and the chain never
#      reaches cmux - which is fine, because $TMUX already won there.
# The Herdr app (herdr-app, the native window over herdr-core) is checked
# LAST, after every marker a layer of this process's own runtime could set:
# herdr-core strips everything but terminal-identity vars when it starts a
# terminal, so an app-created terminal can never legitimately carry $TMUX,
# HERDR_ENV, Rex's pair, or a cmux marker - and a marker set that IS
# contradictory (e.g. cmux markers inherited by the whole core through an app
# launched from a cmux tab) keeps the earlier check's verdict instead of
# forcing a new switch. Exactly one app signal selects hc (docs/hc-backend.md
# "Runtime auto-detection" owns the contract):
#   app-terminal: this process's own terminal carries a non-empty
#      herdr.space label in its core's record - the exact condition the app
#      projects a terminal into its window (herdr-app 0.1.11 window.rs
#      groups by non-empty herdr.space and stamps it, with herdr.tab, on
#      every terminal it creates). The claim is verified from the record,
#      not from env: an app terminal's own env is deliberately identical to
#      any other hc terminal's (the app asks for TERM_PROGRAM=herdr in
#      terminal.run's env, and the core's child_env normalizes it to
#      "ghostty" for every terminal, app-created or not). The read-only
#      `hc get` runs only behind a live unix-connect probe of
#      HC_TERMINAL_SOCKET, because `hc` STARTS a core on contact with a
#      missing socket - a bare call could create state. The terminal's
#      socket must also be the very core a spawn reaches - the adapter's
#      ${HC_SESSION:-default} endpoint (fm_backend_detect_hc_core_sock),
#      probed live rather than started, because the adapter's
#      container_ensure STARTS a missing core - so a terminal on some other
#      core never steers the spawn.
# A live herdr-app.sock or an open window is deliberately NOT a signal:
# every process on the host sees it, so it cannot tell a firstmate inside
# an app terminal from one on a bare shell while the window happens to be
# open elsewhere - verified live against the real app, where marker-less
# processes selected hc only because a window existed. The toolchain gate
# still applies: the adapter's own version gate (an executable FM_HC_BIN,
# or herdr-core/hc on PATH reporting `hc x.y.z` at or above its verified
# minimum - other tools ship an `hc` name and an older core would only
# fail the spawn's container check later), plus jq. A live app-terminal
# candidate failing it is NOT a detection: the probe records
# app-terminal-unusable in FM_BACKEND_DETECT_SIGNAL so fm_backend_resolve
# can say why it did not switch.
# Callers needing the winning signal read FM_BACKEND_DETECT_SIGNAL (set to
# TMUX, HERDR_ENV, TERM_PROGRAM, CMUX_WORKSPACE_ID, bundle-id, ancestry,
# or app-terminal) and FM_BACKEND_DETECTED after a direct
# (non-command-substitution) call.
FM_BACKEND_CMUX_BUNDLE_ID="com.cmuxterm.app"

fm_backend_detect() {
  FM_BACKEND_DETECTED=""
  FM_BACKEND_DETECT_SIGNAL=""
  if [ -n "${TMUX:-}" ]; then
    FM_BACKEND_DETECTED=tmux
    FM_BACKEND_DETECT_SIGNAL=TMUX
    printf 'tmux'
    return 0
  fi
  if [ "${HERDR_ENV:-}" = "1" ]; then
    FM_BACKEND_DETECTED=herdr
    FM_BACKEND_DETECT_SIGNAL=HERDR_ENV
    printf 'herdr'
    return 0
  fi
  if [ "${TERM_PROGRAM:-}" = rex ] && [ -n "${REX_BLOCK:-}" ]; then
    FM_BACKEND_DETECTED=rex
    FM_BACKEND_DETECT_SIGNAL=TERM_PROGRAM
    printf 'rex'
    return 0
  fi
  if [ -n "${CMUX_WORKSPACE_ID:-}" ]; then
    FM_BACKEND_DETECTED=cmux
    FM_BACKEND_DETECT_SIGNAL=CMUX_WORKSPACE_ID
    printf 'cmux'
    return 0
  fi
  if fm_backend_detect_cmux_fallback; then
    FM_BACKEND_DETECTED=cmux
    printf 'cmux'
    return 0
  fi
  if fm_backend_detect_herdr_app; then
    FM_BACKEND_DETECTED=hc
    printf 'hc'
    return 0
  fi
  # Paseo is deliberately NOT detected here. Its PASEO_* markers and the
  # sh.paseo.desktop bundle id reach every descendant process, including a
  # tmux server started from a Paseo tab, so their presence never proves the
  # captain chose Paseo (docs/paseo-backend.md "Selection is explicit").
  # Tern is likewise NOT detected here. TERM_PROGRAM=tern and TERN_PANE reach
  # every descendant process of a Tern block, including a tmux server or Herdr
  # client started inside it, so their presence never proves the captain chose
  # Tern (docs/tern-backend.md "Selection is explicit").
  # Bare hc markers without the Herdr app claim above are not a selection
  # either: HC_TERMINAL_ID reaches every process an hc terminal starts
  # (docs/hc-backend.md "Runtime auto-detection").
  return 1
}

# fm_backend_unix_sock_live: a process is accepting unix-socket connections
# at <path> right now - a real connect, not liveness by file shape: a stale
# socket file refuses, an absent one never binds. python3 is required
# (firstmate's toolchain already relies on it); nc's -U/-z flags are
# unreliable for this on macOS.
fm_backend_unix_sock_live() {  # <path>
  command -v python3 >/dev/null 2>&1 || return 1
  [ -S "$1" ] || return 1
  python3 - "$1" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.settimeout(0.75)
try:
    s.connect(sys.argv[1])
except OSError:
    sys.exit(1)
PY
}

# fm_backend_detect_hc_usable: check the base toolchain before selecting hc.
# The binary gate rejects unrelated tools that also ship as `hc`. Spawn's
# container check owns the stricter floor for kept terminals.
fm_backend_detect_hc_usable() {
  command -v jq >/dev/null 2>&1 || return 1
  fm_backend_source hc >/dev/null 2>&1 || return 1
  fm_backend_hc_version_check >/dev/null 2>&1
}

# fm_backend_detect_hc_core_sock: the socket of the core the hc adapter
# reaches for a new spawn, resolved WITHOUT contacting hc (any hc call starts
# a missing core). FM_HC_SOCKET is the adapter's deliberate pin; otherwise
# hc's own layout for ${HC_SESSION:-default}, measured on hc 0.1.14:
# $XDG_RUNTIME_DIR/herdr-core/<session>.sock when XDG_RUNTIME_DIR is set,
# else ${XDG_STATE_HOME:-$HOME/.local/state}/herdr-core/<session>/<session>.sock.
# A layout this misses only fails the liveness probe - no switch, never a
# wrong or newly started core.
fm_backend_detect_hc_core_sock() {
  local session=${HC_SESSION:-default}
  if [ -n "${FM_HC_SOCKET:-}" ]; then
    printf '%s' "$FM_HC_SOCKET"
  elif [ -n "${XDG_RUNTIME_DIR:-}" ]; then
    printf '%s/herdr-core/%s.sock' "$XDG_RUNTIME_DIR" "$session"
  else
    printf '%s/herdr-core/%s/%s.sock' "${XDG_STATE_HOME:-$HOME/.local/state}" "$session" "$session"
  fi
}

# fm_backend_detect_herdr_app_terminal: this process's own terminal record
# carries a non-empty herdr.space label, the exact condition the app uses to
# show a terminal in the window. The caller has already proven
# HC_TERMINAL_SOCKET live (a bare `hc get` against a missing socket starts a
# core) and the toolchain usable, which also sourced the adapter, so
# fm_backend_hc_bin is available here. A get failure or empty label is a miss.
fm_backend_detect_herdr_app_terminal() {
  local bin space
  bin=$(fm_backend_hc_bin) || return 1
  # `env -u HC_SESSION` lets the pinned socket alone name the endpoint; an
  # inherited session could point at another core.
  space=$(env -u HC_SESSION HC_SOCKET="$HC_TERMINAL_SOCKET" "$bin" get "$HC_TERMINAL_ID" --json 2>/dev/null \
    | jq -r '.labels["herdr.space"] // ""' 2>/dev/null) || return 1
  [ -n "$space" ]
}

# fm_backend_detect_herdr_app: the single Herdr app signal documented on
# fm_backend_detect. On a detection sets FM_BACKEND_DETECT_SIGNAL to
# app-terminal and returns 0. A live app-terminal candidate with no usable
# hc toolchain sets app-terminal-unusable and returns 1; with no such
# candidate it leaves the globals alone and returns 1.
fm_backend_detect_herdr_app() {
  local core
  if [ -n "${HC_TERMINAL_ID:-}" ] && [ -n "${HC_TERMINAL_SOCKET:-}" ] \
    && fm_backend_unix_sock_live "$HC_TERMINAL_SOCKET"; then
    if ! fm_backend_detect_hc_usable; then
      FM_BACKEND_DETECT_SIGNAL=app-terminal-unusable
      return 1
    fi
    core=$(fm_backend_detect_hc_core_sock)
    if [ "$HC_TERMINAL_SOCKET" -ef "$core" ] && fm_backend_detect_herdr_app_terminal; then
      FM_BACKEND_DETECT_SIGNAL=app-terminal
      return 0
    fi
  fi
  return 1
}

# fm_backend_detect_cmux_fallback: the two macOS-only cmux fallback signals
# (see fm_backend_detect's header comment). Sets FM_BACKEND_DETECT_SIGNAL to
# bundle-id or ancestry on success. Cheap-first: the bundle-id check is a pure
# env read; the ancestry walk (subprocess-per-hop) runs only when it misses.
fm_backend_detect_cmux_fallback() {
  [ "$(uname 2>/dev/null)" = Darwin ] || return 1
  if [ "${__CFBundleIdentifier:-}" = "$FM_BACKEND_CMUX_BUNDLE_ID" ]; then
    FM_BACKEND_DETECT_SIGNAL=bundle-id
    return 0
  fi
  if fm_backend_detect_cmux_app_is_ancestor; then
    FM_BACKEND_DETECT_SIGNAL=ancestry
    return 0
  fi
  return 1
}

# fm_backend_detect_cmux_app_pid: the running cmux app's pid, resolved by
# bundle id via lsappinfo (`"pid"=<n>`), or failure when lsappinfo is missing,
# errors, or the app is not running (lsappinfo prints nothing, exit 0).
fm_backend_detect_cmux_app_pid() {
  command -v lsappinfo >/dev/null 2>&1 || return 1
  local out pid
  out=$(lsappinfo info -only pid -app "$FM_BACKEND_CMUX_BUNDLE_ID" 2>/dev/null) || return 1
  pid=${out##*=}
  pid=$(printf '%s' "$pid" | tr -d '[:space:]"')
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$pid"
}

# fm_backend_detect_cmux_app_is_ancestor: walk this process's parent chain and
# report whether it reaches the cmux app - matching either the lsappinfo-
# resolved pid (bundle id, no path assumption) or a bundle-shaped comm path
# (`*/cmux.app/Contents/MacOS/cmux`, any install location) when lsappinfo
# could not resolve one. Stops at launchd (ppid 1), where a tmux server that
# was started from a cmux tab has already reparented - ancestry can never
# false-positive from inside tmux.
fm_backend_detect_cmux_app_is_ancestor() {
  local cmux_pid pid ppid comm hops=0
  cmux_pid=$(fm_backend_detect_cmux_app_pid) || cmux_pid=""
  pid=$$
  while [ "$hops" -lt 32 ]; do
    if [ -n "$cmux_pid" ] && [ "$pid" = "$cmux_pid" ]; then
      return 0
    fi
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || comm=""
    comm="${comm#"${comm%%[![:space:]]*}"}"
    comm="${comm%"${comm##*[![:space:]]}"}"
    [ -n "$comm" ] || return 1
    case "$comm" in
      */cmux.app/Contents/MacOS/cmux) return 0 ;;
    esac
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    case "$ppid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$ppid" -gt 1 ] || return 1
    pid=$ppid
    hops=$((hops + 1))
  done
  return 1
}

# fm_backend_explicit_name: the explicitly selected backend, FM_BACKEND env
# then config/backend; returns 1 when neither selects one. fm_backend_resolve and
# the away-mode t3code discovery gate (bin/fm-supervisor-target-lib.sh) share it.
fm_backend_explicit_name() {
  local line v
  if [ -n "${FM_BACKEND:-}" ]; then
    printf '%s' "$FM_BACKEND"
    return 0
  fi
  [ -f "$FM_BACKEND_CONFIG_DIR/backend" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    v=$(printf '%s' "$line" | tr -d '[:space:]')
    if [ -n "$v" ]; then
      printf '%s' "$v"
      return 0
    fi
  done < "$FM_BACKEND_CONFIG_DIR/backend"
  return 1
}

# fm_backend_resolve: resolve the ACTIVE backend for a NEW spawn into
# FM_BACKEND_RESOLVED, absent an explicit per-task override. Precedence:
# FM_BACKEND env, then config/backend (a single word on its first non-empty
# line, mirroring config/crew-harness), then runtime auto-detection
# (fm_backend_detect), then default tmux. A per-task `--backend` flag is
# parsed by the caller (fm-spawn.sh) and takes precedence over this
# resolution entirely; it is not read here. Auto-detect fires only when
# nothing was explicitly configured, so an explicit setting always wins and
# leaves FM_BACKEND_DETECTED/FM_BACKEND_DETECT_SIGNAL empty. Called directly
# (not in a command substitution), the one detection that chose the backend
# also leaves its signal globals for the caller's provenance record.
# Auto-detected herdr and rex stay silent like tmux. Auto-detected cmux
# prints a loud stderr notice because it remains experimental. The cmux
# notice names the winning signal, so a fallback-detected cmux (bundle id or
# ancestry, after the claude wrapper stripped CMUX_WORKSPACE_ID) is visibly
# distinct from the primary-marker case. An hc selection from the Herdr app
# signal prints the same class of notice; a live app-terminal candidate that
# cannot select (no usable toolchain) is not a detection, and a notice names
# the missing piece instead of switching.
# Paseo and tern are never auto-detected, so they only ever come out of this
# function from FM_BACKEND or config/backend.
fm_backend_resolve() {
  local marker toolchain
  FM_BACKEND_DETECTED=""
  FM_BACKEND_DETECT_SIGNAL=""
  FM_BACKEND_RESOLVED=$(fm_backend_explicit_name) && return 0
  if fm_backend_detect >/dev/null; then
    FM_BACKEND_RESOLVED=$FM_BACKEND_DETECTED
    case "$FM_BACKEND_RESOLVED" in
      cmux)
        case "$FM_BACKEND_DETECT_SIGNAL" in
          bundle-id) marker="FALLBACK signal __CFBundleIdentifier=$FM_BACKEND_CMUX_BUNDLE_ID; CMUX_WORKSPACE_ID absent, stripped by cmux's bundled claude wrapper" ;;
          ancestry) marker="FALLBACK signal process-ancestry reaching the running cmux app; CMUX_WORKSPACE_ID absent, stripped by cmux's bundled claude wrapper" ;;
          *) marker="CMUX_WORKSPACE_ID" ;;
        esac
        echo "NOTICE: auto-detected cmux runtime ($marker) - spawning into the EXPERIMENTAL cmux backend. Set config/backend or pass --backend tmux to opt out." >&2
        ;;
      hc)
        case "$FM_BACKEND_DETECT_SIGNAL" in
          app-terminal) marker="a Herdr-app-projected terminal (${HC_SESSION:-default}:${HC_TERMINAL_ID:-?} carries a herdr.space label)" ;;
          *) marker="$FM_BACKEND_DETECT_SIGNAL" ;;
        esac
        echo "NOTICE: auto-detected $marker - spawning into the EXPERIMENTAL hc backend with Herdr app presentation (herdr.space/herdr.tab labels). Set config/backend or pass --backend <name> to opt out." >&2
        ;;
    esac
    return 0
  fi
  toolchain="no usable hc toolchain (an executable FM_HC_BIN, or herdr-core/hc on PATH reporting 'hc x.y.z' at or above the verified minimum ${FM_BACKEND_HC_MIN_VERSION:-version}, and jq)"
  case "$FM_BACKEND_DETECT_SIGNAL" in
    app-terminal-unusable)
      echo "NOTICE: running in a live hc terminal (${HC_SESSION:-default}:${HC_TERMINAL_ID:-?}) but $toolchain can verify a Herdr app projection; staying on the default backend. See docs/hc-backend.md." >&2
      ;;
  esac
  FM_BACKEND_RESOLVED=tmux
}

# fm_backend_name: fm_backend_resolve for callers that only need the name.
fm_backend_name() {
  fm_backend_resolve
  printf '%s' "$FM_BACKEND_RESOLVED"
}

# fm_backend_validate: refuse an unknown backend LOUDLY. Silent on success.
fm_backend_validate() {  # <name>
  local name=$1
  if ! fm_backend_is_known "$name"; then
    echo "error: unknown backend '$name' (known: $FM_BACKEND_KNOWN)" >&2
    return 1
  fi
  return 0
}

fm_backend_validate_spawn() {  # <name>
  local name=$1
  fm_backend_validate "$name" || return 1
  fm_backend_list_contains "$FM_BACKEND_SPAWN" "$name" && return 0
  echo "error: backend '$name' does not support task spawning yet (spawn-supported: $FM_BACKEND_SPAWN)" >&2
  return 1
}

# --- capability question -----------------------------------------------------
#
# fm_backend_capability is the one question core asks about what a backend can
# do, in place of matching backend names at each call site. Every built-in
# backend answers from the table below, one row per backend, so each backend
# states what it can and cannot do in one place. Answers are static: none
# depends on runtime state, so a restart cannot change one.
#
# A flag answers exactly `yes` or `no`, and every flag is phrased so that `no`
# is the cautious answer. A list answers one or more words. The capabilities,
# each named after the code that asks it:
#   visible-capture    flag: a verified viewport-only read
#                      (fm_backend_visible_capture_supported says why each is).
#   push               flag: a native transition push stream the watcher waits
#                      on instead of sleeping (fm_backend_has_push).
#   keys               list: the named keys the adapter can deliver
#                      (bin/fm-control-lib.sh's fm_control_backend_supports_key).
#   state-verified     flag: a recovery-grade agent-state classifier able to
#                      prove an agent stopped (fm_control_backend_state_verified).
#   exit               flag: the control plane can stop the agent for `exit`
#                      (fm_control_backend_exit_supported).
#   relaunch           flag: a replacement agent can be launched into the
#                      task's endpoint (fm_control_backend_relaunch_supported).
#   secondmate         flag: bin/fm-spawn.sh accepts a --secondmate spawn.
#   remote-secondmate  flag: a remote secondmate's endpoint can run on it
#                      (bin/fm-remote-secondmate-control.sh says why).
#   supervisor         flag: the away-mode daemon can supervise a firstmate
#                      pane on it (bin/fm-supervise-daemon.sh says why).
#   required-tools     list: the backend-specific CLI tools a home on it needs
#                      (fm_backend_required_tools says why each is).
#
# A backend with no row, a capability outside this list, and a missing or
# malformed answer are each refused: an error on stderr, nothing on stdout,
# and return 1. There is no default answer.
fm_backend_capability() {  # <backend> <cap>
  local backend=${1-} cap=${2-} kind answer
  local cap_visible_capture cap_push cap_keys cap_state_verified cap_exit cap_relaunch
  local cap_secondmate cap_remote_secondmate cap_supervisor cap_required_tools
  case "$backend" in
    tmux)
      cap_visible_capture=yes cap_push=no cap_keys='Escape Enter C-c C-u'
      cap_state_verified=yes cap_exit=yes cap_relaunch=yes
      cap_secondmate=yes cap_remote_secondmate=no cap_supervisor=yes
      cap_required_tools='tmux treehouse'
      ;;
    herdr)
      cap_visible_capture=yes cap_push=yes cap_keys='Escape Enter C-c C-u'
      cap_state_verified=yes cap_exit=yes cap_relaunch=yes
      cap_secondmate=yes cap_remote_secondmate=yes cap_supervisor=yes
      cap_required_tools='herdr jq treehouse'
      ;;
    zellij)
      cap_visible_capture=yes cap_push=no cap_keys='Escape Enter C-c C-u'
      cap_state_verified=no cap_exit=yes cap_relaunch=no
      cap_secondmate=yes cap_remote_secondmate=no cap_supervisor=no
      cap_required_tools='zellij jq treehouse'
      ;;
    orca)
      cap_visible_capture=no cap_push=no cap_keys='Enter C-c'
      cap_state_verified=no cap_exit=yes cap_relaunch=no
      cap_secondmate=no cap_remote_secondmate=no cap_supervisor=no
      cap_required_tools='orca'
      ;;
    cmux)
      cap_visible_capture=no cap_push=no cap_keys='Escape Enter C-c C-u'
      cap_state_verified=no cap_exit=yes cap_relaunch=no
      cap_secondmate=no cap_remote_secondmate=no cap_supervisor=no
      cap_required_tools='cmux jq treehouse'
      ;;
    paseo)
      cap_visible_capture=no cap_push=no cap_keys='Escape Enter C-c C-u'
      cap_state_verified=no cap_exit=yes cap_relaunch=no
      cap_secondmate=no cap_remote_secondmate=no cap_supervisor=no
      cap_required_tools='paseo jq treehouse'
      ;;
    rex)
      cap_visible_capture=yes cap_push=yes cap_keys='Escape Enter C-c C-u'
      cap_state_verified=yes cap_exit=yes cap_relaunch=yes
      cap_secondmate=yes cap_remote_secondmate=yes cap_supervisor=yes
      cap_required_tools='rex jq treehouse'
      ;;
    t3code)
      cap_visible_capture=no cap_push=yes cap_keys='Escape Enter C-c'
      cap_state_verified=yes cap_exit=no cap_relaunch=no
      cap_secondmate=yes cap_remote_secondmate=no cap_supervisor=yes
      cap_required_tools='node treehouse'
      ;;
    tern)
      cap_visible_capture=yes cap_push=no cap_keys='Escape Enter C-c C-u'
      cap_state_verified=no cap_exit=yes cap_relaunch=no
      cap_secondmate=no cap_remote_secondmate=no cap_supervisor=no
      cap_required_tools='tern jq treehouse'
      ;;
    hc)
      cap_visible_capture=yes cap_push=no cap_keys='Escape Enter C-c C-u'
      cap_state_verified=no cap_exit=yes cap_relaunch=no
      cap_secondmate=no cap_remote_secondmate=no cap_supervisor=no
      cap_required_tools='hc jq treehouse'
      ;;
    *)
      echo "error: backend '$backend' has no capability answers (known: $FM_BACKEND_KNOWN)" >&2
      return 1
      ;;
  esac
  case "$cap" in
    visible-capture) kind=flag answer=$cap_visible_capture ;;
    push) kind=flag answer=$cap_push ;;
    keys) kind=list answer=$cap_keys ;;
    state-verified) kind=flag answer=$cap_state_verified ;;
    exit) kind=flag answer=$cap_exit ;;
    relaunch) kind=flag answer=$cap_relaunch ;;
    secondmate) kind=flag answer=$cap_secondmate ;;
    remote-secondmate) kind=flag answer=$cap_remote_secondmate ;;
    supervisor) kind=flag answer=$cap_supervisor ;;
    required-tools) kind=list answer=$cap_required_tools ;;
    *)
      echo "error: unknown backend capability '$cap' (asked of backend '$backend')" >&2
      return 1
      ;;
  esac
  if ! fm_backend_capability_answer_valid "$kind" "$answer"; then
    echo "error: backend '$backend' has a missing or malformed '$cap' answer '$answer'; refusing rather than guessing" >&2
    return 1
  fi
  printf '%s' "$answer"
}

# A flag answer is exactly yes or no. A list answer is one or more words of
# letters, digits, and . _ + - separated by single spaces.
fm_backend_capability_answer_valid() {  # <flag|list> <answer>
  case "$1" in
    flag)
      case "$2" in yes|no) return 0 ;; esac
      ;;
    list)
      case "$2" in
        ''|' '*|*' '|*'  '*|*[!A-Za-z0-9._+\ -]*) return 1 ;;
      esac
      return 0
      ;;
  esac
  return 1
}

# fm_backend_capable: 0 when <backend>'s <cap> flag is `yes`, or when its <cap>
# list holds <word>; 1 when it does not; 2 when the question was refused, with
# fm_backend_capability's error on stderr. Because every flag's `no` is the
# cautious answer, a caller testing this with `if` or `||` takes its refusing
# branch on a refusal as well.
fm_backend_capable() {  # <backend> <cap> [word]
  local answer
  answer=$(fm_backend_capability "${1-}" "${2-}") || return 2
  if [ "$#" -ge 3 ]; then
    fm_backend_list_contains "$answer" "$3"
    return
  fi
  case "$answer" in
    yes) return 0 ;;
    no) return 1 ;;
  esac
  echo "error: backend capability '$2' is a list; name the word to look for" >&2
  return 2
}

# fm_backend_required_tools: the backend-SPECIFIC CLI tools a firstmate home on
# <backend> genuinely requires, beyond firstmate's universal toolchain (owned by
# docs/configuration.md "Toolchain" and bootstrap's COMMON list). The sets are
# the required-tools answers in fm_backend_capability's table, the single owner
# of the per-backend dependency delta, so bootstrap follows the RESOLVED
# backend instead of demanding an inactive backend's tools. Each set is:
#   - the session-provider CLI itself (tmux/herdr/zellij/orca/cmux/paseo/rex/tern);
#   - jq, for the JSON-emitting adapters (herdr, zellij, cmux, paseo, rex, tern) whose spawn/liveness
#     paths parse the backend's JSON output (see each adapter's
#     tool check, e.g. fm_backend_herdr_tool_check);
#   - the treehouse worktree provider for every session-provider-only backend
#     (tmux, herdr, zellij, cmux, paseo, rex, t3code, tern); orca owns its own task worktree and
#     terminal, so it drops both treehouse and any other backend's session CLI;
#   - node for t3code, whose adapter speaks MCP to the T3 server through
#     bin/fm-t3-mcp.mjs.
# Prints a single space-separated line and returns 0 for a known backend; an
# unknown backend is refused there, printing nothing on stdout and returning 1.
fm_backend_required_tools() {  # <backend>
  fm_backend_capability "${1-}" required-tools
}

fm_backend_required_tool_available() {  # <backend> <tool>
  local backend=$1 tool=$2 required
  required=$(fm_backend_required_tools "$backend") || return 1
  fm_backend_list_contains "$required" "$tool" || return 1
  case "$backend:$tool" in
    cmux:cmux)
      fm_backend_source cmux >/dev/null 2>&1 || return 1
      fm_backend_cmux_bin >/dev/null 2>&1
      ;;
    paseo:paseo)
      fm_backend_source paseo >/dev/null 2>&1 || return 1
      fm_backend_paseo_bin >/dev/null 2>&1
      ;;
    rex:rex)
      fm_backend_source rex >/dev/null 2>&1 || return 1
      fm_backend_rex_bin >/dev/null 2>&1
      ;;
    hc:hc)
      fm_backend_source hc >/dev/null 2>&1 || return 1
      fm_backend_hc_bin >/dev/null 2>&1
      ;;
    *) command -v "$tool" >/dev/null 2>&1 ;;
  esac
}

# fm_meta_get: the LAST value of `key=` in <meta-file>, or empty (never
# errors) if the file or key is absent. Mirrors the ad hoc `grep '^key=' |
# tail -1 | cut -d= -f2-` snippet every fm-*.sh script used to repeat inline.
fm_meta_get() {  # <meta-file> <key>
  local meta=$1 key=$2 line value=''
  [ -f "$meta" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key="*) value=${line#*=} ;;
    esac
  done < "$meta" 2>/dev/null || true
  printf '%s' "$value"
}

# fm_backend_of_meta: the backend recorded in <meta-file>, defaulting to
# `tmux` when the field is absent - the P1 compatibility contract.
fm_backend_of_meta() {  # <meta-file>
  local v
  v=$(fm_meta_get "$1" backend)
  printf '%s' "${v:-tmux}"
}

fm_backend_target_of_meta() {  # <meta-file>
  local meta=$1 backend terminal window
  backend=$(fm_backend_of_meta "$meta")
  if [ "$backend" = orca ]; then
    terminal=$(fm_meta_get "$meta" terminal)
    [ -n "$terminal" ] && { printf '%s' "$terminal"; return 0; }
  fi
  if [ "$backend" = t3code ]; then
    terminal=$(fm_meta_get "$meta" t3_thread_id)
    [ -n "$terminal" ] && { printf '%s' "$terminal"; return 0; }
  fi
  window=$(fm_meta_get "$meta" window)
  [ -n "$window" ] && printf '%s' "$window"
}

# fm_backend_validate_task_endpoint: validate a task cleanup record entirely
# from its durable metadata before any runtime command or cleanup mutation.
# The validation binds the exact task id, selected backend, target, project,
# and worktree. New non-tmux records carry endpoint_task_id because their
# opaque runtime ids do not encode the task label. Legacy tmux records remain
# valid only when their window name itself is exactly fm-<task-id>.
# On success, sets FM_BACKEND_VALIDATED_BACKEND and
# FM_BACKEND_VALIDATED_TARGET. On failure, prints one refusal and returns 1.
fm_backend_meta_exact_value() {  # <meta-file> <key>
  local meta=$1 key=$2 count value
  count=$(grep -c "^$key=" "$meta" 2>/dev/null || true)
  [ "$count" -eq 1 ] || return 1
  value=$(grep "^$key=" "$meta" | cut -d= -f2-)
  [ -n "$value" ] || return 1
  printf '%s' "$value"
}

fm_backend_endpoint_atom_valid() {  # <value>
  case "$1" in
    ''|*[!A-Za-z0-9._@%+-]*) return 1 ;;
  esac
}

# An Orca worktree id is the composite `<orca id>::<absolute worktree path>`
# that Orca itself returns, so the `:` and `/` characters every real value
# carries make the simple-atom check reject it. Firstmate hands the id back to
# Orca opaquely and resolves it through Orca before removing anything, so this
# proves only the shape that can name one worktree: both halves of the first
# `::` split present, and the path half absolute.
fm_backend_orca_worktree_id_valid() {  # <value>
  case "$1" in
    *$'\n'*|*$'\r'*|*$'\t'*) return 1 ;;
    *::*) ;;
    *) return 1 ;;
  esac
  [ -n "${1%%::*}" ] || return 1
  case "${1#*::}" in
    /*) ;;
    *) return 1 ;;
  esac
}

# A Tern session, tab, or block id is a 64-bit integer and stays an opaque
# decimal string end to end: no arithmetic and no JSON number conversion. Only
# digits are accepted, and the 20-digit bound is the width of the largest u64.
fm_backend_endpoint_u64_valid() {  # <value>
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "${#1}" -le 20 ]
}

# The repair path printed with the worktree-identity refusal below, so a record
# that cannot name its copy is a repairable state rather than a dead end.
# One path serves all three refused shapes, because each one ends in the same
# place: the record has to carry exactly one worktree= line, whether that means
# adding it, filling it in, or dropping all but the right one of several.
# It names only evidence this system writes by itself: the project's own
# worktree list, which maps the task's recorded branch back to its copy, and the
# record snapshot bin/fm-control.sh preserves before a relaunch.
# No command here restores the line: only the operator can say which copy a task
# holds, and a one-shot rewrite would make a damaged record convenient to keep.
# Restoring it stays safe when the pool slot has since been handed to another
# task: bin/fm-teardown.sh reads that slot's own claim (bin/fm-wake-lib.sh's
# fm_treehouse_slot_owner_marker) and then touches nothing under it, while a
# slot carrying no claim carries no such proof and leaves the worktree listing
# as the only evidence.
fm_backend_worktree_identity_repair_hint() {  # <meta-file>
  local meta=$1 prior project branch
  prior="${meta%.meta}.control-relaunch.meta-prior"
  project=$(fm_meta_get "$meta" project)
  branch=$(fm_meta_get "$meta" branch)
  echo "The record needs exactly one worktree= line naming the copy this task holds: add it, fill it in, or keep only the right one of several, then re-run."
  if [ -n "$project" ]; then
    # Quoted, so the printed command survives a project path with spaces and
    # can be copied and run exactly as it reads.
    echo "Find the copy checked out on this task's recorded branch${branch:+ $branch} with:"
    echo "git -C $(printf '%q' "$project") worktree list"
  fi
  if [ -f "$prior" ] && [ ! -L "$prior" ]; then
    echo "The record as it stood before the last relaunch still carries that line at $prior."
  fi
  echo "A pool slot handed on to another task since is still safe to name: cleanup reads that slot's own .fm-slot-owner claim and then leaves the slot untouched, while a slot with no claim is proved only by that worktree listing."
}

fm_backend_validate_task_endpoint() {  # <meta-file> <task-id>
  local meta=$1 id=$2 backend_count backend window worktree project binding_count binding
  local session pane recorded_session workspace tab terminal worktree_id surface rex_window rex_server thread block
  FM_BACKEND_VALIDATED_BACKEND=
  FM_BACKEND_VALIDATED_TARGET=
  [ -f "$meta" ] && [ ! -L "$meta" ] || {
    echo "REFUSED: task $id has no regular endpoint metadata at $meta; preserving task state." >&2
    return 1
  }
  case "$id" in ''|*[!A-Za-z0-9._-]*)
    echo "REFUSED: task endpoint identity has an invalid task id; preserving task state." >&2
    return 1
  esac
  window=$(fm_backend_meta_exact_value "$meta" window) || {
    echo "REFUSED: task $id has a missing, empty, or ambiguous window endpoint; preserving task state." >&2
    return 1
  }
  worktree=$(fm_backend_meta_exact_value "$meta" worktree) || {
    echo "REFUSED: task $id has a missing, empty, or ambiguous worktree identity; preserving task state." >&2
    fm_backend_worktree_identity_repair_hint "$meta" >&2
    return 1
  }
  project=$(fm_backend_meta_exact_value "$meta" project) || {
    echo "REFUSED: task $id has a missing, empty, or ambiguous project identity; preserving task state." >&2
    return 1
  }
  case "$worktree$project$window" in *$'\n'*|*$'\r'*|*$'\t'*)
    echo "REFUSED: task $id has malformed endpoint metadata; preserving task state." >&2
    return 1
  esac
  backend_count=$(grep -c '^backend=' "$meta" 2>/dev/null || true)
  case "$backend_count" in
    0) backend=tmux ;;
    1) backend=$(fm_backend_meta_exact_value "$meta" backend) || backend= ;;
    *) backend= ;;
  esac
  if [ -z "$backend" ] || ! fm_backend_is_known "$backend"; then
    echo "REFUSED: task $id has a missing, ambiguous, or unknown backend identity; preserving task state." >&2
    return 1
  fi
  binding_count=$(grep -c '^endpoint_task_id=' "$meta" 2>/dev/null || true)
  case "$binding_count" in
    0) binding= ;;
    1)
      binding=$(fm_backend_meta_exact_value "$meta" endpoint_task_id) || {
        echo "REFUSED: task $id has an empty endpoint task binding; preserving task state." >&2
        return 1
      }
      ;;
    *)
      echo "REFUSED: task $id has an ambiguous endpoint task binding; preserving task state." >&2
      return 1
      ;;
  esac
  if [ -n "$binding" ] && [ "$binding" != "$id" ]; then
    echo "REFUSED: endpoint metadata belongs to task $binding, not $id; preserving task state." >&2
    return 1
  fi

  case "$backend" in
    tmux)
      session=${window%%:*}
      pane=${window#*:}
      if [ "$pane" = "$window" ] || [ "$pane" != "fm-$id" ] \
        || [ -z "$session" ]; then
        echo "REFUSED: tmux endpoint '$window' is malformed or does not belong to task $id; preserving task state." >&2
        return 1
      fi
      ;;
    herdr)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Herdr endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" herdr_session) || recorded_session=
      workspace=$(fm_backend_meta_exact_value "$meta" herdr_workspace_id) || workspace=
      tab=$(fm_backend_meta_exact_value "$meta" herdr_tab_id) || tab=
      pane=$(fm_backend_meta_exact_value "$meta" herdr_pane_id) || pane=
      if [ -z "$recorded_session" ] || [ -z "$workspace" ] || [ -z "$tab" ] || [ -z "$pane" ] \
        || [ "$window" != "$recorded_session:$pane" ] \
        || ! fm_backend_endpoint_atom_valid "$recorded_session" \
        || ! fm_backend_endpoint_atom_valid "$workspace" \
        || ! fm_backend_endpoint_atom_valid "${tab//:/_}" \
        || ! fm_backend_endpoint_atom_valid "${pane//:/_}"; then
        echo "REFUSED: Herdr endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    zellij)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Zellij endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" zellij_session) || recorded_session=
      tab=$(fm_backend_meta_exact_value "$meta" zellij_tab_id) || tab=
      pane=$(fm_backend_meta_exact_value "$meta" zellij_pane_id) || pane=
      case "$tab:$pane" in *[!0-9:]*) tab= ;; esac
      if [ -z "$recorded_session" ] || [ -z "$tab" ] || [ -z "$pane" ] \
        || [ "$window" != "$recorded_session:$pane" ] \
        || ! fm_backend_endpoint_atom_valid "$recorded_session"; then
        echo "REFUSED: Zellij endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    orca)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Orca endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      terminal=$(fm_backend_meta_exact_value "$meta" terminal) || terminal=
      worktree_id=$(fm_backend_meta_exact_value "$meta" orca_worktree_id) || worktree_id=
      [ -n "$terminal" ] || {
        echo "REFUSED: missing terminal in $meta; cannot close Orca endpoint; preserving task state." >&2
        return 1
      }
      [ -n "$worktree_id" ] || {
        echo "REFUSED: missing orca_worktree_id in $meta; cannot remove Orca worktree; preserving task state." >&2
        return 1
      }
      if [ "$window" != "fm-$id" ] \
        || ! fm_backend_endpoint_atom_valid "$terminal" \
        || ! fm_backend_orca_worktree_id_valid "$worktree_id"; then
        echo "REFUSED: Orca endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      window=$terminal
      ;;
    cmux)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy cmux endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      workspace=$(fm_backend_meta_exact_value "$meta" cmux_workspace_id) || workspace=
      surface=$(fm_backend_meta_exact_value "$meta" cmux_surface_id) || surface=
      if [ -z "$workspace" ] || [ -z "$surface" ] || [ "$window" != "$workspace:$surface" ] \
        || ! fm_backend_endpoint_atom_valid "$workspace" \
        || ! fm_backend_endpoint_atom_valid "$surface"; then
        echo "REFUSED: cmux endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    paseo)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy paseo endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      terminal=$(fm_backend_meta_exact_value "$meta" paseo_terminal_id) || terminal=
      workspace=$(fm_backend_meta_exact_value "$meta" paseo_workspace_id) || workspace=
      if [ -z "$terminal" ] || [ -z "$workspace" ] || [ "$window" != "$terminal:$workspace" ] \
        || ! fm_backend_endpoint_atom_valid "$terminal" \
        || ! fm_backend_endpoint_atom_valid "$workspace"; then
        echo "REFUSED: paseo endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    rex)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Rex endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      # Rex ids carry their own colon, so window= records the two uuids
      # without their prefixes and the prefixed ids are recorded beside it.
      recorded_session=$(fm_backend_meta_exact_value "$meta" rex_session_id) || recorded_session=
      rex_window=$(fm_backend_meta_exact_value "$meta" rex_window_id) || rex_window=
      pane=$(fm_backend_meta_exact_value "$meta" rex_block_id) || pane=
      rex_server=$(fm_backend_meta_exact_value "$meta" rex_server) || rex_server=
      case "$rex_server" in *[[:space:]]*) rex_server= ;; esac
      if ! fm_backend_rex_id_atom_valid session "$recorded_session" \
        || ! fm_backend_rex_id_atom_valid window "$rex_window" \
        || ! fm_backend_rex_id_atom_valid block "$pane" \
        || [ -z "$rex_server" ] \
        || [ "$window" != "${recorded_session#session:}:${pane#block:}" ]; then
        echo "REFUSED: Rex endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    t3code)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: T3 endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      thread=$(fm_backend_meta_exact_value "$meta" t3_thread_id) || thread=
      [ -n "$thread" ] || {
        echo "REFUSED: missing t3_thread_id in $meta; cannot stop the T3 thread; preserving task state." >&2
        return 1
      }
      # T3 assigns the id (an MCP-launched thread reads mcp:<uuid>).
      case "$thread" in *[!0-9a-zA-Z:_-]*) thread= ;; esac
      if [ "$window" != "fm-$id" ] || [ -z "$thread" ]; then
        echo "REFUSED: T3 endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      window=$thread
      ;;
    tern)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy tern endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" tern_session_id) || recorded_session=
      tab=$(fm_backend_meta_exact_value "$meta" tern_tab_id) || tab=
      block=$(fm_backend_meta_exact_value "$meta" tern_block_id) || block=
      if ! fm_backend_endpoint_u64_valid "$recorded_session" \
        || ! fm_backend_endpoint_u64_valid "$tab" \
        || ! fm_backend_endpoint_u64_valid "$block" \
        || [ "$window" != "$recorded_session:$block" ]; then
        echo "REFUSED: tern endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    hc)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: hc endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" hc_session) || recorded_session=
      terminal=$(fm_backend_meta_exact_value "$meta" hc_terminal) || terminal=
      if [ -z "$recorded_session" ] || [ -z "$terminal" ] \
        || [ "$window" != "$recorded_session:$terminal" ] \
        || ! fm_backend_endpoint_atom_valid "$recorded_session" \
        || ! fm_backend_endpoint_atom_valid "$terminal"; then
        echo "REFUSED: hc endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
  esac
  # shellcheck disable=SC2034 # Output globals are consumed by sourcing callers.
  FM_BACKEND_VALIDATED_BACKEND=$backend
  # shellcheck disable=SC2034 # Output globals are consumed by sourcing callers.
  FM_BACKEND_VALIDATED_TARGET=$window
  return 0
}

# A full Rex id: its kind prefix and a lowercase uuid. Checked here rather than
# through the adapter so metadata-only validation never sources a backend.
fm_backend_rex_id_atom_valid() {  # <kind> <id>
  case "$2" in
    "$1":*) ;;
    *) return 1 ;;
  esac
  case "${2#"$1":}" in
    ''|*[!0-9a-f-]*) return 1 ;;
  esac
}

# Optional window->meta index for a caller that resolves many targets in one
# pass. Without it every lookup rescans every meta file, so a cycle resolving
# each of N recorded windows several times costs O(N^2) file reads, which on a
# home with ~75 records stretched one watcher cycle past the liveness grace.
# fm_backend_meta_index_build snapshots the last window= and terminal= value of
# every meta once, in the CALLING shell (never inside $(...), whose copy is
# discarded); command substitutions started afterwards inherit it. A lookup
# trusts an indexed hit only after re-reading that one meta and confirming it
# still records the target, and anything else - no index, a different state
# dir, an unindexed target, a meta rewritten or removed since the build, or an
# earlier meta created after the build - falls back to the full scan, so the
# index can only make a lookup cheaper, never different from a scan of a home
# that has not changed since the build.
FM_BACKEND_META_INDEX=()
FM_BACKEND_META_INDEX_STATE=''
FM_BACKEND_META_INDEX_HIT=''
FM_BACKEND_META_INDEX_STAMP=''
# Paths the last build globbed, in glob order. Lookup treats any earlier path
# not in this list as a post-build create, independent of mtime precision.
FM_BACKEND_META_INDEX_SCANNED=()

# fm_meta_last_target_fields: sets FM_META_LAST_WINDOW and FM_META_LAST_TERMINAL
# to the last window= and terminal= (else t3_thread_id=) values of <meta-file>, in one read,
# and FM_META_LAST_THREAD to its own last t3_thread_id=.
fm_meta_last_target_fields() {  # <meta-file>
  local line thread=''
  FM_META_LAST_WINDOW=''
  FM_META_LAST_TERMINAL=''
  FM_META_LAST_THREAD=''
  [ -f "$1" ] || return 1
  {
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        window=*) FM_META_LAST_WINDOW=${line#window=} ;;
        terminal=*) FM_META_LAST_TERMINAL=${line#terminal=} ;;
        t3_thread_id=*) thread=${line#t3_thread_id=} ;;
      esac
    done < "$1"
  } 2>/dev/null
  # Same fallback the scan applies: a record without terminal= answers to its T3 thread id.
  FM_META_LAST_THREAD=$thread
  [ -n "$FM_META_LAST_TERMINAL" ] || FM_META_LAST_TERMINAL=$thread
  return 0
}

# Each entry is "<target><TAB><meta>", in scan order, so the first entry naming
# a target is the meta a scan would return. One short entry per comparison
# keeps a lookup linear in entries; a glob over one long joined string measured
# about as slow as the scan it replaces.
fm_backend_meta_index_build() {  # <state-dir>
  local state=$1 meta tab=$'\t'
  FM_BACKEND_META_INDEX=()
  FM_BACKEND_META_INDEX_SCANNED=()
  # Stamp lives next to the metas so -nt rewrite checks share one filesystem's
  # mtime precision. Creates are decided against SCANNED, not this stamp.
  [ -z "$FM_BACKEND_META_INDEX_STAMP" ] || rm -f "$FM_BACKEND_META_INDEX_STAMP"
  FM_BACKEND_META_INDEX_STAMP=$(mktemp "$state/.fm-meta-index.XXXXXX" 2>/dev/null) || FM_BACKEND_META_INDEX_STAMP=''
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    FM_BACKEND_META_INDEX_SCANNED+=("$meta")
    fm_meta_last_target_fields "$meta" || continue
    [ -z "$FM_META_LAST_WINDOW" ] || FM_BACKEND_META_INDEX+=("$FM_META_LAST_WINDOW$tab$meta")
    [ -z "$FM_META_LAST_TERMINAL" ] || FM_BACKEND_META_INDEX+=("$FM_META_LAST_TERMINAL$tab$meta")
    # A thread id that terminal= shadows still answers window_to_task, so it gets
    # its own entry, marked so fm_backend_meta_for_window never returns it.
    { [ -z "$FM_META_LAST_THREAD" ] || [ "$FM_META_LAST_THREAD" = "$FM_META_LAST_TERMINAL" ]; } \
      || FM_BACKEND_META_INDEX+=("$FM_META_LAST_THREAD$tab$meta${tab}t3")
  done
  FM_BACKEND_META_INDEX_STATE=$state
}

fm_backend_meta_index_clear() {
  [ -z "$FM_BACKEND_META_INDEX_STAMP" ] || rm -f "$FM_BACKEND_META_INDEX_STAMP"
  FM_BACKEND_META_INDEX_STAMP=''
  FM_BACKEND_META_INDEX=()
  FM_BACKEND_META_INDEX_SCANNED=()
  FM_BACKEND_META_INDEX_STATE=''
}

# True when the last build globbed <meta>. Empty-array safe under bash 3.2 set -u.
_fm_backend_meta_index_scanned() {  # <meta>
  local scanned
  [ "${#FM_BACKEND_META_INDEX_SCANNED[@]}" -gt 0 ] || return 1
  for scanned in "${FM_BACKEND_META_INDEX_SCANNED[@]}"; do
    [ "$scanned" = "$1" ] && return 0
  done
  return 1
}

# fm_backend_meta_index_lookup: sets FM_BACKEND_META_INDEX_HIT to the indexed,
# still-valid meta for <target> and returns 0, or returns 1 when the caller must
# scan. Sets a variable rather than printing so a caller pays no subshell.
# By default only window and terminal-or-thread entries answer, the rule
# fm_backend_meta_for_window scans by. With a third argument of "any", an entry
# for a thread id that terminal= shadows answers too and the hit is re-read
# against window, terminal-or-thread, or thread, the rule window_to_task scans by.
fm_backend_meta_index_lookup() {  # <target> <state-dir> [any]
  local target=$1 state=$2 mode=${3:-} tab=$'\t' entry rest meta='' kind
  FM_BACKEND_META_INDEX_HIT=''
  [ -n "$target" ] && [ -n "$FM_BACKEND_META_INDEX_STATE" ] || return 1
  [ "$FM_BACKEND_META_INDEX_STATE" = "$state" ] || return 1
  # An empty array expands as unbound under bash 3.2's set -u.
  [ "${#FM_BACKEND_META_INDEX[@]}" -gt 0 ] || return 1
  for entry in "${FM_BACKEND_META_INDEX[@]}"; do
    [ "${entry%%"$tab"*}" = "$target" ] || continue
    rest=${entry#*"$tab"}
    meta=${rest%%"$tab"*}
    kind=${rest#"$meta"}
    if [ -n "$kind" ] && [ "$mode" != any ]; then
      meta=''
      continue
    fi
    break
  done
  [ -n "$meta" ] || return 1
  # A scan returns the first matching meta, so an earlier meta created or
  # rewritten since the build could beat the cached one: scan instead.
  # A path this build never globbed is a create, even when a coarser mtime
  # makes it look older than the stamp. A globbed path is trusted unless it
  # is strictly newer (a rewrite). An in-glob FIFO is not opened.
  [ -n "$FM_BACKEND_META_INDEX_STAMP" ] || return 1
  for entry in "$state"/*.meta; do
    [ "$entry" != "$meta" ] || break
    _fm_backend_meta_index_scanned "$entry" || return 1
    [ ! "$entry" -nt "$FM_BACKEND_META_INDEX_STAMP" ] || return 1
  done
  fm_meta_last_target_fields "$meta" || return 1
  [ "$FM_META_LAST_WINDOW" = "$target" ] || [ "$FM_META_LAST_TERMINAL" = "$target" ] \
    || { [ "$mode" = any ] && [ "$FM_META_LAST_THREAD" = "$target" ]; } || return 1
  FM_BACKEND_META_INDEX_HIT=$meta
  return 0
}

fm_backend_meta_for_window() {  # <target> <state-dir>
  local target=$1 state=$2 meta line window terminal thread
  if fm_backend_meta_index_lookup "$target" "$state"; then
    printf '%s' "$FM_BACKEND_META_INDEX_HIT"
    return 0
  fi
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    window=''
    terminal=''
    thread=''
    if [ -f "$meta" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          window=*) window=${line#*=} ;;
          terminal=*) terminal=${line#*=} ;;
          t3_thread_id=*) thread=${line#*=} ;;
        esac
      done < "$meta" 2>/dev/null || true
    fi
    [ -n "$terminal" ] || terminal=$thread
    { [ -n "$window" ] && [ "$window" = "$target" ]; } || { [ -n "$terminal" ] && [ "$terminal" = "$target" ]; } || continue
    printf '%s' "$meta"
    return 0
  done
  return 1
}

fm_backend_task_id_for_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 id
  case "$raw" in
    *:*) return 1 ;;
  esac
  if [ -f "$state/$raw.meta" ]; then
    printf '%s' "$raw"
    return 0
  fi
  case "$raw" in
    fm-*)
      id=${raw#fm-}
      [ -f "$state/$id.meta" ] || return 1
      printf '%s' "$id"
      return 0
      ;;
  esac
  return 1
}

fm_backend_meta_for_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 id
  id=$(fm_backend_task_id_for_selector "$raw" "$state") || return 1
  printf '%s/%s.meta' "$state" "$id"
}

fm_backend_of_selector() {  # <raw-target> <resolved-target> <state-dir>
  local raw=$1 resolved=$2 state=$3 meta
  meta=$(fm_backend_meta_for_selector "$raw" "$state" 2>/dev/null || true)
  [ -n "$meta" ] && { fm_backend_of_meta "$meta"; return 0; }
  if [ -n "$resolved" ]; then
    meta=$(fm_backend_meta_for_window "$resolved" "$state" 2>/dev/null || true)
    [ -n "$meta" ] && { fm_backend_of_meta "$meta"; return 0; }
  fi
  printf 'tmux'
}

fm_backend_expected_label_of_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 id
  id=$(fm_backend_task_id_for_selector "$raw" "$state" 2>/dev/null || true)
  [ -n "$id" ] && printf 'fm-%s' "$id"
  return 0
}

# fm_backend_source: source the named backend's adapter file, once per shell.
# Each adapter is an independently linted canonical root. The /dev/null source
# boundaries keep runtime dispatch from importing every adapter AST into
# every dispatcher consumer while preserving the runtime source operations.
# Bash 3.2 can enter an EXIT trap with status 0 after `set -e` aborts on a
# missing or unreadable dot-sourced file, and a newer Bash can print that
# diagnostic and keep going. Both report a successful teardown. Prove the
# adapter and the siblings it sources are readable regular files before `.`.
fm_backend_source_readable() {  # <path>
  [ -f "$1" ] && [ -r "$1" ]
}

fm_backend_source() {  # <name>
  local name=$1 adapter rel sibling
  fm_backend_validate "$name" || return 1
  adapter="$FM_BACKEND_LIB_DIR/backends/$name.sh"
  # The sibling list rides in the positional parameters: zsh does not
  # word-split an unquoted expansion, so a space-separated string is one path.
  case "$name" in
    tmux)
      set -- fm-tmux-lib.sh fm-composer-lib.sh fm-cursor-lib.sh fm-session-lock-lib.sh fm-agy-process-lib.sh fm-agent-process-lib.sh fm-gemini-lib.sh fm-hermes-process-lib.sh
      ;;
    herdr)
      set -- fm-composer-lib.sh fm-transition-lib.sh fm-agent-process-lib.sh fm-session-lock-lib.sh fm-agy-process-lib.sh fm-gemini-lib.sh fm-hermes-process-lib.sh
      ;;
    zellij)
      set -- fm-backend-hometag-lib.sh fm-composer-lib.sh
      ;;
    orca)
      set -- fm-composer-lib.sh
      ;;
    cmux|paseo)
      set -- fm-backend-hometag-lib.sh fm-composer-lib.sh
      ;;
    rex)
      set -- fm-backend-hometag-lib.sh fm-composer-lib.sh fm-agent-process-lib.sh fm-session-lock-lib.sh fm-agy-process-lib.sh fm-gemini-lib.sh fm-hermes-process-lib.sh
      ;;
    t3code)
      set -- fm-composer-lib.sh fm-transition-lib.sh
      ;;
    tern)
      set -- fm-backend-hometag-lib.sh fm-composer-lib.sh fm-timeout-lib.sh fm-agent-process-lib.sh fm-session-lock-lib.sh fm-agy-process-lib.sh fm-gemini-lib.sh fm-hermes-process-lib.sh fm-cursor-lib.sh
      ;;
    hc)
      set -- fm-backend-hometag-lib.sh fm-composer-lib.sh fm-agent-process-lib.sh fm-session-lock-lib.sh fm-agy-process-lib.sh fm-gemini-lib.sh fm-hermes-process-lib.sh fm-cursor-lib.sh
      ;;
    *)
      return 1
      ;;
  esac
  fm_backend_source_readable "$adapter" || return 1
  for rel in "$@"; do
    sibling="$FM_BACKEND_LIB_DIR/$rel"
    fm_backend_source_readable "$sibling" || return 1
  done
  case "$name" in
    tmux)
      if [ -z "${_FM_BACKEND_TMUX_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_TMUX_SOURCED=1
      fi
      ;;
    herdr)
      if [ -z "${_FM_BACKEND_HERDR_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_HERDR_SOURCED=1
      fi
      ;;
    zellij)
      if [ -z "${_FM_BACKEND_ZELLIJ_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_ZELLIJ_SOURCED=1
      fi
      ;;
    orca)
      if [ -z "${_FM_BACKEND_ORCA_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_ORCA_SOURCED=1
      fi
      ;;
    cmux)
      if [ -z "${_FM_BACKEND_CMUX_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_CMUX_SOURCED=1
      fi
      ;;
    paseo)
      if [ -z "${_FM_BACKEND_PASEO_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_PASEO_SOURCED=1
      fi
      ;;
    rex)
      if [ -z "${_FM_BACKEND_REX_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_REX_SOURCED=1
      fi
      ;;
    t3code)
      if [ -z "${_FM_BACKEND_T3CODE_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_T3CODE_SOURCED=1
      fi
      ;;
    tern)
      if [ -z "${_FM_BACKEND_TERN_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_TERN_SOURCED=1
      fi
      ;;
    hc)
      if [ -z "${_FM_BACKEND_HC_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$adapter" || return 1
        _FM_BACKEND_HC_SOURCED=1
      fi
      ;;
  esac
}

# fm_backend_resolve_selector: resolve a raw fm-send.sh/fm-peek.sh style
# selector to a live session-provider target. Four forms, in order:
#   target with ":"   used as-is (the escape hatch for a window/pane outside
#                      this firstmate home) - backend-independent, a literal string.
#   exact task id      routed through <state-dir>/<id>.meta's backend target
#                      (`window=` normally, `terminal=` for Orca,
#                      `t3_thread_id=` for T3 Code) -
#                      backend-independent, a stored value, NOT re-verified
#                      against a live backend inventory (matches today's
#                      behavior: tmux window names can be trusted from meta
#                      without a live re-check).
#   "fm-<id>"          legacy task window label fallback routed through
#                      <state-dir>/<id>.meta when no exact
#                      <state-dir>/fm-<id>.meta exists.
#   anything else      first matched against recorded backend endpoint fields
#                      metadata, then treated as an ad hoc bare window name and
#                      resolved by searching the legacy tmux live inventory.
fm_backend_resolve_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 meta window
  case "$raw" in
    *:*)
      printf '%s' "$raw"
      return 0
      ;;
  esac
  meta=$(fm_backend_meta_for_selector "$raw" "$state" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    window=$(fm_backend_target_of_meta "$meta")
    [ -n "$window" ] || { echo "error: no backend target recorded in $meta" >&2; return 1; }
    printf '%s' "$window"
    return 0
  fi
  case "$raw" in
    fm-*)
      echo "error: no metadata for $raw in $state; pass session:window to target a window outside this firstmate home" >&2
      return 1
      ;;
    *)
      meta=$(fm_backend_meta_for_window "$raw" "$state" 2>/dev/null || true)
      if [ -n "$meta" ]; then
        window=$(fm_backend_target_of_meta "$meta")
        [ -n "$window" ] || { echo "error: no backend target recorded in $meta" >&2; return 1; }
        printf '%s' "$window"
        return 0
      fi
      fm_backend_source tmux || return 1
      fm_backend_tmux_resolve_bare_selector "$raw"
      ;;
  esac
}

# --- generic per-op dispatch -------------------------------------------------
#
# Thin case-dispatch wrappers so a caller names an operation and a backend
# rather than hand-writing `case "$backend" in tmux) fm_backend_tmux_x ;; esac`
# at every call site. Each verified backend adds its own arm here, without
# changing call sites.

# fm_backend_capture: bounded plain-text session capture.
fm_backend_capture() {  # <backend> <target> <lines> [expected-label]
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_capture "$@" ;;
    herdr) fm_backend_herdr_capture "$@" ;;
    zellij) fm_backend_zellij_capture "$@" ;;
    orca) fm_backend_orca_capture "$@" ;;
    cmux) fm_backend_cmux_capture "$@" ;;
    paseo) fm_backend_paseo_capture "$@" ;;
    rex) fm_backend_rex_capture "$@" ;;
    t3code) fm_backend_t3code_capture "$@" ;;
    tern) fm_backend_tern_capture "$@" ;;
    hc) fm_backend_hc_capture "$@" ;;
    *) echo "error: no capture implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

# Capture for callers that depend on rendered rows, such as agy's pinned
# footer. Orca's default read is the output stream; use its screen mode here.
fm_backend_rendered_capture() {  # <backend> <target> <lines> [expected-label]
  if [ "$1" = orca ]; then
    fm_backend_source orca || return 1
    fm_backend_orca_screen_capture "$2"
  else
    fm_backend_capture "$@"
  fi
}

# fm_backend_visible_capture_supported: whether <backend> can read the visible
# viewport WITHOUT scrollback. Callers that must not mistake a scrolled-away
# frame for the live screen ask this first and fail closed on a no.
# The visible-capture answer in fm_backend_capability's table names the backends
# with a verified viewport-only read, each implementing
# fm_backend_<name>_visible_capture. That one answer gates both the capability
# question and the dispatch, so they cannot disagree. cmux answers no
# pending live verification: its `read-screen` without `--scrollback` plausibly
# reads only the viewport, but that has not been observed on a real cmux, and
# the adapter's own capture opts into history with `--scrollback`. Orca's
# `terminal read --screen` is used by fm_backend_rendered_capture. rex has no
# viewport-only read either; its viewport is DERIVED as the last size.rows rows
# of the styled capture, which always ends with the full screen grid
# (bin/backends/rex.sh's header owns the derivation and its verified basis).
# tern reads the viewport with `tern capture --surfaces` and no `--scrollback`
# (trimmed to the block's rows); its own capture opts into history with the flag.
# hc reads the screen alone with `hc read --lines 0`.
fm_backend_visible_capture_supported() {  # <backend>
  fm_backend_capable "${1-}" visible-capture
}

# fm_backend_visible_capture: the visible viewport, never scrollback. A backend
# whose visible-capture answer is no declines here rather than answering with a
# history-backed capture the caller would read as the live screen.
fm_backend_visible_capture() {  # <backend> <target> [expected-label]
  local backend=$1
  shift
  fm_backend_visible_capture_supported "$backend" || {
    echo "error: backend '$backend' has no verified viewport-bounded capture primitive" >&2
    return 1
  }
  fm_backend_source "$backend" || return 1
  "fm_backend_${backend}_visible_capture" "$@"
}

# fm_backend_send_key: one backend-supported named special key.
fm_backend_send_key() {  # <backend> <target> <key> [expected-label]
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_send_key "$@" ;;
    herdr) fm_backend_herdr_send_key "$@" ;;
    zellij) fm_backend_zellij_send_key "$@" ;;
    orca) fm_backend_orca_send_key "$@" ;;
    cmux) fm_backend_cmux_send_key "$@" ;;
    paseo) fm_backend_paseo_send_key "$@" ;;
    rex) fm_backend_rex_send_key "$@" ;;
    t3code) fm_backend_t3code_send_key "$@" ;;
    tern) fm_backend_tern_send_key "$@" ;;
    hc) fm_backend_hc_send_key "$@" ;;
    *) echo "error: no send-key implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

# fm_backend_send_text_submit: submit and verify through the selected adapter.
# Pane backends type once and retry only submission; T3 uses a native send.
# Echoes the backend's verdict; callers require exact empty for confirmed delivery.
# A pane that already shows the recognised dialog is refused before any
# adapter types, so that submit neither types the text nor sends Enter.
fm_backend_send_text_submit() {  # <backend> <target> <text> <retries> <enter-sleep> <settle> [expected-label]
  local backend=$1 rc=0 target label dialog
  shift
  target=$1
  label=${6:-}
  fm_backend_source "$backend" || return 1
  # Every Enter loop below reads the dialog sink, so it must exist before
  # any adapter types: a sink that fails here leaves the composer untouched.
  fm_composer_dialog_sink_prepare || {
    echo "error: the dialog check for a $backend submit could not be recorded" >&2
    return 1
  }
  # One composer read after the sink exists and before the adapter types.
  # The classify writes the sink; a named dialog means the next Enter would
  # answer it.
  if [ -n "$label" ]; then
    fm_backend_composer_state "$backend" "$target" "$label" >/dev/null || true
  else
    fm_backend_composer_state "$backend" "$target" >/dev/null || true
  fi
  if dialog=$(fm_composer_blocking_dialog_noted); then
    fm_composer_dialog_sink_release
    echo "error: blocked on a prompt: $dialog" >&2
    return 1
  fi
  case "$backend" in
    tmux) fm_backend_tmux_send_text_submit "$@" || rc=$? ;;
    herdr) fm_backend_herdr_send_text_submit "$@" || rc=$? ;;
    zellij) fm_backend_zellij_send_text_submit "$@" || rc=$? ;;
    orca) fm_backend_orca_send_text_submit "$@" || rc=$? ;;
    cmux) fm_backend_cmux_send_text_submit "$@" || rc=$? ;;
    paseo) fm_backend_paseo_send_text_submit "$@" || rc=$? ;;
    rex) fm_backend_rex_send_text_submit "$@" || rc=$? ;;
    t3code) fm_backend_t3code_send_text_submit "$@" || rc=$? ;;
    tern) fm_backend_tern_send_text_submit "$@" || rc=$? ;;
    hc) fm_backend_hc_send_text_submit "$@" || rc=$? ;;
    *) echo "error: no send-text implementation for backend '$backend'" >&2; rc=1 ;;
  esac
  fm_composer_dialog_sink_release
  return "$rc"
}

# fm_backend_kill: remove the task's session endpoint. An already-gone target
# is NOT an error and returns 0 silently, so ordinary cleanup of an
# already-exited session stays quiet. A nonzero return means the close could
# not do its job and the endpoint may still be live: the caller owns that
# refusal and must not delete the durable records that are the only thing
# naming the endpoint (bin/fm-teardown.sh's retain-and-stop path).
# How much each adapter can prove differs, and no arm ever guesses: tmux
# resolves a failed close against the window's exact recorded identity, Rex
# proves the closed block gone through a structured not-found, tern
# re-reads its inventory and refuses while the block is still present or the
# inventory cannot be read, Orca reports a close its missing CLI never
# attempted, and the remaining arms still report 0 for a close command that
# failed after being accepted.
# docs/verification/runtime-backends.md "Endpoint close" is the per-backend
# record.
fm_backend_kill() {  # <backend> <target>
  local backend=$1
  shift
  [ -n "${1:-}" ] || { echo "error: refusing empty backend kill target" >&2; return 1; }
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_kill "$@" ;;
    herdr) fm_backend_herdr_kill "$@" ;;
    zellij) fm_backend_zellij_kill "$@" ;;
    orca) fm_backend_orca_kill "$@" ;;
    cmux) fm_backend_cmux_kill "$@" ;;
    paseo) fm_backend_paseo_kill "$@" ;;
    rex) fm_backend_rex_kill "$@" ;;
    t3code) fm_backend_t3code_kill "$1" ;;
    tern) fm_backend_tern_kill "$@" ;;
    hc) fm_backend_hc_kill "$@" ;;
    *) echo "error: no kill implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

fm_backend_remove_worktree() {  # <backend> <worktree-id>
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    orca) fm_backend_orca_remove_worktree "$@" ;;
    *) echo "error: backend '$backend' does not own task worktrees" >&2; return 1 ;;
  esac
}

fm_backend_worktree_path() {  # <backend> <worktree-id>
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    orca) fm_backend_orca_worktree_path "$@" ;;
    *) echo "error: backend '$backend' does not own task worktrees" >&2; return 1 ;;
  esac
}

# fm_backend_busy_state: native busy/idle/unknown for Herdr, Rex, T3 Code, and
# Tern; backends without a native primitive report unknown. Recorded-task consumers
# use fm-busy-lib.sh's shared classifier, which owns native-state precedence
# and harness fallbacks. Delivery-only callers own their separate guards.
# tern reads Tern's native agent list through `tern ctl` when a desktop window
# answers (an agent waiting on input reads `blocked`) and reports unknown when
# none does; every consumer here tests only for the exact word `busy`.
fm_backend_busy_state() {  # <backend> <target>
  local backend=$1
  shift
  fm_backend_source "$backend" || { printf 'unknown'; return 0; }
  case "$backend" in
    herdr) fm_backend_herdr_busy_state "$@" ;;
    rex) fm_backend_rex_busy_state "$@" ;;
    t3code) fm_backend_t3code_busy_state "$@" ;;
    tern) fm_backend_tern_busy_state "$@" ;;
    hc) fm_backend_hc_busy_state "$@" ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_composer_state: classify the composer/input area of <target> as
# empty|pending|pending-unproven|unknown for callers that need a pre-submit
# input guard, a submit acknowledgement, or a launch-readiness check. It is
# exposed so a caller other than the send path (the away-mode daemon's
# supervisor-pane pending-input guard in bin/fm-supervise-daemon.sh, and
# fm-spawn.sh's kimi readiness/delivery checks) can ask the same question
# without duplicating per-backend composer reading. Every adapter's named
# classifier is a THIN wrapper - capture plus a capability descriptor fed to
# the one shared shape owner (bin/fm-composer-lib.sh,
# fm_composer_classify_screen) - so no backend can hold a private shape
# assumption; zellij's classifier reads `dump-screen --ansi`, which replaced
# its old no-classifier content-diff reporting.
fm_backend_composer_state() {  # <backend> <target> [expected-label] -> empty|pending|pending-unproven|unknown
  local backend=$1
  shift
  fm_backend_source "$backend" || { printf 'unknown'; return 0; }
  case "$backend" in
    tmux) fm_tmux_composer_state "$@" ;;
    herdr) fm_backend_herdr_composer_state "$@" ;;
    orca) fm_backend_orca_composer_state "$@" ;;
    cmux) fm_backend_cmux_composer_state "$@" ;;
    paseo) fm_backend_paseo_composer_state "$@" ;;
    rex) fm_backend_rex_composer_state "$@" ;;
    zellij) fm_backend_zellij_composer_state "$@" ;;
    t3code) fm_backend_t3code_composer_state "$@" ;;
    tern) fm_backend_tern_composer_state "$@" ;;
    hc) fm_backend_hc_composer_state "$@" ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_target_exists: cheap, READ-ONLY existence check - does the
# recorded TARGET endpoint still exist on BACKEND? Never starts a server or
# session: for herdr this deliberately queries the pane directly instead of
# going through fm_backend_herdr_target_ready (which auto-starts the herdr
# server as a side effect via fm_backend_herdr_server_ensure - fine for an
# operation that is about to use the pane, wrong for a passive liveness
# probe). A gone tmux window or an unqueryable herdr pane (server down, pane
# closed), missing zellij pane, unreadable Orca terminal, or absent Tern block
# simply fails, which IS "does not exist" for this purpose.
# Owns fm-crew-state.sh's pane_readable check too, so callers that only need a
# fast alive/dead read (recovery digests, the session-start fleet digest) do
# not re-derive it inline.
# For tmux, TARGET accepts `%pane`, `@window`, `session:@window`, a bare exact
# session, and `session:window`, `session:index`, or a window index with
# a numeric `.pane` suffix; optional `=session:=window` markers stay exact too.
fm_backend_target_exists() {  # <backend> <target> [expected-label]
  local backend=$1 target=$2 expected_label=${3:-} session pane
  case "$backend" in
    tmux)
      fm_backend_source tmux || return 1
      fm_backend_tmux_target_exists "$target"
      ;;
    herdr)
      fm_backend_source herdr || return 1
      session=${target%%:*}
      pane=${target#*:}
      [ -n "$session" ] && [ -n "$pane" ] && [ "$pane" != "$target" ] || return 1
      # fm_backend_herdr_cli (not a raw HERDR_SESSION-only call): verified
      # empirically (docs/herdr-backend.md "Session targeting") that the bare
      # env var alone is NOT reliably honored once another herdr server is
      # already bound on the machine - it silently queries whatever server IS
      # running instead. fm_backend_herdr_cli appends the required --session
      # flag on top, so this check is correctly scoped even when the caller's
      # own ambient session (e.g. the primary firstmate's default session) is
      # a DIFFERENT one than the target's.
      fm_backend_herdr_cli "$session" pane get "$pane" >/dev/null 2>&1
      ;;
    zellij)
      fm_backend_source zellij || return 1
      fm_backend_zellij_target_ready "$target" "$expected_label"
      ;;
    orca)
      fm_backend_source orca || return 1
      fm_backend_orca_capture "$target" 1 >/dev/null 2>&1
      ;;
    cmux)
      fm_backend_source cmux || return 1
      fm_backend_cmux_target_ready "$target" "$expected_label"
      ;;
    paseo)
      fm_backend_source paseo || return 1
      fm_backend_paseo_target_ready "$target" "$expected_label"
      ;;
    rex)
      # A read that never starts a server: an unreachable server fails.
      fm_backend_source rex || return 1
      fm_backend_rex_target_ready "$target" "$expected_label"
      ;;
    t3code)
      fm_backend_source t3code || return 1
      fm_backend_t3code_target_exists "$target"
      ;;
    tern)
      fm_backend_source tern || return 1
      fm_backend_tern_target_ready "$target" "$expected_label"
      ;;
    hc)
      fm_backend_source hc || return 1
      fm_backend_hc_target_ready "$target" "$expected_label"
      ;;
    *)
      return 1
      ;;
  esac
}

# fm_backend_agent_state: the single recovery-grade agent/endpoint state
# contract. It is deliberately richer than fm_backend_target_exists's cheap
# pane-presence read and prints exactly one of:
#   alive      - a verified harness agent is running.
#   dead       - the endpoint exists but confidently has no agent.
#   missing    - the recorded endpoint is authoritatively absent.
#   ambiguous  - the endpoint exists but its process cannot be attributed.
#   unreadable - a target or inventory read failed or contradicted itself.
#   unverified - this backend has no recovery classifier.
# Only `dead` and `missing` license recovery. Every `alive` is proven at
# process level through the shared classifier in bin/fm-agent-process-lib.sh,
# never from a registration or a rendered title alone. The tmux adapter
# requires a successful session inventory and returns `missing` only when it
# omits the exact window; the Herdr adapter reuses its strict husk classifier -
# which verifies a registered agent against `pane process-info` and the real
# process table, so a registration Herdr kept over a shell-only pane reads
# `dead` here (issue #4115) - then maps a positively stopped session server to
# `missing` only in this recovery-grade view. The Rex adapter classifies its
# structured process view (foreground process and ancestors) through the same
# shared classifier and reads a structured not-found as `missing`. Zellij
# remains unverified because
# its secondmate ghost-tab and agent-process recovery path has not been
# empirically validated. Orca, cmux, paseo, and tern do not support secondmate
# spawns. The t3code adapter maps the thread's V2 status through its one status
# table (bin/backends/t3code.sh); there is no process to attribute locally.
# Tern answers through the same process classifier from `tern process`, but
# bin/fm-control-lib.sh's fm_control_backend_state_verified does not list it, so
# no control-plane verb treats a Tern verdict as proof that an agent stopped.
# hc classifies the one foreground process `hc get` reports through the same
# classifier and is likewise absent from fm_control_backend_state_verified.
fm_backend_agent_state() {  # <backend> <target>
  local backend=$1 target=$2
  fm_backend_source "$backend" || { printf 'unverified'; return 0; }
  case "$backend" in
    tmux) fm_backend_tmux_agent_state "$target" ;;
    herdr) fm_backend_herdr_agent_state "$target" ;;
    rex) fm_backend_rex_agent_state "$target" ;;
    t3code) fm_backend_t3code_agent_state "$target" ;;
    tern) fm_backend_tern_agent_state "$target" ;;
    hc) fm_backend_hc_agent_state "$target" ;;
    *) printf 'unverified' ;;
  esac
}

# Backward-compatible three-state view for existing callers. An
# authoritatively missing endpoint is confidently not a live agent, while every
# ambiguous, unreadable, or unverified result stays unknown.
fm_backend_agent_alive() {  # <backend> <target>
  case "$(fm_backend_agent_state "$1" "$2")" in
    alive) printf 'alive' ;;
    dead|missing) printf 'dead' ;;
    *) printf 'unknown' ;;
  esac
}

# --- native event push (backend-extensible) ---------------------------------
#
# The watcher's event-wait splice (bin/fm-watch.sh) is backend-agnostic: it asks
# fm_backend_has_push whether a window's backend can push semantic state changes,
# and for those backends replaces its blind `sleep POLL` with a bounded wait on
# fm_backend_wait_transition. Every push-capable backend reuses the shared
# normalized-transition shape, policy table, and dedupe (bin/fm-transition-lib.sh);
# herdr (docs/herdr-backend.md "Push events and polling fallback") and rex
# (docs/rex-backend.md "Push events") implement the surface, and T3 Code
# implements it over t3_thread_wait and its pending-request count
# (bin/backends/t3code.sh "native event wait"), since its `/mcp` credential is
# refused on T3's WebSocket stream.
# A backend with no native push
# reports has-push false and returns 2 from the dispatchers below, so the
# watcher falls back to its poll loop - the permanent fail-closed backstop.

# fm_backend_has_push: 0 if <backend> exposes a native transition push stream
# (the push answer in fm_backend_capability's table).
fm_backend_has_push() {  # <backend>
  fm_backend_capable "${1-}" push
}

# fm_backend_events_capable: 0 if <backend>'s push path is usable for <session>
# right now (version/schema/reader gate). Non-push backends are never capable.
# The watcher memoizes this per session so the potentially heavy capability
# probe is not repeated every poll.
fm_backend_events_capable() {  # <backend> <session>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || return 1
  fm_backend_source "$backend" || return 1
  case "$backend" in
    herdr) fm_backend_herdr_events_capable "$@" ;;
    rex) fm_backend_rex_events_capable "$@" ;;
    t3code) fm_backend_t3code_events_capable "$@" ;;
    *) return 1 ;;
  esac
}

# fm_backend_wait_transition: bounded wait for a fresh actionable (blocked)
# transition on one of <pane_window...> in <session>, up to <timeout_secs>.
# Prints the normalized transition record and returns 0 on a fresh actionable
# edge; returns 1 on a clean timeout (the caller has effectively already slept);
# returns 2 when the event path is unusable (the caller sleeps the budget
# itself). Non-push backends always return 2.
fm_backend_wait_transition() {  # <backend> <session> <timeout_secs> <state_dir> <pane_window...>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || return 2
  fm_backend_source "$backend" || return 2
  case "$backend" in
    herdr) fm_backend_herdr_wait_transition "$@" ;;
    rex) fm_backend_rex_wait_transition "$@" ;;
    t3code) fm_backend_t3code_wait_transition "$@" ;;
    *) return 2 ;;
  esac
}

fm_backend_commit_transition() {  # <backend> <state_dir> <session> <record>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || return 1
  fm_backend_source "$backend" || return 1
  case "$backend" in
    herdr) fm_backend_herdr_commit_transition "$@" ;;
    rex) fm_backend_rex_commit_transition "$@" ;;
    t3code) fm_backend_t3code_commit_transition "$@" ;;
    *) return 1 ;;
  esac
}

fm_backend_clear_transition() {  # <backend> <state_dir> <window>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || return 0
  fm_backend_source "$backend" || return 1
  case "$backend" in
    herdr) fm_backend_herdr_clear_transition "$@" ;;
    rex) fm_backend_rex_clear_transition "$@" ;;
    t3code) fm_backend_t3code_clear_transition "$@" ;;
    *) return 0 ;;
  esac
}

# Event connection grouping and record identity: pane backends use session:id;
# every T3 thread shares the home's one server, and its record names the
# thread id itself.
fm_backend_event_session() {  # <backend> <target>
  case "$1" in
    t3code) printf 't3code' ;;
    *) printf '%s' "${2%%:*}" ;;
  esac
}

fm_backend_transition_target() {  # <backend> <session> <endpoint-id>
  case "$1" in
    t3code) printf '%s' "$3" ;;
    *) printf '%s:%s' "$2" "$3" ;;
  esac
}

# fm_backend_transition_note: optional backend detail appended to an
# escalated transition's wake reason; empty for backends with nothing to add.
fm_backend_transition_note() {  # <backend> <record>
  case "$1" in
    t3code) fm_backend_source t3code && fm_backend_t3code_transition_note "$2" ;;
  esac
}

# Early spawn checks for API-owned sessions. Other backends keep their
# existing admission checks in container_ensure at endpoint provisioning.
fm_backend_runtime_check() {  # <backend>
  fm_backend_source "$1" || return 1
  case "$1" in
    orca) fm_backend_orca_runtime_check ;;
    t3code) fm_backend_t3code_runtime_check ;;
    *) return 0 ;;
  esac
}

fm_backend_validate_harness() {  # <backend> <harness>
  fm_backend_source "$1" || return 1
  case "$1" in
    t3code) fm_backend_t3code_validate_harness "$2" ;;
    *) return 0 ;;
  esac
}

# --- pane labels -------------------------------------------------------------
#
# A lane's endpoint can carry a label naming the task and the model it runs, so
# a captain scanning several lanes reads "fm-api-fix DeepSeek-V4.1-Flash-1017"
# instead of the bare harness name every pane shows by default. That matters
# once lanes are deliberately pinned to different models: the pane is the only
# place the pin is visible without reading a task record.
#
# Retitling a live endpoint is a genuinely optional capability - only some
# backends expose one - so the contract is three-valued rather than a plain
# success/failure pair:
#
#   0  the endpoint now carries the label (or already carried exactly it)
#   2  this backend has no way to retitle a live endpoint ("unsupported")
#   1  a supported backend's attempt failed
#
# Callers go through fm_backend_pane_label_apply, which collapses all three into
# one logged line and always returns 0: an unsupported or failed retitle must
# never fail a spawn or a relaunch.

# The single owner of both the capability answer and the dispatch, so the two
# cannot disagree. Each listed backend implements fm_backend_<name>_pane_label
# (the current label) and fm_backend_<name>_set_pane_label (the retitle).
FM_BACKEND_PANE_LABEL="tmux herdr"

fm_backend_pane_label_supported() {  # <backend>
  fm_backend_list_contains "$FM_BACKEND_PANE_LABEL" "$1"
}

# fm_backend_pane_label_model: the short model name a label shows, from a model
# reference exactly as a task records it.
#
# A label has to stay scannable, so a reference is reduced to the part a captain
# actually names it by: the provider prefix ("oMLX/", "kimi-code/") and the
# inference host's quantisation and multi-token-prediction tags ("-oQ4e-mtp",
# "-Q8_0") are dropped, leaving "DeepSeek-V4.1-Flash-1017". A tag only ever
# strips as a TRAILING segment that starts with a quant letter, so ordinary
# model-name segments ("-flash", "-1017", "-sol") are untouched.
#
# An unpinned model (empty, or the literal "default") resolves to the harness
# itself: firstmate does not know which model that harness starts on, and
# writing "default" on the pane would be a claim about the lane that is false.
fm_backend_pane_label_model() {  # <model> [<harness>]
  local model=${1:-} harness=${2:-} short
  case "$model" in
    '' | default) short=$harness ;;
    *) short=${model##*/} ;;
  esac
  while :; do
    case "$short" in
      *-[Mm][Tt][Pp]) short=${short%-[Mm][Tt][Pp]} ;;
      *-[Oo][Qq][0-9]*) short=${short%-[Oo][Qq][0-9]*} ;;
      *-[Qq][0-9]*) short=${short%-[Qq][0-9]*} ;;
      *) break ;;
    esac
  done
  [ -n "$short" ] || short=$harness
  printf '%s' "$short"
}

# fm_backend_pane_label_text: the whole label for a lane, "<task-id> <short-model>".
# Prints nothing and returns 1 when the pieces could not compose one line, so a
# caller never writes a broken label into an endpoint.
fm_backend_pane_label_text() {  # <task-id> <harness> <model>
  local id=${1:-} model
  [ -n "$id" ] || return 1
  model=$(fm_backend_pane_label_model "${3:-}" "${2:-}") || return 1
  case "$id$model" in
    *[[:cntrl:]]*) return 1 ;;
  esac
  if [ -n "$model" ]; then
    printf '%s %s' "$id" "$model"
  else
    printf '%s' "$id"
  fi
}

# fm_backend_pane_label_current: the label <target> carries right now, printed on
# one line, or nothing when it carries none or cannot be read. Returns 2 for a
# backend with no label surface, 1 when a supported backend's read failed.
fm_backend_pane_label_current() {  # <backend> <target>
  local backend=$1
  shift
  fm_backend_pane_label_supported "$backend" || return 2
  fm_backend_source "$backend" || return 1
  "fm_backend_${backend}_pane_label" "$@"
}

# fm_backend_set_pane_label: put <label> on <target>.
#
# Idempotent by construction: the current label is read first and an endpoint
# that already says exactly this is left alone. That is what keeps a relaunch
# from re-issuing a retitle on every replacement, and it makes the call safe to
# repeat - a second call after a successful one costs one read, not a write.
fm_backend_set_pane_label() {  # <backend> <target> <label>
  local backend=$1 target=$2 label=$3 current
  fm_backend_pane_label_supported "$backend" || return 2
  [ -n "$target" ] && [ -n "$label" ] || return 1
  current=$(fm_backend_pane_label_current "$backend" "$target" 2>/dev/null) || current=
  [ "$current" != "$label" ] || return 0
  fm_backend_source "$backend" || return 1
  "fm_backend_${backend}_set_pane_label" "$target" "$label"
}

# fm_backend_pane_label_apply: the one call a spawn or relaunch makes. Composes
# the label for <task-id> from the model that launch resolved, applies it, and
# reports the one line a caller never has to act on. Always returns 0: a label
# is a convenience, and losing it must never fail work that already launched.
fm_backend_pane_label_apply() {  # <backend> <target> <task-id> <harness> <model>
  local backend=${1:-} target=${2:-} label rc=0
  [ -n "$backend" ] && [ -n "$target" ] || return 0
  label=$(fm_backend_pane_label_text "${3:-}" "${4:-}" "${5:-}" 2>/dev/null) || label=
  [ -n "$label" ] || return 0
  fm_backend_set_pane_label "$backend" "$target" "$label" || rc=$?
  case "$rc" in
    0) ;;
    2) printf 'notice: the %s backend cannot label a live endpoint, so %s keeps its default title\n' "$backend" "$target" >&2 ;;
    *) printf 'warning: could not label %s as "%s"; the launch continues without it\n' "$target" "$label" >&2 ;;
  esac
  return 0
}
