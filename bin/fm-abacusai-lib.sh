#!/usr/bin/env bash
# fm-abacusai-lib.sh - the Abacus AI CLI (`abacusai`) worker adapter's owned
# pieces: the per-task hook settings, the launch screen gate, and the one
# version-pinned interrupt screen read. Crewmate and scout only.
#
# Sourced by bin/fm-spawn.sh and bin/fm-control.sh. The launch-boundary
# environment is bin/fm-abacusai-exec.sh's; the knowledge record is
# .agents/skills/harness-adapters/references/harness/abacusai.md and the
# evidence is docs/verification/abacusai.md.
#
# Hooks. abacusai reads Claude-format hooks from every `--settings <file>` and
# never trust-gates that channel (verified, abacusai 2.10.23), so the launch
# passes one firstmate-owned file, state/<id>.abacusai-settings.json, mode 600.
# UserPromptSubmit opens a turn; Stop, StopFailure, and SessionEnd close it
# through the generation-bound writer, source abacusai-hook. SessionStart is
# LAZY: it fires with the first prompt, never at launch, so launch readiness
# comes from the positional brief's own UserPromptSubmit (the spawn gate below
# waits for it). A message queued while a turn runs is delivered about 34 ms
# after that turn's Stop, which simply reopens the turn. abacusai is not in
# Herdr's detection manifest, so on Herdr (HERDR_ENV=1 and a pane id in the
# hook environment) each hook also reports the pane as an `abacusai` agent from
# source firstmate:abacusai: idle on SessionStart, Stop, and StopFailure,
# working on a prompt, released on exit. Outside Herdr that clause is a no-op.
#
# Interrupt. An Escape (or Ctrl+C) interrupt fires NO hook at all - no Stop,
# no StopFailure, no PostToolUse - so the record would stay busy. The only
# signal is the rendered screen. fm_abacusai_interrupt_screen_verdict is that
# reading, pinned to FM_ABACUSAI_SCREEN_VERSION: on any other recorded version
# the control plane does not trust it and writes unknown instead. This is
# standing debt recorded in docs/verification/abacusai.md, quarantined here so
# no other caller reads the Abacus screen for worker state.
#
# Model. An unknown `--model` does not fail: abacusai prints
# `Model "<name>" not found. Using default: ROUTE_LLM.` and runs on its router.
# The status line above the composer names the model actually in use
# (`──── <display name> • <cwd>`), so the spawn gate confirms the pinned
# model there and refuses the spawn on a fallback or a different name.
#
# Trust. A repository whose own abacusai config widens permissions or
# redirects requests renders a workspace-trust dialog before anything runs.
# Firstmate never answers it, never sets ABACUS_TRUST_WORKSPACE, and never
# writes ~/.abacusai/trusted-workspaces.json: the spawn gate fails and closes
# the pane.

# The abacusai release the interrupt screen read was verified against.
FM_ABACUSAI_SCREEN_VERSION=2.10.23

# fm_abacusai_version <executable>: the CLI's own version, e.g. 2.10.23, or
# nothing when it cannot be read. Auto-update is held off for the probe.
fm_abacusai_version() {  # <executable>
  local out
  out=$(ABACUS_AUTO_UPDATE=off "$1" --version 2>/dev/null) || return 0
  printf '%s\n' "$out" | sed -n 's/^Abacus\.AI CLI version \([0-9][0-9A-Za-z.+-]*\)$/\1/p' | head -n 1
}

# fm_abacusai_settings_path <state-dir> <id>
fm_abacusai_settings_path() {  # <state-dir> <id>
  printf '%s/%s.abacusai-settings.json' "$1" "$2"
}

# fm_abacusai_write_settings <fm-bin-dir> <state-dir> <id> <busy-gen>: write the
# per-task hook settings atomically. Nothing global and nothing in the
# worktree is edited; fm-control-lib.sh and fm-teardown.sh retire the file.
fm_abacusai_write_settings() {  # <fm-bin-dir> <state-dir> <id> <busy-gen>
  local bin_dir=$1 state=$2 id=$3 gen=$4 prefix suffix start submit stop failure end final temp
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo 'error: invalid task id' >&2; return 1 ;; esac
  case "$gen" in ''|*[!A-Za-z0-9._-]*) echo 'error: invalid busy generation' >&2; return 1 ;; esac
  [ -d "$state" ] || { echo 'error: state directory missing' >&2; return 1; }
  state=$(cd "$state" && pwd -P) || return 1
  prefix="$(_fm_abacusai_quote "$bin_dir/fm-busy-event.sh") apply $(_fm_abacusai_quote "$state") $(_fm_abacusai_quote "$id")"
  suffix="--gen $(_fm_abacusai_quote "$gen") --source abacusai-hook"
  start="$(_fm_abacusai_herdr_report idle)"
  submit="$prefix busy $suffix --event user-prompt-submit >/dev/null 2>&1 || true; $(_fm_abacusai_herdr_report working)"
  stop="$prefix idle $suffix --event stop --turn-ended >/dev/null 2>&1 || true; $(_fm_abacusai_herdr_report idle)"
  failure="$prefix idle $suffix --event stop-failure --turn-ended >/dev/null 2>&1 || true; $(_fm_abacusai_herdr_report idle)"
  end="$prefix idle $suffix --event session-end >/dev/null 2>&1 || true; $(_fm_abacusai_herdr_report release)"
  final=$(fm_abacusai_settings_path "$state" "$id")
  temp=$(umask 077 && mktemp "$state/.$id.abacusai-settings.XXXXXX") || return 1
  if ! jq -n --arg start "$start" --arg submit "$submit" --arg stop "$stop" \
      --arg failure "$failure" --arg end "$end" '
    def hook($cmd): [{hooks: [{type: "command", command: $cmd, timeout: 10}]}];
    {hooks: {SessionStart: hook($start), UserPromptSubmit: hook($submit),
      Stop: hook($stop), StopFailure: hook($failure), SessionEnd: hook($end)}}
  ' > "$temp"; then
    rm -f "$temp"
    return 1
  fi
  chmod 600 "$temp" && mv -f "$temp" "$final"
}

_fm_abacusai_quote() {  # <value>
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

_fm_abacusai_herdr_report() {  # <working|idle|release>
  local verb=report-agent tail="--state $1"
  if [ "$1" = release ]; then verb=release-agent; tail=; fi
  printf '%s' "if [ \"\${HERDR_ENV:-}\" = 1 ] && [ -n \"\${HERDR_PANE_ID:-}\" ]; then \"\${HERDR_BIN_PATH:-herdr}\" pane $verb \"\$HERDR_PANE_ID\" --source firstmate:abacusai --agent abacusai $tail >/dev/null 2>&1; fi; true"
}

# fm_abacusai_status_model <plain-screen>: the model the status line names, or
# nothing. The status line is a horizontal rule, a space, the model's display
# name, ` • `, then the working directory; the bottom-most one wins.
fm_abacusai_status_model() {  # <plain-screen>
  printf '%s\n' "$1" | awk -v sep=' • ' -v rule='─' '
    {
      i = index($0, sep)
      if (i == 0) next
      head = substr($0, 1, i - 1)
      sub(/^[ \t]+/, "", head)
      if (index(head, rule) != 1) next
      while (index(head, rule) == 1) head = substr(head, length(rule) + 1)
      if (substr(head, 1, 1) != " ") next
      sub(/^ +/, "", head)
      sub(/ +$/, "", head)
      if (head != "") model = head
    }
    END { if (model != "") print model }
  '
}

# fm_abacusai_trust_dialog <plain-screen>: true when the workspace-trust
# dialog is on screen. Either of two of its own rows is enough.
fm_abacusai_trust_dialog() {  # <plain-screen>
  printf '%s\n' "$1" | grep -Eq 'Trust the files in this folder\?|Only trust folders whose files you wrote or reviewed\.'
}

# fm_abacusai_launch_verdict <plain-screen> [pinned-model]: what the spawn gate
# reads from one capture.
#   trust-dialog          the workspace-trust dialog is up; never answered
#   model-fallback        abacusai reported the pinned model unknown (only
#                         when a model is pinned)
#   model-mismatch <m>    the status line names a different model
#   ready <m>             the status line names the pinned model, or any
#                         model when none was pinned
#   pending               nothing decisive rendered yet
fm_abacusai_launch_verdict() {  # <plain-screen> [pinned-model]
  local screen=$1 pinned=${2:-} shown
  if fm_abacusai_trust_dialog "$screen"; then
    printf 'trust-dialog'
    return 0
  fi
  if [ -n "$pinned" ] && printf '%s\n' "$screen" | grep -Fq 'not found. Using default:'; then
    printf 'model-fallback'
    return 0
  fi
  shown=$(fm_abacusai_status_model "$screen")
  if [ -z "$shown" ]; then
    printf 'pending'
  elif [ -z "$pinned" ] || [ "$shown" = "$pinned" ]; then
    printf 'ready %s' "$shown"
  else
    printf 'model-mismatch %s' "$shown"
  fi
}

# fm_abacusai_interrupt_screen_verdict <plain-screen>: the version-pinned
# reading of whether a turn is still running, from one capture taken after an
# interrupt (requires bin/fm-composer-lib.sh for fm_busy_lines_match).
#   working   either working signal is on screen: the spinner row's
#             `(esc/ctrl+c to interrupt)` or the working composer's
#             `enter to queue · ctrl+x ctrl+s to steer` placeholder
#   prompt    a permission prompt or the Rewind picker is up
#   idle      the status line is on screen and neither working signal is,
#             so the capture is the live TUI and no turn is running
#   unknown   anything else, including an empty or unreadable capture
# Two independent working signals carry the busy reading, so a single
# changed vendor string cannot turn a running turn into idle; the version pin
# guards against a release that changes both.
fm_abacusai_interrupt_screen_verdict() {  # <plain-screen>
  local screen=$1
  [ -n "$screen" ] || { printf 'unknown'; return 0; }
  if printf '%s\n' "$screen" | fm_busy_lines_match abacusai; then
    printf 'working'
    return 0
  fi
  if printf '%s\n' "$screen" | grep -Eq 'esc reject[[:space:]]*$|Yes, run command|Rewind to an earlier point|Enter choose · Esc cancel'; then
    printf 'prompt'
    return 0
  fi
  if [ -n "$(fm_abacusai_status_model "$screen")" ]; then
    printf 'idle'
    return 0
  fi
  printf 'unknown'
}
