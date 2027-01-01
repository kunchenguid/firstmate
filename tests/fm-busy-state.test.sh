#!/usr/bin/env bash
# Behavior tests for the semantic busy-state contract (bin/fm-busy-lib.sh and
# its only writer bin/fm-busy-event.sh).
#
# Covers the captain-approved redesign invariants: busy/idle/unknown/dead with
# explicit source attribution; missing, malformed, stale (gen-mismatch), and
# untrusted (source-mismatch) semantic data classify unknown - never idle;
# adapter isolation (one adapter's writer or Grok's regex can never classify
# another adapter); endpoint death is the only process-level override and
# yields dead, never busy; converted adapters never classify from rendered
# footer text. All hermetic over temp dirs; no real agent session is invoked.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-busy-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-busy-state)
EV="$ROOT/bin/fm-busy-event.sh"

new_state_dir() {  # <name>
  local d="$TMP_ROOT/$1/state"
  mkdir -p "$d"
  printf '%s' "$d"
}

# --- writer: arm and apply ---------------------------------------------------

test_arm_seeds_busy_spawn() {
  local state gen out
  state=$(new_state_dir arm-seed)
  gen=$("$EV" arm "$state" t1) || fail "arm failed"
  [ -f "$state/t1.busy-gen" ] || fail "arm did not write the gen sidecar"
  [ "$(cat "$state/t1.busy-gen")" = "$gen" ] || fail "sidecar gen does not match printed gen"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy fm-spawn" ] || fail "seed should classify 'busy fm-spawn', got '$out'"
  pass "arm mints a gen sidecar and seeds busy fm-spawn at seq=1"
}

test_apply_advances_seq_and_source() {
  local state gen out seq
  state=$(new_state_dir apply-seq)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop \
    || fail "apply idle failed"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "idle claude-hook" ] || fail "expected 'idle claude-hook', got '$out'"
  "$EV" apply "$state" t1 busy --gen "$gen" --source claude-hook --event user-prompt-submit \
    || fail "apply busy failed"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy claude-hook" ] || fail "expected 'busy claude-hook', got '$out'"
  seq=$(fm_busy_record_read "$state" t1 | awk '{print $4}')
  [ "$seq" = 3 ] || fail "expected seq 3 after seed + two applies, got '$seq'"
  pass "apply advances seq under the armed gen and attributes the writing source"
}

test_apply_current_gen_reset() {
  local state out
  state=$(new_state_dir apply-current)
  "$EV" arm "$state" t1 >/dev/null
  "$EV" apply "$state" t1 idle --current-gen --source fm-interrupt --event interrupt \
    || fail "apply --current-gen failed"
  out=$(fm_busy_classify tmux w1 pi t1 "$state")
  [ "$out" = "idle fm-interrupt" ] || fail "expected 'idle fm-interrupt', got '$out'"
  "$EV" apply "$state" t1 unknown --current-gen --source fm-recovery --event relaunch \
    || fail "apply unknown failed"
  out=$(fm_busy_classify tmux w1 pi t1 "$state")
  [ "$out" = "unknown fm-recovery" ] || fail "expected 'unknown fm-recovery', got '$out'"
  pass "firstmate-owned interrupt and recovery events bind to the current gen"
}

test_apply_if_seq_never_overwrites_a_newer_event() {
  local state gen before rc=0
  state=$(new_state_dir apply-if-seq)
  gen=$("$EV" arm "$state" t1)
  # A reading taken at seq 1, then a hook event lands first (seq 2).
  "$EV" apply "$state" t1 idle --gen "$gen" --source abacusai-hook --event stop \
    || fail "apply idle failed"
  before=$(cat "$state/t1.busy-state")
  "$EV" apply "$state" t1 unknown --gen "$gen" --source abacusai-screen --event interrupt --if-seq 1 \
    || rc=$?
  [ "$rc" = 3 ] || fail "a moved record should refuse the conditional write with exit 3, got $rc"
  [ "$(cat "$state/t1.busy-state")" = "$before" ] || fail "the refused conditional write changed the record"
  "$EV" apply "$state" t1 unknown --gen "$gen" --source abacusai-screen --event interrupt --if-seq 2 \
    || fail "a matching --if-seq should apply"
  [ "$(fm_busy_record_read "$state" t1)" = 'unknown abacusai-screen interrupt 3' ] \
    || fail "the matching conditional write did not land: $(fm_busy_record_read "$state" t1)"
  rc=0
  "$EV" apply "$state" t1 idle --gen "$gen" --source abacusai-screen --event interrupt --if-seq x >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "a non-numeric --if-seq should be a usage error, got $rc"
  pass "apply --if-seq writes only over the seq it read, checked under the writer lock"
}

test_apply_unarmed_refused() {
  local state
  state=$(new_state_dir apply-unarmed)
  if "$EV" apply "$state" t1 busy --gen g1.2.3 --source claude-hook --event x 2>/dev/null; then
    fail "apply against an unarmed task must be refused"
  fi
  [ ! -f "$state/t1.busy-state" ] || fail "refused apply must not write a record"
  pass "apply is refused for a task whose busy contract was never armed"
}

test_retire_serializes_and_rejects_stale_gen() {
  local state old_gen new_gen out retire_pid i=0
  state=$(new_state_dir retire)
  old_gen=$("$EV" arm "$state" t1)
  mkdir "$state/t1.busy-state.lock"
  "$EV" retire "$state" t1 --gen "$old_gen" >/dev/null 2>&1 &
  retire_pid=$!
  while [ "$i" -lt 20 ] && ! kill -0 "$retire_pid" 2>/dev/null; do
    i=$((i + 1))
  done
  [ -e "$state/t1.busy-state" ] || fail "retire bypassed the writer lock"
  rmdir "$state/t1.busy-state.lock"
  wait "$retire_pid" || fail "retire failed after acquiring the writer lock"
  [ ! -e "$state/t1.busy-state" ] || fail "retire left the record behind"
  [ ! -e "$state/t1.busy-gen" ] || fail "retire left the gen sidecar behind"

  new_gen=$("$EV" arm "$state" t1)
  if "$EV" retire "$state" t1 --gen "$old_gen" 2>/dev/null; then
    fail "retire accepted a superseded incarnation"
  fi
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy fm-spawn" ] || fail "stale retirement changed the new incarnation, got '$out'"
  [ "$(cat "$state/t1.busy-gen")" = "$new_gen" ] || fail "stale retirement changed the new gen"
  pass "retire waits for the writer lock and cannot remove a new incarnation"
}

# Regression for issue #2625: the writer lock's stale-lock branch resolved the
# lock's mtime with `stat -f %m ... || stat -c %Y ...`. On GNU coreutils `-f` is
# *filesystem* stat, so it consumes the format string as a path, complains on
# stderr, prints "  File: ..." on stdout, and still exits 0 - the GNU form in the
# fallback never ran. The following `$((now - mtime))` then evaluated the word
# `File`, which under `set -u` aborted the writer with "File: unbound variable".
# fm-teardown.sh died there after returning the worktree, leaving state/<id>.meta
# and friends behind to generate stale wakes forever, and every re-run died
# identically because the abandoned lock directory was never broken.
#
# The stat and uname stubs make this deterministic on any host: the writer must
# take the Linux path and still break a provably stale lock.
test_stale_lock_broken_under_gnu_stat() {
  local state gen fakebin real_uname out status
  state=$(new_state_dir gnu-stat-lock)
  gen=$("$EV" arm "$state" t1)
  fakebin=$(fm_fakebin "$TMP_ROOT/gnu-stat-lock")
  real_uname=$(command -v uname)

  # GNU coreutils semantics, self-contained so no real stat is consulted.
  cat > "$fakebin/stat" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -c ] && [ "${2:-}" = %Y ]; then
  printf '%s\n' 1000000000   # long-abandoned lock
  exit 0
fi
if [ "${1:-}" = -f ]; then
  echo "stat: cannot read file system information for '$2': No such file or directory" >&2
  shift 2
  printf '  File: "%s"\n' "${1:-}"
  exit 0
fi
exit 1
SH
  chmod +x "$fakebin/stat"
  cat > "$fakebin/uname" <<SH
#!/usr/bin/env bash
if [ \$# -eq 0 ]; then printf 'Linux\n'; exit 0; fi
exec "$real_uname" "\$@"
SH
  chmod +x "$fakebin/uname"

  mkdir "$state/t1.busy-state.lock"
  out=$(PATH="$fakebin:$PATH" "$EV" retire "$state" t1 --gen "$gen" 2>&1) && status=0 || status=$?
  case "$out" in
    *'unbound variable'*) fail "the writer still dies on GNU stat output: $out" ;;
  esac
  [ "$status" = 0 ] || fail "retire did not break a provably stale writer lock: $out"
  [ ! -e "$state/t1.busy-state" ] || fail "retire left the record behind"
  [ ! -e "$state/t1.busy-gen" ] || fail "retire left the gen sidecar behind"
  [ ! -e "$state/t1.busy-state.lock" ] || fail "retire left the stale lock behind"

  # Teardown must be able to run again over the same task without failing.
  PATH="$fakebin:$PATH" "$EV" retire "$state" t1 --current-gen \
    || fail "a repeated retire over already-cleaned state was not idempotent"
  pass "the writer breaks a stale lock instead of dying on GNU stat output"
}

# A writer killed inside its critical section leaves a FRESH orphan lock behind;
# teardown kills a worker whose exit hook may be mid-write and then retires the
# busy state moments later. The writer must outwait the stale bound and break
# that lock on the first retire, rather than give up while the lock is still
# young and leave cleanup to fail until some later retry.
test_fresh_orphan_lock_is_broken_on_the_first_retire() {
  local state gen out status started elapsed
  state=$(new_state_dir fresh-orphan)
  gen=$("$EV" arm "$state" t1)
  mkdir "$state/t1.busy-state.lock"
  started=$SECONDS
  out=$(env -u FM_BUSY_LOCK_STALE_SECS "$EV" retire "$state" t1 --gen "$gen" 2>&1) && status=0 || status=$?
  elapsed=$((SECONDS - started))
  [ "$status" = 0 ] || fail "the first retire over a fresh orphan lock was refused: $out"
  [ ! -e "$state/t1.busy-state" ] || fail "retire left the record behind"
  [ ! -e "$state/t1.busy-gen" ] || fail "retire left the gen sidecar behind"
  [ ! -e "$state/t1.busy-state.lock" ] || fail "retire left the orphan lock behind"
  # Non-vacuity: with the default five-second bound a fresh lock cannot read as
  # stale for about four seconds, so a quick success means something other than
  # the stale window removed it.
  [ "$elapsed" -ge 3 ] \
    || fail "retire succeeded after ${elapsed}s, before a fresh lock could reach the stale bound"
  [ "$elapsed" -le 8 ] || fail "retire took ${elapsed}s to break a fresh orphan lock"
  pass "the first retire outwaits the stale bound and breaks a fresh orphan lock"
}

# The longer wait must not turn into breaking a live writer's lock: a holder
# that releases inside the stale bound is waited for, never broken, and the
# waiter then applies its change.
test_live_writer_lock_is_waited_for_not_broken() {
  local state gen retire_pid
  state=$(new_state_dir live-writer)
  gen=$("$EV" arm "$state" t1)
  mkdir "$state/t1.busy-state.lock"
  : > "$state/t1.busy-state.lock/holder"
  env -u FM_BUSY_LOCK_STALE_SECS "$EV" retire "$state" t1 --gen "$gen" >/dev/null 2>&1 &
  retire_pid=$!
  sleep 1
  kill -0 "$retire_pid" 2>/dev/null || fail "retire did not wait for a live writer's lock"
  [ -e "$state/t1.busy-state.lock/holder" ] || fail "retire broke a live writer's lock"
  [ -e "$state/t1.busy-state" ] || fail "retire bypassed a live writer's lock"
  rm -f "$state/t1.busy-state.lock/holder"
  rmdir "$state/t1.busy-state.lock"
  wait "$retire_pid" || fail "retire failed after the live writer released its lock"
  [ ! -e "$state/t1.busy-state" ] || fail "retire left the record behind"
  pass "a live writer's lock is waited for and never broken"
}

# Digit-only stale settings retain decimal meaning, including 08.
test_leading_zero_stale_setting_waits_for_live_writer() {
  local state gen retire_pid
  state=$(new_state_dir leading-zero-stale)
  gen=$("$EV" arm "$state" t1)
  mkdir "$state/t1.busy-state.lock"
  : > "$state/t1.busy-state.lock/holder"
  env FM_BUSY_LOCK_STALE_SECS=08 "$EV" retire "$state" t1 --gen "$gen" >/dev/null 2>&1 &
  retire_pid=$!
  sleep 1
  kill -0 "$retire_pid" 2>/dev/null || fail "retire did not wait for a live writer's lock"
  [ -e "$state/t1.busy-state.lock/holder" ] || fail "retire broke a live writer's lock"
  [ -e "$state/t1.busy-state" ] || fail "retire bypassed a live writer's lock"
  rm -f "$state/t1.busy-state.lock/holder"
  rmdir "$state/t1.busy-state.lock"
  wait "$retire_pid" || fail "retire failed after the live writer released its lock"
  [ ! -e "$state/t1.busy-state" ] || fail "retire left the record behind"
  pass "a decimal leading-zero stale setting waits for a live writer and completes retirement"
}

# The wait stays bounded: a lock that never ages past the stale bound - live
# writers re-taking it back to back - still ends in a lock-timeout refusal that
# leaves the record untouched.
test_lock_that_stays_young_is_refused_within_a_bound() {
  local state gen stop out status started elapsed toucher i
  state=$(new_state_dir young-lock)
  gen=$("$EV" arm "$state" t1)
  stop="$state/../toucher-running"
  mkdir "$state/t1.busy-state.lock"
  : > "$stop"
  (
    i=0
    while [ -e "$stop" ] && [ "$i" -lt 100 ]; do
      touch "$state/t1.busy-state.lock" 2>/dev/null || true
      sleep 0.2
      i=$((i + 1))
    done
  ) &
  toucher=$!
  started=$SECONDS
  out=$(FM_BUSY_LOCK_STALE_SECS=2 "$EV" retire "$state" t1 --gen "$gen" 2>&1) && status=0 || status=$?
  elapsed=$((SECONDS - started))
  rm -f "$stop"
  wait "$toucher" 2>/dev/null || true
  [ "$status" = 1 ] || fail "retire over a lock that never went stale returned $status: $out"
  case "$out" in
    *'busy-state lock timeout for t1'*) : ;;
    *) fail "the bounded refusal did not name the lock timeout: $out" ;;
  esac
  [ -e "$state/t1.busy-state" ] || fail "a refused retire removed the record"
  [ "$elapsed" -ge 2 ] || fail "retire gave up after ${elapsed}s, inside the stale bound"
  [ "$elapsed" -le 6 ] || fail "retire waited ${elapsed}s, past its bound"
  rmdir "$state/t1.busy-state.lock"
  FM_BUSY_LOCK_STALE_SECS=2 "$EV" retire "$state" t1 --gen "$gen" \
    || fail "retire failed once the lock was released"
  pass "a lock that stays younger than the stale bound is refused within a bound"
}

test_retire_missing_sidecar_is_idempotent() {
  local state gen
  state=$(new_state_dir retire-missing)
  gen=$("$EV" arm "$state" t1)
  rm -f "$state/t1.busy-gen"

  "$EV" retire "$state" t1 --gen "$gen" || fail "exact-gen retire rejected a missing sidecar"
  [ ! -e "$state/t1.busy-state" ] || fail "retire left an orphan record behind"
  "$EV" retire "$state" t1 --gen "$gen" || fail "repeated exact-gen retire was not idempotent"
  "$EV" retire "$state" t1 --current-gen || fail "current-gen retire was not idempotent"

  printf 'malformed gen\n' > "$state/t1.busy-gen"
  printf 'orphan\n' > "$state/t1.busy-state"
  if "$EV" retire "$state" t1 --gen "$gen" 2>/dev/null; then
    fail "retire accepted a malformed existing sidecar"
  fi
  [ -e "$state/t1.busy-state" ] || fail "retire removed the record for a malformed existing sidecar"
  pass "retire treats only an absent sidecar as already retired"
}

# --- stale event rejection ----------------------------------------------------

test_stale_gen_event_rejected() {
  local state old_gen new_gen out
  state=$(new_state_dir stale-event)
  old_gen=$("$EV" arm "$state" t1)
  new_gen=$("$EV" arm "$state" t1)
  [ "$old_gen" != "$new_gen" ] || fail "re-arm must mint a fresh gen"
  if "$EV" apply "$state" t1 idle --gen "$old_gen" --source claude-hook --event stop 2>/dev/null; then
    fail "an event carrying a stale gen must be rejected"
  fi
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy fm-spawn" ] || fail "stale event must not change the record, got '$out'"
  pass "a late event from a previous incarnation is rejected, record unchanged"
}

test_stale_gen_record_unknown() {
  local state gen out
  state=$(new_state_dir stale-record)
  gen=$("$EV" arm "$state" t1)
  # Simulate a record left behind by a superseded incarnation.
  printf 'g-superseded.1.1\n' > "$state/t1.busy-gen.new"
  mv "$state/t1.busy-gen.new" "$state/t1.busy-gen"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown gen-mismatch" ] || fail "stale record must classify 'unknown gen-mismatch', got '$out'"
  pass "a record from a stale incarnation classifies unknown, never idle"
}

# --- missing and malformed semantic data --------------------------------------

test_missing_record_unknown_not_idle() {
  local state out h
  state=$(new_state_dir missing)
  for h in claude opencode pi pi-signed; do
    out=$(fm_busy_classify tmux w1 "$h" t1 "$state")
    [ "$out" = "unknown missing" ] || fail "$h with no record must be 'unknown missing', got '$out'"
  done
  out=$(fm_busy_classify tmux w1 codex t1 "$state")
  [ "$out" = "unknown codex-unverified" ] || fail "codex with no verified source must be 'unknown codex-unverified', got '$out'"
  pass "a converted adapter with no record classifies unknown, never idle"
}

test_malformed_record_unknown() {
  local state gen out
  state=$(new_state_dir malformed)
  gen=$("$EV" arm "$state" t1)
  for bad in \
    'garbage' \
    "v0 gen=$gen seq=1 state=busy source=claude-hook event=x ts=1" \
    "v1 gen=$gen seq=NaN state=busy source=claude-hook event=x ts=1" \
    "v1 gen=$gen seq=1 state=frobbing source=claude-hook event=x ts=1" \
    "v1 gen=$gen seq=1 state=busy source=bad source event=x ts=1" \
    "v1 gen=$gen seq=1 state=busy source=claude-hook event=x ts=1 rogue=1"; do
    printf '%s\n' "$bad" > "$state/t1.busy-state"
    out=$(fm_busy_classify tmux w1 claude t1 "$state")
    [ "$out" = "unknown malformed" ] || fail "malformed record '$bad' must be 'unknown malformed', got '$out'"
  done
  printf 'v1 gen=%s seq=1 state=busy source=claude-hook event=x ts=1\nsecond line\n' "$gen" > "$state/t1.busy-state"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown malformed" ] || fail "multi-line record must be 'unknown malformed', got '$out'"
  pass "malformed records classify unknown malformed, never busy or idle"
}

test_record_without_sidecar_unknown() {
  local state out
  state=$(new_state_dir orphan-record)
  printf 'v1 gen=g1.1.1 seq=1 state=busy source=claude-hook event=x ts=1\n' > "$state/t1.busy-state"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown malformed" ] || fail "record without an armed gen must be unknown, got '$out'"
  pass "a record with no armed gen sidecar classifies unknown"
}

# --- adapter isolation ---------------------------------------------------------

test_source_mismatch_cross_adapter() {
  local state gen out
  state=$(new_state_dir cross-adapter)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source pi-ext --event agent-start
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown source-mismatch" ] || fail "pi-ext record on a claude task must be untrusted, got '$out'"
  out=$(fm_busy_classify tmux w1 pi t1 "$state")
  [ "$out" = "busy pi-ext" ] || fail "pi-ext record on a pi task must classify, got '$out'"
  out=$(fm_busy_classify tmux w1 grok t1 "$state")
  [ "$out" = "unknown source-mismatch" ] || fail "grok trusts no semantic source, got '$out'"
  pass "a record is trusted only by the adapter whose source wrote it"
}

test_converted_adapters_ignore_footer_text() {
  local state out h
  state=$(new_state_dir no-footer)
  local tail='• Working (6s • esc to interrupt)
   ■■■■⬝⬝⬝⬝  esc interrupt
Working...
Ctrl+c:cancel'
  for h in claude opencode pi pi-signed; do
    out=$(fm_busy_classify tmux w1 "$h" t1 "$state" "$tail")
    [ "$out" = "unknown missing" ] || fail "$h must never classify from footer text, got '$out'"
  done
  out=$(fm_busy_classify tmux w1 codex t1 "$state" "$tail")
  [ "$out" = "unknown codex-unverified" ] || fail "codex must never classify from footer text, got '$out'"
  pass "converted adapters never classify busy from rendered footer text"
}

# --- launch-prompt backstop (a launch pinned at fm-spawn, parked on a
# recognized interactive prompt, must classify unknown rather than busy) ------

test_launch_prompt_claude_trust_dialog() {
  local state out
  state=$(new_state_dir launch-prompt-claude)
  "$EV" arm "$state" t1 >/dev/null
  out=$(fm_busy_classify tmux w1 claude t1 "$state" 'Accessing workspace: /tmp/wt-a
Quick safety check: Is this a project you created or one you trust?
Claude Code'"'"'ll be able to read, edit, and execute files here.
> No, exit
  Yes, I trust this folder
Enter to confirm . Esc to cancel')
  [ "$out" = "unknown launch-prompt" ] \
    || fail "a launch pinned at fm-spawn parked on Claude's trust dialog must classify unknown launch-prompt, got '$out'"
  out=$(fm_busy_classify tmux w1 claude t1 "$state" 'Allow external CLAUDE.md file imports?
This project'"'"'s CLAUDE.md imports files outside the current working directory.
> No, disable external imports
  Yes, allow external imports')
  [ "$out" = "unknown launch-prompt" ] \
    || fail "a launch pinned at fm-spawn parked on Claude's external-imports dialog must classify unknown launch-prompt, got '$out'"
  pass "a Claude launch parked on its trust or external-imports dialog classifies unknown launch-prompt"
}

test_launch_prompt_pi_trust_dialog() {
  local state out h
  for h in pi pi-signed omp; do
    state=$(new_state_dir "launch-prompt-$h")
    "$EV" arm "$state" t1 >/dev/null
    out=$(fm_busy_classify tmux w1 "$h" t1 "$state" ' Trust project folder?
 /tmp/fm-pi-trust-check/wt

 This allows pi to load .pi settings and resources, install missing project packages, and execute project extensions.

 > Trust
   Trust parent folder (/tmp/fm-pi-trust-check)
   Trust (this session only)
   Do not trust
   Do not trust (this session only)

 up/down navigate  enter select  escape/ctrl+c cancel')
    [ "$out" = "unknown launch-prompt" ] \
      || fail "a $h launch pinned at fm-spawn parked on the project-trust dialog must classify unknown launch-prompt, got '$out'"
  done
  pass "a Pi-family launch (pi, pi-signed, omp) parked on the project-trust dialog classifies unknown launch-prompt"
}

test_launch_prompt_pi_requires_both_markers() {
  local state out
  state=$(new_state_dir launch-prompt-pi-partial)
  "$EV" arm "$state" t1 >/dev/null
  # "trust" alone, with neither the dialog heading nor its decline option, must
  # not be read as the dialog - it is an ordinary word a worker's own output
  # could easily contain.
  out=$(fm_busy_classify tmux w1 pi t1 "$state" 'I trust this approach and will proceed.')
  [ "$out" = "busy fm-spawn" ] \
    || fail "ordinary prose containing 'trust' must not classify as a parked launch, got '$out'"
  pass "the Pi signature requires both the dialog heading and its decline option, not the bare word trust"
}

test_launch_prompt_gemini_dialogs() {
  local state out
  state=$(new_state_dir launch-prompt-gemini-trust)
  "$EV" arm "$state" t1 >/dev/null
  out=$(fm_busy_classify tmux w1 gemini t1 "$state" 'Do you trust the files in this folder?
● 1. Trust folder (worktree)
  2. Trust parent folder (project)
  3. Don'"'"'t trust')
  [ "$out" = "unknown launch-prompt" ] \
    || fail "a Gemini launch parked on the workspace-trust dialog must classify unknown launch-prompt, got '$out'"

  state=$(new_state_dir launch-prompt-gemini-auth)
  "$EV" arm "$state" t1 >/dev/null
  out=$(fm_busy_classify tmux w1 gemini t1 "$state" 'How would you like to authenticate for this project?
● 2. Use Gemini API Key')
  [ "$out" = "unknown launch-prompt" ] \
    || fail "a Gemini launch parked on the auth-method picker must classify unknown launch-prompt, got '$out'"

  state=$(new_state_dir launch-prompt-gemini-apikey)
  "$EV" arm "$state" t1 >/dev/null
  out=$(fm_busy_classify tmux w1 gemini t1 "$state" 'Enter Gemini API Key
> ')
  [ "$out" = "unknown launch-prompt" ] \
    || fail "a Gemini launch parked on the API-key entry dialog must classify unknown launch-prompt, got '$out'"
  pass "a Gemini launch parked on its trust, auth-picker, or API-key dialog classifies unknown launch-prompt"
}

test_launch_prompt_never_shortens_a_working_launch() {
  local state out
  state=$(new_state_dir launch-prompt-working)
  "$EV" arm "$state" t1 >/dev/null
  # A genuinely working launch (Claude's ordinary busy footer, rendered before
  # its own hook has posted a single event yet) must keep the normal busy
  # bound rather than being shortened by this backstop.
  out=$(fm_busy_classify tmux w1 claude t1 "$state" '• Working (6s • esc to interrupt)')
  [ "$out" = "busy fm-spawn" ] \
    || fail "a genuinely busy launch must not be reclassified, got '$out'"
  pass "the launch-prompt backstop never reclassifies a genuinely working launch"
}

test_launch_prompt_scoped_to_armed_harnesses() {
  local state out
  # opencode ships no trust dialog (fm-busy-lib.sh header), so it has no
  # signature at all: even Claude's own dialog text must not reclassify it.
  state=$(new_state_dir launch-prompt-opencode)
  "$EV" arm "$state" t1 >/dev/null
  out=$(fm_busy_classify tmux w1 opencode t1 "$state" \
    'Quick safety check: Is this a project you created or one you trust?')
  [ "$out" = "busy fm-spawn" ] \
    || fail "opencode has no launch-prompt signature and must stay busy fm-spawn, got '$out'"
  pass "the launch-prompt backstop is scoped to harnesses with a verified signature"
}

test_launch_prompt_never_reclassifies_an_advanced_record() {
  local state gen out
  state=$(new_state_dir launch-prompt-advanced)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source claude-hook --event user-prompt-submit
  out=$(fm_busy_classify tmux w1 claude t1 "$state" \
    'Quick safety check: Is this a project you created or one you trust?')
  [ "$out" = "busy claude-hook" ] \
    || fail "a record that has advanced past fm-spawn must never be reclassified by pane text, got '$out'"
  pass "the launch-prompt backstop only ever touches the untouched fm-spawn seed"
}

test_launch_prompt_requires_a_captured_tail() {
  local state out
  state=$(new_state_dir launch-prompt-no-tail)
  "$EV" arm "$state" t1 >/dev/null
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy fm-spawn" ] \
    || fail "with no captured tail the record's own state must stand, got '$out'"
  pass "the launch-prompt backstop never runs without a captured tail"
}

test_grok_regex_isolated() {
  local state out
  state=$(new_state_dir grok-arm)
  out=$(fm_busy_classify tmux w1 grok t1 "$state" 'thinking hard
Ctrl+c:cancel')
  [ "$out" = "busy grok-regex" ] || fail "grok busy tail must classify 'busy grok-regex', got '$out'"
  out=$(fm_busy_classify tmux w1 grok t1 "$state" 'done.
> ')
  [ "$out" = "idle grok-regex" ] || fail "grok idle tail must classify 'idle grok-regex', got '$out'"
  # Another adapter's footer never makes grok busy either.
  out=$(fm_busy_classify tmux w1 grok t1 "$state" '• Working (6s • esc to interrupt)')
  [ "$out" = "idle grok-regex" ] || fail "a claude footer must not classify grok busy, got '$out'"
  pass "the grok fallback is regex-scoped to grok and classifies only grok tasks"
}

test_agy_regex_positive_idle_and_ambiguous_cases() {
  local state out rule idle_neon idle_flash busy_neon busy_flash scrolled_busy pad i h nbsp
  state=$(new_state_dir agy-arm)
  rule='──────────────────────────────────────────────────────────────────────────────'
  nbsp=$(printf '\302\240')

  # Real captured idle panes (agy 1.5.20 and agy 1.2.0).
  idle_neon=$(printf 'done on branch\n%s\n>\n%s\n? for shortcuts      auto · Gemini 4 Neon · xhigh' "$rule" "$rule")
  idle_flash=$(printf 'reply landed\n%s\n>   \n%s\n? for shortcuts                                                         Gemini 3.8 Flash · low\n\n' "$rule" "$rule")

  # Real captured busy panes (agy 1.5.20 and agy 1.2.0).
  busy_neon=$(printf 'Generating...\n%s\n>\n%s\n… esc to cancel      auto · Gemini 4 Neon · xhigh' "$rule" "$rule")
  busy_flash=$(printf 'Generating...\n└ Tip: press f to see the full diff.\n\nesc to cancel                                                           Gemini 3.8 Flash · low')

  out=$(fm_busy_classify tmux w1 agy t1 "$state" "$idle_neon")
  [ "$out" = "idle agy-regex" ] || fail "agy captured idle pane (Neon) must classify 'idle agy-regex', got '$out'"
  out=$(fm_busy_classify tmux w1 agy t1 "$state" "$idle_flash")
  [ "$out" = "idle agy-regex" ] || fail "agy captured idle pane (Flash, trailing spaces/blanks) must classify 'idle agy-regex', got '$out'"
  out=$(fm_busy_classify tmux w1 agy t1 "$state" "$(printf '%s\n>%s\n%s\n? for shortcuts      auto · Gemini 4 Neon · xhigh' "$rule" "$nbsp" "$rule")")
  [ "$out" = "idle agy-regex" ] || fail "agy idle prompt with NBSP must classify 'idle agy-regex', got '$out'"

  out=$(fm_busy_classify tmux w1 agy t1 "$state" "$busy_neon")
  [ "$out" = "busy agy-regex" ] || fail "agy captured busy pane (Neon) must classify 'busy agy-regex', got '$out'"
  out=$(fm_busy_classify tmux w1 agy t1 "$state" "$busy_flash")
  [ "$out" = "busy agy-regex" ] || fail "agy captured busy pane (Flash) must classify 'busy agy-regex', got '$out'"

  # Conflict: `esc to cancel` in the last 12 non-blank lines must classify busy
  # even if the bottom rows look idle.
  local conflict
  conflict=$(printf '… esc to cancel      auto · Gemini 4 Neon · xhigh\n%s\n>\n%s\n? for shortcuts      auto · Gemini 4 Neon · xhigh' "$rule" "$rule")
  out=$(fm_busy_classify tmux w1 agy t1 "$state" "$conflict")
  [ "$out" = "busy agy-regex" ] || fail "agy tail with esc to cancel in window must classify 'busy agy-regex', got '$out'"
  local same_row_conflict
  same_row_conflict=$(printf '%s\n>\n%s\n? for shortcuts · esc to cancel' "$rule" "$rule")
  out=$(fm_busy_classify tmux w1 agy t1 "$state" "$same_row_conflict")
  [ "$out" = "busy agy-regex" ] || fail "same-row esc to cancel must classify busy, got '$out'"

  # Stale `esc to cancel` scrolled more than 12 non-blank lines above a settled
  # idle composer does not block idle (consistent with the 12-line tail window).
  pad=''
  for i in 1 2 3 4 5 6 7 8 9; do
    pad="${pad}output line ${i}"$'\n'
  done
  scrolled_busy=$(printf '… esc to cancel      auto · Gemini 4 Neon · xhigh\n%s%s\n>\n%s\n? for shortcuts      auto · Gemini 4 Neon · xhigh' "$pad" "$rule" "$rule")
  out=$(fm_busy_classify tmux w1 agy t1 "$state" "$scrolled_busy")
  [ "$out" = "idle agy-regex" ] || fail "esc to cancel scrolled >12 non-blank lines above idle composer must classify idle, got '$out'"

  # Ambiguous cases: text in composer, wrapped/blank composer rows, partial or
  # scrolled tails, short/titled rules, non-> glyphs, trailing shell/output,
  # and empty captures must ALL stay 'unknown agy-regex'.
  local case_label case_tail
  while IFS='|' read -r case_label case_tail; do
    [ -n "$case_label" ] || continue
    out=$(fm_busy_classify tmux w1 agy t1 "$state" "$(printf '%b' "$case_tail")")
    [ "$out" = "unknown agy-regex" ] \
      || fail "ambiguous agy tail ($case_label) must classify 'unknown agy-regex', got '$out'"
  done <<EOF
text in composer|${rule}\\n> fix the bug\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
slash command in composer|${rule}\\n> /quit\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
multiline typed text|${rule}\\n> first line\\nsecond line\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
wrapped text under empty prompt|${rule}\\n>\\nsecond line\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
blank line inside composer|${rule}\\n>\\n\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
blank composer without glyph|${rule}\\n\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
scrolled partial status row only|reply landed\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
missing top rule|reply landed\\n>\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
missing bottom rule|${rule}\\n>\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
missing status row|${rule}\\n>\\n${rule}
short dashes under 8 cols|───────\\n>\\n───────\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
ascii dashes not box rule|--------------------\\n>\\n--------------------\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
titled rule|──────── session ────────\\n>\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
shell dollar glyph|${rule}\\n\$\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
claude chevron glyph|${rule}\\n❯\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh
trailing dead shell below footer|${rule}\\n>\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh\\n\$\\040
trailing output below footer|${rule}\\n>\\n${rule}\\n? for shortcuts      auto · Gemini 4 Neon · xhigh\\nmore output
blank capture|\\040\\040\\040\\n\\040\\040\\040
EOF

  # Capture failure with no pre-captured tail must classify unknown capture-failed.
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify
  fm_backend_capture() { return 1; }
  out=$(fm_busy_classify tmux w1 agy t1 "$state")
  [ "$out" = "unknown capture-failed" ] || fail "agy capture failure must classify 'unknown capture-failed', got '$out'"
  unset -f fm_backend_capture

  # Herdr native idle falls through to agy-regex positive idle; native busy wins.
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify
  fm_backend_busy_state() { printf '%s' "$FAKE_NATIVE"; }
  FAKE_NATIVE=idle
  out=$(fm_busy_classify herdr s:p agy t1 "$state" "$idle_neon")
  [ "$out" = "idle agy-regex" ] || fail "herdr native idle with agy idle pane must classify 'idle agy-regex', got '$out'"
  FAKE_NATIVE=busy
  out=$(fm_busy_classify herdr s:p agy t1 "$state" "$idle_neon")
  [ "$out" = "busy herdr-native" ] || fail "herdr native busy must still outrank agy-regex, got '$out'"
  unset -f fm_backend_busy_state

  # No environment override can alter fm_busy_agy_tail_idle.
  FM_BUSY_AGY_IDLE_REGEX='anything' bash -c '. "$0/bin/fm-busy-lib.sh"; printf "anything\n" | fm_busy_agy_tail_idle' "$ROOT" \
    && fail "an environment override must not change fm_busy_agy_tail_idle" || true

  # Adapter isolation: other harnesses never classify from agy's idle pane.
  for h in claude rovo; do
    out=$(fm_busy_classify tmux w1 "$h" t1 "$state" "$idle_neon")
    [ "$out" != "idle agy-regex" ] && [ "${out%% *}" = unknown ] \
      || fail "$h must never classify idle from agy's idle pane, got '$out'"
  done
  pass "agy classifies positive idle on its empty composer + shortcuts footer and stays unknown on ambiguity"
}

# --- kimi verification gate -----------------------------------------------------

test_codex_unverified_gate() {
  local state gen out
  state=$(new_state_dir codex-gate)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source codex-hook --event user-prompt-submit
  out=$(fm_busy_classify tmux w1 codex t1 "$state")
  [ "$out" = "unknown codex-unverified" ] || fail "unverified codex must classify unknown, got '$out'"
  [ -z "$(fm_busy_sources_for_harness codex)" ] \
    || fail "codex must trust no semantic source until one is verified"
  pass "codex classifies unknown until a semantic source passes its verification gate"
}

test_kimi_unverified_gate() {
  local state gen out
  state=$(new_state_dir kimi-gate)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source kimi-hook --event user-prompt-submit
  out=$(fm_busy_classify tmux w1 kimi t1 "$state")
  [ "$out" = "unknown kimi-unverified" ] || fail "unverified kimi must classify unknown, got '$out'"
  out=$(fm_busy_classify tmux w1 kimi t1 "$state" '🌒 · thinking')
  [ "$out" = "unknown kimi-unverified" ] || fail "kimi must not classify from footer text, got '$out'"
  pass "standalone kimi classifies unknown until the live verification gate opens"
}

test_pi_stream_version_floor_accepts_verified_rejects_unverified() {
  local version
  version=1.2.0
  fm_busy_pi_stream_version_supported "$version" \
    || fail "Pi $version must pass the verified stream gate"
  for version in '' 1.1.9 0.82.0 1.2 1.2.1 1.3.0 1.10.0 2.0.0 1.4.0 1.x.0 1.2.0.1 1.2.0-beta.3 1.2.0+build .1.2.0 1.2.0. 1000000000.0.0 'pi 1.4.0'; do
    fm_busy_pi_stream_version_supported "$version" \
      && fail "Pi '${version:-<empty>}' must not pass the verified stream gate"
  done
  pass "Pi stream gate accepts only the verified release, rejects newer, older, prerelease, and malformed"
}

test_cursor_ignores_rendered_and_native_signals() {
  local state out
  state=$(new_state_dir cursor-gate)
  # Cursor's verdict comes from its own transcript, never from rendered text.
  # With no binding to fold, the honest answer is unknown - and a rendered
  # busy-looking footer must not change that.
  out=$(fm_busy_classify tmux w1 cursor t1 "$state" 'Working')
  [ "$out" = "unknown cursor-transcript" ] \
    || fail "cursor must not classify from its rendered footer, got '$out'"
  out=$(fm_busy_classify tmux w1 cursor t1 "$state" 'ctrl+c to stop')
  [ "$out" = "unknown cursor-transcript" ] \
    || fail "cursor must not classify from the ctrl+c busy token either, got '$out'"
  # Herdr's narrower native streaming state is not cursor's turn lifecycle.
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify
  fm_backend_busy_state() { printf '%s' busy; }
  out=$(fm_busy_classify herdr s:p cursor t1 "$state")
  [ "$out" = "unknown cursor-transcript" ] \
    || fail "cursor must not borrow herdr's native busy verdict, got '$out'"
  unset -f fm_backend_busy_state
  # The fold is a PULL source: nothing is armed, so no stored record is trusted.
  [ -z "$(fm_busy_sources_for_harness cursor)" ] \
    || fail "cursor must trust no stored record source; its fold has no writer"
  pass "cursor classifies only from its transcript fold, never rendered text or native state"
}

# --- endpoint death and native fallbacks ----------------------------------------

test_dead_endpoint_overrides() {
  local state gen out
  state=$(new_state_dir dead)
  gen=$("$EV" arm "$state" t1)
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify_live
  fm_backend_target_exists() { return 1; }
  out=$(fm_busy_classify_live tmux w1 claude t1 "$state")
  [ "$out" = "dead endpoint-gone" ] || fail "gone endpoint must classify dead, got '$out'"
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify_live
  fm_backend_target_exists() { return 0; }
  out=$(fm_busy_classify_live tmux w1 claude t1 "$state")
  [ "$out" = "busy fm-spawn" ] || fail "live endpoint must fall through to the record, got '$out'"
  out=$(fm_busy_classify_live tmux '' claude t1 "$state")
  [ "$out" = "unknown no-target" ] || fail "empty target must classify unknown, got '$out'"
  unset -f fm_backend_target_exists
  pass "endpoint death is the only process-level override and yields dead, never busy"
}

test_herdr_native_busy_only() {
  local state out
  state=$(new_state_dir herdr-native)
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify
  fm_backend_busy_state() { printf '%s' "$FAKE_NATIVE"; }
  FAKE_NATIVE=busy
  out=$(fm_busy_classify herdr s:p claude t1 "$state")
  [ "$out" = "busy herdr-native" ] || fail "native busy with no record must classify busy, got '$out'"
  FAKE_NATIVE=idle
  out=$(fm_busy_classify herdr s:p claude t1 "$state")
  [ "$out" = "unknown missing" ] || fail "native idle must NOT classify idle, got '$out'"
  # A valid record outranks the native verdict.
  local gen
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop
  FAKE_NATIVE=busy
  out=$(fm_busy_classify herdr s:p claude t1 "$state")
  [ "$out" = "idle claude-hook" ] || fail "the adapter record must outrank herdr's native verdict, got '$out'"
  unset -f fm_backend_busy_state
  pass "herdr's native verdict is trusted for busy only, and records outrank it"
}

test_tern_native_busy_only() {
  local state out gen verdict
  state=$(new_state_dir tern-native)
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify
  fm_backend_busy_state() { printf '%s' "$FAKE_NATIVE"; }
  FAKE_NATIVE=busy
  out=$(fm_busy_classify tern 7:9 claude t1 "$state")
  [ "$out" = "busy tern-native" ] || fail "tern native busy with no record must classify busy, got '$out'"
  for verdict in idle blocked unknown; do
    FAKE_NATIVE=$verdict
    out=$(fm_busy_classify tern 7:9 claude t1 "$state")
    [ "$out" = "unknown missing" ] || fail "tern native '$verdict' must NOT classify as a verdict, got '$out'"
  done
  # A valid record outranks the native verdict.
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop
  FAKE_NATIVE=busy
  out=$(fm_busy_classify tern 7:9 claude t1 "$state")
  [ "$out" = "idle claude-hook" ] || fail "the adapter record must outrank tern's native verdict, got '$out'"
  unset -f fm_backend_busy_state
  pass "tern's native verdict is trusted for busy only (source tern-native), and records outrank it"
}

# The record parser runs inside sourcing callers (the watcher, the daemon, the
# crew-state reader), so it must not disturb their shell: no clobbered
# positional parameters and no changed glob setting.
test_record_read_leaves_caller_shell_intact() {
  local state out
  state=$(new_state_dir parser-isolation)
  "$EV" arm "$state" t1 >/dev/null
  out=$(bash -c '
    set -f
    . "$1/bin/fm-busy-lib.sh"
    set -- keepme second
    fm_busy_record_read "$2" t1 >/dev/null
    printf "%s|%s|%s" "$1" "$#" "$-"
  ' _ "$ROOT" "$state")
  case "$out" in
    keepme\|2\|*f*) : ;;
    *) fail "record parsing disturbed the caller's shell: $out" ;;
  esac
  # A glob-shaped field must survive parsing literally rather than expanding.
  printf 'v1 gen=%s seq=1 state=busy source=* event=x ts=1\n' "$(cat "$state/t1.busy-gen")" \
    > "$state/t1.busy-state"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown malformed" ] || fail "a glob-shaped source must be rejected, not expanded, got '$out'"
  pass "record parsing never clobbers the caller's positional parameters, glob setting, or fields"
}

test_boolean_view_never_promotes_unknown() {
  local state gen
  state=$(new_state_dir boolean)
  gen=$("$EV" arm "$state" t1)
  fm_busy_is_busy tmux w1 claude t1 "$state" || fail "busy record must read busy"
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop
  if fm_busy_is_busy tmux w1 claude t1 "$state"; then
    fail "idle record must not read busy"
  fi
  printf 'garbage\n' > "$state/t1.busy-state"
  if fm_busy_is_busy tmux w1 claude t1 "$state"; then
    fail "malformed record must not read busy"
  fi
  pass "the boolean view reports busy only on an exact busy verdict"
}

test_progress_is_generation_bound_and_not_semantic_state() {
  local state gen replacement before
  state=$(new_state_dir native-progress)
  gen=$("$EV" arm "$state" t1)
  before=$(cat "$state/t1.busy-state")
  "$EV" progress "$state" t1 --gen "$gen" || fail "current progress was refused"
  [ -f "$state/t1.progress" ] || fail "progress marker missing"
  [ ! -e "$state/t1.turn-ended" ] || fail "progress emitted a completed turn"
  [ "$(cat "$state/t1.busy-state")" = "$before" ] || fail "progress changed semantic state"
  replacement=$("$EV" arm "$state" t1)
  [ ! -e "$state/t1.progress" ] || fail "arm retained the previous incarnation's progress"
  if "$EV" progress "$state" t1 --gen "$gen" 2>/dev/null; then fail "stale progress was accepted"; fi
  [ ! -e "$state/t1.progress" ] || fail "stale progress wrote a marker"
  "$EV" progress "$state" t1 --gen "$replacement" || fail "replacement progress was refused"
  "$EV" retire "$state" t1 --gen "$replacement" || fail "retire failed"
  [ ! -e "$state/t1.progress" ] || fail "retire retained progress"
  pass "native progress is generation-bound, separately recorded, and cleared on arm and retire"
}

test_turn_ended_notification_is_generation_bound() {
  local state gen
  state=$(new_state_dir turn-ended)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 idle --gen "$gen" --source commandcode-mod --event run-end \
    || fail "current idle event was refused"
  [ ! -e "$state/t1.turn-ended" ] || fail "an idle event without --turn-ended notified"
  "$EV" apply "$state" t1 idle --gen "$gen" --source commandcode-mod --event run-end --turn-ended \
    || fail "current turn-ended event was refused"
  [ -f "$state/t1.turn-ended" ] || fail "turn-ended notification missing"
  rm "$state/t1.turn-ended"
  "$EV" arm "$state" t1 >/dev/null
  if "$EV" apply "$state" t1 idle --gen "$gen" --source commandcode-mod --event run-end --turn-ended 2>/dev/null; then
    fail "stale turn-ended event was accepted"
  fi
  [ ! -e "$state/t1.turn-ended" ] || fail "stale turn-ended event woke the replacement"
  if "$EV" progress "$state" t1 --gen "$gen" --turn-ended 2>/dev/null; then fail "--turn-ended accepted outside apply"; fi
  pass "the turn-ended notification rides the apply generation check"
}

test_model_stream_lifecycle_is_fenced() {
  local state gen next before snapshot
  state=$(new_state_dir model-stream)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source pi-ext --event agent-start
  before=$(cat "$state/t1.busy-state")
  "$EV" stream "$state" t1 open --gen "$gen" --request 1 || fail "current stream open refused"
  snapshot=$(fm_busy_stream_read "$state" t1 pi) || fail "current stream unreadable"
  "$EV" stream "$state" t1 progress --gen "$gen" --request 1 || fail "current progress refused"
  [ "$(fm_busy_stream_read "$state" t1 pi)" != "$snapshot" ] || fail "progress did not advance evidence"
  [ -f "$state/t1.model-progress" ] || fail "model progress anchor missing"
  [ ! -e "$state/t1.progress" ] || fail "model stream changed the default native anchor"
  [ "$(cat "$state/t1.busy-state")" = "$before" ] || fail "stream changed busy state"
  [ ! -e "$state/t1.turn-ended" ] || fail "stream fabricated completion"
  if fm_busy_stream_read "$state" t1 claude >/dev/null; then fail "foreign harness trusted stream"; fi
  "$EV" stream "$state" t1 close --gen "$gen" --request 1 || fail "stream close refused"
  [ ! -e "$state/t1.model-stream" ] || fail "close retained active marker"
  if "$EV" stream "$state" t1 progress --gen "$gen" --request 1 2>/dev/null; then fail "closed progress accepted"; fi
  if "$EV" stream "$state" t1 open --gen "$gen" --request 1 2>/dev/null; then fail "closed request reopened"; fi
  "$EV" stream "$state" t1 open --gen "$gen" --request 2 || fail "retry open refused"
  snapshot=$(fm_busy_stream_read "$state" t1 pi)
  if "$EV" stream "$state" t1 close --gen "$gen" --request 1 2>/dev/null; then fail "old close accepted"; fi
  [ "$(fm_busy_stream_read "$state" t1 pi)" = "$snapshot" ] || fail "old close changed retry"
  "$EV" apply "$state" t1 idle --gen "$gen" --source pi-ext --event agent-settled
  [ ! -e "$state/t1.model-stream" ] || fail "settled record retained stream"
  if "$EV" stream "$state" t1 progress --gen "$gen" --request 2 2>/dev/null; then fail "idle progress accepted"; fi
  next=$("$EV" arm "$state" t1)
  [ ! -e "$state/t1.model-stream-order" ] || fail "replacement retained stream ordering"
  [ ! -e "$state/t1.model-progress" ] || fail "replacement retained model progress"
  if "$EV" stream "$state" t1 open --gen "$gen" --request 3 2>/dev/null; then fail "stale open accepted"; fi
  "$EV" apply "$state" t1 busy --gen "$next" --source pi-ext --event agent-start
  "$EV" stream "$state" t1 open --gen "$next" --request 1
  "$EV" retire "$state" t1 --gen "$next"
  [ ! -e "$state/t1.model-stream" ] && [ ! -e "$state/t1.model-stream-order" ] && [ ! -e "$state/t1.model-progress" ] || fail "retire left stream evidence"
  if "$EV" stream "$state" t1 open --gen "$next" --request 2 2>/dev/null; then fail "unarmed open accepted"; fi
  pass "model streams preserve state and reject stale, closed, superseded, foreign, and retired events"
}

test_model_stream_close_failure_invalidates_observation() {
  local state gen fakebin real_mv
  state=$(new_state_dir model-stream-close-failure)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source pi-ext --event agent-start
  "$EV" stream "$state" t1 open --gen "$gen" --request 1
  fakebin=$(fm_fakebin "$TMP_ROOT/model-stream-close-failure")
  real_mv=$(command -v mv)
  cat > "$fakebin/mv" <<SH
#!/usr/bin/env bash
case "\${!#}" in *.model-stream-order) exit 1 ;; esac
exec "$real_mv" "\$@"
SH
  chmod +x "$fakebin/mv"
  if PATH="$fakebin:$PATH" "$EV" stream "$state" t1 close --gen "$gen" --request 1; then
    fail "faulted close reported success"
  fi
  if fm_busy_stream_read "$state" t1 pi >/dev/null; then fail "failed close left active observation"; fi
  if "$EV" stream "$state" t1 progress --gen "$gen" --request 1; then fail "late progress resurrected failed close"; fi
  if "$EV" stream "$state" t1 open --gen "$gen" --request 1; then fail "failed close admitted duplicate request"; fi
  "$EV" stream "$state" t1 open --gen "$gen" --request 2 || fail "new request after failed close refused"
  pass "failed close invalidates observation before persistence and denies late replay"
}

test_model_stream_close_failure_invalidates_observation
test_model_stream_lifecycle_is_fenced
test_progress_is_generation_bound_and_not_semantic_state
test_turn_ended_notification_is_generation_bound

test_arm_seeds_busy_spawn
test_apply_advances_seq_and_source
test_apply_current_gen_reset
test_apply_if_seq_never_overwrites_a_newer_event
test_apply_unarmed_refused
test_retire_serializes_and_rejects_stale_gen
test_retire_missing_sidecar_is_idempotent
test_stale_lock_broken_under_gnu_stat
test_fresh_orphan_lock_is_broken_on_the_first_retire
test_live_writer_lock_is_waited_for_not_broken
test_leading_zero_stale_setting_waits_for_live_writer
test_lock_that_stays_young_is_refused_within_a_bound
test_stale_gen_event_rejected
test_stale_gen_record_unknown
test_missing_record_unknown_not_idle
test_malformed_record_unknown
test_record_without_sidecar_unknown
test_source_mismatch_cross_adapter
test_converted_adapters_ignore_footer_text
test_launch_prompt_claude_trust_dialog
test_launch_prompt_pi_trust_dialog
test_launch_prompt_pi_requires_both_markers
test_launch_prompt_gemini_dialogs
test_launch_prompt_never_shortens_a_working_launch
test_launch_prompt_scoped_to_armed_harnesses
test_launch_prompt_never_reclassifies_an_advanced_record
test_launch_prompt_requires_a_captured_tail
test_grok_regex_isolated
test_agy_regex_positive_idle_and_ambiguous_cases
test_codex_unverified_gate
test_kimi_unverified_gate
test_pi_stream_version_floor_accepts_verified_rejects_unverified
test_cursor_ignores_rendered_and_native_signals
test_dead_endpoint_overrides
test_herdr_native_busy_only
test_tern_native_busy_only
test_record_read_leaves_caller_shell_intact
test_boolean_view_never_promotes_unknown

echo "all fm-busy-state tests passed"
