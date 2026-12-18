#!/usr/bin/env bash
# tests/fm-watch-triage.test.sh - the always-on wake triage built into
# bin/fm-watch.sh and the shared classifier (bin/fm-classify-lib.sh). The watcher
# now absorbs the benign majority of wakes in bash and exits ONLY on an actionable
# wake, so firstmate's LLM re-arms once per actionable event instead of once per
# wake. These tests cover the classifier predicates as pure functions, then drive
# a real fm-watch.sh subprocess to assert the behavioral contract:
# provably-working no-verb wakes absorbed (no exit, no queue entry, suppressor
# advanced, beacon fresh), stopped-crew no-verb wakes surfaced (queue + exit),
# provably-working stale panes absorbed-then-escalated past the threshold,
# terminal-looking stale status lines overridden by an active run, the heartbeat
# backstop fail-safe, and afk coherence (no double-triage while the away-mode
# daemon owns supervision).
#
# Declared-wait and pause rechecks live in fm-watch-triage-pause.test.sh;
# wedge-threshold deferrals live in fm-watch-triage-wedge-defer.test.sh;
# busy-pane, TERM, write-deferral, procevent, heartbeat/afk, and exit-picker
# cases live in fm-watch-triage-busy.test.sh.
# Shared fixtures live in tests/watch-triage-helpers.sh.
#
# Daemon-side classification/injection lives in fm-daemon.test.sh; watcher/lock
# liveness in fm-watcher-lock.test.sh; the durable-queue safety matrix in
# fm-wake-queue.test.sh.
#
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"
# shellcheck source=tests/rex-fake-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/rex-fake-fixture.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-triage-tests)

test_status_span_actionable_classifier() {
  local dir state offset
  dir=$(make_case classify-signal); state="$dir/state"
  printf 'working: step 1\nworking: step 2\n' > "$state/a.status"
  status_span_has_actionable "$state/a.status" 0 && fail "benign working: span classified actionable"
  printf 'working: x\nneeds-decision: pick A or B\n' > "$state/b.status"
  status_span_has_actionable "$state/b.status" 0 || fail "captain-relevant span classified benign"
  # A failure and a merge result are captain-relevant and must always wake.
  printf 'failed: build broke on main\n' > "$state/d.status"
  status_span_has_actionable "$state/d.status" 0 || fail "a failed: line was not actionable"
  printf 'merged\n' > "$state/e.status"
  status_span_has_actionable "$state/e.status" 0 || fail "a legacy merged line was not actionable"
  # An offset past the whole log has nothing left to classify: an event already
  # classified must not re-fire on the next append.
  offset=$(size_of "$state/b.status")
  status_span_has_actionable "$state/b.status" "$offset" \
    && fail "an already-classified needs-decision re-fired from its own end offset"
  printf 'working: tidying up\n' >> "$state/b.status"
  status_span_has_actionable "$state/b.status" "$offset" \
    && fail "a routine append after a classified decision was classified actionable"
  # An unusable offset (absent, malformed, or past a truncated log) reads the
  # whole file rather than losing the events it cannot account for.
  status_span_has_actionable "$state/b.status" "" || fail "an empty offset did not read the whole log"
  status_span_has_actionable "$state/b.status" "not-a-number" || fail "a malformed offset did not read the whole log"
  status_span_has_actionable "$state/b.status" 99999 || fail "an offset past the log did not read the whole log"
  pass "status_span_has_actionable: benign absorbed, captain events surfaced, classified events not re-fired"
}

# The reported bug, at the classifier: an actionable event followed by a ROUTINE
# append must stay actionable, and must be reported as ITSELF rather than as the
# routine line that happens to sit last.
test_status_span_survives_a_later_routine_append() {
  local dir state event
  dir=$(make_case classify-masked); state="$dir/state"
  printf 'working: setup\nneeds-decision: pick A or B\nworking: still tidying the branch\n' \
    > "$state/mask.status"
  status_span_has_actionable "$state/mask.status" 0 \
    || fail "a needs-decision hidden behind a later working: line was classified routine"
  event=$(status_span_first_actionable "$state/mask.status" 0)
  [ "$event" = "needs-decision: pick A or B" ] \
    || fail "the span reported '$event' instead of the decision it found"
  # The captain-reported shape: a finished release/install reported as done and
  # then followed by routine cleanup chatter must still reach the captain.
  printf 'working: publishing\ndone: release 1.4.0 published and installed\nworking: cleaning the build dir\nnote: cache pruned\n' \
    > "$state/release.status"
  status_span_has_actionable "$state/release.status" 0 \
    || fail "a done: completion hidden behind later routine appends was classified routine"
  event=$(status_span_first_actionable "$state/release.status" 0)
  [ "$event" = "done: release 1.4.0 published and installed" ] \
    || fail "the span reported '$event' instead of the completion it found"
  # A blocker is the away-mode shape of the same masking.
  printf 'blocked: cannot reach the release host\npaused: waiting for release access\n' \
    > "$state/blocked.status"
  status_span_has_actionable "$state/blocked.status" 0 \
    || fail "a blocked: event hidden behind a current wait was classified routine"
  pass "an actionable event is not hidden by later routine appends, and is named as itself"
}

# Closure is the one thing that may retire an event inside a span, and only
# through status_open_decisions' own open/closed rule.
test_status_span_respects_decision_closure() {
  local dir state event open
  dir=$(make_case classify-closure); state="$dir/state"
  printf 'needs-decision [key=api]: pick A or B\nresolved [key=api]: took A\n' > "$state/closed.status"
  status_span_has_actionable "$state/closed.status" 0 \
    && fail "a decision the same span already closed was still classified actionable"
  # Reopening the SAME key after a close must survive: the close belongs to the
  # earlier opening, not to the one that came after it.
  printf 'needs-decision [key=api]: pick A or B\nresolved [key=api]: took A\nneeds-decision: [key=api] pick A or B\n' \
    > "$state/reopened.status"
  event=$(status_span_first_actionable "$state/reopened.status" 0) \
    || fail "a decision reopened under a key that was closed earlier was classified routine"
  [ "$event" = "needs-decision: [key=api] pick A or B" ] \
    || fail "the reopened key surfaced its closed opening instead of the live reopening: $event"
  # A terminal event is never retired by a later closure line.
  printf 'failed: build broke on main\nresolved [key=api]: unrelated\n' > "$state/term.status"
  status_span_has_actionable "$state/term.status" 0 \
    || fail "a failed: event was retired by an unrelated closure"
  # A live decision must survive a NEWER closure that belongs to another key.
  printf 'needs-decision [key=api]: pick A or B\nneeds-decision [key=db]: pick a store\nresolved [key=db]: took sqlite\n' \
    > "$state/two.status"
  event=$(status_span_first_actionable "$state/two.status" 0) \
    || fail "a still-open decision was retired by a newer closure under another key"
  [ "$event" = "needs-decision [key=api]: pick A or B" ] \
    || fail "the span reported '$event' instead of the decision still open"
  printf 'needs-decision [key=pending-reply-x]: unrelated request\nworking: awaiting reconciliation\n' \
    > "$state/rejected-reserved.status"
  event=$(status_span_first_actionable "$state/rejected-reserved.status" 0) \
    || fail "a rejected reserved-key request was silently dropped"
  [ "$event" = "reconciliation-required: needs-decision [key=pending-reply-x]: unrelated request" ] \
    || fail "a rejected reserved-key request was not labeled for reconciliation: $event"
  open=$(status_open_decisions "$state/rejected-reserved.status")
  [ -z "$open" ] \
    || fail "span classification treated a rejected reserved-key request as an open decision: $open"
  pass "span classification retires closed decisions and surfaces rejected transitions for reconciliation"
}

# The same closure rule, classified from a nonzero offset: only the appended span
# is folded, so an opening's liveness is decided by the lines after it.
test_status_span_closure_from_an_offset() {
  local dir state f offset event
  dir=$(make_case classify-closure-offset); state="$dir/state"; f="$state/offset.status"
  printf 'needs-decision [key=api]: pick A or B\nworking: prototyping both\n' > "$f"
  offset=$(size_of "$f")
  printf 'resolved [key=api]: took A\nworking: shipping A\n' >> "$f"
  status_span_has_actionable "$f" "$offset" \
    && fail "a close appended for a decision opened before the span was classified actionable"
  offset=$(size_of "$f")
  printf 'needs-decision [key=db]: pick a store\nresolved [key=db]: took sqlite\nneeds-decision [key=api]: revisit A or B\nworking: waiting\n' >> "$f"
  event=$(status_span_first_actionable "$f" "$offset") \
    || fail "a decision reopened inside a span from an offset was classified routine"
  [ "$event" = "needs-decision [key=api]: revisit A or B" ] \
    || fail "classifying from an offset reported '$event' instead of the one decision still open"
  pass "span classification from an offset keeps closed decisions closed and live ones live"
}

test_malformed_seen_signature_reads_the_whole_log() {
  local dir state f marker offset
  dir=$(make_case malformed-seen); state="$dir/state"; f="$state/task.status"
  printf 'needs-decision: choose the release target\nworking: cleanup\n' > "$f"
  marker="$state/.seen-task_status"
  printf '40' > "$marker"
  offset=$(bash -c '. "$1"; fm_wake_signal_seen_size "$2" "$3"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$state" "$f")
  [ "$offset" = 0 ] \
    || fail "a digits-only malformed seen signature was accepted as an offset"
  status_span_has_actionable "$f" "$offset" \
    || fail "a malformed seen signature skipped the actionable start of the log"
  pass "a malformed seen signature causes the whole status log to be classified"
}

test_stale_is_terminal_classifier() {
  local dir state
  dir=$(make_case classify-stale); state="$dir/state"
  printf 'done: ready in branch fm/x\n' > "$state/term.status"
  stale_is_terminal "sess:fm-term" "$state" || fail "terminal stale status not classified terminal"
  fm_write_meta "$state/herdr-term.meta" "window=default:w1:p2" "backend=herdr"
  printf 'done: ready in branch fm/herdr\n' > "$state/herdr-term.status"
  stale_is_terminal "default:w1:p2" "$state" || fail "terminal herdr stale status not resolved through metadata"
  printf 'working: compiling\n' > "$state/nonterm.status"
  stale_is_terminal "sess:fm-nonterm" "$state" && fail "non-terminal stale classified terminal"
  printf 'paused: waiting on upstream PR #123 to land\nOnce it is merged I will rebase and continue.\n' > "$state/prose-pause.status"
  stale_is_terminal "sess:fm-prose-pause" "$state" && fail "prose mentioning a legacy token escalated a multi-line pause as terminal"
  status_is_paused_or_captain_held "$(last_status_line "$state/prose-pause.status")" \
    || fail "prose mentioning a legacy token hid a multi-line pause from the wait cadence"
  stale_is_terminal "sess:fm-missing" "$state" && fail "stale with no status classified terminal"
  pass "stale_is_terminal: terminal status surfaces, non-terminal and no-status are benign"
}

test_classifier_primitives() {
  local dir state open activity
  dir=$(make_case classify-primitives); state="$dir/state"
  printf 'working: a\n\ndone: b\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = "done: b" ] || fail "last_status_line did not return the last non-blank line"
  printf 'paused [corr=aaaa1111bbbb2222]: waiting for release\nMore detail: still waiting.\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = 'paused [corr=aaaa1111bbbb2222]: waiting for release' ] \
    || fail "continuation prose hid the last declared status verb"
  printf 'merged\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = merged ] || fail "legacy free-text status was lost"
  status_is_captain_relevant "done: b" || fail "done: not recognized as captain-relevant"
  status_is_captain_relevant "needs-decision [key=q1]: b" || fail "keyed needs-decision not recognized as captain-relevant"
  status_is_captain_relevant "working: b" && fail "working: wrongly recognized as captain-relevant"
  # Incident regression: free-text "merged" inside a nonterminal working: line must
  # not become captain-relevant (AFK false-terminal path).
  status_is_captain_relevant \
    "working: stage 2 setup complete on PR #74 exact source branch rebased onto merged #76; task dates preserved" \
    && fail "working: ... merged #N wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: rebased onto predecessor #76" \
    && fail "working: predecessor prose wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: PR ready checks green merged ready in branch" \
    && fail "working: free-text tokens wrongly recognized as captain-relevant"
  status_is_captain_relevant "done: PR https://x/pull/76 checks green" \
    || fail "genuine done: checks green not captain-relevant"
  status_is_terminal_verb "done: PR https://x/pull/76 checks green" \
    || fail "done: not a terminal verb"
  status_is_terminal_verb "working: rebased onto merged #76" \
    && fail "working: wrongly classed as terminal verb"
  status_is_captain_relevant "merged" || fail "legacy bare merged free-text not captain-relevant"
  status_is_captain_relevant "PR ready https://x/pull/2" \
    || fail "legacy bare PR ready free-text not captain-relevant"
  [ "$(window_to_task "sess:fm-fix-login-k3")" = "fix-login-k3" ] || fail "window_to_task did not strip session+fm- prefix"
  fm_write_meta "$state/herdr-task.meta" "window=default:w1:p2" "backend=herdr"
  [ "$(window_to_task "default:w1:p2" "$state")" = "herdr-task" ] || fail "window_to_task did not resolve opaque backend target through metadata"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" || fail "FM_CAPTAIN_RE override not honored"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "done: x" && fail "FM_CAPTAIN_RE override did not replace the default verb set"
  FM_CAPTAIN_RE='merged|custom-verb:' status_is_captain_relevant "working: rebased onto merged #76" \
    && fail "FM_CAPTAIN_RE override bypassed working: suppression"
  FM_CAPTAIN_RE='checks green|custom-verb:' status_is_captain_relevant "paused: checks green pending approval" \
    && fail "FM_CAPTAIN_RE override bypassed paused: suppression"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" \
    || fail "nonterminal suppression weakened custom bare-line behavior"
  printf 'needs-decision: should docs mention [key=prose]?\nneeds-decision [key=q1]: real choice\nresolved: docs still mention [key=q1]\nneeds-decision [key=bad key]: malformed\n' > "$state/keys.status"
  open=$(status_open_decisions "$state/keys.status")
  printf '%s' "$open" | grep -F $'q1\t' >/dev/null \
    || fail "a key token in resolved note prose closed the keyed decision"
  printf '%s' "$open" | grep -F $'prose\t' >/dev/null \
    && fail "a key token in note prose changed the decision key"
  printf '%s' "$open" | grep -F $'bad key\t' >/dev/null \
    && fail "an invalid key slug entered the open-decision set"
  cat > "$state/activity.status" <<'EOF'
working [key=phase7]: Phase 7 started
working [key=phase6]: Phase 6 started
working [key=legal]: reviewing legal dependency
done [key=phase6]: Phase 6 completed
resolved [key=phase7]: Phase 7 completed and moved to Done
paused [key=legal]: awaiting external counsel
resolved [key=legal]: legal item returned to the queue
working [key=phase8]: Phase 8 started
EOF
  activity=$(status_open_activities "$state/activity.status")
  printf '%s' "$activity" | grep -F $'phase8\tworking\tPhase 8 started' >/dev/null \
    || fail "the current keyed working phase was not retained"
  printf '%s' "$activity" | grep -F $'phase7\t' >/dev/null \
    && fail "a keyed resolved event did not close the older working phase"
  printf '%s' "$activity" | grep -F $'phase6\t' >/dev/null \
    && fail "a same-key terminal event did not supersede the older working phase"
  printf '%s' "$activity" | grep -F $'legal\t' >/dev/null \
    && fail "a keyed resolved event did not close the declared pause"
  printf 'working: legacy start\ndone: legacy completion\n' > "$state/legacy-activity.status"
  [ -z "$(status_open_activities "$state/legacy-activity.status")" ] \
    || fail "a legacy terminal event did not supersede the default working phase"
  pass "classifier primitives: keyed decisions and activity phases, captain relevance, window-to-task, and overrides"
}

# An unknown status prefix, and a known verb whose correlation token did not
# parse, must reach the supervisor as that line. Recognized verbs stay on their
# existing classification, and continuation prose must not become a prefix.
test_unrecognized_status_prefix_is_visible() {
  local dir state event continuation
  dir=$(make_case unrecognized-prefix); state="$dir/state"
  printf 'working: still on it\nparked: waiting for upstream\n' > "$state/parked.status"
  [ "$(last_status_line "$state/parked.status")" = 'parked: waiting for upstream' ] \
    || fail "parked: stayed behind the earlier working line"
  event=$(status_span_first_actionable "$state/parked.status" 0) \
    || fail "parked: produced no supervisor event"
  [ "$event" = 'parked: waiting for upstream' ] || fail "parked: was rewritten to '$event'"
  status_is_paused "$event" && fail "parked: was classified as a pause"
  status_is_terminal_verb "$event" && fail "parked: was classified as terminal"

  printf 'working: still on it\nholding: for review\n' > "$state/holding.status"
  [ "$(last_status_line "$state/holding.status")" = 'holding: for review' ] \
    || fail "holding: stayed behind the earlier working line"
  event=$(status_span_first_actionable "$state/holding.status" 0) \
    || fail "holding: produced no supervisor event"
  [ "$event" = 'holding: for review' ] || fail "holding: was rewritten to '$event'"

  printf 'working: still on it\ndone corr=deadbeef: shipped\n' > "$state/bad-token.status"
  [ "$(last_status_line "$state/bad-token.status")" = 'done corr=deadbeef: shipped' ] \
    || fail "a mismatched correlation token stayed behind the earlier working line"
  event=$(status_span_first_actionable "$state/bad-token.status" 0) \
    || fail "a mismatched correlation token produced no supervisor event"
  [ "$event" = 'done corr=deadbeef: shipped' ] || fail "mismatched token was rewritten to '$event'"
  status_is_terminal_verb "$event" && fail "a mismatched done token became a terminal verb"
  printf 'working [at=1]: still on it\nparked [at=17:00]: waiting upstream\n' > "$state/stamped-parked.status"
  [ "$(last_status_line "$state/stamped-parked.status")" = 'parked [at=17:00]: waiting upstream' ] \
    || fail "a readable stamp hid parked: behind the earlier working line"
  event=$(status_span_first_actionable "$state/stamped-parked.status" 0) \
    || fail "a readable-stamped parked: produced no supervisor event"
  [ "$event" = 'parked [at=17:00]: waiting upstream' ] || fail "stamped parked: was rewritten to '$event'"
  printf 'working [at=1]: still on it\ndone corr=deadbeef [at=17:00]: shipped\n' > "$state/stamped-bad-token.status"
  [ "$(last_status_line "$state/stamped-bad-token.status")" = 'done corr=deadbeef [at=17:00]: shipped' ] \
    || fail "a readable stamp hid a mismatched correlation token behind the earlier working line"
  event=$(status_span_first_actionable "$state/stamped-bad-token.status" 0) \
    || fail "a readable-stamped mismatched token produced no supervisor event"
  status_is_terminal_verb "$event" && fail "a readable-stamped mismatched done token became a terminal verb"
  printf 'working [at=17:00]: still on it\n' > "$state/stamped-working.status"
  status_span_has_actionable "$state/stamped-working.status" 0 \
    && fail "a readable-stamped working: became a supervisor event"
  printf 'needs-decision [key=kept]: a real decision\ndone corr=deadbeef: shipped\n' > "$state/bad-close.status"
  printf '%s' "$(status_open_decisions "$state/bad-close.status")" | grep -F $'kept\t' >/dev/null \
    || fail "a mismatched done token closed a real decision"

  printf 'needs-decision corr=: choose A or B\n' > "$state/missing-token.status"
  event=$(status_span_first_actionable "$state/missing-token.status" 0) \
    || fail "a missing correlation token produced no supervisor event"
  [ "$event" = 'needs-decision corr=: choose A or B' ] || fail "missing token was rewritten to '$event'"
  [ -z "$(status_open_decisions "$state/missing-token.status")" ] \
    || fail "a missing correlation token opened a decision"

  printf 'corr=deadbeef needs-decision [key=ahead]: token first\n' > "$state/token-first.status"
  event=$(status_span_first_actionable "$state/token-first.status" 0) \
    || fail "a token-first line produced no supervisor event"
  [ "$event" = 'corr=deadbeef needs-decision [key=ahead]: token first' ] \
    || fail "token-first line was rewritten to '$event'"
  [ -z "$(status_open_decisions "$state/token-first.status")" ] \
    || fail "a token-first line opened a decision"

  printf 'working: still on it\n' > "$state/working.status"
  status_span_has_actionable "$state/working.status" 0 \
    && fail "working: became a supervisor event"
  printf 'paused: waiting on the upstream release\nMore detail: still waiting.\n' > "$state/prose.status"
  [ "$(last_status_line "$state/prose.status")" = 'paused: waiting on the upstream release' ] \
    || fail "continuation prose hid the paused declaration"
  status_is_paused "$(last_status_line "$state/prose.status")" \
    || fail "continuation prose cleared the pause classification"
  status_span_has_actionable "$state/prose.status" 0 \
    && fail "a paused declaration or its continuation became a supervisor event"
  for continuation in 'https://github.com/o/r/pull/12' 'Reason: upstream is slow' \
    'Note: see above' 'e.g.: the release notes' '10:30 retry scheduled'; do
    printf 'paused: waiting on the upstream release\n%s\n' "$continuation" > "$state/paused-cont.status"
    [ "$(last_status_line "$state/paused-cont.status")" = 'paused: waiting on the upstream release' ] \
      || fail "continuation '$continuation' hid the paused declaration"
    status_is_paused "$(last_status_line "$state/paused-cont.status")" \
      || fail "continuation '$continuation' cleared the pause classification"
    status_span_has_actionable "$state/paused-cont.status" 0 \
      && fail "continuation '$continuation' after paused: became a supervisor event"
    printf 'working: opened PR\n%s\n' "$continuation" > "$state/working-cont.status"
    [ "$(last_status_line "$state/working-cont.status")" = 'working: opened PR' ] \
      || fail "continuation '$continuation' hid the working declaration"
    status_span_has_actionable "$state/working-cont.status" 0 \
      && fail "continuation '$continuation' after working: became a supervisor event"
  done
  printf 'done: shipped\n' > "$state/done.status"
  event=$(status_span_first_actionable "$state/done.status" 0) \
    || fail "done: stopped reaching the supervisor"
  [ "$event" = 'done: shipped' ] || fail "done: was rewritten to '$event'"
  status_is_terminal_verb "$event" || fail "done: stopped being terminal"
  printf 'note: for the record\n' > "$state/note.status"
  status_span_has_actionable "$state/note.status" 0 \
    && fail "note: became a supervisor event"
  status_is_captain_relevant 'merged' || fail "legacy merged free-text stopped being captain-relevant"

  (
    export FM_CLASSIFY_PAUSED_VERB=holding
    printf 'holding: for the upstream release\n' > "$state/renamed-pause.status"
    status_is_paused "$(last_status_line "$state/renamed-pause.status")" \
      || fail "an overridden pause verb was treated as unrecognized"
    status_span_has_actionable "$state/renamed-pause.status" 0 \
      && fail "an overridden pause verb became a supervisor event"
    return 0
  ) || fail "an overridden pause verb was treated as unrecognized"

  pass "unrecognized status prefixes are visible and recognized prefixes are unchanged"
}

# crew_is_provably_working: the absorb-only-when-provably-working predicate. It is
# benign (absorb) ONLY when fm-crew-state.sh reports the crew as working from an
# actively-running pipeline step (source run-step) or a busy pane (source pane);
# everything else - a stale working: status-log line, a finished/parked/failed run,
# an unknown/torn-down crew, or an empty id - is NOT provable, so it surfaces. The
# fake fm-crew-state.sh (FM_CREW_STATE_BIN) returns a canned verdict per case.
test_crew_is_provably_working_classifier() {
  local dir fakebin
  dir=$(make_case provably-working); fakebin="$dir/fakebin"
  # Point the predicate at this case's hermetic fake and drive its verdict per case.
  # export marks the var for the fake subprocess; it is unset again at the end so it
  # cannot leak into a later test (every behavioral test sets its own verdict anyway).
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  crew_is_provably_working a || fail "active run-step not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  crew_is_provably_working a || fail "busy pane not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  ! crew_is_provably_working a || fail "stale status-log working: treated as provably working"
  FM_FAKE_CREW_STATE='state: done · source: run-step · checks green'
  ! crew_is_provably_working a || fail "finished run treated as provably working"
  FM_FAKE_CREW_STATE='state: parked · source: run-step · parked at review'
  ! crew_is_provably_working a || fail "parked run treated as provably working"
  FM_FAKE_CREW_STATE='state: failed · source: run-step · run failed'
  ! crew_is_provably_working a || fail "failed run treated as provably working"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  ! crew_is_provably_working a || fail "unknown crew treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: run-step · x'
  ! crew_is_provably_working "" || fail "empty id treated as provably working"
  unset FM_FAKE_CREW_STATE
  pass "crew_is_provably_working: only working+run-step/pane is provable; idle/finished/parked/failed/unknown surface"
}

# status_is_paused: the shared pause verb test both consumers read (so neither
# hardcodes the literal). Matches only the verb before the first colon, so a reason
# that merely mentions "paused" does not false-match, and a genuine blocker stays a
# blocker.
test_status_is_paused_classifier() {
  status_is_paused 'paused: holding for the upstream release' || fail "paused verb not recognized"
  status_is_paused '  paused:   waiting on a rate-limit reset' || fail "leading-space paused verb not recognized"
  status_is_paused 'blocked: the build is paused upstream' && fail "a blocked line mentioning paused false-matched"
  status_is_paused 'working: paused the animation loop' && fail "a working line mentioning paused false-matched"
  status_is_paused 'done: shipped' && fail "done classified as paused"
  status_is_paused '' && fail "empty line classified as paused"
  # A pause is deliberately NOT captain-relevant: it is a stop-nagging signal, not
  # work to keep surfacing.
  status_is_captain_relevant 'paused: holding for the upstream release' && fail "paused is captain-relevant (should not be)"
  status_is_paused_or_captain_held 'paused: holding for the upstream release' \
    || fail "declared pause not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'captain-held [key=route]: tracked by task-decision-route' \
    || fail "captain-held transfer not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'resolved [key=route]: captain answered' \
    && fail "resolved decision remained classed as captain-held"
  # The two declarations share one cadence but block on different humans, so the
  # combined predicate cannot be the only discriminator: a recheck has to know which
  # verb it is naming.
  status_is_captain_held 'captain-held [key=route]: tracked by task-decision-route' \
    || fail "captain-held verb not recognized"
  status_is_captain_held 'paused: holding for the upstream release' \
    && fail "a declared pause matched the captain-held verb"
  status_is_captain_held 'working: the captain-held backlog item is next' \
    && fail "a working line mentioning captain-held false-matched"
  status_is_captain_held '' && fail "empty line classified as captain-held"
  pass "status_is_paused: only the leading paused verb matches, paused is not captain-relevant, and the two declared-wait verbs stay separable"
}

# crew_absorb_class: the single fm-crew-state.sh read that returns BOTH absorb
# reasons - working (active run/busy pane), paused (declared external wait), or none
# (surface it) - so the watcher's stale path gets both for one bounded call.
# crew_is_paused delegates to it exactly as crew_is_provably_working does.
test_crew_absorb_class_classifier() {
  local dir fakebin
  dir=$(make_case absorb-class); fakebin="$dir/fakebin"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  [ "$(crew_absorb_class a)" = working ] || fail "active run-step not classed working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  [ "$(crew_absorb_class a)" = working ] || fail "busy pane not classed working"
  FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting upstream'
  [ "$(crew_absorb_class a)" = paused ] || fail "declared pause not classed paused"
  crew_is_paused a || fail "crew_is_paused did not recognize a paused verdict"
  ! crew_is_provably_working a || fail "a paused crew was treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  [ "$(crew_absorb_class a)" = none ] || fail "stale working: status-log classed absorbable"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  [ "$(crew_absorb_class a)" = none ] || fail "unknown crew classed absorbable"
  ! crew_is_paused a || fail "unknown crew classed paused"
  [ "$(crew_absorb_class "")" = none ] || fail "empty id not classed none"
  unset FM_FAKE_CREW_STATE
  pass "crew_absorb_class: working/paused/none from one read; crew_is_paused and crew_is_provably_working agree"
}

# The wedge detector's third liveness input: writes inside the crew's own recorded
# worktree. Every negative outcome must report "no evidence" so the caller keeps
# its existing escalation schedule, and a supervisor-side git read (which touches
# .git, never tracked files) must not be able to fake a positive.
test_crew_worktree_written_since_classifier() {
  local dir state anchor wt home statedir_wt
  dir=$(make_case classify-worktree-writes); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"; home="$dir/mate-home"; statedir_wt="$dir/wt-with-state"
  mkdir -p "$wt/src" "$wt/.git/objects"
  printf 'old\n' > "$wt/src/existing.c"
  set_mtime "$(( $(date +%s) - 300 ))" "$wt/src/existing.c"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"

  # No recorded worktree at all: absence of evidence, never a positive.
  printf 'window=test:fm-a\nkind=ship\n' > "$state/a.meta"
  ! crew_worktree_written_since a "$state" "$anchor" \
    || fail "a task with no recorded worktree reported write evidence"
  # Recorded but gone (torn down): still no evidence.
  printf 'window=test:fm-b\nkind=ship\nworktree=%s\n' "$dir/missing" > "$state/b.meta"
  ! crew_worktree_written_since b "$state" "$anchor" \
    || fail "a torn-down worktree reported write evidence"
  # Present, but nothing written since the anchor.
  printf 'window=test:fm-c\nkind=ship\nworktree=%s\n' "$wt" > "$state/c.meta"
  ! crew_worktree_written_since c "$state" "$anchor" \
    || fail "a quiet worktree reported write evidence"
  # A missing anchor cannot be compared against: no evidence.
  ! crew_worktree_written_since c "$state" "$state/absent-anchor" \
    || fail "a missing anchor reported write evidence"
  # Only .git churn (what firstmate's own read-only git commands touch): pruned.
  printf 'pack\n' > "$wt/.git/objects/fresh"
  printf 'ref\n' > "$wt/.git/index"
  ! crew_worktree_written_since c "$state" "$anchor" \
    || fail ".git churn alone reported write evidence (a supervisor read could fake liveness)"
  # A real file written after the anchor: positive evidence.
  printf 'new\n' > "$wt/src/new.c"
  crew_worktree_written_since c "$state" "$anchor" \
    || fail "a file written after the anchor was not reported as write evidence"
  # An empty id is never evidence.
  ! crew_worktree_written_since "" "$state" "$anchor" || fail "an empty id reported write evidence"

  # A secondmate records a provisioned firstmate home, not a code tree, and such a
  # home supervises itself: its own watcher beacon, pane hashes, and heartbeats keep
  # its state/ churning whether or not the mate produced anything.
  mkdir -p "$home/state"
  printf 'sm-classify-1\n' > "$home/.fm-secondmate-home"
  printf 'beat\n' > "$home/state/.last-watcher-beat"
  printf 'window=remote:sm\nkind=secondmate\nworktree=%s\n' "$home" > "$state/sm.meta"
  ! crew_worktree_written_since sm "$state" "$anchor" \
    || fail "a secondmate's own home supervision churn reported crew write evidence"
  # The home marker alone is enough, even when the record does not say secondmate.
  printf 'window=test:fm-sm2\nkind=ship\nworktree=%s\n' "$home" > "$state/sm2.meta"
  ! crew_worktree_written_since sm2 "$state" "$anchor" \
    || fail "a marked firstmate home reported crew write evidence"
  # But an ordinary worktree that merely holds a directory named state is real
  # work: only the home is excluded, never a source directory of that name.
  mkdir -p "$statedir_wt/state"
  printf 'machine\n' > "$statedir_wt/state/machine.go"
  printf 'window=test:fm-d\nkind=ship\nworktree=%s\n' "$statedir_wt" > "$state/d.meta"
  crew_worktree_written_since d "$state" "$anchor" \
    || fail "a source directory named state was hidden from the write probe"
  pass "crew_worktree_written_since: real writes are evidence; no worktree, no anchor, quiet trees, .git churn and a mate's own home are not"
}

# FM_WORKTREE_WRITE_PRUNE is a skip list, so clearing it skips nothing and is the
# obvious way to widen the probe to the whole depth-bounded tree. An empty list must
# therefore widen the walk rather than report no evidence at all, which would
# quietly cost the wedge detector its third liveness input on a home that cleared
# the knob to get more coverage, not less.
test_empty_write_prune_widens_the_probe() {
  local dir state anchor wt saved
  dir=$(make_case classify-empty-write-prune); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"
  mkdir -p "$wt/src" "$wt/.git"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"
  printf 'window=test:fm-e\nkind=ship\nworktree=%s\n' "$wt" > "$state/e.meta"
  saved=$FM_WORKTREE_WRITE_PRUNE
  FM_WORKTREE_WRITE_PRUNE=''
  # A quiet tree is still no evidence, so the caller's schedule is untouched.
  ! crew_worktree_written_since e "$state" "$anchor" \
    || fail "an empty prune list reported write evidence for a quiet worktree"
  printf 'new\n' > "$wt/src/new.c"
  crew_worktree_written_since e "$state" "$anchor" \
    || fail "an empty prune list disabled the probe instead of widening it"
  # Widened means nothing is skipped, including what the default list prunes.
  set_mtime "$(( $(date +%s) - 900 ))" "$wt/src/new.c"
  printf 'pack\n' > "$wt/.git/index"
  crew_worktree_written_since e "$state" "$anchor" \
    || fail "an empty prune list still skipped a directory the default list prunes"
  # Restoring the default prunes .git again, so a supervisor's own read-only git
  # command still cannot fake liveness.
  FM_WORKTREE_WRITE_PRUNE=$saved
  ! crew_worktree_written_since e "$state" "$anchor" \
    || fail "the default prune list stopped keeping .git out of the probe"
  pass "an empty FM_WORKTREE_WRITE_PRUNE widens the probe to the whole depth-bounded tree instead of disabling it"
}

# The same widening, reached the way a home actually configures it: through the
# process ENVIRONMENT, not an in-process assignment made after the library was
# sourced. An empty exported value must survive as empty, because defaulting it with
# the colon form reads "explicitly cleared" as "never set" and hands the default skip
# list straight back to the one home that asked for a wider walk.
# shellcheck disable=SC2016 # single quotes are deliberate: the library path, state dir, and anchor expand inside the bash -c child, not here
test_empty_write_prune_from_the_environment_widens_the_probe() {
  local dir state anchor wt
  dir=$(make_case classify-empty-write-prune-env); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"
  mkdir -p "$wt/.git/objects"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"
  printf 'window=test:fm-wenv\nkind=ship\nworktree=%s\n' "$wt" > "$state/wenv.meta"
  # The one thing written since the anchor sits exactly where the DEFAULT list prunes.
  printf 'pack\n' > "$wt/.git/objects/fresh"
  env -u FM_WORKTREE_WRITE_PRUNE \
    bash -c '. "$1"; crew_worktree_written_since wenv "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    && fail "the default skip list let .git churn count as write evidence"
  FM_WORKTREE_WRITE_PRUNE='' \
    bash -c '. "$1"; crew_worktree_written_since wenv "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    || fail "an empty FM_WORKTREE_WRITE_PRUNE in the environment fell back to the default skip list instead of widening the probe"
  pass "an empty FM_WORKTREE_WRITE_PRUNE exported into the environment prunes nothing, widening the probe"
}

# The probe's walk runs synchronously inside the poll that was about to escalate, so
# it must be wall-clock bounded: -xdev keeps it out of a nested mount, but a worktree
# root that is ITSELF on a hung mount would otherwise stall the very supervisor that
# exists to notice a wedge. A fake find that never returns in time stands in for that
# mount. Hitting the bound must read as NO evidence, exactly like every other
# negative outcome, so the caller's escalation schedule is untouched.
test_worktree_write_probe_is_wall_clock_bounded() {
  local dir state anchor wt slowbin fastbin started elapsed
  dir=$(make_case classify-write-probe-bound); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"; slowbin="$dir/slowbin"; fastbin="$dir/fastbin"
  mkdir -p "$wt/src" "$slowbin" "$fastbin"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"
  printf 'window=test:fm-slow\nkind=ship\nworktree=%s\n' "$wt" > "$state/slow.meta"
  # Both stand-ins report the same hit; only one of them takes longer than the bound
  # to do it, so the prompt one shows what a positive outcome looks like and the
  # bounded assertion below cannot pass merely because the fake failed.
  cat > "$fastbin/find" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$1/hit"
SH
  cat > "$slowbin/find" <<'SH'
#!/usr/bin/env bash
set -u
sleep 30
printf '%s\n' "$1/hit"
SH
  chmod +x "$fastbin/find" "$slowbin/find"
  PATH="$fastbin:$PATH" \
    bash -c '. "$1"; crew_worktree_written_since slow "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    || fail "a walk that reported a hit inside its bound was not read as write evidence"
  started=$(date +%s)
  PATH="$slowbin:$PATH" FM_WORKTREE_WRITE_TIMEOUT=1 \
    bash -c '. "$1"; crew_worktree_written_since slow "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    && fail "a walk that outlived its bound was reported as write evidence"
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -lt 10 ] \
    || fail "the worktree write probe was not wall-clock bounded: one walk held the caller for ${elapsed}s"
  pass "the worktree write probe is wall-clock bounded, and hitting the bound reads as no write evidence"
}

# signal_crew_provably_working: a no-verb "signal:" wake is benign ONLY when EVERY
# task it references is provably working; if any crew has stopped, or no task can be
# resolved, it surfaces. Files map to ids by stripping .status / .turn-ended.
test_signal_crew_provably_working_classifier() {
  local dir fakebin state
  dir=$(make_case signal-provably-working); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE_a='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_b='state: done · source: run-step · run passed'
  signal_crew_provably_working "$state/a.status" "$state/a.turn-ended" \
    || fail "a single provably-working crew (status+turn-end) was not benign"
  ! signal_crew_provably_working "$state/a.status" "$state/b.turn-ended" \
    || fail "a coalesced batch including a stopped crew was treated as benign"
  ! signal_crew_provably_working "$state/b.turn-ended" \
    || fail "a stopped crew's bare turn-end was treated as benign"
  ! signal_crew_provably_working "$state/a.meta" \
    || fail "a non-signal file resolved to a benign verdict"
  ! signal_crew_provably_working \
    || fail "an empty signal file list was treated as benign"
  unset FM_FAKE_CREW_STATE_a FM_FAKE_CREW_STATE_b
  pass "signal_crew_provably_working: benign only when every referenced crew is provably working"
}

abort_absorb_case() {  # <name> <run-status> <run-error> <busy-state> <busy-ts> <flag:on|off> [crew-state-line] [harness] [busy-source]
  local dir state wt harness=${8:-claude} source=${9:-claude-hook}
  dir=$(make_case "$1"); state="$dir/state"; wt="$dir/wt"
  mkdir -p "$wt" "$dir/nm" "$dir/config"
  python3 -I -c '
import sqlite3, sys
db = sqlite3.connect(sys.argv[1] + "/state.sqlite")
db.execute("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT, error TEXT, updated_at INTEGER)")
db.execute("INSERT INTO runs VALUES (?, ?, ?, ?)", ("01ABORT", sys.argv[2], sys.argv[3], 1000))
db.commit()
' "$dir/nm" "$2" "$3"
  printf 'worktree=%s\nkind=ship\nharness=%s\nwindow=%%1\n' "$wt" "$harness" > "$state/abort.meta"
  printf 'gen1\n' > "$state/abort.busy-gen"
  printf 'v1 gen=gen1 seq=1 state=%s source=%s event=prompt ts=%s\n' "$4" "$source" "$5" > "$state/abort.busy-state"
  [ "$6" = on ] && : > "$dir/config/turnend-abort-absorb"
  export NM_HOME="$dir/nm" STATE="$state" CONFIG="$dir/config"
  export FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE_abort="${7:-state: failed · source: run-step · run failed · run: 01ABORT}"
}

abort_absorb_cleanup() {
  unset NM_HOME STATE CONFIG FM_FAKE_CREW_STATE_abort
}

test_aborted_run_superseded_by_busy_verdict() {
  abort_absorb_case abort-off cancelled 'cancelled: aborted by user' busy 2000 off
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag off: an aborted run's turn-end was absorbed"
  abort_absorb_case abort-on cancelled 'cancelled: aborted by user' busy 2000 on
  signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: aborted run with a newer busy verdict was not absorbed"
  abort_absorb_case abort-gate-abort failed 'step review: aborted by user' busy 2000 on
  signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a run failed by a gate abort without a reason was not absorbed"
  abort_absorb_case abort-gate-abort-reason failed 'step test: aborted by user: wrong approach' busy 2000 on
  signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a run failed by a gate abort with a reason was not absorbed"
  abort_absorb_case abort-failed-cancel-text failed 'cancelled: aborted by user' busy 2000 on
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a failed run carrying the cancel error text was absorbed"
  abort_absorb_case abort-failed-substring failed 'step review failed: aborted by user' busy 2000 on
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: an abort phrase that is not the whole error was absorbed"
  abort_absorb_case abort-superseded cancelled 'cancelled: superseded by new push' busy 2000 on
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a run cancelled by a new push was absorbed"
  abort_absorb_case abort-older cancelled 'cancelled: aborted by user' busy 900 on
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a busy verdict older than the abort was absorbed"
  abort_absorb_case abort-equal cancelled 'cancelled: aborted by user' busy 1000 on
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a busy verdict at the abort instant was absorbed"
  abort_absorb_case abort-idle cancelled 'cancelled: aborted by user' idle 2000 on
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: an idle verdict was absorbed"
  abort_absorb_case abort-unknown cancelled 'cancelled: aborted by user' unknown 2000 on
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: an unknown verdict was absorbed"
  abort_absorb_case abort-genuine failed 'step review failed' busy 2000 on
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a genuinely failed run was absorbed"
  abort_absorb_case abort-stale-gen cancelled 'cancelled: aborted by user' busy 2000 on
  printf 'other\n' > "$STATE/abort.busy-gen"
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a busy record from another incarnation was absorbed"
  abort_absorb_case abort-no-run-id cancelled 'cancelled: aborted by user' busy 2000 on \
    'state: failed · source: run-step · run failed'
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a verdict naming no run was absorbed"
  abort_absorb_case abort-respawn-seed cancelled 'cancelled: aborted by user' busy 2000 on '' grok fm-spawn
  ! signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a respawn-seeded fm-spawn busy record the classifier does not trust was absorbed"
  abort_absorb_case abort-respawn-seed-trusted cancelled 'cancelled: aborted by user' busy 2000 on '' claude fm-spawn
  signal_crew_provably_working "$STATE/abort.turn-ended" \
    || fail "flag on: a trusted fm-spawn busy verdict newer than the abort was not absorbed"
  abort_absorb_cleanup
  pass "an aborted run is superseded by a newer busy verdict only under the opt-in flag"
}

test_secondmate_status_routine_absorbed_routed_surfaced_classifier() {
  local dir fakebin state line
  dir=$(make_case secondmate-signal-classify); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE_sm='state: working · source: run-step · running'
  printf 'kind=secondmate\n' > "$state/sm.meta"
  # Unmarked routine progress from a PROVABLY working mate absorbs like any crew.
  printf 'working: step 2 of 5\npaused [at=1]: waiting on CI\n' > "$state/sm.status"
  signal_crew_provably_working "$state/sm.status" \
    || fail "a working secondmate's routine working/paused progress was not absorbed"
  signal_crew_provably_working "$state/sm.turn-ended" \
    || fail "a working secondmate's bare turn-end lost its ordinary absorb"
  # A terminal outcome surfaces even from a healthy mate: an unmarked resolved:
  # line self-closing a decision must still wake the primary.
  printf 'working: routine\nresolved: took A\n' > "$state/sm.status"
  ! signal_crew_provably_working "$state/sm.status" \
    || fail "a healthy secondmate's unmarked resolved: line was absorbed as routine progress"
  # Parent-directed content surfaces regardless of busy evidence: decisions,
  # blockers, terminal outcomes, notes, correlation-marked lines (both forms the
  # fleet writes), and any verb the classifier does not know.
  for line in 'needs-decision [key=k2]: pick one' 'blocked [key=k3]: need access' \
      'done [at=1]: shipped' 'failed [at=1]: broke' 'note: routed reply for the parent' \
      'resolved corr=0123456789abcdef [key=k4]: answered' \
      'working [corr=0123456789abcdef]: mirrored remote line' \
      'shrug: an unknown verb'; do
    printf 'working: routine\n%s\nworking: routine again\n' "$line" > "$state/sm.status"
    ! signal_crew_provably_working "$state/sm.status" \
      || fail "a busy secondmate's '$line' was absorbed as routine progress"
  done
  # Routine progress from a mate that is NOT provably working still surfaces.
  export FM_FAKE_CREW_STATE_sm='state: unknown · source: none · idle worker'
  printf 'working: step 3 of 5\n' > "$state/sm.status"
  ! signal_crew_provably_working "$state/sm.status" \
    || fail "an unproven secondmate's routine progress was absorbed"
  # An ordinary crewmate keeps the plain provably-working rule: the marker and
  # verb read is keyed on recorded kind, not on task naming or content guessing.
  export FM_FAKE_CREW_STATE_crew='state: working · source: run-step · running'
  printf 'kind=ship\n' > "$state/crew.meta"
  printf 'working: progress\n' > "$state/crew.status"
  signal_crew_provably_working "$state/crew.status" \
    || fail "the secondmate rule leaked onto an ordinary crewmate status"
  unset FM_FAKE_CREW_STATE_sm FM_FAKE_CREW_STATE_crew
  pass "a secondmate's unmarked routine progress absorbs when provably working; routed, terminal, note, marked, and unknown lines surface"
}

test_signal_paths_checkpoint_between_workers() {
  local dir state count_file
  dir=$(make_case signal-checkpoints); state="$dir/state"; count_file="$dir/checkpoints"
  : > "$count_file"
  printf 'window=sb:fm-a\nkind=ship\n' > "$state/a.meta"
  printf 'window=sb:fm-b\nkind=ship\n' > "$state/b.meta"
  : > "$state/a.status"; : > "$state/b.status"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-watch.sh"
    STATE="$state"; CONFIG="$dir/config"; mkdir -p "$CONFIG"
    : > "$CONFIG/turnend-churn-absorb"
    # shellcheck disable=SC2034 # Read by the sourced watcher.
    TURNEND_CHURN_ABSORB_SECS=60
    # shellcheck disable=SC2329 # Runtime override called by the sourced watcher.
    watcher_checkpoint() { printf 'x\n' >> "$count_file"; }
    # shellcheck disable=SC2329 # Runtime override called by the sourced watcher.
    crew_is_provably_working() { return 0; }
    signal_crew_provably_working "$state/a.status" "$state/b.status" \
      || fail "the signal classifier rejected provably working workers"
    : > "$state/a.turn-ended"; : > "$state/b.turn-ended"
    printf '%s' '00000000000000000000000000000000' > "$state/.hash-$(window_key sb:fm-a)"
    printf '%s' '11111111111111111111111111111111' > "$state/.hash-$(window_key sb:fm-b)"
    # shellcheck disable=SC2034,SC2329 # Runtime override called by the sourced watcher, which reads WATCHER_CAPTURE.
    watcher_capture() { WATCHER_CAPTURE='new pane'; }
    # shellcheck disable=SC2329 # Runtime override called by the sourced watcher.
    wedge_episode_end() { return 0; }
    # shellcheck disable=SC2329 # Runtime override called by the sourced watcher.
    crew_is_provably_working() { return 1; }
    signal_turnend_panes_churned "$state/a.turn-ended" "$state/b.turn-ended" \
      || fail "the churn classifier rejected churning workers"
  ) || fail "signal checkpoint regression setup failed"
  [ "$(wc -l < "$count_file" | tr -d ' ')" = 3 ] \
    || fail "expected checkpoints between workers in each signal phase"
  pass "signal paths checkpoint between workers"
}

# --- benign wakes are absorbed ONLY when the crew is provably working ---------

test_provably_working_signal_absorbed() {
  local dir state fakebin out status_file pid
  dir=$(make_case provably-working-signal); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # The crew's pipeline is in an actively-running step: positive evidence it is
  # still working, so a no-verb working: signal is absorbed (the original low-churn
  # case during a long validation).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a working: signal whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working signal printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working signal enqueued a durable wake record"
  [ -s "$state/.seen-task_status" ] || fail "provably-working signal did not advance its .seen-* suppressor"
  [ -e "$state/.last-watcher-beat" ] || fail "watcher beacon was not touched while absorbing"
  reap "$pid"
  pass "a no-verb signal whose crew is provably working is absorbed (no exit, no queue, suppressor advanced, beacon present)"
}

test_turn_ended_provably_working_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case turn-ended-working); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  : > "$state/task.turn-ended"
  # A busy pane is the second form of positive evidence (covers a queued
  # continuation right after the turn-end).
  export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a turn-end whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working turn-end printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working turn-end enqueued a durable wake record"
  reap "$pid"
  pass "a bare turn-end whose crew is provably working (busy pane) is absorbed"
}

# --- a no-verb signal whose crew is NOT provably working SURFACES -------------
# This is the swallowed-finish fix: a crew that finished (or stopped and waits)
# reports its final turn-end with no captain-relevant status and no running
# pipeline, so the wake must surface instead of being absorbed.

test_turn_ended_not_working_surfaced() {
  local dir state fakebin out drain_out pid
  dir=$(make_case turn-ended-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  : > "$state/task.turn-ended"
  # No running pipeline, no busy pane: the crew has stopped (e.g. it finished via
  # an interactive menu and wrote no done: status). Default unknown verdict.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a turn-end whose crew is not provably working"
  grep -F "signal: $state/task.turn-ended" "$out" >/dev/null || fail "watcher did not print the surfaced turn-end signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/task.turn-ended" >/dev/null || fail "surfaced turn-end was not queued"
  pass "a bare turn-end whose crew is not provably working is surfaced (the swallowed-finish fix)"
}

# --- bare turn-end, unverifiable harness: pane churn is the third proof --------
# A harness whose semantic busy state has no verified source (codex) can never
# report working, so the two proofs above are unreachable for it and EVERY worker
# turn boundary woke firstmate. Pane content that changed since the previous poll
# is harness-independent positive evidence the crew is still executing - the same
# liveness input the stale backbone already trusts - so a bare turn-end from a
# churning pane is benign. The pane going quiet afterwards is still caught by that
# backbone, which is why this widens the proof rather than bounding the wake rate.

# The pane-churn turn-end absorb is opt-in per home, so every case that exercises
# it (whether it expects an absorb or one of the guards that must still surface)
# points the watcher at a case-local config dir holding the flag. A case that must
# NOT have it points at an empty one, so no developer's real config can leak in.
churn_config() {  # <dir> [off]
  local cfg="$1/config"
  mkdir -p "$cfg"
  [ "${2:-}" = off ] || : > "$cfg/turnend-churn-absorb"
  printf '%s\n' "$cfg"
}

# Wait until the watcher records an absorbed wake matching <needle> in its triage
# log. 1 if the watcher exits first (i.e. it surfaced the wake instead), which is
# exactly the unfixed behavior this case exists to catch. Polls the log rather
# than a poll cycle so the assertion lands inside the FIRST poll, long before an
# unchanging fixture pane could reach the stale backbone.
wait_for_absorbed() {  # <state> <pid> <needle>
  local state=$1 pid=$2 needle=$3 i=0
  while [ "$i" -lt 100 ]; do
    grep -Fq "$needle" "$state/.watch-triage.log" 2>/dev/null && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

test_turn_ended_churning_pane_absorbed() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case turn-ended-churning); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexer"
  : > "$state/codexer.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexer.meta"
  printf 'apply_patch: writing bin/thing.sh' > "$capture_file"
  key=$(watch_window_key "$window")
  # The previous poll recorded DIFFERENT pane content, so this poll's capture is
  # churn: the crew rendered output between the two polls.
  printf '%s' "$(hash_text 'reading the brief')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  # The codex verdict verbatim: a verified dispatch adapter with no verified
  # semantic busy source, so crew_is_provably_working can never be satisfied.
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  # A slow poll leaves the first cycle's absorb assertion many ticks clear of the
  # stale backbone, which this static fixture pane would otherwise reach.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_absorbed "$state" "$pid" "absorbed benign signal:" \
    || { reap "$pid"; fail "a bare turn-end from a churning pane was not absorbed: $(cat "$out")"; }
  [ ! -s "$out" ] || fail "an absorbed churning-pane turn-end printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "an absorbed churning-pane turn-end enqueued a durable wake record"
  [ -s "$state/.churn-since-$key" ] \
    || { reap "$pid"; fail "an absorbed churning-pane turn-end did not open a bounded deferral window"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a bare turn-end from a pane that churned since the previous poll is absorbed"
}

test_turn_ended_churn_resets_prior_stale_classification() {
  local dir state fakebin out capture_file window key old_hash active_hash pid i
  dir=$(make_case turn-ended-churn-resets-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexreturned"
  : > "$state/codexreturned.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexreturned.meta"
  old_hash=$(hash_text 'idle prompt from an earlier turn')
  active_hash=$(hash_text 'rendering a new turn')
  printf 'rendering a new turn' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$old_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$old_hash" > "$state/.stale-$key"
  date +%s > "$state/.stale-since-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_absorbed "$state" "$pid" "absorbed benign signal:" \
    || { reap "$pid"; fail "a churning turn-end with prior stale state was not absorbed: $(cat "$out")"; }
  i=0
  while [ "$i" -lt 100 ] && [ "$(cat "$state/.hash-$key" 2>/dev/null || true)" != "$active_hash" ]; do
    kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "watcher exited before recording the active pane"; }
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.hash-$key" 2>/dev/null || true)" = "$active_hash" ] \
    || { reap "$pid"; fail "watcher did not record the active pane after absorbing its turn-end"; }

  # The worker stops on bytes that happened to be stale in an earlier turn.
  # This is a new quiet interval, so it must surface through ordinary staleness
  # instead of inheriting the earlier interval's wedge timer.
  printf 'idle prompt from an earlier turn' > "$capture_file"
  wait_for_exit "$pid" 100 \
    || { reap "$pid"; fail "a stopped pane matching an earlier stale render waited for the wedge timeout"; }
  grep -Fx "stale: $window" "$out" >/dev/null \
    || fail "the returned stale render did not surface through ordinary staleness"
  grep -F "possible wedge" "$out" >/dev/null \
    && fail "the returned stale render inherited the earlier quiet interval's wedge classification"
  unset FM_FAKE_CREW_STATE
  pass "pane churn starts a fresh stale-classification interval before a stopped render returns"
}

test_turn_ended_churn_resets_wedge_state_before_stale_poll() {
  local dir state fakebin out capture_file capture_count window key pid
  dir=$(make_case turn-ended-churn-resets-wedge); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; capture_count="$dir/capture.count"
  window="test:fm-codexfreshinterval"
  : > "$state/codexfreshinterval.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexfreshinterval.meta"
  printf 'rendering a new turn' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'idle output from the prior interval')" > "$state/.hash-$key"
  printf '2\n' > "$state/.wedge-escalations-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CAPTURE_COUNT_FILE="$capture_count" FM_FAKE_TMUX_CAPTURE_FAIL_AFTER=1 \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_absorbed "$state" "$pid" "absorbed benign signal:" \
    || { reap "$pid"; fail "a churning turn-end was not absorbed before the stale-path capture failed: $(cat "$out")"; }
  [ ! -e "$state/.wedge-escalations-$key" ] \
    || { reap "$pid"; fail "churn retained the prior quiet interval's wedge-escalation count"; }
  [ ! -s "$state/.wake-queue" ] \
    || { reap "$pid"; fail "the absorbed churn fixture queued an unexpected wake"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "pane churn resets prior wedge escalation state before the stale-path poll"
}

# Stock-bash regression: when every churned key already holds a fresh
# .churn-since-* marker (a second churning turn-end inside an already-open
# deferral window), the marker-creation loop expands an empty missing_keys and
# the cleanup expands an empty created_keys. Under `set -u`, bash 3.2 aborts the
# whole watcher on an empty "${arr[@]}" where newer bash no-ops, so the absorb
# must land without re-marking the window. The macos-stock-bash CI lane runs
# this case under real /bin/bash 3.2 via FM_TEST_STOCK_BASH.
test_turn_ended_churn_existing_marker_absorbed() {
  local dir state fakebin out capture_file window key marker_since pid
  dir=$(make_case turn-ended-churn-marked); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexmarked"
  : > "$state/codexmarked.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexmarked.meta"
  printf 'apply_patch: writing bin/thing.sh' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'reading the brief')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  # The deferral window is already open from an earlier churning turn-end, so
  # this absorb finds every churned key marked and creates no marker.
  marker_since=$(date +%s)
  printf '%s\n' "$marker_since" > "$state/.churn-since-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_absorbed "$state" "$pid" "absorbed benign signal:" \
    || { reap "$pid"; fail "a churning turn-end inside an open deferral window was not absorbed: $(cat "$out")"; }
  [ ! -s "$out" ] || fail "an absorbed marked-churn turn-end printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "an absorbed marked-churn turn-end enqueued a durable wake record"
  [ "$(cat "$state/.churn-since-$key" 2>/dev/null || true)" = "$marker_since" ] \
    || { reap "$pid"; fail "an already-marked churn re-opened or lost the existing deferral window"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a churning turn-end inside an already-open deferral window is absorbed without re-marking"
}

# The safety half: the same unverifiable harness, the same fixture, but the pane
# has NOT changed since the previous poll. There is no positive evidence, so the
# wake must still surface - a stopped worker is exactly what the turn-end marker
# earns its keep detecting, and widening the proof must not cost that.
test_turn_ended_still_pane_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-still); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexstopped"
  : > "$state/codexstopped.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexstopped.meta"
  printf 'apply_patch: writing bin/thing.sh' > "$capture_file"
  key=$(watch_window_key "$window")
  # The previous poll recorded THIS pane content: nothing rendered since.
  printf '%s' "$(hash_text 'apply_patch: writing bin/thing.sh')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a bare turn-end from an unchanged pane"
  grep -F "signal: $state/codexstopped.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced still-pane turn-end signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the still-pane turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codexstopped.turn-ended" >/dev/null \
    || fail "surfaced still-pane turn-end was not queued"
  unset FM_FAKE_CREW_STATE
  pass "a bare turn-end from a pane unchanged since the previous poll still surfaces"
}

test_turn_ended_malformed_prior_hash_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-malformed-hash); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexmalformed"
  : > "$state/codexmalformed.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexmalformed.meta"
  printf 'stopped after rendering this' > "$capture_file"
  key=$(watch_window_key "$window")
  printf 'x' > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a turn-end backed by a malformed prior hash"
  grep -F "signal: $state/codexmalformed.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced malformed-hash turn-end"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the malformed-hash turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codexmalformed.turn-ended" >/dev/null \
    || fail "malformed-hash turn-end was not queued"
  unset FM_FAKE_CREW_STATE
  pass "a bare turn-end backed by a malformed prior hash surfaces"
}

# A Codex pane can be recovery-grade alive while its busy state remains
# unverified. Its first stale sight must still wake for inspection. A new render
# after that handled wake is bounded only while the pane shows progress evidence
# (its own status log or task worktree written within FM_STALE_ESCALATE_SECS);
# without it every new hash keeps surfacing, so an animated wedge stays loud.
unknown_alive_stale_case() {  # <evidence: status|worktree|none>
  local evidence=$1 dir state fakebin out capture_file window key previous wakes pid old
  dir=$(make_case "unknown-alive-stale-$evidence"); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-codexunknown"
  old=$(( $(date +%s) - 1000 ))
  printf 'unreadable long Codex turn\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=codex\nbackend=tmux\n' "$window" > "$state/codexunknown.meta"
  printf 'working: recovering source files\n' > "$state/codexunknown.status"
  if [ "$evidence" != status ]; then
    set_mtime "$old" "$state/codexunknown.status"
    mkdir -p "$dir/wt/src"
    printf 'worktree=%s\n' "$dir/wt" >> "$state/codexunknown.meta"
    : > "$dir/wt/src/old.c"; set_mtime "$old" "$dir/wt/src/old.c"
    [ "$evidence" != worktree ] || printf 'recovered\n' > "$dir/wt/src/recovered.c"
  fi
  printf '%s' "$(seen_sig "$state/codexunknown.status")" > "$state/.seen-codexunknown_status"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'unreadable long Codex turn')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  export FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" FM_FAKE_TMUX_CURRENT_COMMAND=codex
  export FM_PAUSE_RESURFACE_SECS=999

  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "[$evidence] the first unknown-but-alive stale sight did not surface"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "[$evidence] the first unknown-but-alive alarm changed its wording"
  if [ "$evidence" = none ]; then
    [ ! -e "$state/.paused-resurfaced-$key" ] || fail "[none] an alarm without progress evidence recorded a repeat bound"
  else
    [ -s "$state/.paused-resurfaced-$key" ] || fail "[$evidence] the first alarm with progress evidence did not record its bound"
  fi
  ack_stopped_cycle "$state" || fail "[$evidence] could not acknowledge the first unknown-but-alive alarm"

  # A successor sees a different rendered hash, exactly as a long Codex turn
  # updates its viewport, but the same known-live, unclassifiable endpoint.
  printf 'unreadable long Codex turn, later viewport\n' > "$capture_file"
  previous=$(hash_text 'earlier unreadable Codex turn')
  printf '%s' "$previous" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$out"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if [ "$evidence" = none ]; then
    wait_for_exit "$pid" 100 || fail "[none] an unknown-but-alive pane without progress evidence went quiet"
    grep -Fx "stale: $window" "$out" >/dev/null \
      || fail "[none] an unknown-but-alive pane without progress evidence did not re-surface: $(cat "$out")"
    unset FM_FAKE_CREW_STATE FM_FAKE_TMUX_WINDOW FM_FAKE_TMUX_CURRENT_COMMAND FM_FAKE_TMUX_CAPTURE FM_PAUSE_RESURFACE_SECS
    return 0
  fi
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "[$evidence] a bounded unknown-but-alive successor exited"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "[$evidence] could not acknowledge the bounded unknown-but-alive successor stop"
  [ ! -s "$out" ] || fail "[$evidence] a bounded unknown-but-alive successor printed a stale wake: $(cat "$out")"
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 0 ] || fail "[$evidence] a bounded unknown-but-alive successor queued $wakes repeat wakes"

  # Expiring the bound restores the original first-sight alarm without changing
  # its wake type or wording.
  set_mtime "$(( $(date +%s) - 1000 ))" "$state/.paused-resurfaced-$key"
  printf 'unreadable long Codex turn, another later viewport\n' > "$capture_file"
  previous=$(hash_text 'yet another unreadable Codex turn')
  printf '%s' "$previous" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$out"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "[$evidence] an expired unknown-but-alive bound did not re-surface"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "[$evidence] the expired unknown-but-alive bound changed wake wording: $(cat "$out")"
  unset FM_FAKE_CREW_STATE FM_FAKE_TMUX_WINDOW FM_FAKE_TMUX_CAPTURE FM_FAKE_TMUX_CURRENT_COMMAND FM_PAUSE_RESURFACE_SECS
}

test_unknown_alive_stale_is_bounded_after_its_first_alarm() {
  unknown_alive_stale_case status
  unknown_alive_stale_case worktree
  pass "an unknown-but-alive pane with progress evidence alarms once per bounded pause-resurface window"
}

test_unknown_alive_stale_without_progress_keeps_surfacing() {
  unknown_alive_stale_case none
  pass "an unknown-but-alive pane without progress evidence keeps surfacing every new hash"
}

test_turn_ended_trailing_newline_prior_hash_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-newline-hash); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexnewline"
  : > "$state/codexnewline.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexnewline.meta"
  printf 'rendered after the prior poll' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s\n' "$(hash_text 'the previous render')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a turn-end backed by a newline-terminated prior hash"
  grep -F "signal: $state/codexnewline.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced newline-hash turn-end"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the newline-hash turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codexnewline.turn-ended" >/dev/null \
    || fail "newline-hash turn-end was not queued"
  [ ! -e "$state/.churn-since-$key" ] \
    || fail "a newline-terminated prior hash opened a deferral window"
  unset FM_FAKE_CREW_STATE
  pass "a bare turn-end backed by a newline-terminated prior hash surfaces"
}

test_secondmate_turn_ended_churning_pane_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case secondmate-turn-ended-churning); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-mate-churning"
  : > "$state/mate.turn-ended"
  printf 'window=%s\nkind=secondmate\nharness=pi\n' "$window" > "$state/mate.meta"
  printf 'working on the next routed item' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'waiting for work')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a churning secondmate turn-end"
  grep -F "signal: $state/mate.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced churning secondmate turn-end"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the churning secondmate turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/mate.turn-ended" >/dev/null \
    || fail "churning secondmate turn-end was not queued"
  unset FM_FAKE_CREW_STATE
  pass "a churning secondmate turn-end surfaces without a stale resurface path"
}

test_turn_ended_colliding_window_key_surfaced() {
  local dir state fakebin out drain_out capture_file window colliding key pid
  dir=$(make_case turn-ended-colliding-key); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-a.b"; colliding="test:fm-a_b"
  : > "$state/a.b.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/a.b.meta"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$colliding" > "$state/a_b.meta"
  printf 'rendered after the prior poll' > "$capture_file"
  key=test_fm-a_b  # The ambiguous legacy key, deliberately not current evidence.
  printf '%s' "$(hash_text 'the other window pane')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a turn-end with an ambiguous pane marker"
  grep -F "signal: $state/a.b.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced ambiguous-marker turn-end"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the ambiguous-marker turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/a.b.turn-ended" >/dev/null \
    || fail "ambiguous-marker turn-end was not queued"
  unset FM_FAKE_CREW_STATE
  pass "a turn-end with only an ambiguous legacy pane marker surfaces"
}

test_turn_ended_duplicate_endpoint_records_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-duplicate-endpoint); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-shared"
  : > "$state/first.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/first.meta"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/second.meta"
  printf 'rendered after the prior poll' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'the previous render')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a turn-end shared by two endpoint records"
  grep -F "signal: $state/first.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced duplicate-endpoint turn-end"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the duplicate-endpoint turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/first.turn-ended" >/dev/null \
    || fail "duplicate-endpoint turn-end was not queued"
  [ ! -e "$state/.churn-since-$key" ] \
    || fail "duplicate endpoint records opened a deferral window"
  unset FM_FAKE_CREW_STATE
  pass "two metadata records sharing one endpoint make churn evidence ambiguous"
}

test_turn_ended_mixed_positive_evidence_batch_absorbed() {
  local dir state fakebin out capture_file first_window second_window first_key second_key pid
  dir=$(make_case turn-ended-mixed-evidence); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  first_window="test:fm-first"; second_window="test:fm-second"
  : > "$state/first.turn-ended"
  : > "$state/second.turn-ended"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$first_window" > "$state/first.meta"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$second_window" > "$state/second.meta"
  printf 'second task rendered after the prior poll' > "$capture_file"
  first_key=$(watch_window_key "$first_window")
  second_key=$(watch_window_key "$second_window")
  printf '%s' "$(hash_text 'first task static pane')" > "$state/.hash-$first_key"
  printf '%s' "$(hash_text 'second task previous render')" > "$state/.hash-$second_key"
  printf '0\n' > "$state/.count-$first_key"
  printf '0\n' > "$state/.count-$second_key"
  export FM_FAKE_CREW_STATE_first='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_second='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOWS="$(printf 'fm-first\nfm-second')" \
    FM_FAKE_TMUX_CAPTURE="$capture_file" FM_FAKE_TMUX_FORBIDDEN_TARGET="$first_window" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_absorbed "$state" "$pid" "absorbed benign signal:" \
    || { reap "$pid"; fail "a mixed authoritative-and-churn batch was not absorbed: $(cat "$out")"; }
  [ ! -s "$out" ] || fail "an absorbed mixed-evidence batch printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "an absorbed mixed-evidence batch enqueued a durable wake record"
  [ ! -e "$state/.churn-since-$first_key" ] \
    || fail "an authoritatively working task opened a pane-churn deadline"
  [ -s "$state/.churn-since-$second_key" ] \
    || fail "the churn-proven task did not open its bounded deferral window"
  reap "$pid"
  unset FM_FAKE_CREW_STATE_first FM_FAKE_CREW_STATE_second
  pass "a batch may satisfy positive evidence independently per task"
}

test_turn_ended_mixed_positive_evidence_batch_default_off() {
  local dir state fakebin out drain_out capture_file first_window second_window first_key second_key pid
  dir=$(make_case turn-ended-mixed-evidence-off); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  first_window="test:fm-firstoff"; second_window="test:fm-secondoff"
  : > "$state/firstoff.turn-ended"
  : > "$state/secondoff.turn-ended"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$first_window" > "$state/firstoff.meta"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$second_window" > "$state/secondoff.meta"
  printf 'second task rendered after the prior poll' > "$capture_file"
  first_key=$(watch_window_key "$first_window")
  second_key=$(watch_window_key "$second_window")
  printf '%s' "$(hash_text 'first task static pane')" > "$state/.hash-$first_key"
  printf '%s' "$(hash_text 'second task previous render')" > "$state/.hash-$second_key"
  printf '0\n' > "$state/.count-$first_key"
  printf '0\n' > "$state/.count-$second_key"
  export FM_FAKE_CREW_STATE_firstoff='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_secondoff='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOWS="$(printf 'fm-firstoff\nfm-secondoff')" \
    FM_FAKE_TMUX_CAPTURE="$capture_file" FM_CONFIG_OVERRIDE="$(churn_config "$dir" off)" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 300 || fail "watcher absorbed a mixed-evidence batch without the opt-in flag"
  grep -F "$state/firstoff.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the first default-off turn-end"
  grep -F "$state/secondoff.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the second default-off turn-end"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the default-off mixed-evidence batch failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/firstoff.turn-ended" >/dev/null \
    || fail "the first default-off turn-end was not queued"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/secondoff.turn-ended" >/dev/null \
    || fail "the second default-off turn-end was not queued"
  [ ! -e "$state/.churn-since-$first_key" ] && [ ! -e "$state/.churn-since-$second_key" ] \
    || fail "the default-off mixed-evidence batch opened a deferral window"
  unset FM_FAKE_CREW_STATE_firstoff FM_FAKE_CREW_STATE_secondoff
  pass "per-task evidence composition stays off until the home opts in"
}

test_status_and_turn_end_batch_never_uses_churn_evidence() {
  local dir state fakebin out drain_out capture_file first_window second_window second_key pid
  dir=$(make_case status-and-turn-ended-churn); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  first_window="test:fm-firststatus"; second_window="test:fm-secondturn"
  printf 'working: authoritative task still running\n' > "$state/firststatus.status"
  : > "$state/secondturn.turn-ended"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$first_window" > "$state/firststatus.meta"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$second_window" > "$state/secondturn.meta"
  printf 'second task rendered after the prior poll' > "$capture_file"
  second_key=$(watch_window_key "$second_window")
  printf '%s' "$(hash_text 'second task previous render')" > "$state/.hash-$second_key"
  printf '0\n' > "$state/.count-$second_key"
  export FM_FAKE_CREW_STATE_firststatus='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_secondturn='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOWS="$(printf 'fm-firststatus\nfm-secondturn')" \
    FM_FAKE_TMUX_CAPTURE="$capture_file" FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a status-and-turn-end batch on churn evidence"
  grep -F "$state/firststatus.status" "$out" >/dev/null \
    || fail "watcher did not print the status file from the surfaced mixed batch"
  grep -F "$state/secondturn.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the turn-end from the surfaced mixed batch"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the surfaced status-and-turn-end batch failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/firststatus.status" >/dev/null \
    || fail "the status file from the surfaced mixed batch was not queued"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/secondturn.turn-ended" >/dev/null \
    || fail "the turn-end from the surfaced mixed batch was not queued"
  [ ! -e "$state/.churn-since-$second_key" ] \
    || fail "a status-bearing batch opened a pane-churn deadline"
  unset FM_FAKE_CREW_STATE_firststatus FM_FAKE_CREW_STATE_secondturn
  pass "a status-bearing batch never falls through to pane-churn evidence"
}

# The opt-in half. Pane churn infers execution from rendered bytes rather than
# from a verdict the harness vouches for, so a home that has not asked for it must
# see exactly the pre-change triage: the same churning fixture that absorbs above
# surfaces here purely because the flag is absent.
test_turn_ended_churn_absorb_off_by_default() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-churn-default-off); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexdefault"
  : > "$state/codexdefault.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexdefault.meta"
  printf 'apply_patch: writing bin/thing.sh' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'reading the brief')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir" off)" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a churning turn-end without the opt-in flag"
  grep -F "signal: $state/codexdefault.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced default-off churning turn-end"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the default-off churning turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codexdefault.turn-ended" >/dev/null \
    || fail "default-off churning turn-end was not queued"
  [ ! -e "$state/.churn-since-$key" ] \
    || fail "the default-off path opened a bounded deferral window"
  unset FM_FAKE_CREW_STATE
  pass "pane-churn turn-end absorb is off until a home opts in"
}

# The bound. Churn and pane staleness read the same pane, so a pane that renders
# continuously (a clock, a spinner, a harness that leaves a background renderer
# alive after its agent yields) never reaches the staleness backbone's two
# identical hashes either. Without a bound on the churn absorb a worker that had
# genuinely stopped behind such a renderer would have no path left to surface at
# all, so an exhausted deferral window must surface and restart.
test_turn_ended_churn_absorb_bounded() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-churn-bounded); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexclock"
  : > "$state/codexclock.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexclock.meta"
  printf 'a background renderer that never stops' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'the previous frame')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  # This endpoint has already been riding churn evidence longer than the bound.
  printf '%s' "$(( $(date +%s) - 600 ))" > "$state/.churn-since-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" FM_TURNEND_CHURN_ABSORB_SECS=60 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "a perpetually churning pane deferred its turn-end past the absorb bound"
  grep -F "signal: $state/codexclock.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the turn-end surfaced by the exhausted absorb bound"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the bounded churn turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codexclock.turn-ended" >/dev/null \
    || fail "the turn-end surfaced by the exhausted absorb bound was not queued"
  [ ! -e "$state/.churn-since-$key" ] \
    || fail "an exhausted deferral window was not restarted after surfacing"
  unset FM_FAKE_CREW_STATE
  pass "a perpetually churning pane surfaces once its bounded deferral window is spent"
}

test_turn_ended_churn_timer_write_failure_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-churn-timer-write-failure); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codextimer"
  : > "$state/codextimer.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codextimer.meta"
  printf 'rendered after the previous poll' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'the previous render')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  mkdir "$state/.churn-since-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a churning turn-end without recording its deadline"
  grep -F "signal: $state/codextimer.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the turn-end whose churn deadline could not be recorded"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the failed churn deadline write failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codextimer.turn-ended" >/dev/null \
    || fail "turn-end with an unrecordable churn deadline was not queued"
  unset FM_FAKE_CREW_STATE
  pass "an unrecordable pane-churn deadline surfaces the turn-end"
}

test_turn_ended_invalid_churn_bound_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-invalid-churn-bound); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexbound"
  : > "$state/codexbound.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexbound.meta"
  printf 'rendered after the previous poll' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'the previous render')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" FM_TURNEND_CHURN_ABSORB_SECS=bogus \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a turn-end with an invalid churn bound"
  grep -F "signal: $state/codexbound.turn-ended" "$out" >/dev/null \
    || fail "watcher terminated before printing the invalid-bound turn-end"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the invalid churn bound failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codexbound.turn-ended" >/dev/null \
    || fail "turn-end with an invalid churn bound was not queued"
  [ ! -e "$state/.churn-since-$key" ] \
    || fail "an invalid churn bound opened a deferral window"
  unset FM_FAKE_CREW_STATE
  pass "an invalid pane-churn bound surfaces the turn-end"
}

test_turn_ended_oversized_churn_bound_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-oversized-churn-bound); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexoversized"
  : > "$state/codexoversized.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexoversized.meta"
  printf 'rendered after the previous poll' > "$capture_file"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'the previous render')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" FM_TURNEND_CHURN_ABSORB_SECS=999999999999999999999999999999999999 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a turn-end with an oversized churn bound"
  grep -F "signal: $state/codexoversized.turn-ended" "$out" >/dev/null \
    || fail "watcher terminated before printing the oversized-bound turn-end"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the oversized churn bound failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codexoversized.turn-ended" >/dev/null \
    || fail "turn-end with an oversized churn bound was not queued"
  [ ! -e "$state/.churn-since-$key" ] \
    || fail "an oversized churn bound opened a deferral window"
  unset FM_FAKE_CREW_STATE
  pass "an oversized pane-churn bound surfaces the turn-end"
}

test_turn_ended_invalid_churn_deadline_surfaced() {
  local variant value dir state fakebin out drain_out capture_file window key marker pid
  for variant in empty leading-zero nonnumeric future overflow; do
    dir=$(make_case "turn-ended-invalid-churn-deadline-$variant")
    state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
    window="test:fm-codexdeadline"
    : > "$state/codexdeadline.turn-ended"
    printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexdeadline.meta"
    printf 'rendered after the previous poll' > "$capture_file"
    key=$(watch_window_key "$window")
    marker="$state/.churn-since-$key"
    printf '%s' "$(hash_text 'the previous render')" > "$state/.hash-$key"
    printf '0\n' > "$state/.count-$key"
    case "$variant" in
      empty)        value='' ;;
      leading-zero) value=09 ;;
      nonnumeric)   value=bogus ;;
      future)       value=$(( $(date +%s) + 600 )) ;;
      overflow)     value=999999999999999999999999999999999999 ;;
    esac
    printf '%s' "$value" > "$marker"
    export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>/dev/null &
    pid=$!
    wait_for_exit "$pid" 100 || fail "watcher did not surface a turn-end with a $variant churn deadline"
    grep -F "signal: $state/codexdeadline.turn-ended" "$out" >/dev/null \
      || fail "watcher terminated before printing the $variant-deadline turn-end"
    FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
      || fail "drain after the $variant churn deadline failed"
    grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codexdeadline.turn-ended" >/dev/null \
      || fail "turn-end with a $variant churn deadline was not queued"
    [ "$(cat "$marker")" = "$value" ] \
      || fail "the $variant churn deadline was rewritten"
  done
  unset FM_FAKE_CREW_STATE
  pass "invalid existing pane-churn deadlines surface without mutation"
}

test_turn_ended_surfaced_batch_opens_no_partial_deadline() {
  local dir state fakebin out drain_out capture_file first_window second_window first_key second_key pid
  dir=$(make_case turn-ended-no-partial-churn-deadline); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  first_window="test:fm-codexfirst"; second_window="test:fm-codexsecond"
  : > "$state/first.turn-ended"
  : > "$state/second.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$first_window" > "$state/first.meta"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$second_window" > "$state/second.meta"
  printf 'rendered after the previous poll' > "$capture_file"
  first_key=$(watch_window_key "$first_window")
  second_key=$(watch_window_key "$second_window")
  printf '%s' "$(hash_text 'first previous render')" > "$state/.hash-$first_key"
  printf '%s' "$(hash_text 'second previous render')" > "$state/.hash-$second_key"
  printf '0\n' > "$state/.count-$first_key"
  printf '0\n' > "$state/.count-$second_key"
  printf 'bogus' > "$state/.churn-since-$second_key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOWS="$(printf 'fm-codexfirst\nfm-codexsecond')" \
    FM_FAKE_TMUX_CAPTURE="$capture_file" FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a batch containing an invalid churn deadline"
  grep -F "$state/first.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the first turn-end from the surfaced batch"
  grep -F "$state/second.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the second turn-end from the surfaced batch"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the surfaced churn batch failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/first.turn-ended" >/dev/null \
    || fail "the first turn-end from the surfaced batch was not queued"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/second.turn-ended" >/dev/null \
    || fail "the second turn-end from the surfaced batch was not queued"
  [ ! -e "$state/.churn-since-$first_key" ] \
    || fail "a surfaced batch opened a partial churn deadline"
  [ "$(cat "$state/.churn-since-$second_key")" = bogus ] \
    || fail "the invalid churn deadline in a surfaced batch was rewritten"
  unset FM_FAKE_CREW_STATE
  pass "a surfaced batch opens no partial pane-churn deadline"
}

test_working_note_not_working_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case working-note-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # A non-no-mistakes crew (no run) whose pane went idle: fm-crew-state falls back
  # to the stale working: status-log line. That is NOT positive evidence, so the
  # wake must surface - these users must never be left hanging.
  export FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling step 2'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a working: note whose crew has no running pipeline and an idle pane"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the surfaced working: signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced working: note failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "surfaced working: note was not queued"
  [ -s "$state/.seen-task_status" ] || fail "surfaced working: note did not advance its .seen-* suppressor"
  pass "a no-verb working: note whose crew is idle with no running pipeline is surfaced"
}

test_secondmate_status_note_surfaced_despite_busy_agent() {
  local dir state fakebin out drain_out pid
  dir=$(make_case secondmate-note-surfaced); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  printf 'kind=secondmate\n' > "$state/mate.meta"
  printf 'note: routed reply landed in the parent stream\n' > "$state/mate.status"
  # Busy evidence that absorbs routine progress must not absorb a secondmate's
  # parent-directed note: its status stream is the routed-reply channel.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · running'
  FM_CONFIG_OVERRIDE="$(churn_config "$dir")" watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a busy secondmate's routed status note"
  grep -F "signal: $state/mate.status" "$out" >/dev/null \
    || fail "watcher did not print the surfaced secondmate note"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced note failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/mate.status" >/dev/null \
    || fail "surfaced secondmate note was not queued"
  pass "a secondmate's status note surfaces even while its own agent is busy"
}

test_secondmate_routine_progress_absorbed_then_note_surfaced() {
  local dir state fakebin out pid
  dir=$(make_case secondmate-routine-absorbed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  printf 'kind=secondmate\n' > "$state/mate.meta"
  printf 'working: step 2 of 5\n' > "$state/mate.status"
  # A provably working mate's unmarked routine progress is absorbed exactly like
  # an ordinary crewmate's (no exit, no durable wake, suppressor advanced)...
  export FM_FAKE_CREW_STATE='state: working · source: run-step · running'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher surfaced a busy secondmate's routine working: progress: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "routine secondmate progress printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "routine secondmate progress enqueued a durable wake"; }
  [ -s "$state/.seen-mate_status" ] || { reap "$pid"; fail "absorbed secondmate progress did not advance its .seen-* suppressor"; }
  # ...while a note: from the SAME still-busy mate surfaces on the next append.
  printf 'note: routed reply for the parent\n' >> "$state/mate.status"
  wait_for_exit "$pid" 100 || fail "watcher absorbed a busy secondmate's note after absorbing its routine progress"
  grep -F "signal: $state/mate.status" "$out" >/dev/null \
    || fail "watcher did not print the surfaced secondmate note"
  grep -F "$state/mate.status" "$state/.wake-queue" >/dev/null \
    || fail "surfaced secondmate note was not durably queued"
  pass "a busy secondmate's routine working: is absorbed while its later note: still surfaces"
}

test_secondmate_buried_block_wakes_despite_busy_agent() {
  local dir state fakebin out suffix pid
  for suffix in '' 'note: unrelated progress' 'resolved [key=other]: unrelated answer'; do
    dir=$(make_case "secondmate-buried-block-${#suffix}"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"
    printf 'kind=secondmate\n' > "$state/mate.meta"
    printf 'blocked [key=access]: need release access\n%s\n' "$suffix" > "$state/mate.status"
    [ "$(status_line_verb "$(status_current_line "$state/mate.status" secondmate)")" = blocked ] \
      || fail "unrelated '$suffix' hid an open blocker from current-state resolution"
    export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
    watch_bg "$state" "$fakebin" "$out"
    pid=$!
    wait_for_exit "$pid" 100 || fail "busy secondmate's blocker did not wake after '$suffix'"
    grep -F "signal: $state/mate.status" "$out" >/dev/null \
      || fail "busy secondmate's blocker was not surfaced"
    grep -F "$state/mate.status" "$state/.wake-queue" >/dev/null \
      || fail "busy secondmate's blocker was not durably queued"
  done
  pass "a secondmate blocker wakes despite busy evidence and later unrelated appends"
}

test_self_announced_close_does_not_rewake_but_next_note_does() {
  local dir state fakebin out status_file pid rc
  dir=$(make_case self-close-quiet); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=k1]: pick one\n' > "$status_file"
  prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
  # The home's own bookkeeping close, written through the guarded
  # self-announced append this home's answerers use.
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_wake_status_append_self_announced "$2" "$3" "resolved [key=k1]: answered: closed by this home"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
  [ "$rc" -eq 0 ] || fail "the bookkeeping close was not self-announced (rc=$rc)"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "the home's own bookkeeping close re-woke its own watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "self-announced close printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "self-announced close enqueued a durable wake"; }
  # A later, different note on the SAME task still wakes: dedup is keyed on the
  # exact announced bytes, never on task identity.
  printf 'needs-decision [key=k2]: a genuinely new decision\n' >> "$status_file"
  wait_for_exit "$pid" 100 || fail "a later different note after a self-announced close was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the later note did not surface as a signal"
  pass "a self-announced close never wakes its own home, and the next real note still does"
}

test_self_announced_close_after_open_decisions_fold_does_not_rewake() {
  local dir state fakebin out status_file pid rc
  dir=$(make_case self-close-after-fold); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=k1]: pick one\n' > "$status_file"
  # Session-start drain folds OPEN DECISIONS without writing a watcher seen
  # marker. That is the issue 4767 path: the supervisor then closes the listed
  # decision and must not get a signal wake of its own resolved line.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    status_open_decisions_incremental "$2" >/dev/null
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$status_file" \
    || fail "could not fold the open decision"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_wake_status_append_self_announced "$2" "$3" "resolved [key=k1]: answered: closed after fold"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
  [ "$rc" -eq 0 ] || fail "the bookkeeping close after OPEN DECISIONS fold was not self-announced (rc=$rc)"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "a close after OPEN DECISIONS fold re-woke its own watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "folded close printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "folded close enqueued a durable wake"; }
  printf 'blocked: worker still needs help\n' >> "$status_file"
  wait_for_exit "$pid" 100 || fail "a later worker line after a folded close was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the later worker line did not surface as a signal"
  pass "a close after OPEN DECISIONS fold never wakes its own home, and the next real note still does"
}

# Any actor's drain folds OPEN DECISIONS, including a Pi branch drain, so a
# fold is no proof the watcher's owner saw the line. A fresh worker decision the
# fold already read must still wake when this home appended nothing.
test_folded_worker_decision_without_home_append_still_wakes() {
  local dir state fakebin out status_file pid
  dir=$(make_case folded-decision-wakes); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: building\n' > "$status_file"
  prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
  printf 'needs-decision [key=k3]: pick a region\n' >> "$status_file"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>"$dir/fold.err" \
    || fail "the OPEN DECISIONS fold drain failed"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "a folded worker decision with no home append was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the folded worker decision did not surface as a signal: $(cat "$out")"
  pass "a folded worker decision with no home append still wakes"
}

# Two distinct --resolve-key answers to decisions the watcher never classified
# leave the marker alone, since a fold is no proof the watcher's owner saw them.
# That costs one wake for the worker's decisions, not one per answer, because
# both answers ride inside the same surfaced span; the watcher's own commit
# then covers them, so the next cycle is quiet and the next real note still
# wakes. The ledger's separate job - vouching for owned bytes the watcher has
# NOT classified - is pinned at library level by
# test_separate_self_announced_answers_after_fold_are_owned.
test_separate_self_announced_answers_after_fold_wake_once() {
  local dir state fakebin out status_file pid rc answer
  dir=$(make_case multi-answer-fold); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  {
    printf 'needs-decision [key=k1]: pick REST or RPC\n'
    printf 'needs-decision [key=k2]: pick us-east or eu-west\n'
  } > "$status_file"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>"$dir/fold.err" \
    || fail "the OPEN DECISIONS fold drain failed"
  for answer in 'resolved [key=k1]: answered: REST' 'resolved [key=k2]: answered: eu-west'; do
    rc=0
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; fm_wake_status_append_self_announced "$2" "$3" "$4"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" "$answer" || rc=$?
    [ "$rc" -eq 1 ] || fail "an answer over unclassified worker decisions did not fail toward waking (rc=$rc)"
  done
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "the unclassified worker decisions were swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the worker decisions did not surface as a signal: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not handle the worker decisions' wake"
  : > "$out"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "the owned answers re-woke the watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "the owned answers printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "the owned answers enqueued another durable wake"; }
  printf 'blocked: need staging credentials\n' >> "$status_file"
  wait_for_exit "$pid" 100 || fail "a later worker line after two owned answers was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the later worker line did not surface as a signal"
  pass "separate answers over unclassified decisions wake once, and the next real note still does"
}

test_self_announced_close_after_fold_still_surfaces_folded_worker_failure() {
  local dir state fakebin out status_file pid rc
  dir=$(make_case self-close-folded-failure); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=budget]: approve spend?\n' > "$status_file"
  prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
  # While no watcher runs, the worker reports a failure and moves on. The
  # session-start fold reads through both lines but lists only the open
  # decision, so the supervisor's close must not hide the failure.
  printf 'failed: crew c3 hit an unrecoverable migration error\nworking: retrying c3 in a fresh worktree\n' \
    >> "$status_file"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    status_open_decisions_incremental "$2" >/dev/null
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$status_file" \
    || fail "could not fold the open decision"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_wake_status_append_self_announced "$2" "$3" "resolved [key=budget]: answered: approved"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
  [ "$rc" -eq 1 ] || fail "a close over a folded worker failure was self-announced (rc=$rc)"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "the folded worker failure was swallowed by the supervisor's close"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the folded worker failure did not surface as a signal: $(cat "$out")"
  pass "a close after OPEN DECISIONS fold still surfaces a worker failure inside the folded span"
}

test_self_announced_close_after_fold_still_surfaces_folded_secondmate_lines() {
  local dir state fakebin out status_file pid rc lagging n=0
  # A secondmate's note carries no captain verb, and a decision the mate
  # raised and closed itself is never listed as open; the fold shows neither,
  # yet both are parent-directed content and must still wake.
  for lagging in 'note: vendor quote arrived, holding it for the parent' \
    $'needs-decision [key=vendor]: vendor A or B?\nresolved [key=vendor]: picked vendor B myself, cheaper'; do
    n=$((n + 1))
    dir=$(make_case "self-close-folded-mate-$n"); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
    status_file="$state/mate.status"
    printf 'kind=secondmate\n' > "$state/mate.meta"
    printf 'needs-decision [key=budget]: approve spend?\n' > "$status_file"
    prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
    printf '%s\n' "$lagging" >> "$status_file"
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      status_open_decisions_incremental "$2" >/dev/null
    ' _ "$ROOT/bin/fm-classify-lib.sh" "$status_file" \
      || fail "could not fold the open decision"
    rc=0
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_wake_status_append_self_announced "$2" "$3" "resolved [key=budget]: answered: approved"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
    [ "$rc" -eq 1 ] || fail "a close over folded secondmate lines was self-announced (rc=$rc): $lagging"
    export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
    watch_bg "$state" "$fakebin" "$out"
    pid=$!
    wait_for_exit "$pid" 100 || fail "the supervisor's close swallowed folded secondmate lines: $lagging"
    grep -F "signal: $status_file" "$out" >/dev/null \
      || fail "folded secondmate lines did not surface as a signal: $(cat "$out")"
  done
  pass "a close after OPEN DECISIONS fold still surfaces unlisted secondmate lines inside the folded span"
}

# --- actionable wakes are surfaced (queue + exit) ---------------------------

test_actionable_signal_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case actionable-signal); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not exit for an actionable needs-decision signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the actionable signal reason"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the actionable signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "actionable signal was not queued"
  [ -s "$state/.hb-surfaced-task" ] || fail "actionable signal did not record the surfaced marker"
  pass "captain-relevant signal is surfaced (queue + exit) and marked surfaced"
}

# A needs-decision status append surfaced through this actionable signal path
# must skip the Pi supervision branch and reach main directly
# (docs/pi-supervision-branch.md "Autonomy"). The row still
# queues as an ordinary signal-kind wake - fm-branch-dispatch.ts's
# scopeForUnreadWake tells it apart from a routine signal by this payload
# marker, not by kind.
test_needs_decision_signal_payload_marked_for_branch_exclusion() {
  local dir state fakebin out status_file pid
  dir=$(make_case needs-decision-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not exit for an actionable needs-decision signal"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "a needs-decision signal row was not payload-marked for branch exclusion: $(cat "$state/.wake-queue")"
  pass "a needs-decision signal row's queued payload is marked needs-decision: for branch exclusion"
}

# A needs-decision whose key transition was rejected by the reserved-key
# vocabulary is reported as a "reconciliation-required: " wrapped event
# (fm-classify-lib.sh's status_span_first_actionable_record), but it is still a
# needs-decision signal that this path routes directly to main - the payload
# marker must not be fooled by that wrapper.
test_needs_decision_reconciliation_required_still_marked() {
  local dir state fakebin out status_file pid
  dir=$(make_case needs-decision-reconciliation); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=pending-reply-x]: unrelated request\nworking: awaiting reconciliation\n' \
    > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not exit for a rejected-reserved-key needs-decision"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "a reconciliation-required needs-decision row was not payload-marked for branch exclusion: $(cat "$state/.wake-queue")"
  pass "a reconciliation-required needs-decision row's queued payload is still marked needs-decision:"
}

# A captain-held declaration is itself actionable. Positive evidence that the
# crew is still working must not absorb the signal before its main-only marker
# can be delivered.
test_captain_held_signal_payload_marked_for_branch_exclusion() {
  local dir state fakebin out status_file pid
  dir=$(make_case captain-held-signal-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'captain-held [key=route]: awaiting the captain\n' > "$status_file"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · still wrapping up'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a captain-held signal while the crew was still working"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "a captain-held signal changed its wake reason: $(cat "$out")"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "a captain-held signal was not payload-marked for branch exclusion: $(cat "$state/.wake-queue")"
  pass "a captain-held signal stays actionable while the crew is still working"
}

test_pending_reply_escalation_signal_payload_marked_for_branch_exclusion() {
  local dir state fakebin out status_file pid corr
  dir=$(make_case pending-reply-escalation-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  corr=0123456789abcdef
  printf 'blocked [key=pending-reply-%s]: pending-reply-missed: task=task pending-reply-id=%s request=finish report\n' \
    "$corr" "$corr" > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not exit for a pending-reply escalation"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "a pending-reply escalation was not payload-marked for branch exclusion: $(cat "$state/.wake-queue")"
  pass "a pending-reply second-mate escalation is marked for main-only routing"
}

test_ordinary_blocked_signal_payload_remains_branch_eligible() {
  local dir state fakebin out status_file pid
  dir=$(make_case ordinary-blocked-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'blocked [key=dependency]: waiting for an upstream release\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not exit for an ordinary blocked event"
  grep -F "$(printf 'signal\ttask.status\tsignal:')" "$state/.wake-queue" >/dev/null \
    || fail "an ordinary blocked event lost branch-eligible routing: $(cat "$state/.wake-queue")"
  if grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null; then
    fail "an ordinary blocked event was marked as a second-mate escalation"
  fi
  pass "an ordinary blocked event remains branch-eligible"
}

# A routine (non-needs-decision) captain-relevant event must keep its ordinary
# payload: only a genuine needs-decision gets the exclusion marker.
test_routine_signal_payload_not_marked_needs_decision() {
  local dir state fakebin out status_file pid
  dir=$(make_case routine-signal-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: setup\ndone: migration complete ; needs-decision: documented in follow-up\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not exit for an actionable done signal"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    && fail "a routine done signal was incorrectly payload-marked needs-decision: $(cat "$state/.wake-queue")"
  grep -F "$(printf 'signal\ttask.status\tsignal:')" "$state/.wake-queue" >/dev/null \
    || fail "a routine signal lost its ordinary payload: $(cat "$state/.wake-queue")"
  pass "a routine event containing a needs-decision phrase keeps its ordinary payload, unmarked"
}

# The reported bug, end to end through a real watcher: a crew reports something
# the captain must act on and then keeps appending routine progress, which is
# ordinary while the watcher lingers its signal grace window to coalesce a status
# write with the same turn's turn-end. Classifying only the last line reads the
# batch as routine, and because the crew IS provably working the no-verb fallback
# absorbs it too - the .seen-* suppressor then advances and nothing ever re-reads
# the event, so the work stalls with the captain never told.
test_actionable_signal_survives_a_later_routine_append() {
  local dir state fakebin out drain_out status_file sig pid
  dir=$(make_case actionable-masked); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  # Everything through "working: setup" was already classified, so this asserts
  # the newly appended span, not merely a whole-file re-read.
  printf 'working: setup\n' > "$status_file"
  sig=$(seen_sig "$status_file"); printf '%s' "$sig" > "$state/.seen-task_status"
  printf 'needs-decision: pick A or B\nworking: still tidying the branch\n' >> "$status_file"
  # Positive evidence the crew is still working, so the no-verb fallback cannot
  # rescue the wake: only reading the event itself can surface it.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 \
    || { reap "$pid"; fail "watcher absorbed a needs-decision hidden behind a later working: line"; }
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the actionable signal reason"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the masked signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "the masked actionable signal was not queued"
  unset FM_FAKE_CREW_STATE
  pass "a captain event hidden behind a later routine append is still surfaced (queue + exit)"
}

# A status log only grows: a remote second mate's mirrored parent channel passes a
# megabyte and thousands of keyed decisions. Deciding whether a newly appended
# keyed decision is still open must cost the new span, not the log's lifetime.
# Re-folding the whole log on every such signal made one poll take minutes on a
# main home, so its liveness beacon aged past the guard's grace. Every read this
# classification makes goes through the span-reader seam, so recording those
# reads pins the bound independently of machine speed.
test_keyed_decision_signal_reads_only_the_new_span() {
  local dir state fakebin out status_file reader reads sig prior appended i pid start length
  dir=$(make_case keyed-span-bound); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; reads="$dir/span-reads"; reader="$dir/recording-span-reader"
  status_file="$state/task.status"
  i=0
  while [ "$i" -lt 60 ]; do
    i=$((i + 1))
    printf 'needs-decision [key=q%s]: choose option %s\nresolved [key=q%s]: took the first option\n' "$i" "$i" "$i"
  done > "$status_file"
  sig=$(seen_sig "$status_file"); printf '%s' "$sig" > "$state/.seen-task_status"
  prior=$(size_of "$status_file")
  printf 'needs-decision [key=fresh]: pick the rollout window\nworking: preparing both windows\n' >> "$status_file"
  appended=$(( $(size_of "$status_file") - prior ))
  cat > "$reader" <<'SH'
#!/usr/bin/env bash
printf '%s\t%s\n' "$2" "$3" >> "$FM_TEST_SPAN_READS"
exec perl -e 'open my $f, "<", $ARGV[0] or exit 1; seek $f, $ARGV[1], 0 or exit 1; defined(read $f, my $b, $ARGV[2]) or exit 1; print $b or exit 1' "$1" "$2" "$3"
SH
  chmod +x "$reader"
  export FM_STATUS_SPAN_READER="$reader" FM_TEST_SPAN_READS="$reads"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 \
    || { reap "$pid"; fail "watcher did not surface a keyed decision appended to a long decision history"; }
  unset FM_STATUS_SPAN_READER FM_TEST_SPAN_READS
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "the still-open keyed decision was not queued as a needs-decision: $(cat "$state/.wake-queue")"
  [ -s "$reads" ] || fail "the classification made no read through the span reader, so the bound was not exercised"
  while IFS=$(printf '\t') read -r start length; do
    [ "$start" -ge "$prior" ] && [ "$length" -le "$appended" ] \
      || fail "classifying a ${appended}-byte span read ${length} bytes from offset ${start} of a ${prior}-byte history"
  done < "$reads"
  pass "a keyed decision signal reads only the newly appended span, not the whole log"
}

# The captain-reported completion shape of the same masking, end to end.
test_release_completion_survives_a_later_routine_append() {
  local dir state fakebin out drain_out status_file sig pid
  dir=$(make_case release-masked); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: publishing\n' > "$status_file"
  sig=$(seen_sig "$status_file"); printf '%s' "$sig" > "$state/.seen-task_status"
  printf 'done: release 1.4.0 published and installed\nworking: cleaning the build dir\n' >> "$status_file"
  export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 \
    || { reap "$pid"; fail "watcher absorbed a release/install completion hidden behind later cleanup chatter"; }
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the masked completion failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "the masked completion was not queued"
  unset FM_FAKE_CREW_STATE
  pass "a finished release reported before routine cleanup chatter is still surfaced"
}

# The other direction: the fix must not turn ordinary progress into wakes.
test_routine_appends_after_a_classified_event_stay_absorbed() {
  local dir state fakebin out status_file sig pid
  dir=$(make_case actionable-classified); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  # The decision is BEHIND the classified position, so only the new routine line
  # is in the span. A supervisor that re-read the whole log would wake again here.
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  sig=$(seen_sig "$status_file"); printf '%s' "$sig" > "$state/.seen-task_status"
  printf 'working: still tidying the branch\n' >> "$status_file"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher re-surfaced a decision it had already classified: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || fail "a routine append after a classified decision enqueued a wake"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a routine append after an already-classified event is absorbed (no re-wake)"
}

test_unreadable_status_reports_once_per_file_state() {
  local dir state fakebin out status_file target marker sig pid
  dir=$(make_case unreadable-status); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; status_file="$state/task.status"; target="$dir/missing-status-target"
  ln -s "$target" "$status_file"
  marker="$state/.seen-task_status"

  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "a dangling status symlink was not reported"; }
  grep -Fx "signal: $status_file" "$out" >/dev/null \
    || fail "a dangling status symlink did not use the immediate signal path: $(cat "$out")"
  sig=$(status_observed_signature "$status_file")
  status_presentation_marker_reported_matches "$marker" "$sig" \
    || fail "the unreadable status report did not advance its wake signature"
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = 0 ] \
    || fail "the unreadable status report advanced its classification position"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first unreadable-status wake"
  touch "$state/.last-check" "$state/.last-heartbeat"

  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || { reap "$pid"; fail "an unchanged unreadable status reported again after restart: $(cat "$out")"; }
  reap "$pid"

  printf 'blocked: changed target state with a longer path\n' > "$dir/status-target-two-longer"
  ln -snf "$dir/status-target-two-longer" "$status_file"
  target="$dir/status-target-two-longer"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "a changed unreadable status did not report again"; }
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = 0 ] \
    || fail "a changed unreadable status advanced its classification position"
  ack_stopped_cycle "$state" || fail "could not acknowledge the changed unreadable-status wake"

  rm -f "$status_file"
  cp "$target" "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "a readable replacement did not surface preserved content"; }
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = "$(size_of "$status_file")" ] \
    || fail "readable recovery did not classify content written before the failure"
  pass "unreadable status reports are bounded without advancing classification"
}

test_permission_recovery_surfaces_preserved_status() {
  local dir state fakebin out status_file marker before_ident after_ident pid
  dir=$(make_case permission-recovery); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; status_file="$state/task.status"; marker="$state/.seen-task_status"
  printf 'blocked: release approval required\nworking: preserving context\n' > "$status_file"
  before_ident=$(_fm_open_decisions_file_ident "$status_file")
  chmod 000 "$status_file"
  if [ -r "$status_file" ]; then
    chmod 600 "$status_file"
    pass "permission recovery skipped because permissions cannot deny reads"
    return
  fi

  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; chmod 600 "$status_file"; fail "an unreadable regular status was not reported"; }
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = 0 ] \
    || { chmod 600 "$status_file"; fail "an unreadable regular status advanced its classification position"; }
  ack_stopped_cycle "$state" || { chmod 600 "$status_file"; fail "could not acknowledge the unreadable regular-status wake"; }
  touch "$state/.last-check" "$state/.last-heartbeat"

  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || { reap "$pid"; chmod 600 "$status_file"; fail "an unchanged unreadable regular status reported again"; }

  chmod 600 "$status_file"
  after_ident=$(_fm_open_decisions_file_ident "$status_file")
  [ "$after_ident" = "$before_ident" ] || { reap "$pid"; fail "the permission-only recovery changed file identity"; }
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "readability recovery did not surface preserved content"; }
  grep -Fx "signal: $status_file" "$out" >/dev/null \
    || fail "readability recovery did not use the actionable signal path: $(cat "$out")"
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = "$(size_of "$status_file")" ] \
    || fail "readability recovery did not classify from the unadvanced position"
  pass "permission recovery surfaces content from the unadvanced position"
}

test_terminal_stale_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-done"
  printf 'finished, awaiting review' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/done.meta"
  printf 'done: PR https://example.test/pr/3\n' > "$state/done.status"
  sig=$(seen_sig "$state/done.status"); printf '%s' "$sig" > "$state/.seen-done_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "finished, awaiting review")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not exit for a stale pane on a terminal status"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the terminal stale wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the terminal stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "terminal stale was not queued"
  pass "a stale pane sitting on a terminal status is surfaced (queue + exit)"
}

# --- finished and parked: one alarm per record, not one per redraw ---
# A finished lane idles at its own prompt with a terminal verdict as its last
# record, and every redraw of that idle pane is a new hash. Each new hash used
# to re-enter the terminal path and alarm the same finished record again, so a
# handful of finished lanes raised the stuck-worker alarm every few minutes.
# The first sight of the record still alarms; a later new hash of the SAME
# record is absorbed with a visible log line - and only when every signal of
# the finished-and-parked shape holds (a confirmed terminal record, an exact
# idle busy-state verdict, no open decision or blocker, no visible background
# work), which the wedge and refusal cases below pin.
# Runs one lane through a first sight (always alarms) and then a redraw, and
# reports whether the redraw alarmed: 0 alarmed, 1 absorbed. <harness> is
# recorded in the lane's meta; pi and claude lanes also get the settled idle
# record their own adapter writes at turn end (pi-ext agent_settled, claude-hook
# Stop), while grok and an empty harness leave the lane with no busy-state
# record at all (grok's verdict is read from its rendered tail, whose busy
# footer is `Ctrl+c:cancel`).
# FINISHED_PARKED_KIND overrides the recorded lane kind (default ship). With
# [steer] set, the worker runs one more turn between the first sight and the
# redraw - a busy poll, then a settle - without appending a status line; with
# [steer] set to `unseen`, that turn starts and settles between two polls, so no
# poll ever sees it busy.
finished_parked_redraw_alarms() {  # <case> <status-line> <crew-state> <redraw-capture-file> <harness> [steer]
  local name=$1 status_line=$2 verdict=$3 redraw=$4 harness=$5 steer=${6-} dir state fakebin out capture_file window key pid rc gen source
  dir=$(make_case "$name"); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  # The bound is opt-in: the case enables config/finished-parked-stale-bound
  # unless FINISHED_PARKED_SWITCH=off.
  mkdir -p "$dir/config"
  [ "${FINISHED_PARKED_SWITCH:-on}" = off ] || : > "$dir/config/finished-parked-stale-bound"
  window="test:fm-parked"
  printf 'finished, sitting at the prompt' > "$capture_file"
  printf 'window=%s\nkind=%s\n' "$window" "${FINISHED_PARKED_KIND:-ship}" > "$state/parked.meta"
  [ -z "$harness" ] || printf 'harness=%s\n' "$harness" >> "$state/parked.meta"
  case "$harness" in
    pi) source=pi-ext ;;
    claude) source=claude-hook ;;
    *) source= ;;
  esac
  if [ -n "$source" ]; then
    gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" parked)
    "$ROOT/bin/fm-busy-event.sh" apply "$state" parked idle --gen "$gen" --source "$source" --event settled \
      || fail "$name: could not record the settled idle state"
  fi
  printf '%s\n' "$status_line" > "$state/parked.status"
  printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text "$(cat "$capture_file")")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  watch_bg "$state" "$fakebin" "$out" env FM_CONFIG_OVERRIDE="$dir/config" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_CREW_STATE="$verdict"
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "$name: the first sight of a terminal record did not alarm"; }
  grep -F "stale: $window" "$out" >/dev/null || fail "$name: the first sight did not print a stale wake: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "$name: could not acknowledge the first-sight wake"
  touch "$state/.last-check" "$state/.last-heartbeat"

  if [ "$steer" = unseen ]; then
    "$ROOT/bin/fm-busy-event.sh" apply "$state" parked busy --gen "$gen" --source "$source" --event steered \
      || fail "$name: could not record the steered turn"
    "$ROOT/bin/fm-busy-event.sh" apply "$state" parked idle --gen "$gen" --source "$source" --event settled \
      || fail "$name: could not record the steered turn settling"
  elif [ -n "$steer" ]; then
    if [ -n "$source" ]; then
      "$ROOT/bin/fm-busy-event.sh" apply "$state" parked busy --gen "$gen" --source "$source" --event steered \
        || fail "$name: could not record the steered turn"
      cp "$redraw" "$capture_file"
    else
      printf 'working on the steer\nCtrl+c:cancel\n' > "$capture_file"
    fi
    : > "$out"
    watch_bg "$state" "$fakebin" "$out" env FM_CONFIG_OVERRIDE="$dir/config" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_CREW_STATE="$verdict"
    pid=$!
    wait_poll_cycle "$state" "$pid" || fail "$name: the busy poll of the steered turn exited: $(cat "$out")"
    if [ -n "$source" ]; then
      "$ROOT/bin/fm-busy-event.sh" apply "$state" parked idle --gen "$gen" --source "$source" --event settled \
        || { reap "$pid"; fail "$name: could not record the steered turn settling"; }
    else
      cp "$redraw" "$capture_file"
    fi
    FINISHED_PARKED_CASE_STATE=$state
    if wait_for_exit "$pid" 100; then
      grep -F "stale: $window" "$out" >/dev/null || fail "$name: the settled turn exited without a stale wake: $(cat "$out")"
      return 0
    fi
    reap "$pid"
    return 1
  fi

  # The idle pane redraws: a new hash, already stable for one poll.
  cp "$redraw" "$capture_file"
  printf '%s' "$(hash_text "$(cat "$capture_file")")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$out"
  watch_bg "$state" "$fakebin" "$out" env FM_CONFIG_OVERRIDE="$dir/config" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_CREW_STATE="$verdict"
  pid=$!
  if wait_poll_cycle "$state" "$pid"; then
    reap "$pid"
    [ ! -s "$state/.wake-queue" ] || fail "$name: a redraw with no printed wake still queued one"
    rc=1
  else
    grep -F "stale: $window" "$out" >/dev/null || fail "$name: the redraw exited without a stale wake: $(cat "$out")"
    rc=0
  fi
  FINISHED_PARKED_CASE_STATE=$state
  return "$rc"
}

test_finished_parked_redraw_absorbed() {
  local redraw state harness
  redraw="$TMP_ROOT/finished-parked-redraw.txt"
  printf 'finished, sitting at the prompt (redrawn)' > "$redraw"
  for harness in claude pi; do
    if finished_parked_redraw_alarms "finished-parked-ready-$harness" 'done: ready in branch fm/parked' \
      'state: done · source: status-log · ready in branch fm/parked' "$redraw" "$harness"; then
      fail "a finished-and-parked $harness lane alarmed again on a redraw of the same ready report"
    fi
    state=$FINISHED_PARKED_CASE_STATE
    [ "$(grep -c -F "absorbed stale (finished and parked: crew state done from status-log, busy-state idle " \
      "$state/.watch-triage.log")" = 1 ] \
      || fail "the absorbed $harness redraw left no single finished-and-parked log line: $(cat "$state/.watch-triage.log" 2>/dev/null)"
    grep -F "no open decision or blocker, no visible background work, first sight of this record already surfaced): test:fm-parked" \
      "$state/.watch-triage.log" >/dev/null \
      || fail "the absorbed $harness redraw did not name its evidence: $(cat "$state/.watch-triage.log" 2>/dev/null)"
  done
  if finished_parked_redraw_alarms finished-parked-green 'done: PR https://example.test/pr/9 checks green' \
    'state: done · source: run-step · checks green: PR ready for review (still monitoring for merge/close)' "$redraw" claude; then
    fail "a finished-and-parked lane with green checks alarmed again on a redraw"
  fi
  if finished_parked_redraw_alarms finished-parked-failed 'failed: cannot reproduce the bug on main' \
    'state: failed · source: status-log · cannot reproduce the bug on main' "$redraw" claude; then
    fail "a lane parked on its own failed: verdict alarmed again on a redraw"
  fi
  pass "a finished-and-parked lane alarms once per record on any harness, then a redraw is absorbed with a visible log line"
}

test_finished_parked_is_off_without_the_switch() {
  local harness redraw
  redraw="$TMP_ROOT/finished-parked-off-redraw.txt"
  printf 'finished, sitting at the prompt (redrawn)' > "$redraw"
  # Without config/finished-parked-stale-bound the redraw of a finished, idle
  # lane alarms again on every harness, exactly as before the bound existed;
  # the identical case with the switch present is absorbed (the test above).
  for harness in pi claude grok ''; do
    if FINISHED_PARKED_SWITCH=off finished_parked_redraw_alarms "finished-parked-off-${harness:-none}" 'done: ready in branch fm/parked' \
      'state: done · source: status-log · ready report accepted' "$redraw" "$harness"; then
      :
    else
      fail "finished-parked off ($harness): the redraw was absorbed without the switch"
    fi
    ! grep -F "absorbed stale (finished and parked" "$FINISHED_PARKED_CASE_STATE/.watch-triage.log" >/dev/null 2>&1 \
      || fail "finished-parked off ($harness): the triage log recorded a parked absorb without the switch"
  done
  pass "finished-parked: without config/finished-parked-stale-bound a redraw alarms as before"
}

test_finished_parked_wedges_still_alarm() {
  local redraw
  redraw="$TMP_ROOT/finished-parked-wedge-redraw.txt"
  printf 'quiet pane (redrawn)' > "$redraw"
  # The worker reported done, was then sent to validate, and has gone silent
  # on its own failed run: a pipeline failure is still the worker's to answer.
  finished_parked_redraw_alarms wedge-failed-run 'done: implementation complete, ready to validate' \
    'state: failed · source: run-step · run failed' "$redraw" claude \
    || fail "a worker silent on its own failed run stopped alarming on a redraw"
  # A worker's own failure report whose run has failed too leaves that run
  # failure for the worker to answer.
  finished_parked_redraw_alarms wedge-failed-own-run 'failed: build broke on the branch' \
    'state: failed · source: run-step · run failed' "$redraw" claude \
    || fail "a worker silent on a failed run after its own failed: report stopped alarming on a redraw"
  # A run parked at a gate the worker owes an answer to is a stopped worker,
  # not a finished one.
  finished_parked_redraw_alarms wedge-parked-gate 'done: implementation complete, ready to validate' \
    'state: parked · source: run-step · parked at review: 2 finding(s)' "$redraw" claude \
    || fail "a worker silent at its own parked gate stopped alarming on a redraw"
  # A ready report the supervisor refused leaves the lane with work to do.
  finished_parked_redraw_alarms wedge-refused-ready 'done: ready in branch fm/parked' \
    'state: blocked · source: status-log · local-only done head differs from the recorded head' "$redraw" claude \
    || fail "a lane whose ready report was refused stopped alarming on a redraw"
  # A worker steered after its ready report ran a new turn and then stopped at
  # its prompt without a new status line: it may be wedged mid-task, so its
  # first idle redraw after that turn alarms again.
  finished_parked_redraw_alarms wedge-steered-turn 'done: ready in branch fm/parked' \
    'state: done · source: status-log · ready in branch fm/parked' "$redraw" claude steer \
    || fail "a finished lane that ran a new turn after its record stopped alarming on a redraw"
  # Grok's idle verdict has no record behind it, so only the busy poll itself
  # can tell that a turn ran after the record.
  finished_parked_redraw_alarms wedge-steered-turn-unrecorded 'done: ready in branch fm/parked' \
    'state: done · source: status-log · ready in branch fm/parked' "$redraw" grok steer \
    || fail "a finished grok lane that ran a new turn after its record stopped alarming on a redraw"
  finished_parked_redraw_alarms wedge-unseen-turn 'done: ready in branch fm/parked' \
    'state: done · source: status-log · ready in branch fm/parked' "$redraw" claude unseen \
    || fail "a finished lane that ran a turn no poll saw busy stopped alarming on a redraw"
  pass "finished-and-parked exemption leaves failed and parked runs, refused reports, and later turns alarming"
}

# Every refused exemption keeps the alarm and logs the signal that refused it.
finished_parked_refusal_logged() {  # <case-state> <reason>
  grep -F "finished-and-parked exemption refused ($2): parked" "$1/.watch-triage.log" >/dev/null \
    || fail "a refused exemption did not log '$2': $(cat "$1/.watch-triage.log" 2>/dev/null)"
}

test_finished_parked_refusals_name_their_signal() {
  local redraw picker
  redraw="$TMP_ROOT/finished-parked-refusal-redraw.txt"
  printf 'finished, sitting at the prompt (redrawn)' > "$redraw"
  # A decision the worker is waiting on is not a terminal verdict.
  finished_parked_redraw_alarms refuse-needs-decision 'needs-decision: pick option A or B' \
    'state: done · source: run-step · checks green: PR ready for review' "$redraw" claude \
    || fail "a lane whose last record is an open decision stopped alarming on a redraw"
  finished_parked_refusal_logged "$FINISHED_PARKED_CASE_STATE" 'terminal record: last record is needs-decision'
  # A lane kind whose done line does not close its decisions still holds the
  # blocker it reported before that line.
  FINISHED_PARKED_KIND=custom finished_parked_redraw_alarms refuse-open-blocker \
    "$(printf 'blocked: waiting on credentials\ndone: ready in branch fm/parked')" \
    'state: done · source: status-log · ready in branch fm/parked' "$redraw" claude \
    || fail "a done lane with a blocker still open stopped alarming on a redraw"
  finished_parked_refusal_logged "$FINISHED_PARKED_CASE_STATE" 'no open decision or blocker: the status log still holds one open'
  # Claude's Stop hook settles the turn while a background shell keeps
  # running; the pane's background-work dialog is what says so.
  picker="$TMP_ROOT/finished-parked-picker.txt"
  printf '%s\n' \
    'Background work is running' \
    '❯ 1. Exit and stop tasks' \
    'The following will stop when you exit:' \
    'shell · sleep 300' \
    '  2. Move to background and exit' \
    '  3. Stay' \
    'Enter to confirm · Esc to cancel' > "$picker"
  finished_parked_redraw_alarms refuse-background-run 'done: ready in branch fm/parked' \
    'state: done · source: status-log · ready in branch fm/parked' "$picker" claude \
    || fail "a done lane with a visible background run still going stopped alarming on a redraw"
  finished_parked_refusal_logged "$FINISHED_PARKED_CASE_STATE" \
    'no visible background work: the pane shows Claude background-task exit picker'
  # No busy-state record at all is no idle verdict, so it cannot be parked.
  finished_parked_redraw_alarms refuse-unknown-verdict 'done: ready in branch fm/parked' \
    'state: done · source: status-log · ready in branch fm/parked' "$redraw" '' \
    || fail "a done lane with no recognised idle verdict stopped alarming on a redraw"
  finished_parked_refusal_logged "$FINISHED_PARKED_CASE_STATE" 'idle pane: busy-state verdict is unknown missing'
  pass "finished-and-parked exemption is refused, with the refusing signal logged, for open decisions, blockers, background work, and unrecognised verdicts"
}

# --- stale pane, STALE terminal status overridden by an active run: absorbed ---
# Regression for the 2026-07 herdr false-surface incidents: a crew's own status
# log gets no new entry once firstmate hands it to a no-mistakes validation
# (AGENTS.md's sparse status-reporting contract), so the log keeps showing its
# pre-validation "done:" line as the LAST line for the run's entire (possibly
# many-minutes) duration. stale_is_terminal alone has no run-step awareness and
# would treat that leftover as still-current every time the pane goes quiet,
# immediately surfacing a crew that is actively validating. crew_is_provably_working
# must get a chance to override a captain-relevant-but-stale status line, exactly
# as it already does for a plain non-terminal one.
test_stale_terminal_status_overridden_by_active_run() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale-overridden); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-validating"
  printf 'no-mistakes axi run: validating...' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/validating.meta"
  # The crew reported done BEFORE firstmate triggered no-mistakes validation;
  # this line never gets superseded by a newer status-log entry while the
  # pipeline itself runs.
  printf 'done: implementation complete, ready to validate\n' > "$state/validating.status"
  sig=$(seen_sig "$state/validating.status"); printf '%s' "$sig" > "$state/.seen-validating_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "no-mistakes axi run: validating...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Phase A: a high escalation threshold means the first sighting is absorbed,
  # not surfaced, despite the captain-relevant "done:" status-log line.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a stale terminal-looking status the run-step overrides (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "the overridden stale terminal status printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "the overridden stale terminal status enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  [ ! -e "$state/.hb-surfaced-validating" ] || fail "an absorbed wake must not mark the status line as surfaced"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: backdate the idle timer past the threshold; the run genuinely
  # wedges and the next poll escalates exactly like the non-terminal case.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not escalate an overridden stale terminal status past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  unset FM_FAKE_CREW_STATE
  pass "a stale terminal-looking status is overridden and absorbed while a run is actively working, then wedge-escalated"
}

# --- non-terminal stale, crew provably working: absorbed, then wedge-escalated ---
# A provably-working crew (an actively-running pipeline) legitimately sits on a
# static pane (e.g. waiting on CI), so a non-terminal stale is absorbed and only
# the wedge timer eventually escalates it - the low-churn behavior preserved.

test_nonterminal_stale_provably_working_absorbed_then_escalated() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-working); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet.meta"
  # Non-terminal status, and prime .seen-* so the signal scan does not pre-empt
  # the stale path.
  printf 'working: still compiling\n' > "$state/quiet.status"
  sig=$(seen_sig "$state/quiet.status"); printf '%s' "$sig" > "$state/.seen-quiet_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'

  # Phase A: a high escalation threshold means the first sighting is absorbed.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a fresh provably-working non-terminal stale (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh provably-working stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh provably-working stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: backdate the idle timer past the threshold; the next run escalates.
  # (The subsequent-sight timer path does not re-read the crew state.)
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not escalate a provably-working non-terminal stale past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer was not cleared after escalation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the wedge escalation failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "wedge escalation was not queued"
  pass "provably-working non-terminal stale is absorbed on first sight, then wedge-escalated past the threshold"
}


# --- a record whose agent is GONE reports once, instead of alarming forever ---
# Observed on a live fleet: two finished lanes reached 226 and 203 CONSECUTIVE
# wedge escalations, one alarm roughly every FM_STALE_ESCALATE_SECS, indefinitely -
# from lanes with no agent running at all. `bin/fm-control.sh <id> exit` answered
# `already-stopped` and `bin/fm-crew-state.sh` read `failed - run failed`. Closing
# the pane did not stop it either: with the pane gone (`herdr pane read` ->
# `pane_not_found`) the count still climbed, because the poll is driven by the
# durable record's `window=` line, not by the pane. The escalate path clears its
# own idle timer and re-arms with nothing bounding the count, and a dead agent's
# pane never churns to reset it, so the ladder had no ceiling. The cost is not the
# repetition: it is that ~400 notifications a day from two finished lanes drown
# the alarms that matter, and the captain stopped reading them.
#
# fm_backend_agent_state already separated an agent that is THINKING from one that
# is gone; the escalation path simply never asked it. Both directions are pinned
# below, for the reason the declared-wait cases above give: a bound proved only in
# the quiet direction is indistinguishable from deleting wedge detection.
# Related, and deliberately NOT closed by this: upstream #4412, #4482, #4316.

# The two endpoint verdicts that are PROOF an agent is gone, as the lane fixture
# above reaches them: `dead` is the recorded window still present in the session
# inventory with a bare shell in front of it (the husk a crashed agent leaves),
# and `missing` is an inventory that no longer carries that window at all.
gone_endpoint_env() {  # <dead|missing> -> assignments for the round below
  case "$1" in
    dead)    FM_TEST_PANE_COMMAND=bash FM_TEST_TMUX_WINDOWS=fm-wedge ;;
    missing) FM_TEST_PANE_COMMAND=bash FM_TEST_TMUX_WINDOWS=fm-someone-else ;;
  esac
}

test_gone_endpoint_reports_once_instead_of_escalating_forever() {
  local dir state fakebin out capture window key verdict round
  local failed='state: failed · source: run-step · run failed'
  window="test:fm-wedge"; key=$(watch_window_key "$window")
  for verdict in dead missing; do
    dir=$(wedge_threshold_fixture "gone-endpoint-$verdict" 'working: still compiling' 0)
    state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"
    gone_endpoint_env "$verdict"
    export FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS

    wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" exit \
      || fail "a $verdict endpoint was never reported at the wedge threshold: $(cat "$out")"
    grep -F "agent $verdict" "$out" >/dev/null \
      || fail "the $verdict report did not name the endpoint verdict: $(cat "$out")"
    grep -F 'possible wedge' "$out" >/dev/null \
      && fail "a $verdict endpoint was still reported as a possible wedge: $(cat "$out")"
    [ "$(wedge_stale_wakes "$state" "$window")" -eq 1 ] \
      || fail "a $verdict endpoint queued $(wedge_stale_wakes "$state" "$window") wakes instead of one"
    [ ! -e "$state/.wedge-escalations-$key" ] \
      || fail "a $verdict endpoint advanced the wedge escalation count"
    ack_stopped_cycle "$state" || fail "could not acknowledge the $verdict report"

    # The defect itself: every later threshold repeated the alarm, 226 times over.
    # Each of these rounds is several thresholds, and every one must stay quiet.
    round=1
    while [ "$round" -le 3 ]; do
      : > "$out"
      wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" absorb \
        || fail "a $verdict endpoint re-alarmed on later threshold $round: $(cat "$out")"
      [ "$(wedge_stale_wakes "$state" "$window")" -eq 0 ] \
        || fail "a $verdict endpoint queued a repeat wake on round $round: $(cat "$state/.wake-queue")"
      [ ! -e "$state/.wedge-escalations-$key" ] \
        || fail "a $verdict endpoint advanced the escalation count on round $round"
      round=$((round + 1))
    done
    unset FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  done
  pass "a record whose endpoint is dead or missing reports itself once and is never re-escalated"
}

# The load-bearing direction. A genuinely wedged LIVE agent must escalate exactly
# as it did before, and so must every verdict short of proof: an unattributable
# foreground process (`ambiguous`) and an unreadable endpoint keep the identical
# schedule, reason and count, because neither shows the agent is gone.
test_live_and_unproven_endpoints_still_wedge_escalate() {
  local dir state fakebin out capture window key spec verdict comm inventory
  local working='state: working · source: run-step · ci running'
  window="test:fm-wedge"; key=$(watch_window_key "$window")
  for spec in 'alive|grok|fm-wedge' 'ambiguous|node|fm-wedge' 'unreadable||fm-wedge'; do
    verdict=${spec%%|*}; comm=${spec#*|}; inventory=${comm#*|}; comm=${comm%%|*}
    dir=$(wedge_threshold_fixture "wedge-live-$verdict" 'working: still compiling' 0)
    state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"
    FM_TEST_PANE_COMMAND=$comm FM_TEST_TMUX_WINDOWS=$inventory
    export FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS

    wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
      || fail "an $verdict endpoint stopped escalating at the wedge threshold: $(cat "$out")"
    grep -F 'possible wedge, escalation 1' "$out" >/dev/null \
      || fail "an $verdict endpoint lost its wedge reason: $(cat "$out")"
    [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || true)" = 1 ] \
      || fail "an $verdict endpoint did not advance the escalation count"
    ack_stopped_cycle "$state" || fail "could not acknowledge the $verdict escalation"

    # And it keeps escalating, with the count climbing exactly as it always did.
    : > "$out"
    wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
      || fail "an $verdict endpoint escalated only once: $(cat "$out")"
    grep -F 'possible wedge, escalation 2' "$out" >/dev/null \
      || fail "an $verdict endpoint did not keep counting: $(cat "$out")"
    ack_stopped_cycle "$state" || fail "could not acknowledge the second $verdict escalation"
    unset FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  done
  pass "a live wedged agent, an unattributable one, and an unreadable endpoint escalate unchanged"
}

# --- opt-in operator guards consulted at the wedge threshold -----------------
# Upstream kunchenguid/firstmate#6919: docs/jev-guards.md says a CRITICAL guard
# verdict explains worker silence and its caller should not escalate a wedge
# while it holds, but nothing called a guard. config/wedge-evidence-guards lists
# operator guard executables the at-threshold branch consults after every other
# deferral and the dead-endpoint probe. Each case pins one direction, and the
# unconfigured case is pinned against an armed control so its zero guard calls
# cannot be a fixture that never reached the consult.

# Write one guard executable into the case. Every call appends the task,
# endpoint and argv it received to <case-dir>/guard.calls before <body> runs.
make_wedge_guard() {  # <case-dir> <name> <body> -> guard path
  local dir=$1 name=$2 body=$3 f
  mkdir -p "$dir/guards"
  f="$dir/guards/$name"
  # shellcheck disable=SC2016 # single quotes are deliberate: the guard's own variables expand when the guard runs, not here
  printf '#!/bin/sh\nprintf "%%s %%s %%s\\n" "$FM_GUARD_TASK" "$FM_GUARD_ENDPOINT" "$*" >> "%s/guard.calls"\n%s\n' \
    "$dir" "$body" > "$f"
  chmod 700 "$f"
  printf '%s\n' "$f"
}

arm_wedge_guards() {  # <case-dir> <guard-path>...
  local dir=$1
  shift
  printf '%s\n' '# operator guards' '' "$@" > "$dir/config/wedge-evidence-guards"
  chmod 600 "$dir/config/wedge-evidence-guards"
}

wedge_guard_calls() {  # <case-dir>
  if [ -e "$1/guard.calls" ]; then wc -l < "$1/guard.calls" | tr -d ' '; else echo 0; fi
}

WEDGE_GUARD_CRITICAL='printf "%s\n" "{\"name\":\"ticket\",\"status\":\"CRITICAL\",\"recommendation\":\"ticket 7 is held by a live job\"}"'

test_wedge_guards_absent_config_keeps_the_unchanged_ladder() {
  local dir state fakebin out capture window key n guard
  local working='state: working · source: run-step · ci running'
  window="test:fm-wedge"; key=$(watch_window_key "$window")

  dir=$(wedge_threshold_fixture guards-absent 'working: still compiling' 0)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"
  make_wedge_guard "$dir" ticket "$WEDGE_GUARD_CRITICAL" >/dev/null
  [ ! -e "$dir/config/wedge-evidence-guards" ] \
    || fail "the unconfigured fixture armed the guards, so it proves nothing"
  n=1
  while [ "$n" -le 3 ]; do
    wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
      || fail "an unconfigured home stopped escalating at threshold $n: $(cat "$out")"
    ack_stopped_cycle "$state" || fail "could not acknowledge unconfigured escalation $n"
    [ "$n" -ge 3 ] \
      || grep -E "^stale: $window \(idle [0-9]+s, possible wedge, escalation $n\)\$" "$out" >/dev/null \
      || fail "an unconfigured home changed escalation $n's reason: $(cat "$out")"
    n=$((n + 1))
  done
  grep -F 'escalation 3, demand-deep-inspection: same pane has wedge-escalated 3 times in a row - do not re-absorb on the run-step/pane state alone)' "$out" >/dev/null \
    || fail "an unconfigured home lost the demand-deep-inspection wording: $(cat "$out")"
  grep -F 'guard' "$out" >/dev/null && fail "an unconfigured home named a guard: $(cat "$out")"
  [ "$(wedge_guard_calls "$dir")" -eq 0 ] \
    || fail "an unconfigured home ran a guard $(wedge_guard_calls "$dir") time(s)"
  [ ! -e "$state/.guard-deferrals-$key" ] || fail "an unconfigured home wrote a guard-deferral record"

  # The same fixture with only the config added must reach the guard.
  dir=$(wedge_threshold_fixture guards-armed-control 'working: still compiling' 0)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"
  guard=$(make_wedge_guard "$dir" ticket "$WEDGE_GUARD_CRITICAL")
  arm_wedge_guards "$dir" "$guard"
  FM_WEDGE_GUARD_DEFER_MAX=0 wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
    || fail "the armed control did not escalate with a zero deferral cap: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the armed control"
  [ "$(wedge_guard_calls "$dir")" -gt 0 ] \
    || fail "the armed control ran no guard, so the zero above proves nothing"
  pass "with config/wedge-evidence-guards absent no guard runs and the ladder, timing and wording are unchanged"
}

test_wedge_guard_critical_defers_one_window_at_a_time_up_to_the_cap() {
  local dir state fakebin out capture window key guard
  local working='state: working · source: run-step · ci running'
  window="test:fm-wedge"; key=$(watch_window_key "$window")
  dir=$(wedge_threshold_fixture guards-critical 'working: running the remote suite' 0)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"
  guard=$(make_wedge_guard "$dir" ticket "$WEDGE_GUARD_CRITICAL")
  arm_wedge_guards "$dir" "$guard"
  export FM_WEDGE_GUARD_DEFER_MAX=2

  # Two thresholds are deferred, one window each, and the third escalates
  # anyway: the guard is asked once per window, never twice in one.
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
    || fail "a CRITICAL guard silenced the lane past its deferral cap: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the capped escalation"
  [ "$(wedge_guard_calls "$dir")" -eq 3 ] \
    || fail "a cap of 2 asked the guard $(wedge_guard_calls "$dir") time(s) before escalating, not 3: $(cat "$dir/guard.calls")"
  grep -Fx "wedge $window --json" "$dir/guard.calls" >/dev/null \
    || fail "the guard did not receive the task, endpoint and --json: $(cat "$dir/guard.calls")"
  grep -F "possible wedge, escalation 1; guard ticket still reports CRITICAL (ticket 7 is held by a live job) after its consecutive-deferral cap, so recheck the lane)" "$out" >/dev/null \
    || fail "the capped escalation did not name the guard and its reason: $(cat "$out")"
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null)" = 1 ] \
    || fail "guard deferrals advanced the escalation count"
  [ ! -e "$state/.guard-deferrals-$key" ] || fail "the escalation did not end the deferral run"

  # The escalation ended the run, so a guard that stays CRITICAL still lets the
  # lane escalate once every cap+1 windows, with the count climbing as before.
  : > "$out"
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
    || fail "a CRITICAL guard silenced the lane after its first capped escalation: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the second capped escalation"
  grep -F "possible wedge, escalation 2; guard ticket still reports CRITICAL" "$out" >/dev/null \
    || fail "the second capped escalation did not keep counting: $(cat "$out")"

  # The run is a durable record, not memory: a restarted watcher resumes it.
  dir=$(wedge_threshold_fixture guards-restart 'working: running the remote suite' 0 5)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"
  guard=$(make_wedge_guard "$dir" ticket "$WEDGE_GUARD_CRITICAL")
  arm_wedge_guards "$dir" "$guard"
  printf '2\n' > "$state/.guard-deferrals-$key"
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
    || fail "a restarted watcher forgot the deferral run: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the restarted escalation"
  [ "$(wedge_guard_calls "$dir")" -eq 1 ] \
    || fail "a restarted watcher deferred again past a recorded full run: $(cat "$dir/guard.calls")"
  unset FM_WEDGE_GUARD_DEFER_MAX
  pass "a CRITICAL guard defers one window at a time, the cap escalates naming the guard, and the run survives a restart"
}

test_wedge_guard_failures_fail_open() {
  local dir state fakebin out capture window key spec label body guard
  local working='state: working · source: run-step · ci running'
  window="test:fm-wedge"; key=$(watch_window_key "$window")
  for spec in \
    'timeout|sleep 10' \
    'nonzero|printf "%s\n" "{\"status\":\"CRITICAL\",\"recommendation\":\"r\"}"; exit 3' \
    'malformed|printf "%s\n" "CRITICAL ticket 7"' \
    'two-documents|printf "%s\n" "{\"status\":\"CRITICAL\",\"recommendation\":\"r\"}" "{\"status\":\"OK\",\"recommendation\":\"r\"}"' \
    'empty-reason|printf "%s\n" "{\"status\":\"CRITICAL\",\"recommendation\":\" \"}"' \
    'unknown|printf "%s\n" "{\"status\":\"UNKNOWN\",\"recommendation\":\"cannot read the queue\"}"' \
    'warning|printf "%s\n" "{\"status\":\"WARNING\",\"recommendation\":\"queue is slow\"}"'; do
    label=${spec%%|*}; body=${spec#*|}
    dir=$(wedge_threshold_fixture "guards-fail-open-$label" 'working: still compiling' 0)
    state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"
    guard=$(make_wedge_guard "$dir" "$label" "$body")
    arm_wedge_guards "$dir" "$guard"
    FM_WEDGE_GUARD_TIMEOUT_SECS=1 wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
      || fail "a $label guard took the ladder away: $(cat "$out")"
    ack_stopped_cycle "$state" || fail "could not acknowledge the $label escalation"
    grep -E "^stale: $window \(idle [0-9]+s, possible wedge, escalation 1\)$" "$out" >/dev/null \
      || fail "a $label guard changed the escalation: $(cat "$out")"
    [ "$(wedge_guard_calls "$dir")" -ge 1 ] || fail "the $label guard was never asked, so this proves nothing"
    [ ! -e "$state/.guard-deferrals-$key" ] || fail "a $label guard recorded a deferral"
  done

  # Untrusted configuration is never executed: a group-writable list, and a
  # listed guard writable by others, each keep the unchanged escalation.
  for label in config guard; do
    dir=$(wedge_threshold_fixture "guards-untrusted-$label" 'working: still compiling' 0)
    state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"
    guard=$(make_wedge_guard "$dir" ticket "$WEDGE_GUARD_CRITICAL")
    arm_wedge_guards "$dir" "$guard"
    case "$label" in
      config) chmod 660 "$dir/config/wedge-evidence-guards" ;;
      guard) chmod 777 "$guard" ;;
    esac
    wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
      || fail "an untrusted $label took the ladder away: $(cat "$out")"
    ack_stopped_cycle "$state" || fail "could not acknowledge the untrusted-$label escalation"
    grep -F 'possible wedge, escalation 1)' "$out" >/dev/null \
      || fail "an untrusted $label changed the escalation: $(cat "$out")"
    [ "$(wedge_guard_calls "$dir")" -eq 0 ] || fail "an untrusted $label was executed"
  done
  pass "a guard that times out, fails, answers malformed, UNKNOWN or WARNING, or is untrusted leaves the ladder unchanged"
}

test_wedge_guard_never_defers_a_gone_endpoint() {
  local dir state fakebin out capture window guard
  local failed='state: failed · source: run-step · run failed'
  window="test:fm-wedge"
  dir=$(wedge_threshold_fixture guards-gone 'working: still compiling' 0)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"
  guard=$(make_wedge_guard "$dir" ticket "$WEDGE_GUARD_CRITICAL")
  arm_wedge_guards "$dir" "$guard"
  gone_endpoint_env missing; export FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" exit \
    || fail "a CRITICAL guard hid a gone endpoint: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the gone report"
  unset FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  grep -F 'agent missing' "$out" >/dev/null || fail "the gone endpoint was not reported as gone: $(cat "$out")"
  [ "$(wedge_guard_calls "$dir")" -eq 0 ] || fail "a guard was asked about a gone endpoint"
  pass "a gone endpoint is reported before any guard is asked, so a guard never defers it"
}

# Reporting once must not mean reporting once forever: a replacement launched into
# the same window has to get the full alarm back, and its own later death has to be
# reported again rather than silenced by the record of the first one.
test_gone_report_rearms_when_the_endpoint_comes_back() {
  local dir state fakebin out capture window key
  local failed='state: failed · source: run-step · run failed'
  local working='state: working · source: run-step · ci running'
  window="test:fm-wedge"; key=$(watch_window_key "$window")
  dir=$(wedge_threshold_fixture gone-rearm 'working: still compiling' 0)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"

  gone_endpoint_env missing; export FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" exit \
    || fail "the gone endpoint was never reported: $(cat "$out")"
  [ -s "$state/.dead-reported-$key" ] || fail "the once-only report left no record of itself"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first gone report"

  # A replacement is launched into the same window and then wedges for real.
  FM_TEST_PANE_COMMAND=grok FM_TEST_TMUX_WINDOWS=fm-wedge
  : > "$out"
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" exit \
    || fail "a replacement agent's wedge was swallowed by the earlier gone report: $(cat "$out")"
  grep -F 'possible wedge, escalation' "$out" >/dev/null \
    || fail "a replacement agent did not escalate as a wedge: $(cat "$out")"
  [ ! -e "$state/.dead-reported-$key" ] \
    || fail "the once-only record survived an endpoint that reads live again"
  ack_stopped_cycle "$state" || fail "could not acknowledge the replacement's wedge escalation"

  # And when the replacement dies too, that death is reported in full.
  gone_endpoint_env dead
  : > "$out"
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" exit \
    || fail "a second death in the same window was never reported: $(cat "$out")"
  grep -F 'agent dead' "$out" >/dev/null \
    || fail "a second death was not reported as a gone endpoint: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the second gone report"
  unset FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  pass "the once-only gone report re-arms when the endpoint comes back, and reports a later death again"
}

# The swallow the once-marker must be bound against: death #1 is reported, then a
# replacement launches into the same window - churning the pane hash, which
# resets the stale suppressor, wedge timer and escalation count while NO reset
# site touches the once-marker - and then the replacement itself dies and the
# pane settles static at ITS hash. The relaunch round ends before any threshold,
# so no backend probe ever read the replacement alive; no incarnation token is
# armed for this fixture, so the marker's pane-hash fallback is all that can tell
# this death apart from the one already reported, and the second death must
# report in full, while later thresholds on the SAME dead pane stay
# silent and never advance the escalation count.
test_second_death_after_a_same_window_relaunch_reports_in_full() {
  local dir state fakebin out capture window key
  local failed='state: failed · source: run-step · run failed'
  local working='state: working · source: run-step · ci running'
  window="test:fm-wedge"; key=$(watch_window_key "$window")
  dir=$(wedge_threshold_fixture gone-relaunch-swallow 'working: still compiling' 0)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"

  # Death #1: the endpoint is gone and reported once, in full.
  gone_endpoint_env missing; export FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" exit \
    || fail "the first death was never reported: $(cat "$out")"
  grep -F 'agent missing' "$out" >/dev/null \
    || fail "the first death report did not name the endpoint verdict: $(cat "$out")"
  [ -s "$state/.dead-reported-$key" ] || fail "the first death left no once-record"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first death report"

  # A replacement launches: the pane churns and the bookkeeping resets, but the
  # round ends before the fresh timer could reach a threshold, so no probe runs
  # and the once-record survives the churn untouched.
  FM_TEST_PANE_COMMAND=grok FM_TEST_TMUX_WINDOWS=fm-wedge
  printf '%s\n' 'waiting on the build queue' > "$capture"
  : > "$out"
  FM_TEST_STALE_ESCALATE=999 wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$working" absorb \
    || fail "a replacement launch churned the pane without absorbing: $(cat "$out")"
  grep -F 'possible wedge' "$out" >/dev/null \
    && fail "the relaunch round escalated before its fresh window elapsed: $(cat "$out")"
  [ -s "$state/.dead-reported-$key" ] \
    || fail "the relaunch churn dropped the first death's once-record"
  [ ! -e "$state/.wedge-escalations-$key" ] \
    || fail "the relaunch churn left a wedge escalation count behind"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 0 ] \
    || fail "the relaunch churn queued a wake: $(cat "$state/.wake-queue")"

  # The replacement dies too, without any intervening probe reading it alive:
  # the second death must still produce its own detailed report naming the
  # verdict, and must not be absorbed by the first death's record.
  gone_endpoint_env missing
  : > "$out"
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" exit \
    || fail "a second death after a same-window relaunch was never reported: $(cat "$out")"
  grep -F 'agent missing' "$out" >/dev/null \
    || fail "the second death was not reported as a gone endpoint: $(cat "$out")"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 1 ] \
    || fail "the second death queued $(wedge_stale_wakes "$state" "$window") wakes instead of one"
  [ ! -e "$state/.wedge-escalations-$key" ] \
    || fail "the second death advanced the wedge escalation count"
  ack_stopped_cycle "$state" || fail "could not acknowledge the second death report"

  # And later thresholds on the same unchanged dead pane stay silent: the
  # bound still holds once the replacement's own death is the reported one.
  : > "$out"
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" absorb \
    || fail "an unchanged dead pane re-alarmed after the second report: $(cat "$out")"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 0 ] \
    || fail "an unchanged dead pane queued a repeat wake: $(cat "$state/.wake-queue")"
  [ ! -e "$state/.wedge-escalations-$key" ] \
    || fail "an unchanged dead pane advanced the escalation count"
  unset FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  pass "a second death after a same-window relaunch reports in full without a live probe, and an unchanged dead pane stays silent"
}

# The collision the pane-hash discriminator cannot see: a successor whose dead
# display is BYTE-IDENTICAL to the death already reported - the common case,
# since a dead husk display is deterministic (a bare shell in the same cwd,
# restored empty scrollback). The successor dies without any threshold probe
# reading it alive, so the pane never churns and no hash change can announce the
# replacement; only the busy incarnation, re-armed through the real writer
# (bin/fm-busy-event.sh arm, exactly as a relaunch replaces the previous one),
# can tell this death from the reported one. It must report in full, while later
# thresholds on the same dead pane under the SAME incarnation still absorb and
# never advance the escalation count.
test_identical_dead_display_of_a_successor_still_reports() {
  local dir state fakebin out capture window key
  local failed='state: failed · source: run-step · run failed'
  window="test:fm-wedge"; key=$(watch_window_key "$window")
  dir=$(wedge_threshold_fixture identical-dead-display 'working: still compiling' 0)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"

  # The lane's busy contract is armed at spawn, so the first death's once-record
  # is keyed on that incarnation.
  "$ROOT/bin/fm-busy-event.sh" arm "$state" wedge >/dev/null \
    || fail "could not arm the lane's busy incarnation"

  # Death #1: the endpoint is gone and reported once, in full.
  gone_endpoint_env missing; export FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" exit \
    || fail "the first death was never reported: $(cat "$out")"
  grep -F 'agent missing' "$out" >/dev/null \
    || fail "the first death report did not name the endpoint verdict: $(cat "$out")"
  [ -s "$state/.dead-reported-$key" ] || fail "the first death left no once-record"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 1 ] \
    || fail "the first death queued $(wedge_stale_wakes "$state" "$window") wakes instead of one"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first death report"

  # A successor occupies the lane: the relaunch re-arms the busy incarnation
  # through the real writer, and the successor stays quiet under the threshold
  # for a round, so no probe reads it alive and the pane never churns - the
  # display captured here and in the death rounds is byte-identical throughout.
  "$ROOT/bin/fm-busy-event.sh" arm "$state" wedge >/dev/null \
    || fail "could not re-arm the successor's busy incarnation"
  : > "$out"
  FM_TEST_STALE_ESCALATE=999 wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" absorb \
    || fail "the successor's quiet round was never absorbed: $(cat "$out")"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 0 ] \
    || fail "the successor's quiet round queued a wake: $(cat "$state/.wake-queue")"

  # The successor dies into the same byte-identical display. A pane-hash marker
  # absorbs this death silently; the incarnation half must report it in full.
  : > "$out"
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" exit \
    || fail "a byte-identical dead display absorbed the successor's death: $(cat "$out")"
  grep -F 'agent missing' "$out" >/dev/null \
    || fail "the successor's death was not reported as a gone endpoint: $(cat "$out")"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 1 ] \
    || fail "the successor's death queued $(wedge_stale_wakes "$state" "$window") wakes instead of one"
  [ ! -e "$state/.wedge-escalations-$key" ] \
    || fail "the successor's death advanced the wedge escalation count"
  ack_stopped_cycle "$state" || fail "could not acknowledge the successor's death report"

  # Later thresholds on the same unchanged dead pane under the SAME incarnation
  # stay silent: the once-only bound still holds within one incarnation.
  : > "$out"
  wedge_threshold_round "$state" "$fakebin" "$out" "$capture" "$window" "$failed" absorb \
    || fail "an unchanged dead pane re-alarmed under the same incarnation: $(cat "$out")"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 0 ] \
    || fail "an unchanged dead pane queued a repeat wake: $(cat "$state/.wake-queue")"
  [ ! -e "$state/.wedge-escalations-$key" ] \
    || fail "an unchanged dead pane advanced the escalation count"
  unset FM_TEST_PANE_COMMAND FM_TEST_TMUX_WINDOWS
  pass "a successor's byte-identical dead display reports in full, and the same incarnation still absorbs"
}

# --- consecutive wedge escalations on the same pane demand deep inspection ----
# Root cause of the PR #252 incident's ~20 minutes of unnoticed green: each
# wedge escalation fires, gets classified as "still validating" one poll later
# (the timer restarts, see wedge_timer_check), and repeats forever on a pane
# that never changes. A single escalation reason looks identical every round,
# so nothing in the payload itself signals "this has now happened N times in a
# row" - that judgment call was left entirely to the supervisor noticing the
# repetition on its own. This is the safety-net fix: past
# FM_WEDGE_DEMAND_INSPECT_COUNT consecutive escalations on the SAME pane, the
# wake reason itself carries a "demand-deep-inspection" marker.

test_wedge_escalation_marks_demand_deep_inspection_after_threshold() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_case wedge-escalation); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged.status"
  sig=$(seen_sig "$state/wedged.status"); printf '%s' "$sig" > "$state/.seen-wedged_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Priming round: first sighting of this stale hash classifies and absorbs it
  # (establishing .stale-$key and starting the wedge timer) without going
  # through wedge_timer_check at all - mirrors the existing wedge tests' Phase A.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited on the priming round (should absorb): $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional wedge priming stop"

  n=1
  while [ "$n" -le 3 ]; do
    # Backdate the wedge timer past the threshold before each round, mirroring
    # the existing wedge-escalation tests' Phase B (the subsequent-sight timer
    # path does not re-read the crew state).
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 100 || fail "watcher did not escalate on consecutive wedge round $n: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    ack_stopped_cycle "$state" || fail "could not acknowledge wedge escalation round $n"
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "escalation counter did not persist across consecutive rounds"
  unset FM_FAKE_CREW_STATE
  pass "consecutive wedge escalations on the same pane accumulate and demand deep inspection at the threshold"
}

test_wedge_escalation_resets_when_pane_becomes_active() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case wedge-escalation-reset); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged-reset"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged-reset.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged-reset.status"
  sig=$(seen_sig "$state/wedged-reset.status"); printf '%s' "$sig" > "$state/.seen-wedged-reset_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # Pre-seed one escalation as if a prior wedge round already fired.
  printf '1\n' > "$state/.wedge-escalations-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # The pane content changes (the crew is active again): the hash no longer
  # matches, so the watcher resets escalation bookkeeping instead of escalating.
  printf 'new output, crew active again' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited on a fresh (changed) pane hash: $(cat "$out")"
  fi
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a changed pane hash did not reset the wedge-escalation counter"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a pane becoming active again resets the consecutive wedge-escalation counter"
}

test_pi_stream_silence_uses_inspection_timer() {
  local dir state fakebin out capture_file window key gen snapshot pid mode enabled
  for mode in enabled disabled negative invalid_option leading maximum overflow closed foreign fresh malformed stale resumed racing; do
    dir=$(make_case "pi-stream-$mode"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-stream-$mode"
    key=$(watch_window_key "$window")
    printf 'Working...' > "$capture_file"
    printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/stream.meta"
    record_pi_busy "$state" stream
    gen=$(cat "$state/stream.busy-gen")
    "$ROOT/bin/fm-busy-event.sh" stream "$state" stream open --gen "$gen" --request 1
    # Backdate the owned protocol fixture, not production source or a UI guess.
    snapshot="v1 gen=$gen request=1 rev=1 ts=$(( $(date +%s) - 600 ))"
    printf '%s\n' "$snapshot" > "$state/stream.model-stream"
    printf 'working: setup complete\n' > "$state/stream.status"
    seen_sig "$state/stream.status" > "$state/.seen-stream_status"
    enabled=300
    case "$mode" in
      disabled) enabled=0 ;;
      negative) enabled=-1 ;;
      invalid_option) enabled=invalid ;;
      leading) enabled=00300 ;;
      maximum) enabled=999999999 ;;
      overflow) enabled=1000000000 ;;
      closed) "$ROOT/bin/fm-busy-event.sh" stream "$state" stream close --gen "$gen" --request 1 ;;
      foreign) printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/stream.meta"
               "$ROOT/bin/fm-busy-event.sh" apply "$state" stream busy --gen "$gen" --source claude-hook --event start ;;
      fresh) "$ROOT/bin/fm-busy-event.sh" stream "$state" stream progress --gen "$gen" --request 1 ;;
      malformed) printf 'malformed\n' > "$state/stream.model-stream" ;;
      stale) record_pi_busy "$state" stream
             printf '%s\n' "$snapshot" > "$state/stream.model-stream" ;;
    esac
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS="$enabled" FM_BUSY_TURN_MAX_SECS=99999 \
      FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$WATCH" > "$out" &
    pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "stream case $mode surfaced before inspection delay: $(cat "$out")"; }
    if [ "$mode" = enabled ] || [ "$mode" = leading ] || [ "$mode" = resumed ] || [ "$mode" = racing ]; then
      [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "expired stream did not enter inspection timer"; }
    else
      [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "$mode stream started inspection timer"; }
    fi
    reap "$pid"
    if [ "$mode" = enabled ] || [ "$mode" = resumed ] || [ "$mode" = racing ]; then
      ack_stopped_cycle "$state" || fail "cannot acknowledge test stop"
      echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
      printf 'Working... next tick' > "$capture_file"
      if [ "$mode" = resumed ]; then
        "$ROOT/bin/fm-busy-event.sh" stream "$state" stream progress --gen "$gen" --request 1
      elif [ "$mode" = racing ]; then
        # The recovery-grade endpoint read runs inside the escalation path.
        # Close the request there to exercise the final evidence revalidation.
        mv "$fakebin/tmux" "$fakebin/tmux-base"
        cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = display-message ]; then
  date +%s > "$state/.wedge-permanent-$key"
  date +%s > "$state/.wedge-terminal-queued-$key"
  "$ROOT/bin/fm-busy-event.sh" stream "$state" stream close --gen "$gen" --request 1
  touch "$dir/race-fired"
  exit 1
fi
exec "$fakebin/tmux-base" "\$@"
SH
        chmod +x "$fakebin/tmux"
      fi
      PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
        FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS=300 FM_BUSY_TURN_MAX_SECS=99999 \
        FM_WEDGE_MAX_ESCALATIONS=0 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        "$WATCH" > "$out" &
      pid=$!
      if [ "$mode" = enabled ]; then
        wait_for_exit "$pid" 100 || { reap "$pid"; fail "expired stream never surfaced"; }
        grep -F 'model stream silent for' "$out" >/dev/null || fail "stream reason missing: $(cat "$out")"
        grep -F 'possible wedge' "$out" >/dev/null || fail "stream bypassed inspection reason"
      else
        wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$mode request published obsolete stream inspection: $(cat "$out")"; }
        [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "$mode request retained obsolete timer"; }
        [ ! -s "$out" ] || { reap "$pid"; fail "$mode request produced a wake"; }
        if [ "$mode" = racing ]; then
          [ -e "$dir/race-fired" ] && [ ! -e "$state/stream.model-stream" ] || { reap "$pid"; fail "notification-time close was not exercised"; }
        fi
        [ ! -e "$state/.wedge-permanent-$key" ] && [ ! -e "$state/.wedge-terminal-queued-$key" ] || { reap "$pid"; fail "$mode retained old cap markers"; }
        reap "$pid"
      fi
    fi
  done
  pass "opted-in current stream silence uses inspection delay across changing panes; disabled, tool, and foreign phases do not"
}

test_pi_model_progress_and_legacy_fallback() {
  local dir state fakebin out capture_file window key gen pid mode enabled
  for mode in enabled disabled stale malformed closed replaced; do
    dir=$(make_case "pi-anchor-$mode"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-anchor-$mode"
    key=$(watch_window_key "$window")
    printf 'Working...' > "$capture_file"
    printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/stream.meta"
    record_pi_busy "$state" stream
    gen=$(cat "$state/stream.busy-gen")
    "$ROOT/bin/fm-busy-event.sh" stream "$state" stream open --gen "$gen" --request 1
    if [ "$mode" != closed ] && [ "$mode" != replaced ]; then
      "$ROOT/bin/fm-busy-event.sh" stream "$state" stream progress --gen "$gen" --request 1
      "$ROOT/bin/fm-busy-event.sh" stream "$state" stream close --gen "$gen" --request 1
    else
      printf 'v1 gen=%s request=1 rev=1 ts=%s\n' "$gen" "$(( $(date +%s) - 600 ))" > "$state/stream.model-stream"
    fi
    case "$mode" in
      stale) printf 'v1 gen=obsolete request=1 rev=1 ts=%s\n' "$(date +%s)" > "$state/stream.model-progress" ;;
      malformed) printf 'invalid\n' > "$state/stream.model-progress" ;;
    esac
    touch -t 200001010000 "$state/stream.meta"
    printf 'working: setup complete\n' > "$state/stream.status"
    seen_sig "$state/stream.status" > "$state/.seen-stream_status"
    enabled=300
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS=300 FM_BUSY_TURN_MAX_SECS=60 \
      FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$WATCH" > "$out" &
    pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "anchor $mode escalated early"; }
    if [ "$mode" = enabled ] || [ "$mode" = disabled ]; then
      [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "recent model progress did not postpone legacy bound"; }
    else
      [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "anchor $mode failed to start timer"; }
    fi
    reap "$pid"
    ack_stopped_cycle "$state" || fail "anchor stop acknowledgement failed"
    case "$mode" in
      enabled) continue ;;
      disabled) enabled=0 ;;
      closed) "$ROOT/bin/fm-busy-event.sh" stream "$state" stream close --gen "$gen" --request 1 ;;
      replaced) "$ROOT/bin/fm-busy-event.sh" stream "$state" stream open --gen "$gen" --request 2 ;;
    esac
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    echo 7 > "$state/.wedge-escalations-$key"
    if [ "$mode" = closed ] || [ "$mode" = replaced ]; then
      date +%s > "$state/.wedge-permanent-$key"
      date +%s > "$state/.wedge-terminal-queued-$key"
    fi
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS="$enabled" FM_BUSY_TURN_MAX_SECS=60 \
      FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$WATCH" > "$out" &
    pid=$!
    if [ "$mode" = closed ] || [ "$mode" = replaced ]; then
      wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$mode inherited obsolete stream timer: $(cat "$out")"; }
      [ "$(cat "$state/.stale-since-$key")" -gt "$(( $(date +%s) - 100 ))" ] || { reap "$pid"; fail "$mode timer not reset"; }
      [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "$mode inherited stream escalation count"; }
      [ ! -e "$state/.wedge-permanent-$key" ] && [ ! -e "$state/.wedge-terminal-queued-$key" ] || { reap "$pid"; fail "$mode retained old stream cap markers"; }
      reap "$pid"
    else
      wait_for_exit "$pid" 100 || { reap "$pid"; fail "$mode legacy bound did not inspect"; }
      grep -F 'possible wedge' "$out" >/dev/null || fail "$mode missing legacy inspection"
      if grep -F 'model stream silent' "$out" >/dev/null; then fail "$mode used obsolete stream reason"; fi
    fi
  done
  pass "model progress extends only opted-in bounds and obsolete stream episodes reset before legacy fallback"
}

test_pi_stream_publication_lock_revalidation() {
  local dir state fakebin out capture_file window key gen pid lock_kind action lock real_mkdir real_cat
  local uninterrupted=${1:-0} terminal=${2:-0}
  for lock_kind in queue recovery; do
    for action in close progress replace; do
      dir=$(make_case "pi-publication-$uninterrupted-terminal-$terminal-$lock_kind-$action"); state="$dir/state"; fakebin="$dir/fakebin"
      out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-publication-$lock_kind-$action"
      key=$(watch_window_key "$window")
      printf 'Working...' > "$capture_file"
      printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/stream.meta"
      record_pi_busy "$state" stream
      gen=$(cat "$state/stream.busy-gen")
      "$ROOT/bin/fm-busy-event.sh" stream "$state" stream open --gen "$gen" --request 1
      printf 'v1 gen=%s request=1 rev=1 ts=%s\n' "$gen" "$(( $(date +%s) - 600 ))" > "$state/stream.model-stream"
      printf 'working: setup complete\n' > "$state/stream.status"
      seen_sig "$state/stream.status" > "$state/.seen-stream_status"
      PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
        FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS=300 FM_BUSY_TURN_MAX_SECS=99999 \
        FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        "$WATCH" > "$out" &
      pid=$!
      wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "publication admission failed"; }
      if [ "$uninterrupted" -eq 0 ]; then
        reap "$pid"
        ack_stopped_cycle "$state" || fail "publication stop acknowledgement failed"
      else
        [ ! -e "$state/.watcher-down" ] || { reap "$pid"; fail "fresh watcher unexpectedly has recovery marker"; }
      fi
      lock="$state/.wake-queue.lock"
      [ "$lock_kind" != recovery ] || lock="$state/.watcher-down.lock"
      real_mkdir=$(command -v mkdir)
      real_cat=$(command -v cat)
      cat > "$fakebin/cat" <<SH
#!/usr/bin/env bash
if [ "\${!#}" = "$lock/pid" ] && [ -d "$lock" ]; then printf '1\n' > "$dir/append-blocked"; fi
exec "$real_cat" "\$@"
SH
      chmod +x "$fakebin/cat"
      mv "$fakebin/tmux" "$fakebin/tmux-base"
      cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = display-message ]; then
  if [ ! -e "$dir/lock-created" ]; then
    cat "$state/.watcher-down" > "$dir/prior-recovery" 2>/dev/null || : > "$dir/prior-recovery"
    "$real_mkdir" "$lock"
    printf '%s\n' '$$' > "$lock/pid"
    touch "$dir/lock-created"
  fi
  exit 1
fi
exec "$fakebin/tmux-base" "\$@"
SH
      chmod +x "$fakebin/tmux"
      if [ "$terminal" -eq 1 ]; then
        printf "1\n" > "$state/.wedge-escalations-$key"
      fi
      echo $(( $(date +%s) - 1500 )) > "$state/.stale-since-$key"
      if [ "$uninterrupted" -eq 0 ]; then
        PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
        FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS=300 FM_BUSY_TURN_MAX_SECS=99999 \
        FM_WEDGE_MAX_ESCALATIONS="$terminal" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        "$WATCH" > "$out" &
        pid=$!
      fi
      wait_numeric_file "$dir/append-blocked" 100 || { reap "$pid"; fail "$lock_kind publication wait not exercised"; }
      date +%s > "$state/.wedge-permanent-$key"
      date +%s > "$state/.wedge-terminal-queued-$key"
      case "$action" in
        close) "$ROOT/bin/fm-busy-event.sh" stream "$state" stream close --gen "$gen" --request 1 ;;
        progress) "$ROOT/bin/fm-busy-event.sh" stream "$state" stream progress --gen "$gen" --request 1 ;;
        replace) "$ROOT/bin/fm-busy-event.sh" stream "$state" stream open --gen "$gen" --request 2 ;;
      esac
      rm -f "$lock/pid"
      rmdir "$lock"
      wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$lock_kind/$action published obsolete inspection: $(cat "$out")"; }
      [ ! -s "$out" ] && [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "obsolete publication survived lock wait"; }
      [ ! -e "$state/.stale-since-$key" ] && [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "rejected publication retained escalation"; }
      [ "$(cat "$state/.watcher-down" 2>/dev/null || true)" = "$(cat "$dir/prior-recovery")" ] || { reap "$pid"; fail "$lock_kind/$action rejected append changed prior recovery marker"; }
      [ ! -e "$state/.wedge-permanent-$key" ] && [ ! -e "$state/.wedge-terminal-queued-$key" ] || { reap "$pid"; fail "obsolete terminal append retained cap"; }
      reap "$pid"
    done
  done
  pass "stream close, progress, and replacement cancel publication after queue and recovery lock waits"
}

test_pi_stream_resume_restarts_capped_episode() {
  local dir state fakebin out capture_file window key gen pid round snapshot
  dir=$(make_case pi-stream-restall); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window=test:fm-stream-restall
  key=$(watch_window_key "$window")
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/stream.meta"
  record_pi_busy "$state" stream
  gen=$(cat "$state/stream.busy-gen")
  "$ROOT/bin/fm-busy-event.sh" stream "$state" stream open --gen "$gen" --request 1
  printf 'working: setup complete\n' > "$state/stream.status"
  seen_sig "$state/stream.status" > "$state/.seen-stream_status"
  for round in first resumed; do
    if [ "$round" = resumed ]; then
      "$ROOT/bin/fm-busy-event.sh" stream "$state" stream progress --gen "$gen" --request 1
    fi
    snapshot=$(cat "$state/stream.model-stream")
    printf '%s ts=%s\n' "${snapshot% ts=*}" "$(( $(date +%s) - 600 ))" > "$state/stream.model-stream"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS=300 FM_BUSY_TURN_MAX_SECS=99999 \
      FM_WEDGE_MAX_ESCALATIONS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$WATCH" > "$out" &
    pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$round stream did not start a new inspection timer"; }
    [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "$round stream missing inspection timer"; }
    [ ! -e "$state/.wedge-permanent-$key" ] && [ ! -e "$state/.wedge-terminal-queued-$key" ] || { reap "$pid"; fail "$round stream inherited prior cap"; }
    reap "$pid"
    ack_stopped_cycle "$state" || fail "$round admission acknowledgement failed"
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS=300 FM_BUSY_TURN_MAX_SECS=99999 \
      FM_WEDGE_MAX_ESCALATIONS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 100 || { reap "$pid"; fail "$round stream did not reach cap"; }
    grep -F PERMANENTLY-WEDGED "$out" >/dev/null || fail "$round stream missing terminal notification"
    [ -s "$state/.wedge-permanent-$key" ] && [ -s "$state/.wedge-terminal-queued-$key" ] || fail "$round stream missing cap markers"
    ack_stopped_cycle "$state" || fail "$round cap acknowledgement failed"
  done
  pass "a capped stream that resumes and stalls before rearming starts a fresh episode"
}

test_pi_stream_counter_write_failures() {
  local mode dir state fakebin out capture_file window key gen pid cap status real_rm queue_before
  for mode in uncapped post_append terminal truncation; do
    dir=$(make_case "pi-counter-$mode"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-counter-$mode"
    key=$(watch_window_key "$window")
    printf 'Working...' > "$capture_file"
    printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/stream.meta"
    record_pi_busy "$state" stream
    gen=$(cat "$state/stream.busy-gen")
    "$ROOT/bin/fm-busy-event.sh" stream "$state" stream open --gen "$gen" --request 1
    printf 'v1 gen=%s request=1 rev=1 ts=%s\n' "$gen" "$(( $(date +%s) - 600 ))" > "$state/stream.model-stream"
    printf 'working: setup complete\n' > "$state/stream.status"
    seen_sig "$state/stream.status" > "$state/.seen-stream_status"
    cap=1
    case "$mode" in uncapped) cap=0 ;; post_append) cap=2 ;; esac
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS=300 FM_BUSY_TURN_MAX_SECS=99999 \
      FM_WEDGE_MAX_ESCALATIONS="$cap" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$WATCH" > "$out" &
    pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$mode admission failed"; }
    reap "$pid"
    ack_stopped_cycle "$state" || fail "$mode admission acknowledgement failed"
    if [ "$mode" = truncation ]; then
      real_rm=$(command -v rm)
      cat > "$fakebin/rm" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "$state/.stale-since-$key" ] && [ -e "$state/.wedge-permanent-$key" ]; then
    "$real_rm" -f "$state/.wedge-escalations-$key"
    mkdir -p "$state/.wedge-escalations-$key"
    touch "$dir/fault-fired"
  fi
done
exec "$real_rm" "\$@"
SH
      chmod +x "$fakebin/rm"
    else
      mkdir "$state/.wedge-escalations-$key"
    fi
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS=300 FM_BUSY_TURN_MAX_SECS=99999 \
      FM_WEDGE_MAX_ESCALATIONS="$cap" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$WATCH" > "$out" &
    pid=$!
    status=0
    wait_for_exit "$pid" 100 || status=$?
    [ -d "$state/.wedge-escalations-$key" ] || fail "$mode counter write fault was not exercised"
    [ "$(awk -F '\t' '$3 == "stale" { n++ } END { print n+0 }' "$state/.wake-queue")" -eq 1 ] || fail "$mode lost or duplicated its published notification"
    grep -F 'model stream silent for' "$state/.wake-queue" >/dev/null || fail "$mode did not exercise the stream publication route"
    case "$mode" in
      terminal|truncation) grep -F PERMANENTLY-WEDGED "$state/.wake-queue" >/dev/null || fail "$mode did not publish the terminal row" ;;
      *) grep -F 'possible wedge' "$state/.wake-queue" >/dev/null || fail "$mode did not publish the regular escalation" ;;
    esac
    if [ "$mode" = uncapped ]; then
      [ "$status" -eq 0 ] || fail "uncapped write failure stopped delivery with status $status"
      grep -F 'escalation 1' "$out" >/dev/null || fail "uncapped write failure suppressed escalation"
      grep -F 'escalation counter write FAILED' "$state/.watch-triage.log" >/dev/null || fail "uncapped write failure was not reported"
      [ ! -e "$state/.wedge-rollback-failed-$key" ] && [ ! -e "$state/.wedge-permanent-$key" ] || fail "uncapped write failure installed suppression"
    else
      [ "$status" -eq 1 ] || fail "$mode expected controlled exit 1, got $status"
      [ -s "$state/.wedge-rollback-failed-$key" ] && [ -s "$state/.stale-since-$key" ] || fail "$mode did not roll back and publish its sentinel"
      [ ! -s "$out" ] || fail "$mode delivered inline after its failed count write"
      if [ "$mode" = truncation ]; then
        [ -e "$dir/fault-fired" ] && [ -s "$state/.wedge-permanent-$key" ] || fail "cap-fire truncation was not reached"
        grep -F 'reset FAILED AND rollback ALSO FAILED' "$state/.watch-triage.log" >/dev/null || fail "truncation failure missed rollback defense"
      else
        [ ! -e "$state/.wedge-permanent-$key" ] || fail "$mode committed a cap after its count write failed"
        grep -F 'escalation counter write FAILED' "$state/.watch-triage.log" >/dev/null || fail "$mode failure missed count defense"
      fi
    fi
    ack_stopped_cycle "$state" || fail "$mode fault acknowledgement failed"
    queue_before=$(cat "$state/.wake-queue" 2>/dev/null || true)
    if [ "$mode" = uncapped ]; then
      "$ROOT/bin/fm-busy-event.sh" stream "$state" stream close --gen "$gen" --request 1
    fi
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_STREAM_SILENT_MAX_SECS=300 FM_BUSY_TURN_MAX_SECS=99999 \
      FM_WEDGE_MAX_ESCALATIONS="$cap" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$WATCH" > "$out" &
    pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$mode failed to continue safely after count failure"; }
    [ ! -s "$out" ] && [ "$(cat "$state/.wake-queue" 2>/dev/null || true)" = "$queue_before" ] || { reap "$pid"; fail "$mode republished a failed or obsolete episode"; }
    if [ "$mode" != uncapped ]; then
      [ -s "$state/.wedge-rollback-failed-$key" ] || { reap "$pid"; fail "$mode retry consumed its sentinel"; }
      grep -F 'rollback-failed sentinel active' "$state/.watch-triage.log" >/dev/null || { reap "$pid"; fail "$mode retry did not exercise sentinel suppression"; }
    fi
    reap "$pid"
  done
  pass "stream count writes and cap truncation defend failures while uncapped delivery continues"
}

test_pi_stream_terminal_publication() {
  test_pi_stream_publication_lock_revalidation 0 1
}

test_pi_stream_uninterrupted_publication() {
  test_pi_stream_publication_lock_revalidation 1
}

# --- opt-in parked-gate notice (config/parked-gate-wake) ---------------------
# A ship whose run parks at a gate owed a human can end its turn without
# escalating it, behind an older `paused:` line. Where the home arms the flag the
# watcher reads the run's own state every cycle and wakes ONCE per run, step and
# findings checksum when the task has no decision record for that gate.

gate_wake_case() {  # <name> <status-content> <armed|unarmed> [<kind>] -> case dir
  local dir
  dir=$(make_case "$1")
  fm_write_meta "$dir/state/gate-task.meta" "window=test:fm-gate-task" "kind=${4:-ship}"
  printf '%s\n' "$2" > "$dir/state/gate-task.status"
  prime_status_seen "$dir/state" "$dir/state/gate-task.status"
  mkdir -p "$dir/config"
  [ "$3" != armed ] || : > "$dir/config/parked-gate-wake"
  printf '%s\n' "$dir"
}

# One watcher round against <verdict>: 'woke' when it exited on a wake, 'quiet'
# once a whole poll cycle completed with none.
gate_wake_round() {  # <dir> <verdict> -> woke|quiet
  local dir=$1 verdict=$2 pid
  local state="$dir/state" out="$dir/watch.out"
  ack_stopped_cycle "$state" >/dev/null 2>&1 || true
  : > "$out"
  FM_FAKE_CREW_STATE="$verdict" FM_CONFIG_OVERRIDE="$dir/config" \
    watch_bg "$state" "$dir/fakebin" "$out"
  pid=$!
  if wait_poll_cycle "$state" "$pid"; then
    reap "$pid"
    echo quiet
  else
    wait "$pid" 2>/dev/null || true
    echo woke
  fi
}

gate_verdict() {  # <run> <step> <checksum>
  printf 'state: parked · source: run-step · parked at %s: 1 finding(s) · ask-user: authority decision · ask-user findings checksum: %s · run: %s\n' "$2" "$3" "$1"
}

# Oracle: the requested shared-budget/round-robin contract. A slow external
# reader must not reach the later ship in this cycle, but must reach it next.
# This rejects both an unbounded scan and restarting at the hung ship each time.
test_parked_gate_budget_defers_ships_to_next_cycle() {
  local dir
  dir=$(gate_wake_case gate-wake-budget 'paused: waiting' armed)
  fm_write_meta "$dir/state/z-later.meta" 'kind=ship'
  cat > "$dir/fakebin/slow-crew-state" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = gate-task ]; then
  sleep 30
  exit 1
fi
printf '%s\n' 'state: parked · source: run-step · parked at ci: 1 finding(s) · ask-user: authority decision · ask-user findings checksum: abc123 · run: 01LATER'
EOF
  chmod +x "$dir/fakebin/slow-crew-state"
  FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CREW_STATE_BIN="$dir/fakebin/slow-crew-state" bash -c '
      . "$1"
      wake() { :; }
      PARKED_GATE_NEXT=0
      started=$SECONDS
      parked_gate_tick
      [ "$((SECONDS - started))" -lt 9 ] || exit 11
      [ ! -e "$STATE/.parked-gate-wake-z-later" ] || exit 12
      parked_gate_tick
      [ "$(cat "$STATE/.parked-gate-wake-z-later")" = "01LATER|ci|abc123" ] || exit 13
      awk -F "\t" '\''$3 == "check" && $4 == "parked-gate-z-later-01LATER-ci-abc123" { n++ } END { exit n != 1 }'\'' "$STATE/.wake-queue"
    ' _ "$WATCH" || fail "shared gate-read budget did not defer and resume the later ship"
  pass "parked-gate reads share a bounded cycle and resume at deferred ships"
}

# A whole-second clock tick during the ship scan leaves the first read 4s of
# budget instead of 5. That read still had the cycle to itself, so it must not
# be retried first next cycle: the later ship still gets its turn.
test_parked_gate_first_read_is_not_retried_after_a_clock_tick() {
  local dir
  dir=$(gate_wake_case gate-wake-tick 'paused: waiting' armed)
  fm_write_meta "$dir/state/z-later.meta" 'kind=ship'
  cat > "$dir/fakebin/slow-crew-state" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = gate-task ]; then
  sleep 30
  exit 1
fi
printf '%s\n' 'state: parked · source: run-step · parked at ci: 1 finding(s) · ask-user: authority decision · ask-user findings checksum: abc123 · run: 01LATER'
EOF
  chmod +x "$dir/fakebin/slow-crew-state"
  FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CREW_STATE_BIN="$dir/fakebin/slow-crew-state" bash -c '
      . "$1"
      wake() { :; }
      eval "real_$(declare -f fm_meta_get)"
      ticked=0
      fm_meta_get() {
        if [ "$ticked" -eq 0 ]; then
          ticked=1
          tick=$SECONDS
          while [ "$SECONDS" -eq "$tick" ]; do sleep 0.05; done
        fi
        real_fm_meta_get "$@"
      }
      PARKED_GATE_NEXT=0
      parked_gate_tick
      [ ! -e "$STATE/.parked-gate-wake-z-later" ] || exit 12
      parked_gate_tick
      [ "$(cat "$STATE/.parked-gate-wake-z-later")" = "01LATER|ci|abc123" ] || exit 13
    ' _ "$WATCH" || fail "a clock tick during the scan made the hung first ship lead again"
  pass "a hung first read that had the full budget is not retried ahead of the later ship"
}

test_parked_gate_partial_budget_is_fair_across_cycles_and_restarts() {
  local dir
  dir=$(gate_wake_case gate-wake-partial-cycle 'paused: waiting' armed)
    fm_write_meta "$dir/state/z-later.meta" 'kind=ship'
    cat > "$dir/fakebin/slow-crew-state" <<'EOF'
#!/usr/bin/env bash
sleep 3
printf 'state: parked · source: run-step · parked at ci: 1 finding(s) · ask-user: authority decision · ask-user findings checksum: abc123 · run: %s\n' "$1"
EOF
    chmod +x "$dir/fakebin/slow-crew-state"
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" FM_POLL=15 \
      FM_CREW_STATE_BIN="$dir/fakebin/slow-crew-state" bash -c '
        . "$1"
        wake() { :; }
        PARKED_GATE_NEXT=0
        parked_gate_tick
        [ "$(cat "$STATE/.parked-gate-wake-gate-task")" = "gate-task|ci|abc123" ] || exit 11
        [ ! -e "$STATE/.parked-gate-wake-z-later" ] || exit 12
        parked_gate_tick
      ' _ "$WATCH" || fail "partial-budget cycle did not complete"
    [ "$(cat "$dir/state/.parked-gate-wake-z-later")" = 'z-later|ci|abc123' ] \
      || fail "partial-budget cycle starved the later ship"
    awk -F '\t' '$3 == "check" && $4 == "parked-gate-z-later-z-later-ci-abc123" { n++ } END { exit n != 1 }' \
      "$dir/state/.wake-queue" || fail "partial-budget cycle lost or duplicated the later notice"

  dir=$(gate_wake_case gate-wake-random-restarts 'paused: waiting' armed)
  fm_write_meta "$dir/state/z-later.meta" 'kind=ship'
  cat > "$dir/fakebin/leading-crew-state" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_GATE_LEAD_LOG"
printf 'state: parked · source: run-step · parked at ci: 1 finding(s) · ask-user: authority decision · ask-user findings checksum: abc123 · run: %s\n' "$1"
EOF
  chmod +x "$dir/fakebin/leading-crew-state"
  FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" FM_POLL=15 \
    FM_GATE_LEAD_LOG="$dir/leaders" FM_CREW_STATE_BIN="$dir/fakebin/leading-crew-state" \
    bash -c '
      for ((attempt=0; attempt<64; attempt++)); do
        bash -c '\''
          . "$1"
          date() { if [ "$1" = +%s ]; then echo 0; else command date "$@"; fi; }
          wake() { exit 0; }
          parked_gate_tick
        '\'' _ "$1" || exit 11
        rm -f "$FM_STATE_OVERRIDE"/.parked-gate-wake-*
      done
    ' _ "$WATCH" || fail "fresh watcher rotations did not complete"
  [ "$(wc -l < "$dir/leaders" | tr -d ' ')" -eq 64 ] \
    || fail "a fresh watcher read more than its leading ship before waking"
  grep -Fx gate-task "$dir/leaders" >/dev/null || fail "gate-task never led a fresh watcher"
  grep -Fx z-later "$dir/leaders" >/dev/null || fail "z-later never led a fresh watcher"
  pass "partial-budget ships resume first and random restart leaders cover both ships"
}

test_parked_gate_wake_is_off_without_its_flag() {
  local dir r
  dir=$(gate_wake_case gate-wake-unarmed 'paused [at=1]: waiting on CI' unarmed)
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA ci aaa111)")
  [ "$r" = quiet ] || fail "an unarmed home woke on a parked gate: $(cat "$dir/watch.out")"
  [ ! -e "$dir/state/.parked-gate-wake-gate-task" ] \
    || fail "an unarmed home wrote a parked-gate marker"
  pass "with config/parked-gate-wake absent a parked human-owed gate wakes nothing"
}

test_parked_human_gate_wakes_once_per_gate() {
  local dir state r
  dir=$(gate_wake_case gate-wake-once 'paused [at=1]: waiting on CI' armed); state="$dir/state"

  # A stale paused: line does not suppress the wake, and the wake names the gate.
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA ci aaa111)")
  [ "$r" = woke ] || fail "a parked human-owed gate behind a paused: line did not wake: $(cat "$dir/watch.out")"
  grep -F 'check: ask-user gate parked: task=gate-task run=01RUNA step=ci' "$dir/watch.out" >/dev/null \
    || fail "the gate wake did not name task, run and step: $(cat "$dir/watch.out")"
  grep -F 'aaa111' "$dir/watch.out" >/dev/null \
    && fail "the wake reason exposed the findings checksum: $(cat "$dir/watch.out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first gate wake"

  # The same checksum on the next cycle must not wake twice.
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA ci aaa111)")
  [ "$r" = quiet ] || fail "the same parked gate woke a second time: $(cat "$dir/watch.out")"

  # A changed findings table at the same step wakes again.
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA ci bbb222)")
  [ "$r" = woke ] || fail "a changed findings table did not wake"
  ack_stopped_cycle "$state" || fail "could not acknowledge the changed-gate wake"

  # So does a new step, and a new run.
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA review bbb222)")
  [ "$r" = woke ] || fail "the same table at a new step did not wake"
  ack_stopped_cycle "$state" || fail "could not acknowledge the new-step wake"
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNB review bbb222)")
  [ "$r" = woke ] || fail "the same gate on a new run did not wake"
  pass "a parked human-owed gate wakes once per run, step and findings checksum, past a paused: line"
}

test_parked_gate_wake_keeps_a_durable_row_when_delivery_is_lost() {
  local dir state r key wakes
  dir=$(gate_wake_case gate-wake-durable 'paused [at=1]: waiting on CI' armed); state="$dir/state"
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA ci aaa111)")
  [ "$r" = woke ] || fail "a parked gate did not produce its initial wake"
  key='parked-gate-gate-task-01RUNA-ci-aaa111'
  wakes=$(awk -F '\t' -v k="$key" '$3 == "check" && $4 == k { n++ } END { print n + 0 }' \
    "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 1 ] || fail "a delivered parked-gate wake left $wakes durable rows: $(cat "$state/.wake-queue" 2>/dev/null)"
  awk -F '\t' -v k="$key" '$3 == "check" && $4 == k && $5 == "check: ask-user gate parked: task=gate-task run=01RUNA step=ci" { found = 1 } END { exit !found }' \
    "$state/.wake-queue" || fail "the durable parked-gate row had the wrong payload: $(cat "$state/.wake-queue")"
  [ "$(cat "$state/.parked-gate-wake-gate-task" 2>/dev/null)" = '01RUNA|ci|aaa111' ] \
    || fail "the parked-gate marker was not committed after its durable row"
  pass "a parked-gate wake remains queued when delivery is not acknowledged"
}

# A worker that parks at a human-owed gate before ever appending a status line
# has no status log at all (spawn creates none), which is exactly the silent
# worker this notice exists for: no log is no decision record, so it wakes.
test_parked_gate_wake_without_a_status_log_still_wakes() {
  local dir r
  dir=$(gate_wake_case gate-wake-no-status 'working [at=1]: placeholder' armed)
  rm -f "$dir/state/gate-task.status"
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA ci aaa111)")
  [ "$r" = woke ] || fail "a parked human-owed gate on a ship with no status log did not wake"
  grep -F 'check: ask-user gate parked: task=gate-task run=01RUNA step=ci' "$dir/watch.out" >/dev/null \
    || fail "the no-status-log wake did not name task, run and step: $(cat "$dir/watch.out")"
  pass "a parked human-owed gate on a ship with no status log still wakes"
}

test_parked_gate_wake_skips_an_existing_symlinked_status() {
  local dir state r status_file target
  dir=$(gate_wake_case gate-wake-symlink-status 'paused [at=1]: waiting on CI' armed); state="$dir/state"
  status_file="$state/gate-task.status"; target="$dir/status-target"
  printf 'paused [at=1]: waiting on CI\n' > "$target"
  rm -f "$status_file"
  ln -s "$target" "$status_file"
  prime_status_seen "$state" "$status_file"
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA ci aaa111)")
  [ "$r" = quiet ] || fail "an existing symlinked status woke a parked gate: $(cat "$dir/watch.out")"
  [ ! -e "$state/.parked-gate-wake-gate-task" ] \
    || fail "an existing symlinked status wrote a parked-gate marker"

  rm -f "$status_file"
  printf 'paused [at=1]: waiting on CI\n' > "$status_file"
  prime_status_seen "$state" "$status_file"
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA ci aaa111)")
  [ "$r" = woke ] || fail "a readable regular status did not wake the parked gate"
  pass "an existing symlinked status stays indeterminate until a readable regular record exists"
}

test_parked_human_gate_with_a_decision_record_does_not_wake() {
  local dir r
  local gate
  gate=$(gate_verdict 01RUNA ci aaa111)
  # Answered: the closing line fm-send --resolve-key writes at answer time.
  dir=$(gate_wake_case gate-wake-answered 'needs-decision [at=1] [key=nm-01RUNA-ci]: ask-user findings=ci-1
resolved [at=2] [key=nm-01RUNA-ci]: answered' armed)
  r=$(gate_wake_round "$dir" "$gate")
  [ "$r" = quiet ] || fail "an answered gate woke: $(cat "$dir/watch.out")"
  # Escalated by the worker under the exact key and still open.
  dir=$(gate_wake_case gate-wake-escalated 'needs-decision [at=1] [key=nm-01RUNA-ci]: ask-user findings=ci-1
working [at=2]: still parked' armed)
  r=$(gate_wake_round "$dir" "$gate")
  [ "$r" = quiet ] || fail "a gate the worker escalated and left open woke: $(cat "$dir/watch.out")"
  # Escalated under the worker's own spelling of this run's step.
  dir=$(gate_wake_case gate-wake-escalated-other-step 'needs-decision [at=1] [key=nm-01RUNA-ci-gate]: ask-user findings=ci-1' armed)
  r=$(gate_wake_round "$dir" "$gate")
  [ "$r" = quiet ] || fail "an open decision for this run under another step spelling woke: $(cat "$dir/watch.out")"
  [ ! -e "$dir/state/.parked-gate-wake-gate-task" ] \
    || fail "a gate with a decision record wrote a marker"
  # An open decision for a DIFFERENT run is not a record of this gate.
  dir=$(gate_wake_case gate-wake-other-run 'needs-decision [at=1] [key=nm-01RUNZ-ci]: ask-user findings=ci-1' armed)
  r=$(gate_wake_round "$dir" "$gate")
  [ "$r" = woke ] || fail "an open decision for another run suppressed this run's gate"
  pass "a parked gate with a decision record for its run stays quiet, while another run's record does not"
}

test_parked_gate_wake_skips_running_crewmate_owed_and_scout() {
  local dir r tmux_fixture
  dir=$(gate_wake_case gate-wake-running 'paused [at=1]: waiting on CI' armed)
  tmux_fixture="$dir/fakebin/tmux"
  # Exercise gate wakeups against a live, updating pane.
  cat > "$tmux_fixture" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  list-windows) printf 'fm-gate-task\n' ;;
  capture-pane) printf 'render %s\n' "$$" ;;
  display-message) printf 'opencode\n' ;;
  *) exit 1 ;;
esac
SH
  r=$(gate_wake_round "$dir" 'state: working · source: run-step · ci running · run: 01RUNA')
  [ "$r" = quiet ] || fail "a running step woke as a parked gate: $(cat "$dir/watch.out")"
  r=$(gate_wake_round "$dir" 'state: parked · source: run-step · parked at review: 1 finding(s) · run: 01RUNA')
  [ "$r" = quiet ] || fail "a gate owed the crewmate itself woke as a human-owed gate: $(cat "$dir/watch.out")"
  r=$(gate_wake_round "$dir" 'state: parked · source: run-step · parked at review: 1 finding(s) · ask-user: authority decision · run: 01RUNA')
  [ "$r" = quiet ] || fail "a human-owed gate with no findings checksum woke: $(cat "$dir/watch.out")"
  dir=$(gate_wake_case gate-wake-scout 'working [at=1]: investigating' armed scout)
  cp "$tmux_fixture" "$dir/fakebin/tmux"
  r=$(gate_wake_round "$dir" "$(gate_verdict 01RUNA ci aaa111)")
  [ "$r" = quiet ] || fail "a scout woke as a parked ship gate: $(cat "$dir/watch.out")"
  pass "a running step, a crewmate-owed gate, an unkeyable verdict and a scout do not wake"
}


test_colliding_endpoints_keep_independent_stale_history() (
  unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
  unset FM_WATCH_HANDLING_SUCCESSOR FM_WATCH_DELIVERED_REASON FM_FAKE_CREW_STATE
  unset FM_FAKE_TMUX_WINDOWS FM_FAKE_TMUX_WINDOW FM_FAKE_TMUX_CAPTURE
  local dir state fakebin out pid round endpoint key first_key second_key marker
  dir=$(make_case independent-window-keys); state="$dir/state"; fakebin="$dir/fakebin"
  mkdir -p "$dir/config" "$dir/data"
  out="$dir/watch.out"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$1" in
  list-windows) printf 'a.b\na_b\n' ;;
  capture-pane)
    while [ "$#" -gt 0 ]; do
      if [ "$1" = -t ]; then printf 'quiet pane for %s' "$2"; exit 0; fi
      shift
    done
    exit 1 ;;
  display-message) printf 'bash\n' ;;
  *) exit 1 ;;
esac
SH
  printf 'window=s:a.b\nkind=ship\nharness=codex\n' > "$state/first.meta"
  printf 'window=s:a_b\nkind=ship\nharness=codex\n' > "$state/second.meta"
  # Conflicting legacy memory must neither suppress a fresh stale nor become
  # churn evidence when a sibling is added or removed.
  for marker in hash stale; do
    printf '%s' "$(hash_text 'quiet pane for s:a.b')" > "$state/.$marker-s_a_b"
  done
  printf '99\n' > "$state/.count-s_a_b"
  for round in first second; do
    # Each child gets its own home and handles the fixture's acknowledged cycles.
    watch_bg "$state" "$fakebin" "$out" env FM_HOME="$dir" \
      FM_CONFIG_OVERRIDE="$dir/config" FM_WATCH_HANDLING_SUCCESSOR=1
    pid=$!
    if ! wait_for_exit "$pid" 150; then
      reap "$pid"
      fail "colliding endpoints never independently went stale in round $round"
    fi
    endpoint=s:a.b
    [ "$round" != second ] || endpoint=s:a_b
    grep -F "stale: $endpoint" "$out" >/dev/null \
      || fail "round $round did not wake for $endpoint"
    [ "$(wedge_stale_wakes "$state" "$endpoint")" -eq 1 ] \
      || fail "$endpoint did not queue exactly one independent stale wake"
    FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" ack_stopped_cycle "$state" \
      || fail "could not acknowledge round $round"
  done
  first_key=$(watch_window_key s:a.b); second_key=$(watch_window_key s:a_b)
  [ "$first_key" != "$second_key" ] || fail "colliding legacy spellings still share a key"
  for endpoint in s:a.b s:a_b; do
    key=$(watch_window_key "$endpoint")
    [ "$(cat "$state/.hash-$key")" = "$(hash_text "quiet pane for $endpoint")" ] \
      || fail "$endpoint lost its pane history"
    [ "$(cat "$state/.count-$key")" -ge 2 ] || fail "$endpoint did not accumulate stable polls"
    [ "$(cat "$state/.stale-$key")" = "$(cat "$state/.hash-$key")" ] \
      || fail "$endpoint lost its stale suppressor"
  done
  mv "$state/second.meta" "$dir/second.meta"
  [ "$(watch_window_key s:a.b)" = "$first_key" ] || fail "removing sibling changed identity"
  watch_bg "$state" "$fakebin" "$out" env FM_HOME="$dir" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_WATCH_HANDLING_SUCCESSOR=1
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail "remaining endpoint reawakened after sibling removal"
  reap "$pid"
  mv "$dir/second.meta" "$state/second.meta"
  [ "$(watch_window_key s:a.b)" = "$first_key" ] || fail "adding sibling changed identity"
  watch_bg "$state" "$fakebin" "$out" env FM_HOME="$dir" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_WATCH_HANDLING_SUCCESSOR=1
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail "restored sibling woke: $(cat "$out")"
  reap "$pid"
  [ "$(cat "$state/.count-s_a_b")" = 99 ] || fail "legacy memory was reused"
  pass "legacy-colliding endpoints wake independently and never revert to legacy memory"
)

test_long_endpoint_keeps_stale_history() (
  unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
  unset FM_WATCH_HANDLING_SUCCESSOR FM_WATCH_DELIVERED_REASON FM_FAKE_CREW_STATE
  unset FM_FAKE_TMUX_WINDOWS FM_FAKE_TMUX_WINDOW FM_FAKE_TMUX_CAPTURE
  local dir state fakebin out session task window key capture_file pid marker
  local LC_ALL=C
  dir=$(make_case long-window-key); state="$dir/state"; fakebin="$dir/fakebin"
  mkdir -p "$dir/config" "$dir/data"
  session=$(printf '%180s' '' | tr ' ' s)
  task=$(printf '%64s' '' | tr ' ' t)
  window="$session:fm-$task"
  [ "${#window}" -eq 248 ] || fail "long endpoint fixture has the wrong byte length"
  key=$(watch_window_key "$window")
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  printf 'quiet long-endpoint pane\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/$task.meta"
  watch_bg "$state" "$fakebin" "$out" env FM_HOME="$dir" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_WATCH_HANDLING_SUCCESSOR=1 FM_FAKE_TMUX_WINDOW="$window" \
    FM_FAKE_TMUX_CAPTURE="$capture_file" 2> "$dir/watch.err"
  pid=$!
  if ! wait_for_exit "$pid" 150; then
    reap "$pid"
    fail "long endpoint never produced a stale wake: $(sed -n '1,3p' "$dir/watch.err")"
  fi
  grep -Fx "stale: $window" "$out" >/dev/null || fail "long endpoint stale was not surfaced"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 1 ] || fail "long endpoint stale was not queued"
  for marker in ".hash-$key" ".count-$key" ".stale-$key"; do
    [ "${#marker}" -le 255 ] || fail "watcher marker exceeds 255 bytes"
    [ -s "$state/$marker" ] || fail "long endpoint lost $marker"
  done
  [ "$(cat "$state/.hash-$key")" = "$(hash_text "$(cat "$capture_file")")" ] \
    || fail "long endpoint lost its pane history"
  [ "$(cat "$state/.count-$key")" -ge 2 ] || fail "long endpoint did not accumulate stable polls"
  [ "$(cat "$state/.stale-$key")" = "$(cat "$state/.hash-$key")" ] \
    || fail "long endpoint lost its stale suppressor"
  FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" ack_stopped_cycle "$state" \
    || fail "could not acknowledge long endpoint stale"
  pass "a 180-byte session and 64-byte task retain bounded markers and produce a stale wake"
)

test_window_keys_encode_supported_endpoint_bytes() {
  local endpoint key keys='' prior
  for endpoint in 's:a.b' 's:a_b' 's:a/b' 's:a:b' 's:a%2fb' 's:a%2eb' \
    's:a%25b' 's:a%b' 's:a-b' 's:a b' 's:a!b' 's:船.员' 's:船_员'; do
    key=$(watch_window_key "$endpoint")
    case "$key" in
      */*|'') fail "endpoint key is not a filename suffix: $endpoint" ;;
    esac
    # Legacy normalization strips every dot, so a dot proves a disjoint namespace.
    case "$key" in *.*) ;; *) fail "endpoint key can alias legacy evidence: $endpoint" ;; esac
    while IFS= read -r prior; do
      [ "$key" != "$prior" ] || fail "endpoint bytes collided: $endpoint"
    done <<EOF
$keys
EOF
    keys="${keys}${key}
"
    [ "$(watch_window_key "$endpoint")" = "$key" ] || fail "endpoint key was unstable"
  done
  pass "punctuation, percent escapes and Unicode have distinct stable filename keys"
}

# --- direct-report liveness: dead and vanished workers ---------------------
# A direct report that dies must wake firstmate even without a status line.
# The same fixture exercises the exemptions and the per-launch repeat bound.

# A direct report `lane` on window test:fm-lane, launched <age> seconds ago, with
# an empty worktree and no status file. <harness> decides whether fm-busy-event
# seeds a launch record (opencode does here, agy does not).
liveness_fixture() {  # <name> <harness> <record-age-secs> [kind [spawn-gen]]
  local name=$1 harness=$2 age=$3 kind=${4:-ship} spawn_gen=${5:-sg-1} dir state wt back
  dir=$(make_case "$name"); state="$dir/state"; wt="$dir/wt"
  mkdir -p "$wt" "$dir/config"
  printf 'idle prompt\n' > "$dir/pane.txt"
  printf 'window=test:fm-lane\nkind=%s\nharness=%s\nbackend=tmux\nworktree=%s\nspawn_gen=%s\n' \
    "$kind" "$harness" "$wt" "$spawn_gen" > "$state/lane.meta"
  if [ "$harness" = opencode ]; then
    "$ROOT/bin/fm-busy-event.sh" arm "$state" lane >/dev/null || fail "could not seed the launch busy record"
  fi
  back=$(( $(date +%s) - age ))
  set_mtime "$back" "$state/lane.meta"
  set_mtime "$back" "$wt"
  printf '%s\n' "$dir"
}

# One watcher round against a fixture. `exit` requires a wake, `absorb` requires
# three whole poll cycles with none. The endpoint is shaped by the caller's
# exported FM_FAKE_TMUX_* variables; the crew-state reader reports a working run
# so the ordinary pane-stale paths absorb and only the liveness checks can fire.
liveness_round() {  # <dir> <exit|absorb> [env assignments...]
  local dir=$1 mode=$2 pid cycles=0
  shift 2
  : > "$dir/watch.out"
  env PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-lane FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_FAKE_CREW_STATE='state: working · source: run-step · ci running' \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 FM_STALE_ESCALATE_SECS=99999 \
    "$@" \
    "$WATCH" > "$dir/watch.out" 2>/dev/null &
  pid=$!
  if [ "$mode" = exit ]; then
    wait_for_exit "$pid" 150 || { reap "$pid"; return 1; }
    return 0
  fi
  while [ "$cycles" -lt 3 ]; do
    wait_poll_cycle "$dir/state" "$pid" 300 || { reap "$pid"; return 1; }
    cycles=$((cycles + 1))
  done
  reap "$pid"
  return 0
}

lane_wakes() {  # <dir>
  wedge_stale_wakes "$1/state" test:fm-lane
}

recheck_lane_exit_after_cooldown() {  # <dir>
  local dir=$1 probe expired
  probe="$dir/state/.gone-probed-$(watch_window_key test:fm-lane)"
  [ -s "$probe" ] || fail "the first exit did not record a probe"
  expired=$(( $(date +%s) - 61 ))
  set_mtime "$expired" "$probe" || fail "could not age the exit probe"
  liveness_round "$dir" absorb || return 1
  [ "$(file_mtime "$probe")" -gt "$expired" ] || fail "the watcher did not re-probe after cooldown"
}

# The endpoint shapes, as bin/backends/tmux.sh's recovery-grade classifier
# reads them through the fake: `missing` is a capture that fails and a session
# inventory without the window; `husk` is the window still listed with a bare
# shell in front; `alive` is a listed window running the harness.
endpoint_missing() {  # <dir>
  printf '0\n' > "$1/capture.count"
  FM_FAKE_TMUX_CAPTURE_COUNT_FILE="$1/capture.count"
  FM_FAKE_TMUX_CAPTURE_FAIL_AFTER=0
  FM_FAKE_TMUX_WINDOWS=fm-neighbour
  FM_FAKE_TMUX_CURRENT_COMMAND=bash
  export FM_FAKE_TMUX_CAPTURE_COUNT_FILE FM_FAKE_TMUX_CAPTURE_FAIL_AFTER FM_FAKE_TMUX_WINDOWS FM_FAKE_TMUX_CURRENT_COMMAND
}
endpoint_husk() {
  FM_FAKE_TMUX_WINDOWS=fm-lane
  FM_FAKE_TMUX_CURRENT_COMMAND=bash
  export FM_FAKE_TMUX_WINDOWS FM_FAKE_TMUX_CURRENT_COMMAND
}
endpoint_alive() {  # <harness>
  FM_FAKE_TMUX_WINDOWS=fm-lane
  FM_FAKE_TMUX_CURRENT_COMMAND=$1
  export FM_FAKE_TMUX_WINDOWS FM_FAKE_TMUX_CURRENT_COMMAND
}
endpoint_reset() {
  unset FM_FAKE_TMUX_CAPTURE_COUNT_FILE FM_FAKE_TMUX_CAPTURE_FAIL_AFTER \
    FM_FAKE_TMUX_WINDOWS FM_FAKE_TMUX_CURRENT_COMMAND
}

test_vanished_endpoint_without_status_reports_once() {
  local dir
  dir=$(liveness_fixture vanished opencode 300)
  endpoint_missing "$dir"
  liveness_round "$dir" exit || fail "a vanished endpoint never woke firstmate: $(cat "$dir/watch.out")"
  grep -F 'stale: test:fm-lane (its pane could not be read, agent missing' "$dir/watch.out" >/dev/null \
    || fail "the vanished endpoint's wake did not name it gone: $(cat "$dir/watch.out")"
  [ ! -e "$dir/state/lane.status" ] || fail "the fixture grew a status file"
  [ "$(lane_wakes "$dir")" -eq 1 ] || fail "the vanished endpoint queued $(lane_wakes "$dir") wakes, not one"
  ack_stopped_cycle "$dir/state" >/dev/null || fail "could not acknowledge the vanished-endpoint wake"
  recheck_lane_exit_after_cooldown "$dir" || fail "the vanished endpoint re-alarmed: $(cat "$dir/watch.out")"
  [ "$(lane_wakes "$dir")" -eq 0 ] || fail "the vanished endpoint queued a repeat wake"
  endpoint_reset
  pass "a vanished endpoint with no status file wakes firstmate once and stays quiet after"
}

test_detached_tmux_prefix_records_resolved_session() {
  local dir state session window
  local -a fixture_env
  dir=$(liveness_fixture detached-prefix agy 300)
  state="$dir/state"
  printf 'firstmate-neighbor\n' > "$dir/session"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
command=$1 target= name= previous=
for arg in "$@"; do
  [ "$previous" != -t ] || target=$arg
  [ "$previous" != -n ] || name=$arg
  previous=$arg
done
live=$(cat "$FM_TEST_TMUX_WORLD/session")
case "$command" in
  set-window-option) exit 0 ;;
esac
session=${target%%:*}
case "$session" in
  =*) [ "${session#=}" = "$live" ] || { printf 'can\x27t find session: %s\n' "$session" >&2; exit 1; } ;;
  *) case "$live" in "$session"*) ;; *) exit 1 ;; esac ;;
esac
case "$command" in
  has-session) exit 0 ;;
  display-message) [ "$previous" = '#S' ] && printf '%s\n' "$live" ;;
  list-windows) [ ! -e "$FM_TEST_TMUX_WORLD/window" ] || cat "$FM_TEST_TMUX_WORLD/window" ;;
  new-window)
    printf '%s\n' "$name" > "$FM_TEST_TMUX_WORLD/window"
    printf '%s\n' "$live" > "$FM_TEST_TMUX_WORLD/placement"
    printf '@1\n'
    ;;
  capture-pane) printf 'live render %s\n' "$$" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/tmux"
  session=$(PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_TEST_TMUX_WORLD="$dir" TMUX='' bash -c '
    . "$1/bin/fm-backend.sh"
    fm_backend_source tmux || exit 1
    session=$(fm_backend_tmux_container_ensure) || exit 1
    fm_backend_tmux_create_task "$session" fm-lane "$2" >/dev/null || exit 1
    printf "%s" "$session"
  ' _ "$ROOT" "$dir/wt") || fail "the detached fixture could not select and create its worker window"
  window="$session:fm-lane"
  fm_write_meta "$state/lane.meta" "window=$window" kind=ship harness=agy backend=tmux "worktree=$dir/wt" spawn_gen=sg-1
  assert_equals firstmate-neighbor "$(cat "$dir/placement")" "the worker must remain in the prefix-selected session"
  assert_grep 'window=firstmate-neighbor:fm-lane' "$state/lane.meta" "the recorded endpoint must use the actual session name"
  fixture_env=(FM_HOME="$dir" FM_TEST_TMUX_WORLD="$dir")
  liveness_round "$dir" absorb "${fixture_env[@]}" || fail "the prefix-selected live worker was reported missing"
  assert_absent "$state/.wake-queue" "the live worker must not queue an exit"

  printf 'firstmate-neighbor-next\n' > "$dir/session"
  liveness_round "$dir" exit "${fixture_env[@]}" || fail "the missing recorded session was hidden by its neighbor"
  assert_grep 'agent missing' "$dir/watch.out" "the exact recorded session's disappearance must be reported"
  assert_equals 1 "$(wedge_stale_wakes "$state" "$window")" "the vanished session must queue one exit"
  pass "detached tmux spawn records the selected session and reports its subsequent disappearance"
}

test_legacy_task_skips_direct_exit_probe() {
  local dir state key marker marker_time
  dir=$(liveness_fixture legacy-vanished agy 300)
  state="$dir/state"
  key=$(watch_window_key test:fm-lane)
  marker="$state/.dead-reported-$key"
  fm_write_meta "$state/lane.meta" window=test:fm-lane kind=ship harness=agy backend=tmux "worktree=$dir/wt"
  printf 'dead legacy-pane-hash\n' > "$marker"
  set_mtime 100 "$marker" || fail "could not age the legacy exit marker"
  marker_time=$(file_mtime "$marker")
  endpoint_missing "$dir"
  if ! liveness_round "$dir" absorb; then
    [ "$(lane_wakes "$dir")" -eq 0 ] || fail "a legacy task queued a direct exit report"
    fail "the watcher did not keep polling the legacy task"
  fi
  [ "$(cat "$dir/capture.count")" -ge 1 ] || fail "ordinary patrol did not attempt to capture the legacy endpoint"
  assert_absent "$state/.gone-probed-$key" "a legacy task must skip the direct probe"
  assert_absent "$state/.wake-queue" "a legacy task must not queue a direct exit report"
  assert_equals 'dead legacy-pane-hash' "$(cat "$marker" 2>/dev/null)" "the legacy exit marker must remain"
  assert_equals "$marker_time" "$(file_mtime "$marker")" "the legacy exit marker must not be rewritten"
  endpoint_reset
  pass "a task without a recorded launch keeps its ordinary patrol and exit marker"
}

test_hc_skips_direct_exit_probe() {
  local dir state key window=fixture:t1
  dir=$(liveness_fixture hc-vanished agy 300)
  state="$dir/state"
  key=$(watch_window_key "$window")
  fm_write_meta "$state/lane.meta" "window=$window" kind=ship harness=agy backend=hc "worktree=$dir/wt" spawn_gen=sg-1
  printf '{}\n' > "$state/home-summary.json"
  cat > "$dir/fakebin/hc" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'get --json t1' ] || exit 1
printf 'get\n' >> "$FM_TEST_HC_CALLS"
exit 3
SH
  chmod +x "$dir/fakebin/hc"
  if ! liveness_round "$dir" absorb FM_HOME="$dir" FM_BACKEND=hc FM_HC_BIN="$dir/fakebin/hc" FM_TEST_HC_CALLS="$dir/calls"; then
    [ "$(wedge_stale_wakes "$state" "$window")" -eq 0 ] || fail "a vanished hc endpoint queued a direct exit report"
    fail "the watcher did not keep polling the hc task"
  fi
  assert_present "$dir/calls" "ordinary hc capture must still read the endpoint"
  assert_absent "$state/.gone-probed-$key" "hc must skip the direct probe"
  assert_absent "$state/.wake-queue" "hc must not queue a direct exit report"
  pass "hc keeps its ordinary capture without a direct exit probe"
}

test_hc_ordinary_wedge_preserves_exit_records() {
  local dir state key hash marker home verdict
  local window=fixture:t1
  local -a fixture_env
  command -v jq >/dev/null || { pass "hc ordinary wedge # SKIP jq not found"; return 0; }
  dir=$(liveness_fixture hc-wedge agy 300)
  state="$dir/state"
  key=$(watch_window_key "$window")
  hash=$(hash_text 'idle prompt')
  marker="$state/.dead-reported-$key"
  home=$(FM_HOME="$dir" FM_ROOT="${FM_ROOT_OVERRIDE:-$ROOT}" bash -c \
    '. "$1"; fm_backend_hometag' _ "$ROOT/bin/fm-backend-hometag-lib.sh") || fail "could not resolve the hc fixture home label"
  fm_write_meta "$state/lane.meta" "window=$window" kind=ship harness=agy backend=hc "worktree=$dir/wt" "spawn_gen=$hash"
  printf '{}\n' > "$state/home-summary.json"
  cat > "$dir/fakebin/hc" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'get --json t1')
    if [ "$FM_TEST_HC_VERDICT" = missing ] && [ -f "$FM_TEST_HC_CAPTURED" ]; then exit 3; fi
    foreground=zsh
    [ "$FM_TEST_HC_VERDICT" != unreadable ] || foreground=
    printf '{"state":"live","labels":{"firstmate.home":"%s","firstmate.task":"fm-lane"},"foreground":{"name":"%s"}}\n' \
      "$FM_TEST_HC_HOME" "$foreground"
    ;;
  'read --lines 40 t1')
    : > "$FM_TEST_HC_CAPTURED"
    printf 'idle prompt\n'
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/hc"
  fixture_env=(FM_HOME="$dir" FM_BACKEND=hc FM_HC_BIN="$dir/fakebin/hc" FM_TEST_HC_HOME="$home"
    FM_TEST_HC_CAPTURED="$dir/captured" FM_STALE_ESCALATE_SECS=10)
  for verdict in unreadable missing dead; do
    rm -f "$dir/captured"
    printf '%s\n' "$hash" > "$state/.hash-$key"
    printf '%s\n' "$hash" > "$state/.stale-$key"
    printf '3\n' > "$state/.count-$key"
    printf '%s\n' "$(( $(date +%s) - 100 ))" > "$state/.stale-since-$key"
    case "$verdict" in
      unreadable|missing) printf 'dead %s\n' "$hash" > "$marker" ;;
      dead)
        fm_write_meta "$state/lane.meta" "window=$window" kind=ship harness=agy backend=hc "worktree=$dir/wt" spawn_gen=sg-1 ;;
    esac
    liveness_round "$dir" exit "${fixture_env[@]}" FM_TEST_HC_VERDICT="$verdict" \
      || fail "hc ordinary patrol did not wake for $verdict"
    assert_present "$dir/captured" "ordinary hc capture must succeed before the wedge check"
    case "$verdict" in
      unreadable)
        assert_grep 'possible wedge' "$dir/watch.out" "an unreadable hc endpoint must follow ordinary escalation"
        assert_absent "$marker" "ordinary hc patrol must clear the exit marker after an unreadable probe"
        ;;
      *)
        assert_grep "agent $verdict" "$dir/watch.out" "ordinary hc patrol must report the changed exit verdict"
        assert_equals "$verdict $hash" "$(cat "$marker" 2>/dev/null)" "ordinary hc patrol must record the verdict and pane hash"
        ;;
    esac
    assert_equals 1 "$(wedge_stale_wakes "$state" "$window")" "ordinary hc patrol must queue one wake for $verdict"
    FM_HOME="$dir" PATH="$dir/fakebin:$PATH" FM_HC_BIN="$dir/fakebin/hc" \
      ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the hc ordinary wake"
  done
  pass "ordinary hc patrol clears inconclusive records and keeps verdict-specific exit deduplication"
}

test_unsupported_backend_skips_exit_probes() {
  local dir state shape harness title window=ws:surface key
  command -v jq >/dev/null || { pass "watcher skips cmux exit probes # SKIP jq not found"; return 0; }
  key=$(watch_window_key "$window")
  for shape in missing busy paused; do
    harness=agy
    [ "$shape" != busy ] || harness=opencode
    dir=$(liveness_fixture "cmux-$shape" "$harness" 300)
    state="$dir/state"
    fm_write_meta "$state/lane.meta" "window=$window" kind=ship "harness=$harness" backend=cmux "worktree=$dir/wt" spawn_gen=sg-1
    title=$(FM_HOME="$dir" bash -c '. "$1/bin/backends/cmux.sh"; fm_backend_cmux_scoped_title fm-lane' _ "$ROOT") \
      || fail "could not build the cmux fixture title"
    if [ "$shape" = paused ]; then
      printf 'paused: waiting for review\n' > "$state/lane.status"
      prime_status_seen "$state" "$state/lane.status" || fail "could not mark the pause as seen"
    fi
    cat > "$dir/fakebin/cmux" <<'SH'
#!/usr/bin/env bash
case "$1" in
  workspace) printf '{"workspaces":[{"id":"ws","title":"%s"}]}\n' "$FM_TEST_CMUX_TITLE" ;;
  list-panes) printf '{"panes":[{"surface_ids":["surface"]}]}\n' ;;
  read-screen)
    : > "$FM_TEST_CMUX_CAPTURED"
    [ "$FM_TEST_CMUX_SHAPE" != missing ] || exit 1
    printf '{"text":"idle prompt"}\n'
    ;;
  *) exit 1 ;;
esac
SH
    chmod +x "$dir/fakebin/cmux"
    liveness_round "$dir" absorb FM_HOME="$dir" FM_TEST_CMUX_TITLE="$title" \
      FM_TEST_CMUX_SHAPE="$shape" FM_TEST_CMUX_CAPTURED="$dir/captured" \
      || fail "cmux $shape woke firstmate: $(cat "$dir/watch.out")"
    [ -f "$dir/captured" ] || fail "ordinary capture did not run for cmux $shape"
    if [ "$shape" != missing ]; then
      [ "$(cat "$state/.count-$key" 2>/dev/null)" -ge 2 ] \
        || fail "ordinary patrol did not track the stable cmux $shape pane"
    fi
    [ ! -e "$state/.gone-probed-$key" ] || fail "cmux $shape recorded an unsupported exit probe"
    [ "$(wedge_stale_wakes "$state" "$window")" -eq 0 ] || fail "cmux $shape queued a stale wake"
  done
  pass "cmux retains ordinary capture and patrol without scheduling exit probes"
}

test_t3code_skips_direct_exit_checks() {
  local dir state shape node_bin key marker marker_time output thread=thread-live
  node_bin=$(command -v node) || { pass "T3 Code exit coverage # SKIP node not found"; return 0; }
  key=$(watch_window_key "$thread")
  for shape in missing unreadable failed running paused; do
    dir=$(liveness_fixture "t3code-$shape" agy 300)
    state="$dir/state"; marker="$state/.dead-reported-$key"
    fm_write_meta "$state/lane.meta" window=fm-lane kind=ship harness=codex backend=t3code \
      "t3_thread_id=$thread" "worktree=$dir/wt" spawn_gen=sg-1
    printf '{}\n' > "$state/home-summary.json"
    case "$shape" in
      running|paused)
        printf 'dead sg-1\n' > "$marker"
        set_mtime 100 "$marker" || fail "could not age the report marker"
        marker_time=$(file_mtime "$marker")
        ;;
    esac
    if [ "$shape" = paused ]; then
      printf 'paused: waiting for review\n' > "$state/lane.status"
      prime_status_seen "$state" "$state/lane.status" || fail "could not mark the pause as seen"
    fi
    cat > "$dir/fakebin/node" <<'SH'
#!/usr/bin/env bash
[ "${1##*/}" = fm-t3-mcp.mjs ] || exec "$FM_TEST_NODE_BIN" "$@"
case "$2:$FM_TEST_T3_SHAPE" in
  capture:*)
    printf 'capture\n' >> "$FM_TEST_T3_CALLS"
    case "$FM_TEST_T3_SHAPE" in missing|unreadable) exit 1 ;; esac
    printf 'idle prompt\n'
    ;;
  state:*)
    printf 'state\n' >> "$FM_TEST_T3_CALLS"
    case "$FM_TEST_T3_SHAPE" in
      missing) printf '{"ok":true,"exists":false}\n' ;;
      unreadable) exit 1 ;;
      paused) printf '{"ok":true,"exists":true,"status":"completed"}\n' ;;
      *) printf '{"ok":true,"exists":true,"status":"%s","worktreePath":"%s"}\n' \
        "$FM_TEST_T3_SHAPE" "$FM_TEST_T3_WORKTREE" ;;
    esac
    ;;
  *) exit 1 ;;
esac
SH
    chmod +x "$dir/fakebin/node"
    liveness_round "$dir" absorb FM_HOME="$dir" FM_BACKEND=t3code FM_TEST_NODE_BIN="$node_bin" \
      FM_TEST_T3_SHAPE="$shape" FM_TEST_T3_CALLS="$dir/calls" FM_TEST_T3_WORKTREE="$dir/wt" \
      FM_BUSY_TURN_MAX_SECS=99999 \
      || fail "T3 Code $shape woke firstmate before ordinary expiry"
    case "$shape" in
      missing|unreadable)
        awk '$0 != "capture" { bad = 1 } END { exit (bad || NR < 2) }' "$dir/calls" \
          || fail "T3 Code $shape made a state probe after capture failed"
        ;;
      *)
        awk '$0 == "capture" && NR % 2 == 1 { next }
             $0 == "state" && NR % 2 == 0 { completed++; next }
             { bad = 1 }
             END { exit (bad || completed < 3) }' "$dir/calls" \
          || fail "T3 Code $shape made a state probe beyond the ordinary busy read"
        ;;
    esac
    assert_absent "$state/.gone-probed-$key" "T3 Code $shape must leave no direct probe marker"
    case "$shape" in
      running|paused)
        assert_equals 'dead sg-1' "$(cat "$marker" 2>/dev/null)" "T3 Code $shape must keep the report marker"
        assert_equals "$marker_time" "$(file_mtime "$marker")" "T3 Code $shape must not rewrite the report marker"
        ;;
      *) assert_absent "$marker" "T3 Code $shape must not write a report marker" ;;
    esac
    assert_absent "$state/.wake-queue" "T3 Code $shape must not queue an exit before ordinary expiry"
    output=$(cat "$dir/watch.out")
    assert_not_contains "$output" 'agent ' "T3 Code $shape must not report an exit before ordinary expiry"
  done
  pass "T3 Code uses ordinary patrol without direct exit probes or marker changes"
}

test_vanished_tmux_session_reports_beside_refreshing_neighbor() {
  (
    local dir lab socket_dir before after i tmux_client
    FM_TEST_TMUX=$(command -v tmux) || { pass "watcher uses the exact tmux session # SKIP tmux not found"; exit 0; }
    dir=$(liveness_fixture tmux-prefix opencode 300)
    lab="$dir/lab"
    "$ROOT/bin/fm-lab-home.sh" create "$lab" >/dev/null || fail "could not create the tmux lab home"
    socket_dir=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$lab") || fail "could not allocate the private tmux socket directory"
    FM_TEST_TMUX_SOCKET="$socket_dir/tmux-$(id -u)/watch"
    export FM_TEST_TMUX FM_TEST_TMUX_SOCKET
    trap '"$FM_TEST_TMUX" -S "$FM_TEST_TMUX_SOCKET" kill-server >/dev/null 2>&1 || true
      "$ROOT/bin/fm-lab-home.sh" teardown "$lab"' EXIT
    mkdir -m 700 "${FM_TEST_TMUX_SOCKET%/*}" || fail "could not create the private tmux socket directory"
    cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exec "$FM_TEST_TMUX" -S "$FM_TEST_TMUX_SOCKET" "$@"
SH
    tmux_client="$dir/fakebin/tmux"
    chmod +x "$tmux_client"
    # The fixture's child shell expands its own frame counter.
    # shellcheck disable=SC2016
    "$tmux_client" -f /dev/null new-session -d -s test-neighbor -n fm-lane /bin/sh -c \
      'n=0; while :; do n=$((n + 1)); printf "neighbor frame %s\n" "$n"; sleep 0.2; done' \
      || fail "could not start the neighboring session on the fixture socket"
    before=$("$tmux_client" capture-pane -p -t test:fm-lane) || fail "the missing session did not prefix-match the neighbor"
    after=$before
    for ((i = 0; i < 30; i++)); do
      sleep 0.1
      after=$("$tmux_client" capture-pane -p -t test:fm-lane) || fail "the neighboring pane stopped responding"
      [ "$before" = "$after" ] || break
    done
    [ "$before" != "$after" ] || fail "the neighboring pane did not refresh"
    "$tmux_client" new-window -d -t test-neighbor: -n fm-mate /bin/sh \
      || fail "could not start the secondmate fixture window"
    fm_write_meta "$dir/state/companion.meta" window=test:fm-mate kind=secondmate backend=tmux harness=agy
    printf 'paused: waiting for review\n' > "$dir/state/companion.status"
    prime_status_seen "$dir/state" "$dir/state/companion.status" || fail "could not mark the secondmate pause as seen"
    liveness_round "$dir" exit FM_HOME="$dir" || fail "the neighboring pane hid the vanished session: $(cat "$dir/watch.out")"
    grep -F 'stale: test:fm-lane (its pane could not be read, agent missing' "$dir/watch.out" >/dev/null \
      || fail "the watcher did not report the missing recorded endpoint: $(cat "$dir/watch.out")"
    [ "$(lane_wakes "$dir")" -eq 1 ] || fail "the vanished session did not queue exactly one wake"
    [ -s "$dir/state/.hash-$(watch_window_key test:fm-mate)" ] || fail "the paused secondmate lost its original capture behavior"
    pass "the vanished tmux worker wakes beside a refreshing prefix match and the paused secondmate still captures"
  ) || exit 1
}

rex_readable_pane_fixture() {  # <dir> <window>
  local dir=$1 window=$2
  printf '{"sessions":[{"session_id":"session:%s","windows":[{"blocks":[{"block_id":"block:%s"}]}]}]}\n' \
    "${window%%:*}" "${window#*:}" > "$dir/fake/state.json"
  cp "$dir/pane.txt" "$dir/fake/capture/${window#*:}.txt"
  printf '{"foreground":null,"ancestors":[],"last_exit":0}\n' > "$dir/fake/process/${window#*:}.json"
}

test_rex_skips_direct_exit_probes() {
  local scenario dir server key harness
  local window=00000001-0000-7000-8000-000000000001:00000002-0000-7000-8000-000000000002
  local recorded=unix:///fake/recorded.sock
  command -v jq >/dev/null || { pass "Rex direct exit exclusion # SKIP jq not found"; return 0; }
  key=$(watch_window_key "$window")
  for scenario in other-server matching-server no-metadata no-endpoint unreadable stopped busy paused; do
    harness=agy
    [ "$scenario" != busy ] || harness=opencode
    dir=$(liveness_fixture "rex-$scenario" "$harness" 300)
    make_rex_fake "$dir" && [ -x "$dir/bin/rex" ] || fail "could not install the Rex fixture CLI"
    fm_write_meta "$dir/state/lane.meta" "window=$window" kind=ship "harness=$harness" backend=rex \
      "worktree=$dir/wt" spawn_gen=sg-1
    if [ "$scenario" != no-metadata ]; then
      printf 'rex_server=%s\n' "$recorded" >> "$dir/state/lane.meta"
    fi
    printf '{}\n' > "$dir/state/home-summary.json"
    server=$recorded
    case "$scenario" in
      other-server) server=unix:///fake/other.sock ;;
      no-endpoint) printf '{}\n' > "$dir/fake/whoami.json" ;;
      unreadable) touch "$dir/fake/whoami-fail" ;;
      stopped) touch "$dir/fake/down" ;;
      busy|paused) rex_readable_pane_fixture "$dir" "$window" ;;
    esac
    if [ "$scenario" = paused ]; then
      printf 'paused: waiting for review\n' > "$dir/state/lane.status"
      prime_status_seen "$dir/state" "$dir/state/lane.status" || fail "could not mark the Rex pause as seen"
    fi
    printf '%s\n' "$server" > "$dir/fake/endpoint"
    liveness_round "$dir" absorb FM_HOME="$dir" FM_BACKEND=rex FM_BACKEND_REX_EVENTS_FORCE=0 \
      FM_REX_FAKE_DIR="$dir/fake" REX_BIN_DIR="$dir/bin" FM_BACKEND_REX_NO_AUTOSTART=0 \
      || fail "Rex $scenario woke firstmate: $(cat "$dir/watch.out")"
    assert_grep 'rex --autostart=false capture ' "$dir/fake/log" "ordinary Rex capture must still run"
    if [ "$scenario" = busy ] || [ "$scenario" = paused ]; then
      assert_equals "$(hash_text 'idle prompt')" "$(cat "$dir/state/.hash-$key" 2>/dev/null)" "ordinary Rex patrol must track the readable pane"
    fi
    assert_absent "$dir/state/.gone-probed-$key" "Rex $scenario recorded a direct exit probe"
    assert_equals 0 "$(wedge_stale_wakes "$dir/state" "$window")" "Rex $scenario queues no wake"
    assert_no_regex '^rex (whoami |capture |block call .* process$)' "$dir/fake/log" "Rex patrol reads disable autostart"
    [ "$scenario" != stopped ] || [ -f "$dir/fake/down" ] || fail "the watcher started the stopped Rex server"
  done
  pass "Rex retains ordinary capture and patrol without direct exit probes"
}

test_rex_ordinary_wedge_preserves_exit_records() {
  local dir state key hash marker verdict
  local window=00000001-0000-7000-8000-000000000001:00000002-0000-7000-8000-000000000002
  local -a fixture_env
  command -v jq >/dev/null || { pass "Rex ordinary wedge # SKIP jq not found"; return 0; }
  dir=$(liveness_fixture rex-wedge agy 300)
  state="$dir/state"
  key=$(watch_window_key "$window")
  hash=$(hash_text 'idle prompt')
  marker="$state/.dead-reported-$key"
  make_rex_fake "$dir" && [ -x "$dir/bin/rex" ] || fail "could not install the Rex fixture CLI"
  fm_write_meta "$state/lane.meta" "window=$window" kind=ship harness=agy backend=rex \
    "worktree=$dir/wt" spawn_gen=sg-1 rex_server=unix:///fake/rex.sock
  printf '{}\n' > "$state/home-summary.json"
  rex_readable_pane_fixture "$dir" "$window"
  fixture_env=(FM_HOME="$dir" FM_BACKEND=rex FM_BACKEND_REX_EVENTS_FORCE=0
    FM_REX_FAKE_DIR="$dir/fake" REX_BIN_DIR="$dir/bin" FM_STALE_ESCALATE_SECS=10)
  printf 'missing %s\n' "$hash" > "$marker"
  for verdict in dead unreadable; do
    printf '%s\n' "$hash" > "$state/.hash-$key"
    printf '%s\n' "$hash" > "$state/.stale-$key"
    printf '3\n' > "$state/.count-$key"
    printf '%s\n' "$(( $(date +%s) - 100 ))" > "$state/.stale-since-$key"
    if [ "$verdict" = unreadable ]; then
      printf '{\n' > "$dir/fake/process/${window#*:}.json"
    fi
    liveness_round "$dir" exit "${fixture_env[@]}" || fail "ordinary Rex patrol did not wake for $verdict"
    if [ "$verdict" = dead ]; then
      assert_grep 'agent dead' "$dir/watch.out" "ordinary Rex patrol must report the changed verdict"
      assert_equals "dead $hash" "$(cat "$marker" 2>/dev/null)" "ordinary Rex patrol must record the verdict and pane hash"
    else
      assert_grep 'possible wedge' "$dir/watch.out" "an unreadable Rex process must follow ordinary escalation"
      assert_absent "$marker" "ordinary Rex patrol must clear the exit marker after an unreadable probe"
    fi
    assert_absent "$state/.gone-probed-$key" "ordinary Rex patrol must skip direct probes"
    assert_equals 1 "$(wedge_stale_wakes "$state" "$window")" "ordinary Rex patrol must queue one wake for $verdict"
    FM_HOME="$dir" FM_REX_FAKE_DIR="$dir/fake" REX_BIN_DIR="$dir/bin" \
      ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the Rex ordinary wake"
  done
  pass "ordinary Rex patrol clears inconclusive records and keeps verdict-specific exit deduplication"
}

test_herdr_handoff_does_not_report_missing_endpoint() {
  local dir window=handoff:w1:p2 key real_sleep
  command -v jq >/dev/null || { pass "watcher respects Herdr handoff # SKIP jq not found"; return 0; }
  real_sleep=$(command -v sleep)
  dir=$(liveness_fixture herdr-handoff agy 300)
  fm_write_meta "$dir/state/lane.meta" "window=$window" kind=ship harness=agy backend=herdr "worktree=$dir/wt" spawn_gen=sg-1
  set_mtime "$(( $(date +%s) - 300 ))" "$dir/state/lane.meta"
  printf '{}\n' > "$dir/state/home-summary.json"
  mkdir -p "$dir/herdr"
  : > "$dir/herdr/firstmate-server-replacing"
  jq -n --arg socket "$dir/herdr/server.socket" '{server: {running: false, socket: $socket}}' > "$dir/herdr/status"
  cat > "$dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1:$2" in
  status:--json) cat "$FM_FAKE_HERDR_FIXTURE/status"; exit 0 ;;
  pane:*|agent:*|server:*) printf '%s\n' "$*" >> "$FM_FAKE_HERDR_FIXTURE/endpoint-calls" ;;
esac
printf '{"error":{"code":"server_not_running"}}\n'
exit 1
SH
  cat > "$dir/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
[ "$*" = 0.5 ] || exec "$FM_REAL_SLEEP" "$@"
SH
  chmod +x "$dir/fakebin/herdr" "$dir/fakebin/sleep"
  liveness_round "$dir" absorb FM_HOME="$dir" FM_FAKE_HERDR_FIXTURE="$dir/herdr" \
    FM_REAL_SLEEP="$real_sleep" FM_BACKEND_HERDR_CLIENT_SESSION=handoff FM_BACKEND_HERDR_BIN="$dir/fakebin/herdr" \
    FM_BACKEND_HERDR_EVENTS_FORCE=0 \
    || fail "a stopped server during handoff woke firstmate: $(cat "$dir/watch.out")"
  key=$(watch_window_key "$window")
  [ -s "$dir/state/.gone-probed-$key" ] || fail "the watcher did not reach the direct liveness probe"
  [ ! -s "$dir/herdr/endpoint-calls" ] || fail "Herdr endpoint calls during handoff: $(cat "$dir/herdr/endpoint-calls")"
  [ "$(wedge_stale_wakes "$dir/state" "$window")" -eq 0 ] || fail "the watcher queued a wake during handoff"
  pass "a stopped Herdr server under handoff queues no gone notification"
}

test_herdr_park_rechecks_without_a_socket_in_status() {
  local dir state window=park-test:w1:p2 key park
  local -a fixture_env
  command -v jq >/dev/null || { pass "Herdr park recheck # SKIP jq not found"; return 0; }
  dir=$(liveness_fixture herdr-park agy 300)
  state="$dir/state"
  key=$(watch_window_key "$window")
  park="$state/lane.control-parked"
  fm_write_meta "$state/lane.meta" "window=$window" kind=ship harness=agy backend=herdr "worktree=$dir/wt" spawn_gen=sg-1
  printf '{}\n' > "$state/home-summary.json"
  printf 'parked_at=%s outcome=stopped\n' "$(date +%s)" > "$park"
  date +%s > "$state/.afk"
  : > "$dir/config/control-park-stale-bound"
  cat > "$dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1:$2" in
  status:--json) printf '{"server":{"running":true}}\n' ;;
  pane:get) printf '{"result":{"pane":{"pane_id":"w1:p2"}}}\n' ;;
  pane:read) printf 'quiet shell prompt\n' ;;
  agent:get) printf '{"result":{"agent":{"agent":"pi","agent_status":"idle"}}}\n' ;;
  pane:process-info)
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w1:p2","shell_pid":4242,"foreground_processes":[{"pid":4242,"name":"zsh","argv":["-zsh"]}]}}}\n'
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$dir/fakebin/herdr-ps" <<'SH'
#!/usr/bin/env bash
printf '4242 1 zsh\n'
SH
  chmod +x "$dir/fakebin/herdr" "$dir/fakebin/herdr-ps"
  fixture_env=(FM_HOME="$dir" FM_BACKEND_HERDR_CLIENT_SESSION=park-test FM_BACKEND_HERDR_BIN="$dir/fakebin/herdr"
    FM_BACKEND_HERDR_EVENTS_FORCE=0 FM_HERDR_PS_BIN="$dir/fakebin/herdr-ps" FM_PAUSE_RESURFACE_SECS=3600)
  liveness_round "$dir" absorb "${fixture_env[@]}" || fail "a fresh Herdr park woke firstmate: $(cat "$dir/watch.out")"
  [ -s "$state/.stale-since-$key" ] || fail "ordinary patrol did not arm the Herdr park timer"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 0 ] || fail "a fresh Herdr park queued a wake"

  set_mtime "$(( $(date +%s) - 5000 ))" "$park" || fail "could not age the Herdr park"
  liveness_round "$dir" exit "${fixture_env[@]}" FM_STALE_ESCALATE_SECS=1 \
    || fail "the due Herdr park did not recheck: $(cat "$dir/watch.out")"
  grep -F 'by fm-control exit, agent dead - rechecked on a long cadence' "$state/.wake-queue" >/dev/null \
    || fail "the queued wake was not a Herdr park recheck: $(cat "$state/.wake-queue")"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 1 ] || fail "the due Herdr park did not queue exactly one wake"
  pass "a quiet Herdr park rechecks when the server status omits the socket"
}

test_dead_agent_under_launch_seed_reports_once() {
  local dir
  dir=$(liveness_fixture husk opencode 300)
  endpoint_husk
  liveness_round "$dir" exit || fail "a dead agent under its launch seed never woke firstmate: $(cat "$dir/watch.out")"
  grep -F 'agent dead' "$dir/watch.out" >/dev/null \
    || fail "the dead agent's wake did not name the dead verdict: $(cat "$dir/watch.out")"
  [ "$(lane_wakes "$dir")" -eq 1 ] || fail "the dead agent queued $(lane_wakes "$dir") wakes, not one"
  ack_stopped_cycle "$dir/state" >/dev/null || fail "could not acknowledge the dead-agent wake"
  recheck_lane_exit_after_cooldown "$dir" || fail "the dead agent re-alarmed: $(cat "$dir/watch.out")"
  endpoint_missing "$dir"
  liveness_round "$dir" absorb || fail "closing the dead agent's shell repeated its alert: $(cat "$dir/watch.out")"
  fm_write_meta "$dir/state/lane.meta" window=test:fm-lane kind=ship harness=opencode backend=tmux \
    "worktree=$dir/wt" spawn_gen=sg-2
  set_mtime "$(( $(date +%s) - 300 ))" "$dir/state/lane.meta"
  liveness_round "$dir" exit || fail "the next launch did not get its own alert: $(cat "$dir/watch.out")"
  [ "$(lane_wakes "$dir")" -eq 1 ] || fail "the next launch did not queue exactly one wake"
  endpoint_reset
  pass "an agent that died under the launch busy seed wakes firstmate once, not after the busy-turn hour"
}

test_dead_agent_with_an_unchanged_display_is_rechecked() {
  local dir probe
  dir=$(liveness_fixture unchanged-husk opencode 300)
  endpoint_alive opencode
  liveness_round "$dir" absorb || fail "a live agent was reported gone: $(cat "$dir/watch.out")"
  probe="$dir/state/.gone-probed-$(watch_window_key test:fm-lane)"
  [ -s "$probe" ] || fail "the watcher never probed the live endpoint"
  endpoint_husk
  # The pane bytes and busy seed stay the same. Advance the probe cooldown
  # without spending a real minute in this fixture.
  set_mtime "$(( $(date +%s) - 61 ))" "$probe"
  liveness_round "$dir" exit || fail "an unchanged pane hid its dead agent: $(cat "$dir/watch.out")"
  grep -F 'agent dead' "$dir/watch.out" >/dev/null || fail "the recheck did not report agent death"
  [ "$(lane_wakes "$dir")" -eq 1 ] || fail "the recheck did not queue exactly one wake"
  endpoint_reset
  pass "the watcher rechecks a previously live busy pane even when its display never changes"
}

test_control_park_exempts_direct_reports_until_cleared() {
  local dir park
  dir=$(liveness_fixture control-park opencode 900)
  park="$dir/state/lane.control-parked"
  printf 'parked_at=%s outcome=stopped\n' "$(date +%s)" > "$park"
  endpoint_missing "$dir"
  liveness_round "$dir" absorb || fail "a parked worker was reported without the cadence flag: $(cat "$dir/watch.out")"
  [ "$(lane_wakes "$dir")" -eq 0 ] || fail "a parked worker queued an exit report"
  rm -f "$park" || fail "could not clear the park as a relaunch would"
  liveness_round "$dir" exit || fail "the endpoint was not reported after its park was cleared"
  [ "$(lane_wakes "$dir")" -eq 1 ] || fail "clearing the park did not restore exit reporting"
  endpoint_reset
  pass "the park record suppresses direct exit reports until cleared, even without the cadence flag"
}

test_pending_teardown_exempts_direct_reports_until_cleared() {
  local dir marker
  dir=$(liveness_fixture pending-teardown opencode 900)
  marker="$dir/state/lane.backlog-close"
  fm_write_meta "$marker" id=lane "data=$dir/data" spawn_gen=sg-1 cleanup_incomplete=0 mode=retain
  endpoint_missing "$dir"
  if ! liveness_round "$dir" absorb FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data"; then
    [ "$(lane_wakes "$dir")" -eq 0 ] || fail "pending teardown queued an exit report"
    fail "the watcher did not keep polling during pending teardown"
  fi
  [ "$(lane_wakes "$dir")" -eq 0 ] || fail "pending teardown queued an exit report"
  assert_absent "$dir/state/.gone-probed-$(watch_window_key test:fm-lane)" "pending teardown must skip the direct probe"
  rm -f "$marker" || fail "could not clear the pending teardown"
  liveness_round "$dir" exit FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" \
    || fail "the endpoint was not reported after pending teardown cleared"
  [ "$(lane_wakes "$dir")" -eq 1 ] || fail "clearing pending teardown did not restore exit reporting"
  endpoint_reset
  pass "pending teardown suppresses direct exit reports until cleared"
}

# Each exemption against the vanished-endpoint fixture that fires without it.
test_exempt_direct_reports_are_never_reported() {
  local dir case_name holder
  sleep 600 >/dev/null 2>&1 &
  holder=$!
  for case_name in review-park secondmate spawn-in-flight; do
    case "$case_name" in
      secondmate) dir=$(liveness_fixture "exempt-$case_name" opencode 900 secondmate) ;;
      *) dir=$(liveness_fixture "exempt-$case_name" opencode 900) ;;
    esac
    case "$case_name" in
      review-park) printf 'pending=0\n' > "$dir/state/lane.review-park" ;;
      spawn-in-flight)
        mkdir -p "$dir/state/.spawn-lane.lock"
        printf '%s\n' "$holder" > "$dir/state/.spawn-lane.lock/pid"
        ;;
    esac
    endpoint_missing "$dir"
    liveness_round "$dir" absorb || fail "an exempt ($case_name) record was reported: $(cat "$dir/watch.out")"
    [ "$(lane_wakes "$dir")" -eq 0 ] || fail "an exempt ($case_name) record queued a wake"
    endpoint_reset
  done
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "review-parked workers, secondmates, and launches in flight are exempt"
}

assert_stale_task_blocks_exit_report() {
  local change=$1 dir state fakebin out pid poll_rc=0 backend=tmux target=test:fm-lane gen=sg-1
  dir=$(liveness_fixture "exempt-$change" opencode 900)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  printf '{}\n' > "$state/home-summary.json"
  case "$change" in
    retargeted) target=test:fm-replacement ;;
    rebound) backend=cmux ;;
    relaunched) gen=sg-2 ;;
    reused) backend=cmux; target=ws:surface; gen=sg-2 ;;
  esac
  fm_write_meta "$dir/replacement.meta" "window=$target" kind=ship harness=opencode "backend=$backend" "spawn_gen=$gen"
  fm_fake_exit0 "$fakebin" cmux
  mv "$fakebin/tmux" "$fakebin/tmux-base"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
if [ -s "$FM_TEST_PROBE_DIR/probe-answered" ]; then
  case "$FM_TEST_PROBE_CHANGE" in
    retargeted|relaunched)
      unset FM_FAKE_TMUX_CAPTURE_COUNT_FILE
      export FM_FAKE_TMUX_WINDOWS="$FM_TEST_REPLACEMENT_WINDOW" FM_FAKE_TMUX_CURRENT_COMMAND=opencode
      exec "${0%/*}/tmux-base" "$@"
      ;;
  esac
fi
if [ "$1" = capture-pane ] && [ "$FM_TEST_PROBE_CHANGE" = reused ] && [ -f "$FM_TEST_PROBE_DIR/replacement.meta" ]; then
  mv "$FM_TEST_PROBE_DIR/replacement.meta" "$FM_TEST_PROBE_DIR/state/lane.meta" || exit 1
fi
if [ "$*" = 'list-windows -t =test -F #{window_name}' ] && [ -s "$FM_TEST_PROBE_MARKER" ]; then
  printf '1\n' > "$FM_TEST_PROBE_DIR/probe-entered"
  for ((i = 0; i < 150; i++)); do
    if [ -f "$FM_TEST_PROBE_DIR/probe-release" ]; then
      printf '1\n' > "$FM_TEST_PROBE_DIR/probe-answered"
      exec "${0%/*}/tmux-base" "$@"
    fi
    sleep 0.1
  done
  exit 1
fi
exec "${0%/*}/tmux-base" "$@"
SH
  chmod +x "$fakebin/tmux"
  endpoint_missing "$dir"
  FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data" FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_FAKE_TMUX_WINDOW=test:fm-lane FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_TEST_PROBE_CHANGE="$change" FM_TEST_PROBE_DIR="$dir" \
    FM_TEST_REPLACEMENT_WINDOW="${target#*:}" \
    FM_TEST_PROBE_MARKER="$state/.gone-probed-$(watch_window_key test:fm-lane)" \
    watch_bg "$state" "$fakebin" "$out"
  pid=$!
  endpoint_reset
  if [ "$change" != reused ]; then
    wait_numeric_file "$dir/probe-entered" 150 || { reap "$pid"; fail "the watcher did not reach the blocked liveness probe"; }
    case "$change" in
      removed) rm -f "$state/lane.meta" ;;
      pending-teardown)
        fm_write_meta "$state/lane.backlog-close" id=lane "data=$dir/data" spawn_gen=sg-1 cleanup_incomplete=0 ;;
      *) mv "$dir/replacement.meta" "$state/lane.meta" ;;
    esac || { reap "$pid"; fail "could not apply $change during the probe"; }
    : > "$dir/probe-release"
  fi
  wait_poll_cycle "$state" "$pid" || poll_rc=$?
  reap "$pid"
  [ "$poll_rc" -eq 0 ] || fail "the watcher did not complete the poll after $change: $(cat "$out")"
  if [ "$change" = reused ]; then
    [ ! -e "$dir/replacement.meta" ] || fail "the ordinary capture did not replace the task record"
    [ ! -e "$state/.gone-probed-$(watch_window_key test:fm-lane)" ] || fail "the old target was probed after task ID reuse"
  else
    [ -s "$dir/probe-answered" ] || fail "the liveness probe did not return its missing endpoint response"
  fi
  [ "$(lane_wakes "$dir")" -eq 0 ] || fail "a $change task queued an exit alert for its old endpoint: $(cat "$out")"
}

test_stale_task_binding_blocks_exit_reports() {
  local change
  for change in removed retargeted rebound relaunched reused pending-teardown; do
    assert_stale_task_blocks_exit_report "$change"
  done
  pass "the watcher requires a current task binding before probing and publishing an exit"
}

test_wedge_exit_rejects_replaced_generation() {
  local dir state key hash marker pid poll_rc=0
  dir=$(liveness_fixture wedge-replacement agy 900)
  state="$dir/state"
  key=$(watch_window_key test:fm-lane)
  hash=$(hash_text 'idle prompt')
  marker="$state/.dead-reported-$key"
  printf '{}\n' > "$state/home-summary.json"
  printf '%s\n' "$hash" > "$state/.hash-$key"
  printf '%s\n' "$hash" > "$state/.stale-$key"
  printf '3\n' > "$state/.count-$key"
  printf '%s\n' "$(( $(date +%s) - 100 ))" > "$state/.stale-since-$key"
  printf 'dead sg-retired\n' > "$marker"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux-base"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_TEST_PROBE_DIR/probe-answered" ] && [ "$1" = capture-pane ]; then
  printf 'replacement render %s\n' "$$"
  exit 0
fi
if [ "$*" = 'display-message -p -t test:fm-lane #{pane_current_command}' ] && [ ! -f "$FM_TEST_PROBE_DIR/probe-answered" ]; then
  printf '1\n' > "$FM_TEST_PROBE_DIR/probe-entered"
  for ((i = 0; i < 150; i++)); do
    if [ -f "$FM_TEST_PROBE_DIR/probe-release" ]; then
      : > "$FM_TEST_PROBE_DIR/probe-answered"
      printf 'bash\n'
      exit 0
    fi
    sleep 0.1
  done
  exit 1
fi
exec "${0%/*}/tmux-base" "$@"
SH
  chmod +x "$dir/fakebin/tmux"
  FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_FAKE_TMUX_WINDOW=test:fm-lane FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_FAKE_TMUX_CURRENT_COMMAND=bash \
    FM_FAKE_CREW_STATE='state: working · source: run-step · ci running' FM_TEST_PROBE_DIR="$dir" FM_STALE_ESCALATE_SECS=10 \
    watch_bg "$state" "$dir/fakebin" "$dir/watch.out"
  pid=$!
  wait_numeric_file "$dir/probe-entered" 150 || { reap "$pid"; fail "the watcher did not reach the ordinary wedge probe"; }
  assert_absent "$state/.gone-probed-$key" "the blocked probe must belong to ordinary patrol"
  fm_write_meta "$state/lane.meta" window=test:fm-lane kind=ship harness=agy backend=tmux "worktree=$dir/wt" spawn_gen=sg-2
  : > "$dir/probe-release"
  wait_poll_cycle "$state" "$pid" || poll_rc=$?
  reap "$pid"
  [ "$(lane_wakes "$dir")" -eq 0 ] || fail "ordinary patrol queued an exit for a replaced launch"
  [ "$poll_rc" -eq 0 ] || fail "the watcher did not keep polling after replacing the launch"
  assert_present "$dir/probe-answered" "the ordinary probe must return its stale observation"
  assert_equals 'dead sg-retired' "$(cat "$marker" 2>/dev/null)" "the stale observation must not update the exit marker"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the stopped watcher"

  mv "$dir/fakebin/tmux-base" "$dir/fakebin/tmux"
  endpoint_missing "$dir"
  liveness_round "$dir" exit FM_HOME="$dir" || fail "the replacement's own exit was lost"
  assert_grep 'agent missing' "$dir/watch.out" "the replacement's disappearance must be reported"
  assert_equals 1 "$(lane_wakes "$dir")" "the replacement must queue exactly one exit"
  assert_equals 'missing sg-2' "$(cat "$marker" 2>/dev/null)" "the replacement must record its own launch"
  endpoint_reset
  pass "ordinary patrol discards a replaced launch's exit and reports the successor's own exit"
}

# A declared wait explains a quiet pane, not a gone agent: a worker that wrote
# `paused:` before a long foreground job and then died under it (its window
# closed, or its agent gone from a still-listed window) is reported once.
test_declared_wait_does_not_hide_a_gone_agent() {
  local dir shape
  for shape in missing husk; do
    dir=$(liveness_fixture "paused-$shape" agy 900)
    printf 'paused [at=1]: long foreground TTS run\n' > "$dir/state/lane.status"
    printf '%s' "$(seen_sig "$dir/state/lane.status")" > "$dir/state/.seen-lane_status"
    case "$shape" in
      missing) endpoint_missing "$dir" ;;
      husk) endpoint_husk ;;
    esac
    liveness_round "$dir" exit || fail "a paused worker whose agent is gone ($shape) stayed silent: $(cat "$dir/watch.out")"
    grep -E 'agent (dead|missing)' "$dir/watch.out" >/dev/null \
      || fail "the paused worker's wake ($shape) did not name the gone agent: $(cat "$dir/watch.out")"
    [ "$(lane_wakes "$dir")" -eq 1 ] || fail "the paused worker ($shape) queued $(lane_wakes "$dir") wakes, not one"
    ack_stopped_cycle "$dir/state" >/dev/null || fail "could not acknowledge the paused worker's wake ($shape)"
    recheck_lane_exit_after_cooldown "$dir" || fail "the paused worker ($shape) re-alarmed: $(cat "$dir/watch.out")"
    [ "$(lane_wakes "$dir")" -eq 0 ] || fail "the paused worker ($shape) queued a repeat wake"
    endpoint_reset
  done
  pass "a declared wait does not hide an agent proven gone under it"
}

# CI's stock macOS Bash lane sets FM_TEST_STOCK_BASH=1 to run just the bash-3.2
# churn-deferral regression. The rest of this file is not a 3.2 snapshot suite.
# Adding another stock-bash case means adding it to this list, not to ci.yml.
if [ -n "${FM_TEST_STOCK_BASH:-}" ]; then
  fm_test_run test_turn_ended_churn_existing_marker_absorbed
  exit 0
fi
if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

fm_test_run \
  test_colliding_endpoints_keep_independent_stale_history \
  test_long_endpoint_keeps_stale_history \
  test_window_keys_encode_supported_endpoint_bytes \
  test_pi_stream_silence_uses_inspection_timer \
  test_pi_model_progress_and_legacy_fallback \
  test_pi_stream_publication_lock_revalidation \
  test_pi_stream_uninterrupted_publication \
  test_pi_stream_terminal_publication \
  test_pi_stream_counter_write_failures \
  test_pi_stream_resume_restarts_capped_episode \
  test_status_span_actionable_classifier \
  test_status_span_survives_a_later_routine_append \
  test_status_span_respects_decision_closure \
  test_status_span_closure_from_an_offset \
  test_malformed_seen_signature_reads_the_whole_log \
  test_stale_is_terminal_classifier \
  test_classifier_primitives \
  test_unrecognized_status_prefix_is_visible \
  test_crew_is_provably_working_classifier \
  test_status_is_paused_classifier \
  test_crew_absorb_class_classifier \
  test_crew_worktree_written_since_classifier \
  test_empty_write_prune_widens_the_probe \
  test_empty_write_prune_from_the_environment_widens_the_probe \
  test_worktree_write_probe_is_wall_clock_bounded \
  test_signal_crew_provably_working_classifier \
  test_signal_paths_checkpoint_between_workers \
  test_aborted_run_superseded_by_busy_verdict \
  test_secondmate_status_routine_absorbed_routed_surfaced_classifier \
  test_provably_working_signal_absorbed \
  test_turn_ended_provably_working_absorbed \
  test_turn_ended_not_working_surfaced \
  test_turn_ended_churning_pane_absorbed \
  test_turn_ended_churn_resets_prior_stale_classification \
  test_turn_ended_churn_resets_wedge_state_before_stale_poll \
  test_turn_ended_churn_existing_marker_absorbed \
  test_turn_ended_still_pane_surfaced \
  test_turn_ended_malformed_prior_hash_surfaced \
  test_unknown_alive_stale_is_bounded_after_its_first_alarm \
  test_unknown_alive_stale_without_progress_keeps_surfacing \
  test_turn_ended_trailing_newline_prior_hash_surfaced \
  test_secondmate_turn_ended_churning_pane_surfaced \
  test_turn_ended_colliding_window_key_surfaced \
  test_turn_ended_duplicate_endpoint_records_surfaced \
  test_turn_ended_mixed_positive_evidence_batch_absorbed \
  test_turn_ended_mixed_positive_evidence_batch_default_off \
  test_status_and_turn_end_batch_never_uses_churn_evidence \
  test_turn_ended_churn_absorb_off_by_default \
  test_turn_ended_churn_absorb_bounded \
  test_turn_ended_churn_timer_write_failure_surfaced \
  test_turn_ended_invalid_churn_bound_surfaced \
  test_turn_ended_oversized_churn_bound_surfaced \
  test_turn_ended_invalid_churn_deadline_surfaced \
  test_turn_ended_surfaced_batch_opens_no_partial_deadline \
  test_working_note_not_working_surfaced \
  test_secondmate_status_note_surfaced_despite_busy_agent \
  test_secondmate_routine_progress_absorbed_then_note_surfaced \
  test_secondmate_buried_block_wakes_despite_busy_agent \
  test_self_announced_close_does_not_rewake_but_next_note_does \
  test_self_announced_close_after_open_decisions_fold_does_not_rewake \
  test_folded_worker_decision_without_home_append_still_wakes \
  test_separate_self_announced_answers_after_fold_wake_once \
  test_self_announced_close_after_fold_still_surfaces_folded_worker_failure \
  test_self_announced_close_after_fold_still_surfaces_folded_secondmate_lines \
  test_actionable_signal_surfaced \
  test_needs_decision_signal_payload_marked_for_branch_exclusion \
  test_needs_decision_reconciliation_required_still_marked \
  test_captain_held_signal_payload_marked_for_branch_exclusion \
  test_pending_reply_escalation_signal_payload_marked_for_branch_exclusion \
  test_ordinary_blocked_signal_payload_remains_branch_eligible \
  test_routine_signal_payload_not_marked_needs_decision \
  test_actionable_signal_survives_a_later_routine_append \
  test_keyed_decision_signal_reads_only_the_new_span \
  test_release_completion_survives_a_later_routine_append \
  test_routine_appends_after_a_classified_event_stay_absorbed \
  test_unreadable_status_reports_once_per_file_state \
  test_permission_recovery_surfaces_preserved_status \
  test_terminal_stale_surfaced \
  test_finished_parked_redraw_absorbed \
  test_finished_parked_is_off_without_the_switch \
  test_finished_parked_wedges_still_alarm \
  test_finished_parked_refusals_name_their_signal \
  test_stale_terminal_status_overridden_by_active_run \
  test_nonterminal_stale_provably_working_absorbed_then_escalated \
  test_wedge_escalation_marks_demand_deep_inspection_after_threshold \
  test_wedge_escalation_resets_when_pane_becomes_active \
  test_gone_endpoint_reports_once_instead_of_escalating_forever \
  test_live_and_unproven_endpoints_still_wedge_escalate \
  test_wedge_guards_absent_config_keeps_the_unchanged_ladder \
  test_wedge_guard_critical_defers_one_window_at_a_time_up_to_the_cap \
  test_wedge_guard_failures_fail_open \
  test_wedge_guard_never_defers_a_gone_endpoint \
  test_gone_report_rearms_when_the_endpoint_comes_back \
  test_second_death_after_a_same_window_relaunch_reports_in_full \
  test_identical_dead_display_of_a_successor_still_reports \
  test_parked_gate_budget_defers_ships_to_next_cycle \
  test_parked_gate_first_read_is_not_retried_after_a_clock_tick \
  test_parked_gate_partial_budget_is_fair_across_cycles_and_restarts \
  test_parked_gate_wake_is_off_without_its_flag \
  test_parked_human_gate_wakes_once_per_gate \
  test_parked_gate_wake_keeps_a_durable_row_when_delivery_is_lost \
  test_parked_gate_wake_without_a_status_log_still_wakes \
  test_parked_gate_wake_skips_an_existing_symlinked_status \
  test_parked_human_gate_with_a_decision_record_does_not_wake \
  test_parked_gate_wake_skips_running_crewmate_owed_and_scout \
  test_vanished_endpoint_without_status_reports_once \
  test_detached_tmux_prefix_records_resolved_session \
  test_legacy_task_skips_direct_exit_probe \
  test_hc_skips_direct_exit_probe \
  test_hc_ordinary_wedge_preserves_exit_records \
  test_unsupported_backend_skips_exit_probes \
  test_t3code_skips_direct_exit_checks \
  test_vanished_tmux_session_reports_beside_refreshing_neighbor \
  test_rex_skips_direct_exit_probes \
  test_rex_ordinary_wedge_preserves_exit_records \
  test_herdr_handoff_does_not_report_missing_endpoint \
  test_herdr_park_rechecks_without_a_socket_in_status \
  test_dead_agent_under_launch_seed_reports_once \
  test_dead_agent_with_an_unchanged_display_is_rechecked \
  test_control_park_exempts_direct_reports_until_cleared \
  test_pending_teardown_exempts_direct_reports_until_cleared \
  test_exempt_direct_reports_are_never_reported \
  test_stale_task_binding_blocks_exit_reports \
  test_wedge_exit_rejects_replaced_generation \
  test_declared_wait_does_not_hide_a_gone_agent
