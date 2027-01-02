#!/usr/bin/env bash
# tests/fm-send-inbox.test.sh - fm-send's inbox data plane.
#
# An ordinary text steer to a task recorded in this home no longer types its
# payload: fm-send appends a durable sequenced record to state/<id>.inbox/ and
# rings one constant self-describing doorbell line, best-effort. These tests
# drive the real fm-send executable over a stubbed tmux and pin:
#   1. The payload is durably recorded and never typed; only the doorbell
#      crosses the terminal, and the send exits 0 at enqueue.
#      The doorbell names the inbox once and never grows with the home's depth.
#   2. Multi-line steers are legal and round-trip byte-exact.
#   3. A re-send enqueues a NEW sequence and still never retypes a payload,
#      so the terminal can never truncate, garble, or duplicate a steer.
#   4. The composer pre-check is advisory: visibly pending text skips the ring
#      with a notice, and the steer is still durably sent (exit 0).
#   5. A failed doorbell is still a sent steer (exit 0, record durable): the
#      watcher's re-ring ladder owns delivery from the record on. A
#      fire-and-forget record whose ring did not land is owed one retry ring.
#   6. Carve-outs keep the typed plane: a leading "/" (any harness), a leading
#      "$" to codex, an explicit backend target, and the --key path.
#   7. A marked secondmate steer carries its marker + corr token in the record
#      body, and the pending-reply expectation is marked delivered at enqueue.
#   8. Pending-reply bookkeeping failure after enqueue never reports a
#      retryable send failure that could duplicate the durable instruction.
#   9. An unwritable inbox is a real local failure: nonzero exit, nothing
#      typed, and a just-created pending-reply expectation is discarded.
#  10. An empty or whitespace-only text steer is refused before anything is
#      marked, recorded, or typed - on the marked secondmate path that means
#      no marker-only record and no pending-reply expectation.
# Every case below that passes a literal `$...` message quotes it on purpose
# (the point is sending an unexpanded `$` line), so SC2016 is disabled.
# shellcheck disable=SC2016
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-marker-lib.sh"

SEND="$ROOT/bin/fm-send.sh"

TMP_ROOT=$(fm_test_tmproot fm-send-inbox)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

# Stub tmux: logs literal typed text to FM_SEND_LOG and lets the submit and
# composer paths reach clean verdicts. FM_FAKE_TMUX_COMPOSER=pending renders a
# composer visibly holding text; FM_FAKE_TMUX_SEND_FAIL=1 fails send-keys.
make_stubs() { # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat >"$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    [ "${FM_FAKE_TMUX_SEND_FAIL:-0}" = 1 ] && exit 1
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ]; then
      printf '%s\n' "${1:-}" >> "$FM_SEND_LOG"
    else
      case "$*:${FM_FAKE_TMUX_COMPOSER:-}" in *C-c*:codex-noise-late) /bin/sleep 0.4 ;; esac
      printf '%s\n' "$*" >> "$FM_SEND_LOG.keys"
      case "$*" in *C-c*) cat "$FM_SEND_LOG.lastbusy" >> "$FM_SEND_LOG.cc-busy" 2>/dev/null ;; esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    n=$(cat "$FM_SEND_LOG.reads" 2>/dev/null || echo 0)
    n=$((n + 1))
    printf '%s' "$n" > "$FM_SEND_LOG.reads"
    cleared=0
    grep -qx 'C-c' "$FM_SEND_LOG.keys" 2>/dev/null && cleared=1
    glyph=$(printf '\033[1m›\033[0m')
    noise="$glyph [<65;192;52M[<65;192;52M[<65;19"$'\n'"  2;52M[<65;192;52M"
    footer='  gpt-6 high · 100% left · ~/proj'
    case "${FM_FAKE_TMUX_COMPOSER:-}" in
      codex-noise | codex-noise-late | codex-noise-late-busy | codex-noise-unreadable | codex-noise-returns | codex-noise-text | codex-noise-gap | codex-noise-nofooter | codex-noise-busy)
        row=$noise
        case "$FM_FAKE_TMUX_COMPOSER" in
          codex-noise) [ "$cleared" = 1 ] && row="$glyph" ;;
          codex-noise-late) { [ "$cleared" = 1 ] || [ "$n" -le 1 ]; } && row="$glyph" ;;
          codex-noise-unreadable) [ "$cleared" = 1 ] && { printf 'banner\n'; exit 0; } ;;
          codex-noise-gap) row="$glyph [<65;192;52M"$'\n\n'"  real draft after a blank row" ;;
          codex-noise-nofooter) row="$glyph [<65;192;52M"$'\n\n'"  real draft after a blank row"; footer= ;;
          codex-noise-text) row="$glyph [<65;192;52M please keep this draft" ;;
        esac
        printf '0\n' > "$FM_SEND_LOG.lastbusy"
        [ "$FM_FAKE_TMUX_COMPOSER" = codex-noise-late-busy ] && [ "$n" -ge "$FM_FAKE_BUSY_FROM_READ" ] && {
          footer='  Working (3s • esc to interrupt)'
          printf '1\n' > "$FM_SEND_LOG.lastbusy"
        }
        [ "$FM_FAKE_TMUX_COMPOSER" = codex-noise-busy ] && footer='  Working (3s • esc to interrupt)'
        printf 'banner\n%s\n\n%s\n' "$row" "$footer"
        exit 0 ;;
    esac
    if [ "${FM_FAKE_TMUX_COMPOSER:-}" = pending ]; then
      printf '╭──────────────╮\n│ leftover txt │\n╰──────────────╯\n'
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows) printf 'fm-t1\nwin\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat >"$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
  printf '%s\n' "$fb"
}

setup_case() { # <name> [harness] -> echoes case dir with home/state + t1 meta
  local name=$1 harness=${2:-claude} dir
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/home/state"
  make_stubs "$dir" >/dev/null
  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=$harness"
  printf '%s\n' "$dir"
}

run_send() { # <case-dir> <err-file> [env...] -- <fm-send args...>
  local dir=$1 err=$2
  shift 2
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  shift
  : >"$dir/send.log"
  : >"$dir/send.log.keys"
  rm -f "$dir/send.log.reads" "$dir/send.log.lastbusy" "$dir/send.log.cc-busy"
  env PATH="$dir/fakebin:$PATH" \
    FM_ROOT_OVERRIDE="$dir/home" FM_HOME="$dir/home" FM_SEND_LOG="$dir/send.log" \
    FM_SEND_SETTLE=0 ${envs[@]+"${envs[@]}"} \
    "$SEND" "$@" >/dev/null 2>"$err"
}

record_body() { # <record>
  bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$2"
}

test_text_steer_rides_inbox() {
  local dir err rc rec body typed
  dir=$(setup_case rides)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "please rebase onto main"
  rc=$?
  expect_code 0 "$rc" "an inbox-plane steer should exit 0 at enqueue"
  rec="$dir/home/state/t1.inbox/001.msg"
  [ -f "$rec" ] || fail "the steer was not durably recorded at $rec"
  body=$(record_body _ "$rec")
  [ "$body" = "please rebase onto main" ] || fail "the recorded body differs: $body"
  typed=$(cat "$dir/send.log")
  assert_contains "$typed" "Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your 't1.inbox' steering inbox" \
    "the doorbell should direct the worker to drain the inbox"
  case "$typed" in
  *"please rebase onto main"*) fail "the payload must never be typed:"$'\n'"$typed" ;;
  esac
  pass "fm-send inbox: the payload is recorded durably and only the doorbell is typed"
}

# A home nested deep must not lengthen the doorbell: a long line wraps past
# what a composer read can prove, so a Herdr submit reports it never reached
# the pane and every re-ring fails the same way.
test_deep_home_doorbell_stays_short() {
  local shallow deep home err rest typed shallow_typed found
  shallow=$(setup_case shallow-home)
  run_send "$shallow" "$shallow/send.err" -- t1 "please continue" || fail "the shallow-home send failed"
  shallow_typed=$(cat "$shallow/send.log")
  deep="$TMP_ROOT/deep-home"
  home="$deep/one/two/three/four/five/six/seven/eight-secondmate-homes-nest-under-long-worktree-paths"
  mkdir -p "$home/state"
  make_stubs "$deep" >/dev/null
  fm_write_meta "$home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=claude"
  err="$deep/send.err"
  env PATH="$deep/fakebin:$PATH" \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$deep/send.log" \
    FM_SEND_SETTLE=0 "$SEND" t1 "please continue" >/dev/null 2>"$err" ||
    fail "the deep-home send failed: $(cat "$err")"
  [ -f "$home/state/t1.inbox/001.msg" ] || fail "the deep-home steer was not durably recorded"
  typed=$(cat "$deep/send.log")
  [ "$typed" = "$shallow_typed" ] ||
    fail "the doorbell should not depend on the home's depth:"$'\n'"shallow: $shallow_typed"$'\n'"deep:    $typed"
  [ "${#typed}" -le 200 ] || fail "the doorbell should stay under 200 characters, got ${#typed}: $typed"
  case "$typed" in
  *"$deep"* | *"$TMP_ROOT"*) fail "the doorbell should not carry the home's absolute path: $typed" ;;
  esac
  rest=${typed#*t1.inbox}
  [ "$rest" != "$typed" ] || fail "the doorbell should name the inbox: $typed"
  case "$rest" in
  *t1.inbox*) fail "the doorbell should name the inbox once: $typed" ;;
  esac
  found=$(cd / && FM_TASK_INBOX="$home/state/t1.inbox" bash -c 'ls "$FM_TASK_INBOX"/*.msg') ||
    fail "a shell with FM_TASK_INBOX exported could not list the deep inbox"
  [ "$found" = "$home/state/t1.inbox/001.msg" ] ||
    fail "the doorbell's list instruction did not resolve the deep inbox from an unrelated cwd: $found"
  (cd / && FM_TASK_INBOX="$home/state/t1.inbox" bash -c 'mv "$FM_TASK_INBOX"/001.msg "$FM_TASK_INBOX"/handled/') ||
    fail "the doorbell's mv instruction did not acknowledge through FM_TASK_INBOX"
  [ -f "$home/state/t1.inbox/handled/001.msg" ] || fail "the acknowledged record did not land in handled/"
  pass "fm-send inbox: a deep home rings the same short doorbell naming the inbox once"
}

test_multiline_steer_is_legal() {
  local dir err rc body
  dir=$(setup_case multiline)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 $'first line\nsecond line\nthird: with punctuation'
  rc=$?
  expect_code 0 "$rc" "a multi-line steer should succeed"
  body=$(record_body _ "$dir/home/state/t1.inbox/001.msg")
  [ "$body" = $'first line\nsecond line\nthird: with punctuation' ] ||
    fail "the multi-line body did not round-trip:"$'\n'"$body"
  case "$(cat "$dir/send.log")" in
  *"second line"*) fail "a payload line leaked onto the typed channel" ;;
  esac
  pass "fm-send inbox: newlines are legal and the terminal can no longer truncate a steer"
}

test_resend_enqueues_new_sequence() {
  local dir err doorbells typed
  dir=$(setup_case resend)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "check the CI result" || fail "first send failed"
  run_send "$dir" "$err" -- t1 "check the CI result" || fail "second send failed"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] && [ -f "$dir/home/state/t1.inbox/002.msg" ] ||
    fail "a re-send should enqueue a new sequence:"$'\n'"$(ls "$dir/home/state/t1.inbox")"
  doorbells=$(grep -cF 'Firstmate instruction waiting' "$dir/send.log" || true)
  [ "$doorbells" = 1 ] || fail "each send rings once (the log is truncated per send), got $doorbells"
  typed=$(cat "$dir/send.log")
  assert_contains "$typed" "numeric order" \
    "a newer record's doorbell should preserve inbox sequence ordering"
  case "$typed" in
  *"check the CI result"*) fail "a re-send typed the payload" ;;
  esac
  pass "fm-send inbox: a re-send is a new durable record, never a retyped payload"
}

test_pending_composer_skips_ring_advisorily() {
  local dir err rc
  dir=$(setup_case pendingskip)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=pending -- t1 "steer past a stuck composer"
  rc=$?
  expect_code 0 "$rc" "a skipped ring is still a sent steer"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "the steer was not recorded"
  [ ! -s "$dir/send.log" ] || fail "a visibly pending composer should skip the ring:"$'\n'"$(cat "$dir/send.log")"
  assert_contains "$(cat "$err")" "watcher will re-ring" \
    "the skip notice should point at the re-ring"
  pass "fm-send inbox: a visibly pending composer skips the ring, and the steer stays durably sent"
}

enable_noise_clear() { # <case-dir> -> opts the case's home into the clear
  mkdir -p "$1/home/config"
  : >"$1/home/config/codex-mouse-noise-clear"
}

codex_noise_case() { # <name> <composer-mode> -> runs fm-send, leaves send.log/send.log.keys
  local dir err
  dir=$(setup_case "$1" codex)
  enable_noise_clear "$dir"
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER="$2" -- t1 "wake up"
  expect_code 0 $? "a codex noise steer should exit 0"
  printf '%s\n' "$dir"
}

count_lines() { # <file> <fixed-pattern>
  grep -cxF "$2" "$1" || true
}

test_codex_mouse_noise_is_cleared_once_then_rung() {
  local dir
  dir=$(codex_noise_case codexnoise codex-noise)
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 1 ] ||
    fail "mouse-only noise should get exactly one C-c:"$'\n'"$(cat "$dir/send.log.keys")"
  assert_contains "$(cat "$dir/send.log")" "Firstmate instruction waiting" \
    "the doorbell should ring once the composer reads empty"
  pass "fm-send inbox: codex mouse-report noise is cleared once, then the doorbell rings"
}

test_codex_mouse_noise_mixed_with_text_is_never_cleared() {
  local dir
  dir=$(codex_noise_case codexmixed codex-noise-text)
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ] ||
    fail "a composer with operator text must never be cleared"
  [ ! -s "$dir/send.log" ] || fail "nothing may be typed onto operator text"
  pass "fm-send inbox: mouse reports mixed with real text are left alone and the ring is skipped"
}

test_codex_mouse_noise_that_returns_is_not_typed_onto() {
  local dir
  dir=$(codex_noise_case codexreturns codex-noise-returns)
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 1 ] ||
    fail "noise that returns must not earn a second C-c:"$'\n'"$(cat "$dir/send.log.keys")"
  [ ! -s "$dir/send.log" ] || fail "the doorbell was typed onto returning noise"
  pass "fm-send inbox: noise that returns after the clear keeps the doorbell skipped, with no second C-c"
}

test_codex_mouse_noise_unreadable_after_clear_is_not_typed_onto() {
  local dir
  dir=$(codex_noise_case codexunreadable codex-noise-unreadable)
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 1 ] || fail "expected exactly one C-c"
  [ ! -s "$dir/send.log" ] || fail "the doorbell was typed although the clear was never proven"
  pass "fm-send inbox: a composer that cannot be read back as empty after the clear is not typed onto"
}

test_codex_turn_starting_between_reads_is_not_interrupted() {
  local dir err from sent=0 held=0
  dir=$(setup_case codexlatebusy codex)
  enable_noise_clear "$dir"
  err="$dir/send.err"
  for from in 1 2 3 4 5 6 7 8; do
    run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=codex-noise-late-busy FM_FAKE_BUSY_FROM_READ=$from -- t1 "wake up"
    if [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ]; then
      held=$((held + 1))
      [ ! -s "$dir/send.log" ] || fail "nothing may be typed when the worker turned busy (busy from read $from)"
    else
      sent=$((sent + 1))
      [ "$(cat "$dir/send.log.cc-busy")" = 0 ] ||
        fail "C-c was sent although the last read before it showed a turn (busy from read $from)"
    fi
  done
  [ "$sent" -ge 1 ] && [ "$held" -ge 1 ] || fail "sweep must cover both outcomes (sent=$sent held=$held)"
  pass "fm-send inbox: no C-c follows a final pre-key read that shows a turn"
}

test_codex_mouse_noise_before_real_text_after_blank_row_is_never_cleared() {
  local dir
  dir=$(codex_noise_case codexgap codex-noise-gap)
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ] ||
    fail "a draft with real text after a blank row must never be cleared"
  [ ! -s "$dir/send.log" ] || fail "nothing may be typed onto a multiline draft"
  pass "fm-send inbox: reports followed by a blank row and real text are left alone"
}

test_codex_mouse_noise_before_real_text_without_footer_is_never_cleared() {
  local dir
  dir=$(codex_noise_case codexnofooter codex-noise-nofooter)
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ] ||
    fail "a draft with no footer row below must never be cleared"
  [ ! -s "$dir/send.log" ] || fail "nothing may be typed onto a draft with no footer"
  pass "fm-send inbox: reports followed by a blank row and real text with no footer are left alone"
}

test_watcher_retry_clears_noise_after_a_busy_first_send() {
  local dir rec
  dir=$(setup_case codexretry codex)
  enable_noise_clear "$dir"
  : >"$dir/send.log"
  : >"$dir/send.log.keys"
  rec="$dir/home/state/t1.inbox/001.msg"
  mkdir -p "${rec%/*}"
  printf 'delivery=fire-and-forget\n--\nwake up\n' >"$rec"
  ring() { # <composer-mode>
    rm -f "$dir/send.log.reads"
    env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_COMPOSER="$1" FM_COMPOSER_HARNESS=codex \
      bash -c '. "$1"; fm_task_inbox_ring tmux sess:fm-t1 "$2" fm-t1' _ \
      "$ROOT/bin/fm-task-inbox-lib.sh" "$rec" >/dev/null 2>&1
  }
  ring codex-noise-busy
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ] || fail "a busy first send must not be cleared"
  ring codex-noise
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 1 ] ||
    fail "the idle retry should clear the noise once:"$'\n'"$(cat "$dir/send.log.keys")"
  assert_contains "$(cat "$dir/send.log")" "Firstmate instruction waiting" \
    "the retry should ring once the composer reads empty"
  pass "fm-send inbox: a retry that reaches the ring without a harness argument still clears codex noise"
}

test_codex_mouse_noise_on_a_busy_agent_is_not_interrupted() {
  local dir
  dir=$(codex_noise_case codexbusy codex-noise-busy)
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ] || fail "C-c would interrupt a working codex turn"
  pass "fm-send inbox: a busy codex pane is never sent C-c"
}

# Intent: the clear is opt-in; without config/codex-mouse-noise-clear a codex
# ring behaves as if the adapter did not exist (PR #7561 default contract).
test_codex_mouse_noise_without_the_setting_keeps_the_skip() {
  local dir err
  dir=$(setup_case codexoff codex)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=codex-noise -- t1 "wake up"
  expect_code 0 $? "a skipped ring is still a sent steer"
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ] ||
    fail "without the setting no C-c may be sent:"$'\n'"$(cat "$dir/send.log.keys")"
  [ ! -s "$dir/send.log" ] || fail "without the setting nothing may be typed onto a pending composer"
  assert_contains "$(cat "$err")" "doorbell skipped (composer visibly holds pending text)" \
    "without the setting the ordinary skip notice should show"
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_SEND_LOG="$dir/send.log" \
    FM_FAKE_TMUX_COMPOSER=codex-noise FM_COMPOSER_HARNESS=codex \
    bash -c '. "$1"; fm_task_inbox_ring tmux sess:fm-t1 "$2" fm-t1' _ \
    "$ROOT/bin/fm-task-inbox-lib.sh" "$dir/home/state/t1.inbox/001.msg" >/dev/null 2>&1
  expect_code 1 $? "a watcher-shaped re-ring should also skip without the setting"
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ] || fail "the watcher-shaped re-ring sent C-c without the setting"
  local mode
  for mode in codex-noise codex-noise-late codex-noise-late-busy codex-noise-unreadable \
    codex-noise-returns codex-noise-text codex-noise-gap codex-noise-nofooter codex-noise-busy; do
    run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=$mode FM_FAKE_BUSY_FROM_READ=1 -- t1 "wake up"
    [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ] || fail "C-c was sent without the setting ($mode)"
  done
  pass "fm-send inbox: without config/codex-mouse-noise-clear codex mouse noise keeps the skip"
}

test_codex_ring_takes_the_ring_lock_only_with_the_setting() {
  local dir err lock marker holder i=0
  dir=$(setup_case codexringlock codex)
  err="$dir/send.err"
  lock="$dir/home/state/t1.inbox/.ring.lock"
  marker="$dir/ring-lock-held"
  mkdir -p "${lock%/*}"
  bash -c '
    . "$1"
    fm_lock_acquire_wait "$2"
    touch "$3"
    exec sleep 30
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$marker" &
  holder=$!
  while [ ! -e "$marker" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$marker" ] || {
    kill "$holder" 2>/dev/null
    fail "the ring lock holder did not start"
  }
  run_send "$dir" "$err" FM_TASK_INBOX_LOCK_WAIT_SECS=0 -- t1 "without the setting"
  grep -qF 'Firstmate instruction waiting' "$dir/send.log" || {
    kill "$holder" 2>/dev/null
    fail "without the setting a held .ring.lock must not stop the doorbell:"$'\n'"$(cat "$err")"
  }
  enable_noise_clear "$dir"
  run_send "$dir" "$err" FM_TASK_INBOX_LOCK_WAIT_SECS=0 -- t1 "with the setting"
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  [ ! -s "$dir/send.log" ] || fail "with the setting a held .ring.lock should skip the ring:"$'\n'"$(cat "$dir/send.log")"
  pass "fm-send inbox: a codex ring takes .ring.lock only with config/codex-mouse-noise-clear"
}

test_other_harness_mouse_noise_keeps_current_behavior() {
  local dir err
  dir=$(setup_case claudenoise claude)
  enable_noise_clear "$dir"
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=codex-noise -- t1 "wake up"
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 0 ] || fail "only a verified harness may be cleared"
  [ ! -s "$dir/send.log" ] || fail "the ring should stay skipped for an unverified harness"
  pass "fm-send inbox: harnesses without a verified clear key keep the skip"
}

test_failed_ring_is_still_sent() {
  local dir err rc
  dir=$(setup_case ringfail)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_SEND_FAIL=1 -- t1 "steer into a dead pane"
  rc=$?
  expect_code 0 "$rc" "a failed doorbell must not fail the send"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "the steer was not recorded"
  assert_contains "$(cat "$err")" "watcher will re-ring" \
    "the failed-ring notice should point at the re-ring"
  pass "fm-send inbox: a failed doorbell is still a durably sent steer"
}

# Contract: a fire-and-forget record stays outside the re-ring ladder, so a
# ring that did not land at enqueue is owed exactly one retry by the watcher.
test_fire_and_forget_unlanded_ring_owes_one_retry() {
  local dir err rc
  dir=$(setup_case faf-retry)
  mkdir -p "$dir/home/config"
  : > "$dir/home/config/wait-no-turns"
  err="$dir/send.err"
  # The stub lists only window fm-t1, so the secondmate takes it over.
  rm -f "$dir/home/state/t1.meta"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-t1" alpha claude
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=pending -- \
    fm-domain --fire-and-forget 0123456789abcdef "reconcile your books"; rc=$?
  expect_code 0 "$rc" "a skipped fire-and-forget ring is still a sent steer"
  [ "$(cat "$dir/home/state/domain.inbox/.retry-ring" 2>/dev/null)" = 001.msg ] \
    || fail "a skipped fire-and-forget ring did not owe its one retry"
  assert_contains "$(cat "$err")" "the watcher will ring it once more" \
    "the skip notice should promise exactly one retry"

  run_send "$dir" "$err" -- fm-domain --fire-and-forget 1123456789abcdef "reconcile again"; rc=$?
  expect_code 0 "$rc" "a rung fire-and-forget steer should succeed"
  [ "$(cat "$dir/home/state/domain.inbox/.retry-ring" 2>/dev/null)" = 001.msg ] \
    || fail "a ring that landed must not owe a retry for its own record"

  dir=$(setup_case ordinary-no-retry)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=pending -- t1 "ordinary steer"
  [ ! -e "$dir/home/state/t1.inbox/.retry-ring" ] \
    || fail "an ordinary record rides the ladder and must not owe a separate retry"
  pass "fm-send inbox: a fire-and-forget ring that did not land owes one retry ring"
}

# Without the flag a skipped fire-and-forget ring is not owed a retry.
test_fire_and_forget_retry_stays_off_without_the_flag() {
  local dir err rc
  dir=$(setup_case faf-retry-off)
  err="$dir/send.err"
  [ ! -e "$dir/home/config/wait-no-turns" ]
  rm -f "$dir/home/state/t1.meta"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-t1" alpha claude
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=pending -- \
    fm-domain --fire-and-forget 0123456789abcdef "reconcile your books"; rc=$?
  expect_code 0 "$rc" "a skipped fire-and-forget ring is still a sent steer"
  [ ! -e "$dir/home/state/domain.inbox/.retry-ring" ] \
    || fail "an absent flag still owed a fire-and-forget retry"
  assert_contains "$(cat "$err")" "the watcher will re-ring" \
    "an absent flag should keep the ordinary re-ring notice"
  pass "fm-send inbox: without config/wait-no-turns a fire-and-forget ring is not retried"
}

test_harness_invocations_stay_typed() {
  local dir err typed
  # A slash command must reach the harness's own parser, on any harness.
  dir=$(setup_case slash)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "/no-mistakes" || fail "a slash send should succeed"
  typed=$(cat "$dir/send.log")
  assert_contains "$typed" "/no-mistakes" "the slash command should be typed literally"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a slash command must not be routed to the inbox"
  # A codex `$<skill>` invocation likewise stays typed.
  dir=$(setup_case codexskill codex)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 '$no-mistakes' || fail "a codex \$skill send should succeed"
  assert_contains "$(cat "$dir/send.log")" '$no-mistakes' "the codex \$skill should be typed literally"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a codex \$skill must not be routed to the inbox"
  # The same `$` message to a non-codex harness is plain text: inbox plane.
  dir=$(setup_case dollartext claude)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 '$5/month is cheap' || fail "a claude \$-text send should succeed"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "a non-codex \$-message should ride the inbox"
  case "$(cat "$dir/send.log")" in
  *'$5/month'*) fail "a non-codex \$-message payload was typed" ;;
  esac
  pass "fm-send planes: slash and codex \$skill invocations stay typed; plain \$-text rides the inbox"
}

test_explicit_target_stays_typed() {
  local dir err
  dir=$(setup_case explicit)
  err="$dir/send.err"
  run_send "$dir" "$err" -- sess:win "hello there" || fail "an explicit-target send should succeed"
  assert_contains "$(cat "$dir/send.log")" "hello there" \
    "an explicit backend target should receive the literal text"
  [ -z "$(find "$dir/home/state" -maxdepth 1 -name '*.inbox' -print 2>/dev/null)" ] ||
    fail "an explicit target has no task record here and must not grow an inbox"
  pass "fm-send planes: an explicit backend target keeps the typed plane"
}

test_key_path_never_touches_inbox() {
  local dir err
  dir=$(setup_case keypath)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 --key Enter || fail "a --key send should succeed"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "the --key path must never write an inbox record"
  pass "fm-send planes: the --key lifecycle path never touches the inbox"
}

test_secondmate_marker_and_enqueue_delivery() {
  local dir err body corr pr_rec delivered
  dir=$(setup_case secondmate)
  err="$dir/send.err"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-domain"
  run_send "$dir" "$err" -- fm-domain "please summarize fleet health" ||
    fail "a secondmate steer should succeed"
  body=$(record_body _ "$dir/home/state/domain.inbox/001.msg")
  case "$body" in
  "$FM_FROMFIRST_MARK"corr=*) : ;;
  *) fail "the recorded body lost the from-firstmate marker/corr framing:"$'\n'"$body" ;;
  esac
  corr=$(printf '%s' "$body" | grep -oE 'corr=[a-f0-9]{16}' | head -1 | cut -d= -f2)
  [ -n "$corr" ] || fail "no corr token in the recorded body"
  pr_rec="$dir/home/state/pending-replies/$corr"
  [ -f "$pr_rec" ] || fail "no pending-reply expectation was recorded at $pr_rec"
  delivered=$(grep '^delivered_epoch=' "$pr_rec" | cut -d= -f2)
  [ -n "$delivered" ] || fail "enqueue IS delivery: delivered_epoch should be set at enqueue time:"$'\n'"$(cat "$pr_rec")"
  case "$(cat "$dir/send.log")" in
  *"summarize fleet health"*) fail "the marked payload was typed" ;;
  esac
  pass "fm-send inbox: a secondmate steer records marker+corr in the body and is delivered at enqueue"
}

test_post_enqueue_bookkeeping_failure_is_not_retryable() {
  local dir err rc rec body
  dir=$(setup_case bookkeeping-failure)
  err="$dir/send.err"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-domain"
  cat >"$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
set -u
source_arg=${@: -2:1}
target_arg=${@: -1}
if [ "${FM_FAIL_DELIVERY_CONFIRM:-0}" = 1 ] \
  && grep -q '^confirmed=' "$source_arg" 2>/dev/null; then
  # Simulate losing both the delivery commit and its prepared recovery marker.
  rm -f "$target_arg"
  exit 1
fi
exec /bin/mv "$@"
SH
  chmod +x "$dir/fakebin/mv"

  run_send "$dir" "$err" FM_FAIL_DELIVERY_CONFIRM=1 -- domain "durable once"
  rc=$?
  # The durable record IS the delivery: even with the commit AND its recovery
  # marker both lost, the steer was delivered, so fm-send must not signal a
  # status that invites a resend (a nonzero would make automated callers
  # enqueue the same instruction again under a new sequence). The degradation
  # surfaces as its own distinct do-not-resend condition instead.
  expect_code 0 "$rc" "a delivered steer must not report a resend-inviting failure over lost bookkeeping"
  rec="$dir/home/state/domain.inbox/001.msg"
  [ -f "$rec" ] || fail "bookkeeping failure test did not durably enqueue the steer"
  [ "$(find "$dir/home/state/domain.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')" = 1 ] ||
    fail "the delivered steer was duplicated:"$'\n'"$(ls "$dir/home/state/domain.inbox")"
  body=$(record_body _ "$rec")
  case "$body" in
  "$FM_FROMFIRST_MARK"corr=*) : ;;
  *) fail "bookkeeping failure test lost the secondmate marker: $body" ;;
  esac
  assert_contains "$(cat "$err")" "reply-tracking-degraded" \
    "lost bookkeeping should surface as its own distinct degraded condition"
  assert_contains "$(cat "$err")" "do not resend" \
    "the degraded condition should give explicit do-not-resend guidance"
  assert_contains "$(cat "$err")" "durably recorded at" \
    "the degraded condition should name the already-delivered record"
  pass "fm-send inbox: lost reply bookkeeping never invites a resend, and the delivered steer is never duplicated"
}

test_delivery_lock_serializes_enqueue() {
  local dir err lock sender rc=0 waiting i=0
  dir=$(setup_case delivery-lock)
  err="$dir/send.err"
  waiting="$dir/delivery-lock-waiting"
  . "$ROOT/bin/fm-task-inbox-lib.sh"
  lock=$(fm_task_inbox_delivery_lock_path "$dir/home/state" t1)
  fm_task_inbox_lock_acquire "$lock" || fail "could not acquire the inbox delivery lock"
  cat > "$dir/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
[ "${FM_TEST_DELIVERY_LOCK_WAITING:-}" = "" ] || : > "$FM_TEST_DELIVERY_LOCK_WAITING"
exec /bin/sleep "$@"
SH
  chmod +x "$dir/fakebin/sleep"
  run_send "$dir" "$err" FM_TASK_INBOX_LOCK_WAIT_SECS=10 FM_TEST_DELIVERY_LOCK_WAITING="$waiting" -- t1 "arrived during parking" &
  sender=$!
  while [ ! -e "$waiting" ] && [ "$i" -lt 200 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$waiting" ] || {
    fm_lock_release "$lock"
    wait "$sender" 2>/dev/null || true
    fail "fm-send did not reach the held delivery-lock wait"
  }
  kill -0 "$sender" 2>/dev/null || fail "fm-send exited while the delivery lock was held"
  [ ! -e "$dir/home/state/t1.inbox/001.msg" ] || {
    fm_lock_release "$lock"
    wait "$sender" 2>/dev/null || true
    fail "fm-send wrote the instruction while parking held the delivery lock"
  }
  fm_lock_release "$lock"
  wait "$sender" || rc=$?
  [ "$rc" -eq 0 ] || fail "fm-send failed after the delivery lock cleared: $(cat "$err")"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "fm-send did not enqueue after the delivery lock cleared"
  pass "fm-send waits for the inbox delivery lock before enqueueing an instruction"
}

test_meta_lock_contention_fails_bounded() {
  local dir err rc holder marker lock i
  dir=$(setup_case meta-lock)
  err="$dir/send.err"
  marker="$dir/meta-lock-held"
  lock="$dir/home/state/.meta-t1.lock"
  bash -c '
    . "$1"
    fm_lock_acquire_wait "$2"
    touch "$3"
    sleep 30
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$marker" &
  holder=$!
  i=0
  while [ ! -e "$marker" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$marker" ] || {
    kill "$holder" 2>/dev/null
    fail "the metadata lock holder did not start"
  }
  run_send "$dir" "$err" FM_TASK_INBOX_LOCK_WAIT_SECS=0 -- t1 "must not hang"
  rc=$?
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  [ "$rc" -ne 0 ] || fail "metadata lock contention should fail after the bounded wait"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a lock refusal must not enqueue a record"
  assert_contains "$(cat "$err")" "metadata could not be locked" \
    "the bounded metadata lock refusal should be explicit"
  pass "fm-send inbox: metadata lock contention fails bounded without enqueue"
}

test_unwritable_inbox_fails_loudly() {
  local dir err rc
  dir=$(setup_case unwritable)
  err="$dir/send.err"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-domain"
  : >"$dir/home/state/domain.inbox" # a FILE where the inbox dir must go
  run_send "$dir" "$err" -- fm-domain "this cannot be recorded"
  rc=$?
  [ "$rc" -ne 0 ] || fail "an unwritable inbox must fail the send"
  assert_contains "$(cat "$err")" "inbox record could not be written" \
    "the failure should name the unwritable inbox"
  [ ! -s "$dir/send.log" ] || fail "a failed enqueue still typed something:"$'\n'"$(cat "$dir/send.log")"
  [ -z "$(find "$dir/home/state/pending-replies" -type f -not -name '.*' 2>/dev/null)" ] ||
    fail "a failed enqueue should discard the just-created pending-reply expectation"
  pass "fm-send inbox: an unwritable record is a loud local failure that leaves no false expectation"
}

test_empty_message_refused() {
  local dir err rc
  # The lived defect: an empty marked secondmate steer used to deliver a
  # marker+corr record with no body and mint a pending-reply expectation the
  # parent could never see resolved.
  dir=$(setup_case empty-marked)
  err="$dir/send.err"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-domain"
  run_send "$dir" "$err" -- fm-domain
  rc=$?
  [ "$rc" -ne 0 ] || fail "an empty secondmate steer should refuse"
  assert_contains "$(cat "$err")" "nonempty message" \
    "the empty-message refusal should be explicit"
  [ ! -d "$dir/home/state/domain.inbox" ] || fail "an empty steer still wrote an inbox record"
  [ -z "$(find "$dir/home/state/pending-replies" -type f -not -name '.*' 2>/dev/null)" ] ||
    fail "an empty steer still minted a pending-reply expectation"
  [ ! -s "$dir/send.log" ] || fail "an empty steer still typed something:"$'\n'"$(cat "$dir/send.log")"

  # An explicit empty-string argument is the same refusal.
  dir=$(setup_case empty-string-arg)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 ""
  rc=$?
  [ "$rc" -ne 0 ] || fail "an explicit empty-string message should refuse"
  assert_contains "$(cat "$err")" "nonempty message" \
    "the empty-string refusal should be explicit"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "an empty-string steer still wrote an inbox record"

  # A whitespace-only message is equally contentless and refuses.
  dir=$(setup_case whitespace-only)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "   "
  rc=$?
  [ "$rc" -ne 0 ] || fail "a whitespace-only message should refuse"
  assert_contains "$(cat "$err")" "nonempty message" \
    "the whitespace-only refusal should be explicit"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a whitespace-only steer still wrote an inbox record"

  # The --key lifecycle path is unaffected: it takes no text at all.
  dir=$(setup_case keypath-after-refusal)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 --key Enter || fail "a --key send should still succeed"
  pass "fm-send: an empty or whitespace-only text steer refuses before marking, recording, or typing"
}

test_noise_appearing_after_first_read_sends_one_c_c() {
  local dir err
  dir=$(setup_case codexlate codex)
  enable_noise_clear "$dir"
  err="$dir/send.err"
  : >"$dir/send.log"
  : >"$dir/send.log.keys"
  rm -f "$dir/send.log.reads" "$dir/send.log.lastbusy"
  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=codex"
  mkdir -p "$dir/home/state/t1.inbox"
  : >"$dir/home/state/t1.inbox/001.msg"
  for _ in 1 2; do
    env PATH="$dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$dir/home" FM_HOME="$dir/home" \
      FM_SEND_LOG="$dir/send.log" FM_FAKE_TMUX_COMPOSER=codex-noise-late \
      bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_ring tmux sess:fm-t1 "$2" fm-t1 codex' \
      _ "$ROOT" "$dir/home/state/t1.inbox/001.msg" >/dev/null 2>"$err" &
    /bin/sleep 0.15
  done
  wait
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 1 ] ||
    fail "noise appearing after the first read must send exactly one C-c:"$'\n'"$(cat "$dir/send.log.keys")"
  pass "fm-send inbox: noise that appears after the first composer read sends exactly one C-c across overlapping rings"
}

test_overlapping_rings_on_one_noise_composer_send_one_c_c() {
  local dir err
  dir=$(setup_case codexoverlap codex)
  enable_noise_clear "$dir"
  err="$dir/send.err"
  : >"$dir/send.log"
  : >"$dir/send.log.keys"
  rm -f "$dir/send.log.reads" "$dir/send.log.lastbusy"
  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=codex"
  mkdir -p "$dir/home/state/t1.inbox"
  : >"$dir/home/state/t1.inbox/001.msg"
  for _ in 1 2 3; do
    env PATH="$dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$dir/home" FM_HOME="$dir/home" \
      FM_SEND_LOG="$dir/send.log" FM_FAKE_TMUX_COMPOSER=codex-noise \
      bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_ring tmux sess:fm-t1 "$2" fm-t1 codex' \
      _ "$ROOT" "$dir/home/state/t1.inbox/001.msg" >/dev/null 2>"$err" &
  done
  wait
  [ "$(count_lines "$dir/send.log.keys" C-c)" = 1 ] ||
    fail "overlapping rings on one noise composer must send exactly one C-c:"$'\n'"$(cat "$dir/send.log.keys")"
  pass "fm-send inbox: overlapping rings on one noise-only composer send exactly one C-c"
}

test_text_steer_rides_inbox
test_deep_home_doorbell_stays_short
test_multiline_steer_is_legal
test_resend_enqueues_new_sequence
test_pending_composer_skips_ring_advisorily
test_codex_mouse_noise_is_cleared_once_then_rung
test_overlapping_rings_on_one_noise_composer_send_one_c_c
test_noise_appearing_after_first_read_sends_one_c_c
test_codex_mouse_noise_mixed_with_text_is_never_cleared
test_codex_mouse_noise_that_returns_is_not_typed_onto
test_codex_mouse_noise_unreadable_after_clear_is_not_typed_onto
test_codex_turn_starting_between_reads_is_not_interrupted
test_codex_mouse_noise_before_real_text_after_blank_row_is_never_cleared
test_codex_mouse_noise_before_real_text_without_footer_is_never_cleared
test_watcher_retry_clears_noise_after_a_busy_first_send
test_codex_mouse_noise_on_a_busy_agent_is_not_interrupted
test_codex_mouse_noise_without_the_setting_keeps_the_skip
test_codex_ring_takes_the_ring_lock_only_with_the_setting
test_other_harness_mouse_noise_keeps_current_behavior
test_failed_ring_is_still_sent
test_fire_and_forget_unlanded_ring_owes_one_retry
test_fire_and_forget_retry_stays_off_without_the_flag
test_harness_invocations_stay_typed
test_explicit_target_stays_typed
test_key_path_never_touches_inbox
test_secondmate_marker_and_enqueue_delivery
test_post_enqueue_bookkeeping_failure_is_not_retryable
test_meta_lock_contention_fails_bounded
test_delivery_lock_serializes_enqueue
test_unwritable_inbox_fails_loudly
test_empty_message_refused
