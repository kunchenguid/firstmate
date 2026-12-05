#!/usr/bin/env bash
# fm-crew-state.sh - deterministic read of a crew's CURRENT state.
#
# Why this exists: state/<id>.status is an append-only, best-effort EVENT LOG.
# Crews append only wake-worthy transitions (done/needs-decision/blocked/paused/failed)
# and nothing when they silently resume, so `tail -1` of that log reports the
# last EVENT, not the current STATE. After firstmate resolves a needs-decision
# or blocked and the crew resumes (responds to the gate, the pipeline fixes, it
# re-validates), the log's last line stays stale. This helper never infers the
# current state from a tail of the log: it reads the authoritative source (a
# no-mistakes run-step attributed under bin/fm-nm-run-lib.sh's contract, else
# the pane busy-signature) and reconciles the possibly-stale log against it.
# A ship `done:` is current-state done only when bin/fm-dod-lib.sh accepts the
# named head as reachable outside the worker's disposable copy; otherwise blocked.
#
# The determinism lives entirely here - run-step / pane / log reads, fixed
# mapping logic, and terminal passed-run PR detail from bounded evidence only,
# with no heuristics and no LLM.
# For a terminal passed no-mistakes run, a matching merge-poll retirement
# receipt is local merged evidence; otherwise a 5s-bounded forge read is tried.
# FM_CREW_STATE_NO_FORGE=1 keeps the receipt read but skips the forge fallback.
# An absent or unreadable PR identity yields an honest unknown, never an
# optimistic merged claim.
# Output is one stable, parseable, token-tight line firstmate can read every
# heartbeat:
#
#   state: <working|parked|done|blocked|paused|failed|unknown> · source: <run-step|pane|status-log|remote-endpoint|review-park|none> · <detail>
#
# A run-step reading whose run came from inventory selection ends its detail
# with a `run: <id>` field naming that run, and a terminal one appends
# `pr=<url>` after it. The field is always the last clause of the detail so the
# separator never splits a sentence. The supersession verdict labels the same id
# `earlier run: <id>`, and a verdict taken from the ledger's own row carries no
# run id at all, because there the id belongs to a run the verdict did not come
# from (rule 2b).
#
# Logic, numbered for reference; rules 2b and 3 each record that rule 3's
# status-log reconciliation is applied before rule 2b. A lane parked on review
# by bin/fm-park.sh short-circuits after the worktree check: paused, or blocked
# when its relaunch failed.
#   1. Resolve worktree + backend target + kind from state/<id>.meta. A meta
#      recording remote_host= is a remote secondmate: its worktree and endpoint
#      live on that host, so the local worktree and pane reads are skipped and
#      the remote host is asked for the endpoint's recovery-grade state
#      (fm-on.sh + fm-remote-secondmate-control.sh state). alive falls through
#      to the routed status log; dead/missing report the remote verdict; an
#      unreachable or unreadable remote reports unknown-remote, never a false
#      gone/dead.
#   2. Matching no-mistakes run for this crew's branch AND current code identity,
#      active or terminal (from `axi status`, or the coarse `no-mistakes runs`
#      fallback)? Branch name alone is not enough: a historical run on a reused
#      branch whose head was rewritten or diverged must not be attributed.
#      A run EXECUTING on this crew's branch (pending, running, fixing or ci -
#      the detail-object vocabulary, which carries all four; the selected route
#      re-reads it by id and the legacy route passes the same detail SHAPE, and
#      neither is the overview table's narrower status column)
#      is authoritative REGARDLESS of head (fm_nm_run_is_executing in
#      bin/fm-nm-run-lib.sh) as long as an explicit probe has not ANSWERED that
#      the daemon is down (nm_daemon_answered_down): the pipeline rebases the
#      branch and
#      commits its fix rounds in its own checkout, so a live run's head
#      routinely differs from the local head, and reading an older run that
#      still matches the local head would report a working crew as failed - but
#      a record still saying `running` because the daemon died under it is
#      evidence from a dead instrument, exactly as for a terminal record, and
#      must not answer once the worktree has moved off the run head. Every
#      other run -
#      terminal, or parked at a gate - matches only when its head equals the
#      worktree HEAD, or the worktree HEAD is an ancestor of the run head
#      (pipeline fix commits advanced the run on the same line of history);
#      local work that advanced past the run head, or diverged from it,
#      invalidates attribution. While the pipeline owns the branch
#      (branch_sync.state=pipeline_owned), its own custody attribution also
#      binds ANY ACTIVE run - executing or parked - without head equality
#      (fm_nm_run_is_pipeline_owned_active in bin/fm-nm-run-lib.sh), and that
#      route is deliberately OUTSIDE the daemon rule below: while the pipeline
#      holds custody its own attribution is the attribution, and second-guessing
#      it here is a change to a route this fix does not otherwise touch.
#      A parked run head whose commit object the task copy never fetched cannot
#      be verified locally; that row is recognized only as a provable
#      pipeline-owned continuation - the branch's ACTIVE newest ledger row,
#      anchored by the row immediately before it having ended at exactly this
#      worktree's head (rule owned by fm_nm_runs_status_for_worktree in
#      bin/fm-nm-run-lib.sh). The coarse runs-ledger fallback has NO
#      branch-name-only acceptance: an executing `axi status` record is the one
#      live bind, so a ledger row that cannot be tied to this worktree's head
#      never answers on branch name alone. A record whose daemon has ANSWERED
#      down reads unknown and names the dead instrument on exactly ONE route:
#      the id-addressed selected run whose head this copy cannot resolve and
#      whose continuation the ledger anchor proves. The coarse ledger fallback
#      carries NO such verdict - it reports the same status word for a
#      head-matching row and an anchored one, so any rule there would also catch
#      head-tied rows, and a record whose head still equals or precedes the
#      worktree HEAD keeps its original working reading, as it always has.
#      A record whose
#      identity is proven by NEITHER head nor ledger anchor is not this
#      worktree's run to report on: it leaves HAVE_RUN=0 so the pane and status
#      log answer, because a stale record naming this branch must never override
#      a crew that is visibly working.
#      A run PARKED at a gate is exempt from the dead-instrument verdict: an
#      open decision stays open when the instrument dies, so it keeps its gate
#      and findings.
#      fm_nm_select_run in bin/fm-nm-run-lib.sh owns complete run selection
#      and ambiguity reporting. The selected run's id-addressed status must
#      agree on id, branch, and live/terminal class before attribution;
#      disagreement reports unknown with available candidate ids.
#      The run-step is AUTHORITATIVE: running/fixing -> working, ci -> working
#      (the id-addressed detail read carries step words the overview does not),
#      awaiting_approval/fix_review -> parked (with gate findings), terminal
#      passed/checks-passed/passed-with-override/passed-with-skips -> done,
#      failed -> failed, cancelled -> unknown (no verdict unless the green
#      delivery safeguard below applies). A cancelled outcome takes precedence
#      over an interrupted step's failed status or outstanding gate findings;
#      it does not rewrite historical events or backlog records.
#      passed-with-override is a passing outcome
#      carrying an explicitly approved Test or CI exception (no-mistakes' own
#      vocabulary), read identically to a clean passed. passed-with-skips is
#      also a passing outcome (publication or CI verification was
#      automatically skipped, no-mistakes' own vocabulary), read as done but
#      with that skip kept visible in the detail, unlike a clean passed.
#      EXCEPT: while
#      the active step is ci, `axi status` alone cannot tell "still waiting on
#      checks" from "checks green, waiting on merge" (see nm_ci_checks_state) -
#      a check of the full ci-step log overrides working -> done once checks read
#      green, so a green PR is never silently read as still-validating. A ci log
#      whose last marker reports no CI checks reads working (no-checks), and the
#      crew's own checks-green report is not promoted over it. And a
#      terminal failed or cancelled run whose only unfinished step is the ci
#      monitor, after every substantive step completed (an explicitly skipped
#      rebase is allowed) and the ci log's last marker reads checks green,
#      also reads done only when the bounded forge read confirms the PR is
#      open (held-for-merge) or merged. Closed, missing, unreadable, or skipped
#      forge evidence leaves the original failed or unknown classification.
#      A monitor whose only remaining job is to observe a merge decision must not
#      convert the absence of that decision into a failure verdict
#      (nm_reclassify_failed_run_as_held_green). In the
#      coarse runs-ledger fallback (no steps table, no ci log), a terminal
#      FAILED record whose daemon an explicit probe proves down reads unknown,
#      never failed: an instrument failure must not read as work failure
#      (nm_daemon_probe_down).
#   2b. A TERMINAL reading - failed OR done - is authoritative only
#      while nothing newer contradicts it, because head identity binds whatever
#      run last sat on this head, not necessarily this branch's current one -
#      and a stale terminal reading here is promoted into a captain-facing
#      terminal outcome by bin/fm-inactive-reconcile.sh. A false SUCCESS is the
#      worse of the two mistakes, because nobody goes looking, so the currency
#      test is the same in both directions: a later run on this branch that
#      cannot be bound here is reported as unknown - history, but no proof of
#      the present. A FAILED reading is additionally answered from a newer
#      record where one states a terminal outcome for this worktree: a later
#      COMPLETED run the ledger proves is current, or the ledger's own FAILED
#      verdict; a later CANCELLED row carries no verdict, so it leaves the
#      failure unprovable (unknown) like any other unbindable row. A DONE
#      reading claims no such verdict, because unknown is already the whole
#      answer a contradicted success may publish.
#      Because the ledger has no run ID,
#      an equal head does not identify a rerun; a terminal row supplies newer
#      truth when its observable status, head, or PR differs. Nothing else does,
#      so a real failure is never hidden. The whole rule needs two records to
#      compare, so it applies only to a run attributed from `axi status`: a
#      coarse reading IS the ledger's own answer for this worktree, and a record
#      cannot supersede itself.
#      A self-declared pause or done in the status log is NOT one of those
#      records. The reader once ordered such a declaration against the ledger's
#      date column, let a later one supersede the failure, and published the
#      ordering it believed it had proven as a detail field. Those rules were
#      removed after repeated defects: the date column stamps a run's START, so
#      it can never prove a declaration newer than the moment the run finished,
#      and every narrowing of the rule left another shape in which a real
#      failure was hidden or a crew's mid-run word was minted as a terminal
#      verdict. The reader now claims no ordering between the log and the run:
#      where a later ledger row leaves the current state unprovable it answers
#      unknown, and otherwise the failed reading stands.
#      Independently of outcome, a terminal reading publishes a PR only when the
#      current-run evidence still attributes that reading, or when the ledger
#      offers no row for this branch at all: an absent row is absence of
#      contradicting evidence, not disproof, and one record cannot be
#      authoritative for the verdict while being untrusted for the link that
#      makes it actionable (the long-inactive crews bin/fm-inactive-reconcile.sh
#      scans routinely have runs outside the listing window). A row that EXISTS
#      and cannot be bound still publishes no PR.
#      Every answer here is reached only AFTER rule 3 below has reconciled the
#      status log, so rule 3's daemon-socket-down override outranks all of them,
#      not merely a plainly attributed run record: an instrument failure must not
#      read as work failure. A verdict taken from the ledger row also names that
#      row's status and PR together and names the attributed run only as the
#      reading that row could not be bound to, so a single line never labels one
#      run's outcome with another run's identity, and never asserts a second,
#      earlier run the unbindable row does not prove.
#   3. Reconcile the status log through fm-classify-lib.sh's status_current_line:
#      open decisions survive unrelated events and continuation prose cannot
#      hide a declaration. Ship/scout terminal declarations supersede stale log
#      decisions. If it says needs-decision/blocked but
#      the run-step shows the run moved on, the log is deterministically stale and
#      is flagged superseded. A genuinely parked run plus a needs-decision log
#      agree, and are reported as parked. A `blocked:` line that reports a
#      refused or missing daemon socket remains blocked even if an attributed
#      run record is stale or terminal, for as long as that blocker is still the
#      log's latest event; this reconciliation runs BEFORE rule 2b, so that
#      blocker also outranks rule 2b's supersession and unknown answers. The
#      same holds for any open decision when the run
#      record itself is UNVERIFIED (its daemon answered down): the crew saw its
#      gate or blocker first hand, so needs-decision stays parked and blocked
#      stays blocked, with the unverified record named as the reason.
#      Other daemon, timeout, or unreachability
#      claims are superseded BECAUSE THE RUN IS ALIVE when the run is
#      running/fixing with recent reported activity: a killed or timed-out drive
#      call is not daemon death, so that claim is answered by steering the crew
#      to reattach, not by escalating.
#   4. No current run for this crew (pre-validation, uninitialized repository,
#      proven historical head, or kind=scout): fall back to the recorded
#      backend's pane busy state, then the resolved status declaration
#      when its verb maps to a recognized run-state. Decision-only events such as
#      `resolved` never become current state or detail. With config/done-head-latch
#      set, a Codex pane, which is unverified by design, stays unknown except
#      that a ship `done:` the named-head gate accepts reads done from the
#      status log and latches a local-only head.
#   5. Missing meta or torn-down worktree: report unknown · none. If no run is
#      attributed to this crew, a dead endpoint also reports unknown · none rather
#      than trusting a stale status log. On tmux, herdr, and rex, which own a
#      recovery-grade classifier, only its positive death evidence reads as gone
#      (the endpoint is authoritatively absent, or its pane holds no agent); an
#      endpoint that merely failed to answer reports unknown · none as
#      unreachable, and an alive endpoint whose scrollback read failed is still
#      classified by step 4. Backends with no classifier keep reading a failed
#      capture as gone. The fallback's own comment owns the per-verdict rules.
#
# Read-only apart from bin/fm-dod-lib.sh's local-only done-head latch, which
# runs only for a Codex pane when config/done-head-latch is set. Always
# exits 0 on a successful read regardless of state; exit 2 only on a usage
# error (no id).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-tmux-lib.sh
. "$SCRIPT_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-worker-state-lib.sh
. "$SCRIPT_DIR/fm-worker-state-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"

ID=${1:-}
[ -n "$ID" ] || { echo "usage: fm-crew-state.sh <id>" >&2; exit 2; }

# Fleet snapshot composition supplies its captured metadata path here so every
# state read resolves the same task generation selected by that snapshot.
# An override is honoured only when its basename is this task's own file name.
# An override inherited from another task's environment, for example through a
# long-lived server started inside that task's snapshot child, names a different
# task and must fall through to $STATE/$ID.* instead of reading another task's
# captured generation.
case ${FM_CREW_STATE_META_OVERRIDE:-} in
  "$ID.meta"|*/"$ID.meta") META=$FM_CREW_STATE_META_OVERRIDE ;;
  *) META=$STATE/$ID.meta ;;
esac
case ${FM_CREW_STATE_STATUS_OVERRIDE:-} in
  "$ID.status"|*/"$ID.status") LOG=$FM_CREW_STATE_STATUS_OVERRIDE ;;
  *) LOG=$STATE/$ID.status ;;
esac
NM_TIMEOUT=${FM_CREW_STATE_NM_TIMEOUT:-10}
case "$NM_TIMEOUT" in ''|*[!0-9]*) NM_TIMEOUT=10 ;; esac
# How many of the most recent `no-mistakes runs` rows each ledger read
# (fm_nm_runs_status_for_worktree in bin/fm-nm-run-lib.sh) scans for the legacy
# fallback or an unfetched-head continuation (docs/configuration.md owns the
# setting). Generous enough to
# still find a branch's own run on a busy multi-crew fleet without listing the
# entire history every call.
FM_CREW_STATE_RUNS_LIMIT=${FM_CREW_STATE_RUNS_LIMIT:-200}
case "$FM_CREW_STATE_RUNS_LIMIT" in ''|*[!0-9]*) FM_CREW_STATE_RUNS_LIMIT=200 ;; esac
SEP=' · '

# Emit the one canonical line and exit 0. Detail is optional.
emit() {  # <state> <source> [detail]
  local line="state: $1${SEP}source: $2"
  [ -n "${3:-}" ] && line="$line${SEP}$3"
  printf '%s\n' "$line"
  exit 0
}

emit_run() {  # <state> <detail> [pr]
  local detail=$2
  case "$1" in
    done|failed) [ -z "${3:-}" ] || detail="$detail${SEP}pr=$3" ;;
  esac
  emit "$1" run-step "$detail"
}

# --- meta resolution --------------------------------------------------------

[ -f "$META" ] || emit unknown none "no metadata for $ID"

meta_value() {  # <key>
  grep "^$1=" "$META" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

WT=$(meta_value worktree)
KIND=$(meta_value kind)
HARNESS=$(meta_value harness)
REMOTE_HOST=$(meta_value remote_host)
[ -n "$KIND" ] || KIND=ship

# A torn-down (or never-created) worktree has no current state to read. A
# remote secondmate's recorded worktree is a path on ITS host, so the local
# probe proves nothing for it - the remote arm below reads the true source.
if [ -z "$REMOTE_HOST" ] && { [ -z "$WT" ] || [ ! -d "$WT" ]; }; then
  emit unknown none "worktree gone (torn down?)"
fi

# A lane parked on review (bin/fm-park.sh) stopped its agent on purpose; its
# record, not the stopped pane or an old run, is the current state.
PARK_RECORD=$STATE/$ID.review-park
if [ -f "$PARK_RECORD" ]; then
  PARK_PR=$(fm_meta_get "$PARK_RECORD" pr)
  PARK_HEAD=$(fm_meta_get "$PARK_RECORD" head)
  PARK_AT=$(fm_meta_get "$PARK_RECORD" parked_at)
  PARK_WHEN=$(date -u -r "$PARK_AT" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -d "@$PARK_AT" +%Y-%m-%dT%H:%MZ 2>/dev/null || printf '%s' "$PARK_AT")
  if [ -n "$(fm_meta_get "$PARK_RECORD" resume_error)" ]; then
    emit blocked review-park "parked on review: PR $PARK_PR at ${PARK_HEAD:0:12}; the relaunch on review activity failed - run bin/fm-park.sh resume"
  fi
  if [ -n "$(fm_meta_get "$PARK_RECORD" pending)" ]; then
    emit paused review-park "parking on review: PR $PARK_PR at ${PARK_HEAD:0:12} since $PARK_WHEN; the agent's stop is not yet confirmed"
  fi
  emit paused review-park "parked on review: PR $PARK_PR at ${PARK_HEAD:0:12} since $PARK_WHEN; agent stopped, relaunches on review activity"
fi

# --- status log ------------------------------------------------------------

# Map a status-log verb onto a canonical state for the fallback path. `paused` is
# the deliberate-external-wait verb (fm-classify-lib.sh's FM_CLASSIFY_PAUSED_VERB):
# a crew with no active run and an idle pane that declared a known external wait
# reports `paused` distinctly, so a supervisor reading this sees a declared pause
# and its reason rather than a wedge-suspect idle.
# A ship `done:` is not current-state done while bin/fm-dod-lib.sh refuses the
# named-head reachability gate: that claim is blocked so a disposable copy is
# not treated as finished-and-safe.
# This read never refreshes remote-tracking refs: a fetch bounded at 30 seconds
# per remote does not fit a caller's per-task bound (bin/fm-fleet-snapshot.sh
# defaults to 10 seconds) and would repeat on every read. bin/fm-pr-check.sh,
# which runs when a ready report is registered, and on each watcher sweep when
# config/pr-register-scan is on, refreshes the same copy before it refuses, so
# a read after it sees the fetched head.
emit_ship_status_done() {  # [extra-detail]
  local extra=${1:-} reason
  if reason=$(fm_dod_accept_ship_done "$KIND" "$(meta_value mode)" "$WT" "$(meta_value project)" "$LOG_LINE" "$STATE" "$ID" "$META"); then
    emit "done" status-log "$(status_line_note "$LOG_LINE")${extra:+${SEP}$extra}"
  fi
  emit blocked status-log "$reason"
}

map_log_state() {  # <line>
  if status_is_paused "$1"; then
    echo paused
    return
  fi
  case "$(status_line_verb "$1")" in
    working)        echo working ;;
    needs-decision) echo parked ;;
    blocked)        echo blocked ;;
    done)           echo "done" ;;
    failed)         echo failed ;;
    *)              echo unknown ;;
  esac
}

LOG_LINE=$(status_current_line "$LOG" "$KIND")
LOG_VERB=$(status_line_verb "$LOG_LINE")

# --- remote secondmate: the true source is the remote endpoint ---------------
# A remote mate's recorded worktree and backend target live on its own host, so
# the local worktree probe above and the local pane reads below would misreport
# a healthy remote mate as gone or dead. Ask the remote host for the endpoint's
# recovery-grade state over the same fm-on.sh transport fm-send uses, then read
# current activity from the routed status log exactly as for a local
# secondmate (an idle endpoint is healthy for a secondmate either way). An
# unreachable host or unreadable endpoint is reported as unknown-remote -
# explicitly NOT proof of death - so a transport blip never reads as a torn
# down or dead mate; only the remote host's own dead/missing verdict may say
# the endpoint is actually gone.
if [ -n "$REMOTE_HOST" ]; then
  if ! REMOTE_STATE=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-on.sh" "$ID" \
    fm-remote-secondmate-control.sh state "$ID" < /dev/null 2>/dev/null); then
    REMOTE_STATE=
  fi
  REMOTE_STATE=$(printf '%s\n' "$REMOTE_STATE" | tail -1)
  case "$REMOTE_STATE" in
    alive)
      if [ -n "$LOG_VERB" ]; then
        LOG_STATE=$(map_log_state "$LOG_LINE")
        if [ "$LOG_STATE" != unknown ]; then
          emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")${SEP}remote endpoint alive on $REMOTE_HOST"
        fi
      fi
      emit unknown remote-endpoint "alive on $REMOTE_HOST (an idle secondmate is healthy)"
      ;;
    dead|missing)
      emit unknown remote-endpoint "remote endpoint $REMOTE_STATE on $REMOTE_HOST"
      ;;
    '')
      emit unknown remote-endpoint "unknown-remote: $REMOTE_HOST unreachable or endpoint unreadable (not proof of death)"
      ;;
    *)
      emit unknown remote-endpoint "unknown-remote: endpoint state '$REMOTE_STATE' on $REMOTE_HOST (not proof of death)"
      ;;
  esac
fi

# pane_readable is consulted ONLY in the no-run fallback below. The run-step path
# stays authoritative regardless of pane liveness - judge by the run-step, not the
# shell - so a finished crew whose endpoint has closed still reports its run-step
# state (e.g. done) instead of being masked as unknown. Backend-aware
# (fm_backend_of_meta defaults absent backend= to tmux, the P1 contract): a
# herdr task is read through fm_backend_capture while tmux uses the shared
# endpoint-existence predicate.
TASK_BACKEND=$(fm_backend_of_meta "$META")
BACKEND_TARGET=$(fm_backend_target_of_meta "$META")
EXPECTED_LABEL="fm-$ID"


# A proven intentional stand-down outranks a HISTORICAL terminal validation
# result: that run describes the last worker incarnation, while this record
# describes the task's current deliberate absence of a worker. It never
# outranks an ACTIVE run, which still owns the branch and still has a gate or a
# step to report - that reporting is the authoritative current state, and
# dropping it would hide actionable work. So the record is resolved here but
# reported only at the two points below where nothing more current exists.
WORKER_LIFECYCLE=$(fm_worker_state_status "$STATE" "$ID" "$BACKEND_TARGET")

# Report the worker-state verdict, or return 1 to let the caller carry on.
# Recheck the endpoint first so a stale record can never hide a live worker
# that must remain eligible for wedge detection.
#
# Mode `proven-only` reports just the one verdict this record can prove - the
# task really is worker-free - and stays silent otherwise, so a record that
# does NOT describe reality never masks a source that does. Mode `full` also
# surfaces the discrepancies, and is used only where the alternative is a
# guess from a pane read or a stale status log.
emit_worker_state_if_current() {  # <proven-only|full>
  local mode=$1
  case "$WORKER_LIFECYCLE" in
    stood-down)
      case "$(fm_backend_agent_state "$TASK_BACKEND" "$BACKEND_TARGET" 2>/dev/null || true)" in
        dead)
          # A hold is only healthy while there is no work in flight. A worker-
          # state record describes the absence of a worker, never the absence
          # of work, so a live run on the preserved branch is reported with its
          # details withheld rather than as a healthy park. The other arms below
          # are not healthy holds and keep reporting on their own evidence.
          if [ "$mode" = full ] && branch_run_verdict_is_active; then
            emit working run-step "active run (details withheld)${FM_NM_BRANCH_RUN_ID:+${SEP}run: $FM_NM_BRANCH_RUN_ID}"
          fi
          emit parked worker-state "worker deliberately stood down"
          ;;
        # A VANISHED endpoint is not the hold the operator declared. `dead` is
        # the declared state: the endpoint is still there, still holds the
        # worktree and the uncommitted work, and a relaunch restores the worker
        # in place. `missing` means that endpoint is gone, so the hold can no
        # longer be resumed where it was declared and something must be done
        # about it - reporting it as a healthy park would hide exactly that.
        # Only a human declaration ever makes an absent worker healthy here;
        # this branch is why no absence is ever inferred to be one.
        missing)
          [ "$mode" = full ] || return 1
          emit unknown worker-state "stood down but its endpoint is gone: $BACKEND_TARGET (relaunch cannot restore it in place)"
          ;;
        alive)
          [ "$mode" = full ] || return 1
          emit unknown worker-state "record says stood down but endpoint has a live worker"
          ;;
        *)
          [ "$mode" = full ] || return 1
          emit unknown worker-state "stood-down record cannot prove the endpoint remains worker-free"
          ;;
      esac
      ;;
    invalid)
      [ "$mode" = full ] || return 1
      emit unknown worker-state "invalid worker-state record; reconcile it with 'fm-control $ID repair-worker-state'"
      ;;
  esac
  return 1
}

# 0 when this branch provably owns a live no-mistakes run. Consulted only where
# a proven hold would otherwise answer, so ordinary run attribution below
# remains the single owner of run reporting.
branch_run_verdict_is_active() {
  FM_NM_BRANCH_RUN_ID=
  [ "$KIND" = ship ] && [ -n "$CREW_BRANCH" ] || return 1
  fm_nm_branch_run_verdict "$WT" "$CREW_BRANCH" "$NM_TIMEOUT"
  [ "$FM_NM_BRANCH_RUN_VERDICT" = active ]
}

pane_readable() {  # <target>
  case "$TASK_BACKEND" in
    tmux) fm_backend_target_exists tmux "$1" ;;
    *) fm_backend_capture "$TASK_BACKEND" "$1" 1 "$EXPECTED_LABEL" >/dev/null 2>&1 ;;
  esac
}
# crew_busy_verdict: the crew's semantic busy state from the one contract
# owner (bin/fm-busy-lib.sh), as "<busy|idle|unknown> <source>". A converted
# adapter answers from its own lifecycle record; Grok answers from its
# isolated rendered-tail fallback; a herdr crew's native `busy` is accepted
# when no record exists, but its native `idle` is NOT, because agent.get
# reports generation state (idle while a crew blocks on its own long-running
# foreground tool call) rather than turn state. The tail is captured
# unconditionally (not just for Grok) so this authoritative read also sees
# fm_busy_lib's launch-prompt backstop: without it, a launch parked on a
# recognized interactive prompt would report `working` here while the
# watcher's own poll (which always captures a tail) already classifies it
# unknown - the exact split issue #1792 describes for a different cause.
# A t3code crew's native busy AND idle are both accepted: the T3 server
# reports its own session status and there is no shell in front of the agent
# to misread.
crew_busy_verdict() {  # <target>
  local tail40
  tail40=$(fm_backend_capture "$TASK_BACKEND" "$1" 40 "$EXPECTED_LABEL" 2>/dev/null) || tail40=''
  fm_busy_classify "$TASK_BACKEND" "$1" "$HARNESS" "$ID" "$STATE" "$tail40"
}

# --- no-mistakes run lookup (authoritative when a run matches this branch) --
# trim, strip_quotes, the bounded nm_run call, nm_field's TOON parse, and the
# attribution helpers below are thin wrappers over the ONE owner in
# bin/fm-nm-run-lib.sh, shared with fm-teardown.sh's pre-teardown run abort.

trim() { fm_nm_trim "$@"; }
strip_quotes() { fm_nm_strip_quotes "$@"; }
nm_run() {  # <args...>
  fm_nm_run "$WT" "$NM_TIMEOUT" "$@"
}

# Scalar value of a TOON key in the captured run output ($RUN_OUT).
RUN_OUT=""
nm_field() {  # <key>
  fm_nm_field "$RUN_OUT" "$1"
}

pr_read_record_bounded() {  # <host> <owner> <repo> <number>
  local record state merged
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  if ! record=$(fm_run_timed 5 bash -c '
    . "$1"
    fm_pr_github_read_record "$2" "$3" "$4" "$5" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$1" "$2" "$3" "$4" 2>/dev/null); then
    return 1
  fi
  state=$(printf '%s\n' "$record" | sed -n 's/^state=//p' | head -1)
  merged=$(printf '%s\n' "$record" | sed -n 's/^merged=//p' | head -1)
  [ -n "$state" ] || return 1
  [ "$merged" = true ] || [ "$merged" = false ] || return 1
  FM_PR_RECORD_STATE=$state
  FM_PR_RECORD_MERGED=$merged
}

mr_read_record_bounded() {  # <host> <path> <number>
  local record state merged
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  if ! record=$(fm_run_timed 5 bash -c '
    . "$1"
    fm_pr_gitlab_read_record "$2" "$3" "$4" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$1" "$2" "$3" 2>/dev/null); then
    return 1
  fi
  state=$(printf '%s\n' "$record" | sed -n 's/^state=//p' | head -1)
  merged=$(printf '%s\n' "$record" | sed -n 's/^merged=//p' | head -1)
  [ -n "$state" ] || return 1
  [ "$merged" = true ] || [ "$merged" = false ] || return 1
  FM_PR_RECORD_STATE=$state
  FM_PR_RECORD_MERGED=$merged
}

forgejo_read_record_bounded() {  # <host> <path> <number>
  local record state merged
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  if ! record=$(fm_run_timed 5 bash -c '
    . "$1"
    fm_pr_forgejo_read_record "$2" "$3" "$4" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$1" "$2" "$3" 2>/dev/null); then
    return 1
  fi
  state=$(printf '%s\n' "$record" | sed -n 's/^state=//p' | head -1)
  merged=$(printf '%s\n' "$record" | sed -n 's/^merged=//p' | head -1)
  [ -n "$state" ] || return 1
  [ "$merged" = true ] || [ "$merged" = false ] || return 1
  FM_PR_RECORD_STATE=$state
  FM_PR_RECORD_MERGED=$merged
}

change_read_record_bounded() {  # <host> <number>
  local record state merged
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  if ! record=$(fm_run_timed 5 bash -c '
    . "$1"
    fm_pr_gerrit_read_record "$2" "$3" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$1" "$2" 2>/dev/null); then
    return 1
  fi
  state=$(printf '%s\n' "$record" | sed -n 's/^state=//p' | head -1)
  merged=$(printf '%s\n' "$record" | sed -n 's/^merged=//p' | head -1)
  [ -n "$state" ] || return 1
  [ "$merged" = true ] || [ "$merged" = false ] || return 1
  FM_PR_RECORD_STATE=$state
  FM_PR_RECORD_MERGED=$merged
}

passed_pr_detail() {
  local provider url host path number owner repo raw_pr state_lc
  raw_pr=$(strip_quotes "$(nm_field pr)")
  if fm_pr_url_parse "$raw_pr"; then
    provider=$FM_PR_PROVIDER
    url=$FM_PR_URL
    host=$FM_PR_HOST
    path=$FM_PR_PATH
    number=$FM_PR_NUMBER
  elif fm_pr_metadata_identity_parse "$META"; then
    provider=$FM_PR_META_PROVIDER
    url=$FM_PR_META_URL
    host=$FM_PR_META_HOST
    path=$FM_PR_META_PATH
    number=$FM_PR_META_NUMBER
  else
    printf 'run passed: PR state unknown (no PR identity)'
    return
  fi
  if fm_pr_poll_retirement_receipt_valid "$STATE" "$ID" \
    && [ "$FM_PR_RETIRE_PROVIDER" = "$provider" ] \
    && [ "$FM_PR_RETIRE_URL" = "$url" ] \
    && [ "$FM_PR_RETIRE_HOST" = "$host" ] \
    && [ "$FM_PR_RETIRE_PATH" = "$path" ] \
    && [ "$FM_PR_RETIRE_NUMBER" = "$number" ]; then
    printf 'run passed: PR merged'
    return
  fi
  if [ "${FM_CREW_STATE_NO_FORGE:-0}" = 1 ]; then
    printf 'run passed: PR state unknown (forge read skipped)'
    return
  fi

  case "$provider" in
    github)
      owner=${path%%/*}
      repo=${path#*/}
      if ! pr_read_record_bounded "$host" "$owner" "$repo" "$number"; then
        printf 'run passed: PR state unknown (unreadable)'
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        open)   printf 'run passed: PR open' ;;
        closed) printf 'run passed: PR closed' ;;
        *)      printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    gitlab)
      if ! mr_read_record_bounded "$host" "$path" "$number"; then
        printf 'run passed: PR state unknown (unreadable)'
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        open|opened) printf 'run passed: PR open' ;;
        closed)      printf 'run passed: PR closed' ;;
        *)           printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    forgejo)
      if ! forgejo_read_record_bounded "$host" "$path" "$number"; then
        printf 'run passed: PR state unknown (unreadable)'
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      # Forgejo reports a merged pull request as closed with merged true, so
      # an unmerged one is its own open or closed state.
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        open)   printf 'run passed: PR open' ;;
        closed) printf 'run passed: PR closed' ;;
        *)      printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    gerrit)
      if ! change_read_record_bounded "$host" "$number"; then
        printf 'run passed: PR state unknown (unreadable)'
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      # Gerrit spells an open change NEW and a closed one ABANDONED.
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        new)       printf 'run passed: PR open' ;;
        abandoned) printf 'run passed: PR closed' ;;
        *)         printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    *)
      printf 'run passed: PR state unknown (unreadable: %s)' "$url"
      ;;
  esac
}
# Finding count from a findings[N]{...} table header; empty when none.
nm_findings_count() {
  printf '%s\n' "$RUN_OUT" | grep -oE 'findings\[[0-9]+\]' | head -1 | grep -oE '[0-9]+'
}
nm_gate_step_row() {
  local row step rest status findings
  row=$(printf '%s\n' "$RUN_OUT" | grep -E "$FM_NM_GATE_ROW_RE" | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  step=$(trim "${row%%,*}")
  rest=${row#*,}
  status=$(strip_quotes "$(trim "${rest%%,*}")")
  rest=${rest#*,}
  findings=$(trim "${rest%%,*}")
  printf '%s|%s|%s' "$step" "$status" "$findings"
}
nm_gate_status() {
  local s row
  s=$(printf '%s\n' "$RUN_OUT" | grep -E "$FM_NM_GATE_SCALAR_RE" | head -1)
  if [ -n "$s" ]; then
    s=$(strip_quotes "$(trim "${s#*:}")")
    printf '%s' "$s"
    return
  fi
  row=$(nm_gate_step_row)
  [ -n "$row" ] && { row=${row#*|}; printf '%s' "${row%%|*}"; }
}
nm_has_gate() {
  printf '%s\n' "$RUN_OUT" | grep -Eq "$FM_NM_GATE_LINE_RE"
}
nm_gate_line_name() {
  local gate step
  gate=$(strip_quotes "$(nm_field gate)")
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  step=$(printf '%s\n' "$RUN_OUT" | sed -n '/^[[:space:]]*gate:[[:space:]]*$/,/^[^[:space:]][^:]*:/s/^[[:space:]]*step:[[:space:]]*\(.*\)/\1/p' | head -1)
  step=$(strip_quotes "$step")
  [ -n "$step" ] && printf '%s' "$step"
}
nm_gate_name() {
  local gate row
  gate=$(nm_gate_line_name)
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] && printf '%s' "${row%%|*}"
}
nm_gate_findings_count() {
  local f row rest
  f=$(nm_findings_count)
  [ -n "$f" ] && { printf '%s' "$f"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] || return 0
  rest=${row#*|}
  rest=${rest#*|}
  rest=${rest%%|*}
  case "$rest" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' "$rest"
}
# 0 when the gate's own findings table holds at least one row whose `action`
# column is exactly `ask-user` - the pipeline's own record that this gate's
# answer is owed by a HUMAN, not by the crewmate (the gate's shape -
# awaiting_approval, fix_review, awaiting_agent - is reported parked in every
# case and does not by itself say who owes the answer; only a findings row whose
# `action` column is exactly `ask-user` does).
#
# Read POSITIONALLY, the way nm_gate_step_row above reads its row: locate the
# `findings[N]{...}` header, take the index of the `action` column from it, walk
# each of the N rows that follow to that index, and compare for EQUALITY. A
# substring search over the run payload cannot make this distinction - the
# trailing `description` column is free text that routinely quotes finding
# actions, and the payload also carries the branch name and step names, so a
# gate owed the crewmate's own answer would match just as readily as one owed a
# human. Column order is read from the header rather than assumed, so a table
# that grows a column keeps answering correctly. Both the header match and the
# row scan require the BRACE, so the count, the index and the rows all come from
# the same block: an earlier unbraced `findings[N]:` line from a resolved round
# must not supply the rows while the braced gate table supplies the index, which
# would read the wrong block's rows at the right block's offset
# (tests/fm-crew-state.test.sh's unbraced-precursor case pins it).
#
# Reading the index out of the header and then walking RAW COMMAS to it is only
# positional in name: the walk is sound only while every column before `action`
# is comma-free, and the producer does not quote commas inside `description`
# (tests/fm-crew-state.test.sh's own fixture proves it). A header ordering that
# puts free text before `action` would therefore let a row's description mint
# the marker - silently, with no error - which is the same class of hole the
# positional derivation exists to close, arriving by a different route. So the
# columns preceding `action` are checked against a WHITELIST of names this table
# is known to carry as short comma-free scalars, and anything else refuses:
# a whitelist rather than a blacklist of free-text names, because an unknown
# column must read as unsafe rather than as safe. When the table's shape is not
# provably safe the correct answer is the noisy one - a crewmate that went quiet
# before answering its own gate is the failure that must never be silenced.
# Residual bound, which no unquoted positional parse of this table escapes: a
# comma inside a whitelisted field's own value (a path with a comma in it, say)
# still shifts the walk.
# On success it also sets GATE_FINDINGS_CHECKSUM to a digest of the raw table
# (header plus its N rows), so a consumer can tell a repeat of this gate from a
# changed table at the same step without the verdict exposing finding content;
# it stays empty when no digest tool is available.
GATE_FINDINGS_CHECKSUM=''
nm_gate_awaits_human_decision() {
  local header count cols idx i name field rows row rest
  GATE_FINDINGS_CHECKSUM=''
  header=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*findings\[[0-9]+\]\{[^}]*\}:' | head -1)
  [ -n "$header" ] || return 1
  count=$(printf '%s' "$header" | sed -n 's/^[[:space:]]*findings\[\([0-9][0-9]*\)\].*/\1/p')
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  [ "$count" -gt 0 ] || return 1
  cols=$(printf '%s' "$header" | sed -n 's/^[^{]*{\([^}]*\)}.*/\1/p')
  [ -n "$cols" ] || return 1
  idx=0
  i=0
  while [ -n "$cols" ]; do
    i=$((i + 1))
    name=$(strip_quotes "$(trim "${cols%%,*}")")
    if [ "$name" = action ]; then idx=$i; break; fi
    case "$name" in
      id|severity|file|line) ;;
      *) return 1 ;;
    esac
    case "$cols" in *,*) cols=${cols#*,} ;; *) cols='' ;; esac
  done
  [ "$idx" -gt 0 ] || return 1
  rows=$(printf '%s\n' "$RUN_OUT" \
    | awk -v n="$count" 'f { print; if (++c >= n) exit; next } /^[[:space:]]*findings\[[0-9]+\]\{/ { f = 1 }')
  while IFS= read -r row; do
    case "$row" in *,*) ;; *) continue ;; esac
    rest=$row
    i=1
    while [ "$i" -lt "$idx" ]; do
      case "$rest" in *,*) rest=${rest#*,} ;; *) rest=''; break ;; esac
      i=$((i + 1))
    done
    [ -n "$rest" ] || continue
    field=$(strip_quotes "$(trim "${rest%%,*}")")
    if [ "$field" = ask-user ]; then
      GATE_FINDINGS_CHECKSUM=$(printf '%s\n%s\n' "$header" "$rows" | nm_findings_checksum) \
        || GATE_FINDINGS_CHECKSUM=''
      return 0
    fi
  done <<EOF
$rows
EOF
  return 1
}
nm_findings_checksum() {
  if command -v shasum >/dev/null 2>&1; then
    LC_ALL=C shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    LC_ALL=C sha256sum | awk '{print $1}'
  else
    return 1
  fi
}
log_reports_ci_ready() {
  [ "$LOG_VERB" = "done" ] || return 1
  fm_dod_note_reports_ci_ready "$(status_line_note "$LOG_LINE")"
}

# 0 when a status-log line reports positive daemon socket failure rather than a
# client-side timeout or generic unreachability.
log_reports_daemon_socket_down() {  # <line>
  local line
  line=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$line" in
    *daemon*|*no-mistakes*) ;;
    *) return 1 ;;
  esac
  case "$line" in
    *"connection refused"*|*"connections refused"*|*"socket refused connection"*|*"socket refuses connection"*|*"socket refusing connection"*|*"socket missing"*|*"socket is missing"*|*"missing socket"*) return 0 ;;
  esac
  return 1
}

# 0 when a status-log line blames the pipeline's transport rather than the work.
# None of these claims alone is evidence the daemon died: a drive call is only
# waiting for a read while the fix round runs in the background.
log_claims_pipeline_unreachable() {  # <line>
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    *daemon*|*timeout*|*"timed out"*|*unreachab*) return 0 ;;
  esac
  return 1
}

# Rows of the `active_steps[N]{...}:` table in the captured run output
# ($RUN_OUT), which the pipeline emits only while a step is actually running or
# fixing. Column order is deliberately not assumed: the header's own indentation
# bounds the block, and callers below read the table as text.
nm_active_steps_rows() {
  printf '%s\n' "$RUN_OUT" | awk '
    /^[[:space:]]*active_steps\[[0-9]+\]\{/ { hdr = index($0, "active_steps"); inblock = 1; next }
    inblock {
      if ($0 ~ /^[[:space:]]*$/) { inblock = 0; next }
      match($0, /[^ \t]/)
      if (RSTART <= hdr) { inblock = 0; next }
      print
    }
  '
}

# Rows of the `steps[N]{step,status,findings,duration_ms}:` table in the
# captured run output ($RUN_OUT) - the full per-step ledger, present on
# terminal runs too, unlike active_steps[] which the pipeline emits only while
# a step is actually running or fixing. Column order is deliberately not
# assumed: the header's own indentation bounds the block, and callers below
# read the table as text.
nm_steps_rows() {
  printf '%s\n' "$RUN_OUT" | awk '
    /^[[:space:]]*steps\[[0-9]+\]\{/ { hdr = index($0, "steps"); inblock = 1; next }
    inblock {
      if ($0 ~ /^[[:space:]]*$/) { inblock = 0; next }
      match($0, /[^ \t]/)
      if (RSTART <= hdr) { inblock = 0; next }
      print
    }
  '
}

# 0 when the pipeline itself reports RECENT activity on an actively running or
# fixing step. The client prefixes a step's `last_activity` with `quiet` once no
# step log or native-agent lifecycle event has arrived for longer than its
# configured quiet warning, so its own recency verdict is the signal here rather
# than a second threshold invented in firstmate. Positive evidence is required:
# an absent table is not recency, so a run record that merely still says
# `running` while nothing executes it never reads as alive.
nm_run_activity_is_recent() {
  local rows
  rows=$(nm_active_steps_rows)
  [ -n "$rows" ] || return 1
  ! printf '%s\n' "$rows" | grep -q 'quiet'
}

# 0 when a terminal failed or cancelled run ended at the ci monitor and the
# ci log's last recognized marker reads checks green. Requires the exact
# shape, all on positive evidence: a steps[] table where every step completed
# except `ci` failed/cancelled and an optional skipped rebase (any other
# non-completed step disqualifies), plus nm_ci_checks_state=green (a genuinely red
# check, or an unreadable ci log, cannot prove delivery). This is the
# orphaned-CI-monitor gap (2026-09-05 jr-voice): a run held for a captain
# merge decision polls until the shared daemon restarts under it and marks
# the run failed, although GitHub's own check state - the actual shippability
# authority - is green and every substantive step completed.
nm_failed_run_is_green_held_ci() {
  local rows row rest step status saw_ci_failed
  rows=$(nm_steps_rows)
  [ -n "$rows" ] || return 1
  saw_ci_failed=0
  while IFS= read -r row; do
    row=$(trim "$row")
    step=$(trim "${row%%,*}")
    rest=${row#*,}
    status=$(strip_quotes "$(trim "${rest%%,*}")")
    case "$status" in
      completed) continue ;;
      skipped)
        [ "$step" = rebase ] || return 1
        continue
        ;;
      failed|cancelled)
        [ "$step" = ci ] || return 1
        saw_ci_failed=1
        continue
        ;;
      *) return 1 ;;
    esac
  done <<EOF
$rows
EOF
  [ "$saw_ci_failed" = 1 ] || return 1
  [ "$(nm_ci_checks_state)" = green ]
}

# Apply the header's terminal-delivery safeguard. The earlier green log cannot
# prove current PR disposition: a subsequent close can itself end the monitor.
nm_reclassify_failed_run_as_held_green() {
  nm_failed_run_is_green_held_ci || return 1
  local disposition pr_url
  disposition=$(passed_pr_detail)
  case "$disposition" in
    "run passed: PR open") RUN_DETAIL="checks green: PR held for merge (ci monitor ended)" ;;
    "run passed: PR merged") RUN_DETAIL="checks green: PR merged (ci monitor ended)" ;;
    *) return 1 ;;
  esac
  RUN_STATE="done"
  pr_url=$(strip_quotes "$(nm_field pr)")
  [ -n "$pr_url" ] && RUN_DETAIL="$RUN_DETAIL: $pr_url"
  return 0
}

# 0 when an explicit probe proves the shared daemon down: `no-mistakes daemon
# status` is the canonical down-probe (the same one fm-brief.sh hands crews
# before a blocked append) and exits non-zero when the daemon is not running.
# Bounded like every other CLI call; a probe that fails for any reason -
# refused socket, timeout, non-zero answer - means the daemon is not provably
# up, which is the only fact the coarse fallback needs.
nm_daemon_probe_down() {
  nm_daemon_probe
  [ "$NM_DAEMON_ANSWER" != up ]
}

# 0 only when the probe ANSWERED and that answer was "down". Suppressing a LIVE
# record needs this stricter question: `not provably up` above is fail-closed,
# which is safe when it degrades a terminal record to unknown, but on a live
# record it would drop a working crew back to a possibly-stale status log every
# time the probe merely ran slow - the crew would flap between working and
# failed on probe latency alone. 124 is the bounded call's own did-not-answer
# code (both the timeout and perl arms of fm_nm_run_bounded use it), and proves
# nothing about the daemon. The no-timeout-tool return of 1 cannot reach here:
# without a timeout tool the `axi status` read above is empty too, so this whole
# block is skipped.
nm_daemon_answered_down() {
  nm_daemon_probe
  [ "$NM_DAEMON_ANSWER" = down ]
}

# ONE bounded `daemon status` call per crew read, cached with the three answers
# its two readers need to stay distinguishable: `up`, `unanswered` (the bounded
# call's own 124), and `down`. Collapsing `up` and `unanswered` into a single
# not-down bucket is what would force a second subprocess, and on a wedged
# daemon each probe burns the full timeout inside the supervisor's per-crew
# polling loop.
nm_daemon_probe() {
  local rc=0 daemon_status
  [ -n "$NM_DAEMON_ANSWER" ] && return 0
  daemon_status=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" daemon status) || rc=$?
  case "$rc" in
    0)
      # A clean stop also exits 0, with "○ daemon not running".
      if printf '%s\n' "$daemon_status" | grep -Eq '(^|[[:space:]])daemon running([[:space:]]|$)'; then
        NM_DAEMON_ANSWER=up
      else
        NM_DAEMON_ANSWER=down
      fi ;;
    124) NM_DAEMON_ANSWER=unanswered ;;
    *)   NM_DAEMON_ANSWER=down ;;
  esac
}

nm_ci_step_status() {
  local row rest
  row=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*ci,[[:space:]]*"?(running|fixing)"?[[:space:]]*,' | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  rest=${row#*,}
  strip_quotes "$(trim "${rest%%,*}")"
}

nm_effective_ci_step_status() {
  local step_status
  if [ "${RUN_STATUS:-}" = fixing ]; then
    printf 'fixing'
    return 0
  fi
  step_status=$(nm_ci_step_status)
  if [ -n "$step_status" ]; then
    printf '%s' "$step_status"
    return 0
  fi
  if [ "${RUN_STATUS:-}" = ci ]; then
    printf 'running'
  fi
}

# Root cause of the PR #252 incident (2026-07): for a repo where merge is left
# to the captain, no-mistakes' ci step (and therefore top-level status/outcome)
# stays "running" for the ENTIRE CI-monitor phase, including long after GitHub
# reports every check green - it only reaches outcome=passed once the PR is
# actually merged (or failed/cancelled if closed). `axi status`'s steps[] table
# never distinguishes "still waiting on checks" from "checks green, waiting on
# merge": both read as plain `ci,running,...`. The only place that transition is
# recorded is the ci step's own log text, e.g. "all CI checks passed - still
# monitoring until merged or closed" or "no CI checks reported - still
# monitoring until merged or closed" (verified against 360+ real run logs under
# ~/.no-mistakes/logs/*/ci.log on the installed v1.32.2 binary, including the
# actual PR #252 run), or, for a repository whose config declares no_ci: true,
# "repository declares no CI (no_ci: true) - treating as all checks passed -
# still monitoring until merged or closed" (pinned from no-mistakes v1.84.0).
# That no_ci sentence reads as no-checks, like the zero-checks marker: no check
# ever verified the PR, so it stays working and never promotes a worker's own
# "checks green" claim, even though its text says "all checks passed". Reads
# the ci step's log via `axi logs --full` and scans
# it for the MOST RECENT recognized marker (the log is append-only/chronological,
# so the last match is current): green with nothing red after it means CI is
# green right now, still only waiting on merge/close.
# "base branch advanced (..), re-arming CI monitor timeout" is deliberately NOT
# a marker: the monitor logs a checks state only when that state changes, and a
# base advance re-arms only its idle timeout without clearing readiness, so the
# green marker before it is still current (no-mistakes' own ci-log parser
# ignores the line the same way, v1.32.2 through v1.79.0). Reading it as
# not-ready held a green PR at working for as long as main kept advancing.
nm_ci_checks_state() {
  local run_id ci_log marker
  run_id=$(strip_quotes "$(nm_field id)")
  [ -n "$run_id" ] || { printf 'unknown'; return; }
  ci_log=$(nm_run axi logs --step ci --run "$run_id" --full) || true
  [ -n "$ci_log" ] || { printf 'unknown'; return; }
  marker=$(printf '%s\n' "$ci_log" \
    | grep -E 'CI checks passed|repository declares no CI \(no_ci: true\)|no CI checks reported - still monitoring|no CI checks reported yet|checks failed|issues detected|CI checks running' \
    | tail -1)
  case "$marker" in
    *"repository declares no CI (no_ci: true)"*) printf 'no-checks' ;;
    *"checks passed"*) printf 'green' ;;
    *"no CI checks reported - still monitoring"*) printf 'no-checks' ;;
    *"no CI checks reported yet"*|*"checks failed"*|*"issues detected"*|*"CI checks running"*) printf 'not-ready' ;;
    *) printf 'unknown' ;;
  esac
}
# Coarse fallback when the bare `axi status` answer is not this branch's own
# matching run: either it names another branch (routine once several crews
# validate the same underlying repo concurrently - a worktree with its own
# active run reliably gets that run answered, even under concurrent load), or
# it names this branch's run but the strict head rule rejected it - a run that
# is parked, terminal, or executing with the daemon answered down, since an
# executing run whose daemon still answers binds before this fallback is
# reached. The ledger resolves every answer STRICTLY: it never accepts a row on
# branch name alone, so a head-tied row can re-bind such a record as working. The real
# run-listing command is the top-level `no-mistakes runs` (the `axi` surface
# has no runs-listing subcommand; tests/fm-crew-state.test.sh owns the
# 2026-07-02 dead-code incident history this fallback replaced).
# fm_nm_runs_status_for_worktree in bin/fm-nm-run-lib.sh is the ONE owner of
# the ledger format, the newest-row-decides rule, and the anchored
# pipeline-continuation recognition
# (model-routing-benchmark-hardening: an active fix round whose head object the
# task copy never fetched used to be rejected here, letting the older failed row
# answer as current), so both attribution routes share one rule.
# The same reader checks for conflicting run records when the AXI overview
# cannot identify this branch's run.
nm_runs_list() {
  nm_run runs --limit "$FM_CREW_STATE_RUNS_LIMIT"
}
# The ledger is fetched at most once per read into RUNS_LIST: the coarse
# attribution fallback and the terminal-failed supersession cross-check below
# both need it, and neither is worth a second bounded CLI call. Assigns rather
# than prints, so the cache survives (a command substitution would fetch into a
# subshell every time).
RUNS_LIST=""
RUNS_LIST_FETCHED=0
runs_list_once() {
  [ "$RUNS_LIST_FETCHED" = 1 ] && return 0
  RUNS_LIST=$(nm_runs_list)
  RUNS_LIST_FETCHED=1
}

# CREW_BRANCH is empty at detached HEAD (a just-spawned crew, or a scout's
# scratch worktree); with no branch there is no run to attribute to this crew.
CREW_BRANCH=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)

# 0 if the active axi-status run's head field matches this worktree's code
# identity. Branch match is a precondition (caller). Rule owned by
# fm_nm_head_matches_worktree in bin/fm-nm-run-lib.sh.
nm_run_head_matches_worktree() {
  local run_head
  run_head=$(strip_quotes "$(nm_field head)")
  fm_nm_head_matches_worktree "$WT" "$run_head"
}

HAVE_RUN=0
# RUN_SOURCE distinguishes the two ways HAVE_RUN=1 can happen: "full" means
# $RUN_OUT is real `axi status` TOON with step/gate detail (including a
# same-branch run the strict head rule rejected but the ledger proved is this
# worktree's pipeline-owned continuation); "coarse" means only a bare status
# word came back from the runs-list fallback, so the run-step block below skips
# the TOON field parsing entirely for this crew.
RUN_SOURCE=full
NM_DAEMON_ANSWER=""
RUN_DEAD_DAEMON=""
COARSE_STATUS=""
SELECTED_RUN_ID=""
# Scouts and secondmates never drive a no-mistakes validation of their own
# worktree, so skip the lookup for them and read state from pane/log directly.
if [ "$KIND" = ship ] && [ -n "$CREW_BRANCH" ] && command -v no-mistakes >/dev/null 2>&1; then
  RUN_OUT=$(nm_run axi status)
  if [ "$(strip_quotes "$(printf '%s\n' "$RUN_OUT" | sed -n 's/^error: //p')")" = "repo not initialized (run 'no-mistakes init' first)" ]; then
    RUN_OUT=""
  fi
  if [ -n "$RUN_OUT" ]; then
    # The overview includes run ids and creation order, which the plain runs
    # listing omits. Keep the primary empty-call bound above: a nonresponding
    # CLI is not retried. Older CLI surfaces without the table retain the
    # coarse fallback below, but cannot turn a replacement into a vague live
    # verdict when its identity and gate cannot be read.
    # `axi status` answers a no-run worktree with an explicit
    # `runs_on_current_branch: 0`: the CLI's authoritative absent verdict,
    # which needs no inventory read (the bare `axi` table may be capped).
    if [ "$(strip_quotes "$(nm_field current_branch)")" = "$CREW_BRANCH" ] \
      && [ "$(strip_quotes "$(nm_field runs_on_current_branch)")" = 0 ]; then
      run_choice="status-absent"
    else
      overview_ok=1
      run_overview=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" axi) || overview_ok=0
      [ -n "$run_overview" ] || emit unknown run-step "run inventory unavailable; run id: $(strip_quotes "$(nm_field id)")"
      run_choice=$(fm_nm_select_run "$CREW_BRANCH" "$run_overview" "$WT" "$NM_TIMEOUT")
      [ "$overview_ok" = 1 ] || emit unknown run-step "run inventory unreadable; run ids: $(strip_quotes "$(nm_field id)"), ${run_choice##*|}"
    fi
    case "$run_choice" in
      unknown\|*)
        known_run_id=""
        if [ "$(strip_quotes "$(nm_field branch)")" = "$CREW_BRANCH" ]; then
          known_run_id=$(strip_quotes "$(nm_field id)")
        fi
        emit unknown run-step "${run_choice#*|}${known_run_id:+; last reported run id: $known_run_id}"
        ;;
      selected\|*)
        IFS='|' read -r _ selected_id selected_status candidate_ids <<< "$run_choice"
        # A bare `axi status` identity can be an older live sibling while the
        # overview's newest row is terminal.  It may replace a terminal row
        # only when it is a same-branch candidate proven newer than every
        # other candidate, by ULID timestamp (same head) or by the
        # creation-ordered runs ledger (different heads).  A selection proven
        # older than the live run, while another candidate is not, reports
        # unknown rather than hiding that candidate.
        reported_id=$(strip_quotes "$(nm_field id)")
        reported_branch=$(strip_quotes "$(nm_field branch)")
        selected_detail=
        if [ -n "$reported_id" ] && [ "$reported_branch" = "$CREW_BRANCH" ] \
          && [ "$reported_id" != "$selected_id" ] \
          && { [ "$selected_status" = completed ] || [ "$selected_status" = cancelled ] || [ "$selected_status" = failed ]; } \
          && fm_nm_run_is_active "$RUN_OUT"; then
          case ",$candidate_ids," in
            *,"$reported_id",*|*,\ "$reported_id",*)
              reported_head=$(strip_quotes "$(fm_nm_field "$RUN_OUT" head)")
              runs_ledger=
              newer_than_all=1
              newer_than_selected=0
              IFS=', ' read -ra candidates <<< "$candidate_ids"
              for candidate_id in "${candidates[@]}"; do
                [ "$candidate_id" = "$reported_id" ] && continue
                candidate_detail=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" axi status --run "$candidate_id") || candidate_detail=
                [ "$candidate_id" = "$selected_id" ] && selected_detail=$candidate_detail
                if [ -n "$candidate_detail" ] && fm_nm_run_is_active "$candidate_detail"; then
                  emit unknown run-step "competing live runs; run ids: $candidate_ids"
                fi
                candidate_head=$(strip_quotes "$(fm_nm_field "$candidate_detail" head)")
                if [ -z "$runs_ledger" ] && [ -n "$candidate_head" ] && [ "${candidate_head:0:7}" != "${reported_head:0:7}" ]; then
                  runs_ledger=$(nm_runs_list)
                fi
                if fm_nm_run_is_newer_than "$CREW_BRANCH" "$candidate_id" "$reported_id" "$candidate_head" "$reported_head" "$runs_ledger"; then
                  [ "$candidate_id" = "$selected_id" ] && newer_than_selected=1
                else
                  precedence_status=$?
                  [ "$precedence_status" = 2 ] && emit unknown run-step "same-head run ordering unverified; run ids: $candidate_ids"
                  newer_than_all=0
                fi
              done
              if [ "$newer_than_all" = 1 ]; then
                selected_id=$reported_id
                selected_status=running
                selected_detail=
              elif [ "$newer_than_selected" = 1 ]; then
                emit unknown run-step "run ordering unverified; run ids: $candidate_ids"
              fi
              ;;
          esac
        fi
        if [ -n "$selected_detail" ]; then
          RUN_OUT=$selected_detail
        else
          RUN_OUT=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" axi status --run "$selected_id") \
            || emit unknown run-step "selected run unreadable; run ids: $candidate_ids"
        fi
        if [ "$(strip_quotes "$(nm_field id)")" != "$selected_id" ] \
          || [ "$(strip_quotes "$(nm_field branch)")" != "$CREW_BRANCH" ]; then
          emit unknown run-step "selected run unavailable or mismatched; run ids: $candidate_ids"
        fi
        case "$(strip_quotes "$(nm_field status)")" in
          pending|running|fixing|ci|awaiting_approval|fix_review|completed|failed|cancelled) ;;
          *) emit unknown run-step "selected run status unverified; run ids: $candidate_ids" ;;
        esac
        if fm_nm_run_is_active "$RUN_OUT"; then current_class=live; else current_class=terminal; fi
        if [ "$(fm_nm_run_status_class "$selected_status")" != "$current_class" ]; then
          emit unknown run-step "selected run status disagrees with inventory; run ids: $candidate_ids"
        fi
        if nm_run_head_matches_worktree || fm_nm_run_is_pipeline_owned_active "$RUN_OUT" \
          || { fm_nm_run_is_executing "$RUN_OUT" && ! nm_daemon_answered_down; }; then
          HAVE_RUN=1
        elif [ -z "$(fm_nm_resolve_commit "$WT" "$(strip_quotes "$(nm_field head)")")" ]; then
          if fm_nm_run_is_active "$RUN_OUT" \
            && [ "$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$(nm_runs_list)" "$(strip_quotes "$(nm_field head)")")" = running ]; then
            # The anchor PROVED code identity; only liveness can still fail, so
            # a dead daemon is reported as such rather than as an identity
            # failure, and a parked run keeps its gate and findings.
            HAVE_RUN=1
            if ! fm_nm_run_is_parked "$RUN_OUT" && nm_daemon_answered_down; then
              RUN_DEAD_DAEMON="no-mistakes daemon unreachable; last run record $(strip_quotes "$(nm_field status)") - unverified"
            fi
          else
            emit unknown run-step "selected run code identity unverified; run ids: $candidate_ids"
          fi
        fi
        SELECTED_RUN_ID=$selected_id
        ;;
    esac
    if [ "$run_choice" != status-absent ] && [ "$HAVE_RUN" = 0 ] && [ -z "$SELECTED_RUN_ID" ]; then
      run_branch=$(strip_quotes "$(nm_field branch)")
      # Head equality, the pipeline-owned parked-run exemption, or executing
      # regardless of head: a live run on this branch is current even after a
      # rebase, and while the pipeline owns this branch a parked run binds
      # without the lane head being a git object here (fm_nm_run_is_executing
      # and fm_nm_run_is_pipeline_owned_active in bin/fm-nm-run-lib.sh). The
      # head-free route additionally needs the daemon not provably down, so a
      # record left saying `running` by a dead daemon stops answering once the
      # worktree moves off the run head.
      if [ -n "$run_branch" ] && [ "$run_branch" = "$CREW_BRANCH" ] \
        && { nm_run_head_matches_worktree || fm_nm_run_is_pipeline_owned_active "$RUN_OUT" \
          || { fm_nm_run_is_executing "$RUN_OUT" && ! nm_daemon_answered_down; }; }; then
        HAVE_RUN=1
        # Without run ids, contradictory liveness cannot prove precedence.
        # A live replacement also needs an id-addressed status read: a bare
        # "running" row cannot tell working from waiting at a gate.
        runs_list_once
        ledger_status=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$RUNS_LIST")
        if fm_nm_run_is_active "$RUN_OUT"; then
          if [ "$(fm_nm_run_status_class "$ledger_status")" = terminal ]; then
            emit unknown run-step "run records disagree; run ids: $(strip_quotes "$(nm_field id)"), competing identity unavailable"
          fi
        else
          if [ "$(fm_nm_run_status_class "$ledger_status")" = live ]; then
            emit unknown run-step "replacement run identity unavailable; run ids: $(strip_quotes "$(nm_field id)"), replacement unavailable"
          elif [ -n "$ledger_status" ] \
            && [ "$ledger_status" != "$(strip_quotes "$(nm_field status)")" ] \
            && [ "$ledger_status" != "$(strip_quotes "$(nm_field outcome)")" ]; then
            COARSE_STATUS=$ledger_status
            RUN_SOURCE=coarse
          fi
        fi
      else
        # The active-or-most-recent run is for another branch, or it names this
        # branch with a head this copy cannot verify (a pipeline-advanced fix
        # round, or a rewritten tip). Deliberately nested inside
        # `[ -n "$RUN_OUT" ]`: an empty/timed-out primary call means the CLI
        # itself did not respond, so retrying it immediately with a second
        # bounded call would just double the wait for no better answer.
        runs_list_once
        COARSE_STATUS=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$RUNS_LIST")
        if [ -n "$COARSE_STATUS" ]; then
          HAVE_RUN=1
          # A branch-matching answer the strict rule rejected is this branch's
          # own current run once the ledger proves the pipeline-owned
          # continuation, so its axi TOON is the authoritative run detail
          # (RUN_SOURCE stays full); only a foreign-branch answer leaves
          # coarse status-word detail.
          [ "$run_branch" = "$CREW_BRANCH" ] || RUN_SOURCE=coarse
        fi
      fi
    fi
  fi
fi

# --- run-step authoritative path -------------------------------------------

if [ "$HAVE_RUN" = 1 ]; then
  RUN_STATE=working
  RUN_DETAIL=""
  RUN_PR=""
  CI_STEP_STATUS=""
  CI_LOG_STATE=""
  RUN_STATUS=""
  if [ -n "$RUN_DEAD_DAEMON" ]; then
    # ONE dead-instrument verdict for every route that reaches one. It is set,
    # not emitted, so the status-log reconciliation below still runs: an
    # unverified record must not silence the crew's own open decision.
    RUN_STATE=unknown
    RUN_DETAIL=$RUN_DEAD_DAEMON
  elif [ "$RUN_SOURCE" = coarse ]; then
    # No step/gate detail is available from the plain runs list - only ever
    # working, done, failed, or unknown. Gate detail requires the identity-aware
    # read above. The status event span remains independently available to the
    # supervisor through fm-classify-lib.sh's status_span_first_actionable.
    case "$COARSE_STATUS" in
      running) RUN_STATE=working; RUN_DETAIL="validating (background run)" ;;
      completed) RUN_STATE="done";  RUN_DETAIL="run completed" ;;
      failed)
        # The ledger row is terminal but the coarse path has no steps table
        # and no ci log, so the orphaned-monitor shape cannot be recognized
        # here. With the daemon provably down, the row is unverified evidence
        # from a dead instrument and must not read as work failure.
        if nm_daemon_probe_down; then
          RUN_STATE=unknown
          RUN_DETAIL="no-mistakes daemon unreachable; last ledger record failed - unverified"
        else
          RUN_STATE=failed; RUN_DETAIL="run failed"
        fi ;;
      cancelled) RUN_STATE=unknown; RUN_DETAIL="run cancelled: no verdict" ;;
      *)         RUN_STATE=unknown; RUN_DETAIL="runs list status: $COARSE_STATUS" ;;
    esac
  else
    status=$(strip_quotes "$(nm_field status)")
    RUN_STATUS=$status
    RUN_ID=$(strip_quotes "$(nm_field id)")
    RUN_HEAD=$(strip_quotes "$(nm_field head)")
    # The pull request THIS run opened, if it reached its pr step at all. A run
    # that never opened one reports no pr field, and that absence is meaningful:
    # it is what keeps a terminal outcome from being lent an older task's PR.
    RUN_PR=$(strip_quotes "$(nm_field pr)")
    outcome=$(strip_quotes "$(nm_field outcome)")
    case "$status" in
      ci|running|fixing|awaiting_approval|fix_review) ATTRIBUTED_LEDGER_STATUS=running ;;
      *) ATTRIBUTED_LEDGER_STATUS=$status ;;
    esac
    awaiting=$(printf '%s\n' "$RUN_OUT" | grep -E "$FM_NM_AWAITING_AGENT_RE" | head -1 || true)
    gate_status=$(nm_gate_status)
    has_gate=0
    nm_has_gate && has_gate=1

    if [ -n "$outcome" ]; then
      case "$outcome" in
        passed|passed-with-override) RUN_STATE="done"; RUN_DETAIL=$(passed_pr_detail) ;;
        passed-with-skips) RUN_STATE="done"; RUN_DETAIL="$(passed_pr_detail) (publication/CI verification skipped)" ;;
        checks-passed) RUN_STATE="done"; RUN_DETAIL="checks green: PR ready for review" ;;
        failed)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=failed; RUN_DETAIL="run failed"
          fi ;;
        cancelled)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=unknown; RUN_DETAIL="run cancelled: no verdict"
          fi ;;
        *)             RUN_STATE=unknown; RUN_DETAIL="outcome: $outcome" ;;
      esac
    elif [ -n "$awaiting" ] || [ "$status" = awaiting_approval ] || [ "$status" = fix_review ] || [ -n "$gate_status" ] || [ "$has_gate" = 1 ]; then
      if [ "$has_gate" = 1 ]; then
        gate=$(nm_gate_line_name)
      else
        gate=$(nm_gate_name)
      fi
      [ -n "$gate" ] || gate=$status
      [ -n "$gate" ] || gate=gate
      RUN_STATE=parked
      RUN_DETAIL="parked at $gate"
      fcount=$(nm_gate_findings_count)
      [ -n "$fcount" ] && RUN_DETAIL="$RUN_DETAIL: $fcount finding(s)"
      # Its own ${SEP} component, not free text inside the detail: consumers
      # compare a whole component for equality, so nothing a gate name or a
      # later note happens to contain can mint it.
      if nm_gate_awaits_human_decision; then
        RUN_DETAIL="$RUN_DETAIL${SEP}$FM_GATE_HUMAN_DECISION"
        [ -z "$GATE_FINDINGS_CHECKSUM" ] \
          || RUN_DETAIL="$RUN_DETAIL${SEP}$FM_GATE_FINDINGS_CHECKSUM_PREFIX$GATE_FINDINGS_CHECKSUM"
      fi
    else
      case "$status" in
        ci)             RUN_STATE=working; RUN_DETAIL="ci running" ;;
        running|fixing) RUN_STATE=working; RUN_DETAIL="validating ($status)" ;;
        completed)      RUN_STATE="done"; RUN_DETAIL="run completed" ;;
        failed)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=failed; RUN_DETAIL="run failed"
          fi ;;
        cancelled)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=unknown; RUN_DETAIL="run cancelled: no verdict"
          fi ;;
        "")             RUN_STATE=working; RUN_DETAIL="run active" ;;
        *)              RUN_STATE=working; RUN_DETAIL="run active ($status)" ;;
      esac
      if [ "$RUN_STATE" = working ]; then
        CI_STEP_STATUS=$(nm_effective_ci_step_status)
        case "$CI_STEP_STATUS" in
          running)
            CI_LOG_STATE=$(nm_ci_checks_state)
            if [ "$CI_LOG_STATE" = green ]; then
              RUN_STATE="done"
              RUN_DETAIL="checks green: PR ready for review (still monitoring for merge/close)"
              # The run's own PR URL makes this reading actionable even when
              # the worker never reported it and no pr= was recorded.
              ci_pr_url=$(strip_quotes "$(nm_field pr)")
              [ -z "$ci_pr_url" ] || RUN_DETAIL="$RUN_DETAIL: $ci_pr_url"
            elif [ "$CI_LOG_STATE" = no-checks ]; then
              RUN_DETAIL="no CI checks reported (or repository declares no CI): nothing has verified the PR (still monitoring for merge/close)"
            fi
            ;;
          fixing)
            CI_LOG_STATE=not-ready
            ;;
        esac
      fi
    fi
  fi

  if [ "$RUN_STATE" = working ] && log_reports_ci_ready; then
    if [ "$RUN_SOURCE" = coarse ]; then
      emit_ship_status_done "run still monitoring PR"
    fi
    [ -n "$CI_STEP_STATUS" ] || CI_STEP_STATUS=$(nm_effective_ci_step_status)
    if [ "$RUN_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    elif [ "$CI_STEP_STATUS" = running ] && [ -z "$CI_LOG_STATE" ]; then
      CI_LOG_STATE=$(nm_ci_checks_state)
    elif [ "$CI_STEP_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    fi
    if [ "$CI_LOG_STATE" != not-ready ] && [ "$CI_LOG_STATE" != no-checks ]; then
      emit_ship_status_done "run still monitoring PR"
    fi
  fi

  TERMINAL_PR=""
  case "$RUN_STATE" in
    done|failed)
      runs_list_once
      NEWEST_ROW=$(fm_nm_runs_newest_for_branch "$CREW_BRANCH" "$RUNS_LIST")
      NEWEST_STATUS=${NEWEST_ROW%%|*}
      NEWEST_REST=${NEWEST_ROW#*|}
      NEWEST_SHA=${NEWEST_REST%%|*}
      NEWEST_PR=${NEWEST_REST#*|}
      NEWEST_ROW_AGREES=0
      LEDGER_STATUS=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$RUNS_LIST")
      if [ "$RUN_SOURCE" = full ] && [ -n "$RUN_ID" ] \
        && [ "$(strip_quotes "$(nm_field branch)")" = "$CREW_BRANCH" ] \
        && [ "$NEWEST_STATUS" = "$ATTRIBUTED_LEDGER_STATUS" ] \
        && [ "$NEWEST_PR" = "$RUN_PR" ]; then
        if [ -n "$NEWEST_SHA" ] && [ -n "$RUN_HEAD" ]; then
          case "$RUN_HEAD" in
            "$NEWEST_SHA"*) NEWEST_ROW_AGREES=1 ;;
            *) case "$NEWEST_SHA" in "$RUN_HEAD"*) NEWEST_ROW_AGREES=1 ;; esac ;;
          esac
        fi
      fi
      if [ "$RUN_SOURCE" = coarse ]; then
        case "$LEDGER_STATUS" in
          completed|failed|cancelled) TERMINAL_PR=$NEWEST_PR ;;
        esac
      elif [ "$NEWEST_ROW_AGREES" = 1 ] || [ -z "$NEWEST_STATUS" ]; then
        TERMINAL_PR=$RUN_PR
      fi
      ;;
  esac

  # Reconcile the status log. A needs-decision/blocked log line that the run-step
  # has moved past (anything but a genuinely parked run) is deterministically
  # stale: the gate resolved and the run resumed or finished.
  #
  # A refused or missing daemon socket is positive daemon-down evidence and
  # outranks any attributed run record, including a terminal one left behind
  # after the daemon stopped, but only while that blocker is itself the log's
  # LATEST recognized event: a later event of any kind means the crew has moved
  # on, and the attributed run is the better witness again. The evidence is
  # therefore read off that latest event, not off the reconciled declaration -
  # the two are the same line while the blocker is current, and when they differ
  # the open blocker is by definition no longer the log's tip. Other blocked
  # claims caused by a timed-out drive call are contradicted only when the run
  # reports recent activity; the answer is then to steer the crew to reattach
  # without touching the shared daemon.
  case "$LOG_VERB" in
    needs-decision|blocked)
      LOG_LATEST=$(last_status_line "$LOG")
      if [ "$LOG_VERB" = blocked ] \
        && [ "$(status_line_verb "$LOG_LATEST")" = blocked ] \
        && log_reports_daemon_socket_down "$LOG_LATEST"; then
        emit blocked status-log "$(status_line_note "$LOG_LATEST")${SEP}daemon socket down despite attributed run record"
      fi
      # An UNVERIFIED record cannot close an open decision. The crew observed
      # its gate or its blocker first hand; a record the dead instrument left
      # behind is the weaker witness, so the log answers and the unverified
      # record is reported as the reason rather than replacing it.
      LOG_TIP_STATE=$(map_log_state "$LOG_LINE")
      if [ -n "$RUN_DEAD_DAEMON" ]; then
        emit "$LOG_TIP_STATE" status-log "$(status_line_note "$LOG_LINE")${SEP}${RUN_DEAD_DAEMON}${SELECTED_RUN_ID:+${SEP}run: $SELECTED_RUN_ID}"
      fi
      if [ "$RUN_STATE" != parked ]; then
        if [ "$RUN_STATE" = working ]; then
          if [ "$LOG_VERB" = blocked ] \
            && log_claims_pipeline_unreachable "$LOG_LINE" \
            && { [ "$RUN_STATUS" = running ] || [ "$RUN_STATUS" = fixing ]; } \
            && nm_run_activity_is_recent; then
            RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded: run alive, not a daemon failure (steer reattach)"
          else
            RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded by active run"
          fi
        else
          RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded (run $RUN_STATE)"
        fi
      fi
      ;;
  esac

  # A terminal run is history; an intentional stand-down published after it is
  # the newer statement about this task, so it outranks a terminal outcome
  # only. A live run whose green CI has reached done still owns the branch, as
  # do working runs and parked gates.
  case "$RUN_STATE" in
    done|failed)
      if [ "$RUN_SOURCE" = coarse ] || ! fm_nm_run_is_active "$RUN_OUT"; then
        emit_worker_state_if_current proven-only || true
      fi
      ;;
  esac

  READING_DETAIL=$RUN_DETAIL
  RUN_ID_FIELD=""
  [ -z "$SELECTED_RUN_ID" ] || RUN_ID_FIELD="${SEP}run: $SELECTED_RUN_ID"
  RUN_DETAIL="$RUN_DETAIL$RUN_ID_FIELD"

  # Apply the terminal-reading precedence contract owned by header rule 2b.
  if { [ "$RUN_STATE" = "failed" ] || [ "$RUN_STATE" = "done" ]; } \
    && [ "$RUN_SOURCE" != coarse ]; then
    if [ "$RUN_STATE" = "failed" ]; then
      case "$LEDGER_STATUS" in
        completed)
          SUPERSEDED_DETAIL="run superseded by a newer completed run on this branch (earlier $READING_DETAIL)"
          [ -z "$SELECTED_RUN_ID" ] \
            || SUPERSEDED_DETAIL="$SUPERSEDED_DETAIL${SEP}earlier run: $SELECTED_RUN_ID"
          TERMINAL_PR=$NEWEST_PR
          emit_run "done" "$SUPERSEDED_DETAIL" "$TERMINAL_PR"
          ;;
        failed)
          if [ "$NEWEST_ROW_AGREES" != 1 ]; then
            LEDGER_DETAIL="run $LEDGER_STATUS from the ledger's row for this worktree; the $READING_DETAIL reading could not be bound to it"
            TERMINAL_PR=$NEWEST_PR
            emit_run failed "$LEDGER_DETAIL" "$TERMINAL_PR"
          fi
          ;;
      esac
    fi
    case "$NEWEST_STATUS" in
      '') ;;
      *)
        [ "$NEWEST_ROW_AGREES" = 1 ] || emit unknown run-step \
          "the newest $NEWEST_STATUS ledger row on this branch cannot be bound to the $READING_DETAIL; current state not provable here$RUN_ID_FIELD"
        ;;
    esac
  fi

  emit_run "$RUN_STATE" "$RUN_DETAIL" "$TERMINAL_PR"
fi

# --- fallback: no run attributed to this crew ------------------------------
# The run-step path above already handled any crew with a run, regardless of pane
# liveness, so a finished-but-pane-closed crew never reaches here. Down here there
# is no run to consult, so only positive evidence that the target is gone may
# read as death - a backend that failed to answer is unknown, never death, for
# the classifier-backed backends (tmux, herdr, rex, and t3code) - and every death-class
# verdict reports unknown rather than trusting a possibly-stale status log as
# the current state.
# With no run to consult, a worker-state record is the most current statement
# there is about this task - including the discrepancies, whose only remaining
# alternative is a guess from the pane or a stale status log.
emit_worker_state_if_current full || true

[ -n "$BACKEND_TARGET" ] || emit unknown none "no backend target recorded"
if ! pane_readable "$BACKEND_TARGET"; then
  # A failed probe is not itself evidence the pane is gone: the herdr CLI can
  # error or stall under load, and tmux can fail to be executed at all (a
  # trimmed PATH) or answer non-definitively, while the pane is alive - a busy
  # box would otherwise score dozens of live claims dead. These backends own a
  # recovery-grade classifier (fm_backend_agent_state), which separates the
  # outcomes:
  #   missing - the endpoint is authoritatively absent: herdr's pane get
  #             answered pane_not_found; rex's process read answered a
  #             structured not-found; tmux's successful window inventory
  #             omitted the exact recorded window, or tmux gave one of its
  #             definitive no-session/no-server/no-socket responses (which
  #             fm_backend_tmux_agent_state owns as death, since fm-bootstrap
  #             and fm-session-start depend on it to license a respawn after a
  #             genuine server death - a socket-connection failure is NOT
  #             covered by the unknown-never-death rule above).
  #   dead    - the endpoint exists but confidently has no agent (herdr's agent
  #             get answered agent_not_found, or its registration lingers over a
  #             pane whose processes are nothing but shells - issue #4115;
  #             tmux's readable foreground process group is nothing but
  #             shells), still positive death evidence.
  #   alive   - the endpoint and its agent answered and only the heavy
  #             scrollback read failed, so the live state is classified by the
  #             normal flow below instead of being discarded.
  #   anything else - the cheap probes themselves failed to answer or
  #             contradicted themselves, which is unknown, never death.
  # t3code answers from the server's own session status through the same
  # contract. Backends with no classifier (orca, zellij, cmux, and paseo all
  # report unverified, and tern's classifier is not promoted to recovery grade)
  # keep their historical capture-failure-means-gone reading. The
  # state-verified capability (fm_backend_capability) names the classifier-backed
  # backends.
  if ! fm_backend_capable "$TASK_BACKEND" state-verified; then
    emit unknown none "backend target gone: $BACKEND_TARGET"
  fi
  AGENT_STATE=$(fm_backend_agent_state "$TASK_BACKEND" "$BACKEND_TARGET")
  case "$AGENT_STATE" in
    alive)
      ;;
    missing)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
    dead)
      emit unknown none "backend target gone: $BACKEND_TARGET (agent gone, pane shell remains)"
      ;;
    *)
      emit unknown none "backend unreachable ($TASK_BACKEND endpoint state: $AGENT_STATE)"
      ;;
  esac
fi

# Secondmates idle on their own watcher (idle pane = healthy), so the busy
# state is not meaningful for them; read their state from the status log only.
# Only an exact busy verdict reports working here, and only an exact idle
# verdict permits the status-log fallback below. Missing, malformed, stale, or
# unverified semantic state remains unknown.
if [ "$KIND" != secondmate ]; then
  BUSY_VERDICT=$(crew_busy_verdict "$BACKEND_TARGET")
  case "${BUSY_VERDICT%% *}" in
    busy) emit working pane "harness busy (${BUSY_VERDICT#* })" ;;
    idle) ;;
    *)
      # Opt-in (config/done-head-latch, docs/configuration.md): without it the
      # unknown pane verdict stops here, exactly as before.
      if [ -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/done-head-latch" ]; then
        # Codex is unclassified by design (bin/fm-busy-lib.sh's Codex
        # negotiation), so its pane can never read idle. A ship done: needs no
        # pane verdict: the named-head gate proves it on its own and latches a
        # local-only head. Only a claim that gate proves reads done, naming the
        # unverified pane; any other line keeps the unknown pane reading.
        # The pane cannot show a worker that resumed after done:, so the claim
        # is judged only while the worktree is clean and the done: line is
        # still the log's last line; otherwise nothing is gated or latched.
        if [ "$BUSY_VERDICT" = "unknown codex-unverified" ] \
          && fm_dod_should_gate_ship_done "$KIND" "$(meta_value mode)" "$LOG_LINE"; then
          if [ -n "$(git -C "$WT" status --porcelain 2>/dev/null)" ] \
            || [ "$(awk 'NF { l = $0 } END { print l }' "$LOG" 2>/dev/null)" != "$LOG_LINE" ]; then
            emit unknown pane "harness state unavailable ($BUSY_VERDICT)${SEP}work resumed after done"
          fi
          if DONE_REFUSAL=$(fm_dod_accept_ship_done "$KIND" "$(meta_value mode)" "$WT" "$(meta_value project)" "$LOG_LINE" "$STATE" "$ID" "$META"); then
            emit "done" status-log "$(status_line_note "$LOG_LINE")${SEP}harness state unavailable ($BUSY_VERDICT)"
          fi
          emit unknown pane "harness state unavailable ($BUSY_VERDICT)${SEP}done claim refused: $DONE_REFUSAL"
        fi
      fi
      emit unknown pane "harness state unavailable ($BUSY_VERDICT)"
      ;;
  esac
fi

# Fall back to the resolved status declaration, but ONLY when its verb maps to a real
# run-state. A decision-closing event - resolved: (fm-classify-lib.sh's
# FM_CLASSIFY_RESOLVE_VERB), and any future decision-only sibling - is NOT a state:
# it exists solely to CLOSE a keyed decision in the durable fold, so a trailing
# resolved: must never become the current state or leak its resolution prose as the
# detail. Skipping it lets a just-resolved idle crew (typically a secondmate, which
# has no busy check above) fall through to the idle default instead of rendering
# `unknown` with the resolution note as `doing`. map_log_state is the single owner of
# the verb->state mapping (including the configurable paused verb), so reusing its
# `unknown` verdict as the "not a state" test needs no second verb list here.
if [ -n "$LOG_VERB" ]; then
  if [ "$LOG_VERB" = "done" ]; then
    emit_ship_status_done
  fi
  LOG_STATE=$(map_log_state "$LOG_LINE")
  if [ "$LOG_STATE" != unknown ]; then
    emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")"
  fi
fi

emit unknown none "no current-state source available"
