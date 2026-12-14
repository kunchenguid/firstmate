#!/usr/bin/env bash
# tests/fm-afk-stow.test.sh - the opt-in end-of-away stow guard
# (bin/fm-afk-stow.sh): when an away window counts as idle, the once-per-window
# claim, the recorded outcome, and the pruning of a finished window's marker.
# The host hand-off is covered in tests/fm-supervision-host.test.sh and the
# return brief's line in tests/fm-afk-return.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

STOW="$ROOT/bin/fm-afk-stow.sh"
CONTRACT="$ROOT/bin/fm-afk-contract.sh"
TMP_ROOT=$(fm_test_tmproot fm-afk-stow)

make_home() {  # <name> [away|quiet|none] [flag: on|off] -> prints the home dir
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  [ "${3:-on}" = off ] || : > "$home/config/afk-stow"
  case "${2:-away}" in
    away) FM_HOME="$home" "$CONTRACT" enter --words 'watch the fleet' >/dev/null 2>&1 || fail "fixture: no away record" ;;
    quiet) FM_HOME="$home" FM_AFK_MODE=quiet "$CONTRACT" enter --words 'quiet' >/dev/null 2>&1 || fail "fixture: no quiet record" ;;
  esac
  printf '%s\n' "$home"
}

stow() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" "$STOW" "$@" 2>&1
}

tasks() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" "$@" >/dev/null || fail "tasks-axi $* failed"
}

test_idle_away_window_is_due() {
  local home out
  home=$(make_home idle)
  out=$(stow "$home" due) || fail "an idle away window with the flag must be due: $out"
  assert_equals "" "$out" "a due window prints nothing"
  pass "stow: an idle away window with the flag is due"
}

test_refuses_without_flag_or_away_record() {
  local home out
  home=$(make_home noflag away off)
  out=$(stow "$home" due) && fail "a home without config/afk-stow must never be due"
  assert_contains "$out" "not due: config/afk-stow is absent" "the missing flag must be named"
  home=$(make_home norecord none)
  out=$(stow "$home" due) && fail "a home with no away record must never be due"
  assert_contains "$out" "not due: no away record" "the missing record must be named"
  home=$(make_home quiet quiet)
  out=$(stow "$home" due) && fail "a quiet record is a present captain and must never be due"
  assert_contains "$out" "not due: no away record" "quiet mode must read as no away record"
  pass "stow: no flag, no record, and quiet mode are never due"
}

test_live_worker_wake_row_and_queued_work_defer() {
  local home out
  home=$(make_home live)
  printf 'kind=ship\n' > "$home/state/demo.meta"
  out=$(stow "$home" due) && fail "a live worker must defer the stow"
  assert_contains "$out" "a worker is live" "the live worker must be named"
  rm -f "$home/state/demo.meta"
  printf 'kind=secondmate\n' > "$home/state/mate.meta"
  stow "$home" due >/dev/null || fail "a persistent secondmate is not a live worker"
  printf '1\t1\tsignal\tdemo\tx\n' > "$home/state/.wake-queue"
  out=$(stow "$home" due) && fail "a queued wake must defer the stow"
  assert_contains "$out" "the wake queue holds a row" "the wake row must be named"
  : > "$home/state/.wake-queue"
  stow "$home" due >/dev/null || fail "an empty wake queue must not defer the stow"
  tasks "$home" add job "Queued job" --repo demo
  out=$(stow "$home" due) && fail "dispatchable queued work must defer the stow"
  assert_contains "$out" "queued work is dispatchable" "queued work must be named"
  tasks "$home" hold job --kind captain --reason "the captain's call"
  stow "$home" due >/dev/null || fail "a task held for the captain is not dispatchable"
  pass "stow: a live worker, a wake row, and dispatchable queued work defer it; secondmates and held work do not"
}

test_manual_backlog_is_never_idle() {
  local home out
  home=$(make_home manual)
  printf 'manual\n' > "$home/config/backlog-backend"
  out=$(stow "$home" due) && fail "a manual backlog cannot prove idle"
  assert_contains "$out" "the backlog is manual" "the manual backend must be named"
  pass "stow: a manual backlog is never idle"
}

test_claim_wins_once_per_window_and_keeps_the_outcome() {
  local home out epoch
  home=$(make_home claim)
  epoch=$(FM_HOME="$home" "$CONTRACT" field entered_epoch)
  out=$(stow "$home" record "too early") && fail "record without a claim must refuse"
  stow "$home" claim >/dev/null || fail "the first claim must win"
  assert_present "$home/state/.afk-stow-$epoch" "the claim must leave the window's marker"
  out=$(stow "$home" claim) && fail "a second claim in one window must lose"
  assert_contains "$out" "this window already stowed" "the repeat must be named"
  out=$(stow "$home" due) && fail "a claimed window is no longer due"
  # A replaced mandate keeps the window's entry time, so it keeps the claim.
  FM_HOME="$home" "$CONTRACT" enter --words 'new words' >/dev/null 2>&1 || fail "fixture: mandate replacement failed"
  stow "$home" claim >/dev/null && fail "a replaced mandate must not earn a second stow"
  stow "$home" record "filed two open records" || fail "record must succeed after a claim"
  assert_equals "filed two open records" "$(stow "$home" outcome "$epoch")" "the outcome must read back"
  assert_equals "" "$(stow "$home" outcome 1)" "an unknown window has no outcome"
  pass "stow: one claim per window, replaced mandates included, and the outcome reads back"
}

test_new_window_prunes_the_old_marker() {
  local home epoch
  home=$(make_home prune)
  epoch=$(FM_HOME="$home" "$CONTRACT" field entered_epoch)
  stow "$home" claim >/dev/null || fail "the first window's claim failed"
  FM_HOME="$home" "$CONTRACT" archive >/dev/null || fail "fixture: archive failed"
  sleep 1
  FM_HOME="$home" "$CONTRACT" enter --words 'second window' >/dev/null 2>&1 || fail "fixture: second entry failed"
  stow "$home" claim >/dev/null || fail "the second window must earn its own stow"
  assert_absent "$home/state/.afk-stow-$epoch" "the finished window's marker must be pruned"
  pass "stow: a new window gets its own claim and prunes the old marker"
}

fm_test_run \
  test_idle_away_window_is_due \
  test_refuses_without_flag_or_away_record \
  test_live_worker_wake_row_and_queued_work_defer \
  test_manual_backlog_is_never_idle \
  test_claim_wins_once_per_window_and_keeps_the_outcome \
  test_new_window_prunes_the_old_marker
