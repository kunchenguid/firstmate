#!/usr/bin/env bash
# fm-control-lib.sh - the ONE executable owner of firstmate's agent lifecycle
# CONTROL-PLANE mechanics.
#
# Data plane vs control plane (captain-approved root architecture, 2026-07-13).
# bin/fm-send.sh is the DATA plane: conversational text for the agent to read,
# always routing-marked for a kind=secondmate target so the reply comes back
# through the status path. That marking is exactly right for a message and
# exactly wrong for a lifecycle command: a marked "/quit" arrives as ordinary
# chat ("[fm-from-firstmate] /quit") that the agent reasons ABOUT instead of
# executing. bin/fm-control.sh is the CONTROL plane: allowlisted lifecycle
# verbs addressed to an exact task id, with the per-harness mechanics owned
# here rather than improvised per harness in agent prose.
#
# This file owns two capability tables, reads a third, and owns their pure
# artifact-path tables, plus ONE named exception to that purity -
# fm_control_endpoint_absence_verdict, the single owner of the per-backend
# endpoint-absence proof, which does run backend reads. The Claude session
# readers and the phase profile lookup near the end read files and process
# liveness but change nothing. Everything else has no side effects, runs no
# backend command, and reads no state, so sourcing this file is still free and
# the tables can be read by a test as a pure contract:
#
#   1. Verb allowlist. There is no arbitrary-text and no generic raw-key entry
#      point on the control plane; a caller either names an allowlisted verb or
#      is refused. The `phase` verb's own tables (its phase names and the
#      harnesses that can switch model in place of a fresh session) live here
#      too.
#   2. Per-harness control mechanics: which key interrupts a running turn, how
#      many times it must be sent, whether the composer needs clearing after
#      that key, which adapter-owned cancellation acknowledgement is observable,
#      which command exits the agent, and which task kinds the adapter is
#      verified to run. These are the empirically verified facts previously
#      carried only in the harness-adapters skill's per-adapter tables; that
#      skill now points here so one executable owner holds them, and
#      bin/fm-send.sh's --key path reads the same table rather than a second
#      copy of it.
#   3. Per-backend capability: which named keys a runtime backend can deliver,
#      whether the backend has a recovery-grade agent-state classifier
#      (bin/fm-backend.sh's fm_backend_agent_state) able to PROVE that an agent
#      stopped, and whether it supports exit and relaunch. These read the
#      backend's answers in bin/fm-backend.sh's capability table
#      (fm_backend_capability). A verb whose postcondition cannot be proven on
#      the recorded backend is refused rather than performed blind.
#
# `resume` is deliberately NOT a verb: it is not deterministic across the
# verified adapters (docs/agent-control.md owns the per-adapter resume facts).
# `relaunch` uses the brief on disk rather than a harness-private session as
# its durable instruction. The relaunch-time exception is
# fm_control_relaunch_resume_flag below: a reference the endpoint's runtime
# bound as its status authority is returned to a replacement with that adapter.

# The complete control-plane verb allowlist, one per line.
fm_control_verbs() {
  cat <<'EOF'
interrupt
exit
relaunch
phase
EOF
}

fm_control_verb_allowed() {  # <verb>
  case "${1-}" in
    interrupt|exit|relaunch|phase) return 0 ;;
  esac
  return 1
}

# The phases the `phase` verb can move a ship worker into, one per line.
# `landing` begins once the worker has reported its PR or ready branch: what
# is left is CI, review-bot follow-up, and waiting on the merge decision.
fm_control_phases() {
  printf '%s\n' landing
}

fm_control_phase_known() {  # <phase>
  case "${1-}" in
    landing) return 0 ;;
  esac
  return 1
}

# Which adapters can take a phase model switch. The switch must keep the
# worker's conversation, so it needs a verified way to reopen that exact
# conversation on a new model without a side effect outside the task. Claude
# has one: `claude --resume <session-id> --model <m> --effort <e>` keeps the
# session id and transcript and writes no user setting, whereas an in-session
# `/model <m>` also saves <m> as the user's default for every new Claude
# session (docs/verification/runtime-backends.md "Claude phase model switch").
# Every other adapter reports the switch unsupported and keeps its model.
fm_control_phase_harness_supported() {  # <harness>
  case "${1-}" in
    claude) return 0 ;;
  esac
  return 1
}

# The harnesses whose control mechanics are verified. Mirrors AGENTS.md
# section 4's verified-adapter list; an unverified adapter is refused rather
# than guessed at, exactly as a spawn on it would be.
fm_control_harnesses() {
  printf '%s\n' claude codex opencode pi pi-signed grok kimi cursor gemini muse rovo omp agy devin commandcode polytoken cortex kiro hermes abacusai quarscope
}

fm_control_harness_supported() {  # <harness>
  local harness found=1
  while read -r harness; do
    [ "$harness" = "${1-}" ] && found=0
  done < <(fm_control_harnesses)
  return "$found"
}

# The verified adapter a RECORDED harness value belongs to. Every table below
# is keyed by the exact verified adapter name, but a task launched from a raw
# command records the command's basename instead (bin/fm-spawn.sh derives
# harness= that way), which is why the spawn adapters match `claude*`, `muse*`,
# and friends. This is the one place that prefix rule is stated. `pi` and
# `pi-signed` are exact because a `pi*` prefix would swallow the signed adapter,
# `omp` is exact because an `omp*` prefix would claim unrelated commands, `agy`
# is exact for the same reason on an even shorter name, `devin` and
# `commandcode` are exact as well, `kiro` is exact because a `kiro*` prefix has no verified variant to admit, and an unrecognized value returns nonzero rather than being guessed into a family.
fm_control_harness_family() {  # <recorded-harness>
  case "${1-}" in
    pi) printf 'pi' ;;
    pi-signed) printf 'pi-signed' ;;
    omp) printf 'omp' ;;
    agy) printf 'agy' ;;
    devin) printf 'devin' ;;
    commandcode) printf 'commandcode' ;;
    polytoken) printf 'polytoken' ;;
    cortex) printf 'cortex' ;;
    hermes) printf 'hermes' ;;
    abacusai) printf 'abacusai' ;;
    quarscope) printf 'quarscope' ;;
    kiro) printf 'kiro' ;;
    claude*) printf 'claude' ;;
    codex*) printf 'codex' ;;
    opencode*) printf 'opencode' ;;
    grok*) printf 'grok' ;;
    kimi*) printf 'kimi' ;;
    cursor*) printf 'cursor' ;;
    gemini*) printf 'gemini' ;;
    muse*) printf 'muse' ;;
    rovo*) printf 'rovo' ;;
    *) return 1 ;;
  esac
}

# Which task kinds an adapter is verified to run. muse, gemini, rovo, devin,
# commandcode, polytoken, cortex, kiro, abacusai, and quarscope are
# crewmate/scout adapters only: none has a primary supervision protocol.
# hermes and quarscope are refused for primary and secondmate; the rest are
# refused as secondmates by bin/fm-spawn.sh. The control plane asks this BEFORE
# it stops anything, so an incompatible relaunch target is refused while the
# current agent is still running rather than after it has been stopped.
fm_control_harness_supports_kind() {  # <harness> <kind>
  local harness=${1-} kind=${2-}
  fm_control_harness_supported "$harness" || return 1
  case "$harness" in
    hermes|quarscope) case "$kind" in ship|scout) ;; *) return 1 ;; esac ;;
    muse|gemini|rovo|devin|commandcode|polytoken|cortex|kiro|abacusai) [ "$kind" != secondmate ] || return 1 ;;
  esac
  return 0
}

# Pre-stop launch preconditions shared by the launch owner (bin/fm-spawn.sh)
# and fm-control's relaunch preflight. Prints the resolved executable for an
# adapter that has one, or nothing.
fm_control_harness_launch_preflight() {  # <harness> <backend> <config-dir>
  local harness=${1-} backend=${2-} config=${3-} bin
  case "$harness" in
    quarscope)
      [ "$backend" = tmux ] || {
        echo "error: quarscope is verified on the tmux backend only; backend=$backend is unsupported" >&2
        return 1
      }
      if [ -e "$config/launch-env-allowlist" ] || [ -L "$config/launch-env-allowlist" ]; then
        echo "error: quarscope cannot launch under config/launch-env-allowlist: its lifecycle and backend environment have not been verified under env -i. Remove that file or select another harness." >&2
        return 1
      fi
      bin=$(command -v quarscope-harness 2>/dev/null || command -v quarscope 2>/dev/null || true)
      [ -n "$bin" ] || {
        echo "error: quarscope-harness executable not found on PATH" >&2
        return 1
      }
      printf '%s\n' "$bin"
      ;;
  esac
  return 0
}

# Which transport a harness's interrupt verb rides: `rest` for a typed API
# call, `key` for the keyplane sequence the tables below describe. polytoken
# is the one rest adapter: its TUI has NO interrupt chord at all (verified
# live on 0.8.19 through the full `print tui-command-actions` inventory:
# `submit-prompt` is the only Enter action in Prompt scope, a single Escape
# does nothing in Prompt scope, and Escape Escape opens the rewind picker),
# so an interrupt MUST be POST /turn/cancel on the session daemon, and the
# keyplane tables below deliberately refuse it so nothing can improvise a
# key. Every other verified harness interrupts through the keyplane.
fm_control_interrupt_transport() {  # <harness>
  case "${1-}" in
    polytoken) printf 'rest' ;;
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|cursor|gemini|muse|rovo|agy|devin|commandcode|hermes|abacusai|quarscope) printf 'key' ;;
    *) return 1 ;;
  esac
}

# The key that cancels a running turn. Escape for every adapter except grok,
# whose Esc only moves focus to the scrollback; grok cancels on Ctrl+C.
# gemini names its own key in the running turn's status row
# (`(esc to cancel, <n>s)`), and a single Escape was verified to cancel it.
# rovo cancels on a single Escape too, printing "Agent cancelled" (verified,
# 202609.1.2). agy cancels on a single Escape, printing the Interrupted row
# with an idle composer and no repollution (verified live, agy 1.2.0 through
# Herdr). omp (Oh My Pi) shares Pi's single Escape, empty composer
# afterwards, and /quit exit (verified omp 18.1.2 in a PTY, re-verified 18.1.11
# through Herdr). kiro cancels on a single Escape, printing a `Cancelled ...`
# row with an idle composer and no repollution (verified live, kiro-cli 2.21.4).
# cortex cancels on a single Escape, printing the Interrupted row
# with an idle composer and firing its Stop hook; an Escape pressed on an idle
# composer does nothing (verified live, cortex 1.1.104).
# abacusai cancels on a single Escape (Ctrl+C acts the same), printing
# `Interrupted by user` with an idle composer and firing NO hook at all; one
# Escape on an idle, empty composer does nothing visible, while a second
# opens the `Rewind to an earlier point` picker (verified live, abacusai
# 2.10.23), so it gets one press and fm-control reads the screen afterwards.
# QuarScope's TUI cancels its active turn on one Escape and ignores a lone
# Escape while idle, so it also gets one press with no screen-settle debt.
fm_control_interrupt_key() {  # <harness>
  case "${1-}" in
    claude|codex|opencode|pi|pi-signed|omp|kimi|cursor|gemini|muse|rovo|agy|devin|commandcode|cortex|kiro|hermes|abacusai|quarscope) printf 'Escape' ;;
    grok) printf 'C-c' ;;
    *) return 1 ;;
  esac
}

# How many times the interrupt key must be delivered. OpenCode, Devin and Hermes
# need a double Escape; every other verified adapter interrupts on a single press. Command Code
# cancels a running turn on one Escape (verified live, Command Code 1.74.1), and a
# second press is exactly what opens its rewind picker, so it gets one.
fm_control_interrupt_repeat() {  # <harness>
  case "${1-}" in
    opencode|devin|hermes) printf '2' ;;
    claude|codex|pi|pi-signed|omp|grok|kimi|cursor|gemini|muse|rovo|agy|commandcode|cortex|kiro|abacusai|quarscope) printf '1' ;;
    *) return 1 ;;
  esac
}

# The rendered proof, read from the visible viewport between presses, that the
# first interrupt press landed on a RUNNING turn; empty when the adapter sends
# its presses blind. Devin needs it because the same fast double Escape that
# cancels a running turn opens its /revert "Revert to step" picker on an idle
# agent, where a later Enter reverts file changes. One Escape on a running turn
# renders `esc again to interrupt` for about three seconds, while an idle agent
# renders nothing, so the second press is sent only after that proof and never
# sooner than fm_control_interrupt_press_gap: an unproven arm sends nothing
# more. Verified live on devin 3000.11.1: an idle pair opened the picker at a
# 0.05-0.1 s gap and did not at 0.15 s or more, and a running turn cancelled
# with a 0.6 s gap.
fm_control_interrupt_arm_signal() {  # <harness>
  case "${1-}" in
    devin) printf '%s' 'esc again to interrupt' ;;
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|cursor|gemini|muse|rovo|agy|commandcode|cortex|kiro|hermes|abacusai|quarscope) ;;
    *) return 1 ;;
  esac
}

# The minimum seconds between two presses of an armed interrupt: several times
# Devin's observed idle double-tap window, well inside its three-second armed
# window. A turn that ends between the presses therefore cannot pair them.
# Command Code sends one press, so its gap is only the settle before the hazard
# read below: long enough for a rewind picker a stray earlier Escape paired with
# this press to render (its idle double-tap opened the picker at a 0.3 s gap and
# did not at 0.6 s, Command Code 1.74.1).
fm_control_interrupt_press_gap() {  # <harness>
  case "${1-}" in
    devin|commandcode|abacusai) printf '0.5' ;;
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|cursor|gemini|muse|rovo|agy|cortex|kiro|hermes|quarscope) printf '0.2' ;;
    *) return 1 ;;
  esac
}

# A rendered surface that a mistimed interrupt press can open and that must be
# dismissed with one more interrupt key before anything else is typed; empty
# when the adapter has none. Devin's revert picker is recognized by either of
# two independent rows, its `Revert to step:` title or its `↵ revert` footer,
# and Escape cancels it without reverting (verified live, devin 3000.11.1).
# Command Code opens its Rewind checkpoint picker on two Escapes within about
# half a second on an idle agent, where Enter restores a checkpoint; it is
# recognized by its `Select a checkpoint to restore your session` subtitle or its
# `Press Enter to select · Esc to cancel` footer, and one Escape closes it
# without restoring (verified live, Command Code 1.74.1).
fm_control_interrupt_hazard_signal() {  # <harness>
  case "${1-}" in
    devin) printf '%s' 'Revert to step:|↵ revert' ;;
    commandcode) printf '%s' 'Select a checkpoint to restore your session|Press Enter to select · Esc to cancel' ;;
    # abacusai opens its Rewind picker on a second Escape on an idle, empty
    # composer, where Enter can restore code; it is recognized by its `Rewind
    # to an earlier point` title or its `Enter choose · Esc cancel` footer, and
    # one Escape closes it (verified live, abacusai 2.10.23). A single press
    # can only pair with a stray earlier Escape, which this check covers.
    abacusai) printf '%s' 'Rewind to an earlier point|Enter choose · Esc cancel' ;;
    # polytoken's interrupt rides the REST API, never keys, so no key can open
    # a hazard surface on its path; the /quit exit opens only the slash palette,
    # where Enter accepts the preselected /quit row (verified live).
    polytoken) ;;
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|cursor|gemini|muse|rovo|agy|cortex|kiro|hermes|quarscope) ;;
    *) return 1 ;;
  esac
}

# The key that must follow the interrupt key to leave the composer empty, or
# nothing when the adapter needs none. muse is the one verified adapter that
# RESTORES the cancelled prompt into its composer as real bright text, so an
# interrupt is not complete until Ctrl+U has cleared it; leaving it there would
# make the next submitted line - a steer, or this plane's own exit command -
# concatenate onto it. cursor was checked for exactly that behaviour and does
# NOT repollute: after a single Escape its composer shows only the `Add a
# follow-up` placeholder, so it needs no clear key. gemini was checked the
# same way and also does not repollute: after a single Escape it prints
# `Request cancelled.` and its composer shows only the `Type your message
# or @path/to/file` placeholder. kiro was checked the same way and also does not
# repollute: after a single Escape it prints a `Cancelled ...` row and its
# composer shows only the `ask a question or describe a task` placeholder
# (verified, kiro-cli 2.21.4). Prints the key or nothing;
# a harness with no verified mechanics returns nonzero, matching the tables
# above.
fm_control_interrupt_clear_key() {  # <harness>
  case "${1-}" in
    muse) printf 'C-u' ;;
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|cursor|gemini|rovo|agy|devin|commandcode|cortex|kiro|hermes|abacusai|quarscope) ;;
    *) return 1 ;;
  esac
}

# The key that deletes a composer's pending text when the operator explicitly
# discards it (fm-control.sh --discard-composer), or nonzero when no clear is
# verified for the adapter. Claude deletes one wrapped row per Ctrl+U, so the
# caller repeats it until the composer reads empty
# (docs/verification/runtime-backends.md records Claude's pending -> empty);
# muse already relies on Ctrl+U to clear its restored prompt.
fm_control_composer_discard_key() {  # <harness>
  case "${1-}" in
    claude|muse) printf 'C-u' ;;
    *) return 1 ;;
  esac
}

fm_control_interrupt_ack_source() {  # <harness>
  case "${1-}" in
    muse) printf 'muse-session-terminal' ;;
    # cursor's transcript DOES type an aborted close, but its write latency
    # after an interrupt was measured as variable - sometimes seconds, sometimes
    # not within 20 - so a cancellation claim built on it would be unreliable.
    # Normal turn completion is prompt, which is what the busy fold depends on.
    # rovo's TUI prints "Agent cancelled" on Escape, but for parity with
    # claude/cursor this stays 'none': the ack is a rendered string, not a
    # recorded state source, and rovo has no busy wiring to confirm against.
    # kiro's stop hook fires on normal completion but, like claude's, not on a
    # manual Escape, and its `Cancelled ...` row is likewise rendered rather than
    # recorded, so fm-control preserves the adapter-owned busy record instead.
    # abacusai fires no hook on an interrupt either; fm-control settles its
    # busy record from the version-pinned screen read in bin/fm-abacusai-lib.sh
    # rather than from a cancellation acknowledgement.
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|cursor|gemini|rovo|agy|devin|commandcode|cortex|kiro|hermes|abacusai|quarscope) printf 'none' ;;
    *) return 1 ;;
  esac
}

# The command or key that exits the agent from its own composer. OpenCode is
# version-sensitive: 2.x exits on raw keys, where bin/fm-control.sh sends Ctrl-U
# to clear the composer, then Ctrl-C, and one more Ctrl-C if the agent is still
# alive (verified on 2.0.11, 2.0.21, and 2.0.22), while 1.x exits on the typed
# /exit command. The detected major is recorded at spawn (bin/fm-spawn.sh) and
# passed as $2; when it is absent or 1 the version-agnostic /exit is used, which
# exits both lines.
fm_control_exit_command() {  # <harness> [opencode-major]
  case "${1-}" in
    opencode)
      case "${2-}" in
        ''|1) printf '/exit' ;;
        *) printf 'C-c' ;;
      esac
      ;;
    claude|grok|kimi|cursor|muse|rovo|abacusai|quarscope) printf '/exit' ;;
    codex|pi|pi-signed|omp|gemini|agy|devin|commandcode|polytoken|cortex|kiro|hermes) printf '/quit' ;;
    *) return 1 ;;
  esac
}

# The launch argument that makes a RELAUNCH of <harness> RESUME an exact agent
# session instead of starting a fresh one, printed only when <registered-agent>
# is the label that session reference belongs to; nothing otherwise.
#
# This exists for one runtime failure, not as a general resume feature. Herdr
# gives a pane one status authority, and for Pi with its installed integration
# that authority is the lifecycle hooks, which also suppress Herdr's screen
# detection for the pane. That registration outlives its agent process in the
# crew shape - a nested worktree shell under the pane's top shell - and Herdr
# then applies only reports carrying the session identity it bound. A
# replacement agent started fresh in that same pane reports a NEW session, so
# its state reports are ignored and the pane stays frozen at whatever the
# previous agent last reported: a working crewmate reads idle until its task
# ends (reproduced and fixed live 2026-09-21, herdr 0.9.1; the read that
# supplies the reference is
# bin/backends/herdr.sh's fm_backend_herdr_pane_agent_session_ref).
#
# So the reference is not chosen from what looks recent - it is the exact
# identity the endpoint's own runtime recorded, which is why a matched
# registered-agent label is required: resuming a reference reported by a
# DIFFERENT agent would inject another agent's conversation into this launch.
# `pi` is the label Pi and pi-signed both report, so one entry covers both.
# Every other harness returns nothing and keeps today's fresh-session
# relaunch, which is what the adapter tables above (and the absence of a
# verified resume form for those harnesses) require.
#
# Prints the flag name only; the caller quotes and appends the reference, since
# shell quoting belongs to the owner of the launch line (bin/fm-spawn.sh).
fm_control_relaunch_resume_flag() {  # <harness> <registered-agent>
  case "${1-}" in
    pi|pi-signed)
      [ "${2-}" = pi ] && printf -- '--session'
      ;;
  esac
  return 0
}

# Claude session continuity for a Rex relaunch. A Rex Server stop kills the
# worker but restores its block, so the replacement can `claude --resume` the
# conversation if the task record holds the session id Claude itself wrote to
# <claude-root>/sessions/<pid>.json while the worker was alive.
fm_control_claude_session_id_valid() {  # <id>
  [[ ${1-} =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
}

# The sessionId of the first <pid> whose Claude session file names <worktree>
# as its cwd; fails when none does.
fm_control_claude_session_id() {  # <claude-root> <worktree> <pid>...
  local root=${1-} wt=${2-} pid file id
  shift 2 || return 1
  for pid in "$@"; do
    file="$root/sessions/$pid.json"
    [ -f "$file" ] || continue
    id=$(jq -r --arg wt "$wt" 'select(.cwd == $wt) | .sessionId // empty' "$file" 2>/dev/null) || continue
    fm_control_claude_session_id_valid "$id" || continue
    printf '%s' "$id"
    return 0
  done
  return 1
}

# The recorded session id of a claude task (<harness> and <id> as the task
# record holds them), printed only when Claude still holds that session's
# transcript under <claude-root>; fails otherwise so the caller keeps the
# fresh-session relaunch.
fm_control_claude_resumable_session() {  # <claude-root> <recorded-harness> <recorded-id>
  local root=${1-} id=${3-} dir
  [ "${2-}" = claude ] || return 1
  fm_control_claude_session_id_valid "$id" || return 1
  for dir in "$root"/projects/*/; do
    [ -e "$dir$id.jsonl" ] && { printf '%s' "$id"; return 0; }
  done
  return 1
}

# The Claude store a worker reads, from its worker-account selection line
# (bin/fm-worker-account-lib.sh's fm_worker_account_select output, empty when no
# pin applies): a pinned account's root, $HOME/.claude for a pin with no root,
# and otherwise the inherited CLAUDE_CONFIG_DIR or $HOME/.claude.
fm_control_claude_config_root() {  # <account-selection-line>
  local line=${1-} root
  if [ -n "$line" ]; then
    root=${line#*$'\t'}
    root=${root%%$'\t'*}
    printf '%s' "${root:-$HOME/.claude}"
  else
    printf '%s' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  fi
}

# The session id of the ONE live interactive Claude process whose own
# <claude-root>/sessions/<pid>.json names <worktree> as its cwd. A task
# worktree belongs to exactly one task, so that file identifies the worker's
# conversation on any backend without reading the pane. A file counts only
# while its pid is alive and that process's command line names claude, so a
# stale file left by a crashed session, or one whose pid was reused, is
# skipped. Fails unless exactly one file qualifies: none means no live worker
# to resume, and two would make the choice a guess.
fm_control_claude_live_session() {  # <claude-root> <worktree>
  local root=${1-} wt=${2-} wt_real file row pid id found='' count=0
  [ -n "$root" ] && [ -n "$wt" ] || return 1
  # Claude records its process cwd, which is the physical path.
  wt_real=$(cd "$wt" 2>/dev/null && pwd -P) || wt_real=$wt
  for file in "$root"/sessions/*.json; do
    [ -f "$file" ] || continue
    row=$(jq -r --arg wt "$wt" --arg wtr "$wt_real" \
      'select((.cwd == $wt or .cwd == $wtr) and ((.kind // "interactive") == "interactive")) | "\(.pid // "")\t\(.sessionId // "")"' \
      "$file" 2>/dev/null) || continue
    [ -n "$row" ] || continue
    pid=${row%%$'\t'*}
    id=${row#*$'\t'}
    [[ $pid =~ ^[1-9][0-9]*$ ]] || continue
    fm_control_claude_session_id_valid "$id" || continue
    kill -0 "$pid" 2>/dev/null || continue
    case "$(ps -p "$pid" -o args= 2>/dev/null)" in
      *claude*) ;;
      *) continue ;;
    esac
    count=$((count + 1))
    found=$id
  done
  [ "$count" -eq 1 ] || return 1
  printf '%s' "$found"
}

# The model and effort a crew-dispatch profile declares for <phase>, looked up
# by the launch profile a task records. Firstmate passes a profile's exact
# harness, model, and effort to fm-spawn, so the recorded triple names the
# profile it came from; an absent model or effort matches `default`. Prints
# `<model>\t<effort>` (either may be `default`) and returns 0 when every
# matching profile declares the same phase, returns 1 when none does, and
# returns 2 with a reason on stderr for an unreadable file or matching profiles
# that disagree, where a profile without the phase counts as a different
# declaration. docs/configuration.md "Crew dispatch profiles" owns the
# `phases` schema.
fm_control_phase_profile() {  # <crew-dispatch.json> <phase> <harness> <model> <effort>
  local file=${1-} phase=${2-} out
  [ -f "$file" ] || return 1
  out=$(jq -r --arg phase "$phase" --arg h "${3-}" --arg m "${4:-default}" --arg e "${5:-default}" '
    def profiles($v):
      if ($v | type) == "array" then $v
      elif ($v | type) == "object" then [$v]
      else [] end;
    def axis($v): if ($v == null or $v == "") then "default" else $v end;
    [((.rules // [])[]? | profiles(.use?)[]?), profiles(.default?)[]?]
    | map(select(type == "object"
        and .harness == $h and axis(.model) == $m and axis(.effort) == $e))
    | map((.phases? // {})[$phase]?
        | if . == null then "none" else "\(axis(.model?))\t\(axis(.effort?))" end)
    | unique
    | if length == 0 then "none"
      elif length == 1 then .[0]
      else "conflict"
      end
  ' "$file" 2>/dev/null) || {
    echo "config/crew-dispatch.json cannot be read as JSON" >&2
    return 2
  }
  case "$out" in
    none) return 1 ;;
    conflict)
      echo "config/crew-dispatch.json declares different '$phase' phases for the launch profile ${3-}/${4:-default}/${5:-default}" >&2
      return 2
      ;;
  esac
  printf '%s' "$out"
}

# fm_control_backend_capable: fm_backend_capable (bin/fm-backend.sh), which
# every production caller of this file has already sourced. A caller that has
# not, such as a test reading these tables on their own, gets fm-backend.sh
# loaded from this file's directory on first use, so sourcing this file stays
# free. Returns 0 yes, 1 no, 2 refused; each predicate below treats a refusal
# as its cautious no.
fm_control_backend_capable() {  # <backend> <cap> [word]
  if ! declare -F fm_backend_capable >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$(dirname "${BASH_SOURCE[0]}")/fm-backend.sh" || return 2
  fi
  fm_backend_capable "$@"
}

# Which named keys a backend adapter can deliver (its keys answer). Every
# session provider normalizes Enter, Ctrl+C, and the Ctrl+U composer clear;
# Orca's terminal API exposes only an interrupt and an Enter, so it can deliver
# neither Escape nor Ctrl+U (bin/backends/orca.sh's fm_backend_orca_send_key).
# T3 has no composer to clear, so Ctrl+U has nothing to do there; Escape and
# Ctrl+C are both a turn interrupt (bin/backends/t3code.sh's
# fm_backend_t3code_send_key).
fm_control_backend_supports_key() {  # <backend> <key>
  fm_control_backend_capable "${1-}" keys "${2-}"
}

# Whether <backend> has a recovery-grade agent-state classifier (its
# state-verified answer). tmux, herdr, rex, and t3code implement
# fm_backend_agent_state; zellij, orca, cmux, and paseo report `unverified`,
# and tern's `tern process` and hc's `hc get` classifiers answer for display
# but are not promoted, so no reading of theirs can prove an agent stopped.
# The control plane refuses a stop-proving verb there instead of reporting an
# unprovable transition as success.
fm_control_backend_state_verified() {  # <backend>
  fm_control_backend_capable "${1-}" state-verified
}

# Whether <backend> can stop an agent for `exit` (its exit answer). T3 Code
# cannot: it has no composer for the harness exit command, and its
# Orchestrator V2 `/mcp` tools offer no session stop, only a turn interrupt
# that leaves the thread idle and alive, so no stop could be proven and `exit`
# refuses before anything is sent (docs/t3code-backend.md "Active limits").
fm_control_backend_exit_supported() {  # <backend>
  fm_control_backend_capable "${1-}" exit
}

# Whether <backend> can launch a REPLACEMENT agent into an existing task's
# endpoint (its relaunch answer). A T3 thread keeps its conversation: a new
# turn continues the same agent with its transcript, and a provider or model
# change through t3_thread_configure is a context handoff on the same thread
# (T3 main; older nightlies refused a driver change outright), never the fresh
# agent a relaunch promises. So t3code has no replacement to launch and a relaunch
# is refused before anything is stopped (docs/t3code-backend.md "Active
# limits"). zellij, orca, cmux, and paseo never reach this answer: they fail
# fm_control_backend_state_verified first.
fm_control_backend_relaunch_supported() {  # <backend>
  fm_control_backend_capable "${1-}" relaunch
}

# Whether a raw fm_backend_agent_state reading on <backend> goes through
# fm_control_endpoint_absence_verdict before a recovery verb (exit, relaunch)
# acts or refuses. `missing` always does. A Rex `unreadable` does too: Rex's
# passive reads never start a server, so a stopped server - which ends every
# session on it - reads as unreachable rather than not-found, and only the
# recheck (which may start the personal server) can turn that into a proof.
# Passive readers keep the raw state.
fm_control_absence_recheck_applies() {  # <backend> <raw-state>
  case "${2-}" in
    missing) return 0 ;;
    unreadable) [ "${1-}" = rex ] ;;
    *) return 1 ;;
  esac
}

# fm_control_endpoint_absence_verdict: the ONE owner of the per-backend proof
# that an endpoint reading `missing` is actually GONE rather than merely
# unreachable from this seat. Call it only for a raw state that
# fm_control_absence_recheck_applies accepts.
#
# Prints "<verdict>\t<reason>" - always exactly one TAB, so a caller splits
# unambiguously with ${raw%%$'\t'*} and ${raw#*$'\t'}. The reason is empty
# except on `unproven`, where it is the concrete sentence the caller's refusal
# message embeds. It is returned on stdout rather than set in a variable
# because every caller reads this through a command substitution, where an
# assignment made here could never reach them.
#
# The verdicts:
#   gone     - absence is PROVEN. There is no endpoint and therefore no agent.
#   dead     - the endpoint is there after all and holds no agent.
#   alive    - the endpoint is there and an agent is running in it.
#   unproven - neither could be established; the caller must refuse.
#
# fm_backend_agent_state's `missing` conflates "the endpoint was DESTROYED"
# with "the endpoint is UNREACHABLE from here right now". An unreachable
# endpoint can still hold a live agent on the task's worktree, so every caller
# that would act on absence - `exit` claiming the agent stopped, `relaunch`
# re-creating the endpoint - must come through here rather than trusting the
# raw verdict.
#
# Whether absence is provable AT ALL is a property of the backend, not of the
# reading:
#   herdr CAN prove it. Every read goes through fm_backend_herdr_cli, which
#     passes `--session <session>`, so the recheck starts and reads the session
#     the RECORD names, through that session's own socket. The answer is about
#     the task's endpoint and nothing else.
#   rex CAN prove it. Rex never reuses an id, a session never survives its
#     server, and a missing target is a structured not-found (exit 3) distinct
#     from an unreachable server (exit 4). So a not-found from the server the
#     task was CREATED on proves the block gone. The record names that server
#     (rex_server, from the task's [meta]); the recheck refuses unless the
#     server this process reaches - starting a stopped personal server, which
#     then answers with authority - is that one.
#   t3code has a native absence verdict: `missing` means archived or not found
#     on the verified server, while an unreachable server reads `unreadable`.
#     The proof re-reads the thread, but exit and relaunch refuse before it:
#     V2 has no session stop and a thread cannot host a replacement.
#   tmux CANNOT. `list-windows -a` describes only the server the CURRENT
#     process addresses (its TMUX_TMPDIR/socket), and a task's record does not
#     carry the endpoint's socket identity - so a different but running server
#     would answer "not anywhere" about a window it was never able to see.
#     There is no read available here that closes that gap, so tmux always
#     returns `unproven` and both verbs refuse. tmux is left exactly as
#     deadlocked as it was before this change - no worse - but deliberately.
#
# Both control-plane callers share this one implementation so the proof cannot
# drift into two answers for the same endpoint.
fm_control_endpoint_absence_verdict() {  # <backend> <target> [meta]
  local backend=${1-} target=${2-} meta=${3-}
  fm_backend_source "$backend" \
    || { printf 'unproven\tbackend %s could not be loaded to prove anything about that endpoint' "'$backend'"; return 0; }
  case "$backend" in
    tmux)
      printf 'unproven\ttmux absence cannot be proven from a task record: the record does not carry the endpoint'"'"'s socket identity, and a server-wide window inventory only describes the tmux server this process addresses, so a window absent from it may still be alive on another'
      ;;
    herdr)
      # Start the RECORDED session's server (only the server - nothing is
      # created) and re-read the recorded pane. A pane that comes back with the
      # server was never destroyed.
      case "$(fm_backend_herdr_endpoint_absence_recheck "$target")" in
        dead) printf 'dead\t' ;;
        alive) printf 'alive\t' ;;
        missing) printf 'gone\t' ;;
        *) printf 'unproven\tthe recorded herdr session'"'"'s server could not be started, or its pane could not be classified once it was running' ;;
      esac
      ;;
    rex)
      case "$(fm_backend_rex_endpoint_absence_recheck "$target" "$(fm_meta_get "$meta" rex_server)")" in
        dead) printf 'dead\t' ;;
        alive) printf 'alive\t' ;;
        missing) printf 'gone\t' ;;
        *) printf 'unproven\tthe Rex server the task was created on could not be reached from here, or its block could not be classified' ;;
      esac
      ;;
    t3code)
      # A T3 `missing` is the server's own answer (an archived thread or an
      # HTTP 404), never a reachability guess: an unreachable server reads
      # `unreadable` instead. Re-read the thread so the verdict is current.
      case "$(fm_backend_t3code_agent_state "$target")" in
        dead) printf 'dead\t' ;;
        alive) printf 'alive\t' ;;
        missing) printf 'gone\t' ;;
        *) printf 'unproven\tthe T3 server could not be reached to re-read thread %s' "$target" ;;
      esac
      ;;
    *)
      printf 'unproven\tbackend %s has no recovery-grade classifier, so absence cannot be proven on it at all' "'$backend'"
      ;;
  esac
}

# The per-task wiring artifacts a harness leaves behind, so a relaunch that
# changes harness (or re-arms the same one with a fresh busy generation) can
# clear the previous incarnation's wiring instead of leaving a stale hook
# pointing at a retired generation. Teardown's worktree return also reads this
# table for Polytoken; both consumers preserve git-tracked Polytoken layers.
# Prints zero or more absolute paths, one per line: worktree-resident
# hook files and firstmate-owned state tokens only, never a harness's own
# managed config.
fm_control_harness_wiring_paths() {  # <harness> <worktree> <state-dir> <id> [kind]
  local harness=${1-} wt=${2-} state=${3-} id=${4-} kind=${5-}
  [ -n "$wt" ] && [ -n "$state" ] && [ -n "$id" ] || return 1
  case "$harness" in
    # A secondmate's .claude/settings.local.json belongs to the captain.
    # Retire only the firstmate-owned settings file the launch passes to
    # --settings and the Stop pointer that carries the same busy generation.
    # A crewmate's hook file is the worktree settings.local.json.
    claude)
      if [ "$kind" = secondmate ]; then
        printf '%s\n' "$state/$id.claude-settings.json"
        printf '%s\n' "$wt/.fm-busy-stop"
      else
        printf '%s\n' "$wt/.claude/settings.local.json"
      fi
      ;;
    opencode) printf '%s\n' "$wt/.opencode/plugins/fm-busy-state.js" ;;
    pi|pi-signed) printf '%s\n' "$state/$id.pi-ext.ts" ;;
    omp) printf '%s\n' "$state/$id.omp-ext.ts" ;;
    grok)
      printf '%s\n' "$wt/.fm-grok-turnend"
      printf '%s\n' "$state/$id.grok-turnend-token"
      ;;
    kimi)
      printf '%s\n' "$wt/.fm-kimi-turnend"
      printf '%s\n' "$state/$id.kimi-turnend-token"
      ;;
    muse)
      # muse installs no hook: its busy source is its own session event log,
      # bound to the pane by these two firstmate-owned sidecars. A relaunch
      # ONTO muse rewrites them, but a relaunch AWAY from muse must retire them
      # so no retired incarnation's session binding outlives the agent.
      printf '%s\n' "$state/$id.muse-session"
      printf '%s\n' "$state/$id.muse-session-current"
      ;;
    cursor) printf '%s\n' "$state/$id.cursor-session" ;;
    # gemini's busy-state and turn-end hooks live in a firstmate-owned
    # settings file the launch reaches through GEMINI_CLI_SYSTEM_SETTINGS_PATH,
    # so retiring that one file retires the whole incarnation's wiring. Nothing
    # is written into the worktree, whose own .gemini/settings.json belongs to
    # the project, and nothing global is installed.
    gemini) printf '%s\n' "$state/$id.gemini-settings.json" ;;
    devin) printf '%s\n' "$state/$id.devin-config.json" ;;
    # Hermes reaches its private native managed overlay through launch env.
    hermes) printf '%s\n' "$state/$id.hermes-hooks/config.yaml" ;;
    # cortex's lifecycle hooks live in a firstmate-owned plugin directory the
    # launch reaches through --plugin-dir. Only its two files are retired here
    # (this table's consumer removes files); teardown removes the directory.
    cortex)
      printf '%s\n' "$state/$id.cortex-plugin/hooks/hooks.json"
      printf '%s\n' "$state/$id.cortex-plugin/.cortex-plugin/plugin.json"
      ;;
    # abacusai reads its lifecycle hooks from the one firstmate-owned settings
    # file the launch passes with --settings (bin/fm-abacusai-lib.sh).
    abacusai) printf '%s\n' "$state/$id.abacusai-settings.json" ;;
    # commandcode leaves none: its tracked mod (bin/fm-commandcode-mod.ts) takes
    # the generation from its own launch command, so the retired process
    # takes its wiring with it.
    # polytoken's per-task wiring spans the worktree's project hook and facet
    # layers (the only hook and facet discovery a task controls, so a relaunch
    # must retire them rather than leave a stale hook pointing at a retired
    # busy generation), the generated no-argv busy writer the hooks reference,
    # and the per-task config and sessions roots, which are DIRECTORIES and
    # therefore ride fm_control_harness_wiring_dirs below rather than this
    # file table. The worktree layers are the project's own discovery paths,
    # so each is named only while it carries this task's generated content
    # (the hooks reference this task's busy writer, the facet this task's
    # inbox); a project's own hook layer or facet is never firstmate's to
    # retire.
    polytoken)
      if grep -qsF "/$id.polytoken-busy.sh" "$wt/.polytoken/hooks.json"; then
        printf '%s\n' "$wt/.polytoken/hooks.json"
      fi
      if grep -qsF "/$id.inbox" "$wt/.polytoken/facets/firstmate-worker.md"; then
        printf '%s\n' "$wt/.polytoken/facets/firstmate-worker.md"
      fi
      printf '%s\n' "$state/$id.polytoken-busy.sh"
      ;;
    # kiro's busy-state and turn-end hooks live in a firstmate-owned per-task
    # agent config the launch reaches through a relocated KIRO_HOME, at
    # <state>/<id>.kiro-home/agents/firstmate.json, whose two hook commands are
    # generated scripts beside it under hooks/. All three carry the incarnation's
    # gen, so all three are retired; the sibling settings/sessions carry no gen
    # and are cleared wholesale by teardown's rm -rf of <id>.kiro-home. Nothing
    # is written into the worktree, whose own .kiro/ belongs to the project, and
    # nothing in the captain's real ~/.kiro is touched.
    kiro)
      printf '%s\n' "$state/$id.kiro-home/agents/firstmate.json"
      printf '%s\n' "$state/$id.kiro-home/hooks/user-prompt-submit"
      printf '%s\n' "$state/$id.kiro-home/hooks/stop"
      ;;
  esac
}

# The firstmate-owned per-task DIRECTORIES a harness mints, one per line:
# the same retirement contract as fm_control_harness_wiring_paths for
# artifacts that are directory trees rather than single files. Consumers
# remove these recursively; nothing here is ever a harness's own managed
# config. polytoken's config dir holds the mirrored worker config (the
# one launch-time autonomy surface, so a replacement must regenerate it
# from the current operator config), and the sessions root holds the
# versioned `<root>-v1` session tree the launch writes beside it, so both
# the root and its versioned sibling are named.
fm_control_harness_wiring_dirs() {  # <harness> <state-dir> <id>
  local harness=${1-} state=${2-} id=${3-}
  [ -n "$state" ] && [ -n "$id" ] || return 1
  case "$harness" in
    polytoken)
      printf '%s\n' "$state/$id.polytoken-config"
      printf '%s\n' "$state/$id.polytoken-sessions"
      printf '%s\n' "$state/$id.polytoken-sessions-v1"
      ;;
  esac
}

# The firstmate-owned global turn-end registry entry a harness mints per task.
# grok and kimi are the two adapters whose turn-end hook is global and gated by
# a private token file; every other adapter's wiring is fully covered by
# fm_control_harness_wiring_paths. Prints the registry path or nothing.
fm_control_harness_turnend_token_path() {  # <harness> <state-dir> <id>
  local harness=${1-} state=${2-} id=${3-}
  [ -n "$state" ] && [ -n "$id" ] || return 1
  case "$harness" in
    grok) printf '%s\n' "$state/$id.grok-turnend-token" ;;
    kimi) printf '%s\n' "$state/$id.kimi-turnend-token" ;;
  esac
}

fm_control_harness_turnend_auth_path() {  # <harness> <token>
  local harness=${1-} token=${2-}
  case "$token" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  case "$harness" in
    grok) printf '%s\n' "${GROK_HOME:-$HOME/.grok}/hooks/fm-turn-end.d/$token" ;;
    kimi) printf '%s\n' "$HOME/.kimi-code/fm-turn-end.d/$token" ;;
    *) return 0 ;;
  esac
}
