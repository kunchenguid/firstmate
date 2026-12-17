#!/usr/bin/env bash
# Watcher liveness and worktree-tangle guard, called by supervision scripts, by
# fm-wake-drain.sh after it presents queued wakes, and by fm-session-start.sh in
# read-only advisory mode whenever session-lock ownership was not verified.
# First, always warn if the firstmate primary checkout (FM_ROOT) is on a named
# non-default branch, because that means firstmate-on-itself work landed in the
# primary instead of an isolated worktree.
# Then, if the home needs supervision (bin/fm-supervision-lib.sh owns that
# condition set) and that supervision is not healthy, prints a loud, clearly
# delimited banner so the agent cannot skim past
# it in the tool output of whatever it was doing - the one channel every harness
# has. Supervision health is MODEL-AWARE (fm_watcher_supervision_verdict in
# bin/fm-wake-lib.sh): under the Claude Stop auto-arm model the watcher runs only
# between turns, so mid-turn a fresh beacon with no live watcher is healthy, and
# a stale beacon is still healthy while fm_autoarm_midturn_healthy proves a
# Claude auto-arm generation explains the gap; only a stale beacon with no such
# generation is a genuine lapse; under the Pi
# extension model the extension tears the watcher down and respawns it on every
# actionable wake, so a fresh beacon with a genuinely unheld lock is healthy
# while that live Pi session provably owns continuity; any held but unhealthy
# lock is down; under every
# persistent-watcher harness a live identity-matched watcher with a fresh beacon
# is required. The banner names the true failing condition (a missing live
# watcher process vs a genuinely stale beacon). The full banner is emitted once
# per distinct down-episode in this FM_HOME (keyed to the failing condition, not
# the beacon mtime, which a healthy between-turns watcher advances every poll);
# later guarded commands in the same episode print a one-line reminder instead.
# Episode state lives only under state/.guard-watcher-stale-banner (volatile,
# bounded). Independent alarms (queued wakes, worktree tangle) are never
# suppressed by that dedup. Under the auto-arm and extension models, normal wake
# handling (watcher briefly down between a wake and the next supervision resume)
# stays silent; a foreground Codex checkpoint home still alarms with no live
# watcher, but the banner says an active same-turn handler should finish,
# acknowledge, and start the next checkpoint. The queued-wakes warning counts only the rows the calling actor can
# itself present or retire (fm_wake_actor_pending_count), so it is never an
# instruction to run a drain with nothing to present. Rows main already
# presented and has not yet acknowledged (fm_wake_main_presented_count) are
# reported as awaiting the WAKE_ACK_REQUIRED command instead, and not at all when
# the drain itself is the caller. A row reserved by a live
# supervision-branch grant is never a drain instruction for main; instead of
# going silent about a visibly non-empty queue, main gets a distinct advisory
# naming the branch as the holder and saying not to drain those rows.
# The ordinary warning also stays silent for the supervision branch
# actor (FM_SUPERVISION_ACTOR=branch), because that actor runs guarded commands
# while handling exactly the queued rows its grant covers and can drain nothing
# else. The watcher-down banner and its reminder stay silent for that actor too,
# and its calls leave the episode state alone: the branch never owns watcher
# continuity (Pi main or the supervision host restarts the watcher once the
# branch's turn ends, and a successor cycle that closed on a newer wake mid-turn
# is that host's normal gap), while the repair line names the primary's own arm
# command, which under a supervision host's primary pin is the host itself or
# the plain arm. Always exits 0: the guard warns, it never blocks.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
WATCH="$SCRIPT_DIR/fm-watch.sh"
GRACE=${FM_GUARD_GRACE:-300}
queue_pending=false
queue_branch_held=false
READ_ONLY=${FM_GUARD_READ_ONLY:-0}
case "$READ_ONLY" in 1|true|TRUE|yes|YES) READ_ONLY=1 ;; *) READ_ONLY=0 ;; esac
CONTINUE_LINE=${FM_GUARD_CONTINUE_LINE:-This is a supervision warning only; the guarded operation WILL still run.}

# Volatile, home-scoped episode marker: one line = the current stale-episode key.
# Cleared when the home leaves the unhealthy state so a later episode re-arms.
STALE_BANNER_MARKER="$STATE/.guard-watcher-stale-banner"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-tangle-lib.sh
. "$SCRIPT_DIR/fm-tangle-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"

# The current actor (fm_lease_actor is the one owner of that identity); a
# malformed value is a wiring bug elsewhere, so the guard just warns as main.
GUARD_ACTOR=$(fm_lease_actor 2>/dev/null) || GUARD_ACTOR=main

# Deterministic episode key from the qualitative down-state (the failing
# condition), NOT the beacon mtime: under the auto-arm model a healthy
# between-turns watcher advances that mtime every poll, which made the "same
# episode" key change every turn and re-print the full banner. Keying on the
# failing condition keeps one continuous down-episode stable, while positive
# recovery clears the marker (below) and re-arms the next episode.
fm_guard_stale_episode_key() {
  printf '%s\n' "$1"
}

# Claim the full banner for this episode. Exit 0 = print full banner (this call
# owns the first announcement). Exit 1 = same episode already announced (print
# reminder). The shared wake lock helper owns the race-safety mechanics; the
# re-check under the lock makes concurrent claims idempotent.
fm_guard_claim_stale_banner() {
  local state=$1 key=$2
  local marker="$state/.guard-watcher-stale-banner"
  local lock="$state/.guard-watcher-stale-banner.lock"
  local seen i

  seen=$(cat "$marker" 2>/dev/null || true)
  # Strip a single trailing newline so key comparison is line-content based.
  seen=${seen%$'\n'}
  if [ "$seen" = "$key" ]; then
    return 1
  fi

  i=0
  while [ "$i" -lt 50 ]; do
    if fm_lock_try_acquire "$lock"; then
      seen=$(cat "$marker" 2>/dev/null || true)
      seen=${seen%$'\n'}
      if [ "$seen" = "$key" ]; then
        fm_lock_release "$lock" 2>/dev/null || true
        return 1
      fi
      # Bounded write: one line, no growth across episodes (overwrite).
      printf '%s\n' "$key" > "$marker" || true
      fm_lock_release "$lock" 2>/dev/null || true
      return 0
    fi
    seen=$(cat "$marker" 2>/dev/null || true)
    seen=${seen%$'\n'}
    if [ "$seen" = "$key" ]; then
      return 1
    fi
    # Brief yield; 0.02s is fine on macOS/Linux sleep, fall back to 1s.
    sleep 0.02 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  # Contended past the spin budget: stay loud rather than dropping the alarm.
  return 0
}

fm_guard_stale_banner_seen() {
  local state=$1 key=$2
  local marker="$state/.guard-watcher-stale-banner"
  local seen

  seen=$(cat "$marker" 2>/dev/null || true)
  seen=${seen%$'\n'}
  [ "$seen" = "$key" ]
}

fm_guard_clear_stale_banner() {
  rm -f "$STALE_BANNER_MARKER" 2>/dev/null || true
}

# Worktree-tangle alarm, checked FIRST and independent of in-flight tasks: the
# firstmate PRIMARY checkout (FM_ROOT) must stay on its default branch. If a
# crewmate's branch/commits landed here instead of in its own isolated worktree,
# the primary is stranded on a feature branch - surface it loudly on the very next
# fleet action, the same way the watcher-down banner does. Scoped to the primary
# only: detached HEAD (linked worktrees, secondmate homes) never trips this.
tangle_branch=$(fm_primary_tangle_branch "$FM_ROOT" || true)
if [ -n "$tangle_branch" ]; then
  tangle_default=$(fm_default_branch "$FM_ROOT" 2>/dev/null || echo main)
  trule='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
  {
    printf '●%s\n' "$trule"
    printf '●  WORKTREE TANGLE - PRIMARY CHECKOUT IS ON A FEATURE BRANCH\n'
    printf "●  %s is on '%s', not its default branch '%s'.\n" "$FM_ROOT" "$tangle_branch" "$tangle_default"
    printf '●  A crewmate likely branched/committed in the primary instead of its own worktree.\n'
    printf "●  The work is SAFE on the '%s' ref.\n" "$tangle_branch"
    if [ "$READ_ONLY" -eq 1 ]; then
      printf '●  This read-only session must leave restore work to a session with verified fleet-lock ownership.\n'
    else
      printf "●  Restore the primary to '%s':\n" "$tangle_default"
      printf '●      git -C %s checkout %s\n' "$FM_ROOT" "$tangle_default"
      printf "●  then re-validate '%s' in a proper isolated worktree.\n" "$tangle_branch"
    fi
    printf '●%s\n' "$trule"
  } >&2
fi

# Compute supervision need and watcher-beacon freshness via the shared
# grace-based predicate (bin/fm-supervision-lib.sh), which owns what needs
# supervision.
fm_supervision_status "$STATE" "$GRACE"
in_flight=$FM_SUP_IN_FLIGHT
sources=$FM_SUP_SOURCES
checks=$FM_SUP_CHECKS
needed=$FM_SUP_NEEDED
beacon_desc=$FM_SUP_BEACON_DESC
fm_watcher_supervision_verdict "$STATE" "$WATCH" "$GRACE" "$FM_HOME" "$FM_ROOT"
watcher_healthy=$FM_WATCHER_VERDICT_OK
watcher_down_reason=$FM_WATCHER_VERDICT_REASON
if [ "$needed" = false ]; then
  # Leave the unhealthy state (nothing riding on the watcher): clear so a later
  # work or X-mode need + stale combination is a fresh episode even if the
  # beacon is still absent with the same key string.
  [ "$READ_ONLY" -eq 1 ] || fm_guard_clear_stale_banner
  exit 0
fi

# Count only the rows this actor could actually present or retire, so the
# warning never sends an actor to a drain that provably has nothing for it.
# fm-wake-lib.sh owns that per-actor classification. A non-empty queue with
# nothing for main is the branch-held case: keep the raw pending signal visible
# there as its own advisory rather than dropping it.
# Rows main already presented and has not yet acknowledged are not undrained:
# telling main to drain them contradicts the WAKE_ACK_REQUIRED line it holds and
# a drain would only present them again. When every main-pending row is such a
# row, report that they await acknowledgement instead (silently when the drain
# itself is the caller, since it just printed that command).
queue_presented=0
if [ -s "$FM_WAKE_QUEUE" ]; then
  queue_actor_pending=$(fm_wake_actor_pending_count "$GUARD_ACTOR")
  if [ "$queue_actor_pending" -gt 0 ]; then
    queue_pending=true
    if [ "$GUARD_ACTOR" != branch ] && [ "$READ_ONLY" -ne 1 ]; then
      queue_presented=$(fm_wake_main_presented_count)
      if [ "$queue_presented" -ge "$queue_actor_pending" ]; then
        queue_pending=false
      else
        queue_presented=0
      fi
    fi
  elif [ "$GUARD_ACTOR" != branch ] && [ "$(fm_wake_actor_pending_count branch)" -gt 0 ]; then
    queue_branch_held=true
  fi
fi

# No fresh watcher with tasks in flight is the dangerous state: emit a prominent,
# bordered banner FIRST so it reads as an alarm, not a buried stderr line. Later
# calls in the same episode get a one-line reminder only. The supervision branch
# actor neither sees nor advances an episode (header).
if [ "$GUARD_ACTOR" = branch ]; then
  :
elif [ "$watcher_healthy" = false ]; then
  episode_key=$(fm_guard_stale_episode_key "$watcher_down_reason")
  episode_key=${episode_key%$'\n'}
  # Foreground Codex checkpoints leave no watcher between an actionable exit and
  # the next checkpoint, so a missing watcher there is either an active handler
  # mid-protocol or an abandoned turn. The verdict stays strict; only the wording
  # tells the two apart for the reader. Away and quiet mode hand supervision to
  # the daemon, so they keep only the daemon repair wording.
  codex_foreground=0
  if [ "$watcher_down_reason" = no-watcher ] && [ "$READ_ONLY" -eq 0 ] \
    && [ ! -e "$STATE/.afk" ] \
    && [ "$(fm_supervision_model)" = persistent ] \
    && [ "$("$SCRIPT_DIR/fm-harness.sh" 2>/dev/null || printf unknown)" = codex ]; then
    codex_foreground=1
  fi
  codex_handling_line='If this turn is still handling a wake a checkpoint returned, finish handling and acknowledging it, then start the next checkpoint in this same turn.'
  print_full_banner=0
  if [ "$READ_ONLY" -eq 1 ]; then
    fm_guard_stale_banner_seen "$STATE" "$episode_key" || print_full_banner=1
  elif fm_guard_claim_stale_banner "$STATE" "$episode_key"; then
    print_full_banner=1
  fi
  if [ "$print_full_banner" -eq 1 ]; then
    afk=0
    [ -e "$STATE/.afk" ] && afk=1
    queue_arg=0
    "$queue_pending" && queue_arg=1
    x_mode=0
    [ -f "$CONFIG/x-mode.env" ] && x_mode=1
    fix=$("$SCRIPT_DIR/fm-supervision-instructions.sh" \
      --read-only "$READ_ONLY" \
      --afk "$afk" \
      --afk-mode "$(fm_afk_mode "$STATE")" \
      --x-mode "$x_mode" \
      --queue-pending "$queue_arg" \
      --repair-line 2>/dev/null || printf '%s\n' 'Repair missing watcher supervision according to the session-start operating block.')
    rule='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    {
      printf '●%s\n' "$rule"
      printf '●  WATCHER DOWN - SUPERVISION IS OFF\n'
      if [ "$watcher_down_reason" = no-watcher ]; then
        watcher_cause=$(printf 'no live watcher process holds this home lock (last beat: %s)' "$beacon_desc")
      else
        watcher_cause=$(printf 'no watcher has a fresh beacon (last beat: %s, grace %ss)' "$beacon_desc" "$GRACE")
      fi
      if [ "$in_flight" -gt 0 ]; then
        printf '●  %s task(s) in flight, but %s.\n' "$in_flight" "$watcher_cause"
      elif [ "$sources" -gt 0 ]; then
        printf '●  %s process-event source(s) registered, but %s.\n' "$sources" "$watcher_cause"
      elif [ "$checks" -gt 0 ]; then
        printf '●  %s registered custom check(s), but %s.\n' "$checks" "$watcher_cause"
      else
        printf '●  X-mode relay polling needs supervision, but %s.\n' "$watcher_cause"
      fi
      if [ "$codex_foreground" -eq 1 ]; then
        printf '●  The foreground checkpoint watcher is not running; that alone does not show this turn has ended.\n'
        printf '●  %s\n' "$codex_handling_line"
        printf '●  If the turn already ended with a final response, supervision has lapsed and must be repaired.\n'
      fi
      if [ "$READ_ONLY" -eq 1 ]; then
        printf '●  This read-only session should report the lapse, not repair it.\n'
      else
        printf '●  Trust the emitted supervision protocol for this harness; do not use shell & for watcher repair.\n'
      fi
      printf '●  %s\n' "$CONTINUE_LINE"
      printf '●  %s\n' "$fix"
      printf '●%s\n' "$rule"
    } >&2
  else
    printf 'WARNING: watcher still down (same stale episode; last beat: %s, grace %ss) - full banner already printed this episode.\n' \
      "$beacon_desc" "$GRACE" >&2
    [ "$codex_foreground" -eq 0 ] || printf '%s\n' "$codex_handling_line" >&2
  fi
else
  # Healthy again while work is still in flight: end the episode so a later
  # restale re-prints the full banner.
  [ "$READ_ONLY" -eq 1 ] || fm_guard_clear_stale_banner
fi

# Queued wakes are an independent hazard; warn whenever they are pending, even if
# a watcher is alive. Kept after the banner so the no-watcher alarm reads first.
# Dedup of the watcher-down banner never suppresses this warning.
# The supervision branch is the exception: it runs guarded commands (fm-peek,
# fm-crew-state) in the middle of handling the very rows that are queued, and
# "drain them before anything else" mid-handling reads as "an earlier wake is
# still pending", which is what made it re-run a previous acknowledgement in a
# loop. The branch can act on nothing outside its grant anyway, so for that
# actor the guard stays silent about queued rows.
if "$queue_pending"; then
  if [ "$READ_ONLY" -eq 1 ]; then
    echo "WARNING: queued wakes pending - left untouched because this session lacks verified fleet-lock ownership." >&2
  elif [ "$GUARD_ACTOR" != branch ]; then
    echo "WARNING: queued wakes pending - drain them with bin/fm-wake-drain.sh before anything else." >&2
  fi
elif [ "$queue_presented" -gt 0 ]; then
  [ "${FM_GUARD_CALLER:-}" = wake-drain ] \
    || echo "NOTICE: $queue_presented presented wake row(s) await acknowledgement - finish handling them, then run the WAKE_ACK_REQUIRED command the drain printed; if this conversation did not see them, run bin/fm-wake-drain.sh to present them again." >&2
elif "$queue_branch_held"; then
  echo "NOTICE: wake rows held by the live supervision branch - it presents and acknowledges them; do not drain them from here." >&2
fi
exit 0
