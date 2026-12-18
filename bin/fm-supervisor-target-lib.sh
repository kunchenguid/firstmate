#!/usr/bin/env bash
# fm-supervisor-target-lib.sh - the single owner of supervisor-endpoint discovery.
#
# The away-mode daemon (bin/fm-supervise-daemon.sh) must know which pane (an
# Orca terminal, or on t3code a T3 thread) runs firstmate itself, both to inject escalations
# into it and, for the daemon, to validate that target at startup. The script-owned away launcher
# (bin/fm-afk-launch.sh) must resolve the SAME captain pane BEFORE it creates a
# separate, non-visible terminal for the daemon, so it can pass that pane in as
# FM_SUPERVISOR_TARGET (otherwise the daemon, running in its own terminal, would
# auto-discover its OWN pane and inject there instead of into the captain's).
#
# Because both callers need the identical resolution, it lives here once. The
# function names and precedence are unchanged from when this logic lived inline
# in bin/fm-supervise-daemon.sh, so its unit tests (tests/fm-daemon.test.sh)
# keep exercising the same names after the daemon sources this file.

# Default supervisor endpoint target/backend when nothing is configured or detected.
# "firstmate:0" is a tmux session:window name, so the bare fallback (nothing
# configured, nothing detected) assumes tmux - matching the daemon's pre-herdr
# behavior byte-for-byte when run outside both tmux and herdr.
FM_SUPERVISOR_TARGET_DEFAULT="firstmate:0"
FM_SUPERVISOR_BACKEND_DEFAULT="tmux"

# fm_supervisor_in_rex: this process runs directly inside a Rex block.
fm_supervisor_in_rex() {
  [ "${TERM_PROGRAM:-}" = rex ] && [ -n "${REX_SESSION:-}" ] && [ -n "${REX_BLOCK:-}" ]
}

# fm_supervisor_in_orca: this process runs directly inside an Orca terminal.
# Orca puts TERM_PROGRAM=Orca and ORCA_TERMINAL_HANDLE, the same term_<uuid>
# handle bin/backends/orca.sh records as a task target, into every terminal's
# process tree. A Zellij session started in that terminal keeps both markers
# while owning its screen, so its ZELLIJ marker disqualifies the rule.
# A tool shell that drops one of those variables is not this fast path;
# fm_supervisor_try_orca_recovery resolves that case from the live session.
fm_supervisor_in_orca() {
  [ "${TERM_PROGRAM:-}" = Orca ] && [ -n "${ORCA_TERMINAL_HANDLE:-}" ] && [ -z "${ZELLIJ:-}" ]
}

# fm_supervisor_load_backend: make fm_backend_explicit_name available. Callers
# that already sourced bin/fm-backend.sh keep the config directory that source
# set. A caller with no FM_HOME is not an explicit Orca home.
fm_supervisor_load_backend() {
  command -v fm_backend_explicit_name >/dev/null 2>&1 && return 0
  [ -n "${FM_HOME:-}" ] || return 1
  local lib
  lib=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-backend.sh
  [ -f "$lib" ] && [ -r "$lib" ] || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$lib" || return 1
}

# fm_supervisor_explicit_orca: the home selected orca, via FM_BACKEND or
# config/backend. fm_backend_explicit_name owns that read.
fm_supervisor_explicit_orca() {
  local name=''
  if [ -n "${FM_BACKEND:-}" ]; then
    [ "$FM_BACKEND" = orca ]
    return
  fi
  fm_supervisor_load_backend || return 1
  name=$(fm_backend_explicit_name 2>/dev/null) || return 1
  [ "$name" = orca ]
}

# fm_supervisor_orca_refusal: on an Orca home where no earlier rule and no Orca
# terminal resolved the endpoint, print why and return 0, so both resolvers
# refuse instead of handing back the tmux default, which on such a home names
# some other tmux window or nothing. An Orca home is an explicit orca backend
# selection (fm_backend_explicit_name), an inherited Orca terminal marker, or
# TERM_PROGRAM=Orca with no handle. Returns 1, printing nothing, on any other home.
fm_supervisor_orca_refusal() {
  local explicit=''
  if command -v fm_backend_explicit_name >/dev/null 2>&1; then
    explicit=$(fm_backend_explicit_name 2>/dev/null) || explicit=''
  elif fm_supervisor_explicit_orca >/dev/null 2>&1; then
    explicit=orca
  fi
  if [ -n "${ORCA_TERMINAL_HANDLE:-}" ]; then
    printf 'this process carries Orca terminal %s but does not run directly in it (TERM_PROGRAM=%s%s)' \
      "$ORCA_TERMINAL_HANDLE" "${TERM_PROGRAM:-unset}" "${ZELLIJ:+, inside Zellij}"
  elif [ "${TERM_PROGRAM:-}" = Orca ]; then
    printf 'TERM_PROGRAM=Orca but this process has no ORCA_TERMINAL_HANDLE and no single live Orca terminal owns it'
  elif [ "$explicit" = orca ]; then
    printf 'backend orca is selected but this process runs in no Orca terminal (ORCA_TERMINAL_HANDLE is unset)'
  else
    return 1
  fi
}

fm_supervisor_orca_walk() {
  local pid=$1 ppid hops=0
  while [ "$hops" -lt 64 ]; do
    case "$pid" in ''|*[!0-9]*) return 0 ;; esac
    [ "$pid" -gt 1 ] || return 0
    fm_codex_pid_is_daemon "$pid" && return 0
    printf '%s\n' "$pid"
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null) || return 0
    ppid=$(printf '%s' "$ppid" | tr -d '[:space:]')
    case "$ppid" in ''|*[!0-9]*) return 0 ;; esac
    pid=$ppid
    hops=$((hops + 1))
  done
}

# fm_supervisor_orca_should_recover: the env fast path missed, and a live Orca
# sweep is the remaining way to name this process's terminal. Zellij owns the
# screen, so it never asks Orca. A leftover handle under another terminal is
# not proof unless this home explicitly selected orca, in which case the sweep
# has to agree with that handle.
fm_supervisor_orca_should_recover() {
  [ -z "${ZELLIJ:-}" ] || return 1
  if [ "${TERM_PROGRAM:-}" = Orca ] && [ -n "${ORCA_TERMINAL_HANDLE:-}" ]; then
    return 1
  fi
  if [ -n "${ORCA_TERMINAL_HANDLE:-}" ] && [ "${TERM_PROGRAM:-}" != Orca ]; then
    fm_supervisor_explicit_orca
    return
  fi
  if [ "${TERM_PROGRAM:-}" = Orca ]; then
    return 0
  fi
  fm_supervisor_explicit_orca
}

# fm_supervisor_orca_recover: print the one proved handle. Exit 1 when a
# complete sweep names none. Exit 2 when the sweep is unreadable, ambiguous,
# or conflicts with a leftover ORCA_TERMINAL_HANDLE.
fm_supervisor_orca_recover() {
  local ancestry handle rc=0
  fm_supervisor_load_backend || return 2
  fm_backend_source orca || return 2
  ancestry=$(fm_supervisor_orca_walk "$$") || return 2
  [ -n "$ancestry" ] || return 2
  handle=$(printf '%s\n' "$ancestry" | fm_backend_orca_owning_terminal) || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  case "$handle" in ''|*[!A-Za-z0-9_.:%-]*) return 2 ;; esac
  printf '%s' "$handle"
}

# fm_supervisor_try_orca_recovery: print a proved handle and return 0, return 1
# when recovery does not apply, or return 3 when it applies and does not prove
# exactly one terminal. Status 3 never falls through to the tmux default.
fm_supervisor_try_orca_recovery() {
  local handle rc=0
  fm_supervisor_orca_should_recover || return 1
  handle=$(fm_supervisor_orca_recover) || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s' "$handle"
    return 0
  fi
  return 3
}

# discover_supervisor_target: resolve the endpoint running firstmate. Priority:
#   0. Nonce-bound Orca Codex successor proof, when fm-handoff-lib.sh is loaded.
#      That library owns the binding; invalid proof returns 3 before overrides.
#   1. FM_SUPERVISOR_TARGET env (explicit override) - uses the exact tmux target
#      forms owned by bin/fm-backend.sh's fm_backend_target_exists header, a
#      herdr "<session>:<pane-id>" target, or a T3 thread id (paired with
#      discover_supervisor_backend to know which).
#   2. $TMUX_PANE - tmux sets this in every pane's environment; inherited by a
#      process launched from firstmate's own pane.
#   3. $HERDR_ENV=1 + $HERDR_PANE_ID - herdr injects both into every process it
#      manages a pane for; compose the "<session>:<pane-id>" target from
#      $HERDR_SESSION (defaulting to "default", mirroring bin/backends/herdr.sh's
#      fm_backend_herdr_session) and $HERDR_PANE_ID. Checked after $TMUX_PANE so a
#      tmux pane nested inside herdr still resolves to tmux, matching
#      fm_backend_detect's innermost-first rule.
#   4. TERM_PROGRAM=rex + $REX_SESSION + $REX_BLOCK - Rex injects them into every
#      block's process tree; compose the "<session-uuid>:<block-uuid>" target
#      bin/backends/rex.sh records (both ids without their kind prefix).
#      Checked after tmux and herdr, whose nested panes rewrite TERM_PROGRAM.
#   4b. $HC_TERMINAL_ID + $HC_TERMINAL_SOCKET - a process running inside an
#      hc (herdr-core) terminal; compose the "<session>:<terminal-address>"
#      target bin/backends/hc.sh records. The away daemon does not support hc
#      endpoints yet - resolving one here lets the supported-backend check
#      fail loudly instead of silently mis-targeting the tmux fallback.
#   4c. The live T3 thread running in this home (discover_supervisor_t3code_thread)
#      - T3 puts nothing into the agent's environment, so this is a cwd match
#      over T3's live threads, consulted only when t3code is explicitly
#      selected and a T3 credential is configured.
#   4d. TERM_PROGRAM=Orca + $ORCA_TERMINAL_HANDLE (fm_supervisor_in_orca) - the
#      captain's Orca terminal handle.
#   4e. One live local Orca terminal whose session root is in this process's
#      ancestry below any shared Codex daemon (fm_supervisor_try_orca_recovery),
#      when the env handle was stripped on an Orca home or under TERM_PROGRAM=Orca.
#      Zellij excludes recovery. Missing, unreadable, ambiguous, or conflicting
#      proof returns 3 and prints nothing.
#   5. On an Orca home (fm_supervisor_orca_refusal) - print nothing and return 3;
#      the caller refuses with that function's reason.
#   6. FM_SUPERVISOR_TARGET_DEFAULT - legacy tmux fallback (may not resolve if the
#      session is named differently). Returns 1 so the caller can warn.
discover_supervisor_target() {
  local t3_thread recovered rc=0
  if [ -n "${FM_HANDOFF_NONCE:-}" ] && command -v fm_handoff_orca_successor >/dev/null 2>&1; then
    recovered=$(fm_handoff_orca_successor) || rc=$?
    if [ "$rc" -eq 0 ]; then printf '%s' "${recovered%%$'\t'*}"; return 0; fi
    [ "$rc" -eq 1 ] || return 3
    rc=0
  fi
  if [ -n "${FM_SUPERVISOR_TARGET:-}" ]; then
    printf '%s' "$FM_SUPERVISOR_TARGET"
    return 0
  fi
  if [ -n "${TMUX_PANE:-}" ]; then
    printf '%s' "$TMUX_PANE"
    return 0
  fi
  if [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ]; then
    printf '%s:%s' "${HERDR_SESSION:-default}" "$HERDR_PANE_ID"
    return 0
  fi
  if fm_supervisor_in_rex; then
    printf '%s:%s' "${REX_SESSION#session:}" "${REX_BLOCK#block:}"
    return 0
  fi
  if [ -n "${HC_TERMINAL_ID:-}" ] && [ -n "${HC_TERMINAL_SOCKET:-}" ]; then
    printf '%s:%s' "${HC_SESSION:-default}" "$HC_TERMINAL_ID"
    return 0
  fi
  if t3_thread=$(discover_supervisor_t3code_thread); then
    printf '%s' "$t3_thread"
    return 0
  fi
  if fm_supervisor_in_orca; then
    printf '%s' "$ORCA_TERMINAL_HANDLE"
    return 0
  fi
  recovered=$(fm_supervisor_try_orca_recovery) || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s' "$recovered"
    return 0
  fi
  if [ "$rc" -eq 3 ]; then
    return 3
  fi
  fm_supervisor_orca_refusal >/dev/null && return 3
  printf '%s' "$FM_SUPERVISOR_TARGET_DEFAULT"
  return 1
}

# discover_supervisor_t3code_thread: the t3code rule both resolvers share.
# Cheap gate first so a home that never selected t3code makes no T3 call:
# explicit t3code selection (fm_backend_explicit_name) and a T3 credential
# (which carries the server origin) must both be present. Then the adapter's cwd
# match over this home (bin/backends/t3code.sh
# fm_backend_t3code_thread_for_home): exactly one live thread prints its id;
# none or an unreadable server returns 1 silently; more than one returns 2
# after the adapter has named the ids on stderr. Anything but 0 falls through.
discover_supervisor_t3code_thread() {
  command -v fm_backend_source >/dev/null 2>&1 || return 1
  [ "$(fm_backend_explicit_name)" = t3code ] || return 1
  fm_backend_source t3code 2>/dev/null || return 1
  [ -s "$(fm_backend_t3code_token_file)" ] || return 1
  fm_backend_t3code_thread_for_home "${FM_HOME:-.}"
}

# discover_supervisor_backend: resolve the supervisor endpoint's BACKEND, independent
# of the target string so an explicit FM_SUPERVISOR_TARGET override still knows
# which primitives (tmux, herdr, rex, hc, t3code, or orca) to dispatch through. Priority mirrors
# discover_supervisor_target and bin/fm-backend.sh's fm_backend_detect:
#   0. Nonce-bound successor proof as above - orca; invalid proof returns 3.
#   1. FM_SUPERVISOR_BACKEND env (explicit override).
#   2. $TMUX_PANE set - tmux.
#   3. $HERDR_ENV=1 (with $HERDR_PANE_ID present) - herdr.
#   4. TERM_PROGRAM=rex (with $REX_SESSION and $REX_BLOCK present) - rex.
#   4b. $HC_TERMINAL_ID (with $HC_TERMINAL_SOCKET present) - hc. The away
#      daemon refuses hc today; resolving it here fails closed at the
#      supported-backend check instead of steering tmux's firstmate:0.
#   4c. A live T3 thread in this home - t3code (stderr quiet here; the target
#      resolver reports an ambiguity once).
#   4d. TERM_PROGRAM=Orca (with $ORCA_TERMINAL_HANDLE present) - orca.
#   4e. The same Orca recovery rule as the target resolver - orca. Each call
#      reads fresh proof and returns 3 if it cannot resolve one terminal.
#   5. An Orca home - print nothing and return 3, matching the target resolver.
#   6. FM_SUPERVISOR_BACKEND_DEFAULT (tmux) - matches the target fallback. Returns 1.
discover_supervisor_backend() {
  local rc=0
  if [ -n "${FM_HANDOFF_NONCE:-}" ] && command -v fm_handoff_orca_successor >/dev/null 2>&1; then
    fm_handoff_orca_successor >/dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then printf orca; return 0; fi
    [ "$rc" -eq 1 ] || return 3
    rc=0
  fi
  if [ -n "${FM_SUPERVISOR_BACKEND:-}" ]; then
    printf '%s' "$FM_SUPERVISOR_BACKEND"
    return 0
  fi
  if [ -n "${TMUX_PANE:-}" ]; then
    printf 'tmux'
    return 0
  fi
  if [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ]; then
    printf 'herdr'
    return 0
  fi
  if fm_supervisor_in_rex; then
    printf 'rex'
    return 0
  fi
  if [ -n "${HC_TERMINAL_ID:-}" ] && [ -n "${HC_TERMINAL_SOCKET:-}" ]; then
    printf 'hc'
    return 0
  fi
  if discover_supervisor_t3code_thread >/dev/null 2>&1; then
    printf 't3code'
    return 0
  fi
  if fm_supervisor_in_orca; then
    printf 'orca'
    return 0
  fi
  fm_supervisor_try_orca_recovery >/dev/null || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf 'orca'
    return 0
  fi
  if [ "$rc" -eq 3 ]; then
    return 3
  fi
  fm_supervisor_orca_refusal >/dev/null && return 3
  printf '%s' "$FM_SUPERVISOR_BACKEND_DEFAULT"
  return 1
}

# A tmux pane id such as %0 names a pane only within one tmux server, and every
# server numbers its panes from %0, so a recorded tmux endpoint is an address
# only together with its server's socket. The writers of the captain's address
# (bin/fm-lock.sh's state/.lock-session, bin/fm-order.sh's state/captain-handle,
# and bin/fm-watchdog.sh's state/watchdog/captain) record that socket as
# tmux_socket=, and a reader outside the captain's pane addresses it through
# fm_address_tmux_socket before any tmux call on the recorded target.

# fm_tmux_socket_token_ok <path>: an absolute socket path made only of
# letters, digits, and _ . / -, so it is carried intact in $TMUX, in a
# key=value record, and in space-separated discovery output.
fm_tmux_socket_token_ok() {
  case "$1" in /?*) ;; *) return 1 ;; esac
  case "$1" in *[!A-Za-z0-9_./-]*) return 1 ;; esac
  return 0
}

# discover_supervisor_tmux_socket: the socket of the tmux server this process's
# pane belongs to, read from $TMUX (<socket>,<server-pid>,<session>). Prints
# nothing and returns 1 outside tmux or when $TMUX is not exactly that shape
# around a usable socket path.
discover_supervisor_tmux_socket() {
  local rest
  [ -n "${TMUX:-}" ] || return 1
  rest=${TMUX#*,}
  case "$rest" in "$TMUX" | *,*,* | ,* | *, | *[!0-9,-]*) return 1 ;; *,*) ;; *) return 1 ;; esac
  fm_tmux_socket_token_ok "${TMUX%%,*}" || return 1
  printf '%s\n' "${TMUX%%,*}"
}

# fm_address_tmux_socket <socket>: make this shell's bare `tmux` calls address
# <socket>, the way they would from a pane on that server. Exports TMUX, so
# callers scope it to a subshell or one subject. Returns 1 and changes nothing
# for an unusable path.
fm_address_tmux_socket() {
  fm_tmux_socket_token_ok "$1" || return 1
  export TMUX="$1,0,0"
}
