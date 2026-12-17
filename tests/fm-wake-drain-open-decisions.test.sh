#!/usr/bin/env bash
# tests/fm-wake-drain-open-decisions.test.sh - behavior tests for the OPEN
# DECISIONS section bin/fm-wake-drain.sh prints on every drain (including the
# empty-queue fast path). The section is pure wiring around
# fm-classify-lib.sh's status_open_decisions fold (the ONE authoritative
# open/resolved statement); these tests exercise the real drain script over
# crafted status logs and assert on its printed output, not on the fold's own
# source text.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-drain-open-decisions-tests)

test_buried_decision_still_surfaces() {
  local dir state out
  dir=$(make_case buried)
  state="$dir/state"
  out="$dir/drain.out"
  # The needs-decision line sits under later routine and unrelated-key lines,
  # exactly the burial scenario the fix targets: last-line-only reads would
  # show "resolved [key=other]" and hide the still-open api-shape decision.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task1.status"
  printf 'working: continuing other work\n' >> "$state/task1.status"
  printf 'resolved [key=other]: unrelated decision closed\n' >> "$state/task1.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on a buried decision"

  grep -F 'OPEN DECISIONS' "$out" >/dev/null || fail "buried decision produced no OPEN DECISIONS section"
  grep -F 'task1' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
    || fail "buried needs-decision was not surfaced with its task, key, and note"
  grep -F "close one by answering it: bin/fm-send.sh <task> --resolve-key <key>" "$out" >/dev/null \
    || fail "open section is missing the answerer-closes hint"
  pass "a needs-decision buried under later routine/other-key lines still reports as open"
}

test_explicit_resolution_closes_it() {
  local dir state out
  dir=$(make_case resolved)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task2.status"
  printf 'resolved [key=api-shape]: went with REST\n' >> "$state/task2.status"
  printf 'done: shipped\n' >> "$state/task2.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after an explicit resolution"

  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "an explicitly resolved decision still printed as open: $(cat "$out")"
  fi
  pass "an explicit resolved [key=X] closes the keyed decision"
}

test_reserved_key_namespace_is_owned_by_its_library() {
  local dir state out
  dir=$(make_case reserved-key)
  state="$dir/state"
  out="$dir/drain.out"
  # `pending-reply-<id>` names a decision bin/fm-pending-reply-lib.sh raises and
  # is the only writer that closes it. Every writer reaches this same stream - a
  # local mate appends into it directly, and a remote mate's lines are mirrored
  # into it verbatim - so another writer must not be able to take that key over
  # or clear it just by naming it.
  printf 'blocked [key=pending-reply-abcdef0123456789]: pending-reply-missed: task=ios pending-reply-id=abcdef0123456789 request=ship it\n' > "$state/task9.status"
  printf 'blocked [key=pending-reply-abcdef0123456789]: shipping is blocked on infra\n' >> "$state/task9.status"
  printf 'resolved [key=pending-reply-abcdef0123456789]: all good now\n' >> "$state/task9.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on reserved-key lines"

  grep -F 'pending-reply-id=abcdef0123456789' "$out" >/dev/null \
    || fail "a foreign resolution cleared a reserved decision it does not own: $(cat "$out")"
  if grep -F 'shipping is blocked on infra' "$out" >/dev/null; then
    fail "a foreign line took over a reserved decision key: $(cat "$out")"
  fi

  # The owner's own resolution, which speaks that namespace's vocabulary, closes it.
  printf 'resolved [key=pending-reply-abcdef0123456789]: pending-reply-resolved: task=ios pending-reply-id=abcdef0123456789 via=status\n' >> "$state/task9.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after the owner closed its decision"
  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "the owner's own resolution did not close its reserved decision: $(cat "$out")"
  fi
  pass "a reserved decision key can only be opened or closed by its owning library"
}

test_later_unrelated_terminal_line_does_not_close_it() {
  local dir state out
  dir=$(make_case unrelated-terminal)
  state="$dir/state"
  out="$dir/drain.out"
  # A later done: with no matching [key=...] token opens/closes only the
  # "default" key; it must never clear the still-open api-shape decision.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task3.status"
  printf 'done: unrelated later milestone\n' >> "$state/task3.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after an unrelated terminal line"

  grep -F 'task3' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
    || fail "a later unrelated terminal line incorrectly cleared the open decision"
  pass "a later unrelated terminal line never clears an open decision"
}

test_no_open_decisions_prints_nothing() {
  local dir state out
  dir=$(make_case none-open)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'working: on it\n' > "$state/task4.status"
  printf 'resolved: shipped clean\n' > "$state/task5.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed with no open decisions"

  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "the empty case printed an OPEN DECISIONS section: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "the empty case with no queued wakes was not silent: $(cat "$out")"
  pass "no open decisions across the fleet prints nothing"
}

test_open_decision_surfaces_even_with_an_unrelated_queued_wake() {
  local dir state out
  dir=$(make_case fleet-wide)
  state="$dir/state"
  out="$dir/drain.out"
  # task6 has a buried, still-open decision but generates NO new queue record
  # this turn; task7 is what actually wakes the drain. The fleet-wide scan
  # must still catch task6's decision alongside task7's own raw row.
  printf 'needs-decision [key=migration]: pick the rollout plan\n' > "$state/task6.status"
  printf 'working: continuing\n' >> "$state/task6.status"
  printf 'blocked: waiting on credentials\n' > "$state/task7.status"
  append_wake "$state" signal task7.status "blocked: waiting on credentials" \
    || fail "queueing the unrelated wake failed"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed with a mixed fleet"

  grep "$(printf '\tsignal\ttask7.status\t')" "$out" >/dev/null || fail "task7's own raw row is missing"
  grep -F 'task6' "$out" | grep -F '[key=migration]' >/dev/null \
    || fail "task6's buried decision was not surfaced even though only task7 queued a wake"
  pass "the open-decision section is fleet-wide, not scoped to this drain's own queued records"
}

test_buried_decision_surfaces_on_the_empty_queue_fast_path() {
  local dir state out
  dir=$(make_case empty-queue-fast-path)
  state="$dir/state"
  out="$dir/drain.out"
  # No wake is queued at all (the empty-queue exit), but the decision is still
  # open on disk - session-start relies on exactly this path.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task8.status"
  printf 'working: continuing\n' >> "$state/task8.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "empty-queue drain failed"

  grep -F 'task8' "$out" | grep -F '[key=api-shape]' >/dev/null \
    || fail "the empty-queue fast path did not surface a still-open decision"
  pass "a buried open decision surfaces even when the wake queue itself is empty"
}

test_status_symlink_is_not_followed() {
  local dir state out
  dir=$(make_case status-symlink)
  state="$dir/state"
  out="$dir/drain.out"
  mkdir -p "$dir/outside"
  printf 'needs-decision [key=local]: keep this visible\n' > "$state/local.status"
  printf 'needs-decision [key=foreign]: do not expose this\n' > "$dir/outside/foreign.status"
  ln -s ../outside/foreign.status "$state/linked.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed with a symlinked status file"

  grep -F 'local [key=local] needs-decision: keep this visible' "$out" >/dev/null \
    || fail "the valid local decision did not surface alongside a rejected status symlink"
  if grep -F 'do not expose this' "$out" >/dev/null; then
    fail "the fleet scan followed a status symlink outside the state directory"
  fi
  pass "the fleet-wide decision scan does not follow status symlinks"
}

# The per-item cut now comes from bin/fm-line-cap-lib.sh, shared with the
# session-start digest's status tails so one truncation marker means the same
# thing wherever an agent meets it. This pins the drain's own end of that
# contract: the lede survives, the marker appears, and the item still fits the
# section's per-item budget including the newline it is charged for.
test_over_long_decision_note_is_capped_with_a_marker() {
  local dir state out line longest
  dir=$(make_case long-note)
  state="$dir/state"
  out="$dir/drain.out"
  {
    printf 'needs-decision [key=api-shape]: pick REST or RPC'
    awk 'BEGIN { while (i++ < 200) printf " and-then-some" }'
    printf '\n'
  } > "$state/task-long.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on an over-long decision note"

  line=$(grep -F 'task-long' "$out")
  case "$line" in
    'task-long [key=api-shape] needs-decision: pick REST or RPC'*' [truncated]') : ;;
    *) fail "an over-long decision note was not capped with its lede intact: $line" ;;
  esac
  longest=${#line}
  [ "$longest" -le 219 ] || fail "a capped decision item ran $longest characters past its per-item budget"

  printf 'needs-decision [key=short]: brief enough to keep whole\n' > "$state/task-short.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on a short decision note"
  grep -F 'task-short [key=short] needs-decision: brief enough to keep whole' "$out" >/dev/null \
    || fail "a decision note already under the cap was altered"
  if grep -F 'brief enough to keep whole [truncated]' "$out" >/dev/null; then
    fail "a decision note already under the cap was marked truncated"
  fi

  pass "an over-long open decision is cut to its per-item budget with the shared truncation marker"
}

# The body of the leading NEW OPEN DECISIONS block, up to the standing list.
new_block_body() {  # <drain-output>
  awk '
    /^NEW OPEN DECISIONS \(/ { in_block=1; next }
    in_block && /^OPEN DECISIONS/ { exit }
    in_block { print }
  ' "$1"
}

test_new_decision_is_flagged_once_on_the_next_main_drain() {
  local dir state out first second third body
  dir=$(make_case new-decision-flag)
  state="$dir/state"
  first="$dir/first.out"; second="$dir/second.out"; third="$dir/third.out"; out="$dir/later.out"

  printf 'needs-decision [key=old-call]: standing question\n' > "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$first" || fail "baseline main drain failed"
  grep -F 'mate [key=old-call] needs-decision: standing question' "$first" >/dev/null \
    || fail "the standing decision was not listed: $(cat "$first")"
  if grep -F 'NEW OPEN DECISIONS (' "$first" >/dev/null; then
    fail "the first main drain replayed the decisions already open as new: $(cat "$first")"
  fi

  printf 'needs-decision [key=fresh-call] [at=1795722608]: brand new question\n' >> "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$second" || fail "second main drain failed"
  grep -F 'NEW OPEN DECISIONS (' "$second" >/dev/null \
    || fail "a decision that opened since the last main drain was not flagged as new: $(cat "$second")"
  body=$(new_block_body "$second")
  case "$body" in *'mate [key=fresh-call] needs-decision: brand new question'*) ;; *) fail "the new decision is missing from the new block: $body" ;; esac
  case "$body" in *old-call*) fail "an already presented decision was flagged new again: $body" ;; esac
  grep -F 'mate [key=old-call] needs-decision: standing question' "$second" >/dev/null \
    || fail "the standing list lost a decision after the new block was added: $(cat "$second")"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$third" || fail "third main drain failed"
  if grep -F 'NEW OPEN DECISIONS (' "$third" >/dev/null; then
    fail "a presented decision was flagged new a second time: $(cat "$third")"
  fi

  printf 'needs-decision [key=fresh-call] [at=1795722700]: brand new question\n' >> "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "republish drain failed"
  if grep -F 'NEW OPEN DECISIONS (' "$out" >/dev/null; then
    fail "a republished identical decision was flagged new again: $(cat "$out")"
  fi

  printf 'needs-decision [key=fresh-call]: the question changed\n' >> "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "changed-note drain failed"
  body=$(new_block_body "$out")
  case "$body" in *'mate [key=fresh-call] needs-decision: the question changed'*) ;; *) fail "a changed decision was not flagged new: $(cat "$out")" ;; esac

  printf 'resolved [key=fresh-call]: answered\n' >> "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "resolution drain failed"
  printf 'needs-decision [key=fresh-call]: the question changed\n' >> "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "reopen drain failed"
  body=$(new_block_body "$out")
  case "$body" in *'mate [key=fresh-call] needs-decision: the question changed'*) ;; *) fail "a reopened decision was not flagged new: $(cat "$out")" ;; esac
  pass "a decision first seen by a main drain is flagged new once; a changed or reopened one is flagged again; the standing list is unchanged"
}

test_branch_drain_cannot_consume_the_main_new_flag() {
  local dir state branch_out branch_err main_out sequence generation body
  dir=$(make_case new-decision-branch)
  state="$dir/state"
  branch_out="$dir/branch.out"; branch_err="$dir/branch.err"; main_out="$dir/main.out"

  printf 'working: quiet\n' > "$state/lane.status"
  printf 'needs-decision [key=seen]: baseline decision\n' > "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/baseline.out" || fail "baseline main drain failed"

  printf 'needs-decision [key=unseen]: opened while the engine held a wake\n' >> "$state/mate.status"
  append_wake "$state" signal lane.status 'signal: lane.status' || fail "could not queue the branch wake"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-grant.sh" activate "$$" new-decision-grant \
    || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-grant.sh" publish new-decision-grant 1 \
    || fail "branch grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$branch_out" 2> "$branch_err" \
    || fail "branch drain failed: $(cat "$branch_err")"
  if grep -F 'NEW OPEN DECISIONS (' "$branch_out" >/dev/null; then
    fail "the branch actor printed the main-only new decision block: $(cat "$branch_out")"
  fi
  grep -F 'mate [key=unseen] needs-decision: opened while the engine held a wake' "$branch_out" >/dev/null \
    || fail "the branch drain did not list the standing decision: $(cat "$branch_out")"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$branch_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$branch_err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "branch drain omitted its acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" \
    --ack-through "$sequence" --recovery-generation "$generation" || fail "branch acknowledgement failed"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$main_out" || fail "main drain failed after the engine drain"
  body=$(new_block_body "$main_out")
  case "$body" in *'mate [key=unseen] needs-decision: opened while the engine held a wake'*) ;; *) fail "an engine drain consumed the decision before main saw it: $(cat "$main_out")" ;; esac
  pass "the supervision engine's drains never consume the new-decision flag main has not seen"
}

test_failed_output_does_not_record_the_new_decision_as_presented() {
  local dir state fakebin failed retry real_cat body
  dir=$(make_case new-decision-output-failure)
  state="$dir/state"
  fakebin="$dir/fakebin"
  failed="$dir/failed.out"; retry="$dir/retry.out"
  real_cat=$(command -v cat)
  mkdir -p "$fakebin"

  printf 'needs-decision [key=seen]: baseline decision\n' > "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/baseline.out" || fail "baseline main drain failed"
  printf 'needs-decision [key=unseen]: retry me\n' >> "$state/mate.status"

  cat > "$fakebin/cat" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  "$state"/.status-presentation.prepared.*) exit 1 ;;
esac
exec "$real_cat" "\$@"
SH
  chmod +x "$fakebin/cat"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$failed" || true
  [ ! -s "$failed" ] || fail "the failed output consumer received unexpected bytes: $(cat "$failed")"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$retry" || fail "retry drain failed"
  body=$(new_block_body "$retry")
  case "$body" in *'mate [key=unseen] needs-decision: retry me'*) ;; *) fail "a failed output consumer consumed the new-decision flag: $(cat "$retry")" ;; esac
  pass "a failed output consumer leaves the new-decision flag for the next drain"
}

test_first_decision_after_an_empty_main_drain_is_flagged_new() {
  local dir state first out body
  dir=$(make_case new-decision-empty-start)
  state="$dir/state"
  first="$dir/first.out"; out="$dir/second.out"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$first" || fail "main drain with no status file failed"
  [ ! -s "$first" ] || fail "a main drain with no status file was not silent: $(cat "$first")"

  printf 'needs-decision [key=first-call]: the first question of the session\n' > "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "main drain after the first decision failed"
  body=$(new_block_body "$out")
  case "$body" in *'mate [key=first-call] needs-decision: the first question of the session'*) ;; *) fail "the first decision after an empty main drain was not flagged new: $(cat "$out")" ;; esac
  pass "a decision raised after a main drain that found no status file is flagged new"
}

test_identical_reopen_between_main_drains_stays_in_the_standing_list() {
  local dir state out
  dir=$(make_case new-decision-identical-reopen)
  state="$dir/state"
  out="$dir/drain.out"

  printf 'working: quiet\n' > "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/baseline.out" || fail "baseline main drain failed"
  printf 'needs-decision [key=api]: choose\n' >> "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/presented.out" || fail "presenting main drain failed"
  grep -F 'NEW OPEN DECISIONS (' "$dir/presented.out" >/dev/null \
    || fail "the decision was not presented as new: $(cat "$dir/presented.out")"

  printf 'resolved [key=api]: answered\n' >> "$state/mate.status"
  printf 'needs-decision [key=api]: choose\n' >> "$state/mate.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "main drain after the identical reopen failed"
  if grep -F 'NEW OPEN DECISIONS (' "$out" >/dev/null; then
    fail "an identical reopen between two main drains was flagged new: $(cat "$out")"
  fi
  grep -F 'mate [key=api] needs-decision: choose' "$out" >/dev/null \
    || fail "an identical reopen dropped out of the standing OPEN DECISIONS list: $(cat "$out")"
  pass "an identical reopen between two main drains is not flagged new and stays in the standing list"
}

# The NEW block's caps are byte caps (220 per item, newline included, and 1500
# for the block) whatever the caller's locale. Under a UTF-8 locale a
# character-counting cut lets a CJK note run about three times past both. The
# decisions the block cap leaves out stay new, so the next main drain shows
# them and the two drains together cover every new decision exactly once.
test_multibyte_new_decisions_respect_byte_caps_and_overflow_to_next_drain() {
  local dir state first second body line bytes total i seen=''
  local note='決定が必要です決定が必要です決定が必要です決定が必要です決定が必要です決定が必要です決定が必要です決定が必要です決定が必要です決定が必要です'
  dir=$(make_case new-decision-multibyte)
  state="$dir/state"
  first="$dir/first.out"; second="$dir/second.out"

  printf 'working: quiet\n' > "$state/mate.status"
  LC_ALL=C.UTF-8 FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/baseline.out" || fail "baseline main drain failed"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    printf 'needs-decision [key=k%s]: %s\n' "$i" "$note" >> "$state/mate.status"
  done

  LC_ALL=C.UTF-8 FM_STATE_OVERRIDE="$state" "$DRAIN" > "$first" || fail "first multibyte drain failed"
  grep -F 'NEW OPEN DECISIONS: 4 more omitted (byte cap); they stay new for the next drain' "$first" >/dev/null \
    || fail "the 1500-byte block cap did not omit the decisions past it: $(cat "$first")"
  body=$(new_block_body "$first" | grep -v '^NEW OPEN DECISIONS: ')
  total=$(printf '%s\n' "$body" | LC_ALL=C wc -c | tr -d ' ')
  [ "$total" -le 1500 ] || fail "the NEW block items ran $total bytes past the 1500-byte cap"
  while IFS= read -r line; do
    bytes=$(printf '%s\n' "$line" | LC_ALL=C wc -c | tr -d ' ')
    [ "$bytes" -le 220 ] || fail "a NEW block item ran $bytes bytes past the 220-byte item cap: $line"
    case "$line" in *' [truncated]') ;; *) fail "an over-long multibyte item lost its truncation marker: $line" ;; esac
    printf '%s' "$line" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 \
      || fail "the byte cut split a multibyte character: $line"
    seen="$seen ${line#mate \[key=}"
  done <<EOF
$body
EOF

  LC_ALL=C.UTF-8 FM_STATE_OVERRIDE="$state" "$DRAIN" > "$second" || fail "second multibyte drain failed"
  if grep -F 'more omitted (byte cap)' "$second" >/dev/null; then
    fail "the overflow drain omitted decisions again: $(cat "$second")"
  fi
  body=$(new_block_body "$second")
  while IFS= read -r line; do
    seen="$seen ${line#mate \[key=}"
  done <<EOF
$body
EOF
  for i in 1 2 3 4 5 6 7 8 9 10; do
    [ "$(printf '%s' "$seen" | grep -o " k$i\]" | wc -l | tr -d ' ')" -eq 1 ] \
      || fail "decision k$i was not shown exactly once across the two drains: $seen"
  done
  pass "multibyte NEW decisions stay inside the byte caps and the omitted ones are new on the next drain"
}

# A main-queue drain whose output never reaches main (the away daemon) opts
# out of the presented-decision record. Oracle: the record is main's own
# "already shown" ledger, so a drain main never reads must leave it byte-for-byte
# as it was, while its wake rows are still drained and acknowledged.
skip_drain_and_ack() {  # <state> <out> <err>
  local state=$1 out=$2 err=$3 sequence generation
  FM_STATE_OVERRIDE="$state" FM_WAKE_DRAIN_SKIP_OPEN_DECISIONS_PRESENTED=1 "$DRAIN" > "$out" 2> "$err" \
    || fail "opted-out main drain failed: $(cat "$err")"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "opted-out drain omitted its acknowledgement boundary: $(cat "$err")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "opted-out drain acknowledgement failed"
}

test_opted_out_drain_leaves_the_presented_record_alone() {
  local dir state out err main_out record before body
  dir=$(make_case new-decision-skip-record)
  state="$dir/state"
  out="$dir/skip.out"; err="$dir/skip.err"; main_out="$dir/main.out"
  record="$state/.open-decisions-presented"

  printf 'working: quiet\n' > "$state/lane.status"
  printf 'needs-decision [key=early]: opened before any main drain\n' > "$state/mate.status"
  append_wake "$state" signal lane.status 'signal: lane.status' || fail "could not queue the first wake"
  skip_drain_and_ack "$state" "$out" "$err"
  grep -F 'signal: lane.status' "$out" >/dev/null || fail "the opted-out drain did not deliver main's wake row: $(cat "$out")"
  if grep -F 'NEW OPEN DECISIONS (' "$out" >/dev/null; then
    fail "the opted-out drain printed the new-decision block: $(cat "$out")"
  fi
  [ ! -e "$record" ] || fail "the opted-out drain baselined the presented record: $(cat "$record")"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/baseline.out" || fail "baseline main drain failed"
  if grep -F 'signal: lane.status' "$dir/baseline.out" >/dev/null; then
    fail "the acknowledged wake row was delivered again: $(cat "$dir/baseline.out")"
  fi
  [ -f "$record" ] || fail "the normal main drain did not create the presented record"
  before=$(cat "$record")

  printf 'needs-decision [key=fresh]: opened while main was away\n' >> "$state/mate.status"
  printf 'resolved [key=early]: answered\n' >> "$state/mate.status"
  append_wake "$state" signal lane.status 'signal: lane.status again' || fail "could not queue the second wake"
  skip_drain_and_ack "$state" "$out" "$err"
  grep -F 'signal: lane.status again' "$out" >/dev/null || fail "the opted-out drain did not deliver the second wake: $(cat "$out")"
  [ "$(cat "$record")" = "$before" ] || fail "the opted-out drain changed the presented record"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$main_out" || fail "main drain after the opted-out drain failed"
  if grep -F 'signal: lane.status again' "$main_out" >/dev/null; then
    fail "the acknowledged second wake row was delivered again: $(cat "$main_out")"
  fi
  body=$(new_block_body "$main_out")
  case "$body" in *'mate [key=fresh] needs-decision: opened while main was away'*) ;; *) fail "the opted-out drain consumed the new-decision flag: $(cat "$main_out")" ;; esac
  pass "an opted-out main drain delivers and acknowledges wakes without touching the presented-decision record"
}

test_buried_decision_still_surfaces
test_over_long_decision_note_is_capped_with_a_marker
test_explicit_resolution_closes_it
test_later_unrelated_terminal_line_does_not_close_it
test_reserved_key_namespace_is_owned_by_its_library
test_no_open_decisions_prints_nothing
test_open_decision_surfaces_even_with_an_unrelated_queued_wake
test_buried_decision_surfaces_on_the_empty_queue_fast_path
test_status_symlink_is_not_followed
test_new_decision_is_flagged_once_on_the_next_main_drain
test_branch_drain_cannot_consume_the_main_new_flag
test_failed_output_does_not_record_the_new_decision_as_presented
test_first_decision_after_an_empty_main_drain_is_flagged_new
test_identical_reopen_between_main_drains_stays_in_the_standing_list
test_multibyte_new_decisions_respect_byte_caps_and_overflow_to_next_drain
test_opted_out_drain_leaves_the_presented_record_alone
