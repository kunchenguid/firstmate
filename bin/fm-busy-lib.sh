#!/usr/bin/env bash
# fm-busy-lib.sh - the ONE owner of firstmate's semantic busy-state contract.
#
# Design source: the captain-approved semantic busy-state redesign
# (2026-07-28): each harness adapter reports turn lifecycle through a
# machine-readable semantic source it owns, classification always exposes
# which source produced it, and missing, malformed, stale, unsupported, or
# unverified semantic data is UNKNOWN - never idle. Endpoint death is the only
# process-level override and yields dead, never busy. Child processes, CPU,
# process sleep state, marker mtimes, and the old global UI-regex OR are not
# state signals here; state/<id>.turn-ended files remain wake NOTIFICATIONS
# owned by the watcher, not current-state truth.
#
# Record file: state/<id>.busy-state - exactly one line, atomically replaced
# by bin/fm-busy-event.sh (the only writer):
#
#   v1 gen=<token> seq=<uint> state=<busy|idle|unknown> source=<token> event=<token> ts=<epoch>
#
# Gen sidecar: state/<id>.busy-gen - one token minted when the task's busy
# wiring is armed (fm-spawn, or a documented recovery re-arm). Every event
# must present the current gen; an event or record carrying any other gen is
# a stale incarnation and is rejected (written events) or classified unknown
# (read records). seq is a strictly increasing integer per gen, advanced
# under the writer's lock: it records apply order, not harness emission order,
# and cannot stop a late apply from overwriting a newer harness event.
# OpenCode's emission-order queue is owned by the generated plugins in
# bin/fm-spawn.sh; tests/fm-busy-adapter-wiring.test.sh covers unawaited bursts
# and the OpenCode 2 server/setup entry points.
#
# Semantic sources written by adapters (fm_busy_sources_for_harness owns the
# per-harness trust table; a record whose source is not trusted for the
# task's recorded harness classifies unknown, so one adapter's writer can
# never classify another adapter):
#   pi-ext           Pi/pi-signed per-task extension (agent_start/agent_settled)
#   omp-ext          omp (Oh My Pi) per-task extension (agent_start/agent_end without willContinue)
#   opencode-plugin  OpenCode per-task plugin (2.x session.execution.*;
#                    1.x session.status/session.idle, also accepted by 2.x)
#   claude-hook      Claude lifecycle hooks (UserPromptSubmit/Stop/StopFailure/SessionEnd)
#   devin-hook       Devin UserPromptSubmit / Stop / SessionEnd hooks; manual
#                    cancellation emits no Stop, so control invalidates to unknown.
#   commandcode-mod  Command Code per-task mod (run_start opens; run_end, including
#                    an Escape interrupt, and session end close)
#   gemini-hook      Gemini agent hooks (BeforeAgent opens; AfterAgent and
#                    SessionEnd close)
#   polytoken-hook   Polytoken pre_user_prompt / pre_model_turn open and stop
#                    closes; a REST turn cancel emits no stop (verified live),
#                    so the control plane writes the close itself
#   cortex-hook      Cortex Code per-task plugin hooks (UserPromptSubmit opens;
#                    Stop, which also fires on an Escape interrupt, and
#                    SessionEnd close)
#   abacusai-hook    Abacus AI CLI per-task --settings hooks (UserPromptSubmit
#                    and PostToolUse open; Stop, StopFailure, and SessionEnd
#                    close). An
#                    interrupt fires no hook, so after its own interrupt
#                    fm-control writes:
#   abacusai-screen  the idle close read from the version-pinned interrupt
#                    screen check in bin/fm-abacusai-lib.sh, or unknown when
#                    that check cannot prove the turn ended
#   kiro-hook        Kiro V2 agent-config hooks (userPromptSubmit opens; stop
#                    closes) - kiro's ONLY state source; its per-turn stop hook
#                    also keeps the turn-ended notification touch
#   kimi-wire, kimi-hook  reserved: standalone Kimi, gated by fm_busy_kimi_verified
# Firstmate-owned sources accepted for every converted adapter:
#   fm-spawn         the launch-brief turn seeded at spawn
#   fm-interrupt     the legacy Claude fm-send --key Escape idle event, and the
#                    unknown invalidation fm-control writes after a Devin interrupt
#   fm-recovery      a documented recovery reset after relaunch
# Classifier-only sources (never written into a record):
#   endpoint-gone, agent-exited, herdr-native, rex-native, t3code-native, tern-native, grok-regex, rovo-regex, agy-regex, muse-session-log,
#   cursor-transcript, codex-rollout, missing, malformed, gen-mismatch, source-mismatch,
#   kimi-unverified, capture-failed, no-target,
#   launch-prompt, launch-auth
#
# Classification (fm_busy_classify): busy | idle | unknown | dead, always
# with the producing source as the second token. Precedence:
#   1. dead endpoint (fm_busy_classify_live only) -> dead endpoint-gone
#   2. a t3code task: the T3 server's busy, idle, or unknown verdict
#      (the provider reports it for claude and codex alike, and no
#      shell sits in front of the agent)
#   3. standalone Kimi before verification       -> unknown kimi-unverified;
#      codex -> dead agent-exited when its pane holds no agent, otherwise its
#      rollout pull source; cursor -> its transcript pull source
#   4. a valid, gen-matching, source-trusted record -> its state and source,
#      UNLESS the record is still the untouched seed fm-spawn wrote at arm
#      time (state=busy source=fm-spawn - no adapter hook has posted since
#      launch) AND the caller supplied a captured tail that matches that
#      harness's own recognized interactive-prompt signature (a trust
#      dialog, sign-in screen, or first-run menu - fm_busy_launch_prompt_parked
#      owns the per-harness table). That combination classifies unknown
#      launch-prompt instead: the launch never actually started the brief, so
#      it must not read as proof of an active turn. A Pi credential rejection
#      before agent_start likewise reads unknown launch-auth. Neither rule
#      changes a real hook verdict: a record that has advanced past fm-spawn
#      is never reclassified this way, however its rendered tail looks.
#   5. no record at all: a native busy verdict from herdr, rex, or tern is trusted as busy
#      (generation state is sufficient for busy, not for idle), then the
#      muse session-log pull source, then the
#      Grok/Rovo/AGY temporary regex fallbacks classify a grok, rovo, or agy
#      task from its rendered tail, then unknown missing
#   6. malformed, stale, or untrusted records -> unknown, never a fallback
#
# fm_busy_launch_prompt_parked (the launch-prompt classifier-only source): a
# launch whose busy record never advanced past the fm-spawn seed is
# indistinguishable, from the record alone, between "still reading its
# brief" and "parked on an interactive prompt the harness never gets past
# without a human" - a Claude/Gemini/Pi workspace-trust dialog, a sign-in or
# auth-method picker, or a first-run setup menu. Left alone this reads as
# ordinary busy for the full BUSY_TURN_MAX_SECS (one hour) before the
# separate wedge-suspect bound even looks at it. The signature table matches
# each harness's own verified rendered dialog text (see
# .agents/skills/harness-adapters/references/harness/*.md and
# docs/verification/*.md for the evidence), scoped to the exact harness that
# renders it so one adapter's ordinary output can never match another's
# dialog. This is a best-effort backstop, not prevention: it never suppresses
# a real busy verdict once any hook has posted, and it defers to whatever
# harness-specific trust pre-registration already exists (fm-claude-trust.sh,
# GEMINI_CLI_TRUST_WORKSPACE) to stop the dialog from appearing at all.
# Apart from the launch-prompt backstop above, Grok, Rovo, and AGY are the only
# harnesses whose rendered text is their SOLE classification, because none of
# their structured lifecycles was credited-live-verified
# in the approved audit (Rovo's clean ACP stopReason lives outside the TUI
# path firstmate drives, see references/harness/rovo.md; agy 1.2.0 exposes no
# hook surface at all, see references/harness/agy.md); each is scoped to
# its own harness= and can never classify another adapter.
# Kiro is different: its kiro-hook record above is its ONLY state source (a
# live-verified per-turn userPromptSubmit/stop pair, references/harness/kiro.md),
# and it has no rendered-tail arm here. Its `Kiro is working` footer is matched
# only by the delivery guards in bin/fm-composer-lib.sh, never as a recorded
# worker state. The one reachable consumer today is the harness-less union entry
# in FM_DELIVERY_BUSY_REGEX_DEFAULT, which the tmux submit core reads for submit
# acknowledgement; FM_DELIVERY_KIRO_BUSY_REGEX_DEFAULT is registered per the
# fleet convention that every verified harness declares its own signature, and
# has no caller today. So a kiro task with no record classifies unknown
# missing, and an abnormal turn end (no StopFailure/SessionEnd equivalent
# exists on kiro V2) leaves the record busy until the next userPromptSubmit
# re-opens it - docs/verification/kiro.md owns that disclosure.
#
# The muse pull source is semantic, not rendered: it folds muse's own durable
# session event log. It has no writer, no arm, and no gen, because
# muse's default build ships no hook or plugin surface that could push events
# (its plugin engine reports "plugins are not available in this build" without
# MUSE_EXPERIMENTAL_PLUGINS). Nothing is armed for muse for the same reason
# standalone Kimi is not: a seeded record with no writer could never be
# cleared. See fm_busy_muse_run_state for the fold.
#
# The cursor pull source works the same way and for the same reason: it folds
# cursor's own durable per-conversation transcript, which brackets each turn
# with a role:user open and a typed turn_ended close that covers aborts. It has
# no writer, no arm, and no gen, so nothing is seeded that could never be
# cleared. See fm_busy_cursor_turn_state for the fold. Cursor's rendered
# `ctrl+c to stop` footer is deliberately not a state source here.
#
# The codex pull source works the same way: it folds the rollout file Codex
# writes for every session, which brackets each turn and records why a turn
# failed. A process killed mid-turn never writes its close, so the codex arm
# also asks the backend whether the agent is still there. See
# fm_busy_codex_turn_fold for the fold. Codex's app-server lifecycle and its
# hooks stay unused: neither was observable for a firstmate-launched pane
# worker (docs/verification/supervision.md owns the evidence).
#
# Sourcing: set -u and set -e safe; no subshell-unfriendly globals.

FM_BUSY_LIB_VERSION=v1

# Standalone-Kimi verification gate. Empty means no installed Kimi version
# has passed live verification, so every standalone Kimi task classifies
# unknown kimi-unverified and fm-spawn wires no Kimi busy events. Kimi's
# rendered moon-phase spinner is deliberately NOT a state source here: the
# approved redesign forbids inventing a Kimi UI signature, and that spinner
# is locale- and emoji-font-sensitive.
#
# Preferred source, in order: Wire mode's JSON-RPC `prompt` request lifetime,
# whose outstanding request exactly brackets a turn and returns finished,
# cancelled, or max_steps_reached (so it covers interruption, which `Stop`
# does not); then the documented lifecycle hooks, which must include
# `Interrupt` because Kimi documents that `Stop` does not fire on interrupts.
#
# To open the gate: install Kimi, live-verify the chosen source brackets a
# real turn on a firstmate-launched worker including the interrupt path,
# record the version, exact commands, and observed output in
# docs/verification/supervision.md, add the verified version string(s) here,
# and land the wiring in fm-spawn behind this same gate in the same change.
FM_BUSY_KIMI_VERIFIED_VERSIONS=""

fm_busy_kimi_verified() {
  [ -n "$FM_BUSY_KIMI_VERIFIED_VERSIONS" ]
}

fm_busy_record_path() {  # <state-dir> <id>
  printf '%s/%s.busy-state' "$1" "$2"
}

fm_busy_gen_path() {  # <state-dir> <id>
  printf '%s/%s.busy-gen' "$1" "$2"
}

# Optional Pi model-stream contract. The busy writer owns every mutation under
# its incarnation lock. model-stream is active evidence; model-stream-order
# retains the latest request and active/closed phase after the marker is cleared.
#   order: v1 gen=<token> request=<positive uint> phase=<active|closed>
#   stream / model-progress: v1 gen=<token> request=<uint> rev=<uint> ts=<epoch>
# Requests strictly increase within a generation. Progress/close must match the
# open request; closed and older requests cannot reopen or refresh evidence.
# model-progress is separate from native progress and is read ONLY by opted-in
# watchers. Missing, malformed, locked, idle, foreign, or stale evidence conveys
# no model-phase observation, leaving the general busy bound applicable.
fm_busy_pi_stream_version_supported() {
  [ "${1:-}" = 1.2.0 ]
}

fm_busy_stream_seconds() {  # <configured seconds>; off/invalid prints 0
  local value=${1:-}
  case "$value" in ''|*[!0-9]*) printf '0'; return ;; esac
  [ "${#value}" -le 9 ] || { printf '0'; return; }
  printf '%s' "$((10#$value))"
}

fm_busy_stream_uint_valid() {
  case "${1:-}" in ''|0*|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 15 ]
}

fm_busy_stream_order_read() {  # <state-dir> <id>
  local line version gen request phase extra
  line=$(cat "$1/$2.model-stream-order" 2>/dev/null) || return 1
  read -r version gen request phase extra <<< "$line"
  [ "$version" = v1 ] && [ -z "$extra" ] || return 1
  gen=${gen#gen=} request=${request#request=} phase=${phase#phase=}
  fm_busy_token_valid "$gen" && fm_busy_stream_uint_valid "$request" || return 1
  case "$phase" in active|closed) : ;; *) return 1 ;; esac
  [ "$line" = "v1 gen=$gen request=$request phase=$phase" ] || return 1
  printf '%s %s %s' "$gen" "$request" "$phase"
}

fm_busy_stream_record_read() {  # <record path>
  local line version gen request rev ts extra
  line=$(cat "$1" 2>/dev/null) || return 1
  read -r version gen request rev ts extra <<< "$line"
  [ "$version" = v1 ] && [ -z "$extra" ] || return 1
  gen=${gen#gen=} request=${request#request=} rev=${rev#rev=} ts=${ts#ts=}
  fm_busy_token_valid "$gen" && fm_busy_stream_uint_valid "$request" &&
    fm_busy_stream_uint_valid "$rev" && fm_busy_stream_uint_valid "$ts" || return 1
  [ "$line" = "v1 gen=$gen request=$request rev=$rev ts=$ts" ] || return 1
  printf '%s %s %s %s' "$gen" "$request" "$rev" "$ts"
}

fm_busy_stream_read() {  # <state-dir> <id> <harness>; gen request rev ts
  local state=$1 id=$2 harness=$3 snapshot gen request rev ts order current
  case "$harness" in pi|pi-signed) : ;; *) return 1 ;; esac
  [ ! -e "$state/$id.busy-state.lock" ] || return 1
  current=$(fm_busy_current_gen "$state" "$id") || return 1
  order=$(fm_busy_stream_order_read "$state" "$id") || return 1
  snapshot=$(fm_busy_stream_record_read "$state/$id.model-stream") || return 1
  read -r gen request rev ts <<< "$snapshot"
  [ "$gen" = "$current" ] && [ "$order" = "$gen $request active" ] || return 1
  case "$(fm_busy_record_read "$state" "$id")" in 'busy pi-ext '*) : ;; *) return 1 ;; esac
  [ ! -e "$state/$id.busy-state.lock" ] &&
    [ "$(fm_busy_current_gen "$state" "$id")" = "$current" ] &&
    [ "$(fm_busy_stream_order_read "$state" "$id")" = "$order" ] &&
    [ "$(fm_busy_stream_record_read "$state/$id.model-stream")" = "$snapshot" ] || return 1
  printf '%s' "$snapshot"
}

fm_busy_model_progress_ts() {  # <state-dir> <id> <harness>
  local snapshot gen request rev ts current
  case "$3" in pi|pi-signed) : ;; *) return 1 ;; esac
  [ ! -e "$1/$2.busy-state.lock" ] || return 1
  current=$(fm_busy_current_gen "$1" "$2") || return 1
  snapshot=$(fm_busy_stream_record_read "$1/$2.model-progress") || return 1
  read -r gen request rev ts <<< "$snapshot"
  [ "$gen" = "$current" ] && [ ! -e "$1/$2.busy-state.lock" ] &&
    [ "$(fm_busy_current_gen "$1" "$2")" = "$current" ] || return 1
  printf '%s' "$ts"
}

# fm_busy_token_valid: conservative token charset shared by gen, source, and
# event fields. Anything else is malformed.
fm_busy_token_valid() {  # <value>
  case "${1:-}" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# fm_busy_current_gen: the task's armed gen token, or failure when the busy
# contract has never been armed for this task.
fm_busy_current_gen() {  # <state-dir> <id>
  local gen_file gen
  gen_file=$(fm_busy_gen_path "$1" "$2")
  [ -f "$gen_file" ] || return 1
  IFS= read -r gen < "$gen_file" 2>/dev/null || gen=
  fm_busy_token_valid "$gen" || return 1
  printf '%s' "$gen"
}

# fm_busy_sources_for_harness: the semantic sources trusted to classify a
# task recorded with <harness>. One line, space-separated, possibly empty.
# The firstmate-owned sources are appended for every converted adapter.
# Grok, muse, cursor, and codex deliberately trust nothing: none has a semantic
# WRITER, so none is armed, and each reads its live source on demand in the
# classifier (grok's rendered tail, the others' own session files) rather than
# through a stored record. Listing a source here without a writer that can clear it would seed a
# busy record nothing could ever settle.
fm_busy_sources_for_harness() {  # <harness>
  local adapter=
  case "${1:-}" in
    claude*) adapter=claude-hook ;;
    opencode*) adapter=opencode-plugin ;;
    gemini*) adapter=gemini-hook ;;
    devin) adapter=devin-hook ;;
    cortex) adapter=cortex-hook ;;
    abacusai) adapter='abacusai-hook abacusai-screen' ;;
    hermes) adapter=hermes-hook ;;
    commandcode) adapter=commandcode-mod ;;
    polytoken) adapter=polytoken-hook ;;
    kiro) adapter=kiro-hook ;;
    pi|pi-signed) adapter=pi-ext ;;
    omp) adapter=omp-ext ;;
    kimi*)
      fm_busy_kimi_verified || { printf ''; return 0; }
      adapter='kimi-wire kimi-hook'
      ;;
    *) printf ''; return 0 ;;
  esac
  printf '%s fm-spawn fm-interrupt fm-recovery' "$adapter"
}

fm_busy_source_trusted() {  # <harness> <source>
  local trusted
  trusted=$(fm_busy_sources_for_harness "$1")
  case " $trusted " in
    *" $2 "*) return 0 ;;
  esac
  return 1
}

# fm_busy_record_read: parse and validate state/<id>.busy-state against the
# armed gen. Prints "<state> <source> <event> <seq>" for a valid record.
# Non-zero returns name the reason on stdout instead:
#   missing      no record file (or no armed gen and no record)
#   malformed    unparseable line, bad tokens, or a missing armed gen for an
#                existing record
#   gen-mismatch a record from a stale incarnation
fm_busy_record_read() {  # <state-dir> <id>
  local state=$1 id=$2 rec gen line extra ver f
  local r_gen='' r_seq='' r_state='' r_source='' r_event='' r_ts=''
  rec=$(fm_busy_record_path "$state" "$id")
  if [ ! -f "$rec" ]; then
    printf 'missing'
    return 1
  fi
  if ! gen=$(fm_busy_current_gen "$state" "$id"); then
    # A record without an armed gen has no incarnation to bind to.
    printf 'malformed'
    return 1
  fi
  # shellcheck disable=SC2034 # extra exists only to prove the record is one line
  { IFS= read -r line && ! IFS= read -r extra; } < "$rec" 2>/dev/null || {
    printf 'malformed'
    return 1
  }
  # `read -a` rather than `set --`: it never glob-expands a field and never
  # touches the caller's positional parameters or shell options.
  local -a busy_fields
  IFS=' ' read -r -a busy_fields <<< "$line"
  ver=${busy_fields[0]:-}
  [ "$ver" = "$FM_BUSY_LIB_VERSION" ] || { printf 'malformed'; return 1; }
  for f in "${busy_fields[@]:1}"; do
    case "$f" in
      gen=*) r_gen=${f#gen=} ;;
      seq=*) r_seq=${f#seq=} ;;
      state=*) r_state=${f#state=} ;;
      source=*) r_source=${f#source=} ;;
      event=*) r_event=${f#event=} ;;
      ts=*) r_ts=${f#ts=} ;;
      *) printf 'malformed'; return 1 ;;
    esac
  done
  fm_busy_token_valid "$r_gen" || { printf 'malformed'; return 1; }
  fm_busy_token_valid "$r_source" || { printf 'malformed'; return 1; }
  fm_busy_token_valid "$r_event" || { printf 'malformed'; return 1; }
  case "$r_seq" in ''|*[!0-9]*) printf 'malformed'; return 1 ;; esac
  case "$r_ts" in ''|*[!0-9]*) printf 'malformed'; return 1 ;; esac
  case "$r_state" in busy|idle|unknown) : ;; *) printf 'malformed'; return 1 ;; esac
  if [ "$r_gen" != "$gen" ]; then
    printf 'gen-mismatch'
    return 1
  fi
  printf '%s %s %s %s' "$r_state" "$r_source" "$r_event" "$r_seq"
}

# ---------------------------------------------------------------------------
# muse session-log busy source
#
# muse persists an append-only session event log per session at
# <sessions-root>/YYYY/MM/DD/<session-uuid>/session.jsonl, and brackets every
# submitted turn with one run lifecycle pair. Verified live on muse
# 0.1.0-R708.1 across completed, interrupted, and killed-mid-turn turns:
#   {"payload":{"kind":"run","run_id":"<uuid>","event":{"kind":"started",...
#   {"payload":{"kind":"run","run_id":"<uuid>","event":{"kind":"terminal",
#     "terminal":"completed"|"cancelled",...
# An Escape interrupt closes its run with terminal=cancelled, so unlike Claude's
# Stop hook this source covers the interrupt path itself. Any later
# run_retracted records follow the terminal rather than replacing it.
#
# Both halves of the fold are trusted. An open run is positive proof a turn is
# in flight, and a settled log is idle: the credentialed multi-step smoke showed
# one run pair spans a whole multi-step turn, including an Escape interrupt that
# closes the run with terminal=cancelled instead of continuing the turn in
# another run. This gives the settled log the same idle trust as the Claude and
# Pi push sources. A version allowlist would be false precision and a maintenance
# treadmill for an auto-updating vendor binary: busy classification receives
# only the normalized muse harness identity, while session metadata records
# semver 0.1.0 plus a build SHA that cannot be matched against it. Resolution
# failures - no sidecar, no matching log, an unreadable or run-free log - remain
# unknown because those prove nothing about the turn either way. See
# docs/verification/muse.md for the evidence.
# fm_busy_muse_binding_path: the per-task sidecar fm-spawn writes so the
# classifier binds a pane to its session log without re-deriving muse's data
# directory. It records sessions_root=<abs>, workspace_root=<abs>, one
# binding_id=<token>, and one prior_log=<abs> for each matching main log that
# predates this pane.
fm_busy_muse_binding_path() {  # <state-dir> <id>
  printf '%s/%s.muse-session' "$1" "$2"
}

fm_busy_muse_cache_path() {  # <state-dir> <id>
  printf '%s/%s.muse-session-current' "$1" "$2"
}

# fm_busy_muse_binding_field: read one field from the sidecar, or fail.
fm_busy_muse_binding_field() {  # <state-dir> <id> <key>
  local path line key=$3
  path=$(fm_busy_muse_binding_path "$1" "$2")
  [ -f "$path" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key="*)
        line=${line#"$key="}
        [ -n "$line" ] || return 1
        printf '%s' "$line"
        return 0
        ;;
    esac
  done < "$path"
  return 1
}

# fm_busy_muse_matching_logs: every MAIN session log whose recorded
# workspace_root is this task's worktree. The depth bounds are what exclude
# muse's own native sub-agent logs, which live one directory deeper under
# subagent/<child-session-id>/session.jsonl and carry their own independent run
# lifecycle - folding a child's log would report the parent busy long after the
# parent's turn ended.
fm_busy_muse_matching_logs() {  # <sessions-root> <workspace-root>
  local root=$1 ws=$2
  [ -d "$root" ] || return 1
  command -v node >/dev/null 2>&1 || return 1
  node - "$root" "$ws" <<'NODE'
const fs = require("fs");
const path = require("path");
const [root, workspace] = process.argv.slice(2);

function directories(parent) {
  try {
    return fs.readdirSync(parent, { withFileTypes: true })
      .filter((entry) => entry.isDirectory())
      .map((entry) => path.join(parent, entry.name));
  } catch {
    return [];
  }
}

function metadataWorkspace(file) {
  let descriptor;
  try {
    descriptor = fs.openSync(file, "r");
    const buffer = Buffer.alloc(65536);
    const length = fs.readSync(descriptor, buffer, 0, buffer.length, 0);
    const newline = buffer.indexOf(10, 0);
    if (newline < 0 || newline >= length) return null;
    const record = JSON.parse(buffer.subarray(0, newline).toString("utf8"));
    return record?.payload?.record?.workspace_root ?? null;
  } catch {
    return null;
  } finally {
    if (descriptor !== undefined) fs.closeSync(descriptor);
  }
}

for (const year of directories(root)) {
  for (const month of directories(year)) {
    for (const day of directories(month)) {
      for (const session of directories(day)) {
        const file = path.join(session, "session.jsonl");
        try {
          if (!fs.lstatSync(file).isFile()) continue;
        } catch {
          continue;
        }
        if (metadataWorkspace(file) === workspace) process.stdout.write(`${file}\n`);
      }
    }
  }
}
NODE
}

fm_busy_muse_binding_has_prior_log() {  # <state-dir> <id> <session-log>
  local path line
  path=$(fm_busy_muse_binding_path "$1" "$2")
  [ -f "$path" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    [ "$line" = "prior_log=$3" ] && return 0
  done < "$path"
  return 1
}

fm_busy_muse_cache_field() {  # <state-dir> <id> <key>
  local path line key=$3
  path=$(fm_busy_muse_cache_path "$1" "$2")
  [ -f "$path" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key="*)
        line=${line#"$key="}
        [ -n "$line" ] || return 1
        printf '%s' "$line"
        return 0
        ;;
    esac
  done < "$path"
  return 1
}

fm_busy_muse_main_log_path_valid() {  # <sessions-root> <session-log>
  local root=${1%/} log=$2 rel year month day session leaf
  while :; do
    case "$root" in
      *'//'*) root=${root//\/\//\/} ;;
      *) break ;;
    esac
  done
  [ -n "$root" ] && [ -f "$log" ] && [ ! -L "$log" ] || return 1
  case "$log" in
    "$root"/*) rel=${log#"$root"/} ;;
    *) return 1 ;;
  esac
  year=${rel%%/*}; rel=${rel#*/}
  month=${rel%%/*}; rel=${rel#*/}
  day=${rel%%/*}; rel=${rel#*/}
  session=${rel%%/*}; leaf=${rel#*/}
  [ -n "$year" ] && [ -n "$month" ] && [ -n "$day" ] && [ -n "$session" ] \
    && [ "$leaf" = session.jsonl ]
}

fm_busy_muse_namespace_day() {  # <sessions-root>
  printf '%s/%s' "${1%/}" "$(date '+%Y/%m/%d')"
}

fm_busy_muse_namespace_signature() {  # <day-directory>
  local first first_signature manifest='' path paths signature
  if [ ! -d "$1" ]; then
    printf '%s' missing
    return 0
  fi
  paths=$(find "$1" -mindepth 2 -maxdepth 2 -type f -name session.jsonl -print 2>/dev/null) \
    || return 1
  paths=$(printf '%s\n' "$paths" | LC_ALL=C sort) || return 1
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    first=$(sed -n '1p' "$path") || return 1
    first_signature=$(printf '%s' "$first" | cksum | awk '{ print $1 ":" $2 }') || return 1
    manifest="${manifest}${path}:${first_signature}
"
  done <<EOF
$paths
EOF
  signature=$(printf '%s' "$manifest" | cksum | awk '{ print $1 ":" $2 }') || return 1
  [ -n "$signature" ] || return 1
  printf '%s' "$signature"
}

fm_busy_muse_cached_session_log() {  # <state-dir> <id> <root> <binding-id>
  local cache_binding log cache_day cache_signature day signature
  [ -n "$4" ] || return 1
  cache_binding=$(fm_busy_muse_cache_field "$1" "$2" binding_id) || return 1
  [ "$cache_binding" = "$4" ] || return 1
  log=$(fm_busy_muse_cache_field "$1" "$2" session_log) || return 1
  fm_busy_muse_main_log_path_valid "$3" "$log" || return 1
  fm_busy_muse_binding_has_prior_log "$1" "$2" "$log" && return 1
  cache_day=$(fm_busy_muse_cache_field "$1" "$2" namespace_day) || return 1
  cache_signature=$(fm_busy_muse_cache_field "$1" "$2" namespace_signature) || return 1
  day=$(fm_busy_muse_namespace_day "$3") || return 1
  [ "$cache_day" = "$day" ] || return 1
  signature=$(fm_busy_muse_namespace_signature "$day") || return 1
  [ "$cache_signature" = "$signature" ] || return 1
  printf '%s' "$log"
}

fm_busy_muse_cache_session_log() {  # <state-dir> <id> <binding-id> <session-log> <namespace-day> <namespace-signature>
  local cache tmp current
  [ -n "$3" ] || return 0
  current=$(fm_busy_muse_binding_field "$1" "$2" binding_id) || return 1
  [ "$current" = "$3" ] || return 1
  cache=$(fm_busy_muse_cache_path "$1" "$2")
  tmp="$cache.tmp.$$"
  {
    printf 'binding_id=%s\n' "$3"
    printf 'session_log=%s\n' "$4"
    printf 'namespace_day=%s\n' "$5"
    printf 'namespace_signature=%s\n' "$6"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f -- "$tmp" "$cache"
}

# fm_busy_muse_session_log: the one matching MAIN session log that did not
# exist when fm-spawn created this pane's binding. Multiple candidates are
# ambiguous and fail closed rather than guessing which pane owns either log.
fm_busy_muse_session_log() {  # <state-dir> <id>
  local root ws binding_id='' candidate selected='' cache namespace_day namespace_before namespace_after
  root=$(fm_busy_muse_binding_field "$1" "$2" sessions_root) || return 1
  ws=$(fm_busy_muse_binding_field "$1" "$2" workspace_root) || return 1
  binding_id=$(fm_busy_muse_binding_field "$1" "$2" binding_id 2>/dev/null || true)
  if cache=$(fm_busy_muse_cached_session_log "$1" "$2" "$root" "$binding_id"); then
    printf '%s' "$cache"
    return 0
  fi
  rm -f "$(fm_busy_muse_cache_path "$1" "$2")"
  namespace_day=$(fm_busy_muse_namespace_day "$root") || return 1
  namespace_before=$(fm_busy_muse_namespace_signature "$namespace_day") || return 1
  while IFS= read -r candidate; do
    [ -n "$candidate" ] || continue
    fm_busy_muse_binding_has_prior_log "$1" "$2" "$candidate" && continue
    [ -z "$selected" ] || return 1
    selected=$candidate
  done <<EOF
$(fm_busy_muse_matching_logs "$root" "$ws")
EOF
  [ -n "$selected" ] || return 1
  namespace_after=$(fm_busy_muse_namespace_signature "$namespace_day") || return 1
  [ "$namespace_before" = "$namespace_after" ] || return 1
  fm_busy_muse_cache_session_log "$1" "$2" "$binding_id" "$selected" \
    "$namespace_day" "$namespace_after" || return 1
  printf '%s' "$selected"
}

fm_busy_muse_run_events() {  # <session-log>
  [ -f "$1" ] || return 1
  LC_ALL=C awk '
    BEGIN { OFS = "\t"; pre = "\"payload\":{\"kind\":\"run\",\"run_id\":\"" }
    {
      p = index($0, pre)
      if (p == 0) next
      rest = substr($0, p + length(pre))
      q = index(rest, "\"")
      if (q == 0) next
      rid = substr(rest, 1, q - 1)
      rest = substr(rest, q)
      head = "\",\"event\":{\"kind\":\""
      if (substr(rest, 1, length(head)) != head) next
      rest = substr(rest, length(head) + 1)
      q = index(rest, "\"")
      if (q == 0) next
      ev = substr(rest, 1, q - 1)
      terminal = ""
      if (ev == "terminal") {
        marker = "\"terminal\":\""
        p = index(rest, marker)
        if (p != 0) {
          value = substr(rest, p + length(marker))
          q = index(value, "\"")
          if (q != 0) terminal = substr(value, 1, q - 1)
        }
      }
      if (ev == "started" || ev == "terminal") print rid, ev, terminal
    }
  ' "$1"
}

# fm_busy_muse_run_state: fold one session log to busy|settled|none.
#   busy     at least one run started with no matching terminal
#   settled  every started run reached a terminal
#   none     the log holds no run lifecycle records at all
# The match is anchored on the exact structural prefix rather than a bare
# "kind":"terminal" search, because muse also emits nested "record":{"kind":
# "terminal"} cleanup-effect payloads that are NOT run terminals and would
# otherwise close a run that is still in flight.
fm_busy_muse_run_state() {  # <session-log>
  [ -f "$1" ] || return 1
  fm_busy_muse_run_events "$1" | LC_ALL=C awk -F '\t' '
    $2 == "started" { open[$1] = 1; seen = 1 }
    $2 == "terminal" { open[$1] = 0 }
    END {
      if (!seen) { print "none"; exit }
      for (rid in open) if (open[rid] == 1) { print "busy"; exit }
      print "settled"
    }
  '
}

fm_busy_muse_active_run_id() {  # <session-log>
  [ -f "$1" ] || return 1
  fm_busy_muse_run_events "$1" | LC_ALL=C awk -F '\t' '
    $2 == "started" { open[$1] = 1 }
    $2 == "terminal" { open[$1] = 0 }
    END {
      for (rid in open) {
        if (open[rid] != 1) continue
        active = rid
        count++
      }
      if (count != 1) exit 1
      print active
    }
  '
}

fm_busy_muse_run_terminal() {  # <session-log> <run-id>
  [ -f "$1" ] && [ -n "${2:-}" ] || return 1
  fm_busy_muse_run_events "$1" | LC_ALL=C awk -F '\t' -v wanted="$2" '
    $1 == wanted && $2 == "terminal" && $3 != "" { terminal = $3 }
    END {
      if (terminal == "") exit 1
      print terminal
    }
  '
}

# cursor conversation-transcript busy source
#
# cursor-agent persists an append-only JSONL transcript per conversation at
# <projects-root>/<workspace-slug>/agent-transcripts/<conversation-id>/<id>.jsonl
# and brackets every submitted turn. Verified live on cursor-agent
# 2026.08.11-e8db854:
#   {"role":"user", ...}                                    <- turn opens
#   {"role":"assistant", ...}                               <- work
#   {"type":"turn_ended","status":"success"}                <- turn closes
# An Escape interrupt closes the turn with status "aborted", so like muse's
# session log - and unlike Claude's Stop hook - this source covers the manual
# interrupt path. Nothing is installed and no trust grant is needed: cursor
# writes this transcript on its own.
#
# Resolution deliberately does NOT reconstruct cursor's workspace-slug directory
# name. That slug is a lossy transformation of the workspace path (separators
# collapse), so rebuilding it would be a guess that silently binds the wrong
# pane. cursor writes the exact absolute path into each project directory's
# .workspace-trusted, so the binding matches on that recorded value instead.
#
# fm_busy_cursor_binding_path: the per-task sidecar fm-spawn writes. It records
# projects_root=<abs>, workspace_root=<abs>, and one prior_conversation=<id> for
# each conversation that already existed for that workspace when this pane
# launched, so a relaunched task cannot fold its predecessor's transcript.
fm_busy_cursor_binding_path() {  # <state-dir> <id>
  printf '%s/%s.cursor-session' "$1" "$2"
}

fm_busy_cursor_binding_field() {  # <state-dir> <id> <key>
  local path value
  path=$(fm_busy_cursor_binding_path "$1" "$2")
  [ -f "$path" ] || return 1
  value=$(LC_ALL=C awk -F= -v k="$3" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$path")
  [ -n "$value" ] || return 1
  printf '%s' "$value"
}

# fm_busy_cursor_project_dir: the project directory whose recorded
# .workspace-trusted workspacePath is exactly <workspace-root>. Exact-match
# only: a prefix or slug comparison would bind a nested worktree to its parent.
fm_busy_cursor_project_dir() {  # <projects-root> <workspace-root>
  local root=$1 want=$2 marker dir path
  [ -d "$root" ] || return 1
  for marker in "$root"/*/.workspace-trusted; do
    [ -f "$marker" ] || continue
    path=$(LC_ALL=C sed -n 's/.*"workspacePath"[[:space:]]*:[[:space:]]*"\(.*\)".*/\1/p' "$marker" | head -1)
    [ -n "$path" ] || continue
    [ "$path" = "$want" ] || continue
    dir=${marker%/.workspace-trusted}
    printf '%s' "$dir"
    return 0
  done
  return 1
}

# fm_busy_cursor_transcript: the ONE transcript this pane owns, or failure.
# A conversation recorded as prior_conversation is excluded, so a relaunch in a
# reused worktree folds its own turn rather than the previous pane's. Requiring
# a UNIQUE remaining conversation is what keeps the binding honest: zero means
# no turn has been submitted yet and several means the pane cannot be told
# apart, and neither proves anything about the current turn.
fm_busy_cursor_transcript() {  # <state-dir> <id>
  local root workspace project dir conv found='' count=0 prior
  root=$(fm_busy_cursor_binding_field "$1" "$2" projects_root) || return 1
  workspace=$(fm_busy_cursor_binding_field "$1" "$2" workspace_root) || return 1
  project=$(fm_busy_cursor_project_dir "$root" "$workspace") || return 1
  prior=$(LC_ALL=C awk -F= '$1 == "prior_conversation" { sub(/^[^=]*=/, ""); print }' \
    "$(fm_busy_cursor_binding_path "$1" "$2")" 2>/dev/null)
  for dir in "$project"/agent-transcripts/*/; do
    [ -d "$dir" ] || continue
    conv=$(basename -- "${dir%/}")
    printf '%s\n' "$prior" | grep -Fqx "$conv" && continue
    [ -f "$dir$conv.jsonl" ] || continue
    found="$dir$conv.jsonl"
    count=$((count + 1))
  done
  [ "$count" = 1 ] && [ -n "$found" ] || return 1
  printf '%s' "$found"
}

# fm_busy_cursor_turn_state: fold the transcript into busy | settled | none.
# Lifecycle records are matched on top-level fields of structurally valid JSON,
# so a turn whose own text mentions turn_ended cannot close it.
fm_busy_cursor_turn_state() {  # <transcript>
  [ -f "$1" ] || return 1
  if command -v jq >/dev/null 2>&1; then
    LC_ALL=C jq -Rr '
      try (
        fromjson
        | if type == "object" and .type? == "turn_ended" then "close"
          elif type == "object" and .role? == "user" then "open"
          else "other"
          end
      ) catch "malformed"
    ' "$1"
  else
    LC_ALL=C awk '
      function ws(    c) {
        while (p <= n) {
          c = substr(line, p, 1)
          if (c != " " && c != "\t" && c != "\r") break
          p++
        }
      }
      function hex(c) {
        if (c >= "0" && c <= "9") return c + 0
        c = tolower(c)
        return index("abcdef", c) + 9
      }
      function string(    c, e, h, i, code, out) {
        if (substr(line, p, 1) != "\"") return 0
        p++; out = ""
        while (p <= n) {
          c = substr(line, p++, 1)
          if (c == "\"") { value = out; kind = "string"; return 1 }
          if (c ~ /[[:cntrl:]]/) return 0
          if (c != "\\") { out = out c; continue }
          if (p > n) return 0
          e = substr(line, p++, 1)
          if (e == "\"" || e == "\\" || e == "/") out = out e
          else if (e ~ /^[bfnrt]$/) out = out "?"
          else if (e == "u") {
            h = substr(line, p, 4)
            if (length(h) != 4 || h !~ /^[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]$/) return 0
            code = 0
            for (i = 1; i <= 4; i++) code = code * 16 + hex(substr(h, i, 1))
            out = out (code < 128 ? sprintf("%c", code) : "?")
            p += 4
          } else return 0
        }
        return 0
      }
      function number(    c) {
        if (substr(line, p, 1) == "-") p++
        c = substr(line, p, 1)
        if (c == "0") {
          p++
          if (substr(line, p, 1) ~ /^[0-9]$/) return 0
        } else if (c ~ /^[1-9]$/) {
          do { p++; c = substr(line, p, 1) } while (c ~ /^[0-9]$/)
        } else return 0
        if (substr(line, p, 1) == ".") {
          p++
          if (substr(line, p, 1) !~ /^[0-9]$/) return 0
          while (substr(line, p, 1) ~ /^[0-9]$/) p++
        }
        c = substr(line, p, 1)
        if (c == "e" || c == "E") {
          p++; c = substr(line, p, 1)
          if (c == "+" || c == "-") p++
          if (substr(line, p, 1) !~ /^[0-9]$/) return 0
          while (substr(line, p, 1) ~ /^[0-9]$/) p++
        }
        kind = "number"; value = ""
        return 1
      }
      function array(depth,    c) {
        p++; ws()
        if (substr(line, p, 1) == "]") { p++; return 1 }
        while (p <= n) {
          if (!json(depth + 1)) return 0
          ws(); c = substr(line, p, 1)
          if (c == "]") { p++; return 1 }
          if (c != ",") return 0
          p++; ws()
        }
        return 0
      }
      function object(depth,    c, key, vkind, vvalue, is_close, is_open) {
        p++; ws()
        if (substr(line, p, 1) == "}") { p++; kind = "object"; return 1 }
        while (p <= n) {
          if (!string()) return 0
          key = value; ws()
          if (substr(line, p, 1) != ":") return 0
          p++; ws()
          if (!json(depth + 1)) return 0
          vkind = kind; vvalue = value
          if (depth == 0 && key == "type") is_close = (vkind == "string" && vvalue == "turn_ended")
          if (depth == 0 && key == "role") is_open = (vkind == "string" && vvalue == "user")
          ws(); c = substr(line, p, 1)
          if (c == "}") {
            p++; kind = "object"; value = ""
            if (depth == 0) event = (is_close ? "close" : (is_open ? "open" : "other"))
            return 1
          }
          if (c != ",") return 0
          p++; ws()
        }
        return 0
      }
      function json(depth,    c, word) {
        ws(); c = substr(line, p, 1)
        if (c == "\"") return string()
        if (c == "{") return object(depth)
        if (c == "[") { kind = "array"; value = ""; return array(depth) }
        if (c == "-" || c ~ /^[0-9]$/) return number()
        word = substr(line, p)
        if (substr(word, 1, 4) == "true" || substr(word, 1, 4) == "null") { p += 4; kind = "literal"; value = ""; return 1 }
        if (substr(word, 1, 5) == "false") { p += 5; kind = "literal"; value = ""; return 1 }
        return 0
      }
      {
        line = $0; p = 1; n = length(line); event = "other"; kind = ""; value = ""
        valid = json(0); ws()
        print (valid && p > n ? event : "malformed")
      }
    ' "$1"
  fi | LC_ALL=C awk '
    $0 == "close" { open = 0; seen = 1; malformed = 0; next }
    $0 == "open" { open = 1; seen = 1; next }
    $0 == "malformed" { if (!open) malformed = 1; next }
    END {
      if (!seen || (!open && malformed)) { print "none"; exit }
      print (open ? "busy" : "settled")
    }
  '
}

# codex rollout busy source
#
# codex persists an append-only JSONL rollout per session at
# <sessions-root>/YYYY/MM/DD/rollout-<local time>-<session id>.jsonl. Its first
# record is session_meta (cwd, source, creation time) and every turn is
# bracketed by event_msg records. Verified live on codex-cli 0.166.0:
#   task_started   turn_id                         <- turn opens
#   task_complete  turn_id, error on a failed turn <- turn closes
#   turn_aborted   turn_id, reason                 <- an interrupt closes too
# (turn_started and turn_complete are the protocol's other names for the first
# two.) docs/verification/supervision.md owns the evidence.
#
# fm_busy_codex_binding_path: the per-task sidecar fm-spawn writes just before
# launch. It records sessions_root=<abs>, workspace_root=<physical abs>, and
# started_after=<UTC ISO time>, so a relaunch in the same directory cannot fold
# its predecessor's session.
fm_busy_codex_binding_path() {  # <state-dir> <id>
  printf '%s/%s.codex-session' "$1" "$2"
}

# fm_busy_codex_write_binding: bind a task to the session about to start.
fm_busy_codex_write_binding() {  # <state-dir> <id> <sessions-root> <workspace-root>
  local workspace
  workspace=$(cd "$4" 2>/dev/null && pwd -P) || return 1
  printf 'sessions_root=%s\nworkspace_root=%s\nstarted_after=%s\n' \
    "$3" "$workspace" "$(date -u +%Y-%m-%dT%H:%M:%S)" \
    >"$(fm_busy_codex_binding_path "$1" "$2")"
}

fm_busy_codex_binding_field() {  # <state-dir> <id> <key>
  local value
  value=$(LC_ALL=C awk -v k="$3" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' \
    "$(fm_busy_codex_binding_path "$1" "$2")" 2>/dev/null)
  [ -n "$value" ] || return 1
  printf '%s' "$value"
}

# fm_busy_codex_rollout: the ONE rollout file this pane owns, or failure. A
# candidate was written after the binding, and its session_meta names exactly
# this workspace, the terminal UI as its originator with a plain source (so a
# `codex exec` child or a subagent thread in the same directory never matches),
# and a creation time no earlier than the binding. The source value itself is
# not compared: the same terminal UI records "cli" when it runs embedded and
# "vscode" when it attaches to Codex's shared background server. Several candidates, for example after /new, cannot
# be told apart, so only a unique one answers.
fm_busy_codex_rollout() {  # <state-dir> <id>
  local root workspace after binding found
  command -v jq >/dev/null 2>&1 || return 1
  binding=$(fm_busy_codex_binding_path "$1" "$2")
  root=$(fm_busy_codex_binding_field "$1" "$2" sessions_root) || return 1
  workspace=$(fm_busy_codex_binding_field "$1" "$2" workspace_root) || return 1
  after=$(fm_busy_codex_binding_field "$1" "$2" started_after) || return 1
  [ -d "$root" ] || return 1
  # Only each file's first record is read, however long the session grew.
  found=$(find "$root/" -type f -name 'rollout-*.jsonl' -newer "$binding" \
    -exec awk 'FNR == 1 { printf "%s\t%s\n", FILENAME, $0; nextfile }' {} + 2>/dev/null \
    | LC_ALL=C grep -aF '"session_meta"' \
    | jq -Rr --arg workspace "$workspace" --arg after "$after" '
        index("\t") as $tab
        | .[:$tab] as $file
        | (try (.[$tab + 1:] | fromjson) catch null)
        | select(type == "object" and .type == "session_meta")
        | .payload
        | select(type == "object" and .cwd == $workspace
            and .originator == "codex-tui" and (.source | type) == "string"
            and (.timestamp | type) == "string" and .timestamp[:19] >= $after)
        | $file' 2>/dev/null) || return 1
  case "$found" in '' | *$'\n'*) return 1 ;; esac
  printf '%s' "$found"
}

# fm_busy_codex_turn_fold: fold one rollout into busy | settled | none. A turn
# that ended in an error prints settled<TAB><error code>: <first message line>.
# Only structurally valid top-level records count, so message text cannot open
# or close a turn. A close that names another turn, and a turn_context or a
# half-written record after the last close, mean the lifecycle was not
# understood: that is none, never settled.
fm_busy_codex_turn_fold() {  # <rollout-file>
  [ -f "$1" ] || return 1
  local size
  size=$(wc -c < "$1") || return 1
  size=$((size))
  # The records are read from one snapshot of the first $size bytes. A tail
  # that does not end in a newline is a record still being written, and it may
  # be cut before its type name ends, so the prefilter cannot see it: it is
  # passed on as a half-written record instead.
  { head -c "$size" "$1" \
      | LC_ALL=C grep -aE '"type":[[:space:]]*"(task_started|turn_started|task_complete|turn_complete|turn_aborted|turn_context)"'
    if [ "$size" -gt 0 ] && [ -n "$(tail -c +"$size" "$1" | head -c 1 | tr -d '\n')" ]; then
      printf '{\n'
    fi
  } | jq -Rrn '
      reduce (inputs | (try fromjson catch {type: "malformed"}) | select(type == "object")) as $record
        ({state: "none"};
          ($record.payload | if type == "object" then . else {} end) as $event
          | if $record.type == "malformed" or $record.type == "turn_context" then
              if .state == "busy" then . else {state: "none"} end
            elif $record.type != "event_msg" then .
            elif ($event.type | IN("task_started", "turn_started")) then
              {state: "busy", turn: $event.turn_id}
            elif ($event.type | IN("task_complete", "turn_complete", "turn_aborted")) then
              if .state == "busy" and .turn == $event.turn_id
              then {state: "settled", error: $event.error}
              else {state: "none"} end
            else . end)
      | if .state == "settled" and .error != null then
          (.error | if type == "object" then . else {message: tostring} end)
          | (.codex_error_info | if type == "object" then (keys[0] // "error")
              elif type == "string" then . else "error" end) as $code
          | (.message // "" | tostring | split("\n")[0] // "" | gsub("[[:cntrl:]]"; " ") | .[:160]) as $message
          | "settled\t\($code): \($message)"
        else .state end'
}

# fm_busy_codex_turn_error: why this task's last turn failed, as
# "<error code>: <message>", or failure when it did not end in an error.
fm_busy_codex_turn_error() {  # <state-dir> <id>
  local log fold
  log=$(fm_busy_codex_rollout "$1" "$2") || return 1
  fold=$(fm_busy_codex_turn_fold "$log" 2>/dev/null) || return 1
  case "$fold" in settled$'\t'?*) printf '%s' "${fold#*$'\t'}" ;; *) return 1 ;; esac
}

# fm_busy_grok_tail_busy: the Grok-only temporary rendered-tail fallback.
# Consumes the tail on stdin; 0 when Grok's verified busy signature matches.
# FM_BUSY_REGEX still globally overrides the signature, mirroring the
# historical operator escape hatch.
fm_busy_grok_tail_busy() {
  grep -v '^[[:space:]]*$' | tail -12 \
    | grep -qiE "${FM_BUSY_REGEX:-${FM_DELIVERY_GROK_BUSY_REGEX_DEFAULT:-Ctrl\\+c:cancel}}"
}

# fm_busy_rovo_tail_busy: the Rovo-only temporary rendered-tail fallback.
# Consumes the tail on stdin; 0 when Rovo's verified animated busy line
# matches (the "Rovo is thinking..." text rendered while a turn is running,
# verified live on rovo 202609.1.2; both observed glyph variants share this
# literal text). rovo has no turn-end hook - its eventHooks fire at tool
# granularity only - so this fallback, like Grok's, is the only source; it is
# never armed as a semantic writer (fm_busy_sources_for_harness trusts
# nothing for rovo). FM_BUSY_ROVO_REGEX overrides the signature.
fm_busy_rovo_tail_busy() {
  grep -v '^[[:space:]]*$' | tail -12 \
    | grep -qiE "${FM_BUSY_ROVO_REGEX:-Rovo is thinking}"
}

# fm_busy_agy_tail_busy: the AGY-only temporary rendered-tail fallback.
# Consumes the tail on stdin; 0 when AGY's verified busy signature matches:
# the `esc to cancel` token in the status row the TUI pins to the bottom of
# the pane while a turn runs (verified live on agy 1.2.0; the idle status row
# shows `? for shortcuts` instead). The `Generating...` spinner word that
# renders beside it is deliberately NOT matched: it is a free-floating output
# line, so ordinary worker output echoing the word would classify an idle
# worker as busy. agy exposes no hook surface, so this fallback is the only
# pane-side source; it is never armed as a semantic writer
# (fm_busy_sources_for_harness trusts nothing for agy).
fm_busy_agy_tail_busy() {
  grep -v '^[[:space:]]*$' | tail -12 \
    | grep -qiE 'esc[[:space:]]+to[[:space:]]+cancel'
}

# --- launch-prompt signatures (fm_busy_launch_prompt_parked) ----------------
#
# Each function consumes a captured pane tail on stdin (the caller's whole
# tail40, NOT reduced to the last 12 non-blank lines the way the Grok/Rovo/AGY
# busy footers above are): a bordered dialog box renders many short lines of
# pure border/padding (`│  ...  │`) that are NOT whitespace-only, so a 12-line
# non-blank reduction was verified live to push the box's own heading text
# (e.g. Gemini's "How would you like to authenticate for this project?")
# outside the window entirely, silently defeating the match. Matching the
# full capture avoids that trap; a signature is still best-effort exactly like
# the footer fallbacks - a screen taller than the capture can still scroll a
# signature out, so absence never proves the pane is NOT parked, only that
# this check cannot confirm it.

# fm_busy_claude_launch_prompt_tail: Claude's workspace-trust dialog
# ("Quick safety check: Is this a project you created or one you trust?",
# re-verified live on Claude Code 2.1.278, docs/verification/runtime-backends.md
# "Launch-prompt backstop signatures") and its separate external-CLAUDE.md-
# imports dialog ("Allow external CLAUDE.md file imports?", verified by
# disassembly, .agents/skills/harness-adapters/references/harness/claude.md
# "Hook trust" sibling section). fm-claude-trust.sh pre-registers both before
# launch; this is the backstop for when that registration did not take effect.
# Each dialog's own question text is paired with one of its own rendered
# option/footer lines, both required together: the question text alone is
# plausible self-referential prose a firstmate-repo worker could easily render
# on its own (fm-claude-trust.sh's header literally quotes both questions),
# but the option/footer pairing only ever renders inside the real dialog.
fm_busy_claude_launch_prompt_tail() {
  local buf
  buf=$(cat)
  if printf '%s' "$buf" | grep -qiE "${FM_BUSY_CLAUDE_TRUST_PROMPT_REGEX:-Quick safety check: Is this a project you created or one you trust\\?}" \
    && printf '%s' "$buf" | grep -qiE 'No, exit|Enter to confirm'; then
    return 0
  fi
  printf '%s' "$buf" | grep -qiE "${FM_BUSY_CLAUDE_IMPORTS_PROMPT_REGEX:-Allow external CLAUDE\\.md file imports\\?}" \
    && printf '%s' "$buf" | grep -qiE 'No, disable external imports|Yes, allow external imports'
}

# fm_busy_pi_launch_prompt_tail: Pi's project-trust dialog. Live-verified on
# pi 0.86.1 (2026-09-22) in a fresh untrusted worktree carrying a project-local
# .pi/extensions/ file (the shape a real ship/scout spawn always launches
# into): the rendered heading is "Trust project folder?" and its declining
# option is literally "Do not trust". An initial guess sourced only from the
# installed binary's UI strings ("Project trust", the internal panel-title
# component name, not this dialog's own rendered heading) was proven wrong by
# that live run and never matched the real screen - which is exactly why this
# class of check must be proven end to end rather than read off strings or a
# name. Matching BOTH the heading and "Do not trust" keeps this from firing on
# a worker's own prose that happens to use the common word "trust" alone.
# Covers omp too: it shares Pi's engine and the same project-trust gate.
fm_busy_pi_launch_prompt_tail() {
  local buf
  buf=$(cat)
  printf '%s' "$buf" | grep -qiE "${FM_BUSY_PI_LAUNCH_PROMPT_REGEX:-Trust project folder\\?}" \
    && printf '%s' "$buf" | grep -qiE 'Do not trust'
}

# Pi prints a credential error and /login advice when it rejects the first
# prompt before starting an agent run. Require both lines and consult this
# only for the untouched fm-spawn seed, so active-turn errors stay unchanged.
fm_busy_pi_launch_auth_tail() {  # <tail40>
  local buf
  buf=$(printf '%s\n' "$1" | awk 'NF' | tail -18)
  printf '%s\n' "$buf" | grep -qE '^[[:space:]]*Error: (No API key found for |Authentication failed for )' \
    && printf '%s\n' "$buf" | grep -qE "^[[:space:]]*(Use /login to log into a provider|Run '/login )"
}

# fm_busy_gemini_launch_prompt_tail: Gemini's workspace-trust dialog ("Do you
# trust the files in this folder?"), its first-run auth-method picker ("How
# would you like to authenticate for this project?"), and the credential
# entry it falls through to with no resolvable key ("Enter Gemini API Key").
# GEMINI_CLI_TRUST_WORKSPACE=true (fm-spawn.sh's launch template) already
# suppresses the first; the other two have no pre-registration and are the
# primary target of this backstop. The trust dialog and the auth-method picker
# were live-verified on gemini 0.60.0 in a credential-less scratch environment
# (docs/verification/runtime-backends.md "Launch-prompt backstop signatures"),
# and each question is paired with one of its own rendered option lines,
# required together, for the same reason as Claude's pairing above: the
# question text alone is plausible prose this very file's own comments could
# render. The auth-method picker's live capture is also what proved the
# full-capture match necessary: its heading renders more than 12 non-blank-
# looking lines above the bordered box's bottom border. The API-key entry
# screen is carried over from .agents/skills/harness-adapters/references/
# harness/gemini.md "Trust, and why the two documented options are not
# equivalent" rather than this guard's own live capture, and stays a single
# marker: it is reached only after actively selecting that auth method, so
# self-referential prose is a materially smaller risk there.
fm_busy_gemini_launch_prompt_tail() {
  local buf
  buf=$(cat)
  if printf '%s' "$buf" | grep -qiE "${FM_BUSY_GEMINI_TRUST_PROMPT_REGEX:-Do you trust the files in this folder\\?}" \
    && printf '%s' "$buf" | grep -qiE "Trust folder|Don't trust"; then
    return 0
  fi
  if printf '%s' "$buf" | grep -qiE "${FM_BUSY_GEMINI_AUTH_PROMPT_REGEX:-How would you like to authenticate for this project\\?}" \
    && printf '%s' "$buf" | grep -qiE 'Use Gemini API Key|No authentication method selected'; then
    return 0
  fi
  printf '%s' "$buf" | grep -qiE "${FM_BUSY_GEMINI_APIKEY_PROMPT_REGEX:-Enter Gemini API Key}"
}

# fm_busy_launch_prompt_parked: dispatch to the signature above for <harness>,
# or fail when this harness has none. Consumes the tail on stdin. Scoped to
# exactly the harnesses fm-spawn.sh arms with the fm-spawn busy source
# (claude*, opencode*, pi, pi-signed, omp, gemini) since only those can ever
# read a pinned "busy fm-spawn" record; codex and standalone Kimi are
# classified before a record is ever consulted, and opencode ships no
# trust dialog at all.
fm_busy_launch_prompt_parked() {  # <harness>
  case "${1:-}" in
    claude*) fm_busy_claude_launch_prompt_tail ;;
    pi | pi-signed | omp) fm_busy_pi_launch_prompt_tail ;;
    gemini) fm_busy_gemini_launch_prompt_tail ;;
    *) return 1 ;;
  esac
}

# fm_busy_classify: semantic classification for a task whose endpoint the
# caller has already established as present. Prints "<verdict> <source>":
# busy|idle|unknown plus the producing source (see header). Never probes
# process state, except that a codex pane whose agent has exited reads dead. <tail40> is optional pre-captured plain output: the grok,
# rovo, and agy arms capture it themselves when it is absent (or report
# unknown capture-failed if capture is unavailable). On Orca, agy reads the
# screen even if a tail is supplied, unless the caller marks it as rendered.
# The launch-prompt backstop below has no capture fallback of its own -
# without a supplied tail40 it is skipped entirely and a record still pinned
# at the fm-spawn seed keeps reading busy fm-spawn, unchanged.
fm_busy_classify() {  # <backend> <target> <harness> <id> <state-dir> [tail40] [rendered]
  local backend=$1 target=$2 harness=$3 id=$4 state=$5 tail40=${6-} tail_source=${7-}
  local out rc r_state r_source native log
  # t3code first: the T3 server reports the session status for claude and
  # codex alike. Native uncertainty must not fall through to a stale idle
  # record or a harness-specific fallback.
  if [ "$backend" = t3code ] && command -v fm_backend_busy_state >/dev/null 2>&1; then
    native=$(fm_backend_busy_state "$backend" "$target" 2>/dev/null || true)
    case "$native" in
      busy|idle|unknown)
        printf '%s t3code-native' "$native"
        return 0
        ;;
    esac
  fi
  case "$harness" in
    kimi*)
      if ! fm_busy_kimi_verified; then
        printf 'unknown kimi-unverified'
        return 0
      fi
      ;;
    codex*)
      # Semantic, on demand: fold this task's bound rollout file. Liveness comes
      # first because an open turn proves nothing once its process is gone. Every
      # unresolvable or unreadable outcome is unknown, never idle, and the
      # rendered `esc to interrupt` footer is deliberately NOT consulted.
      if command -v fm_backend_agent_state >/dev/null 2>&1 \
        && [ "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null)" = dead ]; then
        printf 'dead agent-exited'
        return 0
      fi
      if ! log=$(fm_busy_codex_rollout "$state" "$id"); then
        printf 'unknown codex-rollout'
        return 0
      fi
      out=$(fm_busy_codex_turn_fold "$log" 2>/dev/null) || out=
      case "${out%%$'\t'*}" in
        busy) printf 'busy codex-rollout' ;;
        settled) printf 'idle codex-rollout' ;;
        *) printf 'unknown codex-rollout' ;;
      esac
      return 0
      ;;
    cursor*)
      # Semantic, on demand: fold this task's bound conversation transcript. A
      # turn open past its last close is positive proof of a turn in flight and
      # a trailing turn_ended is a finished turn. Every other outcome - no
      # sidecar, no resolvable transcript, an unreadable or record-free file -
      # is unknown, never idle. The rendered `ctrl+c to stop` footer is
      # deliberately NOT consulted here; see the source note above.
      if ! log=$(fm_busy_cursor_transcript "$state" "$id"); then
        printf 'unknown cursor-transcript'
        return 0
      fi
      case "$(fm_busy_cursor_turn_state "$log" 2>/dev/null)" in
        busy) printf 'busy cursor-transcript' ;;
        settled) printf 'idle cursor-transcript' ;;
        *) printf 'unknown cursor-transcript' ;;
      esac
      return 0
      ;;
  esac
  out=$(fm_busy_record_read "$state" "$id") && rc=0 || rc=$?
  if [ "$rc" = 0 ]; then
    r_state=${out%% *}
    out=${out#* }
    r_source=${out%% *}
    if fm_busy_source_trusted "$harness" "$r_source"; then
      if [ "$r_state" = busy ] && [ "$r_source" = fm-spawn ] && [ -n "$tail40" ] \
        && printf '%s' "$tail40" | fm_busy_launch_prompt_parked "$harness"; then
        printf 'unknown launch-prompt'
      elif [ "$r_state" = busy ] && [ "$r_source" = fm-spawn ] && [ -n "$tail40" ] \
        && case "$harness" in pi|pi-signed) fm_busy_pi_launch_auth_tail "$tail40" ;; *) false ;; esac; then
        printf 'unknown launch-auth'
      else
        printf '%s %s' "$r_state" "$r_source"
      fi
    else
      printf 'unknown source-mismatch'
    fi
    return 0
  fi
  case "$out" in
    malformed|gen-mismatch)
      printf 'unknown %s' "$out"
      return 0
      ;;
  esac
  # No record at all. A native herdr, rex, or tern busy verdict is semantic
  # enough to trust for BUSY (streaming means a turn is running; rex trusts an
  # OSC 7501 working record only while its reporting process is still in the
  # block's foreground chain); native idle is narrower than turn state (a long
  # foreground tool call reads idle) and stays unknown here.
  case "$backend" in
    herdr|rex|tern)
      if command -v fm_backend_busy_state >/dev/null 2>&1; then
        native=$(fm_backend_busy_state "$backend" "$target" 2>/dev/null || true)
        if [ "$native" = busy ]; then
          printf 'busy %s-native' "$backend"
          return 0
        fi
      fi
      ;;
  esac
  case "$harness" in
    muse*)
      # Semantic, on demand: fold this task's bound session log. An open run is
      # positive proof of a turn in flight and a settled log is a finished turn.
      # Every other outcome - no sidecar, no matching log, an unreadable or
      # run-free log - is unknown, never idle.
      if ! log=$(fm_busy_muse_session_log "$state" "$id"); then
        printf 'unknown muse-session-log'
        return 0
      fi
      case "$(fm_busy_muse_run_state "$log" 2>/dev/null)" in
        busy) printf 'busy muse-session-log' ;;
        settled) printf 'idle muse-session-log' ;;
        *) printf 'unknown muse-session-log' ;;
      esac
      return 0
      ;;
    grok*)
      if [ -z "$tail40" ]; then
        if command -v fm_backend_capture >/dev/null 2>&1; then
          tail40=$(fm_backend_capture "$backend" "$target" 40 2>/dev/null) || {
            printf 'unknown capture-failed'
            return 0
          }
        else
          printf 'unknown capture-failed'
          return 0
        fi
      fi
      if printf '%s' "$tail40" | fm_busy_grok_tail_busy; then
        printf 'busy grok-regex'
      else
        printf 'idle grok-regex'
      fi
      return 0
      ;;
    rovo*)
      if [ -z "$tail40" ]; then
        if command -v fm_backend_capture >/dev/null 2>&1; then
          tail40=$(fm_backend_capture "$backend" "$target" 40 2>/dev/null) || {
            printf 'unknown capture-failed'
            return 0
          }
        else
          printf 'unknown capture-failed'
          return 0
        fi
      fi
      # This fallback is best-effort: a long turn can scroll the busy marker
      # out of the captured tail, so its absence means "can't tell," never
      # definitive idle - matching the muse and cursor arms above.
      if printf '%s' "$tail40" | fm_busy_rovo_tail_busy; then
        printf 'busy rovo-regex'
      else
        printf 'unknown rovo-regex'
      fi
      return 0
      ;;
    agy)
      if [ -z "$tail40" ] || { [ "$backend" = orca ] && [ "$tail_source" != rendered ]; }; then
        if command -v fm_backend_rendered_capture >/dev/null 2>&1; then
          tail40=$(fm_backend_rendered_capture "$backend" "$target" 40 2>/dev/null) || {
            printf 'unknown capture-failed'
            return 0
          }
        else
          printf 'unknown capture-failed'
          return 0
        fi
      fi
      # Best-effort like rovo: a long turn can scroll the busy marker out of
      # the captured tail, so its absence means "can't tell," never idle.
      if printf '%s' "$tail40" | fm_busy_agy_tail_busy; then
        printf 'busy agy-regex'
      else
        printf 'unknown agy-regex'
      fi
      return 0
      ;;
  esac
  printf 'unknown missing'
}

# fm_busy_classify_live: fm_busy_classify behind the one process-level
# override - a gone endpoint is dead, never busy. Requires fm-backend.sh to
# be sourced for fm_backend_target_exists.
fm_busy_classify_live() {  # <backend> <target> <harness> <id> <state-dir> [expected-label]
  local backend=$1 target=$2 harness=$3 id=$4 state=$5 label=${6-}
  if [ -z "$target" ]; then
    printf 'unknown no-target'
    return 0
  fi
  if ! fm_backend_target_exists "$backend" "$target" "$label" 2>/dev/null; then
    printf 'dead endpoint-gone'
    return 0
  fi
  fm_busy_classify "$backend" "$target" "$harness" "$id" "$state"
}

# fm_busy_classify_meta: classify a task from its recorded metadata, so every
# consumer resolves backend, target, and harness the same way instead of
# re-deriving them. Requires fm-backend.sh to be sourced. <tail40> is
# optional pre-captured plain output reused by the contract's rendered-text
# checks: the Grok/Rovo/AGY busy fallbacks and the launch-prompt backstop.
fm_busy_classify_meta() {  # <meta-file> <id> <state-dir> [tail40]
  local meta=$1 id=$2 state=$3 tail40=${4-} backend target harness
  [ -f "$meta" ] || { printf 'unknown missing'; return 0; }
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  harness=$(fm_meta_get "$meta" harness)
  if [ -z "$target" ]; then
    printf 'unknown no-target'
    return 0
  fi
  fm_busy_classify "$backend" "$target" "$harness" "$id" "$state" "$tail40"
}

# fm_busy_is_busy: boolean activity guard. T3 native uncertainty returns 0
# to defer delivery until idle is proven. Other unknown sources, idle, and
# dead return 1.
fm_busy_is_busy() {  # <backend> <target> <harness> <id> <state-dir> [tail40]
  local verdict
  verdict=$(fm_busy_classify "$@")
  case "$verdict" in
    busy\ *|unknown\ t3code-native) return 0 ;;
    *) return 1 ;;
  esac
}
