#!/usr/bin/env bash
# fm-abacusai-lib.sh - the Abacus AI CLI (`abacusai`) adapter's owned pieces:
# the per-task worker hook settings, the launch screen gate, the one
# version-pinned interrupt screen read, and the primary seat's per-run hook
# settings (fm_abacusai_primary_settings_json below).
#
# Sourced by bin/fm-spawn.sh, bin/fm-control.sh, bin/fm-abacusai-primary.sh,
# and bin/fm-session-start.sh. The launch-boundary environment is
# bin/fm-abacusai-exec.sh's; the knowledge record is
# .agents/skills/harness-adapters/references/harness/abacusai.md and the
# evidence is docs/verification/abacusai.md (workers) and
# docs/verification/abacusai-primary.md (primary seat).
#
# Hooks. abacusai reads Claude-format hooks from every `--settings <file>` and
# never trust-gates that channel (verified, abacusai 2.10.23), so the launch
# passes one firstmate-owned file, state/<id>.abacusai-settings.json, mode 600.
# UserPromptSubmit opens a turn; Stop, StopFailure, and SessionEnd close it
# through the generation-bound writer, source abacusai-hook. PostToolUse also
# marks it busy: when a long command moves to a background task, abacusai ends
# the turn, then resumes on its own when the task finishes, and that resumed
# turn fires no UserPromptSubmit, only its tools' PostToolUse and a Stop.
# SessionStart is LAZY: it fires with the first prompt, never at launch, so
# launch readiness comes from the positional brief's own UserPromptSubmit (the
# spawn gate below waits for it). A message queued while a turn runs is
# delivered about 34 ms after that turn's Stop, which simply reopens the turn.
# abacusai is not in Herdr's detection manifest, so on Herdr (HERDR_ENV=1 and a
# pane id in the hook environment) each hook also reports the pane as an
# `abacusai` agent from source firstmate:abacusai: idle on SessionStart, Stop,
# and StopFailure, working on a prompt or tool, released on exit. Outside
# Herdr that clause is a no-op.
#
# Interrupt. An Escape (or Ctrl+C) interrupt fires NO hook at all - no Stop,
# no StopFailure, no PostToolUse - so the record would stay busy. The only
# signal is the rendered screen. fm_abacusai_interrupt_screen_verdict is that
# reading, pinned to FM_ABACUSAI_SCREEN_VERSION: on any other recorded version
# the control plane does not trust it and writes unknown instead. This is
# standing debt recorded in docs/verification/abacusai.md, quarantined here so
# no other caller reads the Abacus screen for the busy record. (The shared
# delivery path still reads the same two working signals, through
# fm_busy_lines_match, only to confirm a delivered keystroke.)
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

# The abacusai release the interrupt screen read was verified against; read by
# bin/fm-spawn.sh and bin/fm-control.sh, which source this file.
# shellcheck disable=SC2034
FM_ABACUSAI_SCREEN_VERSION=2.10.23
# The abacusai release the primary seat was verified against; read by
# bin/fm-abacusai-primary.sh and bin/fm-session-start.sh, which warn on any
# other version.
# shellcheck disable=SC2034
FM_ABACUSAI_PRIMARY_VERSION=2.10.23

# fm_abacusai_version <executable>: the CLI's own version, e.g. 2.10.23, or
# nothing when it cannot be read. Auto-update is held off for the probe, which
# runs under the shared hard bound (FM_ABACUSAI_VERSION_TIMEOUT seconds,
# default 10) with stdin detached, and color codes are stripped before the
# version line is parsed. An unread version only costs the screen read: the
# spawn warns and fm-control leaves an interrupted turn unknown.
fm_abacusai_version() {  # <executable>
  local out bound=${FM_ABACUSAI_VERSION_TIMEOUT:-10} esc
  case "$bound" in ''|*[!0-9]*|0*) bound=10 ;; esac
  # shellcheck source=bin/fm-timeout-lib.sh
  declare -F fm_run_timed >/dev/null 2>&1 || . "$(dirname "${BASH_SOURCE[0]}")/fm-timeout-lib.sh"
  out=$(export ABACUS_AUTO_UPDATE=off; fm_run_timed "$bound" "$1" --version 2>/dev/null </dev/null) || return 0
  esc=$(printf '\033')
  printf '%s\n' "$out" | sed -e "s/${esc}\[[0-9;]*[A-Za-z]//g" -e 's/\r$//' \
    | sed -n 's/^[[:space:]]*Abacus\.AI CLI version \([0-9][0-9A-Za-z.+-]*\)[[:space:]]*$/\1/p' | head -n 1
}

# fm_abacusai_settings_path <state-dir> <id>
fm_abacusai_settings_path() {  # <state-dir> <id>
  printf '%s/%s.abacusai-settings.json' "$1" "$2"
}

# fm_abacusai_write_settings <fm-bin-dir> <state-dir> <id> <busy-gen>: write the
# per-task hook settings atomically. Nothing global and nothing in the
# worktree is edited; fm-control-lib.sh and fm-teardown.sh retire the file.
fm_abacusai_write_settings() {  # <fm-bin-dir> <state-dir> <id> <busy-gen>
  local bin_dir=$1 state=$2 id=$3 gen=$4 prefix suffix start submit tool stop failure end final temp
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo 'error: invalid task id' >&2; return 1 ;; esac
  case "$gen" in ''|*[!A-Za-z0-9._-]*) echo 'error: invalid busy generation' >&2; return 1 ;; esac
  [ -d "$state" ] || { echo 'error: state directory missing' >&2; return 1; }
  state=$(cd "$state" && pwd -P) || return 1
  prefix="$(_fm_abacusai_quote "$bin_dir/fm-busy-event.sh") apply $(_fm_abacusai_quote "$state") $(_fm_abacusai_quote "$id")"
  suffix="--gen $(_fm_abacusai_quote "$gen") --source abacusai-hook"
  start="$(_fm_abacusai_herdr_report idle)"
  submit="$prefix busy $suffix --event user-prompt-submit >/dev/null 2>&1 || true; $(_fm_abacusai_herdr_report working)"
  tool="$prefix busy $suffix --event post-tool-use >/dev/null 2>&1 || true; $(_fm_abacusai_herdr_report working)"
  stop="$prefix idle $suffix --event stop --turn-ended >/dev/null 2>&1 || true; $(_fm_abacusai_herdr_report idle)"
  failure="$prefix idle $suffix --event stop-failure --turn-ended >/dev/null 2>&1 || true; $(_fm_abacusai_herdr_report idle)"
  end="$prefix idle $suffix --event session-end >/dev/null 2>&1 || true; $(_fm_abacusai_herdr_report release)"
  final=$(fm_abacusai_settings_path "$state" "$id")
  temp=$(umask 077 && mktemp "$state/.$id.abacusai-settings.XXXXXX") || return 1
  if ! jq -n --arg start "$start" --arg submit "$submit" --arg tool "$tool" --arg stop "$stop" \
      --arg failure "$failure" --arg end "$end" '
    def hook($cmd): [{hooks: [{type: "command", command: $cmd, timeout: 10}]}];
    {hooks: {SessionStart: hook($start), UserPromptSubmit: hook($submit),
      PostToolUse: hook($tool),
      Stop: hook($stop), StopFailure: hook($failure), SessionEnd: hook($end)}}
  ' > "$temp"; then
    rm -f "$temp"
    return 1
  fi
  chmod 600 "$temp" && mv -f "$temp" "$final"
}

# fm_abacusai_primary_settings_path <state-dir>
fm_abacusai_primary_settings_path() {  # <state-dir>
  printf '%s/.abacusai-primary-settings.json' "$1"
}

# fm_abacusai_write_primary_settings <fm-bin-dir> <state-dir>: write the primary
# seat's per-run hook settings atomically (mode 600), for abacusai --settings.
# A project .abacusai/ config with hooks raises abacusai's workspace-trust
# dialog, which Firstmate never answers, and the captain's own abacusai config
# is never edited, so the hooks travel in this file instead:
#   Stop                              bin/fm-turnend-guard.sh (default mode)
#   PreToolUse Bash                   bin/fm-arm-pretool-check.sh --claude,
#                                     bin/fm-cd-pretool-check.sh --claude
#   PreToolUse Write|Edit|MultiEdit|NotebookEdit
#                                     bin/fm-project-write-pretool-check.sh
# Each script owns its own scope test, so the file needs no guard of its own.
fm_abacusai_write_primary_settings() {  # <fm-bin-dir> <state-dir>
  local bin_dir=$1 state=$2 guard arm cd_guard write final temp
  [ -d "$state" ] || { echo 'error: state directory missing' >&2; return 1; }
  state=$(cd "$state" && pwd -P) || return 1
  guard="exec $(_fm_abacusai_quote "$bin_dir/fm-turnend-guard.sh")"
  arm="exec $(_fm_abacusai_quote "$bin_dir/fm-arm-pretool-check.sh") --claude"
  cd_guard="exec $(_fm_abacusai_quote "$bin_dir/fm-cd-pretool-check.sh") --claude"
  write="exec $(_fm_abacusai_quote "$bin_dir/fm-project-write-pretool-check.sh")"
  final=$(fm_abacusai_primary_settings_path "$state")
  temp=$(umask 077 && mktemp "$state/.abacusai-primary-settings.XXXXXX") || return 1
  if ! jq -n --arg guard "$guard" --arg arm "$arm" --arg cd "$cd_guard" --arg write "$write" '
    def cmd($c; $t): {type: "command", command: $c, timeout: $t};
    {hooks: {
      Stop: [{hooks: [cmd($guard; 30)]}],
      PreToolUse: [
        {matcher: "Bash", hooks: [cmd($arm; 10), cmd($cd; 10)]},
        {matcher: "Write|Edit|MultiEdit|NotebookEdit", hooks: [cmd($write; 10)]}
      ]}}
  ' > "$temp"; then
    rm -f "$temp"
    return 1
  fi
  chmod 600 "$temp" && mv -f "$temp" "$final"
}

# fm_abacusai_primary_hooks_loaded <state-dir>: true when this process descends
# from a primary seat launched by bin/fm-abacusai-primary.sh for this home: the
# launcher exports FM_ABACUSAI_PRIMARY_SETTINGS, abacusai passes it to its tool
# commands, and it must name this home's settings file, which must exist.
fm_abacusai_primary_hooks_loaded() {  # <state-dir>
  local want have
  [ -n "${FM_ABACUSAI_PRIMARY_SETTINGS:-}" ] && [ -f "$FM_ABACUSAI_PRIMARY_SETTINGS" ] || return 1
  want=$(cd "$1" 2>/dev/null && pwd -P) || return 1
  have=$(cd "$(dirname "$FM_ABACUSAI_PRIMARY_SETTINGS")" 2>/dev/null && pwd -P) || return 1
  [ "$have/$(basename "$FM_ABACUSAI_PRIMARY_SETTINGS")" = "$(fm_abacusai_primary_settings_path "$want")" ]
}

_fm_abacusai_quote() {  # <value>
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

_fm_abacusai_herdr_report() {  # <working|idle|release>
  local verb=report-agent tail="--state $1"
  if [ "$1" = release ]; then verb=release-agent; tail=; fi
  printf '%s' "if [ \"\${HERDR_ENV:-}\" = 1 ] && [ -n \"\${HERDR_PANE_ID:-}\" ]; then \"\${HERDR_BIN_PATH:-herdr}\" pane $verb \"\$HERDR_PANE_ID\" --source firstmate:abacusai --agent abacusai $tail >/dev/null 2>&1; fi; true"
}

# _fm_abacusai_status_line <plain-screen>: the bottom-most status line as
# `<row>\t<model>\t<row below, trimmed>`, or nothing. The status line is a
# horizontal rule, a space, the model's display name, ` • `, then the working
# directory, and it is the composer's top rule, so the row below it is the
# composer.
_fm_abacusai_status_line() {  # <plain-screen>
  printf '%s\n' "$1" | awk -v sep=' • ' -v rule='─' '
    { gsub(/\r/, ""); rows[NR] = $0 }
    END {
      for (n = 1; n <= NR; n++) {
        line = rows[n]
        i = index(line, sep)
        if (i == 0) continue
        head = substr(line, 1, i - 1)
        sub(/^[ \t]+/, "", head)
        if (index(head, rule) != 1) continue
        while (index(head, rule) == 1) head = substr(head, length(rule) + 1)
        if (substr(head, 1, 1) != " ") continue
        sub(/^ +/, "", head)
        sub(/ +$/, "", head)
        if (head == "") continue
        row = n
        model = head
      }
      if (row == 0) exit
      below = rows[row + 1]
      gsub(/^[ \t]+|[ \t]+$/, "", below)
      printf "%d\t%s\t%s\n", row, model, below
    }
  '
}

# fm_abacusai_status_model <plain-screen>: the model the bottom-most status
# line names, or nothing.
fm_abacusai_status_model() {  # <plain-screen>
  local line
  line=$(_fm_abacusai_status_line "$1")
  [ -n "$line" ] || return 0
  line=${line#*$'\t'}
  printf '%s\n' "${line%%$'\t'*}"
}

# fm_abacusai_idle_composer <plain-screen>: true when the row directly under
# the bottom-most status line is the bare `❯` of an empty, idle composer. A
# typed draft, the working placeholder, or a row the pane cut short all fail.
fm_abacusai_idle_composer() {  # <plain-screen>
  local line
  line=$(_fm_abacusai_status_line "$1")
  [ -n "$line" ] && [ "${line##*$'\t'}" = '❯' ]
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
#   working   either working signal is on screen: a spinner row ending
#             `(esc/ctrl+c to interrupt)`, or a composer row reading
#             `❯ enter to queue · <chord> to steer`
#   prompt    a permission prompt or the Rewind picker is up
#   idle      no working signal, and the row directly under the status line
#             is the bare `❯` of an empty composer: positive proof the live
#             TUI is waiting for input
#   unknown   anything else: an empty or unreadable capture, a typed draft, or
#             rows a narrow pane cut short, where a hidden signal cannot be
#             told from an ended turn
# Two independent working signals carry the busy reading, so a single
# changed vendor string cannot turn a running turn into idle, and idle needs
# its own positive row, so a layout that hides both signals cannot either; the
# version pin guards against a release that changes all of them.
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
  if fm_abacusai_idle_composer "$screen"; then
    printf 'idle'
    return 0
  fi
  printf 'unknown'
}
