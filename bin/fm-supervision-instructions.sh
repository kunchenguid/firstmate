#!/usr/bin/env bash
# Render the primary-harness supervision operating block for session start and
# the short repair line used by guards and turn-end hooks. On a non-Pi primary
# with a supervision protocol (claude, cursor, opencode, omp, grok, codex, agy) whose
# home runs the supervision host (fm_supervision_host_enabled in
# bin/fm-supervision-engine-lib.sh: by default on Claude, by
# config/supervision-host elsewhere, never with config/supervision-host-off), the block
# adds one state line and the host's main-side protocol
# (docs/supervision-protocols/supervision-host.md, whose lines tagged
# "{<harness>,...} " render only for the listed harnesses), and Grok's arm
# command becomes the host; on a home that does not run it the output is
# unchanged.
set -eu

# Template replacements must stay literal on Bash 5.2+ and stock macOS Bash.
shopt -u patsub_replacement 2>/dev/null || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$REPO_ROOT}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DOC_DIR="$REPO_ROOT/docs/supervision-protocols"

HARNESS=
READ_ONLY=0
AFK=0
AFK_MODE=away
X_MODE=0
REPAIR_LINE=0
QUEUE_PENDING=0
BRIEF=0

usage() {
  cat <<'EOF'
Usage: fm-supervision-instructions.sh [--harness <name>] [--read-only 0|1] [--afk 0|1] [--afk-mode away|quiet] [--x-mode 0|1] [--brief] [--repair-line] [--queue-pending 0|1]

Print the current primary harness's supervision operating instructions.
With --repair-line, print one concise repair instruction for guard and hook messages.
--brief keeps Claude's current-state lines, mode line, and steps 1-3, then one
pointer that repeats these flags without --brief. On every other harness --brief
changes nothing, so a first-action line is never dropped.
--afk-mode only matters when --afk 1 (present); it selects the away-mode vs
quiet-mode (kunchenguid/firstmate#2356) wording, and defaults to away.
EOF
}

bool_value() {
  case "$1" in
    1|true|TRUE|yes|YES) printf '1\n' ;;
    *) printf '0\n' ;;
  esac
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --harness)
      [ "$#" -gt 1 ] || { echo "error: --harness requires a value" >&2; exit 2; }
      HARNESS=$2
      shift 2
      ;;
    --read-only)
      [ "$#" -gt 1 ] || { echo "error: --read-only requires 0 or 1" >&2; exit 2; }
      READ_ONLY=$(bool_value "$2")
      shift 2
      ;;
    --afk)
      [ "$#" -gt 1 ] || { echo "error: --afk requires 0 or 1" >&2; exit 2; }
      AFK=$(bool_value "$2")
      shift 2
      ;;
    --afk-mode)
      [ "$#" -gt 1 ] || { echo "error: --afk-mode requires away or quiet" >&2; exit 2; }
      case "$2" in
        away|quiet) AFK_MODE=$2 ;;
        *) AFK_MODE=away ;;
      esac
      shift 2
      ;;
    --x-mode)
      [ "$#" -gt 1 ] || { echo "error: --x-mode requires 0 or 1" >&2; exit 2; }
      X_MODE=$(bool_value "$2")
      shift 2
      ;;
    --queue-pending)
      [ "$#" -gt 1 ] || { echo "error: --queue-pending requires 0 or 1" >&2; exit 2; }
      QUEUE_PENDING=$(bool_value "$2")
      shift 2
      ;;
    --brief)
      BRIEF=1
      shift
      ;;
    --repair-line)
      REPAIR_LINE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ -z "$HARNESS" ]; then
  HARNESS=$("$SCRIPT_DIR/fm-harness.sh" 2>/dev/null || printf unknown)
fi

case "$HARNESS" in
  hermes)
    echo 'error: hermes is a crewmate/scout adapter only; primary supervision is unsupported' >&2
    exit 1 ;;
  claude|codex|opencode|pi|grok|cursor|omp|agy) SNIPPET="$DOC_DIR/$HARNESS.md" ;;
  pi-signed) SNIPPET="$DOC_DIR/pi.md" ;;
  *) HARNESS=unknown; SNIPPET="$DOC_DIR/unknown.md" ;;
esac
[ -f "$SNIPPET" ] || SNIPPET="$DOC_DIR/unknown.md"
CODEX_PARK=0
if [ "$HARNESS" = codex ]; then
  if [ -x "$SCRIPT_DIR/fm-codex-stop-park.sh" ] && "$SCRIPT_DIR/fm-codex-stop-park.sh" --capable; then
    CODEX_PARK=1
  else
    SNIPPET="$DOC_DIR/codex-checkpoint.md"
  fi
fi
HOST_SNIPPET=
grok_arm='bin/fm-watch-arm.sh'
case "$HARNESS" in
  claude|cursor|opencode|omp|grok|codex|agy)
    # shellcheck source=bin/fm-supervision-engine-lib.sh
    . "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
    if fm_supervision_host_enabled "$CONFIG" "$HARNESS"; then
      HOST_SNIPPET="$DOC_DIR/supervision-host.md"
      grok_arm='bin/fm-supervision-host.sh park'
    fi
    ;;
esac

checkpoint_seconds=${FM_CODEX_WATCH_CHECKPOINT:-180}
pi_ext="$FM_ROOT/.pi/extensions/fm-primary-pi-watch.ts"
pi_turnend_ext="$FM_ROOT/.pi/extensions/fm-primary-turnend-guard.ts"
omp_ext="$FM_ROOT/.omp/extensions/fm-primary-omp-watch.ts"
omp_turnend_ext="$FM_ROOT/.omp/extensions/fm-primary-turnend-guard.ts"
x_mode_env="$CONFIG/x-mode.env"

# True when the active home is not the firstmate checkout: omp's extensions load
# from the checkout, and only the `fm <project>` launcher points them at another home.
omp_home_elsewhere=0
if [ "$(cd -P "$FM_HOME" 2>/dev/null && pwd -P || printf '%s' "$FM_HOME")" != "$(cd -P "$FM_ROOT" 2>/dev/null && pwd -P || printf '%s' "$FM_ROOT")" ]; then
  omp_home_elsewhere=1
fi
# shellcheck disable=SC2016  # backticks are literal markdown in the rendered text
if [ "$omp_home_elsewhere" -eq 1 ]; then
  omp_restart_long='exit omp and relaunch through `fm <project>`, which sets FM_HOME and --cwd; a bare omp or /resume from the firstmate checkout does not register the extensions for this home'
  omp_restart_short='exit omp and relaunch through `fm <project>`'
else
  omp_restart_long="restart omp inside this home; pass \`-e $omp_turnend_ext -e $omp_ext\` only when omp must start from another directory, because omp loads a file named both ways twice"
  omp_restart_short='restart omp inside this home'
fi

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

x_mode_env_sh=$(shell_quote "$x_mode_env")

if [ "$X_MODE" -eq 0 ] && [ -f "$x_mode_env" ]; then
  X_MODE=1
fi

render_snippet() {  # [snippet]
  local line tags snippet=${1:-$SNIPPET} codex_tag=codex-checkpoint stop_before_step4=0
  [ "$CODEX_PARK" -eq 0 ] || codex_tag=codex-park
  if [ "$BRIEF" -eq 1 ] && [ "$HARNESS" = claude ] && [ "$snippet" = "$SNIPPET" ]; then
    stop_before_step4=1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$stop_before_step4" -eq 1 ]; then
      case "$line" in
        '4.'*) break ;;
      esac
    fi
    case "$line" in
      '{'*'} '*)
        tags=${line%%\} *}
        tags=${tags#\{}
        case ",$tags," in
          *",$HARNESS,"*) ;;
          *",$codex_tag,"*) [ "$HARNESS" = codex ] || continue ;;
          *) continue ;;
        esac
        line=${line#*\} }
        ;;
    esac
    line=${line//__FM_PI_EXT__/$pi_ext}
    line=${line//__FM_PI_TURNEND_EXT__/$pi_turnend_ext}
    line=${line//__FM_OMP_RESTART_LONG__/$omp_restart_long}
    line=${line//__FM_OMP_RESTART_SHORT__/$omp_restart_short}
    line=${line//__FM_OMP_EXT__/$omp_ext}
    line=${line//__FM_OMP_TURNEND_EXT__/$omp_turnend_ext}
    line=${line//__FM_X_MODE_ENV_SH__/$x_mode_env_sh}
    line=${line//__FM_X_MODE_ENV__/$x_mode_env}
    line=${line//__FM_GROK_ARM__/$grok_arm}
    printf '%s\n' "$line"
  done < "$snippet"
}

repair_line() {
  if [ "$READ_ONLY" -eq 1 ]; then
    printf '%s\n' 'Watcher repair belongs to the session holding the fleet lock; do not drain, arm, or repair from this read-only session.'
    return 0
  fi
  if [ "$AFK" -eq 1 ]; then
    if [ "$AFK_MODE" = quiet ]; then
      printf '%s\n' 'Quiet mode owns watcher supervision; load /quiet and ensure the daemon is running instead of starting normal supervision directly.'
    else
      printf '%s\n' 'Away mode owns watcher supervision; load /afk and ensure the daemon is running instead of starting normal supervision directly.'
    fi
    return 0
  fi

  prefix=
  if [ "$QUEUE_PENDING" -eq 1 ]; then
    prefix='After draining queued wakes, '
  fi
  if [ "$X_MODE" -eq 1 ]; then
    prefix="${prefix}source ${x_mode_env_sh} first, then "
  fi

  case "$HARNESS" in
    claude)
      printf '%s%s\n' "$prefix" 'watcher supervision needs Stop-owned automatic recovery; inspect the hook registration and startup status before ending the turn.'
      ;;
    codex)
      if [ "$CODEX_PARK" -eq 1 ]; then
        printf '%s%s\n' "$prefix" 'watcher supervision is owned by the Codex asynchronous Stop park; inspect state/.codex-park.json and the native hook registration before ending blind.'
      else
        printf '%s%s%s%s\n' "$prefix" 'repair missing watcher supervision with a foreground checkpoint: bin/fm-watch-checkpoint.sh --seconds ' "$checkpoint_seconds" '.'
      fi
      ;;
    pi|pi-signed)
      printf '%s%s%s%s%s%s\n' "$prefix" 'repair a missing or failed watcher cycle with the Pi tool fm_watch_arm_pi, or restart Pi with -e ' "$pi_turnend_ext" ' -e ' "$pi_ext" ' if the extensions are not loaded.'
      ;;
    omp)
      # shellcheck disable=SC2016  # backticks are literal markdown in the rendered text
      if [ "$omp_home_elsewhere" -eq 1 ]; then
        printf '%s%s%s%s%s%s\n' "$prefix" 'repair a missing or failed watcher cycle with the omp tool fm_watch_arm_omp, or exit omp and relaunch through `fm <project>` (the launcher sets FM_HOME and --cwd) so ' "$omp_turnend_ext" ' and ' "$omp_ext" ' load for this home; a bare omp or /resume from the firstmate checkout does not register the extensions for this home.'
      else
        printf '%s%s%s%s%s%s\n' "$prefix" 'repair a missing or failed watcher cycle with the omp tool fm_watch_arm_omp, or restart omp inside this home so ' "$omp_turnend_ext" ' and ' "$omp_ext" ' auto-load from .omp/extensions/ (use -e with both paths only when starting omp from another directory).'
      fi
      ;;
    opencode)
      printf '%s%s\n' "$prefix" 'repair missing watcher supervision by letting the OpenCode TUI plugin arm after idle; use bin/fm-watch-arm.sh only as a manual recovery probe if the plugin reports failure.'
      ;;
    grok)
      printf '%s%s%s%s\n' "$prefix" 'repair missing watcher supervision with ' "$grok_arm" ' as its own Grok tracked background task, never shell &.'
      ;;
    cursor)
      printf '%s%s\n' "$prefix" 'watcher supervision is owned by the stop-hook park; inspect the hook registration and watcher startup path before ending the turn.'
      ;;
    agy)
      if [ -e "$CONFIG/agy-async" ]; then
        if [ -n "$HOST_SNIPPET" ]; then
          printf '%s%s\n' "$prefix" 'supervision is owned by the Stop hook (.agents/hooks.json -> bin/fm-turnend-guard-agy.sh running the supervision host); inspect the hook registration and supervision host startup path before ending the turn.'
        else
          printf '%s%s\n' "$prefix" 'watcher supervision is owned by the Stop hook (.agents/hooks.json -> bin/fm-turnend-guard-agy.sh); inspect the hook registration and watcher startup path before ending the turn.'
        fi
      elif [ -n "$HOST_SNIPPET" ]; then
        printf '%s%s\n' "$prefix" 'supervision is owned by the Stop-hook park (.agents/hooks.json -> bin/fm-turnend-guard-agy.sh running the supervision host); inspect the hook registration and supervision host startup path before ending the turn.'
      else
        printf '%s%s\n' "$prefix" 'watcher supervision is owned by the Stop-hook park (.agents/hooks.json -> bin/fm-turnend-guard-agy.sh); inspect the hook registration and watcher startup path before ending the turn.'
      fi
      ;;
    *)
      printf '%s%s\n' "$prefix" 'repair missing watcher supervision according to the session-start block for this harness; do not use shell &.'
      ;;
  esac
}

ordinary_wake_line() {
  case "$HARNESS" in
    claude)
      printf '%s\n' '- Ordinary wake: the Stop-owned auto-arm (bin/fm-claude-stop-autoarm.sh) already owns watcher continuity; drain and handle the wake, and do not arm another cycle yourself.'
      ;;
    codex)
      if [ "$CODEX_PARK" -eq 1 ]; then
        printf '%s\n' '- Ordinary wake: the Codex Stop hook (bin/fm-codex-stop-park.sh) already owns watcher continuity; drain and handle the wake, and do not arm another cycle yourself.'
      else
        printf '%s\n' '- Ordinary wake: take the next foreground bin/fm-watch-checkpoint.sh checkpoint as directed below.'
      fi
      ;;
    pi|pi-signed)
      printf '%s\n' '- Ordinary wake: the Pi extension already owns watcher continuity; do not arm another cycle.'
      ;;
    omp)
      printf '%s\n' '- Ordinary wake: the omp extension already owns watcher continuity; do not arm another cycle.'
      ;;
    opencode)
      printf '%s\n' '- Ordinary wake: the OpenCode TUI plugin already owns watcher continuity; do not arm manually.'
      ;;
    grok)
      printf '%s%s%s\n' '- Ordinary wake: re-arm exactly one ' "$grok_arm" ' Grok tracked background task as directed below.'
      ;;
    cursor)
      printf '%s\n' '- Ordinary wake: the stop-hook park (bin/fm-turnend-guard-cursor.sh) already owns watcher continuity; drain and handle the wake, and do not arm another cycle yourself.'
      ;;
    agy)
      if [ -e "$CONFIG/agy-async" ]; then
        printf '%s\n' '- Ordinary wake: the Stop hook (bin/fm-turnend-guard-agy.sh) already owns watcher continuity; drain and handle the wake, and do not arm another cycle yourself.'
      else
        printf '%s\n' '- Ordinary wake: the Stop-hook park (bin/fm-turnend-guard-agy.sh) already owns watcher continuity; drain and handle the wake, and do not arm another cycle yourself.'
      fi
      ;;
    *)
      printf '%s\n' '- Ordinary wake: follow the continuation in the harness protocol below; do not use shell &.'
      ;;
  esac
}

if [ "$REPAIR_LINE" -eq 1 ]; then
  repair_line
  exit 0
fi

RULE='================================================================================'
printf '%s\n' "$RULE"
printf 'SUPERVISION OPERATING INSTRUCTIONS - primary harness: %s\n' "$HARNESS"
printf '%s\n' "$RULE"
printf 'Current state:\n'
if [ "$READ_ONLY" -eq 1 ]; then
  printf '%s\n' '- Lock: read-only; do not drain, arm, spawn, steer, merge, or repair fleet state here.'
else
  printf '%s\n' '- Lock: held by this session; this session owns normal supervision unless away mode says otherwise.'
fi
if [ "$AFK" -eq 1 ]; then
  if [ "$AFK_MODE" = quiet ]; then
    printf '%s\n' '- Quiet mode: active; load /quiet and keep normal harness supervision paused while the daemon owns the watcher. Ordinary captain chat does NOT exit it - only an explicit /quiet off does.'
  else
    printf '%s\n' '- Away mode: active; load /afk and keep normal harness supervision paused while the daemon owns the watcher.'
  fi
else
  printf '%s\n' '- Away/quiet mode: inactive.'
fi
if [ "$X_MODE" -eq 1 ]; then
  printf '%s%s%s\n' '- X mode: active; source ' "$x_mode_env" ' before launching any watcher process so the 30s cadence is inherited.'
else
  printf '%s\n' '- X mode: inactive; use the default watcher cadence.'
fi
if [ -n "$HOST_SNIPPET" ]; then
  if [ "$BRIEF" -eq 1 ] && [ "$HARNESS" = claude ]; then
    printf '%s\n' '- Supervision host: on; it takes away-posture wakes and, where the dialog mirror is verified, eligible attended wakes itself, and hands the rest to you (protocol from the Full protocol command at the end of this block).'
  else
    printf '%s\n' '- Supervision host: on; it takes away-posture wakes and, where the dialog mirror is verified, eligible attended wakes itself, and hands the rest to you (protocol at the end of this block).'
  fi
fi
ordinary_wake_line
printf '\n'
render_snippet
printf '\n'
if [ "$BRIEF" -eq 1 ] && [ "$HARNESS" = claude ]; then
  printf 'Full protocol: bin/fm-supervision-instructions.sh --harness %s --read-only %s --afk %s --afk-mode %s --x-mode %s\n' \
    "$HARNESS" "$READ_ONLY" "$AFK" "$AFK_MODE" "$X_MODE"
elif [ -n "$HOST_SNIPPET" ]; then
  render_snippet "$HOST_SNIPPET"
  printf '\n'
fi
