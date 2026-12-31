#!/usr/bin/env bash
# tests/fm-watch-meta-index.test.sh - the watcher's per-cycle window->meta
# index (bin/fm-backend.sh fm_backend_meta_index_build / _lookup).
#
# A home with ~75 records made every per-window lookup rescan every meta, so one
# watcher cycle outlasted the liveness grace. The cases pin that an indexed
# lookup returns what a scan returns, falls back to the scan whenever the
# snapshot no longer matches the home (including an earlier meta written in the
# stamp's mtime tick, or with an mtime older than the stamp), and answers a hit
# without reading any other meta, in time linear in the number of records.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-meta-index-tests)

BLOCKER_PID=
cleanup() {
  [ -z "$BLOCKER_PID" ] || kill "$BLOCKER_PID" 2>/dev/null || true
  fm_test_cleanup
}
trap cleanup EXIT

# scan_meta <target> <state>: the unindexed answer, for equivalence checks.
scan_meta() {
  local saved_state=$FM_BACKEND_META_INDEX_STATE out rc
  FM_BACKEND_META_INDEX_STATE=
  out=$(fm_backend_meta_for_window "$1" "$2")
  rc=$?
  FM_BACKEND_META_INDEX_STATE=$saved_state
  printf '%s' "$out"
  return "$rc"
}

test_index_matches_scan() {
  local state="$TMP_ROOT/match/state" target want got
  mkdir -p "$state"
  fm_write_meta "$state/alpha.meta" window=sess:w1:p1 kind=ship
  fm_write_meta "$state/bravo.meta" window=sess:w1:p2 terminal=term-bravo kind=ship
  # Last value wins: a re-recorded window replaces the first one.
  fm_write_meta "$state/charlie.meta" window=sess:old:p9 kind=ship window=sess:w2:p3
  # Two records naming one target: the scan's first meta wins, and so must the index.
  fm_write_meta "$state/delta.meta" window=sess:dup:p4 kind=ship
  fm_write_meta "$state/echo.meta" window=sess:dup:p4 kind=scout
  fm_write_meta "$state/foxtrot.meta" kind=ship
  # A T3 Code record names its thread instead of a terminal.
  fm_write_meta "$state/golf.meta" window=sess:w6:p6 t3_thread_id=thread-golf kind=ship
  fm_write_meta "$state/hotel.meta" window=sess:w7:p7 terminal=term-hotel t3_thread_id=thread-hotel kind=ship
  fm_backend_meta_index_build "$state"
  for target in sess:w1:p1 sess:w1:p2 term-bravo sess:w2:p3 sess:dup:p4 sess:old:p9 thread-golf thread-hotel term-hotel nowhere; do
    want=$(scan_meta "$target" "$state")
    got=$(fm_backend_meta_for_window "$target" "$state")
    [ "$got" = "$want" ] || fail "indexed lookup of $target returned '$got', scan returned '$want'"
  done
  [ "$(fm_backend_meta_for_window sess:dup:p4 "$state")" = "$state/delta.meta" ] \
    || fail "a duplicated target did not resolve to the first meta"
  # window_to_task keeps its own three-way rule (a thread id answers even when
  # terminal= shadows it), so it is compared with its own unindexed scan.
  for target in sess:w1:p1 sess:w1:p2 term-bravo sess:w2:p3 sess:dup:p4 sess:old:p9 thread-golf thread-hotel term-hotel sess:w7:p7 nowhere; do
    got=$(window_to_task "$target" "$state")
    fm_backend_meta_index_clear
    want=$(window_to_task "$target" "$state")
    fm_backend_meta_index_build "$state"
    [ "$got" = "$want" ] || fail "indexed window_to_task of $target returned '$got', scan returned '$want'"
  done
  [ "$(window_to_task thread-hotel "$state")" = hotel ] \
    || fail "window_to_task did not resolve a thread id that terminal= shadows"
  [ "$(window_to_task term-bravo "$state")" = bravo ] \
    || fail "window_to_task did not resolve a terminal target through the index"
  [ "$(window_to_task sess:w2:p3 "$state")" = charlie ] \
    || fail "window_to_task did not resolve a re-recorded window through the index"
  [ "$(window_to_task thread-golf "$state")" = golf ] \
    || fail "window_to_task did not resolve a T3 thread through the index"
  fm_backend_meta_index_lookup sess:old:p9 "$state" \
    && fail "a superseded window value was indexed"
  fm_backend_meta_index_clear
  pass "indexed lookups match the full scan, including last-value and first-meta order"
}

test_index_falls_back_when_home_changes() {
  local state="$TMP_ROOT/change/state" other="$TMP_ROOT/change/other"
  mkdir -p "$state" "$other"
  fm_write_meta "$state/alpha.meta" window=sess:w1:p1
  fm_write_meta "$state/bravo.meta" window=sess:w1:p2
  fm_write_meta "$other/zulu.meta" window=sess:w1:p1
  fm_backend_meta_index_build "$state"

  # Rewritten after the build: the stale entry is rejected and the scan answers.
  fm_write_meta "$state/alpha.meta" window=sess:moved:p7
  fm_backend_meta_for_window sess:w1:p1 "$state" >/dev/null \
    && fail "a target its meta no longer records still resolved"
  [ "$(fm_backend_meta_for_window sess:moved:p7 "$state")" = "$state/alpha.meta" ] \
    || fail "a rewritten meta's new target did not resolve through the scan"

  # Removed after the build.
  rm -f "$state/bravo.meta"
  fm_backend_meta_for_window sess:w1:p2 "$state" >/dev/null \
    && fail "a removed meta still resolved from the index"
  [ "$(window_to_task sess:w1:p2 "$state")" = p2 ] \
    || fail "window_to_task did not fall back to the target-shaped id for a removed meta"

  # Created after the build.
  fm_write_meta "$state/charlie.meta" window=sess:new:p8
  [ "$(window_to_task sess:new:p8 "$state")" = charlie ] \
    || fail "a meta created after the build did not resolve"

  # A lookup against a different state directory never consults this index.
  [ "$(fm_backend_meta_for_window sess:w1:p1 "$other")" = "$other/zulu.meta" ] \
    || fail "a lookup in another state directory used this home's index"

  # An index built over a home with no records answers nothing under set -u.
  mkdir -p "$TMP_ROOT/change/empty"
  fm_backend_meta_index_build "$TMP_ROOT/change/empty"
  fm_backend_meta_index_lookup sess:w1:p1 "$TMP_ROOT/change/empty" \
    && fail "an empty index reported a hit"
  fm_backend_meta_index_clear
  pass "the index falls back to the scan for rewritten, removed, new, and foreign records"
}

# wait_done <pid> <ticks>: 0 when <pid> exits within <ticks> 0.1s ticks.
wait_done() {
  local pid=$1 limit=$2 i=0
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

test_index_hit_reads_no_other_meta() {
  local state="$TMP_ROOT/noscan/state" out="$TMP_ROOT/noscan/out" fifo pid probe want
  mkdir -p "$state"
  fm_write_meta "$state/mike.meta" window=sess:w5:p5
  fm_write_meta "$state/november.meta" window=sess:w8:p8 terminal=term-november
  fm_write_meta "$state/oscar.meta" window=sess:w9:p9 t3_thread_id=thread-oscar
  fm_write_meta "$state/papa.meta" window=sess:w10:p10 terminal=term-papa t3_thread_id=thread-papa
  # A FIFO meta that sorts first blocks any scan that opens it, so a lookup
  # that finishes proves it never walked the other records. It has to exist
  # at build so the index glob knows it; a post-build earlier path is a
  # create and falls back to the scan.
  fifo="$state/0-block.meta"
  mkfifo "$fifo" || fail "could not create the blocking meta"
  touch -t 200001010000 "$fifo"
  fm_backend_meta_index_build "$state"

  ( fm_backend_meta_for_window sess:w5:p5 "$state" > "$out" ) &
  pid=$!
  wait_done "$pid" 50 || { kill "$pid" 2>/dev/null; fail "an indexed hit opened another meta"; }
  [ "$(basename "$(cat "$out")" .meta)" = mike ] || fail "the indexed hit returned '$(cat "$out")'"

  # window_to_task answers a window, a terminal, a thread, and a thread that
  # terminal= shadows from the index without opening the blocking meta.
  for probe in sess:w5:p5:mike term-november:november thread-oscar:oscar thread-papa:papa; do
    want=${probe##*:}
    ( window_to_task "${probe%:*}" "$state" > "$out" ) &
    pid=$!
    wait_done "$pid" 50 || { kill "$pid" 2>/dev/null; fail "an indexed window_to_task of ${probe%:*} opened another meta"; }
    [ "$(cat "$out")" = "$want" ] || fail "indexed window_to_task of ${probe%:*} returned '$(cat "$out")', want $want"
  done

  # Control: the same lookup without the index blocks on that FIFO, so the
  # construction above genuinely distinguishes an index hit from a scan.
  fm_backend_meta_index_clear
  ( window_to_task sess:w5:p5 "$state" > "$out" ) &
  BLOCKER_PID=$!
  wait_done "$BLOCKER_PID" 10 && fail "the unindexed control did not block on the FIFO meta"
  : > "$fifo" &
  wait_done "$BLOCKER_PID" 50 || fail "the unindexed control did not finish once the FIFO opened"
  BLOCKER_PID=
  wait 2>/dev/null || true
  pass "an indexed hit answers without reading any other meta"
}

test_index_yields_to_earlier_changed_meta() {
  local state="$TMP_ROOT/earlier/state" want
  mkdir -p "$state"
  fm_write_meta "$state/bravo.meta" window=sess:w1:p1
  fm_backend_meta_index_build "$state"
  fm_write_meta "$state/alpha.meta" window=sess:w1:p1
  want=$(scan_meta sess:w1:p1 "$state")
  [ "$(fm_backend_meta_for_window sess:w1:p1 "$state")" = "$want" ] \
    || fail "a new earlier meta did not win over the cached hit"
  [ "$(window_to_task sess:w1:p1 "$state")" = alpha ] \
    || fail "window_to_task kept the cached later meta"
  fm_backend_meta_index_clear
  pass "an earlier meta created after the build wins over the cached hit"
}

# Filesystems with 1-second (or otherwise coarse) mtime resolution make a meta
# written in the stamp's tick compare equal, not newer, so `[ file -nt stamp ]`
# cannot see it. Force that tick with touch -r so the case does not depend on
# the clock.
test_index_yields_to_same_tick_earlier_meta() {
  local state="$TMP_ROOT/sametick/state" want stamp
  mkdir -p "$state"
  fm_write_meta "$state/bravo.meta" window=sess:w1:p1
  fm_backend_meta_index_build "$state"
  # shellcheck disable=SC2153 # stamp is set by fm_backend_meta_index_build.
  stamp=$FM_BACKEND_META_INDEX_STAMP
  [ -n "$stamp" ] && [ -e "$stamp" ] || fail "the build did not leave a stamp"
  fm_write_meta "$state/alpha.meta" window=sess:w1:p1
  touch -r "$stamp" "$state/alpha.meta" \
    || fail "could not force the new meta into the stamp's mtime tick"
  want=$(scan_meta sess:w1:p1 "$state")
  [ "$(fm_backend_meta_for_window sess:w1:p1 "$state")" = "$want" ] \
    || fail "a same-tick earlier meta did not win over the cached hit"
  [ "$(window_to_task sess:w1:p1 "$state")" = alpha ] \
    || fail "window_to_task kept the cached later meta after a same-tick create"
  fm_backend_meta_index_clear
  pass "an earlier meta written in the stamp's mtime tick wins over the cached hit"
}

# A coarser state-dir mtime can round a new meta down so the stamp looks newer.
# Lookup decides creates by path (not in the build glob), not by -nt.
test_index_yields_to_rounded_down_earlier_meta() {
  local state="$TMP_ROOT/rounded/state" want stamp
  mkdir -p "$state"
  fm_write_meta "$state/bravo.meta" window=sess:w1:p1
  fm_backend_meta_index_build "$state"
  # shellcheck disable=SC2153 # stamp is set by fm_backend_meta_index_build.
  stamp=$FM_BACKEND_META_INDEX_STAMP
  [ -n "$stamp" ] && [ -e "$stamp" ] || fail "the build did not leave a stamp"
  fm_write_meta "$state/alpha.meta" window=sess:w1:p1
  touch -t 200001010000 "$state/alpha.meta" \
    || fail "could not force the new meta older than the stamp"
  [ "$stamp" -nt "$state/alpha.meta" ] \
    || fail "the fixture did not make the stamp newer than the rounded-down meta"
  want=$(scan_meta sess:w1:p1 "$state")
  [ "$(fm_backend_meta_for_window sess:w1:p1 "$state")" = "$want" ] \
    || fail "a rounded-down earlier meta did not win over the cached hit"
  [ "$(window_to_task sess:w1:p1 "$state")" = alpha ] \
    || fail "window_to_task kept the cached later meta after a rounded-down create"
  fm_backend_meta_index_clear
  pass "an earlier meta older than the stamp wins over the cached hit"
}

# A removed record stays in the build's path list, so the create check has to
# pass over it rather than read every later path as new and rescan.
test_index_hit_survives_an_earlier_removal() {
  local state="$TMP_ROOT/removed/state"
  mkdir -p "$state"
  fm_write_meta "$state/alpha.meta" window=sess:w1:p1
  fm_write_meta "$state/bravo.meta" window=sess:w1:p2
  fm_write_meta "$state/charlie.meta" window=sess:w1:p3
  fm_backend_meta_index_build "$state"
  rm -f "$state/alpha.meta"
  fm_backend_meta_index_lookup sess:w1:p3 "$state" \
    || fail "removing an earlier meta dropped the cached hit for a later one"
  [ "$FM_BACKEND_META_INDEX_HIT" = "$state/charlie.meta" ] \
    || fail "the cached hit after a removal was '$FM_BACKEND_META_INDEX_HIT'"
  fm_backend_meta_index_clear
  pass "removing an earlier meta keeps later cached hits"
}

# timed <command...>: runs it in this shell, so an index it builds survives, and
# sets ELAPSED_MS to its wall time.
timed() {
  local TIMEFORMAT=%3R status=0 seconds
  { time "$@" >/dev/null 2>&1 || status=$?; } 2> "$TMP_ROOT/elapsed"
  seconds=$(cat "$TMP_ROOT/elapsed")
  seconds=${seconds/[.,]/}
  ELAPSED_MS=$((10#$seconds))
  return "$status"
}

# Issue 8963: each earlier path was searched for from the start of the build's
# path list, so one cached lookup grew with the square of the record count.
# The build reads every record once, so it is the linear yardstick on the same
# machine under the same load: the quadratic search cost over 30 builds, one pass under one.
test_index_lookup_stays_linear_in_records() {
  local state="$TMP_ROOT/linear/state" i build lookup
  mkdir -p "$state"
  for ((i = 1000; i < 2000; i++)); do
    printf 'window=sess:w:p%s\n' "$i" > "$state/t$i.meta"
  done
  timed fm_backend_meta_index_build "$state" || fail "the build failed"
  build=$ELAPSED_MS
  timed fm_backend_meta_index_lookup sess:w:p1999 "$state" \
    || fail "the last record was not a cached hit"
  lookup=$ELAPSED_MS
  [ "$lookup" -le "$((build * 5))" ] \
    || fail "one cached lookup took ${lookup}ms against a ${build}ms build of 1000 records"
  fm_backend_meta_index_clear
  pass "a cached lookup costs a linear pass over the records"
}

# A wake-and-rearm cycle builds the index, so the watcher's exit must drop the
# stamp it created next to the metas (and must not leave one in TMPDIR).
test_watcher_exit_removes_index_stamp() {
  local dir pid left
  dir=$(make_case stamp-cleanup)
  mkdir -p "$dir/tmp"
  fm_write_meta "$dir/state/alpha.meta" window=sess:w1:p1 kind=ship
  append_wake "$dir/state" check stamp 'check: wake before the cycle ends' \
    || fail "could not append the wake"
  PATH="$dir/fakebin:$PATH" TMPDIR="$dir/tmp" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$dir/watch.out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 150 || true
  left=$(find "$dir/tmp" "$dir/state" \( -name 'fm-meta-index.*' -o -name '.fm-meta-index.*' \) 2>/dev/null)
  [ -z "$left" ] || fail "the watcher left its index stamp behind: $left"
  pass "a watcher exit leaves no index stamp"
}

test_index_matches_scan
test_index_yields_to_earlier_changed_meta
test_index_yields_to_same_tick_earlier_meta
test_index_yields_to_rounded_down_earlier_meta
test_index_falls_back_when_home_changes
test_index_hit_survives_an_earlier_removal
test_index_lookup_stays_linear_in_records
test_index_hit_reads_no_other_meta
test_watcher_exit_removes_index_stamp
