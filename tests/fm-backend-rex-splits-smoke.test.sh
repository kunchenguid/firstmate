#!/usr/bin/env bash
# Live split lifecycle on a private server, with ordinary shells only.
# FM_REX_STRESS_ROUNDS=10 repeats the concurrent open/close waves.
set -u
fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }
# shellcheck source=tests/rex-test-safety.sh
. "$(dirname "${BASH_SOURCE[0]}")/rex-test-safety.sh"
trap rex_test_cleanup EXIT
rex_test_prepare || { rc=$?; [ "$rc" = 1 ] && exit 0; exit "$rc"; }
PAIR=$(rex_test_new_session splits) || fail "creating the launcher session"
read -r REX_SESSION REX_BLOCK <<<"$PAIR"
export TERM_PROGRAM=rex REX_SESSION REX_BLOCK
mkdir -p "$FM_HOME/config" "$REX_TEST_WORK/task dir"
printf 'splits\n' >"$FM_HOME/config/rex-layout"
view() { fm_backend_rex_session_view "$REX_SESSION"; }
WID=$(view | jq -er .active_window_id) || fail "reading launcher window"
PREFIX="fm-$(fm_backend_rex_home_label)-"
spawn() { fm_backend_rex_create_task "fm-test-$1" "$REX_TEST_WORK/task dir"; }
target() { fm_backend_rex_target "$REX_SESSION" "$1"; }

# Check the actual layout, not just the block count. With eight workers all
# panes must be the same height. The launcher must never lose focus or shrink
# to less than the left half; after cleanup it occupies the full window.
check_layout() {
  view | jq -e --arg w "$WID" --arg b "$REX_BLOCK" --arg p "$PREFIX" --argjson n "$1" '
    .active_window_id == $w and (.windows | length) == 1 and
    (.windows[0] | .focused_block_id == $b and (.layers | length) == 1 and
      (.layers[0] |
        (.blocks | length) == $n+1 and
        ([.blocks[] | select(.label | startswith($p)) | .label] | unique | length) == $n and
        ([.layout | .. | objects | select(.block_id)] |
          length == $n+1 and
          any(.[]; .block_id == $b and .rect == [0,0,(if $n == 0 then 1 else 0.5 end),1]) and
          all(.[] | select(.block_id != $b); .rect[0] == 0.5 and .rect[2] == 0.5 and
            .rect[3] > 0 and ($n != 8 or .rect[3] == 0.125)))))' >/dev/null || {
    view >&2
    fail "unexpected layout or focus with $1 workers"
  }
}

first=$(spawn alpha) || fail "first split"
read -r sid wid worker <<<"$first"
[ "$sid $wid" = "$REX_SESSION $WID" ] && [ "$worker" != "$REX_BLOCK" ] || fail "wrong split ids"
check_layout 1
spawn alpha >/dev/null 2>&1 && fail "duplicate split accepted"
t=$(target "$worker")
ready() { [ "$(fm_backend_rex_agent_state "$t")" = dead ]; }
rex_test_wait_for 50 ready || fail "worker shell never ready"
[ "$(fm_backend_rex_current_path "$t")" = "$REX_TEST_WORK/task dir" ] || fail "wrong worker cwd"
fm_backend_rex_send_text_line "$t" "printf 'split-%s\\n' ok" || fail "send to split"
echoed() { fm_backend_rex_capture "$t" 20 | grep -qx split-ok; }
rex_test_wait_for 50 echoed || fail "split output missing"
fm_backend_rex_capture "$(target "$REX_BLOCK")" 20 | grep -qx split-ok && fail "input leaked into launcher"
rex_test_wait_for 50 ready || fail "worker shell did not return"
replacement=$(fm_backend_rex_create_task_in_session "$sid" fm-test-alpha "$REX_TEST_WORK") || fail "reclaim"
read -r sid wid fresh <<<"$replacement"
[ "$sid $wid" = "$REX_SESSION $WID" ] && [ "$fresh" != "$worker" ] || fail "reclaim reused old block"
fm_backend_rex_kill "$t" || fail "idempotent close of replaced block"
check_layout 1
REX_BLOCK=block:00000000-0000-7000-8000-000000000000 \
  fm_backend_rex_create_task_in_session "$sid" fm-test-alpha "$REX_TEST_WORK" \
  >/dev/null 2>"$REX_TEST_WORK/gone.err" && fail "reclaim accepted a launcher pane that is gone"
grep -q 'cannot locate a tiled Rex launcher' "$REX_TEST_WORK/gone.err" || fail "expected the launcher refusal"
[ "$(fm_backend_rex_block_presence "$(target "$fresh")")" = present ] || fail "a refused reclaim closed the worker pane"
check_layout 1
fm_backend_rex_kill "$(target "$fresh")" || fail "closing replacement"
check_layout 0
pass "real rex: scoped input, cwd, duplicate refusal, reclaim, gone-launcher refusal and idempotent close"

wave() { # Positive numbers open workers, negative numbers close them.
  local op i pid block file pids=() failed=0
  for op in "$@"; do
    i=${op#-}
    file="$REX_TEST_WORK/worker-$i"
    if [ "$op" = "$i" ]; then
      spawn "$i" >"$file" &
    else
      read -r _ _ block <"$file"
      fm_backend_rex_kill "$(target "$block")" &
    fi
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  [ "$failed" = 0 ] || fail "concurrent wave failed: $*"
}

rounds=${FM_REX_STRESS_ROUNDS:-1}
case "$rounds" in *[!0-9]*|0*) fail "expected a positive round count" ;; esac
for ((round=1; round<=rounds; round++)); do
  wave 1 2 3 4 5 6 7 8
  check_layout 8
  wave -2 -4 -6 -8
  check_layout 4
  wave 2 -3 4 -5 6 -7 8
  check_layout 5
  # Verify the exact surviving targets, not just the number of panes.
  live=$(fm_backend_rex_list_live)
  for i in 1 2 4 6 8; do
    read -r sid wid worker <"$REX_TEST_WORK/worker-$i"
    [ "$sid $wid" = "$REX_SESSION $WID" ] || fail "worker $i in wrong window"
    grep -Fxq "$(target "$worker")"$'\t'"fm-test-$i" <<<"$live" || fail "worker $i misrouted"
  done
  wave -1 -6 -8 -2 -4
  check_layout 0
  pass "real rex: round $round, concurrent opens, out-of-order closes, refill and full cleanup"
done

# Focus a non-worker pane beside the launcher. Even simultaneous requests
# for the same label must produce one new pane, leaving that neighbor alone.
other=$(fm_backend_rex_cli split -s "$REX_SESSION" -b "$REX_BLOCK" --label neighbor --json |
  jq -er '.block_ids[0]') || fail "creating a neighbor"
neighbor() {
  view | jq -ec --arg b "$other" '.windows[0] | select(.focused_block_id == $b)
    | .layers[0].layout | .. | objects | select(.block_id == $b) | .rect'
}
before=$(neighbor) || fail "neighbor did not get focus"
spawn race >"$REX_TEST_WORK/a" 2>"$REX_TEST_WORK/a.err" &
pid_a=$!
spawn race >"$REX_TEST_WORK/b" 2>"$REX_TEST_WORK/b.err" &
pid_b=$!
won=0
for pid in "$pid_a" "$pid_b"; do
  if wait "$pid"; then won=$((won + 1)); fi
done
[ "$won" = 1 ] || fail "expected exactly one successful launch"
grep -q 'already exists' "$REX_TEST_WORK/"[ab].err || fail "expected duplicate refusal"
read -r _ _ worker <<<"$(cat "$REX_TEST_WORK/a" "$REX_TEST_WORK/b")"
[ "$(neighbor)" = "$before" ] || fail "spawn moved or focused away from a foreign pane"
fm_backend_rex_kill "$(target "$worker")" || fail "closing race winner"
[ "$(neighbor)" = "$before" ] || fail "close disturbed a foreign pane"
fm_backend_rex_cli block close -s "$REX_SESSION" "$other" >/dev/null || fail "closing neighbor"
check_layout 0
pass "real rex: simultaneous duplicates, unrelated pane geometry and focus preserved"

# The captain may split the launcher or a worker while a worker is open. The
# next worker must still halve the open worker, and nothing else may move.
rect() {
  view | jq -ec --arg b "$1" '.windows[0].layers[0].layout | .. | objects | select(.block_id == $b) | .rect'
}
joins_column() {  # <launcher|worker> <right|below>
  local anchor first second captain first_rect launcher_rect captain_rect
  read -r _ _ first <<<"$(spawn first)"
  [ -n "$first" ] || fail "opening the first worker"
  anchor=$REX_BLOCK
  [ "$1" = launcher ] || anchor=$first
  captain=$(fm_backend_rex_cli split -s "$REX_SESSION" -b "$anchor" --split="$2" --label captain --json |
    jq -er '.block_ids[0]') || fail "splitting the $1 $2"
  first_rect=$(rect "$first") || fail "reading the first worker after splitting the $1 $2"
  launcher_rect=$(rect "$REX_BLOCK") || fail "reading the launcher after splitting the $1 $2"
  captain_rect=$(rect "$captain") || fail "reading the captain pane after splitting the $1 $2"
  read -r _ _ second <<<"$(spawn second)"
  [ -n "$second" ] || fail "opening the second worker after splitting the $1 $2"
  jq -en --argjson was "$first_rect" --argjson top "$(rect "$first")" --argjson new "$(rect "$second")" '
    ($was[3] / 2) as $half
    | $top == [$was[0], $was[1], $was[2], $half] and $new == [$was[0], $was[1] + $half, $was[2], $half]' >/dev/null || {
    view >&2
    fail "after splitting the $1 $2, the next worker left the worker column"
  }
  [ "$(rect "$REX_BLOCK") $(rect "$captain")" = "$launcher_rect $captain_rect" ] ||
    fail "after splitting the $1 $2, the next worker moved a captain pane"
  [ "$(view | jq -r '.windows[0].focused_block_id')" = "$captain" ] ||
    fail "after splitting the $1 $2, the next worker took focus"
  fm_backend_rex_kill "$(target "$second")" || fail "closing the second worker"
  fm_backend_rex_kill "$(target "$first")" || fail "closing the first worker"
  fm_backend_rex_cli block close -s "$REX_SESSION" "$captain" >/dev/null || fail "closing the captain pane"
  check_layout 0
}
joins_column worker right
joins_column launcher below
joins_column launcher right
pass "real rex: workers keep one column after the captain splits the launcher or a worker"
rex_test_assert_isolated
