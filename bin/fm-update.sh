#!/usr/bin/env bash
# Self-update a running firstmate and its secondmates to the latest origin.
#
# Mechanical half of the /updatefirstmate skill. Fast-forwards the running
# firstmate repo's default branch from origin, then fast-forwards every
# registered secondmate home.
#
# Self-update source. The optional local, gitignored, not-inherited
# $FM_HOME/config/self-update-source replaces origin as the source for this
# command ONLY. It holds one line, "<remote> <branch>", naming a remote that
# already exists in this repository and a branch on it (for example a fork
# branch carrying unmerged fixes on top of upstream). When it is present:
#   - the primary fetches exactly that branch into refs/remotes/<remote>/<branch>
#     and fast-forwards to it under the same guards as the origin path;
#   - local secondmates advance to the primary's resulting default-branch commit
#     (the same commit the startup secondmate sync follows), importing it from
#     the primary first when a standalone clone lacks it;
#   - a remote secondmate is unchanged: its host runs its own copy of this
#     command, which reads the config of that host's code root, so a remote
#     home follows the source only when that code root has the same file.
# Absent, behaviour is exactly the origin path. A present but unreadable or
# malformed file, an unknown remote, or an invalid branch name stops the whole
# update before anything moves; it never falls back to origin. Nothing else
# reads the file: worker spawns, review diffs, the cleanup landed-work test,
# lint, and default-branch detection keep using origin. The fast-forward-only
# guards still apply, so the named branch must only ever move forward.
#
# Local homes are treehouse worktrees or standalone clones; remote routes update
# their configured code root on that host and then fast-forward the persistent
# home to that root. FAST-FORWARD ONLY, exactly like
# fm-fleet-sync.sh: never force, never create a merge commit, never stash.
# A secondmate divergence whose complete local tree result is already present at
# the target is reconciled with reset --keep; every other unsafe target is
# skipped and reported, with divergence recorded durably by fm-ff-lib.sh.
# A tracked-files update never touches the gitignored operational
# dirs (data/, state/, config/, projects/, .no-mistakes/), so a secondmate's
# in-flight work is never disrupted. Worktrees of this repo share one object
# store, so a single fetch refreshes them all; standalone-clone homes are
# fetched on their own. Secondmate homes are leased at a detached HEAD on the
# default branch, so a fast-forward there advances HEAD only and never touches
# any other worktree's checkout or the shared `main` branch.
#
# The fast-forward mechanics live in bin/fm-ff-lib.sh (base_mode "origin" here);
# the same library drives local and remote parent-targeted secondmate sync, so
# there is one ff implementation, not several.
#
# It does NOT re-read AGENTS.md or nudge secondmates itself - those are LLM /
# tmux actions the skill performs. The script's job is the safe git mechanics
# plus a parseable summary telling the caller what to do next:
#   - one status line per target (updated/already current/skipped)
#   - reread-firstmate: yes|no    (did the running firstmate's instructions change)
#   - restart-secondmates: fm-<id>...|none (every live secondmate this pass left
#     on the update target's tip - advanced OR already there - whose recorded
#     runtime can prove a restart)
#   - nudge-secondmates: fm-<id>...|none   (the residual: live secondmates on
#     that same tip whose runtime CANNOT prove a restart, so the older re-read
#     steer is all that is honest for them)
#
# The two sets are disjoint, and restart is UNCONDITIONAL on a successful update
# of that home. It is deliberately not gated on the git diff: replacing the agent
# is the only thing that re-resolves the launch-time wiring - turn-end hooks,
# harness flags, per-harness feature switches - which a running agent froze when
# it started and which no changed_instr list describes. An unchanged tracked
# surface therefore is NOT evidence that the running agent is already on the
# current behavior, so an ALREADY-CURRENT home restarts too.
#
# Only two things keep a live mate out of the restart set, and neither is papered
# over as a reload:
#   - its home was SKIPPED (dirty, uniquely diverged, offline, unsafe). It is not
#     on the new bytes, nothing here forces, stashes, or discards it, and it gets
#     no action at all. A divergence remains in the durable reconciliation record
#     that this or a later bootstrap/update pass surfaces.
#   - its runtime cannot prove the old agent stopped and a replacement came up
#     (bin/fm-secondmate-restart-lib.sh owns that test), so it falls to the
#     honest re-read steer and is reported as a nudge, never as a reload.
# A positively dead or missing endpoint has no agent to replace and is left to
# the ordinary startup recovery.
#
# A fast-forward that lands changes bytes under bin/ in place, which desyncs
# the trust binding of any locally armed fm-procevent-when watch whose action
# executable lives in the updated repo; left alone, the watch's next fire
# would be wrongly refused. After each home's own update (primary and every
# local secondmate), this script best-effort runs that home's own
# fm-procevent-when.sh rebind-all to republish those bindings against the new
# bytes; a failure there is swallowed rather than failing the update.
#
# Outcome record. Each run writes one durable record under $STATE/.update-runs/
# before anything moves, listing every second mate it covers: each registry
# entry and each live second-mate task record, minus an entry that names this
# repository itself. A mate's outcome is one line - restarted, nudged,
# unreached, or skipped with its reason. This script records the skips;
# bin/fm-secondmate-restart.sh records the rest through --record. Until every
# covered mate has an outcome the run is unfinished: the closing
# `update: unfinished, no outcome recorded for: <id>...` line names the mates
# still waiting, and the exit status is 4. So a run that leaves live mates to
# restart or nudge ends with 4 until the restart pass accounts for them.
#   --status [<run>]             print a run's outcomes (default: the latest run)
#   --record <run> <id> <line>   record one mate's outcome; ignored for a mate the
#                                run does not cover or already skipped, because a
#                                later restart does not put a skipped home on the
#                                new bytes
# Records older than 30 days are removed when a new run starts.
#
# Exit status: 0 every covered mate has an outcome; 4 unfinished; 1 invalid use,
# a refused config, an unwritable record, or --status with no recorded run.
#
# Usage: fm-update.sh [--help | --status [<run>] | --record <run> <id> <line>]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
SECONDMATES_MD="$FM_HOME/data/secondmates.md"
UPDATE_RUNS="$STATE/.update-runs"

# --- outcome record --------------------------------------------------------
# One directory per run holding one mate.<id> file per covered mate, empty until
# its outcome is recorded. Separate files replaced by rename keep one outcome per
# mate without a lock. The latest file names the newest run.

record_outcome() {  # <run> <id> <line>
  local file="$UPDATE_RUNS/$1/mate.$2" tmp
  [ -f "$file" ] || return 0
  ! grep -q '^skipped: ' "$file" || return 0
  tmp=$(mktemp "$UPDATE_RUNS/$1/.outcome.XXXXXX") || return 1
  printf '%s\n' "$3" > "$tmp" && mv -f -- "$tmp" "$file"
}

report_run() {  # [<run>]
  local run=${1:-} file waiting=""
  [ -n "$run" ] || run=$(cat "$UPDATE_RUNS/latest" 2>/dev/null) || run=""
  if [ -z "$run" ] || [ ! -d "$UPDATE_RUNS/$run" ]; then
    echo "update: no recorded run"
    return 1
  fi
  echo "update-run: $run"
  for file in "$UPDATE_RUNS/$run"/mate.*; do
    [ -f "$file" ] || continue
    if [ -s "$file" ]; then cat "$file"; else waiting="$waiting ${file##*/mate.}"; fi
  done
  if [ -n "$waiting" ]; then
    echo "update: unfinished, no outcome recorded for:$waiting"
    return 4
  fi
  echo "update: finished, every covered second mate has an outcome"
}

case "${1:-}" in
  --status)
    [ $# -le 2 ] || { echo "error: --status takes at most one run" >&2; exit 1; }
    report_run "${2:-}"
    exit
    ;;
  --record)
    [ $# -eq 4 ] || { echo "error: --record needs <run> <id> <line>" >&2; exit 1; }
    record_outcome "$2" "$3" "$4"
    exit
    ;;
esac

# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"
# shellcheck source=bin/fm-secondmate-restart-lib.sh
. "$SCRIPT_DIR/fm-secondmate-restart-lib.sh"

"$SCRIPT_DIR/fm-guard.sh" || true

usage() { echo "usage: fm-update.sh [--help | --status [<run>] | --record <run> <id> <line>]" >&2; }

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  usage
  exit 0
fi
[ $# -eq 0 ] || { usage; exit 1; }

# --- self-update source ----------------------------------------------------

SELF_UPDATE_SOURCE_FILE="$FM_HOME/config/self-update-source"
SELF_UPDATE_REMOTE=""
SELF_UPDATE_BRANCH=""

self_update_source_refuse() {  # <reason>
  echo "error: $SELF_UPDATE_SOURCE_FILE: $1; fix it or remove it to update from origin" >&2
  exit 1
}

# Parse config/self-update-source into SELF_UPDATE_REMOTE and SELF_UPDATE_BRANCH.
# Absent leaves both empty (the origin path); anything present but unusable exits.
read_self_update_source() {
  local content remote branch extra lines
  [ -e "$SELF_UPDATE_SOURCE_FILE" ] || [ -L "$SELF_UPDATE_SOURCE_FILE" ] || return 0
  if [ -L "$SELF_UPDATE_SOURCE_FILE" ] || [ ! -f "$SELF_UPDATE_SOURCE_FILE" ] \
    || [ ! -r "$SELF_UPDATE_SOURCE_FILE" ]; then
    self_update_source_refuse "not a readable regular file"
  fi
  content=$(cat "$SELF_UPDATE_SOURCE_FILE") || self_update_source_refuse "cannot be read"
  lines=$(printf '%s\n' "$content" | grep -c '')
  [ "$lines" -eq 1 ] || self_update_source_refuse "expected exactly one line \"<remote> <branch>\""
  case "$content" in
    *[[:cntrl:]]*) self_update_source_refuse "contains a control character" ;;
  esac
  read -r remote branch extra <<EOF
$content
EOF
  if [ -z "$remote" ] || [ -z "$branch" ] || [ -n "$extra" ]; then
    self_update_source_refuse "expected exactly one line \"<remote> <branch>\""
  fi
  case "$remote" in
    -*|*/*) self_update_source_refuse "invalid remote name '$remote'" ;;
  esac
  git -C "$FM_ROOT" remote get-url "$remote" >/dev/null 2>&1 \
    || self_update_source_refuse "remote '$remote' does not exist in $FM_ROOT"
  case "$branch" in
    -*) self_update_source_refuse "invalid branch name '$branch'" ;;
  esac
  git check-ref-format "refs/heads/$branch" >/dev/null 2>&1 \
    || self_update_source_refuse "invalid branch name '$branch'"
  SELF_UPDATE_REMOTE=$remote
  SELF_UPDATE_BRANCH=$branch
}

read_self_update_source

# --- open this run's outcome record ----------------------------------------

# Print <id>|<home> for every mate this run covers. A remote home is a path on
# another host, so it is left empty rather than compared with this repository.
covered_secondmates() {
  local id home window meta line
  while IFS='|' read -r id home window meta; do
    ! grep -q '^remote_host=.' "$meta" || home=""
    printf '%s|%s\n' "$id" "$home"
  done < <(live_secondmate_meta_records "$STATE" "$SECONDMATES_MD")
  [ -f "$SECONDMATES_MD" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    if secondmate_registry_parse_line "$line"; then
      [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || SECONDMATE_REGISTRY_HOME=""
      printf '%s|%s\n' "$SECONDMATE_REGISTRY_ID" "$SECONDMATE_REGISTRY_HOME"
    elif malformed_entry_id "$line"; then
      printf '%s|\n' "${BASH_REMATCH[1]}"
    fi
  done < "$SECONDMATES_MD"
}

# A malformed entry is never updated, but one that still names its mate is
# recorded as skipped so the mate does not vanish from the run.
malformed_entry_id() {  # <registry-line>
  [[ "$1" =~ ^-\ ([A-Za-z0-9._-]+)\ -\  ]]
}

open_update_run() {
  local id home root_real
  mkdir -p "$UPDATE_RUNS" || return 1
  find "$UPDATE_RUNS" -mindepth 1 -maxdepth 1 -type d -mtime +30 -exec rm -rf -- {} + || true
  UPDATE_RUN=$(mktemp -d "$UPDATE_RUNS/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") || return 1
  UPDATE_RUN=${UPDATE_RUN##*/}
  root_real=$(resolve_path "$FM_ROOT")
  while IFS='|' read -r id home; do
    if [ -n "$home" ] && [ "$(resolve_path "$home")" = "$root_real" ]; then continue; fi
    : > "$UPDATE_RUNS/$UPDATE_RUN/mate.$id" || return 1
  done < <(covered_secondmates)
  : > "$UPDATE_RUNS/$UPDATE_RUN/skips" || return 1
  # Last, so an interrupted open never replaces the previous run's record.
  printf '%s\n' "$UPDATE_RUN" > "$UPDATE_RUNS/.latest.$$" \
    && mv -f -- "$UPDATE_RUNS/.latest.$$" "$UPDATE_RUNS/latest"
}

open_update_run || {
  echo "error: cannot write this update's outcome record under $UPDATE_RUNS; nothing was updated" >&2
  exit 1
}

note_skip() {  # <id> <reason>
  printf 'secondmate %s: skipped: %s\n' "$1" "$2" >> "$UPDATE_RUNS/$UPDATE_RUN/skips"
}

# Local sweep steps print to this file rather than a pipe, because each step must
# set this shell's accumulators. Show what the step printed and keep its skips.
SWEEP_OUT="$UPDATE_RUNS/$UPDATE_RUN/sweep"
relay_sweep() {
  cat "$SWEEP_OUT"
  grep '^secondmate [^ ]*: skipped: ' "$SWEEP_OUT" >> "$UPDATE_RUNS/$UPDATE_RUN/skips" || true
}

# Record a skip for every covered mate this pass handed to neither action set.
record_skips() {
  local file id line reason
  for file in "$UPDATE_RUNS/$UPDATE_RUN"/mate.*; do
    [ -f "$file" ] || continue
    id=${file##*/mate.}
    ! selector_claimed "fm-$id" || continue
    reason=""
    while IFS= read -r line; do
      case "$line" in
        "secondmate $id: skipped: "*) reason=${line#"secondmate $id: skipped: "}; break ;;
      esac
    done < "$UPDATE_RUNS/$UPDATE_RUN/skips"
    if [ -z "$reason" ]; then
      if grep -qx 'kind=secondmate' "$STATE/$id.meta" 2>/dev/null; then
        reason="this update did not reach a live agent under this id"
      else
        reason="no live agent to restart"
      fi
    fi
    record_outcome "$UPDATE_RUN" "$id" "skipped: $id: $reason" \
      || echo "error: could not record the outcome for $id" >&2
  done
}

# --- main firstmate repo ---------------------------------------------------

reread_firstmate="no"
if [ -n "$SELF_UPDATE_REMOTE" ]; then
  echo "self-update source: $SELF_UPDATE_REMOTE $SELF_UPDATE_BRANCH (config/self-update-source)"
  primary_base="refs/remotes/$SELF_UPDATE_REMOTE/$SELF_UPDATE_BRANCH"
  if git -C "$FM_ROOT" fetch --quiet --no-tags "$SELF_UPDATE_REMOTE" \
    "+refs/heads/$SELF_UPDATE_BRANCH:$primary_base" 2>/dev/null; then
    ff_target "$FM_ROOT" "firstmate" "$primary_base" no no
  else
    FF_STATUS="skipped"
    FF_INSTR=""
    echo "firstmate: skipped: fetch of $SELF_UPDATE_REMOTE $SELF_UPDATE_BRANCH failed"
  fi
else
  ff_target "$FM_ROOT" "firstmate" origin no no
fi
if [ "$FF_STATUS" = "updated" ]; then
  if [ -n "$FF_INSTR" ]; then
    reread_firstmate="yes"
  fi
  # A fast-forward changes bin/'s bytes out from under any locally armed
  # fm-procevent-when watch's trust binding, with no tampering involved; left
  # alone, the very next fire is refused and the watch dies silently. Refresh
  # every such watch now, right after the update that broke it. FM_ROOT_OVERRIDE
  # is passed explicitly rather than relying on the script's own location: this
  # process's own FM_ROOT is the repo that was just updated, which is not
  # always where this very script file happens to live (FM_ROOT_OVERRIDE, as
  # this test suite uses to point fm-update.sh at a fixture checkout).
  FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" "$SCRIPT_DIR/fm-procevent-when.sh" rebind-all || true
fi

# --- secondmates -----------------------------------------------------------
# Every live secondmate this pass leaves on the update target is restarted,
# whether it advanced or was already there. The header above owns why the git
# diff does not gate that, and which two conditions - a skipped home, an
# unprovable runtime - are the only ways a live mate stays out of the restart set.

# FF_NUDGE_WINDOWS and FF_SEEN_HOMES are the sweep's own accumulators and are
# reset here per its contract; the instruction-gated nudge set is the session-start
# sweep's threshold, not this command's, so only the two sets below are read.
FF_NUDGE_WINDOWS=""
FF_SEEN_HOMES=""
FF_RESTART_WINDOWS=""
FF_STEER_WINDOWS=""

secondmate_agent_may_be_alive() {  # <id>
  local id=$1 meta="$STATE/$1.meta" remote_host state=unreadable
  remote_host=$(fm_meta_get "$meta" remote_host)
  if [ -n "$remote_host" ]; then
    state=$("$SCRIPT_DIR/fm-on.sh" "$id" \
      fm-remote-secondmate-control.sh state "$id" < /dev/null 2>/dev/null) || state=unreadable
  elif fm_backend_validate_task_endpoint "$meta" "$id" >/dev/null 2>&1; then
    state=$(fm_backend_agent_state "$FM_BACKEND_VALIDATED_BACKEND" \
      "$FM_BACKEND_VALIDATED_TARGET" 2>/dev/null) || state=unreadable
  fi
  case "$state" in
    dead|missing) return 1 ;;
    *) return 0 ;;
  esac
}

selector_claimed() {  # <selector>
  case " $FF_RESTART_WINDOWS $FF_STEER_WINDOWS " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# Route one secondmate whose home this pass left on the target commit. Restart is
# the outcome unless its runtime cannot prove one, in which case it keeps the
# re-read steer and is reported as a nudge rather than as a reload. A stopped
# endpoint has no agent to replace and is left to startup recovery.
claim_settled_secondmate() {  # <id>
  local id=$1
  selector_claimed "fm-$id" && return 0
  secondmate_agent_may_be_alive "$id" || { note_skip "$id" "no live agent to restart"; return 0; }
  if fm_secondmate_restart_capable "$STATE/$id.meta"; then
    FF_RESTART_WINDOWS="$FF_RESTART_WINDOWS fm-$id"
  else
    FF_STEER_WINDOWS="$FF_STEER_WINDOWS fm-$id"
  fi
}

# bin/fm-ff-lib.sh calls this for each local home it left AT the base with a live
# endpoint - status "updated" or "current" alike. A skipped home never gets here.
fm_ff_after_secondmate_settled() {  # <id> <home> <window> <status> <instr>
  # Same bin/-changed-out-from-under-a-watch problem as the primary home
  # above, for a local secondmate's own worktree; "current" means bin/ did
  # not move there this pass, so there is nothing to rebind. Run the
  # secondmate's OWN copy of the script, explicitly overriding FM_ROOT to its
  # own worktree rather than letting an outer FM_ROOT_OVERRIDE (this process's
  # own, if the caller set one) leak into the child and misscope it.
  if [ "${4:-}" = "updated" ] && [ -x "$2/bin/fm-procevent-when.sh" ]; then
    FM_HOME="$2" FM_ROOT_OVERRIDE="$2" "$2/bin/fm-procevent-when.sh" rebind-all || true
  fi
  claim_settled_secondmate "$1"
}

# The local secondmate target: origin by default, or the primary's resulting
# default-branch commit under a configured self-update source (see header).
secondmate_base=origin
if [ -n "$SELF_UPDATE_REMOTE" ]; then
  if secondmate_base=$(primary_head_commit "$FM_ROOT"); then
    FF_IMPORT_FROM="$FM_ROOT"
  else
    secondmate_base=""
  fi
fi

# Live direct reports first: state/<id>.meta with kind=secondmate carries the
# authoritative home= path.
if [ -n "$secondmate_base" ]; then
  sweep_live_secondmate_metas "$STATE" "$secondmate_base" yes > "$SWEEP_OUT"
  relay_sweep
else
  echo "local secondmates: skipped: primary default-branch commit cannot be resolved"
fi

# Registry backstop: a secondmate registered in data/secondmates.md but without
# a live meta (e.g. between restarts) is still its persistent on-disk home.
if [ -f "$SECONDMATES_MD" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "- "*) ;;
      *) continue ;;
    esac
    if ! secondmate_registry_parse_line "$line"; then
      echo "secondmate registry: skipped malformed entry: $line" >&2
      ! malformed_entry_id "$line" || note_skip "${BASH_REMATCH[1]}" "malformed registry entry"
      continue
    fi
    id=$SECONDMATE_REGISTRY_ID
    home=$SECONDMATE_REGISTRY_HOME
    if [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ]; then
      if remote_out=$("$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-secondmate-control.sh update "$id" < /dev/null 2>&1); then
        remote_result=$(printf '%s\n' "$remote_out" | tail -1)
        case "$remote_result" in
          synced:*)
            remote_detail=${remote_result#synced: }
            # The host reports its advance as "<commit> instr=<paths>"; a host
            # whose Firstmate copy predates that suffix reports the commit alone.
            # The suffix is now reporting detail only: the routing below no longer
            # reads it, so an older host's silence can no longer downgrade a
            # restartable mate to a steer.
            case "$remote_detail" in
              *' instr='*)
                remote_instr=${remote_detail##* instr=}
                remote_commit=${remote_detail%% instr=*}
                ;;
              *) remote_instr=""; remote_commit=$remote_detail ;;
            esac
            if [ -n "$remote_instr" ]; then
              echo "remote secondmate $id: updated on $SECONDMATE_REGISTRY_HOST ($remote_commit, instructions changed: $remote_instr)"
            else
              echo "remote secondmate $id: updated on $SECONDMATE_REGISTRY_HOST ($remote_commit)"
            fi
            if [ -f "$STATE/$id.meta" ] && grep -qx 'kind=secondmate' "$STATE/$id.meta"; then
              claim_settled_secondmate "$id"
            fi
            ;;
          current:*)
            echo "remote secondmate $id: already current on $SECONDMATE_REGISTRY_HOST (${remote_result#current: })"
            # Already on the target commit is a SUCCESSFUL update of that home,
            # so it earns the same restart as one that had to advance.
            if [ -f "$STATE/$id.meta" ] && grep -qx 'kind=secondmate' "$STATE/$id.meta"; then
              claim_settled_secondmate "$id"
            fi
            ;;
          *)
            echo "remote secondmate $id: skipped on $SECONDMATE_REGISTRY_HOST: malformed update result" >&2
            note_skip "$id" "malformed update result from $SECONDMATE_REGISTRY_HOST"
            ;;
        esac
      else
        echo "remote secondmate $id: skipped on $SECONDMATE_REGISTRY_HOST: ${remote_out%%$'\n'*}" >&2
        note_skip "$id" "on $SECONDMATE_REGISTRY_HOST: ${remote_out%%$'\n'*}"
      fi
    elif [ -n "$secondmate_base" ]; then
      process_secondmate "$id" "$home" "" "$secondmate_base" yes > "$SWEEP_OUT"
      relay_sweep
    else
      note_skip "$id" "primary default-branch commit cannot be resolved"
    fi
  done < "$SECONDMATES_MD"
fi

# --- caller action summary -------------------------------------------------

# claim_settled_secondmate puts each live settled mate in exactly one set, so the
# two lines below are disjoint by construction: no mate is ever restarted and
# then also steered about the instructions it just relaunched on.

echo "reread-firstmate: $reread_firstmate"
echo "restart-secondmates:${FF_RESTART_WINDOWS:- none}"
echo "nudge-secondmates:${FF_STEER_WINDOWS:- none}"

record_skips
update_rc=0
run_report=$(report_run "$UPDATE_RUN") || update_rc=$?
printf '%s\n' "${run_report##*$'\n'}"
exit "$update_rc"
