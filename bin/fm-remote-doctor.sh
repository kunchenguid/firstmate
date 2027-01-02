#!/usr/bin/env bash
# Check, and optionally repair, one remote account's second-mate readiness.
#
# Usage:
#   bin/fm-on.sh <secondmate-id|ssh-alias> fm-remote-doctor.sh [--fix [--automatic]] [--backend herdr|rex|hc|any]
#
# Run it through fm-on.sh so the fixed entrypoint invokes this readiness owner
# over its plain SSH bootstrap. The command reports the same filesystem-composed
# PATH used by worker jobs while retaining authority to inspect and repair the
# worker itself.
#
# A remote second mate runs on one session-provider backend: herdr (the
# default) uses the shared fm-remote session and launch-agent label for the
# primary code root; each additional code root uses its own isolated session
# and launch-agent label. Rex uses the host's own persistent rex server in a
# 2ndmate-<id>-<hash> session. hc uses the host's herdr-core core that
# Herdr.app shows for that machine (bin/fm-remote-hc-lib.sh owns which core and
# how its socket resolves), and needs that core to answer, speak the adapter's
# protocol generation, and report that it keeps running after logout. --fix
# never starts, stops, or restarts a core: a missing core is the account's own
# user service to start, and stopping a running one ends every terminal in it.
# --backend names the one to verify; the default `any` resolves herdr when its
# CLI is present, then rex, so a host offering both is still verified for the
# default backend. hc is never resolved by `any`: it is selected explicitly. On
# the Herdr backend the account needs the Firstmate-owned Aqua Herdr agent plus
# the sibling dev.firstmate.remote-job worker that runs normal fm-on commands
# through the Aqua or Linux job-worker path. On darwin, that Herdr agent runs
# bin/fm-remote-herdr-guard.sh through the remote account's login shell
# (`-l -c`) so the server inherits the account's own environment; the
# gui/<uid> launchd domain it is bootstrapped into, not the shell, is what
# gives the server and its panes the Aqua audit session and login-keychain
# access. The guard execs the server in the foreground under launchd, leaves an
# Aqua-born server alone, and takes the session over from a server born
# outside that session (an SSH remote attach wins the socket at boot) only when
# the operator's --fix authorizes it, because such a server's panes cannot read
# the login keychain;
# bin/fm-remote-herdr-owner-lib.sh owns that birth test. On the Rex backend the
# account instead needs a rex CLI and a persistent `rex server start` server on
# the account's personal unix socket, which is detached from every SSH session;
# --fix may run `rex server start` when no server answers, but never installs
# the CLI and never stops or restarts an answering server: an exit-when-empty
# server is a human gap that needs an operator-scheduled restart. The remote job
# worker is backend-independent, so its Aqua login-session requirement is
# checked under either backend. Doctor remains invokable over the plain-SSH
# bootstrap path to inspect and repair that worker. SSH cannot create an Aqua
# session, so a host with no GUI login is a human gap rather than something
# --fix attempts to bypass.
#
# Line protocol, one fact per line, stable for script consumers:
#   mode=check|fix
#   path=<the child PATH this command inherited>
#   entrypoint=yes|no
#   platform=darwin|linux|<uname -s>|unknown
#   required <tool>=<path>|MISSING|OUTDATED (incompatible)
#   optional <tool>=<path>|absent
#   fix <check>=applied: <what changed>       (--fix only)
#   fix <check>=failed: <why the repair did not land>   (--fix only)
#   check <check>=ok: <evidence>
#   check <check>=skip: <why this host is exempt>
#   check <check>=fixable: <gap --fix can close>
#   check <check>=human: <gap only a person at that machine can close>
#   check <check>=note: <fact worth acting on that does not block readiness>
#   action: <check>: <the exact step to take>
# Every check line is authoritative for the moment it printed: under --fix it is
# the state after the repair attempt, so a human gap is never presented as
# fixed. Any remaining fixable or human gap, and any missing required tool,
# exits non-zero; a note never does.
#
# --fix is idempotent and closes only automatable gaps. It records the code
# root that owns the Herdr service, preserves the primary fm-remote session and
# label, and gives another code root a separate session and launch-agent label.
# It refuses to rewrite, reload, or restart a Herdr service owned by another
# code root, one whose owner cannot be proven, or one with live or
# uninspectable panes, and reports the service and its owner instead. Only this
# operator --fix authorizes bin/fm-remote-herdr-guard.sh to take a running
# session over. --fix --automatic is the unattended repair readiness runs
# (bin/fm-remote-readiness-lib.sh): it never stops, boots out, replaces,
# reloads, or takes over a running Herdr server or a loaded Herdr launch agent,
# because launchd can restart that server and a mate can create a pane in it at
# any moment; it only records ownership and starts a stopped server, and
# reports everything else as an operator action. It may adopt a legacy owner
# only when its launch-agent guard proves the current root, and that adoption
# writes metadata without restarting the service. It also writes and reloads
# the owned Aqua agents,
# starts the Linux workers where no Aqua agent applies, starts a persistent rex
# server when that backend needs one and none answers, recreates the entrypoint
# symlink, and may add an owned ~/.local/bin wrapper for a required tool it can
# discover under nvm, asdf, or mise. It does not install packages, create a
# login session, write an auto-login password,
# changes FileVault, stores an account password, or replaces a non-Firstmate
# wrapper; those remain reported gaps.
set -eu

# Resolve this script's directory with builtins only: a host missing a required
# tool must still reach the report that names it, not die on a bare PATH.
SCRIPT_SELF=${BASH_SOURCE[0]}
SCRIPT_DIR=${SCRIPT_SELF%/*}
[ "$SCRIPT_DIR" != "$SCRIPT_SELF" ] || SCRIPT_DIR=.
SCRIPT_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR" && pwd -P)
FM_ROOT="${FM_ROOT_OVERRIDE:-$(CDPATH='' cd "$SCRIPT_DIR/.." && pwd -P)}"
# shellcheck source=bin/fm-remote-job-lib.sh
. "$SCRIPT_DIR/fm-remote-job-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-remote-herdr-owner-lib.sh
. "$SCRIPT_DIR/fm-remote-herdr-owner-lib.sh"
# shellcheck source=bin/fm-remote-herdr-identity-lib.sh
. "$SCRIPT_DIR/fm-remote-herdr-identity-lib.sh"
# The shared remote toolchain plus the selected backend's CLI; the backend slot
# is filled once the backend is resolved below, so the probe reports one fact
# per required tool plus the at-least-one harness for explicit and resolved
# selections alike.
REQUIRED_TOOLS=()
HARNESS_TOOLS=(claude codex opencode pi pi-signed grok kimi omp)
OPTIONAL_TOOLS=(tmux no-mistakes gh)
# The server API revision Firstmate's rex adapter is verified against
# (bin/backends/rex.sh's FM_BACKEND_REX_MIN_API).
REX_MIN_API=5
# The dedicated remote-secondmate session and its launch-agent label, resolved
# per code root by bin/fm-remote-herdr-identity-lib.sh once the backend is
# known. The user's interactive Herdr work remains in the separate default
# session, which this readiness check never requires or changes.
HERDR_SESSION_NAME=fm-remote
LAUNCH_AGENT_LABEL=dev.firstmate.herdr.fm-remote
HERDR_OWNER_DIR="${HOME:-}/.firstmate"
HERDR_OWNER_FILE="$HERDR_OWNER_DIR/remote-herdr-owner"
HERDR_OWNER_ROOT=
LAUNCH_AGENT_DIR="${HOME:-}/Library/LaunchAgents"
LAUNCH_AGENT_LOG_DIR="${HOME:-}/Library/Logs"
ENTRYPOINT_LINK="${HOME:-}/.local/bin/fm-remote-entrypoint.sh"

usage() { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

MODE=check
AUTOMATIC=0
DOCTOR_BACKEND=any
while [ "$#" -gt 0 ]; do
  case "$1" in
    --fix) MODE=fix ;;
    --automatic) AUTOMATIC=1 ;;
    --backend)
      shift
      case "${1:-}" in herdr | rex | hc | any) DOCTOR_BACKEND=$1 ;; *) usage ;; esac
      ;;
    --backend=*)
      case "${1#--backend=}" in herdr | rex | hc | any) DOCTOR_BACKEND=${1#--backend=} ;; *) usage ;; esac
      ;;
    --worker-tool-probe)
      [ "${FM_REMOTE_JOB_ACTIVE:-}" = 1 ] || { printf 'error: worker tool probe requires the remote job worker\n' >&2; exit 64; }
      MODE='worker-tool-probe'
      ;;
    *) usage ;;
  esac
  shift
done
[ "$AUTOMATIC" -eq 0 ] || [ "$MODE" = fix ] || usage

# Resolve which backend this run is responsible for before any check or tool
# list is derived: an explicit --backend wins, and `any` picks herdr when its
# CLI resolves (the default backend), then rex, so a host offering both is
# verified for the default. `none` means no supported backend CLI resolves and
# is reported as one backend gap rather than two tool gaps.
if [ "$DOCTOR_BACKEND" = any ]; then
  if command -v herdr >/dev/null 2>&1; then
    DOCTOR_BACKEND=herdr
  elif command -v rex >/dev/null 2>&1; then
    DOCTOR_BACKEND=rex
  else
    DOCTOR_BACKEND=none
  fi
fi
case "$DOCTOR_BACKEND" in
  herdr | rex) REQUIRED_TOOLS=(git jq "$DOCTOR_BACKEND" tasks-axi treehouse) ;;
  # herdr-core names the binary the hc adapter resolves (fm_backend_hc_bin),
  # and node proves its core socket live (fm_backend_unix_sock_live).
  hc) REQUIRED_TOOLS=(git jq herdr-core node tasks-axi treehouse) ;;
  *) REQUIRED_TOOLS=(git jq backend tasks-axi treehouse) ;;
esac
if [ "$DOCTOR_BACKEND" = herdr ] && [ "$MODE" != worker-tool-probe ]; then
  fm_remote_herdr_identity "$FM_ROOT" \
    || { printf 'error: no SHA-256 tool resolves to name the Herdr session for code root %s\n' "$FM_ROOT" >&2; exit 1; }
  HERDR_SESSION_NAME=$FM_REMOTE_HERDR_SESSION
  LAUNCH_AGENT_LABEL=$FM_REMOTE_HERDR_LABEL
  HERDR_OWNER_DIR=$FM_REMOTE_HERDR_OWNER_DIR
  HERDR_OWNER_FILE=$FM_REMOTE_HERDR_OWNER_FILE
  HERDR_OWNER_ROOT=$FM_REMOTE_HERDR_OWNER_ROOT
fi
LAUNCH_AGENT_PLIST="$LAUNCH_AGENT_DIR/$LAUNCH_AGENT_LABEL.plist"
LAUNCH_AGENT_LOG="$LAUNCH_AGENT_LOG_DIR/$LAUNCH_AGENT_LABEL.log"

PLATFORM=$(fm_remote_job_platform)
UID_NUM=$(id -u 2>/dev/null) || UID_NUM=

CHECK_NAMES=()
CHECK_VALUES=()
CHECK_ACTIONS=()

record() { # <name> <value> [operator-action]
  CHECK_NAMES+=("$1")
  CHECK_VALUES+=("$2")
  CHECK_ACTIONS+=("${3:-}")
}

check_value() { # <name>; prints the recorded value, empty when unrecorded
  local i=0
  while [ "$i" -lt "${#CHECK_NAMES[@]}" ]; do
    if [ "${CHECK_NAMES[$i]}" = "$1" ]; then
      printf '%s' "${CHECK_VALUES[$i]}"
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

check_is_ok() { # <name>
  case "$(check_value "$1" 2>/dev/null || true)" in ok:*) return 0 ;; esac
  return 1
}

set_check() { # <name> <value> [operator-action]
  local i=0
  while [ "$i" -lt "${#CHECK_NAMES[@]}" ]; do
    if [ "${CHECK_NAMES[$i]}" = "$1" ]; then
      CHECK_VALUES[i]=$2
      CHECK_ACTIONS[i]=${3:-}
      return 0
    fi
    i=$((i + 1))
  done
  record "$@"
}

herdr_cli_available() {
  local herdr_bin jq_bin
  herdr_bin=$(command -v herdr 2>/dev/null || true)
  jq_bin=$(command -v jq 2>/dev/null || true)
  [ -n "$herdr_bin" ] && [ -x "$herdr_bin" ] && [ -n "$jq_bin" ] && [ -x "$jq_bin" ]
}

# The herdr adapter is the single owner of session-scoped herdr invocation and
# of starting a server, so read and start through it rather than restating
# either here. Sourced only when both tools resolve, so a bare host still
# reports its gaps instead of failing to load.
herdr_adapter_load() {
  [ -z "${FM_REMOTE_DOCTOR_HERDR_LOADED:-}" ] || return 0
  herdr_cli_available || return 1
  [ -f "$SCRIPT_DIR/fm-backend.sh" ] && [ -f "$SCRIPT_DIR/backends/herdr.sh" ] || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh" || return 1
  fm_backend_source herdr || return 1
  FM_REMOTE_DOCTOR_HERDR_LOADED=1
}

herdr_server_status_json() {
  herdr_adapter_load || return 1
  fm_backend_herdr_cli "$HERDR_SESSION_NAME" status --json 2>/dev/null
}

herdr_server_running() {
  local running
  running=$(herdr_server_status_json | jq -r '.server.running // false' 2>/dev/null) || return 1
  [ "$running" = true ]
}

# An automatic repair never touches a running server: a mate can create a pane
# in it at any moment. The operator's --fix may, but only for a server this
# code root owns whose pane list proves it empty.
HERDR_SERVICE_BLOCK_REASON=
herdr_service_mutation_blocked() {
  local status running panes count
  HERDR_SERVICE_BLOCK_REASON=
  status=$(herdr_server_status_json) || { HERDR_SERVICE_BLOCK_REASON='server status is unavailable'; return 0; }
  running=$(printf '%s' "$status" | jq -r 'if .server.running == true then "true" elif .server.running == false then "false" else empty end' 2>/dev/null) || {
    HERDR_SERVICE_BLOCK_REASON='server status is malformed'
    return 0
  }
  case "$running" in
    false) return 1 ;;
    true) ;;
    *) HERDR_SERVICE_BLOCK_REASON='server status is unproven'; return 0 ;;
  esac
  if [ "$AUTOMATIC" -eq 1 ]; then
    HERDR_SERVICE_BLOCK_REASON='its server is running, and automatic readiness repair never stops, reloads, or takes over a running server'
    return 0
  fi
  if [ -z "$HERDR_OWNER_ROOT" ] || [ "$HERDR_OWNER_ROOT" != "$FM_ROOT" ]; then
    HERDR_SERVICE_BLOCK_REASON='service owner is unknown or belongs to another code root'
    return 0
  fi
  panes=$(fm_backend_herdr_cli "$HERDR_SESSION_NAME" pane list 2>/dev/null) || {
    HERDR_SERVICE_BLOCK_REASON='pane state is uninspectable'
    return 0
  }
  count=$(printf '%s' "$panes" | jq -er '.result.panes | if type == "array" then length else error("not an array") end' 2>/dev/null) || {
    HERDR_SERVICE_BLOCK_REASON='pane state is uninspectable'
    return 0
  }
  if [ "$count" -gt 0 ]; then
    HERDR_SERVICE_BLOCK_REASON='service has live panes'
    return 0
  fi
  return 1
}

launch_agent_job_loaded() {
  [ -n "$UID_NUM" ] && command -v launchctl >/dev/null 2>&1 \
    && launchctl print "gui/$UID_NUM/$LAUNCH_AGENT_LABEL" >/dev/null 2>&1
}

# Replacing the launch agent boots out a loaded job, which launchd may restart
# at any moment, so an automatic repair never replaces a loaded one.
launch_agent_replace_blocked() {
  herdr_service_mutation_blocked && return 0
  if [ "$AUTOMATIC" -eq 1 ] && launch_agent_job_loaded; then
    HERDR_SERVICE_BLOCK_REASON="$LAUNCH_AGENT_LABEL is loaded, and automatic readiness repair never boots out a loaded launch agent"
    return 0
  fi
  return 1
}

herdr_blocked_action() {
  if [ "$AUTOMATIC" -eq 1 ]; then
    printf '%s' "an operator runs 'bin/fm-on.sh <route> fm-remote-doctor.sh --fix', which refuses another code root's service and one with live panes"
  else
    printf '%s' "resolve ownership or wait until session $HERDR_SESSION_NAME has no panes, then rerun this command with --fix"
  fi
}

# Birth of the process serving the session, as the guard classifies it:
# prints "<birth> <pid>" (launchd, worker, ssh, or unknown), "unproven" when
# no herdr process can be shown to hold the socket, or "nolsof" when lsof does
# not resolve. bin/fm-remote-herdr-owner-lib.sh owns the markers.
herdr_server_birth() {
  local socket owner rc birth
  socket=$(herdr_server_status_json | jq -r '.server.socket // empty' 2>/dev/null) || socket=
  owner=$(fm_remote_herdr_socket_owner "$socket"); rc=$?
  if [ "$rc" -eq 2 ]; then
    printf 'nolsof\n'
    return 0
  fi
  if [ -z "$owner" ]; then
    printf 'unproven\n'
    return 0
  fi
  birth=$(fm_remote_herdr_owner_birth "$owner")
  printf '%s %s\n' "$birth" "$owner"
}

# On darwin the session is ready only when its server was born in the Aqua
# login session; elsewhere any running server is.
herdr_server_aqua_owned() {
  local birth
  herdr_server_running || return 1
  [ "$PLATFORM" = darwin ] || return 0
  birth=$(herdr_server_birth)
  fm_remote_herdr_birth_is_aqua "${birth%% *}"
}

launch_agent_is_aqua() {
  local stripped
  [ -f "$LAUNCH_AGENT_PLIST" ] && [ ! -L "$LAUNCH_AGENT_PLIST" ] || return 1
  stripped=$(tr -d ' \t\r\n' < "$LAUNCH_AGENT_PLIST" 2>/dev/null) || return 1
  case "$stripped" in
    *'<key>LimitLoadToSessionType</key><string>Aqua</string>'*) return 0 ;;
  esac
  return 1
}

launch_agent_shell_quote() { # <value>
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

launch_agent_xml_escape() { # <value>
  printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
}

# Directory Services UserShell is the account's real login shell on darwin
# (bash, fish, zsh, ...). Fall back without failing the render: $SHELL, then
# /bin/sh. Separate -l and -c so fish accepts the flags.
resolve_launch_agent_shell() {
  local user raw shell
  if [ -n "${FM_LAUNCH_AGENT_SHELL:-}" ] && [ -x "$FM_LAUNCH_AGENT_SHELL" ]; then
    printf '%s' "$FM_LAUNCH_AGENT_SHELL"
    return 0
  fi
  user=$(id -un 2>/dev/null || true)
  if [ -n "$user" ] && command -v dscl >/dev/null 2>&1 && command -v perl >/dev/null 2>&1; then
    raw=$(perl -e '$SIG{ALRM} = sub { exit 124 }; alarm 2; exec @ARGV' \
      dscl . -read "/Users/$user" UserShell 2>/dev/null || true)
    shell=$(printf '%s\n' "$raw" | awk '
      /^UserShell:[[:space:]]+/ {
        sub(/^UserShell:[[:space:]]+/, "")
        if (length) { print; exit }
      }
    ')
    if [ -n "$shell" ] && [ -x "$shell" ]; then
      printf '%s' "$shell"
      return 0
    fi
  fi
  if [ -n "${SHELL:-}" ] && [ -x "$SHELL" ]; then
    printf '%s' "$SHELL"
    return 0
  fi
  printf '%s' /bin/sh
}

# Login-shell command that execs the Firstmate-owned guard, which in turn execs
# the resolved herdr so launchd keeps one foreground process in the Aqua
# session, or exits 0 when an Aqua-born server already owns the session.
# KeepAlive={SuccessfulExit=false} is load-bearing for that exit: an
# unconditional KeepAlive would respawn the job every throttle interval
# forever while a foreign server holds the socket, exactly the loop this guard
# replaces, and would never let the guard's "nothing to do" verdict rest.
launch_agent_guard_path() {
  printf '%s/bin/fm-remote-herdr-guard.sh' "$FM_ROOT"
}

launch_agent_exec_command() { # <resolved-herdr-path>
  printf 'exec %s %s %s' \
    "$(launch_agent_shell_quote "$(launch_agent_guard_path)")" \
    "$(launch_agent_shell_quote "$1")" \
    "$(launch_agent_shell_quote "$HERDR_SESSION_NAME")"
}

render_launch_agent() { # <resolved-herdr-path> <resolved-login-shell>
  local herdr_bin=$1 shell=$2 exec_cmd shell_xml
  shell_xml=$(launch_agent_xml_escape "$shell")
  exec_cmd=$(launch_agent_exec_command "$herdr_bin")
  cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LAUNCH_AGENT_LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$shell_xml</string>
		<string>-l</string>
		<string>-c</string>
		<string>$exec_cmd</string>
	</array>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>StandardOutPath</key>
	<string>$LAUNCH_AGENT_LOG</string>
	<key>StandardErrorPath</key>
	<string>$LAUNCH_AGENT_LOG</string>
</dict>
</plist>
XML
}

launch_agent_contract_matches() { # <resolved-login-shell>
  local shell=$1 herdr_bin actual expected
  [ -f "$LAUNCH_AGENT_PLIST" ] && [ ! -L "$LAUNCH_AGENT_PLIST" ] || return 1
  herdr_bin=$(command -v herdr 2>/dev/null) || return 1
  actual=$(tr -d ' \t\r\n' < "$LAUNCH_AGENT_PLIST" 2>/dev/null) || return 1
  expected=$(render_launch_agent "$herdr_bin" "$shell" | tr -d ' \t\r\n') || return 1
  [ "$actual" = "$expected" ]
}

launch_agent_loaded_contract_matches() { # <resolved-login-shell>
  local shell=$1 loaded herdr_bin exec_compact shell_compact plist_compact log_compact args
  herdr_bin=$(command -v herdr 2>/dev/null) || return 1
  loaded=$(launchctl print "gui/$UID_NUM/$LAUNCH_AGENT_LABEL" 2>/dev/null) || return 1
  loaded=$(printf '%s' "$loaded" | tr -d ' \t\r\n') || return 1
  exec_compact=$(launch_agent_exec_command "$herdr_bin" | tr -d ' \t\r\n') || return 1
  shell_compact=$(printf '%s' "$shell" | tr -d ' \t\r\n') || return 1
  plist_compact=$(printf '%s' "$LAUNCH_AGENT_PLIST" | tr -d ' \t\r\n') || return 1
  log_compact=$(printf '%s' "$LAUNCH_AGENT_LOG" | tr -d ' \t\r\n') || return 1
  args="arguments={${shell_compact}-l-c${exec_compact}}"
  [[ "$loaded" == *"path=$plist_compact"* ]] || return 1
  [[ "$loaded" == *"program=$shell_compact"* ]] || return 1
  [[ "$loaded" == *"$args"* ]] || return 1
  [[ "$loaded" == *"stdoutpath=$log_compact"* ]] || return 1
  [[ "$loaded" == *"stderrpath=$log_compact"* ]] || return 1
  # launchd renders KeepAlive={SuccessfulExit=false} as a successful-exit
  # semaphore rather than a keepalive property.
  [[ "$loaded" == *'successfulexit=>0'* ]] || return 1
  [[ "$loaded" == *'properties=runatload'* ]] || return 1
}

# --- remote job and tool checks ---------------------------------------------

remote_job_existing_state() {
  local root
  root=${FM_REMOTE_JOB_STATE_ROOT:-${HOME:-}/.firstmate/remote-job}
  root=$(fm_remote_job_canonical_existing_dir "$root") || return 1
  fm_remote_job_canonical_existing_dir "$root/jobs" >/dev/null || return 1
  # shellcheck disable=SC2034 # The sourceable worker helpers consume the validated state root.
  FM_REMOTE_JOB_STATE=$root
}

remote_job_probe_ok() {
  local ready mtime now
  [ "${FM_REMOTE_JOB_ACTIVE:-}" = 1 ] && return 0
  remote_job_existing_state || return 1
  ready="$FM_REMOTE_JOB_STATE/worker.ready"
  [ -f "$ready" ] && [ ! -L "$ready" ] || return 1
  mtime=$(fm_remote_job_path_mtime "$ready" 2>/dev/null || true)
  case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
  now=$(date +%s)
  [ $((now - mtime)) -le 10 ]
}

remote_job_identity_ok() {
  [ "${FM_REMOTE_JOB_ACTIVE:-}" = 1 ] && return 0
  remote_job_probe_ok || return 1
  fm_remote_job_worker_identity_matches "$FM_ROOT" "${HOME:-}"
}

check_remote_job_worker() {
  local worker
  worker="$FM_ROOT/bin/fm-remote-job-worker.sh"
  if [ ! -f "$worker" ] || [ -L "$worker" ] || [ ! -x "$worker" ]; then
    record remote-job-worker "human: the configured Firstmate code root has no safe remote job worker" \
      "update the remote Firstmate checkout, then rerun this command with --fix"
    record remote-job-worker-loaded "skip: no worker executable is available"
    record remote-job-probe "skip: no worker executable is available"
    return 0
  fi
  if [ "$PLATFORM" = darwin ]; then
    fm_remote_job_launchagent_paths "${HOME:-}"
    if fm_remote_job_launchagent_contract_matches "$FM_ROOT" "${HOME:-}"; then
      record remote-job-worker "ok: $FM_REMOTE_JOB_LAUNCH_AGENT_PLIST matches the Firstmate-owned Aqua worker contract"
    else
      record remote-job-worker "fixable: $FM_REMOTE_JOB_LAUNCH_AGENT_PLIST does not match the Firstmate-owned Aqua worker contract" \
        "rerun this command with --fix to write dev.firstmate.remote-job"
    fi
    if [ -z "$UID_NUM" ] || ! command -v launchctl >/dev/null 2>&1; then
      record remote-job-worker-loaded "human: the remote job worker cannot be inspected without launchctl and an account uid" \
        "restore launchctl and a readable account uid, then rerun this command"
    elif fm_remote_job_launchagent_loaded "$FM_ROOT" "${HOME:-}" "$UID_NUM"; then
      record remote-job-worker-loaded "ok: $FM_REMOTE_JOB_LABEL is loaded in gui/$UID_NUM"
    elif check_is_ok gui-session; then
      record remote-job-worker-loaded "fixable: $FM_REMOTE_JOB_LABEL is not loaded in gui/$UID_NUM" \
        "rerun this command with --fix to bootstrap the worker"
    else
      record remote-job-worker-loaded "human: $FM_REMOTE_JOB_LABEL cannot be loaded because gui/$UID_NUM has no login session" \
        "close the login-session gap first; SSH cannot create an Aqua session"
    fi
  else
    local pid
    pid=$(cat "${FM_REMOTE_JOB_STATE_ROOT:-${HOME:-}/.firstmate/remote-job}/worker.pid" 2>/dev/null || true)
    if [ "${FM_REMOTE_JOB_ACTIVE:-}" = 1 ] ||
      { remote_job_existing_state && case "$pid" in ''|*[!0-9]*) false ;; *) kill -0 "$pid" 2>/dev/null ;; esac; }; then
      record remote-job-worker "ok: the Linux remote job worker is running"
      record remote-job-worker-loaded "skip: Aqua launch agents do not apply on $PLATFORM"
    else
      record remote-job-worker "fixable: the Linux remote job worker is not running" \
        "rerun this command with --fix to start it"
      record remote-job-worker-loaded "skip: Aqua launch agents do not apply on $PLATFORM"
    fi
  fi
  if ! remote_job_probe_ok; then
    record remote-job-probe "fixable: the remote job worker has not reported a fresh probe" \
      "rerun this command with --fix to restart the worker, then rerun through fm-on.sh"
  elif ! remote_job_identity_ok; then
    set_check remote-job-worker "fixable: the running remote job worker does not match the current Firstmate code" \
      "rerun this command with --fix to reload the current worker"
    record remote-job-probe "fixable: the remote job worker identity is stale, so its runtime cannot be probed" \
      "rerun this command with --fix to reload the current worker"
  else
    record remote-job-probe "ok: the remote job worker published a fresh heartbeat"
  fi
}

# herdr-core resolves exactly as the hc adapter resolves it at launch: FM_HC_BIN,
# then herdr-core, then its hc alias.
hc_bin_path() {
  (
    # The subshell deliberately isolates fm-backend.sh's FM_ROOT/FM_HOME
    # assignments from this report; ShellCheck lints that module as its own
    # root, so it is not followed here.
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-backend.sh" >/dev/null 2>&1 || exit 1
    fm_backend_source hc >/dev/null 2>&1 || exit 1
    fm_backend_hc_bin
  )
}

required_tool_path() { # <tool>
  local resolved
  case "$1" in
    herdr-core) resolved=$(hc_bin_path) || return 1 ;;
    *) resolved=$(command -v "$1" 2>/dev/null) || return 1 ;;
  esac
  [ -n "$resolved" ] && [ -x "$resolved" ] || return 1
  printf '%s\n' "$resolved"
}

report_required_tools() {
  local tool resolved harness
  MISSING=()
  for tool in "${REQUIRED_TOOLS[@]}"; do
    if resolved=$(required_tool_path "$tool"); then
      if [ "$tool" = tasks-axi ] && ! fm_tasks_axi_compatible; then
        printf 'required tasks-axi=OUTDATED (incompatible)\n'
        MISSING+=(tasks-axi)
      else
        printf 'required %s=%s\n' "$tool" "$resolved"
      fi
    else
      printf 'required %s=MISSING\n' "$tool"
      MISSING+=("$tool")
    fi
  done
  for harness in "${HARNESS_TOOLS[@]}"; do
    resolved=$(command -v "$harness" 2>/dev/null || true)
    if [ -n "$resolved" ] && [ -x "$resolved" ]; then
      printf 'required harness=%s:%s\n' "$harness" "$resolved"
      return 0
    fi
  done
  printf 'required harness=MISSING\n'
  MISSING+=(harness)
}

report_required_tools_from_worker() {
  local job_id probe_stdout probe_stderr probe_exit line fact name value
  local expected=$((${#REQUIRED_TOOLS[@]} + 1)) count=0 valid=1 seen=' '
  # The probe recomputes the same backend selection in the worker's own PATH:
  # an explicit selection is passed through, while `none` stays unflagged so the
  # probe reports `backend=MISSING` rather than resolving differently.
  local -a probe_args=(--worker-tool-probe)
  case "$DOCTOR_BACKEND" in
    herdr | rex | hc) probe_args+=(--backend "$DOCTOR_BACKEND") ;;
  esac
  if ! job_id=$(fm_remote_job_stage "${HOME:-}" "$FM_ROOT" "${FM_HOME:-}" \
    fm-remote-doctor.sh "${probe_args[@]}" </dev/null); then
    set_check remote-job-probe "fixable: the remote job worker could not accept the required-tool probe" \
      "rerun this command with --fix to restart the worker"
    report_required_tools
    return 0
  fi
  if ! fm_remote_job_wait "${HOME:-}" "$job_id"; then
    fm_remote_job_reap "${HOME:-}" "$job_id" 2>/dev/null || true
    set_check remote-job-probe "fixable: the remote job worker did not complete the required-tool probe" \
      "rerun this command with --fix to restart the worker"
    report_required_tools
    return 0
  fi
  probe_stdout=$FM_REMOTE_JOB_STDOUT
  probe_stderr=$FM_REMOTE_JOB_STDERR
  probe_exit=$FM_REMOTE_JOB_EXIT
  MISSING=()
  while IFS= read -r line; do
    case "$line" in required\ *=*) ;; *) valid=0; continue ;; esac
    fact=${line#required }
    name=${fact%%=*}
    value=${fact#*=}
    case "$name" in git | jq | herdr | rex | herdr-core | node | backend | tasks-axi | treehouse | harness) ;; *) valid=0; continue ;; esac
    case "$seen" in *" $name "*) valid=0; continue ;; esac
    seen="$seen$name "
    count=$((count + 1))
    case "$value" in MISSING*|OUTDATED*) MISSING+=("$name") ;; '') valid=0 ;; esac
  done < "$probe_stdout"
  [ "$count" -eq "$expected" ] || valid=0
  [ ! -s "$probe_stderr" ] || valid=0
  case "$probe_exit:${#MISSING[@]}" in 0:0|1:[1-9]*) ;; *) valid=0 ;; esac
  if [ "$valid" -eq 1 ]; then
    cat "$probe_stdout"
    set_check remote-job-probe "ok: the remote job worker completed the required-tool probe"
  else
    set_check remote-job-probe "fixable: the remote job worker returned an invalid required-tool probe result" \
      "rerun this command with --fix to restart the worker"
    report_required_tools
  fi
  fm_remote_job_reap "${HOME:-}" "$job_id" 2>/dev/null || true
}

wrapper_is_firstmate_owned() { # <path>
  local path=$1 first second
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  IFS= read -r first < "$path" || return 1
  IFS= read -r second < <(tail -n +2 "$path") || return 1
  [ "$first" = '#!/usr/bin/env bash' ] && [ "$second" = '# Firstmate remote tool wrapper v1' ]
}

repair_tool_wrapper() { # <tool>
  local tool=$1 target wrapper tmp
  required_tool_path "$tool" >/dev/null && return 0
  target=$(fm_remote_job_manager_tool "${HOME:-}" "$tool" 2>/dev/null || true)
  if [ -z "$target" ] && [ "$tool" = herdr-core ]; then
    target=$(fm_remote_job_manager_tool "${HOME:-}" hc 2>/dev/null || true)
  fi
  [ -n "$target" ] || return 1
  wrapper="${HOME:-}/.local/bin/$tool"
  if [ -e "$wrapper" ] || [ -L "$wrapper" ]; then
    if ! wrapper_is_firstmate_owned "$wrapper"; then
      fix_report "required-$tool" failed "$wrapper exists and is not Firstmate-owned"
      return 1
    fi
  else
    if ! mkdir -p "${HOME:-}/.local/bin" 2>/dev/null || [ -L "${HOME:-}/.local/bin" ]; then
      fix_report "required-$tool" failed "cannot create ${HOME:-}/.local/bin"
      return 1
    fi
  fi
  tmp="${HOME:-}/.local/bin/.$tool.tmp.$$"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' '# Firstmate remote tool wrapper v1'
    printf 'exec %q "$@"\n' "$target"
  } > "$tmp" || { rm -f -- "$tmp"; fix_report "required-$tool" failed "cannot write $wrapper"; return 1; }
  if ! chmod 0700 "$tmp" || ! mv -f -- "$tmp" "$wrapper"; then
    rm -f -- "$tmp"
    fix_report "required-$tool" failed "cannot publish $wrapper"
    return 1
  fi
  fix_report "required-$tool" applied "linked the discoverable version-manager tool at $wrapper"
}

repair_required_wrappers() {
  local tool resolved
  for tool in "${REQUIRED_TOOLS[@]}"; do
    repair_tool_wrapper "$tool" || true
  done
  for tool in "${HARNESS_TOOLS[@]}"; do
    resolved=$(command -v "$tool" 2>/dev/null || true)
    [ -z "$resolved" ] || [ ! -x "$resolved" ] || return 0
  done
  for tool in "${HARNESS_TOOLS[@]}"; do
    fm_remote_job_manager_tool "${HOME:-}" "$tool" >/dev/null 2>&1 || continue
    repair_tool_wrapper "$tool" && return 0
  done
}

fix_remote_job_worker() {
  if fm_remote_job_ensure_worker "$FM_ROOT" "${HOME:-}"; then
    [ "$FM_REMOTE_JOB_REPAIRED" -eq 0 ] || fix_report remote-job-worker applied "installed or reloaded $FM_REMOTE_JOB_LABEL"
    return 0
  fi
  fix_report remote-job-worker failed "${FM_REMOTE_JOB_ERROR:-the remote job worker could not start}"
  return 1
}

# --- checks -----------------------------------------------------------------

check_herdr() {
  local resolved selected
  if resolved=$(command -v herdr 2>/dev/null) && [ -x "$resolved" ]; then
    if herdr_adapter_load; then
      fm_backend_herdr_client_select "$HERDR_SESSION_NAME"
      selected=$(fm_backend_herdr_bin)
      if [ "$selected" != herdr ] && [ "$selected" != "$resolved" ]; then
        record herdr "ok: $selected (bypassing $resolved)"
        return 0
      fi
    fi
    record herdr "ok: $resolved"
    return 0
  fi
  record herdr "human: the herdr CLI does not resolve on the remote runtime PATH" \
    "install herdr from https://herdr.dev on that account, or add a ~/.local/bin wrapper for it; the remote second mate's herdr backend needs this CLI"
}

# Reported only when no supported backend CLI resolves at all: one session-
# provider gap rather than one gap per missing CLI.
check_backend() {
  record backend "human: neither the herdr nor the rex CLI resolves on the remote runtime PATH" \
    "install herdr from https://herdr.dev or Rex on that account, or add a ~/.local/bin wrapper for one; a remote second mate needs one session-provider backend"
}

# Rex server calls below read through a resolved rex CLI that can never
# autostart: the doctor's job is the existing server's state, and a lazy
# autostart would silently satisfy the persistent-server check with an
# exit-empty server.
rex_bin() {
  command -v rex 2>/dev/null
}

rex_server_status_json() {
  local rex
  rex=$(rex_bin) || return 1
  "$rex" --autostart=false api call server.status 2>/dev/null
}

rex_whoami_json() {
  local rex
  rex=$(rex_bin) || return 1
  "$rex" --autostart=false whoami --json 2>/dev/null
}

check_rex() {
  local rex raw client_api
  if ! rex=$(rex_bin) || [ ! -x "$rex" ]; then
    record rex "human: the rex CLI does not resolve on the remote runtime PATH" \
      "install Rex on that account, or add a ~/.local/bin wrapper for it; the remote second mate's rex backend needs this CLI"
    return 0
  fi
  raw=$("$rex" version 2>/dev/null || true)
  client_api=$(printf '%s\n' "$raw" | sed -n 's/^api: revision \([0-9][0-9]*\).*/\1/p' | head -1)
  case "$client_api" in
    '' | *[!0-9]*)
      record rex "human: the rex CLI at $rex reports no parsable API revision; Firstmate refuses an unverified build" \
        "install a Rex build whose 'rex version' reports 'api: revision N' with N >= $REX_MIN_API, then rerun this command"
      ;;
    *)
      if [ "$client_api" -lt "$REX_MIN_API" ]; then
        record rex "human: the rex CLI at $rex speaks API revision $client_api, older than the verified minimum $REX_MIN_API" \
          "update Rex on that account, then rerun this command"
      else
        record rex "ok: $rex (API revision $client_api)"
      fi
      ;;
  esac
}

check_rex_server() {
  local status whoami endpoint exit_empty server_api
  if ! rex_bin >/dev/null || ! command -v jq >/dev/null 2>&1; then
    record rex-server "human: rex server status cannot be read without both rex and jq on the runtime PATH" \
      "install the missing tool reported above, then rerun this command"
    return 0
  fi
  if ! status=$(rex_server_status_json); then
    record rex-server "fixable: no rex server answers on this account's personal socket" \
      "rerun this command with --fix to start a persistent rex server"
    return 0
  fi
  server_api=$(printf '%s' "$status" | jq -r '.api_revision // empty' 2>/dev/null)
  case "$server_api" in
    '' | *[!0-9]*)
      record rex-server "human: the running rex server reports no parsable API revision; Firstmate refuses an unverified build" \
        "update Rex on that account, then rerun this command"
      return 0
      ;;
  esac
  if [ "$server_api" -lt "$REX_MIN_API" ]; then
    record rex-server "human: the running rex server speaks API revision $server_api, older than the verified minimum $REX_MIN_API" \
      "update Rex on that account, then rerun this command"
    return 0
  fi
  if ! whoami=$(rex_whoami_json); then
    record rex-server "human: the rex server's settings could not be read" \
      "run 'rex whoami --json' on that account and report the failure"
    return 0
  fi
  endpoint=$(printf '%s' "$whoami" | jq -r '.endpoint // empty' 2>/dev/null) || endpoint=
  case "$endpoint" in
    unix://*) ;;
    '')
      record rex-server "human: the rex server's endpoint could not be read" \
        "run 'rex whoami --json' on that account and report the failure"
      return 0
      ;;
    *)
      record rex-server "human: the rex server endpoint '$endpoint' is not a local unix socket; remote second mates stay on the account's personal unix:// server" \
        "reconfigure that account's rex to serve the default unix:// endpoint, then rerun this command"
      return 0
      ;;
  esac
  exit_empty=$(printf '%s' "$whoami" | jq -r '.exit_empty | select(type == "boolean")' 2>/dev/null) || exit_empty=
  if [ "$exit_empty" = true ]; then
    record rex-server "human: the rex server at $endpoint exits when empty, so a second mate's session would not survive an idle stretch" \
      "at a time when nothing runs on that account's rex server, run 'rex server stop' and then 'rex server start' there to bring it back as a persistent server, then rerun this command; Firstmate never stops an answering server, because that ends every process in its sessions"
    return 0
  fi
  if [ "$exit_empty" != false ]; then
    record rex-server "human: the rex server at $endpoint reports no explicit boolean exit_empty=false; persistence is unproven" \
      "run 'rex whoami --json' on that account and resolve the missing or malformed exit_empty setting, then rerun this command"
    return 0
  fi
  record rex-server "ok: persistent rex server on $endpoint (API revision $server_api)"
}

# herdr-core checks run in a subshell that sources the hc adapter, so the
# version floor, protocol generation, and socket resolution each keep their one
# owner (bin/backends/hc.sh and bin/fm-backend.sh) and a failure there can never
# end this report. The runtime pin and the session come from
# bin/fm-remote-hc-lib.sh, the same owner the control plane launches through.
hc_adapter_run() { # <command> [args...]
  (
    # shellcheck source=bin/fm-remote-hc-lib.sh
    . "$SCRIPT_DIR/fm-remote-hc-lib.sh" || exit 1
    fm_remote_hc_runtime_env
    HC_SESSION=$(fm_remote_hc_session) || exit 1
    export HC_SESSION
    # Isolated like hc_bin_path: the report's own FM_ROOT/FM_HOME stay unchanged.
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-backend.sh" >/dev/null 2>&1 || exit 1
    fm_backend_source hc >/dev/null 2>&1 || exit 1
    "$@"
  )
}

check_hc() {
  local err bin
  if err=$(hc_adapter_run fm_backend_hc_version_check 2>&1); then
    bin=$(hc_adapter_run fm_backend_hc_bin)
    record hc "ok: $bin ($("$bin" --version 2>/dev/null))"
    return 0
  fi
  record hc "human: ${err#error: }" \
    "install or update Herdr Core on that account (bin/fm-install-hc.sh, or connect the machine from Herdr.app), then rerun this command"
}

# The core is read only through a socket proven live first: hc starts a fresh,
# empty core on contact with a dead socket, which would satisfy this check with
# a core the app never shows.
check_hc_server() {
  local session sock status keeps
  if ! session=$(hc_adapter_run printenv HC_SESSION 2>/dev/null) \
    || ! sock=$(hc_adapter_run fm_backend_detect_hc_core_sock 2>/dev/null); then
    record hc-server "human: the herdr-core session or socket for remote second mates could not be resolved" \
      "check FM_REMOTE_HC_SESSION and that herdr-core, jq, and node resolve on that account, then rerun this command"
    return 0
  fi
  # The liveness probe runs on node, so without it a running core is
  # indistinguishable from none; the missing tool is reported as required.
  if ! required_tool_path node >/dev/null; then
    record hc-server "skip: cannot prove a herdr-core core answers for session $session at $sock because node does not resolve; install node where it resolves on this PATH, then rerun this command"
    return 0
  fi
  if ! hc_adapter_run fm_backend_unix_sock_live "$sock" >/dev/null 2>&1; then
    record hc-server "human: no herdr-core core answers for session $session at $sock" \
      "connect this machine from Herdr.app or start its user service, then rerun this command; Firstmate never starts a core, because one started from this session is not the core the app shows"
    return 0
  fi
  if ! status=$(hc_adapter_run fm_backend_hc_cli "$session" server status --json 2>/dev/null) \
    || ! keeps=$(printf '%s' "$status" | jq -r 'if (.keeps_running_after_logout | type) == "boolean" then .keeps_running_after_logout else "unknown" end' 2>/dev/null); then
    record hc-server "human: the herdr-core core for session $session did not report its status" \
      "run 'hc server status --json' on that account and report the failure"
    return 0
  fi
  case "$keeps" in
    true) ;;
    false)
      record hc-server "human: the herdr-core core for session $session stops at logout, so a second mate's terminal would not survive the SSH session that started it" \
        "enable lingering for that account (loginctl enable-linger on Linux) or keep a login session open, then rerun this command; Firstmate never restarts a running core, because that ends every terminal in it"
      return 0
      ;;
    *)
      # herdr-core on macOS reports keeps_running_after_logout as null, so no
      # update closes this gap there.
      if [ "$PLATFORM" = darwin ]; then
        record hc-server "human: remote hc second mates need a Linux host, because herdr-core on macOS does not report a core that survives logout (session $session reports no boolean keeps_running_after_logout)" \
          "run this remote second mate on a Linux host, or on the herdr or rex backend on this macOS host"
        return 0
      fi
      record hc-server "human: the herdr-core core for session $session reports no explicit boolean keeps_running_after_logout; persistence is unproven" \
        "update Herdr Core on that account, then rerun this command"
      return 0
      ;;
  esac
  if ! hc_adapter_run fm_backend_hc_container_ensure >/dev/null 2>&1; then
    record hc-server "human: the herdr-core core for session $session does not speak the protocol generation this adapter requires" \
      "update Herdr Core on that account, then rerun this command"
    return 0
  fi
  record hc-server "ok: herdr-core core for session $session at $sock keeps running after logout"
}

# A persistent rex server is `rex server start`, detached from every SSH
# session. This repair runs only when no server answers; an answering server is
# never stopped or restarted here, because stopping it ends every process in
# its sessions and restoring them brings back shells, not that work.
start_rex_server() {
  local rex
  rex=$(rex_bin) || {
    fix_report rex-server failed "rex does not resolve, so no server was started"
    return 1
  }
  if "$rex" server start >/dev/null 2>&1; then
    fix_report rex-server applied "started a persistent rex server"
    return 0
  fi
  fix_report rex-server failed "a persistent rex server did not come up"
  return 1
}

check_gui_session() {
  if [ "$PLATFORM" != darwin ]; then
    record gui-session "skip: no Aqua login session applies on $PLATFORM"
    return 0
  fi
  if [ -z "$UID_NUM" ]; then
    record gui-session "human: the account uid could not be read, so its login session cannot be inspected" \
      "run 'id -u' on that account and report the failure; Firstmate cannot address gui/<uid> without it"
    return 0
  fi
  if ! command -v launchctl >/dev/null 2>&1; then
    record gui-session "human: launchctl does not resolve, so the login session cannot be inspected" \
      "restore /bin/launchctl on that macOS account; without it no launch agent can be inspected or loaded"
    return 0
  fi
  if launchctl print "gui/$UID_NUM" >/dev/null 2>&1; then
    record gui-session "ok: gui/$UID_NUM"
    return 0
  fi
  record gui-session "human: no Aqua login session exists for uid $UID_NUM" \
    "log that account in once at the console, and enable automatic login in System Settings > Users & Groups if the machine runs headless; SSH cannot create a GUI session, and Firstmate never writes an auto-login password or changes FileVault"
}

check_launch_agent() { # <resolved-login-shell>
  local shell=$1
  if [ "$PLATFORM" != darwin ]; then
    record launchagent "skip: launch agents apply only on darwin"
    record launchagent-scope "skip: launch agents apply only on darwin"
    record launchagent-loaded "skip: launch agents apply only on darwin"
    return 0
  fi
  if [ -f "$LAUNCH_AGENT_PLIST" ] && [ ! -L "$LAUNCH_AGENT_PLIST" ]; then
    if launch_agent_contract_matches "$shell"; then
      record launchagent "ok: $LAUNCH_AGENT_PLIST matches the Firstmate-owned contract"
    elif launch_agent_replace_blocked; then
      record launchagent "human: cannot repair $LAUNCH_AGENT_PLIST because $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})" \
        "$(herdr_blocked_action)"
    else
      record launchagent "fixable: $LAUNCH_AGENT_PLIST does not match the current Firstmate-owned contract" \
        "rerun this command with --fix to rewrite its label, program arguments, session scope, restart policy, and log paths"
    fi
    if launch_agent_is_aqua; then
      record launchagent-scope "ok: LimitLoadToSessionType=Aqua"
    elif launch_agent_replace_blocked; then
      record launchagent-scope "human: cannot repair the session scope because $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})" \
        "$(herdr_blocked_action)"
    else
      record launchagent-scope "fixable: $LAUNCH_AGENT_PLIST is not scoped to the Aqua login session" \
        "rerun this command with --fix to rewrite it with LimitLoadToSessionType=Aqua"
    fi
  elif launch_agent_replace_blocked; then
    record launchagent "human: no launch agent at $LAUNCH_AGENT_PLIST; cannot claim or reload session $HERDR_SESSION_NAME because $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})" \
      "$(herdr_blocked_action)"
    record launchagent-scope "skip: no launch agent is installed yet"
  else
    record launchagent "fixable: no Firstmate herdr launch agent at $LAUNCH_AGENT_PLIST" \
      "rerun this command with --fix to install it"
    record launchagent-scope "skip: no launch agent is installed yet"
  fi
  check_launch_agent_loaded "$shell"
}

check_launch_agent_loaded() { # <resolved-login-shell>
  local shell=$1
  if [ -z "$UID_NUM" ] || ! command -v launchctl >/dev/null 2>&1; then
    record launchagent-loaded "human: the launch agent domain gui/<uid> cannot be inspected on this account" \
      "restore launchctl and a readable account uid, then rerun this command"
    return 0
  fi
  if launchctl print "gui/$UID_NUM/$LAUNCH_AGENT_LABEL" >/dev/null 2>&1; then
    if launch_agent_loaded_contract_matches "$shell"; then
      record launchagent-loaded "ok: gui/$UID_NUM/$LAUNCH_AGENT_LABEL matches the effective contract"
    elif launch_agent_replace_blocked; then
      record launchagent-loaded "human: cannot reload gui/$UID_NUM/$LAUNCH_AGENT_LABEL because $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})" \
        "$(herdr_blocked_action)"
    else
      record launchagent-loaded "fixable: gui/$UID_NUM/$LAUNCH_AGENT_LABEL does not match the effective Firstmate-owned contract" \
        "rerun this command with --fix to replace the loaded job with the current launch-agent contract"
    fi
    return 0
  fi
  if check_is_ok gui-session; then
    if herdr_service_mutation_blocked; then
      record launchagent-loaded "human: cannot load $LAUNCH_AGENT_LABEL because $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})" \
        "$(herdr_blocked_action)"
    else
      record launchagent-loaded "fixable: $LAUNCH_AGENT_LABEL is not loaded into gui/$UID_NUM" \
        "rerun this command with --fix to bootstrap and start it"
    fi
    return 0
  fi
  record launchagent-loaded "human: $LAUNCH_AGENT_LABEL cannot be loaded because gui/$UID_NUM has no login session" \
    "close the login-session gap first; a launch agent can only be bootstrapped into an existing GUI session"
}

# `herdr machine add` refuses to save a host whose server reports
# capabilities.detached_server_daemon false, which herdr derives once, at server
# start, from whether the server leads its own session. Second-mate readiness
# never needs a saved machine, so this is a note rather than a gap. Its only
# repair keeps every pane: a live handoff, whose replacement herdr starts as a
# session leader, held behind the replacement marker that
# fm_backend_herdr_server_ensure honors; never a stop. On darwin the Aqua launch
# agent's job owns the server, and launchd keeps its jobs in launchd's own
# session, so no Firstmate repair applies there.
check_herdr_detached() {
  local status detached socket marker quoted_marker
  status=$(herdr_server_status_json) || return 0
  detached=$(printf '%s' "$status" | jq -r '.server.capabilities.detached_server_daemon | if type == "boolean" then tostring else empty end' 2>/dev/null) || return 0
  [ "$detached" = false ] || return 0
  if [ "$PLATFORM" = darwin ]; then
    record herdr-detached "note: session $HERDR_SESSION_NAME's server does not lead its own session (detached_server_daemon=false), so herdr machine add refuses this host as a saved SSH machine; second-mate readiness is unaffected" \
      "none for second mates; launchd keeps the Aqua launch agent's server in its own session, and a live handoff would move the server out of that job, so Firstmate offers no repair here"
    return 0
  fi
  socket=$(printf '%s' "$status" | jq -r '.server.socket // empty' 2>/dev/null) || socket=
  if [ -n "$socket" ]; then
    marker="$(dirname "$socket")/$FM_BACKEND_HERDR_SERVER_REPLACING_MARKER"
  else
    marker="<session directory>/$FM_BACKEND_HERDR_SERVER_REPLACING_MARKER"
  fi
  quoted_marker=$(launch_agent_shell_quote "$marker")
  record herdr-detached "note: session $HERDR_SESSION_NAME's server does not lead its own session (detached_server_daemon=false), so herdr machine add refuses this host as a saved SSH machine; second-mate readiness is unaffected" \
    "only to save this host in herdr, replace the server by live handoff, which keeps every pane but briefly interrupts herdr clients and is experimental in herdr, never by a stop, creating the replacement marker exclusively so a replacement already in progress is refused and only this command's own marker is removed: (set -C; : > $quoted_marker) && { herdr --session $HERDR_SESSION_NAME server live-handoff; rm -f $quoted_marker; }"
}

check_herdr_server() {
  if ! herdr_cli_available; then
    record herdr-server "human: herdr server status cannot be read without both herdr and jq on the runtime PATH" \
      "install the missing tool reported above, then rerun this command"
    return 0
  fi
  if herdr_server_running; then
    check_herdr_detached
    if [ -z "$HERDR_OWNER_ROOT" ]; then
      record herdr-server "human: session $HERDR_SESSION_NAME is running but its Firstmate code-root owner cannot be proven; leaving the legacy service untouched" \
        "identify the code root that owns this Herdr service before attempting a repair"
      return 0
    fi
    # A legacy service is adopted only when its launch-agent guard proves this
    # code root owns it, and adoption is its own metadata-only gap so it never
    # queues a reload or restart of the running server.
    if [ ! -e "$HERDR_OWNER_FILE" ] && [ ! -L "$HERDR_OWNER_FILE" ] && [ "$HERDR_OWNER_ROOT" = "$FM_ROOT" ]; then
      record herdr-owner "fixable: session $HERDR_SESSION_NAME is proven to belong to $FM_ROOT but still needs its durable owner record" \
        "rerun this command with --fix to record ownership without restarting the server"
    fi
    if [ "$PLATFORM" != darwin ]; then
      record herdr-server "ok: session $HERDR_SESSION_NAME is running"
      return 0
    fi
    local birth
    birth=$(herdr_server_birth)
    case "$birth" in
      launchd\ *|worker\ *)
        record herdr-server "ok: session $HERDR_SESSION_NAME is running in the Aqua login session (pid ${birth#* }, ${birth%% *})"
        ;;
      nolsof)
        record herdr-server "human: session $HERDR_SESSION_NAME is running but lsof does not resolve, so its server's birth cannot be proven" \
          "install lsof on that account so the launch agent and this check can tell an Aqua-born server from one started over SSH"
        ;;
      unproven)
        if herdr_service_mutation_blocked; then
          record herdr-server "human: session $HERDR_SESSION_NAME is running but no herdr process can be shown to own its socket, so its birth cannot be proven; takeover is refused because $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})" \
            "$(herdr_blocked_action)"
        else
          record herdr-server "fixable: session $HERDR_SESSION_NAME is running but no herdr process can be shown to own its socket, so its birth cannot be proven" \
            "rerun this command with --fix so the launch agent takes the session over"
        fi
        ;;
      *)
        if herdr_service_mutation_blocked; then
          record herdr-server "human: session $HERDR_SESSION_NAME is served by pid ${birth#* } born outside the Aqua login session (${birth%% *}), so its panes cannot reach the login keychain; takeover is refused because $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})" \
            "$(herdr_blocked_action)"
        else
          record herdr-server "fixable: session $HERDR_SESSION_NAME is served by pid ${birth#* } born outside the Aqua login session (${birth%% *}), so its panes cannot reach the login keychain" \
            "rerun this command with --fix so the launch agent takes the session over"
        fi
        ;;
    esac
    return 0
  fi
  if [ "$PLATFORM" = darwin ] && ! check_is_ok gui-session; then
    record herdr-server "human: the herdr server for session $HERDR_SESSION_NAME is not running and there is no GUI login session to start it in" \
      "close the login-session gap first; a server started over SSH would not belong to an Aqua session"
    return 0
  fi
  record herdr-server "fixable: the herdr server for session $HERDR_SESSION_NAME is not running" \
    "rerun this command with --fix to start it"
}

shared_entrypoint_valid() { # <link-target>
  local target=$1 root
  case "$target" in /*/bin/fm-remote-entrypoint.sh) ;; *) return 1 ;; esac
  root=${target%/bin/fm-remote-entrypoint.sh}
  [ -f "$target" ] && [ ! -L "$target" ] && [ -x "$target" ] \
    && [ -d "$root/bin" ] && [ ! -L "$root/bin" ] \
    && [ -f "$root/AGENTS.md" ] && [ ! -L "$root/AGENTS.md" ]
}

check_entrypoint_link() {
  local want
  if [ -z "${FM_ROOT_OVERRIDE:-}" ]; then
    record entrypoint-link "skip: this run did not come through the fixed remote entrypoint"
    return 0
  fi
  want="$FM_ROOT_OVERRIDE/bin/fm-remote-entrypoint.sh"
  if [ -L "$ENTRYPOINT_LINK" ] && [ "$(readlink "$ENTRYPOINT_LINK")" = "$want" ]; then
    record entrypoint-link "ok: $ENTRYPOINT_LINK"
    return 0
  fi
  # Every call names its code root in the protocol arguments, so another
  # Firstmate checkout's entrypoint serves this root too; keeping it leaves the
  # account's other roots reachable.
  if [ -L "$ENTRYPOINT_LINK" ] && shared_entrypoint_valid "$(readlink "$ENTRYPOINT_LINK")"; then
    record entrypoint-link "ok: $ENTRYPOINT_LINK is the account's shared entrypoint at $(readlink "$ENTRYPOINT_LINK"), which dispatches to this code root"
    return 0
  fi
  if [ -e "$ENTRYPOINT_LINK" ] || [ -L "$ENTRYPOINT_LINK" ]; then
    record entrypoint-link "human: $ENTRYPOINT_LINK exists but is not the symlink to $want" \
      "inspect that path yourself and replace it with 'ln -sfn $want $ENTRYPOINT_LINK' if it is stale; Firstmate never overwrites a file it did not create there"
    return 0
  fi
  record entrypoint-link "fixable: no entrypoint symlink at $ENTRYPOINT_LINK" \
    "rerun this command with --fix to create it"
}

run_checks() { # <resolved-login-shell>
  local shell=$1
  CHECK_NAMES=()
  CHECK_VALUES=()
  CHECK_ACTIONS=()
  case "$DOCTOR_BACKEND" in
    herdr) check_herdr ;;
    rex) check_rex ;;
    hc) check_hc ;;
    *) check_backend ;;
  esac
  check_gui_session
  check_remote_job_worker
  # Backend infrastructure is checked only for the selected backend: herdr
  # needs the Aqua-owned fm-remote server, rex needs a persistent personal rex
  # server, and the no-backend gap has nothing further to prove.
  case "$DOCTOR_BACKEND" in
    herdr)
      check_launch_agent "$shell"
      check_herdr_server
      ;;
    rex) check_rex_server ;;
    hc) check_hc_server ;;
  esac
  check_entrypoint_link
}

# --- repairs ----------------------------------------------------------------

fix_report() { # <check> applied|failed <text>
  printf 'fix %s=%s: %s\n' "$1" "$2" "$3"
}

# The hard link publishes the record only when none exists, so concurrent
# claims of one session elect exactly one owner.
record_herdr_owner() {
  local owner tmp
  [ -n "$FM_ROOT" ] || return 1
  if [ ! -e "$HERDR_OWNER_FILE" ] && [ ! -L "$HERDR_OWNER_FILE" ]; then
    mkdir -p "$HERDR_OWNER_DIR" 2>/dev/null || return 1
    [ -d "$HERDR_OWNER_DIR" ] && [ ! -L "$HERDR_OWNER_DIR" ] || return 1
    tmp="$HERDR_OWNER_FILE.tmp.$$"
    if ! printf '%s\n' "$FM_ROOT" > "$tmp"; then
      rm -f -- "$tmp"
      return 1
    fi
    chmod 0600 "$tmp" 2>/dev/null || true
    ln -- "$tmp" "$HERDR_OWNER_FILE" 2>/dev/null || true
    rm -f -- "$tmp"
  fi
  owner=$(fm_remote_herdr_recorded_owner "$HERDR_OWNER_FILE")
  [ "$owner" = "$FM_ROOT" ] || return 1
  HERDR_OWNER_ROOT=$owner
}

# Only the operator's --fix authorizes the launch-agent guard to take a running
# session over, by naming its pid and process-start identity in this one-shot marker; every other
# start of the guard leaves a running server alone.
herdr_takeover_marker() {
  printf '%s/remote-herdr-takeover-%s\n' "$HERDR_OWNER_DIR" "$HERDR_SESSION_NAME"
}

authorize_guard_takeover() {
  local marker start
  [ "$AUTOMATIC" -eq 0 ] || return 0
  start=$(fm_remote_job_process_start "$$") || return 1
  trap revoke_guard_takeover EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  marker=$(herdr_takeover_marker)
  if ! printf '%s\n%s\n' "$$" "$start" > "$marker.tmp.$$" 2>/dev/null || ! mv -f -- "$marker.tmp.$$" "$marker" 2>/dev/null; then
    rm -f -- "$marker.tmp.$$"
  fi
}

revoke_guard_takeover() {
  [ "$AUTOMATIC" -eq 0 ] || return 0
  rm -f -- "$(herdr_takeover_marker)"
}

write_launch_agent() { # <resolved-login-shell>
  local shell=$1 herdr_bin tmp
  if ! herdr_bin=$(command -v herdr 2>/dev/null); then
    fix_report launchagent failed "herdr does not resolve, so no launch agent was written"
    return 1
  fi
  case "$herdr_bin" in
    *'&'*|*'<'*|*'>'*|*'"'*|*"'"*)
      fix_report launchagent failed "the resolved herdr path contains characters that cannot be embedded in a property list: $herdr_bin"
      return 1
      ;;
  esac
  if ! record_herdr_owner; then
    fix_report launchagent failed "cannot safely record this code root as owner at $HERDR_OWNER_FILE"
    return 1
  fi
  if ! mkdir -p "$LAUNCH_AGENT_DIR" 2>/dev/null; then
    fix_report launchagent failed "cannot create $LAUNCH_AGENT_DIR"
    return 1
  fi
  mkdir -p "$LAUNCH_AGENT_LOG_DIR" 2>/dev/null || true
  tmp="$LAUNCH_AGENT_DIR/.$LAUNCH_AGENT_LABEL.plist.tmp.$$"
  render_launch_agent "$herdr_bin" "$shell" > "$tmp"
  chmod 0644 "$tmp" 2>/dev/null || true
  if ! mv -f -- "$tmp" "$LAUNCH_AGENT_PLIST" 2>/dev/null; then
    rm -f -- "$tmp"
    fix_report launchagent failed "cannot publish $LAUNCH_AGENT_PLIST"
    return 1
  fi
  fix_report launchagent applied "wrote the Aqua-scoped $LAUNCH_AGENT_LABEL launch agent running $(launch_agent_guard_path) for $herdr_bin via $shell -l -c"
}

# Reload rather than plain bootstrap so a rewritten plist replaces a stale
# in-memory copy, and kickstart so the server is running now rather than at the
# next login. Both are safe to repeat. Only the operator's --fix boots out a
# loaded job; an automatic repair only bootstraps one that is not loaded. The
# kickstart never passes -k, because RunAtLoad has already started the freshly
# bootstrapped job and a forced restart would kill a server that may already
# hold a mate's pane.
reload_launch_agent() { # <check-to-report-under>
  local report=$1 out rc=0
  [ -f "$LAUNCH_AGENT_PLIST" ] || {
    fix_report "$report" failed "there is no launch agent to load at $LAUNCH_AGENT_PLIST"
    return 1
  }
  if [ -z "$UID_NUM" ] || ! command -v launchctl >/dev/null 2>&1; then
    fix_report "$report" failed "launchctl or the account uid is unavailable"
    return 1
  fi
  if launch_agent_replace_blocked; then
    fix_report "$report" failed "refusing to reload session $HERDR_SESSION_NAME: $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})"
    return 1
  fi
  if ! record_herdr_owner; then
    fix_report "$report" failed "cannot safely record this code root as owner at $HERDR_OWNER_FILE"
    return 1
  fi
  authorize_guard_takeover
  [ "$AUTOMATIC" -eq 1 ] || launchctl bootout "gui/$UID_NUM/$LAUNCH_AGENT_LABEL" >/dev/null 2>&1 || true
  if ! out=$(launchctl bootstrap "gui/$UID_NUM" "$LAUNCH_AGENT_PLIST" 2>&1); then
    fix_report "$report" failed "launchctl bootstrap gui/$UID_NUM refused: ${out:-no diagnostic}"
    rc=1
  else
    kickstart_launch_agent "$report" "bootstrapped and started $LAUNCH_AGENT_LABEL in gui/$UID_NUM" || rc=1
  fi
  revoke_guard_takeover
  return "$rc"
}

# A loaded job whose contract already matches only needs starting; it is never
# booted out.
start_launch_agent() { # <check-to-report-under>
  local report=$1 rc=0
  if [ -z "$UID_NUM" ] || ! command -v launchctl >/dev/null 2>&1; then
    fix_report "$report" failed "launchctl or the account uid is unavailable"
    return 1
  fi
  if herdr_service_mutation_blocked; then
    fix_report "$report" failed "refusing to start session $HERDR_SESSION_NAME through $LAUNCH_AGENT_LABEL: $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})"
    return 1
  fi
  if ! record_herdr_owner; then
    fix_report "$report" failed "cannot safely record this code root as owner at $HERDR_OWNER_FILE"
    return 1
  fi
  authorize_guard_takeover
  kickstart_launch_agent "$report" "started the loaded $LAUNCH_AGENT_LABEL in gui/$UID_NUM" || rc=1
  revoke_guard_takeover
  return "$rc"
}

kickstart_launch_agent() { # <check-to-report-under> <applied-text>
  local report=$1 out
  if ! out=$(launchctl kickstart "gui/$UID_NUM/$LAUNCH_AGENT_LABEL" 2>&1); then
    fix_report "$report" failed "launchctl kickstart gui/$UID_NUM/$LAUNCH_AGENT_LABEL refused: ${out:-no diagnostic}"
    return 1
  fi
  if ! wait_for_herdr_server; then
    fix_report "$report" failed "the herdr server for session $HERDR_SESSION_NAME did not come up inside the Aqua launch agent within 10s"
    return 1
  fi
  fix_report "$report" applied "$2"
}

wait_for_herdr_server() {
  local i=0
  while [ "$i" -lt 20 ]; do
    herdr_server_aqua_owned && return 0
    i=$((i + 1))
    sleep 0.5
  done
  return 1
}

start_herdr_server() {
  if ! record_herdr_owner; then
    fix_report herdr-server failed "cannot safely record this code root as owner at $HERDR_OWNER_FILE"
    return 1
  fi
  if ! herdr_adapter_load; then
    fix_report herdr-server failed "herdr and jq must both resolve before the server can be started"
    return 1
  fi
  if fm_backend_herdr_server_ensure "$HERDR_SESSION_NAME" >/dev/null 2>&1; then
    fix_report herdr-server applied "started the herdr server for session $HERDR_SESSION_NAME"
    return 0
  fi
  fix_report herdr-server failed "the herdr server for session $HERDR_SESSION_NAME did not come up"
  return 1
}

link_entrypoint() {
  local want="${FM_ROOT_OVERRIDE:-}/bin/fm-remote-entrypoint.sh"
  if ! mkdir -p "$(dirname "$ENTRYPOINT_LINK")" 2>/dev/null; then
    fix_report entrypoint-link failed "cannot create $(dirname "$ENTRYPOINT_LINK")"
    return 1
  fi
  if ! ln -s "$want" "$ENTRYPOINT_LINK" 2>/dev/null; then
    fix_report entrypoint-link failed "cannot create the symlink at $ENTRYPOINT_LINK"
    return 1
  fi
  fix_report entrypoint-link applied "linked $ENTRYPOINT_LINK to $want"
}

apply_fixes() { # <resolved-login-shell>
  local shell=$1 i name value launch_agent_written=0 launch_agent_reloaded=0 remote_job_fixed=0
  repair_required_wrappers
  i=0
  while [ "$i" -lt "${#CHECK_NAMES[@]}" ]; do
    name=${CHECK_NAMES[$i]}
    value=${CHECK_VALUES[$i]}
    i=$((i + 1))
    case "$value" in fixable:*) ;; *) continue ;; esac
    case "$name" in
      remote-job-worker|remote-job-worker-loaded|remote-job-probe)
        [ "$remote_job_fixed" -eq 0 ] || continue
        remote_job_fixed=1
        fix_remote_job_worker || true
        ;;
      launchagent|launchagent-scope)
        if launch_agent_replace_blocked; then
          fix_report launchagent failed "refusing to rewrite or reload session $HERDR_SESSION_NAME: $HERDR_SERVICE_BLOCK_REASON (owner: ${HERDR_OWNER_ROOT:-unknown})"
          continue
        fi
        [ "$launch_agent_written" -eq 0 ] || continue
        launch_agent_written=1
        write_launch_agent "$shell" || continue
        # A freshly written plist runs nothing until it is (re)loaded, and only
        # an existing GUI session can hold it.
        check_is_ok gui-session || continue
        launch_agent_reloaded=1
        reload_launch_agent launchagent-loaded || true
        ;;
      launchagent-loaded)
        [ "$launch_agent_reloaded" -eq 0 ] || continue
        launch_agent_reloaded=1
        reload_launch_agent launchagent-loaded || true
        ;;
      herdr-server)
        # On darwin the launch agent owns the server, so restart it through
        # launchd rather than starting a stray one outside the Aqua session. A
        # reload earlier in this same pass has already done that.
        if [ "$PLATFORM" = darwin ] && [ -f "$LAUNCH_AGENT_PLIST" ] && check_is_ok gui-session; then
          [ "$launch_agent_reloaded" -eq 0 ] || continue
          launch_agent_reloaded=1
          if check_is_ok launchagent-loaded; then
            start_launch_agent herdr-server || true
          else
            reload_launch_agent herdr-server || true
          fi
          continue
        fi
        start_herdr_server || true
        ;;
      herdr-owner)
        if record_herdr_owner; then
          fix_report herdr-owner applied "recorded $FM_ROOT as the owner of session $HERDR_SESSION_NAME at $HERDR_OWNER_FILE without restarting it"
        else
          fix_report herdr-owner failed "cannot safely record this code root as owner at $HERDR_OWNER_FILE"
        fi
        ;;
      rex-server) start_rex_server || true ;;
      entrypoint-link) link_entrypoint || true ;;
    esac
  done
}

# --- report -----------------------------------------------------------------

if [ "$MODE" = worker-tool-probe ]; then
  report_required_tools
  [ "${#MISSING[@]}" -eq 0 ]
  exit
fi

printf 'mode=%s\n' "$MODE"
printf 'path=%s\n' "${PATH:-}"
if [ -n "${FM_ROOT_OVERRIDE:-}" ] && [ "${PATH%%:*}" = "$FM_ROOT_OVERRIDE/bin" ]; then
  printf 'entrypoint=yes\n'
else
  printf 'entrypoint=no\n'
  printf 'note: not launched through the fixed remote entrypoint; the reported PATH is this caller environment.\n' >&2
fi
printf 'platform=%s\n' "$PLATFORM"

LAUNCH_AGENT_SHELL=
if [ "$PLATFORM" = darwin ]; then
  LAUNCH_AGENT_SHELL=$(resolve_launch_agent_shell)
fi
run_checks "$LAUNCH_AGENT_SHELL"
if [ "$MODE" = fix ]; then
  apply_fixes "$LAUNCH_AGENT_SHELL"
  # Re-derive every check from the host itself, so what prints below is the
  # state after repair rather than the intent of a repair.
  run_checks "$LAUNCH_AGENT_SHELL"
fi

if [ "${FM_REMOTE_JOB_ACTIVE:-}" = 1 ] || ! remote_job_identity_ok; then
  report_required_tools
else
  report_required_tools_from_worker
fi
for optional_tool in "${OPTIONAL_TOOLS[@]}"; do
  if resolved=$(command -v "$optional_tool" 2>/dev/null); then
    printf 'optional %s=%s\n' "$optional_tool" "$resolved"
  else
    printf 'optional %s=absent\n' "$optional_tool"
  fi
done

GAPS=()
ACTIONED=()
i=0
while [ "$i" -lt "${#CHECK_NAMES[@]}" ]; do
  printf 'check %s=%s\n' "${CHECK_NAMES[$i]}" "${CHECK_VALUES[$i]}"
  case "${CHECK_VALUES[$i]}" in
    fixable:*|human:*) GAPS+=("$i"); ACTIONED+=("$i") ;;
    note:*) ACTIONED+=("$i") ;;
  esac
  i=$((i + 1))
done
for i in ${ACTIONED[@]+"${ACTIONED[@]}"}; do
  [ -z "${CHECK_ACTIONS[$i]}" ] || printf 'action: %s: %s\n' "${CHECK_NAMES[$i]}" "${CHECK_ACTIONS[$i]}"
done

if [ "${#MISSING[@]}" -gt 0 ]; then
  printf 'error: required tools do not resolve on the remote runtime PATH: %s\n' "${MISSING[*]}" >&2
  printf 'fix: install each one where it resolves on the path reported above, or put a wrapper script for it in %s/.local/bin, which is always on that PATH.\n' "${HOME:-~}" >&2
  printf 'fix: tools in an unselected nvm version or outside the discovered asdf or mise paths need an absolute wrapper; see docs/remote-secondmates.md for the wrapper recipe.\n' >&2
fi
if [ "${#MISSING[@]}" -gt 0 ] || [ "${#GAPS[@]}" -gt 0 ]; then
  NAMES=
  for i in ${GAPS[@]+"${GAPS[@]}"}; do
    NAMES="${NAMES:+$NAMES }${CHECK_NAMES[$i]}"
  done
  printf 'error: this host is not ready for a remote second mate%s\n' "${NAMES:+; unresolved: $NAMES}" >&2
  exit 1
fi
printf 'ok: remote second-mate readiness confirmed on this host\n'
