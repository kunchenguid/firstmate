#!/usr/bin/env bash
# fm-lease-lib.sh - the per-task supervision lease contract (one owner).
#
# WHY. A supervision branch (docs/pi-supervision-branch.md) is a second LLM
# actor beside MAIN (the captain's chat) in one firstmate home - on Pi, a
# persistent conversation inside the same pi process; beside another primary,
# a headless engine session run by the supervision host
# (docs/supervision-host.md) - and nothing in this contract assumes the two
# actors share a process. Most records have exactly one natural owner, but the
# overlap set - steering or stopping a worker, post-landing cleanup, backlog
# status for a task, stuck-worker recovery - could otherwise be mutated by both
# actors at once. The lease is the
# merge-conflict analog: a small per-task file saying which actor is changing
# that task right now, and the mutating entrypoints refuse the other actor
# while it exists.
#
# CONTRACT.
#   - Lease file: $STATE/.lease-<task>, one line "<actor>\t<pid>\t<epoch>".
#     Written atomically (temp + ln for claim, temp + mv for a same-actor
#     refresh), with inspection and mutation serialized by the home-local
#     lease-command lock; leases never coordinate across firstmate homes.
#   - Actors: exactly "main" and "branch". The current actor is
#     $FM_SUPERVISION_ACTOR when set, else "main". The branch's shell gets
#     FM_SUPERVISION_ACTOR=branch injected deterministically by the process
#     hosting it (on Pi, the branch extension's bash tool; elsewhere, the
#     supervision host's engine environment), not by agent memory. Any other
#     value is refused loudly - an unknown actor is a wiring bug, not a third
#     role.
#   - Staleness: the recorded pid is the long-lived supervising process (the
#     session-lock holder, or FM_LEASE_HOLDER_PID - see bin/fm-lease.sh), so a
#     dead recorded pid means the supervising session died; the lease is
#     cleared at the next claim, guard, or sweep. Liveness is the pure record
#     test, identical in every calling context: the recorded pid is alive and
#     IS the current state/.lock holder. So a lease left by an exited session
#     goes stale for every reader, whichever harness now owns the home, and an
#     unmarked main honors a live branch lease exactly as a Pi main does. A
#     same-session re-anchor that moves lock line 1 off a live pid
#     (bin/fm-lock.sh) moves the leases recorded against that pid with it
#     (fm_lease_rekey_holder), so they stay live.
#     A claim can also outlive the handling that took it, and there pid
#     liveness alone would keep it forever: the recorded pid is the long-lived
#     supervising process, so it stays alive for the whole session while the
#     other actor is refused every steer, control action, and cleanup on that
#     task. The second, independent staleness proof is activity
#     (fm_lease_silent): a handling refreshes its claim when it takes it, every
#     guarded mutation it runs refreshes it again (fm_lease_refresh_own, called
#     from fm_lease_guard), and it records its outcome when it ends, so a claim
#     silent for longer than
#     FM_LEASE_SILENCE_SECS (default 1800, capped at 86400) - no refresh of
#     the claim and no outcome recorded for that task since it - is a claim from
#     a finished handling, and the next claim, guard, or sweep clears it like a
#     dead one. A same-actor claim that went silent is not dropped by its own
#     holder: the holder's next guarded call proves the handling is running and
#     revives the claim instead (the same fm_lease_refresh_own), so a handling
#     never loses its own lease to a long step, while the other actor still
#     reads that step as stale and may reclaim the task.
#     A genuinely mid-handling claim is never reclaimed: any refresh inside the
#     bound, or any outcome recorded for that task at or after the claim, keeps
#     the lease live, and a claim whose recorded epoch is missing or unreadable
#     proves nothing and is never silenced. The one remaining residual is a
#     recorded pid recycled onto the next session-lock holder itself; the
#     host that owns a branch conversation releases that actor's leases when
#     it activates a new one (the Pi branch extension's
#     generation-activation cleanup; the supervision host also releases them
#     after every engine turn).
#
# THREAT MODEL (deliberate, captain-decided): these guards are
# CONFUSED-AGENT-GRADE, the same grade bin/fm-gate-refuse-lib.sh documents
# for the gate refusal. They stop non-deliberate misuse - the injected actor
# identity, the loud refusals, and the session-bound staleness make every
# accidental cross-actor mutation fail loudly. A deliberately forging shell
# running as the same uid inside the same pi process can evade any in-process
# discriminator (it can rewrite env, spawn fresh shells, and edit state
# files), so adversarial-grade separation is explicitly out of scope here and
# tracked as separate follow-up design work. The branch's shell prelude makes
# the actor variables readonly (see the Pi branch extension), so an
# ACCIDENTAL override fails loudly inside the branch's own shell as well.
#   - Guard semantics (fm_lease_guard): no lease, a same-actor lease, or a
#     provably stale lease passes; a live lease held by the OTHER actor
#     refuses with exit FM_LEASE_REFUSE_EXIT. Whenever the guard engages - a
#     supervision context (Pi, or an explicit actor), a home that runs the
#     supervision host (fm_supervision_host_enabled, whose host can claim a
#     task that has no lease yet), or any lease file for the task - it retains the
#     lease-command lock until fm_lease_guard_release, so the other actor
#     cannot claim between the check and the guarded mutation, including the
#     first claim of a task no one has leased. An unmarked caller in any other
#     home with no lease file for the task returns before taking any lock, so a
#     home that never runs a branch is unchanged byte for byte.
#   - Role partition (fm_lease_forbid_branch): actions MAIN alone owns -
#     merging a PR, landing local-only work, spawning workers, answering a
#     decision, retiring a secondmate - refuse the branch actor outright,
#     lease or no lease, while the home is attended. While a confirmed,
#     readable, live away record exists (bin/fm-afk-contract.sh validate and
#     mode, never quiet mode's record, whose captain is present; docs/pi-
#     supervision-branch.md "Postures"), main is parked and its STANDING authority
#     relocates to the branch for exactly the actions whose guarded script
#     opts in with --away-relocated: a PR merge, a fresh spawn of queued work,
#     and a decision answer. Each guarded script keeps its own mechanical gate;
#     bin/fm-branch-prompt.sh "Postures" owns how the branch judges the
#     captain's away words before invoking one. The
#     relocation grants nothing beyond what main could do attended: it only
#     changes which actor may reach the guarded script's own gate. An action
#     that has no record-side gate of its own - landing local-only work or
#     retiring a secondmate - is never relocated and keeps refusing the branch
#     in both postures. An archived, absent, unconfirmed, or unreadable record
#     is absence: the
#     attended refusal, byte for byte. The record is validated immediately
#     before the guarded script's first persistent side effect and the lock is
#     not held across the operation, so a return's archive is never blocked by
#     a long spawn; a spawn or answer that completes seconds after archive is
#     standing-authority work the captain had queued anyway (accepted,
#     confused-agent-grade, like the merge residuals fm-pr-merge.sh documents).
#   - "backlog" is a reserved claimable resource name used by the branch
#     prompt around its own data/backlog.md writes. This is deliberately
#     branch-side containment only; main's tasks-axi path has no executable
#     backlog lease guard in this scope.
#
# Sourced by bin/fm-send.sh, bin/fm-control.sh, bin/fm-teardown.sh,
# bin/fm-pr-merge.sh, bin/fm-merge-local.sh, bin/fm-spawn.sh, bin/fm-lock.sh,
# and bin/fm-lease.sh. Callers must have $STATE resolved before calling. No side
# effects on source. set -u / set -e safe.

# Distinct from usage errors (2), the gate refusal (3), and fm-send's
# unconfirmed submit (3): recognizable as "the other supervision actor holds
# this task right now - retry after the lease clears".
FM_LEASE_REFUSE_EXIT=6
FM_LEASE_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_LEASE_GUARD_LOCK=

fm_lease_lock_helpers() {
  command -v fm_lock_acquire_wait >/dev/null 2>&1 && return 0
  # fm-wake-lib.sh is a canonical lint root in its own right and is already
  # sourced directly by every caller of this lazy fallback; keep this an
  # analysis boundary so ShellCheck's external-source traversal does not
  # recursively duplicate that large graph for every lease-lib consumer.
  # shellcheck source=/dev/null
  . "$FM_LEASE_LIB_DIR/fm-wake-lib.sh"
}

# fm_lease_tagged_holder_live <value>: 0 iff <value> is a Windows-tagged
# session-lock identity whose holder is a live verified harness. Only a
# win:-shaped value reaches the session-lock library, so a POSIX home never
# loads it here and its lease verdicts stay byte for byte as before.
fm_lease_tagged_holder_live() {
  case "$1" in
    win:*) ;;
    *) return 1 ;;
  esac
  if ! command -v fm_harness_pid_alive >/dev/null 2>&1; then
    # Kept an analysis boundary for the same reason as fm-wake-lib.sh above.
    # shellcheck source=/dev/null
    . "$FM_LEASE_LIB_DIR/fm-session-lock-lib.sh"
  fi
  fm_session_pid_valid "$1" || return 1
  fm_harness_pid_alive "$1"
}

# fm_lease_home_runs_host: 0 iff this home runs the supervision host
# (fm_supervision_host_enabled owns the gate).
fm_lease_home_runs_host() {
  if ! command -v fm_supervision_host_enabled >/dev/null 2>&1; then
    # shellcheck source=bin/fm-supervision-engine-lib.sh
    . "$FM_LEASE_LIB_DIR/fm-supervision-engine-lib.sh"
  fi
  fm_supervision_host_enabled "${FM_CONFIG_OVERRIDE:-${FM_HOME:-$STATE/..}/config}"
}

# fm_lease_actor: print the current actor after validating it. Returns 1 (with
# stderr) for an unknown FM_SUPERVISION_ACTOR value.
fm_lease_actor() {
  local actor=${FM_SUPERVISION_ACTOR:-main}
  case "$actor" in
    main|branch) printf '%s\n' "$actor" ;;
    *)
      echo "error: unknown FM_SUPERVISION_ACTOR '$actor' (expected main or branch)" >&2
      return 1
      ;;
  esac
}

# fm_lease_valid_id <id>: 0 iff the task/resource id is safe to embed in a
# state filename.
fm_lease_valid_id() {
  case "${1:-}" in
    '' | *[!A-Za-z0-9._-]*) return 1 ;;
    *) return 0 ;;
  esac
}

fm_lease_path() {
  printf '%s/.lease-%s\n' "$STATE" "$1"
}

# fm_lease_read <task>: read the lease into FM_LEASE_ACTOR/FM_LEASE_PID/
# FM_LEASE_EPOCH. Returns 1 when no lease file exists. A malformed lease
# (unreadable actor or pid) reads as actor "" so callers treat it as stale
# rather than blocking forever on a torn record. FM_LEASE_EPOCH is the claim's
# own activity record: a refresh rewrites it, and the silence proof below reads
# it.
fm_lease_read() {
  local file line
  file=$(fm_lease_path "$1")
  FM_LEASE_ACTOR=
  FM_LEASE_PID=
  FM_LEASE_EPOCH=
  [ -e "$file" ] || return 1
  IFS= read -r line < "$file" 2>/dev/null || line=
  FM_LEASE_ACTOR=$(printf '%s' "$line" | cut -f1)
  FM_LEASE_PID=$(printf '%s' "$line" | cut -f2)
  FM_LEASE_EPOCH=$(printf '%s' "$line" | cut -f3)
  case "$FM_LEASE_ACTOR" in
    main|branch) ;;
    *) FM_LEASE_ACTOR= ;;
  esac
  case "$FM_LEASE_PID" in
    win:*)
      case "${FM_LEASE_PID#win:}" in
        '' | *[!0-9]*) FM_LEASE_PID= ;;
      esac
      ;;
    '' | *[!0-9]*) FM_LEASE_PID= ;;
  esac
  return 0
}

# Default and cap, in seconds, of the finished-handling staleness proof
# (fm_lease_silent). A malformed, zero, or above-cap FM_LEASE_SILENCE_SECS falls
# back to the default or the cap, so a bad value can never break the comparison
# and can only ever make a claim harder to reclaim.
FM_LEASE_SILENCE_DEFAULT_SECS=1800
FM_LEASE_SILENCE_MAX_SECS=86400

# fm_lease_silence_secs: print the effective silence bound.
fm_lease_silence_secs() {
  local value=${FM_LEASE_SILENCE_SECS:-}
  case "$value" in
    '' | 0* | *[!0-9]*) value=$FM_LEASE_SILENCE_DEFAULT_SECS ;;
  esac
  # Keep the value inside ordinary shell arithmetic for the comparison below.
  [ "${#value}" -le 5 ] || value=$FM_LEASE_SILENCE_MAX_SECS
  [ "$value" -le "$FM_LEASE_SILENCE_MAX_SECS" ] || value=$FM_LEASE_SILENCE_MAX_SECS
  printf '%s\n' "$value"
}

# fm_lease_outcome_since <task> <epoch>: 0 iff the outcome store holds a row for
# <task> recorded at or after <epoch>. Reads the store file directly because
# this runs inside the liveness test every guarded script calls, and only once a
# claim is already past the silence bound; a missing, unreadable, or non-JSONL
# store proves no activity (1), which can only keep a claim live.
fm_lease_outcome_since() {
  local task=$1 since=$2 store="$STATE/branch-outcomes.jsonl"
  [ -f "$store" ] && [ -r "$store" ] || return 1
  awk -v task="$task" -v since="$since" '
    {
      if (!match($0, /"task":"[^"]*"/)) next
      if (substr($0, RSTART + 8, RLENGTH - 9) != task) next
      if (!match($0, /"epoch":[0-9]+/)) next
      if (substr($0, RSTART + 8, RLENGTH - 8) + 0 >= since + 0) { found = 1; exit }
    }
    END { exit(found ? 0 : 1) }
  ' "$store" 2>/dev/null
}

# fm_lease_silent <task>: 0 iff the lease just read into FM_LEASE_* is a claim
# from a finished handling - it has shown no holder activity for longer than the
# silence bound: the claim itself was not refreshed and no outcome was recorded
# for that task since it was taken (the staleness contract above). A claim
# without a readable, plausible epoch proves no silence and is never silenced.
fm_lease_silent() {
  local task=$1 now
  case "${FM_LEASE_EPOCH:-}" in '' | *[!0-9]*) return 1 ;; esac
  [ "${#FM_LEASE_EPOCH}" -le 12 ] || return 1
  now=$(date +%s)
  [ $((now - FM_LEASE_EPOCH)) -gt "$(fm_lease_silence_secs)" ] || return 1
  fm_lease_outcome_since "$task" "$FM_LEASE_EPOCH" && return 1
  return 0
}

# fm_lease_holder_alive <pid>: the pid half of the liveness record test - the
# recorded holder is alive and IS the current session-lock holder. Says nothing
# about activity; fm_lease_live adds the silence proof.
fm_lease_holder_alive() {
  local pid=$1 lock_pid
  [ -n "$pid" ] || return 1
  lock_pid=$(head -n 1 "$STATE/.lock" 2>/dev/null || true)
  # A Windows-tagged holder is outside this process table, so kill -0 cannot
  # see it; it counts as alive while it is still the lock holder and that
  # holder is a live verified harness.
  case "$pid" in
    win:*)
      [ "$pid" = "$lock_pid" ] || return 1
      fm_lease_tagged_holder_live "$lock_pid" || return 1
      return 0
      ;;
  esac
  kill -0 "$pid" 2>/dev/null || return 1
  case "$lock_pid" in ''|0|1|*[!0-9]*) return 1 ;; esac
  [ "$pid" = "$lock_pid" ] || return 1
  return 0
}

# fm_lease_live <task>: 0 iff a well-formed lease exists, its recorded holder is
# alive and is the current session-lock holder, and the claim has not been silent
# past the silence bound (the staleness contract above). The calling context
# never enters the verdict.
fm_lease_live() {
  fm_lease_read "$1" || return 1
  [ -n "$FM_LEASE_ACTOR" ] || return 1
  fm_lease_holder_alive "$FM_LEASE_PID" || return 1
  fm_lease_silent "$1" && return 1
  return 0
}

# fm_lease_refresh_own <task> <actor>: rewrite the claim's epoch when the calling
# actor holds it and its recorded holder is alive, WITHOUT requiring the claim to
# have stayed inside the silence bound. A handling that is still working says so
# by running a guarded script, so that call refreshes the claim; the same call
# revives a claim of its own that went silent, because the call itself proves the
# handling is running. 0 when the claim was rewritten, 1 when it is not the
# caller's own live-holder claim - another actor's, a dead holder, or a torn
# record - which callers treat exactly as before. Never touches the other actor's
# claim, which keeps the silence proof's whole point: a branch that stopped
# acting is still reclaimable by MAIN. The caller holds the lease-command lock.
fm_lease_refresh_own() {
  local task=$1 actor=$2 holder file tmp
  fm_lease_read "$task" || return 1
  [ -n "$FM_LEASE_ACTOR" ] && [ "$FM_LEASE_ACTOR" = "$actor" ] || return 1
  fm_lease_holder_alive "$FM_LEASE_PID" || return 1
  holder=$FM_LEASE_PID
  file=$(fm_lease_path "$task")
  tmp=$(mktemp "$STATE/.fm-lease-tmp.XXXXXX" 2>/dev/null) || return 1
  if ! { printf '%s\t%s\t%s\n' "$actor" "$holder" "$(date +%s)" > "$tmp" && mv -f -- "$tmp" "$file"; } 2>/dev/null; then
    rm -f -- "$tmp"
    return 1
  fi
  return 0
}

# fm_lease_rekey_holder <old-pid> <new-pid>: rewrite every lease recorded
# against <old-pid> to <new-pid>, keeping its actor and epoch. The caller holds
# the lease-command lock. Returns 1 when any matching lease could not be
# rewritten.
fm_lease_rekey_holder() {
  local old=$1 new=$2 lease task tmp rc=0
  for lease in "$STATE"/.lease-*; do
    [ -e "$lease" ] || continue
    case "$lease" in *.lock) continue ;; esac
    task=${lease##*/.lease-}
    fm_lease_valid_id "$task" || continue
    fm_lease_read "$task" || continue
    [ -n "$FM_LEASE_ACTOR" ] && [ "$FM_LEASE_PID" = "$old" ] || continue
    tmp=$(mktemp "$STATE/.fm-lease-tmp.XXXXXX" 2>/dev/null) || { rc=1; continue; }
    if ! { printf '%s\t%s\t%s\n' "$FM_LEASE_ACTOR" "$new" "$FM_LEASE_EPOCH" > "$tmp" && mv -f -- "$tmp" "$lease"; } 2>/dev/null; then
      rm -f -- "$tmp"
      rc=1
    fi
  done
  return "$rc"
}

# fm_lease_clear_stale <task>: remove the lease file when it exists but is not
# live. Silent; never touches a live lease.
fm_lease_clear_stale() {
  local file
  file=$(fm_lease_path "$1")
  [ -e "$file" ] || return 0
  fm_lease_live "$1" && return 0
  rm -f -- "$file"
}

# fm_lease_guard <task> <action-label>: refuse (exit FM_LEASE_REFUSE_EXIT) when
# a live lease held by the OTHER actor exists for <task>. Once engaged (the
# guard semantics above), a successful guard retains the command lock across
# the caller's mutation; the caller must invoke fm_lease_guard_release from its
# EXIT cleanup. This closes the check/use race with a concurrent claim.
fm_lease_guard() {
  local task=$1 action=$2 actor lock lease_actor
  fm_lease_valid_id "$task" || return 0
  actor=$(fm_lease_actor) || exit "$FM_LEASE_REFUSE_EXIT"
  case "${PI_CODING_AGENT:-}:${FM_SUPERVISION_ACTOR:-}" in
    true:*|*:main|*:branch) ;;
    *)
      [ -e "$(fm_lease_path "$task")" ] || fm_lease_home_runs_host || return 0
      ;;
  esac
  fm_lease_lock_helpers
  lock="$STATE/.fm-lease-command.lock"
  # A caller with more than one guarded phase already excludes claims until
  # its shared cleanup; do not recursively acquire the non-reentrant lock.
  if [ "$FM_LEASE_GUARD_LOCK" != "$lock" ]; then
    fm_lock_acquire_wait "$lock"
    FM_LEASE_GUARD_LOCK=$lock
  fi
  if ! fm_lease_live "$task"; then
    # A claim of the CALLER's own that reads stale only because it went silent is
    # still that actor's handling: this guarded call is its activity, so refresh
    # it instead of dropping it (the staleness contract above). Another actor's
    # claim, or one whose holder is gone, is not revived and clears as before.
    fm_lease_refresh_own "$task" "$actor" && return 0
    fm_lease_clear_stale "$task" || { fm_lease_guard_release; return 1; }
    return 0
  fi
  lease_actor=$FM_LEASE_ACTOR
  if [ "$lease_actor" != "$actor" ]; then
    fm_lease_guard_release
    echo "error: $action refused - task '$task' is leased to the $lease_actor supervision actor (state/.lease-$task), which is handling that task right now; leave the lease alone (never remove or clear it) and retry after that actor releases it, which it does when its handling ends" >&2
    exit "$FM_LEASE_REFUSE_EXIT"
  fi
  # The holder is acting on this task right now, so every guarded mutation it
  # runs is a refresh: a handling that keeps acting cannot go silent, and only a
  # single uninterrupted step longer than the bound can (bin/fm-branch-prompt.sh
  # keeps such a step from being the only thing a handling does).
  fm_lease_refresh_own "$task" "$actor" || true
}

# Release the claim/guard serialization lock retained by fm_lease_guard.
# Idempotent so callers can use it unconditionally from existing EXIT cleanup.
fm_lease_guard_release() {
  local lock=$FM_LEASE_GUARD_LOCK
  [ -n "$lock" ] || return 0
  FM_LEASE_GUARD_LOCK=
  fm_lock_release "$lock"
}

# fm_lease_away_relocated: 0 iff main's standing authority is relocated to the
# branch actor right now - a confirmed, readable, live away record exists in
# $STATE, as bin/fm-afk-contract.sh's own validate and mode subcommands judge
# it (the header's role-partition paragraph). Read fresh on every call, never
# cached, because the record can be archived between two guarded actions.
fm_lease_away_relocated() {
  [ -f "$STATE/.afk-contract" ] || return 1
  FM_STATE_OVERRIDE="$STATE" "$FM_LEASE_LIB_DIR/fm-afk-contract.sh" validate >/dev/null 2>&1 || return 1
  [ "$(FM_STATE_OVERRIDE="$STATE" "$FM_LEASE_LIB_DIR/fm-afk-contract.sh" mode 2>/dev/null)" != quiet ]
}

# fm_lease_forbid_branch <action-label> [--away-relocated]: refuse (exit
# FM_LEASE_REFUSE_EXIT) when the current actor is the supervision branch.
# Guards the main-owned role partition; a home with no branch never sets the
# actor and always passes. With --away-relocated, the branch passes instead
# while fm_lease_away_relocated holds (main is parked under the away-posture
# record), and the calling script's own gate decides what may happen next;
# without the flag the action is never relocated in any posture.
fm_lease_forbid_branch() {
  local action=$1 relocatable=${2:-} actor
  actor=$(fm_lease_actor) || exit "$FM_LEASE_REFUSE_EXIT"
  [ "$actor" = branch ] || return 0
  if [ "$relocatable" = --away-relocated ] && fm_lease_away_relocated; then
    echo "note: $action proceeds for the supervision branch under the away-posture record: main is parked and its standing authority is relocated; this script's own gate still applies (docs/pi-supervision-branch.md \"Postures\")" >&2
    return 0
  fi
  echo "error: $action refused - the supervision branch never performs this action; report the outcome and leave it to main (role partition: docs/pi-supervision-branch.md)" >&2
  exit "$FM_LEASE_REFUSE_EXIT"
}
