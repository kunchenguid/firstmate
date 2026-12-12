#!/usr/bin/env bash
# Host-local lifecycle control for the remote secondmate home selected by fm-on.
#
# Usage:
#   fm-remote-secondmate-control.sh launch <id> <harness> <model|-> <effort|-> {herdr|rex|hc} [traceparent]
#   fm-remote-secondmate-control.sh relaunch <id> <harness> <model|default|-> <effort|default|->
#   fm-remote-secondmate-control.sh state <id>
#   fm-remote-secondmate-control.sh route <id>
#   fm-remote-secondmate-control.sh send <id> <message> [fire-and-forget]
#   fm-remote-secondmate-control.sh send-stdin <id> [fire-and-forget]  # message on stdin
#   fm-remote-secondmate-control.sh key <id> <key>
#   fm-remote-secondmate-control.sh capture <id> [lines]
#   fm-remote-secondmate-control.sh observe <id>
#   fm-remote-secondmate-control.sh sync <id> [<parent-commit>]
#   fm-remote-secondmate-control.sh update <id>
#   fm-remote-secondmate-control.sh retire <id> [--force]
#
# Remote placement ends here, but the second-mate agent runs only on a session
# backend whose server survives every SSH disconnection that supervises it:
# herdr in this code root's remote session (bin/fm-remote-herdr-identity-lib.sh),
# rex in this home's 2ndmate-<id>-<hash> session on the personal rex server, or
# hc in the host's herdr-core core that Herdr.app shows for that machine
# (bin/fm-remote-hc-lib.sh owns which core and how its socket is resolved).
# Launch refuses any other selection rather than reading this home's
# config/backend. The user's interactive sessions remain for the user's work.
# fm-spawn/fm-send/fm-teardown keep owning the local endpoint mechanics.
# The home's own workers keep their ordinary backend selection.
# bin/fm-remote-doctor.sh owns that host's readiness for the selected backend.
# docs/remote-secondmates.md owns why.
#
# With <parent-commit>, sync follows the PARENT PRIMARY's default-branch commit,
# which the parent resolves on its own checkout and passes in, so a remote home
# tracks the primary exactly like a local one instead of stopping at whatever
# this host's Firstmate copy happens to hold. Omitting <parent-commit> targets
# this host's own code-root HEAD instead, which is what /updatefirstmate wants
# after it has refreshed that
# code root from origin. Because this home is a standalone clone, the target
# commit is imported here first and the fast-forward itself is the shared one in
# bin/fm-ff-lib.sh, so the clean, ancestry, and branch guards have a single owner.
# A private parent-route state directory stores only the remote secondmate
# agent's endpoint record; the home's own
# state/*.meta remains reserved for workers the secondmate supervises.
# Retirement closes only this secondmate's panes or workspace and never
# stops the remote Herdr service or removes a sibling secondmate's workspace or panes.
#
# Relaunch is not a second lifecycle implementation: it runs the ORDINARY local
# control plane here, because from this host the mate is a plain local
# secondmate. cmd_relaunch below owns why the parent must hand it the profile.
# It ends by printing the same route block `route` prints, so a caller that
# invoked it directly (rather than through bin/fm-remote-secondmate-relaunch.sh,
# which reads this block to keep the parent's own record in sync) still gets
# the confirmed identity.
#
# The optional launch traceparent is the per-task W3C trace-context carrier the
# PARENT home resolved for this secondmate; this host only delivers it to the
# pane, and fm-spawn validates it (bin/fm-trace-context-lib.sh). Omitting it is
# the default-off path. print_route echoes the carrier the endpoint actually
# holds, including for an already-alive endpoint that was not relaunched, so the
# parent records the identity the agent really received rather than an intent.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd -P)}"
TARGET_HOME=${FM_HOME:?FM_HOME is required}
CONTROL_STATE="$TARGET_HOME/state/parent-route"
CONTROL_DATA="$TARGET_HOME/data/.parent-route"
REMOTE_HERDR_SESSION=
# Rex starts a missing server as exit-empty, which remote readiness refuses and
# cannot repair while it answers, so nothing this control plane runs may start
# one: bin/fm-remote-doctor.sh --fix alone starts the persistent server.
export FM_BACKEND_REX_NO_AUTOSTART=1

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
validate_id() { case "$1" in ''|*[!A-Za-z0-9._-]*) die "invalid secondmate id: $1" ;; esac; }

# Sourcing fm-wake-lib.sh through the libraries below creates "$FM_HOME/state",
# so recognize an already-retired home before loading them rather than
# fabricating an unseeded home that every later retirement then refuses.
# The accepted arguments match the retire dispatcher's.
if [ "${1:-}" = retire ] && [ ! -e "$TARGET_HOME" ] && [ ! -L "$TARGET_HOME" ]; then
  case "$#:${3:-}" in
    2:|3:|3:--force) validate_id "$2"; printf 'already-retired: %s\n' "$2"; exit 0 ;;
    *) usage ;;
  esac
fi

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-remote-herdr-identity-lib.sh
. "$SCRIPT_DIR/fm-remote-herdr-identity-lib.sh"
# shellcheck source=bin/fm-remote-hc-lib.sh
. "$SCRIPT_DIR/fm-remote-hc-lib.sh"

# The Herdr session this code root's remote mates live in, resolved by the same
# owner the readiness doctor prepares the service under.
remote_herdr_session_resolve() {
  [ -z "$REMOTE_HERDR_SESSION" ] || return 0
  fm_remote_herdr_identity "$FM_ROOT" || return 1
  REMOTE_HERDR_SESSION=$FM_REMOTE_HERDR_SESSION
}

validate_home() { # <id>
  local id=$1 marker
  [ -d "$TARGET_HOME" ] && [ ! -L "$TARGET_HOME" ] || die "remote secondmate home is unavailable or unsafe"
  [ -f "$TARGET_HOME/.fm-secondmate-home" ] && [ ! -L "$TARGET_HOME/.fm-secondmate-home" ] \
    || die "remote home is not a seeded secondmate home"
  marker=$(cat "$TARGET_HOME/.fm-secondmate-home")
  [ "$marker" = "$id" ] || die "remote home belongs to $marker, not $id"
  [ -f "$TARGET_HOME/AGENTS.md" ] && [ -d "$TARGET_HOME/bin" ] || die "remote home is not a Firstmate checkout"
}

meta_path() { printf '%s/%s.meta\n' "$CONTROL_STATE" "$1"; }

remote_endpoint_load() {
  local id=$1 herdr_session rex_server hc_session remote_hc_session
  REMOTE_ENDPOINT_ERROR=
  REMOTE_ENDPOINT_META=$(meta_path "$id")
  if ! fm_backend_validate_task_endpoint "$REMOTE_ENDPOINT_META" "$id" 2>/dev/null; then
    REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint metadata is invalid; refusing access until it is explicitly migrated"
    return 1
  fi
  REMOTE_ENDPOINT_BACKEND=$FM_BACKEND_VALIDATED_BACKEND
  REMOTE_ENDPOINT_TARGET=$FM_BACKEND_VALIDATED_TARGET
  case "$REMOTE_ENDPOINT_BACKEND" in
    herdr)
      if ! remote_herdr_session_resolve; then
        REMOTE_ENDPOINT_ERROR="no SHA-256 tool resolves to name the Herdr session for code root $FM_ROOT"
        return 1
      fi
      herdr_session=$(fm_backend_meta_exact_value "$REMOTE_ENDPOINT_META" herdr_session 2>/dev/null || true)
      if [ "$herdr_session" != "$REMOTE_HERDR_SESSION" ]; then
        REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint is recorded in Herdr session '${herdr_session:-missing}', expected '$REMOTE_HERDR_SESSION'; refusing access until it is explicitly migrated"
        return 1
      fi
      case "$REMOTE_ENDPOINT_TARGET" in
        "$REMOTE_HERDR_SESSION":?*) ;;
        *)
          REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint target '$REMOTE_ENDPOINT_TARGET' is outside Herdr session '$REMOTE_HERDR_SESSION'; refusing access until it is explicitly migrated"
          return 1
          ;;
      esac
      ;;
    rex)
      # The validator above already binds rex_session_id/rex_window_id/
      # rex_block_id and the <session-uuid>:<block-uuid> target. The remote
      # contract adds the locality gate: the recorded server must be a unix://
      # endpoint on this host, because every endpoint operation here resolves
      # against that host-local socket.
      rex_server=$(fm_backend_meta_exact_value "$REMOTE_ENDPOINT_META" rex_server 2>/dev/null || true)
      case "$rex_server" in
        unix://*) ;;
        *)
          REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint is recorded on Rex server '${rex_server:-missing}', which is not a local unix:// endpoint; refusing access until it is explicitly migrated"
          return 1
          ;;
      esac
      ;;
    hc)
      # The validator above already binds hc_session/hc_terminal to the
      # <session>:<address> target. The remote contract adds placement: the
      # endpoint must live in the core this host's remote mates use, and every
      # read here must resolve that core's live socket rather than start an
      # empty one.
      if ! remote_hc_session=$(fm_remote_hc_session); then
        REMOTE_ENDPOINT_ERROR="the remote herdr-core session override is invalid"
        return 1
      fi
      hc_session=$(fm_backend_meta_exact_value "$REMOTE_ENDPOINT_META" hc_session 2>/dev/null || true)
      if [ "$hc_session" != "$remote_hc_session" ] || [ "${REMOTE_ENDPOINT_TARGET%%:*}" != "$remote_hc_session" ]; then
        REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint is recorded in herdr-core session '${hc_session:-missing}', expected '$remote_hc_session'; refusing access until it is explicitly migrated"
        return 1
      fi
      fm_remote_hc_runtime_env
      # The launch labeled the terminal with the identity of the host-local
      # spawn, which runs as this code root's home (cmd_launch's FM_HOME), and
      # every hc read, input, and close checks that firstmate.home label
      # against the caller's own home tag. This process otherwise derives the
      # mate home's tag and would read its own endpoint as foreign.
      FM_HOME=$FM_ROOT
      export FM_HOME
      ;;
    *)
      REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint is recorded on backend '$REMOTE_ENDPOINT_BACKEND'; a remote secondmate runs only on herdr, rex, or hc; refusing access until it is explicitly migrated"
      return 1
      ;;
  esac
}

# The environment a host-local hc spawn runs under: exactly the remote mate
# session, the pinned runtime directory, and none of an ambient terminal's or
# caller's hc routing markers, which would otherwise outrank the session. The
# session's core must already answer on its socket: the spawn's first hc call
# would otherwise start a fresh core from this context, not the one the app shows.
remote_hc_launch_env() {
  local session sock
  session=$(fm_remote_hc_session) || die "the remote herdr-core session override is invalid"
  fm_remote_hc_runtime_env
  sock=$(HC_SESSION=$session fm_backend_detect_hc_core_sock)
  fm_backend_unix_sock_live "$sock" \
    || die "no herdr-core core answers for session $session at $sock; connect this machine from Herdr.app or start its user service, then retry; Firstmate never starts a core, because one started from this session is not the core the app shows"
  REMOTE_HC_LAUNCH_ENV=(-u HC_SOCKET -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET -u HC_SCOPE "HC_SESSION=$session")
  [ -z "${XDG_RUNTIME_DIR:-}" ] || REMOTE_HC_LAUNCH_ENV+=("XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR")
}

remote_endpoint_require() {
  remote_endpoint_load "$1" || die "$REMOTE_ENDPOINT_ERROR"
}

# A rex endpoint is pinned to the server endpoint its launch recorded: reads
# through a different ambient resolution (a re-pointed personal socket, or a
# second server on this host) could claim a live block missing, so the shared
# absence recheck proves server identity before its verdict counts. unproven
# reads as unreadable, never missing.
remote_agent_state() { # <backend> <target> <meta> <id>
  local backend=$1 target=$2 meta=$3 id=$4 rex_server verdict
  if [ "$backend" = hc ]; then
    if ! fm_backend_source hc; then
      printf 'unreadable\n'
      return 0
    fi
    case "$(fm_backend_hc_endpoint_state "$target" "fm-$id")" in
      ready) ;;
      absent|finished) printf 'missing\n'; return 0 ;;
      foreign) printf 'unverified\n'; return 0 ;;
      *) printf 'unreadable\n'; return 0 ;;
    esac
  fi
  if [ "$backend" != rex ]; then
    fm_backend_agent_state "$backend" "$target" 2>/dev/null || printf 'unreadable\n'
    return 0
  fi
  rex_server=$(fm_backend_meta_exact_value "$meta" rex_server 2>/dev/null || true)
  if ! fm_backend_source rex >/dev/null 2>&1; then
    printf 'unreadable\n'
    return 0
  fi
  verdict=$(fm_backend_rex_endpoint_absence_recheck "$target" "$rex_server" 2>/dev/null || printf 'unproven')
  case "$verdict" in
    alive|dead|missing) printf '%s\n' "$verdict" ;;
    *) printf 'unreadable\n' ;;
  esac
}

state_value() { # <id>; prints recovery-grade state
  local id=$1 meta
  meta=$(meta_path "$id")
  [ -f "$meta" ] && [ ! -L "$meta" ] || { printf 'missing\n'; return 0; }
  if ! remote_endpoint_load "$id"; then
    printf 'error: %s\n' "$REMOTE_ENDPOINT_ERROR" >&2
    printf 'unverified\n'
    return 0
  fi
  remote_agent_state "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" "$REMOTE_ENDPOINT_META" "$id"
}

print_route() { # <id>
  local id=$1 harness model effort traceparent rex_session_id rex_server
  remote_endpoint_require "$id"
  harness=$(fm_meta_get "$REMOTE_ENDPOINT_META" harness)
  model=$(fm_meta_get "$REMOTE_ENDPOINT_META" model)
  effort=$(fm_meta_get "$REMOTE_ENDPOINT_META" effort)
  traceparent=$(fm_meta_get "$REMOTE_ENDPOINT_META" traceparent)
  printf 'schema=fm-remote-secondmate-control.v1\n'
  printf 'backend=%s\n' "$REMOTE_ENDPOINT_BACKEND"
  printf 'target=%s\n' "$REMOTE_ENDPOINT_TARGET"
  case "$REMOTE_ENDPOINT_BACKEND" in
    herdr)
      printf 'herdr_session=%s\n' "$REMOTE_HERDR_SESSION"
      ;;
    rex)
      rex_session_id=$(fm_meta_get "$REMOTE_ENDPOINT_META" rex_session_id)
      rex_server=$(fm_meta_get "$REMOTE_ENDPOINT_META" rex_server)
      printf 'rex_session_id=%s\n' "$rex_session_id"
      printf 'rex_server=%s\n' "$rex_server"
      ;;
    hc)
      printf 'hc_session=%s\n' "${REMOTE_ENDPOINT_TARGET%%:*}"
      ;;
  esac
  printf 'harness=%s\n' "$harness"
  printf 'model=%s\n' "$model"
  printf 'effort=%s\n' "$effort"
  [ -z "$traceparent" ] || printf 'traceparent=%s\n' "$traceparent"
}

cmd_route() {
  local id=$1 meta
  validate_id "$id"
  validate_home "$id"
  meta=$(meta_path "$id")
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    die "remote secondmate has no endpoint metadata"
  fi
  print_route "$id"
}

cmd_launch() {
  local id=$1 harness=$2 model=$3 effort=$4 selected_backend=$5 traceparent=${6:-}
  local current meta out
  local -a launch_env

  validate_id "$id"
  validate_home "$id"
  case "$harness" in
    claude|codex|opencode|pi|pi-signed|grok|kimi|cursor|omp) ;;
    *) die "unverified remote secondmate harness: $harness" ;;
  esac
  case "$effort" in -|low|medium|high|xhigh|max|ultra) ;; *) die "invalid remote secondmate effort: $effort" ;; esac
  if [ "$effort" = ultra ]; then
    "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$harness" "$model" "$effort" || return 1
  fi
  # The selected backend's session-provider server must survive every SSH
  # disconnection a remote route depends on: the herdr server belongs to the
  # GUI login session, a persistent `rex server start` server is a detached
  # daemon no SSH session owns, and the herdr-core core keeps running after
  # logout as the account's own service. bin/fm-remote-doctor.sh is the
  # readiness owner for whichever backend the parent selected.
  fm_backend_capable "$selected_backend" remote-secondmate \
    || die "a remote secondmate runs only on the herdr, rex, or hc backend, not '$selected_backend'"
  mkdir -p "$CONTROL_STATE" "$CONTROL_DATA"
  meta=$(meta_path "$id")
  if [ -f "$meta" ]; then
    # A recorded endpoint is refused against the backend this launch asked
    # for, not against the whole remote set: 'expected <selected>' names the
    # request exactly as the old herdr-only message did. Other load failures
    # (shape, herdr session, rex server locality) keep their own reason.
    if remote_endpoint_load "$id"; then
      [ "$REMOTE_ENDPOINT_BACKEND" = "$selected_backend" ] \
        || die "remote secondmate $id endpoint is recorded on backend '$REMOTE_ENDPOINT_BACKEND', expected '$selected_backend'; refusing access until it is explicitly migrated"
    elif [ -n "$REMOTE_ENDPOINT_BACKEND" ] && [ "$REMOTE_ENDPOINT_BACKEND" != "$selected_backend" ]; then
      die "remote secondmate $id endpoint is recorded on backend '$REMOTE_ENDPOINT_BACKEND', expected '$selected_backend'; refusing access until it is explicitly migrated"
    else
      die "$REMOTE_ENDPOINT_ERROR"
    fi
    current=$(remote_agent_state "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" "$REMOTE_ENDPOINT_META" "$id")
    case "$current" in
      alive)
        print_route "$id"
        return 0
        ;;
      dead|missing)
        # An hc terminal reads missing once its program has finished, while
        # the finished record still carries the mate's labels and Herdr.app
        # tab; the adapter's idempotent close removes that husk, and is a
        # silent success on a terminal already gone.
        if [ "$REMOTE_ENDPOINT_BACKEND" = hc ]; then
          fm_backend_kill hc "$REMOTE_ENDPOINT_TARGET" "" "fm-$id" \
            || die "could not remove the previous herdr-core terminal"
        elif [ "$current" = dead ]; then
          fm_backend_kill "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" 2>/dev/null \
            || die "could not remove the confirmed agent-less endpoint"
        fi
        ;;
      *) die "remote endpoint state is $current; refusing duplicate launch" ;;
    esac
  fi
  # The parent owns both convergence legs before it asks for this launch: it
  # already fast-forwarded this home to ITS primary commit and pushed inherited
  # local material, so this spawn must not redo either against this host's own
  # Firstmate copy, which would target the wrong checkout.
  ARGS=("$id" "$TARGET_HOME" --secondmate --harness "$harness" --backend "$selected_backend")
  [ "$model" = - ] || ARGS+=(--model "$model")
  [ "$effort" = - ] || ARGS+=(--effort "$effort")
  [ -z "$traceparent" ] || ARGS+=(--traceparent "$traceparent")
  launch_env=(FM_HOME="$FM_ROOT" FM_ROOT_OVERRIDE="$FM_ROOT"
    FM_STATE_OVERRIDE="$CONTROL_STATE" FM_DATA_OVERRIDE="$CONTROL_DATA"
    FM_CONFIG_OVERRIDE="$TARGET_HOME/config" FM_SKIP_SECONDMATE_INHERIT=1
    FM_SKIP_SECONDMATE_SYNC=1)
  case "$selected_backend" in
    herdr)
      remote_herdr_session_resolve || die "no SHA-256 tool resolves to name the Herdr session for code root $FM_ROOT"
      launch_env=("HERDR_SESSION=$REMOTE_HERDR_SESSION" "${launch_env[@]}")
      ;;
    hc)
      # The mate's terminal lands in the core Herdr.app shows for this host,
      # and hc must resolve that core's live socket, never start another.
      remote_hc_launch_env
      launch_env=("${REMOTE_HC_LAUNCH_ENV[@]}" "${launch_env[@]}")
      ;;
  esac
  if ! out=$(env "${launch_env[@]}" "$SCRIPT_DIR/fm-spawn.sh" "${ARGS[@]}" 2>&1); then
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    die "remote host-local secondmate launch failed"
  fi
  [ -f "$meta" ] || die "remote launch returned without endpoint metadata"
  # remote_endpoint_load's per-backend record checks are the post-spawn
  # verification: this root's Herdr session plus target, or rex's id trio and a
  # local unix:// server endpoint.
  remote_endpoint_require "$id"
  print_route "$id"
}

# Restart the second-mate agent this host runs, by executing the ORDINARY local
# control plane here. From this host's point of view the mate is a plain local
# secondmate: its endpoint record under the private parent-route state directory
# was written by a host-local fm-spawn and carries no remote_host= field, so
# bin/fm-control.sh's remote refusal never fires, and every checkpoint, journal,
# rollback, and postcondition that plane owns applies unchanged. This verb is the
# transport hop, not a second implementation.
#
# harness/model/effort come from the PARENT and are passed explicitly, because
# config/secondmate-harness is deliberately not inherited into a secondmate home:
# the copy on this host is a different home's file, so letting the control plane
# re-resolve it here would silently drift the mate onto another runtime. `default`
# explicitly clears an absent parent pin; `-` remains its compatibility spelling.
cmd_relaunch() {
  local id=$1 harness=$2 model=$3 effort=$4
  local -a control_args relaunch_env

  validate_id "$id"
  validate_home "$id"
  case "$harness" in
    claude|codex|opencode|pi|pi-signed|grok|kimi|cursor|omp) ;;
    *) die "unverified remote secondmate harness: $harness" ;;
  esac
  case "$effort" in -|default|low|medium|high|xhigh|max|ultra) ;; *) die "invalid remote secondmate effort: $effort" ;; esac
  case "$model" in *[[:space:]]*) die "invalid remote secondmate model: $model" ;; esac
  if [ "$effort" = ultra ]; then
    "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$harness" "$model" "$effort" || return 1
  fi
  remote_endpoint_require "$id"
  [ "$model" != - ] || model=default
  [ "$effort" != - ] || effort=default
  control_args=("$id" relaunch --harness "$harness" --model "$model" --effort "$effort")
  # The same launch-boundary facts cmd_launch establishes: the endpoint lives
  # in its backend's dedicated session placement, and the parent already owns
  # both convergence legs, so the host-local spawn must not re-sync or
  # re-inherit against this host's own Firstmate copy.
  relaunch_env=(FM_HOME="$FM_ROOT" FM_ROOT_OVERRIDE="$FM_ROOT"
    FM_STATE_OVERRIDE="$CONTROL_STATE" FM_DATA_OVERRIDE="$CONTROL_DATA"
    FM_CONFIG_OVERRIDE="$TARGET_HOME/config" FM_SKIP_SECONDMATE_INHERIT=1
    FM_SKIP_SECONDMATE_SYNC=1)
  case "$REMOTE_ENDPOINT_BACKEND" in
    herdr) relaunch_env=("HERDR_SESSION=$REMOTE_HERDR_SESSION" "${relaunch_env[@]}") ;;
  esac
  env "${relaunch_env[@]}" "$SCRIPT_DIR/fm-control.sh" "${control_args[@]}"
  # A parent tracking this route needs the identity the relaunch actually
  # produced, not the one it asked for, so it can republish its own record the
  # same way cmd_launch's caller already does. Reading it back from the
  # endpoint's own republished metadata - rather than trusting these argv
  # values - is what makes that record correct even when relaunch resolved
  # "default" against a configured pin this call never saw.
  print_route "$id"
}

cmd_send_body() {
  local id=$1 message=$2 delivery_mode=${3:-} rec ring_rc=0 meta meta_lock
  validate_id "$id"
  [ -z "$delivery_mode" ] || [ "$delivery_mode" = fire-and-forget ] || die "invalid send delivery mode"
  validate_home "$id"
  meta=$(meta_path "$id")
  meta_lock=$(fm_meta_lock_path "$meta") || die "remote secondmate metadata lock path is invalid"
  fm_task_inbox_lock_acquire "$meta_lock" \
    || die "remote secondmate endpoint metadata could not be locked for final delivery validation"
  if ! remote_endpoint_load "$id"; then
    fm_lock_release "$meta_lock"
    die "$REMOTE_ENDPOINT_ERROR"
  fi
  # A remote steer is delivered by durable record, never by submitting its payload
  # directly: write it into this secondmate's host-local steering inbox, then ring
  # the constant self-describing doorbell through the recorded backend endpoint,
  # best-effort (bin/fm-task-inbox-lib.sh owns the record and doorbell). The
  # write is idempotent - re-running the same request after an ambiguous
  # transport failure lands on the existing record instead of a duplicate - so
  # the parent may safely repeat this leg. Exit 0 once the record durably
  # exists; no ring outcome changes it, because the parent transport owns any
  # retry or reply-tracking policy from here.
  if ! rec=$(fm_task_inbox_write_idempotent "$CONTROL_STATE" "$id" "$message" "$delivery_mode"); then
    fm_lock_release "$meta_lock"
    die "steering-inbox record could not be written under $CONTROL_STATE/$id.inbox"
  fi
  fm_lock_release "$meta_lock"
  case "$rec" in
    */handled/*)
      # The dedup landed on a record the worker already acknowledged: the
      # steer was delivered and acted on, so there is nothing to announce.
      printf 'notice: this steer was already delivered and acknowledged at %s; nothing re-rung\n' "$rec" >&2
      return 0
      ;;
  esac
  fm_task_inbox_ring "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" "$rec" "fm-$id" || ring_rc=$?
  case "$ring_rc" in
    1) printf 'notice: doorbell skipped (composer visibly holds pending text); the steer is durably recorded at %s\n' "$rec" >&2 ;;
    2) printf 'notice: doorbell did not reach %s; the steer is durably recorded at %s\n' "$REMOTE_ENDPOINT_TARGET" "$rec" >&2 ;;
    3) printf 'notice: doorbell not typed because the agent in %s has exited; the steer is durably recorded at %s for recovery\n' "$REMOTE_ENDPOINT_TARGET" "$rec" >&2 ;;
  esac
}

cmd_send() {
  local id=$1 message=$2 delivery_mode=${3:-}
  [ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage
  cmd_send_body "$id" "$message" "$delivery_mode"
}

cmd_send_stdin() {
  local id=$1 delivery_mode=${2:-} message
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
  IFS= read -r -d '' message < /dev/stdin || :
  [ -n "${message//[[:space:]]/}" ] || die "remote steer message must be nonempty"
  cmd_send_body "$id" "$message" "$delivery_mode"
}

cmd_key() {
  local id=$1 key=$2
  validate_id "$id"
  validate_home "$id"
  remote_endpoint_require "$id"
  FM_HOME="$FM_ROOT" FM_ROOT_OVERRIDE="$FM_ROOT" \
    FM_STATE_OVERRIDE="$CONTROL_STATE" FM_DATA_OVERRIDE="$CONTROL_DATA" \
    FM_CONFIG_OVERRIDE="$TARGET_HOME/config" \
    "$SCRIPT_DIR/fm-send.sh" "fm-$id" --key "$key"
}

cmd_capture() {
  local id=$1 lines=${2:-20}
  validate_id "$id"
  validate_home "$id"
  case "$lines" in ''|*[!0-9]*|0) die "capture line count must be positive" ;; esac
  [ "$lines" -le 100 ] || die "capture line count exceeds 100"
  remote_endpoint_require "$id"
  fm_backend_capture "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" "$lines" "fm-$id" | head -c 65536
}

cmd_observe() {
  local id=$1 harness
  validate_id "$id"
  validate_home "$id"
  remote_endpoint_require "$id"
  harness=$(fm_meta_get "$REMOTE_ENDPOINT_META" harness)
  fm_pending_reply_backend_observation "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" "fm-$id" "$harness"
  printf '\n'
}

# Make <commit> readable in this home's own object store without moving any other
# checkout. Ordered by cost: already present, then this host's Firstmate copy (a
# read-only fetch of that one commit, which never advances that copy's HEAD), then
# the home's own origin for that one commit. No pack transport beyond those two.
import_home_commit() { # <home> <commit>
  local home=$1 commit=$2
  if git -C "$home" cat-file -e "$commit^{commit}" 2>/dev/null; then return 0; fi
  if git -C "$home" fetch --quiet --no-tags -- "$FM_ROOT" "$commit" 2>/dev/null \
    && git -C "$home" cat-file -e "$commit^{commit}" 2>/dev/null; then
    return 0
  fi
  if git -C "$home" remote get-url origin >/dev/null 2>&1 \
    && git -C "$home" fetch --quiet --no-tags -- origin "$commit" 2>/dev/null \
    && git -C "$home" cat-file -e "$commit^{commit}" 2>/dev/null; then
    return 0
  fi
  return 1
}

cmd_sync() {
  local id=$1 commit report out
  validate_id "$id"
  validate_home "$id"
  if [ "$#" -ge 2 ]; then
    commit=$2
    case "$commit" in *[!0-9a-f]*) die "sync target must be a full 40-character commit id" ;; esac
    [ "${#commit}" -eq 40 ] || die "sync target must be a full 40-character commit id"
  else
    commit=$(git -C "$FM_ROOT" rev-parse HEAD 2>/dev/null) || die "remote code root HEAD is unreadable"
  fi
  import_home_commit "$TARGET_HOME" "$commit" \
    || die "remote home could not import $commit from this host's Firstmate copy or the home's origin; run /updatefirstmate to refresh this host's copy, or push that commit first"
  # ff_target publishes its verdict in FF_STATUS, so it must run in THIS shell.
  report=$(mktemp "${TMPDIR:-/tmp}/fm-remote-sync.XXXXXX") || die "cannot stage the sync report"
  ff_target "$TARGET_HOME" "remote home" "$commit" yes yes "$id" "$TARGET_HOME/state" > "$report" 2>&1
  out=$(cat "$report")
  rm -f "$report"
  case "$FF_STATUS" in
    # instr= names the watched instruction paths this advance changed, with no
    # spaces so the whole result stays one parseable line. The parent needs it to
    # decide whether the running agent must reload; an older parent ignores the
    # suffix, and an older HOST omits it, which a parent must read as unknown
    # rather than as "nothing changed".
    updated) printf 'synced: %s instr=%s\n' "$commit" "$(printf '%s' "$FF_INSTR" | tr -d ' ')" ;;
    current) printf 'current: %s\n' "$commit" ;;
    *) die "remote secondmate home sync skipped: ${out#remote home: skipped: }" ;;
  esac
}

cmd_update() {
  local id=$1 update_out root_status
  validate_id "$id"
  validate_home "$id"
  if ! update_out=$(FM_HOME="$FM_ROOT" FM_ROOT_OVERRIDE="$FM_ROOT" \
    "$SCRIPT_DIR/fm-update.sh" 2>&1); then
    [ -z "$update_out" ] || printf '%s\n' "$update_out" >&2
    die "remote code root update failed"
  fi
  root_status=$(printf '%s\n' "$update_out" | grep '^firstmate:' | tail -1)
  case "$root_status" in
    'firstmate: updated '*|'firstmate: already current'*) ;;
    *)
      [ -z "$update_out" ] || printf '%s\n' "$update_out" >&2
      die "remote code root did not complete a safe origin update"
      ;;
  esac
  cmd_sync "$id"
}

cmd_retire() {
  local id=$1 force=${2:-} recorded_server current_server
  validate_id "$id"
  validate_home "$id"
  [ -z "$force" ] || [ "$force" = --force ] || usage
  remote_endpoint_require "$id"
  if [ "$REMOTE_ENDPOINT_BACKEND" = rex ]; then
    recorded_server=$(fm_backend_meta_exact_value "$REMOTE_ENDPOINT_META" rex_server)
    if ! fm_backend_source rex || ! current_server=$(fm_backend_rex_server_endpoint) \
      || [ "$current_server" != "$recorded_server" ]; then
      die "cannot prove access to the recorded Rex server '$recorded_server'; restore access to the recorded Rex server on this account, then retry retirement; refusing block close and home deletion"
    fi
  fi
  FM_HOME="$TARGET_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" FM_STATE_OVERRIDE="$TARGET_HOME/state" \
    FM_CONFIG_OVERRIDE="$TARGET_HOME/config" "$SCRIPT_DIR/fm-guard.sh" || true
  if [ -n "$force" ]; then
    FM_HOME="$FM_ROOT" FM_ROOT_OVERRIDE="$FM_ROOT" \
      FM_STATE_OVERRIDE="$CONTROL_STATE" FM_DATA_OVERRIDE="$CONTROL_DATA" \
      FM_CONFIG_OVERRIDE="$TARGET_HOME/config" FM_TEARDOWN_GUARD_DONE=1 \
      "$SCRIPT_DIR/fm-teardown.sh" "$id" --force
  else
    FM_HOME="$FM_ROOT" FM_ROOT_OVERRIDE="$FM_ROOT" \
      FM_STATE_OVERRIDE="$CONTROL_STATE" FM_DATA_OVERRIDE="$CONTROL_DATA" \
      FM_CONFIG_OVERRIDE="$TARGET_HOME/config" FM_TEARDOWN_GUARD_DONE=1 \
      "$SCRIPT_DIR/fm-teardown.sh" "$id"
  fi
}

case "${1:-}" in
  launch) shift; [ "$#" -ge 5 ] && [ "$#" -le 6 ] || usage; cmd_launch "$@" ;;
  relaunch) shift; [ "$#" -eq 4 ] || usage; cmd_relaunch "$@" ;;
  state) shift; [ "$#" -eq 1 ] || usage; validate_id "$1"; validate_home "$1"; state_value "$1" ;;
  route) shift; [ "$#" -eq 1 ] || usage; cmd_route "$1" ;;
  send) shift; [ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage; cmd_send "$@" ;;
  send-stdin) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; cmd_send_stdin "$@" ;;
  key) shift; [ "$#" -eq 2 ] || usage; cmd_key "$@" ;;
  capture) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; cmd_capture "$@" ;;
  observe) shift; [ "$#" -eq 1 ] || usage; cmd_observe "$@" ;;
  sync) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; cmd_sync "$@" ;;
  update) shift; [ "$#" -eq 1 ] || usage; cmd_update "$@" ;;
  retire) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; cmd_retire "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
