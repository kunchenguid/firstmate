#!/usr/bin/env bash
# tests/fm-send-captain-hold.test.sh - in a home with config/held-steer-refusal,
# fm-send refuses a text steer to a task whose backlog item is held for the
# captain; a home without that flag sends as if there were no hold.
#
# Drives the real fm-send and fm-captain-hold executables over a scratch home
# with a real tasks-axi backlog and a stubbed tmux, and pins:
#   1. A held task refuses a text steer: nonzero exit, nothing recorded or
#      typed, and the message names the task, the reason's first line, and the
#      release command.
#   2. A hold whose --until date has passed still refuses.
#   3. --key lifecycle sends to a held task still go through.
#   4. Once the owner releases the hold, the steer is delivered.
#   5. A --resolve-key send that answers the target's own hold is delivered;
#      one that answers some other task's hold does not lift the target's.
#   6. The supervision branch cannot self-answer the target's own hold with
#      --resolve-key, even under the away-posture record.
#   7. A window target that resolves to a held task's meta is refused.
#   8. A backlog that exists but cannot be read refuses.
#   9. An unheld task, and a home with no backlog or data directory, steer as before.
#  10. Without the flag, every hold state, target form, and actor is delivered.
# Cases 1-9 run with the flag set.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

SEND="$ROOT/bin/fm-send.sh"
HOLD="$ROOT/bin/fm-captain-hold.sh"
TMP_ROOT=$(fm_test_tmproot fm-send-captain-hold)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

make_case() { # <name> [with-backlog: 1|0] [with-flag: 1|0] -> echoes case dir
  local dir="$TMP_ROOT/$1" fb
  fb="$dir/fakebin"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" "$fb"
  [ "${3:-1}" != 1 ] || : >"$dir/home/config/held-steer-refusal"
  if [ "${2:-1}" = 1 ]; then
    fm_test_tasks_toml "$dir/home/.tasks.toml"
    printf '## In flight\n\n## Queued\n\n## Done\n' >"$dir/home/data/backlog.md"
  fi
  cat >"$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  send-keys) printf '%s\n' "$*" >>"$FM_SEND_LOG" ;;
  display-message) for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done; printf 'fakepane\n' ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n' ;;
  list-windows) printf 'fm-t1\nwin\n' ;;
esac
exit 0
SH
  printf '#!/usr/bin/env bash\nexit 0\n' >"$fb/sleep"
  chmod +x "$fb/tmux" "$fb/sleep"
  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=claude"
  : >"$dir/send.log"
  printf '%s\n' "$dir"
}

in_home() { # <case-dir> <command...>
  local dir=$1
  shift
  env PATH="$dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$dir/home" FM_HOME="$dir/home" \
    FM_SEND_LOG="$dir/send.log" FM_SEND_SETTLE=0 "$@"
}

add_task() { # <case-dir> <id>
  (cd "$1/home" && tasks-axi add "$2" "task $2" --start >/dev/null) || fail "could not add task $2"
}

hold_task() { # <case-dir> <id> <reason> [hold args...]
  local dir=$1 id=$2 reason=$3
  shift 3
  in_home "$dir" "$HOLD" hold "$id" --reason "$reason" "$@" >/dev/null 2>&1 || fail "could not hold $id"
}

write_away_record() { # <case-dir>
  printf '%s\n' 'version: 1' 'entered: 2026-09-20T01:00:00Z' 'entered_epoch: 1789600000' \
    'expected_return: 2026-09-20T09:00:00Z' 'reach_channels: none' \
    'reach_announced: No phone channel is configured; anything that needs you waits for your return.' \
    'spend_max_concurrent_workers: 3' 'merge_grants:' 'confirmed: 2026-09-20T01:00:05Z' \
    'confirmed_epoch: 1789600005' 'words: |-' '  away' 'clauses:' 'refused:' >"$1/home/state/.afk-contract"
}

send() { # <case-dir> <send args...>; stderr to <case-dir>/send.err
  local dir=$1
  shift
  in_home "$dir" "$SEND" "$@" >/dev/null 2>"$dir/send.err"
}

test_held_task_refuses_steer() {
  local dir rc err
  dir=$(make_case held)
  add_task "$dir" t1
  hold_task "$dir" t1 $'Resume only on his word\nsecond line'
  send "$dir" t1 "resume the work"
  rc=$?
  [ "$rc" -ne 0 ] || fail "a steer to a captain-held task should be refused"
  err=$(cat "$dir/send.err")
  assert_contains "$err" "t1" "the refusal should name the task"
  assert_contains "$err" "held for the captain" "the refusal should say the task is held"
  assert_contains "$err" "Resume only on his word" "the refusal should carry the reason's first line"
  case "$err" in *"second line"*) fail "the refusal should carry only the first reason line: $err" ;; esac
  assert_contains "$err" "fm-captain-hold.sh answer t1" "the refusal should name the release command"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a refused steer still wrote an inbox record"
  [ ! -s "$dir/send.log" ] || fail "a refused steer still rang the terminal"
  pass "fm-send captain hold: a held task refuses a text steer and says how to release it"
}

test_relocated_data_dir_reason_in_refusal() {
  local dir err
  dir=$(make_case reloc)
  mkdir -p "$dir/reloc"
  printf '## In flight\n\n## Queued\n\n## Done\n' >"$dir/reloc/backlog.md"
  export FM_DATA_OVERRIDE="$dir/reloc"
  in_home "$dir" "$ROOT/bin/fm-tasks-axi.sh" add t1 "task t1" >/dev/null 2>&1 || { unset FM_DATA_OVERRIDE; fail "could not add t1 in the relocated data dir"; }
  hold_task "$dir" t1 "Relocated reason"
  send "$dir" t1 "resume the work" && { unset FM_DATA_OVERRIDE; fail "a held task in a relocated data dir accepted a steer"; }
  unset FM_DATA_OVERRIDE
  err=$(cat "$dir/send.err")
  assert_contains "$err" "Relocated reason" "the refusal should carry the hold reason from the relocated data dir"
  pass "fm-send captain hold: a relocated data dir's hold reason appears in the refusal"
}

test_expired_hold_still_refuses() {
  local dir rc
  dir=$(make_case expired)
  add_task "$dir" t1
  hold_task "$dir" t1 "Resume only on his word" --until 2020-01-01
  send "$dir" t1 "resume the work"
  rc=$?
  [ "$rc" -ne 0 ] || fail "a hold past its --until date should still refuse"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "an expired-date hold still let the steer record"
  pass "fm-send captain hold: a hold past its --until date still refuses"
}

test_key_send_passes_while_held() {
  local dir
  dir=$(make_case key)
  add_task "$dir" t1
  hold_task "$dir" t1 "Resume only on his word"
  send "$dir" t1 --key Escape || fail "a --key send to a held task should still succeed: $(cat "$dir/send.err")"
  [ -s "$dir/send.log" ] || fail "the --key send never reached the terminal"
  pass "fm-send captain hold: --key lifecycle sends to a held task still go through"
}

test_release_lets_steer_through() {
  local dir words
  dir=$(make_case release)
  add_task "$dir" t1
  hold_task "$dir" t1 "Resume only on his word"
  send "$dir" t1 "resume the work" && fail "the held task accepted a steer"
  words="$dir/owner-words.txt"
  printf 'Resume it.\n' >"$words"
  in_home "$dir" "$HOLD" answer t1 --decision-file "$words" --release >/dev/null 2>&1 ||
    fail "the owner's release failed"
  send "$dir" t1 "resume the work" || fail "a released task should accept a steer: $(cat "$dir/send.err")"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "the released steer was not recorded"
  pass "fm-send captain hold: the owner's release lets steering work as before"
}

test_resolve_key_answering_own_hold_passes() {
  local dir other
  dir=$(make_case resolve-own)
  add_task "$dir" t1
  hold_task "$dir" t1 "Pick a design"
  send "$dir" t1 --resolve-key t1 "use design B" ||
    fail "a --resolve-key answer to the target's own hold should be delivered: $(cat "$dir/send.err")"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "the answer was not recorded"

  dir=$(make_case resolve-other)
  add_task "$dir" t1
  add_task "$dir" t2
  hold_task "$dir" t1 "Resume only on his word"
  hold_task "$dir" t2 "Pick a design"
  other=$(send "$dir" t1 --resolve-key t2 "use design B" 2>&1; echo "rc=$?")
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "answering another task's hold lifted t1's hold: $other"
  pass "fm-send captain hold: only an answer to the target's own hold is exempt"
}

test_branch_cannot_self_release_with_resolve_key() {
  local dir rc
  dir=$(make_case branch-resolve)
  add_task "$dir" t1
  hold_task "$dir" t1 "Resume only on his word"
  write_away_record "$dir"
  in_home "$dir" env FM_SUPERVISION_ACTOR=branch "$SEND" t1 --resolve-key t1 "resume" >/dev/null 2>"$dir/send.err"
  rc=$?
  assert_contains "$(cat "$dir/send.err")" "away-posture record" "the away posture should pass the lease gate"
  case "$(cat "$dir/send.err")" in *"answer t1"* | *"--release"*) fail "the branch refusal names the release command: $(cat "$dir/send.err")" ;; esac
  assert_contains "$(cat "$dir/send.err")" "Only the owner can release" "the branch refusal should say the owner must release"
  [ "$rc" -ne 0 ] || fail "the branch self-released a held task with --resolve-key"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "the branch's own-hold --resolve-key still recorded a steer"
  [ ! -s "$dir/send.log" ] || fail "the branch's own-hold --resolve-key still rang the terminal"
  pass "fm-send captain hold: the branch cannot lift a hold with --resolve-key"
}

test_window_target_refuses() {
  local dir
  dir=$(make_case window)
  add_task "$dir" t1
  hold_task "$dir" t1 "Resume only on his word"
  send "$dir" sess:fm-t1 "resume the work" && fail "a window target bypassed the captain hold"
  assert_contains "$(cat "$dir/send.err")" "held for the captain" "the window-target refusal should say the task is held"
  [ ! -s "$dir/send.log" ] || fail "a refused window-target steer still rang the terminal"
  pass "fm-send captain hold: a window target of a held task is refused"
}

test_unreadable_backlog_refuses() {
  local dir
  dir=$(make_case unreadable)
  add_task "$dir" t1
  printf '#!/usr/bin/env bash\nexit 1\n' >"$dir/fakebin/tasks-axi"
  chmod +x "$dir/fakebin/tasks-axi"
  send "$dir" t1 "resume the work" && fail "an unreadable backlog let a steer through"
  assert_contains "$(cat "$dir/send.err")" "cannot be read" "the refusal should name the cause"
  assert_contains "$(cat "$dir/send.err")" "t1" "the refusal should name the task"
  [ ! -s "$dir/send.log" ] || fail "a steer still rang the terminal with an unreadable backlog"
  pass "fm-send captain hold: an unreadable backlog refuses"
}

test_unheld_and_backlogless_homes_steer() {
  local dir
  dir=$(make_case unheld)
  add_task "$dir" t1
  send "$dir" t1 "carry on" || fail "an unheld task should accept a steer: $(cat "$dir/send.err")"
  dir=$(make_case no-backlog 0)
  send "$dir" t1 "carry on" || fail "a home with no backlog should accept a steer: $(cat "$dir/send.err")"
  dir=$(make_case no-data 0)
  rmdir "$dir/home/data"
  send "$dir" t1 "carry on" || fail "a home with no data directory should accept a steer: $(cat "$dir/send.err")"
  pass "fm-send captain hold: unheld tasks, backlog-less and data-less homes steer as before"
}

# Intent: the refusal is opt-in; without the flag a hold changes nothing.
test_without_flag_nothing_is_refused() {
  local hold form actor dir n=0
  for hold in held expired unreadable; do
    for form in id window resolve-other resolve-own; do
      for actor in main branch; do
        n=$((n + 1))
        dir=$(make_case "off-$n" 1 0)
        add_task "$dir" t1
        add_task "$dir" t2
        hold_task "$dir" t2 "Pick a design"
        case "$hold" in
        held) hold_task "$dir" t1 "Resume only on his word" ;;
        expired) hold_task "$dir" t1 "Resume only on his word" --until 2020-01-01 ;;
        unreadable)
          printf '#!/usr/bin/env bash\nexit 1\n' >"$dir/fakebin/tasks-axi"
          chmod +x "$dir/fakebin/tasks-axi"
          ;;
        esac
        case "$form" in
        id) set -- t1 ;;
        window) set -- sess:fm-t1 ;;
        resolve-other) set -- t1 --resolve-key t2 ;;
        resolve-own) set -- t1 --resolve-key t1 ;;
        esac
        # --resolve-key cannot resolve a hold in a backlog it cannot read.
        case "$hold/$form" in unreadable/resolve-*) continue ;; esac
        if [ "$actor" = branch ]; then
          write_away_record "$dir"
          in_home "$dir" env FM_SUPERVISION_ACTOR=branch "$SEND" "$@" "resume the work" >/dev/null 2>"$dir/send.err"
        else
          send "$dir" "$@" "resume the work"
        fi || fail "without the flag, $hold/$form/$actor was refused: $(cat "$dir/send.err")"
        # A window target is typed into the terminal; a task id is recorded.
        case "$form" in
        window) [ -s "$dir/send.log" ] ;;
        *) [ -f "$dir/home/state/t1.inbox/001.msg" ] ;;
        esac || fail "without the flag, $hold/$form/$actor delivered no steer"
      done
    done
  done
  pass "fm-send captain hold: without config/held-steer-refusal no hold state, target form, or actor is refused"
}

test_without_flag_nothing_is_refused
test_held_task_refuses_steer
test_relocated_data_dir_reason_in_refusal
test_expired_hold_still_refuses
test_key_send_passes_while_held
test_release_lets_steer_through
test_resolve_key_answering_own_hold_passes
test_branch_cannot_self_release_with_resolve_key
test_window_target_refuses
test_unreadable_backlog_refuses
test_unheld_and_backlogless_homes_steer
