#!/usr/bin/env bash
# Detect the agent harness this process tree runs on.
# Usage: fm-harness.sh                  print own harness: claude|codex|opencode|pi|pi-signed|grok|kimi|cursor|gemini|muse|rovo|omp|agy|devin|commandcode|polytoken|cortex|kiro|hermes|abacusai|quarscope|unknown
#        fm-harness.sh crew             print the effective CREWMATE harness
#                                        (config/crew-harness; "default" resolves to own)
#        fm-harness.sh secondmate [id]  print the harness the PRIMARY uses to launch
#                                        SECONDMATE agents: config/secondmate-harness ->
#                                        config/crew-harness -> own. "default" or absent
#                                        defers to the crew resolution, so an unset
#                                        secondmate-harness behaves exactly as the crew
#                                        harness did before this knob existed. With a
#                                        secondmate id, a "mate <id>:" override line wins
#                                        over the default line.
#        fm-harness.sh secondmate-model [id]
#                                        print the optional MODEL token from
#                                        config/secondmate-harness, or empty when absent.
#                                        An id selects that mate's override line first.
#        fm-harness.sh secondmate-effort [id]
#                                        print the optional EFFORT token from
#                                        config/secondmate-harness, or empty when absent.
#                                        An id selects that mate's override line first.
#        fm-harness.sh validate-native-effort <harness> <model> <effort>
#                                        Refuse ultra unless the harness is pi or
#                                        pi-signed and the model explicitly names
#                                        codex-native/<id>. Other efforts retain
#                                        their adapter's existing policy. Native
#                                        Codex validates model support at startup.
#        fm-harness.sh ancestry [<pid>] print "<strength> <harness>" for the nearest
#                                        harness process at or above <pid> (default this
#                                        process), or nothing when the walk finds none.
#                                        Ancestry evidence only, with no marker layer, so
#                                        a real harness process can be asked what the walk
#                                        makes of it (tests/fm-harness-liveness-drift-live-e2e.test.sh).
#        fm-harness.sh ancestry-descent [<pid>] [<leaf-pid>...]
#                                        print each DISTINCT "<strength> <harness>" the walk
#                                        reaches from the vantages on the UPWARD path
#                                        between the deepest descendant of <pid> and <pid>
#                                        itself, deepest first. Same evidence-only purpose
#                                        as `ancestry`, asked from the vantage point a tool
#                                        subprocess actually occupies rather than from the
#                                        top of the session, which is the only place a
#                                        harness behind an interpreter shim can be seen at
#                                        comm strength. Optional <leaf-pid> values restrict
#                                        which descendants may be chosen as the deepest one,
#                                        so a caller that knows the terminal's foreground
#                                        process group can keep a backgrounded process out
#                                        of the selection.
# docs/configuration.md "Choose the secondmate harness" owns the pin-file schema
# and resolution contract; the usage above owns the resolver command arguments.
# Detection evidence and precedence:
#   Markers  - verified environment variables a harness publishes about itself.
#              Cheap and unambiguous about WHICH harness set them, but they are
#              ordinary environment state: a child inherits them, and a terminal
#              multiplexer can replay a stale one into an unrelated session.
#   Ancestry - the nearest harness process in this process's parent chain. This
#              is the structural fact about who actually owns the process tree,
#              so it is what settles a disagreement.
# detect_own is the single owner of how the two combine; harness_marker and
# harness_ancestry only report evidence. Record each newly verified env marker
# in harness_marker, and each newly verified command name in harness_ancestry.
# Supervision-branch primary pin: a supervision branch running as its own
# process under another harness (a Pi engine under a Claude primary detects as
# pi) would otherwise resolve "own" - and with it an absent or "default"
# config/crew-harness or config/secondmate-harness - to its own harness and
# dispatch crew there. While FM_SUPERVISION_ACTOR=branch, a non-empty
# FM_SUPERVISION_PRIMARY_HARNESS names the primary's harness and replaces
# detection for the own, crew, and secondmate resolutions; a value that names
# no known harness refuses (exit 2, nothing on stdout) instead of resolving.
# Outside the branch actor the pin is ignored, and the evidence-only ancestry
# verbs never consult it.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-cursor-lib.sh
. "$SCRIPT_DIR/fm-cursor-lib.sh"
# shellcheck source=bin/fm-gemini-lib.sh
. "$SCRIPT_DIR/fm-gemini-lib.sh"
# shellcheck source=bin/fm-hermes-process-lib.sh
. "${SCRIPT_DIR:-/}/fm-hermes-process-lib.sh"
# shellcheck source=bin/fm-omp-process-lib.sh
. "${SCRIPT_DIR:-/}/fm-omp-process-lib.sh"
# shellcheck source=bin/fm-agy-process-lib.sh
. "${SCRIPT_DIR:-/}/fm-agy-process-lib.sh"
# shellcheck source=bin/fm-quarscope-process-lib.sh
. "${SCRIPT_DIR:-/}/fm-quarscope-process-lib.sh"

# Keep the parent walks in sync with fm_harness_ancestry_pids in
# bin/fm-session-lock-lib.sh. Otherwise the deeply nested Codex SessionStart
# probes can miss the native process while the session lock still names it.
# See docs/verification/runtime-backends.md for measured hook depths.
HARNESS_ANCESTRY_HOPS=16

# Print the harness named by a verified environment marker, or nothing when no
# marker is present. Markers only report what the environment CLAIMS; detect_own
# decides whether that claim survives contradicting ancestry.
harness_marker() {
  if [ "${FM_HERMES_HARNESS:-}" = hermes ] && [ "$(harness_ancestry | awk '{print $2}')" = hermes ]; then
    echo hermes; return
  fi
  # Cursor is tested BEFORE claude, deliberately. cursor-agent does NOT clear an
  # inherited CLAUDECODE, so a cursor session started by hand from a claude
  # primary carries BOTH markers and whichever is tested first wins. This
  # ordering only settles the case where ancestry finds nothing to arbitrate
  # with; a nearer claude ancestor still outranks both in detect_own.
  # Verified live on cursor-agent 2026.08.11-e8db854: CURSOR_INVOKED_AS=cursor-agent
  # is set on the agent process itself, and CURSOR_AGENT=1 is set for the
  # child/tool processes this script runs as.
  [ "${CURSOR_AGENT:-}" = "1" ] && { echo cursor; return; }
  [ "${CURSOR_INVOKED_AS:-}" = "cursor-agent" ] && { echo cursor; return; }
  # Gemini is checked BEFORE claude for exactly cursor's reason above: the
  # Gemini CLI does NOT clear an inherited CLAUDECODE, so a gemini worker
  # launched from a claude primary carries BOTH markers and whichever is
  # tested first wins. Verified live on gemini-cli 0.58.0: a tool process
  # spawned by a gemini worker under a claude primary reported GEMINI_CLI=1
  # AND CLAUDECODE=1 together. GEMINI_CLI is gemini's own and is unset in the
  # launching environment, so ordering it first is what makes the verdict
  # correct; bin/fm-spawn.sh additionally clears the foreign markers at the
  # launch boundary. Both are kept for the same reason cursor keeps both.
  # AI_AGENT is deliberately NOT used: it was present in that same process
  # carrying the claude primary's value (claude-code_2-1-260_agent), so it is
  # an inherited launcher marker, not a Gemini identity.
  [ "${GEMINI_CLI:-}" = "1" ] && { echo gemini; return; }
  # rovo (Atlassian Rovo CLI) sets ATLASSIAN_AGENT_TYPE=rovo, ROVODEV_CLI=1, and
  # AGENT=rovodev_cli on its tool subprocesses (verified, rovo 202609.1.2). It does
  # NOT scrub an inherited CLAUDECODE, so a rovo worker launched from a claude
  # session carries both markers - this must be tested BEFORE the CLAUDECODE line,
  # the same ordering hazard cursor documents above (see issue #3517). bin/fm-spawn.sh
  # additionally clears foreign markers at rovo's launch boundary as defense in depth.
  [ "${ATLASSIAN_AGENT_TYPE:-}" = "rovo" ] && { echo rovo; return; }
  [ "${ROVODEV_CLI:-}" = "1" ] && { echo rovo; return; }
  # omp (Oh My Pi) publishes NO harness-identity marker of its own: verified on
  # omp 18.1.11 that PI_CODING_AGENT is absent from the binary and that the
  # default profile sets neither PI_CODING_AGENT_DIR nor OMP_PROFILE in the
  # process environment. FM_OMP_HARNESS=omp is therefore a Firstmate-OWNED
  # launch marker, established by bin/fm-spawn.sh at the omp launch boundary
  # (which also clears every foreign marker) and by the omp primary command in
  # docs/configuration.md under Install and launch. It is a PRECEDENCE override,
  # never evidence on its own: it wins
  # over an inherited CLAUDECODE only when an omp process is genuinely in the
  # ancestry, so `FM_OMP_HARNESS=omp omp` started from a Claude pane identifies
  # as omp, while the same variable leaking from an omp secondmate into that
  # home's claude worker (whose ancestry holds no omp) changes nothing. The
  # anchored ancestry arm below covers a plain hand-started `omp` by itself.
  if [ "${FM_OMP_HARNESS:-}" = omp ] && ancestry_names_omp; then
    echo omp
    return
  fi
  # QuarScope Harness exports QUARSCOPE_HARNESS=1 into every tool subprocess
  # and does not scrub inherited foreign markers, so test it before claude.
  # Ancestry (bin/fm-quarscope-process-lib.sh) settles a nested real harness.
  [ "${QUARSCOPE_HARNESS:-}" = "1" ] && { echo quarscope; return; }
  [ "${CLAUDECODE:-}" = "1" ] && { echo claude; return; }
  if [ "${PI_CODING_AGENT:-}" = "true" ]; then
    if [ "${FM_PI_HARNESS:-}" = pi-signed ]; then echo pi-signed; else echo pi; fi
    return
  fi
  # grok set GROK_AGENT=1 for its child/tool processes (verified, grok 0.2.73).
  # It does NOT set CLAUDECODE despite being Claude-Code-compatible, so the marker
  # is unambiguous WHEN PRESENT - but it is not guaranteed present. A grok 1.0.0
  # hook process carries GROK_HOOK_EVENT, GROK_HOOK_NAME, GROK_SESSION_ID, and
  # GROK_WORKSPACE_ROOT with no GROK_AGENT at all (verified from the live process
  # environment of a wedged grok 1.0.0 Stop hook, 2026-08-07). Treat this marker as
  # a fast path only; the ancestry walk below is what actually guarantees grok is
  # identified, and any rule that must be RELIABLE under grok has to test the hook
  # markers too (see .claude/settings.json Stop entries, docs/turnend-guard.md).
  [ "${GROK_AGENT:-}" = "1" ] && { echo grok; return; }
  # codex, opencode, kimi, muse, agy, devin, commandcode, polytoken, cortex, kiro, and abacusai publish no harness-identity marker at all, so
  # they are never named here and are identified by ancestry alone. That is the
  # whole reason a foreign marker must not outrank ancestry: with markers winning
  # unconditionally, any retained CLAUDECODE would silently rename one of them.
  # muse's only documented child variable is MUSE_CURRENT_SESSION_LOG, a
  # per-session log PATH rather than an identity, and its export to tool
  # subprocesses is unverified (verified: muse 0.1.0-R708.1). Do NOT promote it
  # to a marker without verifying it reaches children AND that it cannot survive
  # in a multiplexer's stored environment.
  return 0
}

# True when an omp process sits within the walk's reach of this one. The same
# identity as the ancestry walk below (bin/fm-omp-process-lib.sh), kept separate
# so the marker precedence above can demand real process evidence before
# trusting FM_OMP_HARNESS.
ancestry_names_omp() {
  local pid=$$ comm args hop=0
  while [ "$hop" -lt "$HARNESS_ANCESTRY_HOPS" ]; do
    hop=$((hop + 1))
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
    args=$(ps -o args= -p "$pid" 2>/dev/null) || args=
    fm_omp_process_matches "$comm" "$args" && return 0
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -n "$pid" ] && [ "$pid" -gt 1 ] || return 1
  done
  return 1
}

# Print "<strength> <harness>" when one process identifies a harness, or nothing.
# Strength records how the match was made:
#   comm - the ancestor's own executable name identifies the harness. This is a
#          structural fact about the running program, so it outranks a marker.
#   args - a bare interpreter matched only because a harness name appears in the
#          script path it was handed. This is the weakest inference in this file
#          (any node process holding a harness-shaped path matches it), so it is
#          used only when no marker is present.
harness_process_verdict() {  # <pid>
  local pid=$1 comm args argv0
  comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 0
  argv0=$(fm_cursor_argv0_for_pid "$pid" "$comm" 2>/dev/null || true)
  if fm_cursor_process_matches "$comm" '' "$argv0"; then
    echo "comm cursor"
    return
  fi
  if fm_gemini_path_is_gemini "$comm"; then
    echo "comm gemini"
    return
  fi
  args=$(ps -o args= -p "$pid" 2>/dev/null) || args=
  if fm_quarscope_process_matches "$comm" "$argv0" "$args" "$pid"; then
    echo "comm quarscope"
    return
  fi
  if fm_hermes_process_matches "$args" "$pid"; then
    echo "comm hermes"
    return
  fi
  # omp, compiled binary or bun package (bin/fm-omp-process-lib.sh owns both
  # shapes). It sits above the node*|python* interpreter fallback deliberately:
  # the optional claude-bridge extension runs a nested executable literally
  # named `claude` with its own node child, and that fallback's *claude* args
  # glob would otherwise claim it if that subtree were ever walked.
  if fm_omp_process_matches "$comm" "$args"; then
    echo "comm omp"
    return
  fi
  case "$(basename -- "$comm")" in
    # gemini precedes claude here for the same precedence reason as the
    # marker layer above, so a gemini worker under a claude primary is never
    # read as claude. This arm covers a natively-named gemini binary only.
    # It does NOT reach the currently installed CLI, which is a node bundle
    # (~/.local/bin/gemini -> @google/gemini-cli/bundle/gemini.js): modern
    # Node on Linux reports `comm` as MainThread rather than node (measured
    # on Node v24.20.0), so neither this arm nor the node interpreter arm
    # below matches a live gemini process. GEMINI_CLI above is therefore
    # load-bearing for gemini rather than a fast path, which is why gemini
    # is not offered as a primary or secondmate harness. Do NOT add
    # MainThread to the interpreter arm to close this: that would make the
    # args of EVERY node process searchable and let an unrelated node
    # command carrying a harness name in its arguments claim an identity.
    *claude*) echo "comm claude"; return ;;
    *codex*) echo "comm codex"; return ;;
    *opencode*) echo "comm opencode"; return ;;
    *grok*) echo "comm grok"; return ;;
    kimi) echo "comm kimi"; return ;;
    rovo) echo "comm rovo"; return ;;
      # muse's installed launcher ~/.local/bin/muse execs ~/.local/bin/muse-bin-<version>
      # (verified in the published launcher, muse 0.1.0-R708.1), so the live process
      # name carries the version and CHANGES on every auto-update. Match the stable
      # prefix rather than any exact name. Deliberately anchored, never *muse*, so
      # unrelated commands (musescore, amuse) cannot be misread as this harness.
    muse|muse-bin-*) echo "comm muse"; return ;;
    # Both Pi identities share this launcher name. Ancestry can only prove the
    # FAMILY; only the launch-boundary marker selects the signed identity, which
    # is why detect_own keeps a marker that agrees on the family.
    pi-signed) echo "comm pi"; return ;;
    pi) echo "comm pi"; return ;;
    # agy (Antigravity CLI) has used the exact process names `agy` and
    # `antigravity` (verified, agy 1.5.20: the Homebrew wrapper launches a
    # process named antigravity). Anchored, never *agy* or *antigravity*, so
    # unrelated commands cannot be misread as this harness. Its Linux sandbox
    # init runs as `exe`, which counts only with agy CLI evidence in argv[0];
    # bin/fm-agy-process-lib.sh owns that rule. agy
    # publishes no harness-identity marker of its own (a live TUI
    # carries no AGY_* or ANTIGRAVITY_* variable; AGENT=1 seen there is an
    # inherited launcher value, not an agy identity), so like muse it is
    # detected by ancestry alone.
    agy|antigravity|exe)
      # argv0 is the unflattened argv[0] read above, so an install path with
      # spaces keeps the antigravity-cli or agy evidence `exe` needs.
      if fm_agy_process_matches "$comm" "$argv0"; then
        echo "comm agy"
        return
      fi
      ;;
    # polytoken (Polytoken CLI) is a daemon-plus-TUI whose per-session daemon
    # process name is exactly `polytoken` (verified live on 0.8.19: a TUI
    # session's daemon runs as comm `polytoken` at ppid 1, and a shell tool
    # subprocess's parent IS the daemon, so the walk from any real tool
    # subprocess reaches it at hop one). Anchored, never *polytoken*, so
    # unrelated commands containing that fragment cannot be misread as this
    # harness. polytoken publishes no harness-identity marker of its own and
    # does not clear inherited foreign markers (verified: AGENT=1,
    # ORCA_AGENT_HOOK_ENV, and ORCA_OPENCODE_AGENT from the launching session
    # reached a worker tool subprocess), so like kimi, muse, agy, and devin it
    # is detected by ancestry alone, and bin/fm-spawn.sh clears the foreign
    # markers at its launch boundary as defense in depth.
    polytoken) echo "comm polytoken"; return ;;
    devin) echo "comm devin"; return ;;
    # Cortex Code is a Bun-compiled single binary whose process name is exactly
    # `cortex` (verified, cortex 1.1.104: /proc comm=cortex, exe=cortex). It
    # publishes only CORTEX_* variables to its own hooks, never an identity
    # marker a parent harness could not also carry, so like devin it is
    # detected by anchored ancestry alone.
    cortex) echo "comm cortex"; return ;;
    # The Abacus AI CLI (abacusai) is a native single binary whose process name
    # is exactly `abacusai` (verified, abacusai 2.10.23 on macOS: `ps -o comm=`
    # prints ~/.abacusai/versions/<version>/abacusai, so only the basename is
    # stable; the npm shim execs the binary in place). It sets no identity
    # marker on its own process and passes an inherited CLAUDECODE through to
    # its hooks and tools, so anchored ancestry is what keeps a leaked marker
    # from reading it as claude; bin/fm-abacusai-exec.sh also clears the Claude
    # markers at the launch boundary. A crewmate, a scout, or a primary seat
    # launched by bin/fm-abacusai-primary.sh; never a secondmate.
    abacusai) echo "comm abacusai"; return ;;
    hermes) echo "comm hermes"; return ;;
    # Command Code runs as a node bundle that sets its own process title, so
    # the kernel process name is exactly `command-code` (verified, Command Code
    # 1.74.1: comm=command-code and the rewritten argv is the same word).
    # Anchored, so an unrelated command containing that fragment never matches.
    command-code) echo "comm commandcode"; return ;;
    # kiro (Kiro CLI) publishes no harness-identity marker of its own (a live
    # 2.21.4 tool subprocess carries no KIRO_* identity variable; KIRO_HOME is
    # a firstmate-set config-relocation path, not an identity), so like muse
    # and agy it is detected by ancestry alone. The installed command is a
    # toolbox/aim-sandbox wrapper whose foreground process name is exactly
    # `kiro-cli` (verified, kiro-cli 2.21.4: `ps -o comm=` and tmux
    # #{pane_current_command} both report kiro-cli; the aim-sandbox and the
    # compiled bun/node binary run as descendants). Anchored, never *kiro*, so
    # unrelated commands cannot be misread as this harness. kiro is a
    # crewmate/scout adapter only and is never a primary or secondmate, so
    # this arm only lets a kiro crewmate identify its own harness.
    kiro-cli) echo "comm kiro"; return ;;
    node*|python*)
      # Bare interpreter: match the harness name in its script path.
      args=$(ps -o args= -p "$pid" 2>/dev/null)
      if fm_gemini_args_are_gemini "$args"; then
        echo "args gemini"
        return
      fi
      case "$args" in
        *claude*) echo "args claude"; return ;;
        *codex*) echo "args codex"; return ;;
        *opencode*) echo "args opencode"; return ;;
        *grok*) echo "args grok"; return ;;
        *" pi "*|*/pi) echo "args pi"; return ;;
      esac ;;
  esac
}

# Print the verdict for the NEAREST harness process in the parent chain, or
# nothing when the walk finds none. The nearest match wins, so a worker nested
# inside another harness resolves to its own harness.
harness_ancestry() {  # [<pid>]
  local pid=${1:-$$} verdict hop=0
  while [ "$hop" -lt "$HARNESS_ANCESTRY_HOPS" ]; do
    hop=$((hop + 1))
    verdict=$(harness_process_verdict "$pid")
    [ -z "$verdict" ] || { echo "$verdict"; return; }
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    # Stop only once the walk has EXAMINED the top of the chain. Inside a PID
    # namespace the harness itself is pid 1 - a container, or the `codex sandbox`
    # this boundary was proven in - so breaking as soon as the next pid is 1
    # skips the one process that identifies the session and hands the verdict
    # straight back to a retained marker. A host's real pid 1 (init, systemd,
    # launchd) matches no harness name above, so examining it costs one ps call
    # and can introduce no false positive.
    case "$pid" in '' | *[!0-9]*) break ;; esac
    [ "$pid" -ge 1 ] || break
  done
  return 0
}

# Print the pids on the UPWARD path between the deepest descendant of <root> and
# <root> itself, deepest first. Optional <eligible-leaf-pid> values restrict which
# descendants may be chosen as that deepest one; with none given every descendant
# is eligible. Limit the search to HARNESS_ANCESTRY_HOPS edges below the root
# so a deep or pathological tree cannot make this walk unbounded.
process_descent_path() {  # <root> [<eligible-leaf-pid>...]
  local root=${1:-$$} eligible any hit pairs frontier next pid child parent verdict
  local parents='' depth=0 best best_depth=0 best_strength='' hops=0
  case "$root" in '' | *[!0-9]*) return 0 ;; esac
  shift 2>/dev/null || true
  eligible=" ${*+$*} "
  any=0
  [ "$#" -eq 0 ] && any=1
  pairs=$(ps -eo pid=,ppid= 2>/dev/null) || { printf '%s\n' "$root"; return 0; }
  best=$root
  frontier=$root
  while [ -n "$frontier" ] && [ "$depth" -lt "$HARNESS_ANCESTRY_HOPS" ]; do
    next=
    for pid in $frontier; do
      while read -r child parent; do
        [ "$parent" = "$pid" ] || continue
        [ "$child" != "$pid" ] || continue
        parents="$parents $child:$pid"
        next="$next $child"
        if [ "$any" = 1 ]; then
          hit=1
        else
          case "$eligible" in
            *" $child "*) hit=1 ;;
            *) hit=0 ;;
          esac
        fi
        if [ "$hit" = 1 ]; then
          verdict=$(harness_process_verdict "$child")
          if [ $((depth + 1)) -gt "$best_depth" ]; then
            best=$child
            best_depth=$((depth + 1))
            best_strength=${verdict%% *}
          # At equal depth, prefer the leaf whose own executable reaches comm
          # strength. Otherwise an earlier MCP interpreter carrying a foreign
          # harness path can hide a native harness sibling purely through ps
          # ordering. This repairs the chosen path's comm-strength guarantee;
          # args-strength foreign verdicts remain excluded from cross-checking.
          elif [ $((depth + 1)) -eq "$best_depth" ] \
            && [ "$best_strength" != comm ] && [ "${verdict%% *}" = comm ]; then
            best=$child
            best_strength='comm'
          fi
        fi
      done <<EOF
$pairs
EOF
    done
    frontier=$next
    depth=$((depth + 1))
  done

  pid=$best
  while [ -n "$pid" ] && [ "$hops" -le "$HARNESS_ANCESTRY_HOPS" ]; do
    printf '%s\n' "$pid"
    [ "$pid" != "$root" ] || break
    parent=
    case "$parents" in
      *" $pid:"*)
        parent=${parents##*" $pid:"}
        parent=${parent%% *} ;;
    esac
    pid=$parent
    hops=$((hops + 1))
  done
}

# Print each DISTINCT "<strength> <harness>" verdict harness_ancestry reaches from
# the vantages on the upward path between the deepest descendant of <root> and
# <root>, one per line, deepest first.
#
# Why a descent path and not <root> alone: detect_own always runs from a TOOL
# SUBPROCESS inside a session, never from the process at the top of it, and that
# difference decides whether a retained foreign marker can rename the session. A
# harness that ships as an interpreter shim spawning its native binary as a CHILD
# is only args strength when asked from the shim, and detect_own hands an
# args-strength verdict straight back to the marker; the native child is comm
# strength and outranks it. Asking from below is what puts the question at the
# vantage point a real session uses, so a guard built on this can assert the
# strength the shipped guarantee actually depends on
# (tests/fm-harness-liveness-drift-live-e2e.test.sh).
#
# Why the upward path and not the whole subtree: harness_ancestry only ever climbs,
# so a SIBLING branch is a vantage firstmate's own detection can never occupy. A
# harness-spawned MCP server running as `node <home>/.claude/mcp/<server>.js` matches
# *claude* on its script path in the bare-interpreter branch above and would report a
# foreign harness from a process no real tool subprocess ever asks from.
harness_ancestry_descent() {  # <root> [<eligible-leaf-pid>...]
  local pid verdict seen=
  for pid in $(process_descent_path "$@"); do
    verdict=$(harness_ancestry "$pid")
    [ -n "$verdict" ] || continue
    case "$seen" in *"|$verdict|"*) continue ;; esac
    seen="$seen|$verdict|"
    printf '%s\n' "$verdict"
  done
}

# Collapse a verdict to the harness FAMILY its evidence can actually prove, so a
# marker's more specific verdict and ancestry's coarser one are not read as a
# disagreement. Only Pi has two identities behind one launcher name.
harness_family() {
  case "$1" in
    pi-signed) printf 'pi\n' ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# Print the supervision-branch primary pin when it applies (header), or
# nothing. Returns 2, with the reason on stderr, for a pin naming no harness.
supervision_primary_pin() {
  local pin=${FM_SUPERVISION_PRIMARY_HARNESS:-}
  [ "${FM_SUPERVISION_ACTOR:-}" = branch ] && [ -n "$pin" ] || return 0
  case "$pin" in
    claude|codex|opencode|pi|pi-signed|grok|kimi|cursor|gemini|muse|rovo|omp|agy|devin|commandcode|polytoken|cortex|hermes)
      printf '%s\n' "$pin"
      ;;
    *)
      echo "error: FM_SUPERVISION_PRIMARY_HARNESS='$pin' names no known harness; refusing to resolve the supervision branch's harness" >&2
      return 2
      ;;
  esac
}

# Combine the two evidence layers. The precedence boundary, in one rule: a
# marker names its harness, but only ancestry proves which harness owns this
# process tree, so a structural (comm) ancestor of a DIFFERENT harness wins.
#   - No ancestry match: the marker is the only evidence there is.
#   - No marker: ancestry is the only evidence there is.
#   - Same family: keep the marker's verdict, which is the more specific one
#     (pi-signed, which ancestry can only see as pi).
#   - Different harness, structural ancestor: ancestry wins. This is what stops
#     an inherited or multiplexer-retained CLAUDECODE from renaming a markerless
#     codex, opencode, kimi, or muse session, and symmetrically stops a retained
#     CURSOR_AGENT from renaming a claude worker nested under cursor.
#   - Different harness, interpreter-args ancestor only: the marker wins, because
#     a harness-shaped path in some node process's arguments is weaker evidence
#     than a harness publishing its own identity.
# The supervision-branch primary pin, when it applies, answers before either
# evidence layer is read.
detect_own() {
  local marker ancestry strength harness pin
  pin=$(supervision_primary_pin) || exit 2
  [ -z "$pin" ] || { echo "$pin"; return; }
  marker=$(harness_marker)
  ancestry=$(harness_ancestry)
  if [ -z "$ancestry" ]; then
    if [ -n "$marker" ]; then echo "$marker"; else echo unknown; fi
    return
  fi
  strength=${ancestry%% *}
  harness=${ancestry#* }
  [ -n "$marker" ] || { echo "$harness"; return; }
  if [ "$(harness_family "$marker")" = "$(harness_family "$harness")" ]; then
    echo "$marker"
    return
  fi
  if [ "$strength" = comm ]; then echo "$harness"; else echo "$marker"; fi
}

# Resolve the effective crewmate harness: config/crew-harness (a bare adapter
# name) wins; absent or "default" mirrors firstmate's own harness.
resolve_crew() {
  local crew=
  [ -f "$CONFIG/crew-harness" ] && crew=$(tr -d '[:space:]' < "$CONFIG/crew-harness" || true)
  if [ -z "$crew" ] || [ "$crew" = "default" ]; then detect_own; else echo "$crew"; fi
}

# Preserve first-line-wins parsing unless the file declares a mate override.
# A file that declares no "mate <secondmate-id>:" line is read exactly as it
# was before this grammar existed: the first non-empty, non-comment line
# supplies the default, later lines and extra tokens are ignored, and nothing
# is refused. A file that does declare an override validates completely before
# selecting a mate, so an invalid override cannot silently migrate that mate
# onto the default runtime.
# Fills SM_DEFAULT_LINE and the parallel SM_MATE_IDS, SM_MATE_VALS and
# SM_MATE_LINES arrays for the reader below.
secondmate_parse() {
  local file="$CONFIG/secondmate-harness"
  SM_DEFAULT_LINE=
  SM_DEFAULT_LINE_NUM=
  SM_MATE_IDS=()
  SM_MATE_VALS=()
  SM_MATE_LINES=()
  [ -f "$file" ] || return 0
  local line num=0 id rest i ntok
  local override_pattern='^mate[[:space:]]+([^:[:space:]]+)[[:space:]]*:[[:space:]]*(.*)$'
  # First pass: the legacy default line, and whether the file declares any
  # override at all. A file that declares none stops here, so a home that never
  # wrote an override keeps the legacy parse byte for byte.
  local legacy_line='' legacy_num=0 declares_override=0
  while IFS= read -r line || [ -n "$line" ]; do
    num=$((num + 1))
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] || continue
    case "$line" in '#'*) continue ;; esac
    if [ -z "$legacy_line" ]; then legacy_line=$line; legacy_num=$num; fi
    if [[ "$line" =~ $override_pattern ]]; then
      declares_override=1
      break
    fi
  done < "$file"
  if [ "$declares_override" -eq 0 ]; then
    SM_DEFAULT_LINE=$legacy_line
    SM_DEFAULT_LINE_NUM=$legacy_num
    return 0
  fi
  # Second pass: a file that declares an override. Every line is validated
  # before any mate is selected, so an invalid override is never skipped in
  # favor of the default runtime.
  num=0
  while IFS= read -r line || [ -n "$line" ]; do
    num=$((num + 1))
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] || continue
    case "$line" in
      '#'*) continue ;;
    esac
    if [[ "$line" =~ $override_pattern ]]; then
      id=${BASH_REMATCH[1]}
      rest=${BASH_REMATCH[2]}
      if [[ ! "$id" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "error: config/secondmate-harness line $num: 'mate $id:' names an invalid secondmate id (letters, digits, dot, underscore, hyphen)" >&2
        return 1
      fi
      for i in "${!SM_MATE_IDS[@]}"; do
        if [ "${SM_MATE_IDS[$i]}" = "$id" ]; then
          echo "error: config/secondmate-harness line $num: duplicate 'mate $id:' override (already set on line ${SM_MATE_LINES[$i]})" >&2
          return 1
        fi
      done
      ntok=$(printf '%s\n' "$rest" | wc -w)
      if [ "$ntok" -lt 1 ] || [ "$ntok" -gt 3 ]; then
        echo "error: config/secondmate-harness line $num: 'mate $id:' needs '<harness> [<model>] [<effort>]' after the colon" >&2
        return 1
      fi
      # shellcheck disable=SC2086  # deliberate word-splitting: tokenizing the override into fields
      set -- $rest
      SM_MATE_IDS+=("$id")
      SM_MATE_VALS+=("$*")
      SM_MATE_LINES+=("$num")
      continue
    fi
    case "$line" in
      mate|mate[[:space:]]*|mate:*)
        echo "error: config/secondmate-harness line $num: malformed 'mate <secondmate-id>: ...' override" >&2
        return 1 ;;
    esac
    if [ -n "$SM_DEFAULT_LINE" ]; then
      echo "error: config/secondmate-harness line $num: '$line' is neither the default line (already set on line $SM_DEFAULT_LINE_NUM) nor a 'mate <secondmate-id>: ...' override" >&2
      return 1
    fi
    ntok=$(printf '%s\n' "$line" | wc -w)
    if [ "$ntok" -gt 3 ]; then
      echo "error: config/secondmate-harness line $num: the default line takes '<harness> [<model>] [<effort>]', not $ntok tokens" >&2
      return 1
    fi
    SM_DEFAULT_LINE=$line
    SM_DEFAULT_LINE_NUM=$num
  done < "$file"
}

# Echo the line that governs a secondmate id: its "mate <id>:" override when the
# file names one, otherwise the file's default line. Nothing is echoed when the
# file is absent or holds neither. A malformed override file errors on every
# read path, whether or not an id was passed, so the refusal never depends on
# the caller asking about the right mate. A file that declares no override is
# never malformed here: it keeps the legacy first-line parse.
secondmate_line() {
  local id=${1:-} i
  secondmate_parse || return 1
  if [ -n "$id" ]; then
    for i in "${!SM_MATE_IDS[@]}"; do
      if [ "${SM_MATE_IDS[$i]}" = "$id" ]; then
        printf '%s\n' "${SM_MATE_VALS[$i]}"
        return 0
      fi
    done
  fi
  if [ -n "$SM_DEFAULT_LINE" ]; then
    printf '%s\n' "$SM_DEFAULT_LINE"
  fi
  return 0
}

# Print the 1-based whitespace-separated token (1=harness, 2=model, 3=effort) of
# the resolved secondmate_line, or nothing if the line or that field is absent.
# The optional second argument is the secondmate id whose override wins.
secondmate_field() {
  local idx=$1 id=${2:-} line
  line=$(secondmate_line "$id") || return 1
  [ -n "$line" ] || return 0
  # shellcheck disable=SC2086  # deliberate word-splitting: tokenizing the line into fields
  set -- $line
  case "$idx" in
    1) printf '%s\n' "${1:-}" ;;
    2) printf '%s\n' "${2:-}" ;;
    3) printf '%s\n' "${3:-}" ;;
  esac
}

# Resolve the harness the PRIMARY uses to launch SECONDMATE agents: a fallback
# chain config/secondmate-harness -> config/crew-harness -> own. An absent or
# "default" secondmate-harness token defers to the crew resolution, so an unset
# secondmate-harness behaves exactly as before this knob existed (a secondmate
# launched on the crew harness). config/secondmate-harness is the PRIMARY's own
# setting and is never inherited downstream - secondmates do not spawn secondmates.
# An override line for the passed id replaces the default line outright.
resolve_secondmate() {
  local sm
  sm=$(secondmate_field 1 "${1:-}") || return 1
  if [ -z "$sm" ] || [ "$sm" = "default" ]; then sm=$(resolve_crew) || exit; fi
  echo "$sm"
}

# Print the optional model token (2nd field) for a secondmate id, or empty when
# the resolved line is harness-only (the older format, so still empty) or when
# its harness token defers to the crew chain.
resolve_secondmate_model() {
  local sm
  sm=$(secondmate_field 1 "${1:-}") || return 1
  [ -n "$sm" ] && [ "$sm" != "default" ] || return 0
  secondmate_field 2 "${1:-}"
}

# Print the optional effort token (3rd field) for a secondmate id, the same way.
resolve_secondmate_effort() {
  local sm
  sm=$(secondmate_field 1 "${1:-}") || return 1
  [ -n "$sm" ] && [ "$sm" != "default" ] || return 0
  secondmate_field 3 "${1:-}"
}

validate_native_effort() {
  local harness=${1:-} model=${2:-} effort=${3:-}
  [ "$effort" = ultra ] || return 0
  case "$harness" in
    pi|pi-signed)
      case "$model" in codex-native/?*) return 0 ;; esac
      ;;
  esac
  echo "error: ultra effort requires pi or pi-signed with an explicit codex-native/<model> model" >&2
  return 1
}

case "${1:-}" in
  validate-native-effort) shift; validate_native_effort "$@" ;;
  ancestry)
    case "${2:-}" in
      ''|*[!0-9]*) [ -z "${2:-}" ] || { echo "error: ancestry takes a numeric pid" >&2; exit 2; } ;;
    esac
    harness_ancestry "${2:-$$}"
    ;;
  ancestry-descent)
    shift
    for arg in ${1+"$@"}; do
      case "$arg" in
        ''|*[!0-9]*) echo "error: ancestry-descent takes numeric pids" >&2; exit 2 ;;
      esac
    done
    descent_pid="${1:-$$}"
    [ "$#" -eq 0 ] || shift
    harness_ancestry_descent "$descent_pid" ${1+"$@"}
    ;;
  crew) resolve_crew ;;
  secondmate) resolve_secondmate "${2:-}" ;;
  secondmate-model) resolve_secondmate_model "${2:-}" ;;
  secondmate-effort) resolve_secondmate_effort "${2:-}" ;;
  *) detect_own ;;
esac
