#!/usr/bin/env bash
# tests/fm-task-inbox.test.sh - the per-task steering inbox
# (bin/fm-task-inbox-lib.sh) and the watcher's re-ring ladder.
#
# The inbox+doorbell design replaces typed steer payloads with durable
# sequenced records acknowledged by an atomic mv into handled/; the terminal
# carries only a constant doorbell line, and the watcher re-rings an
# unacknowledged message before escalating once as an ordinary stale wake.
# These tests pin the semantics with real processes:
#   1. A message is written durably and appears in the inbox, byte-exact
#      including newlines, with a doorbell naming the inbox glob, numeric order,
#      and handled/.
#   2. Sequencing dedups per worker lifetime: the handled mv retires a record,
#      re-acking it is a no-op, and an acknowledged sequence is never reissued.
#      The idempotent enqueue (the remote steer leg's primitive) additionally
#      dedups an exact-body re-run onto the existing record, handled or not.
#   3. Concurrent writers serialize on the sequence lock: no clobbered records.
#   4. The re-ring ladder: within grace is quiet, past grace rings, ring
#      spacing holds, a spent budget escalates exactly once, and an
#      acknowledgement resets the ladder for the next message.
#   5. A real fm-watch.sh subprocess re-rings the doorbell for an unhandled
#      aged message on an idle pane WITHOUT waking firstmate, waits on a busy
#      pane, stays silent on a healthy/empty inbox, surfaces unwritable ladder
#      bookkeeping only while its record remains unhandled, and emits exactly
#      one stale wake once the ring budget is spent.
#   6. Dead panes: the doorbell line is a shell no-op when executed by a bare
#      shell, the ring skips an agent the backend classifies dead, and the
#      watcher surfaces such a record exactly once instead of re-ringing.
#   7. A fire-and-forget record stays outside the ladder, but one whose first
#      ring did not land gets exactly one retry ring and never escalates. The
#      retry waits while the worker has an open decision of its own.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-inbox)
# The doorbell line canonicalizes its paths, so keep the fixture root
# canonical too (a trailing-slash TMPDIR otherwise yields a double slash).
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

# Run one library function against a state dir through a subshell that sources
# the production library, so the tests exercise the executable surface rather
# than re-implementing any format knowledge here.
inbox_lib() {  # <state> <function> [args...]
  local state=$1
  shift
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fn=$2
    shift 2
    "$fn" "$@"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$@"
}

# A fake tmux for the watcher cases: capture-pane replays FM_FAKE_TMUX_CAPTURE,
# display-message yields a numeric cursor row, and every literal send-keys is
# logged to FM_SEND_LOG so a doorbell ring is observable. With
# FM_FAKE_TMUX_AGENT set, the inventory lists window fm-t1 and its
# #{pane_current_command} answers with that value, so `zsh` makes
# fm_backend_tmux_agent_state read the pane as a dead bare shell.
make_watch_stubs() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    if [ "${FM_FAKE_TMUX_SEND_FAIL:-0}" = 1 ]; then
      printf 'send failed\n' >> "${FM_SEND_LOG:-/dev/null}"
      exit 1
    fi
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
      printf '%s\n' "${1:-}" >> "${FM_SEND_LOG:-/dev/null}"
      if [ -n "${FM_ACK_RECORD:-}" ] && [ -f "$FM_ACK_RECORD" ]; then
        mv "$FM_ACK_RECORD" "${FM_ACK_RECORD%/*}/handled/"
      fi
      # A concurrent fire-and-forget send marking its newer record mid-ring.
      if [ -n "${FM_RING_MARKS_RETRY:-}" ]; then
        inbox="${FM_RING_MARKS_RETRY%/*}"
        printf '%s\n' "${FM_RING_MARKS_RETRY##*/}" > "${inbox%/*}/.${inbox##*/}-retry-ring"
      fi
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) [ -z "${FM_FAKE_TMUX_AGENT:-}" ] || { printf '%s\n' "$FM_FAKE_TMUX_AGENT"; exit 0; } ;;
        *pane_tty*) [ -z "${FM_FAKE_TMUX_AGENT:-}" ] || { printf '\n'; exit 0; } ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -n "${FM_FAKE_TMUX_CAPTURE:-}" ] && [ -f "$FM_FAKE_TMUX_CAPTURE" ]; then
      cat "$FM_FAKE_TMUX_CAPTURE"
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows) [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] || printf 'fm-t1\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  make_fake_crew_state "$fb" >/dev/null
  printf '%s\n' "$fb"
}

watch_bg() {  # <state> <fakebin> <out> [extra env assignments...]
  local state=$1 fakebin=$2 out=$3
  shift 3
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_TASK_INBOX_GRACE_SECS=1 \
    env "$@" "$WATCH" > "$out" 2>/dev/null &
}

wait_watcher_gone() {  # <pid> [limit-ticks]
  local pid=$1 limit=${2:-120} i=0
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

age_path() {  # <path>  (set mtime well past any grace under test)
  touch -t 202001010000 "$1"
}

test_write_is_durable_and_exact() {
  local state rec rec2 doorbell doorbell2 doorbell3 expected actual expected2 actual2 last_byte text
  state="$TMP_ROOT/write/state"; mkdir -p "$state"
  text=$'line one\nline two with  spaces\n/slash body\n\n'
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text") \
    || fail "inbox write failed"
  [ -f "$rec" ] || fail "inbox write printed a path that does not exist: $rec"
  case "$rec" in
    "$state/t1.inbox/001.msg") : ;;
    *) fail "first record should be 001.msg under the task inbox, got $rec" ;;
  esac
  expected="$state/expected.body"
  actual="$state/actual.body"
  printf '%s' "$text" > "$expected"
  inbox_lib "$state" fm_task_inbox_body "$rec" > "$actual" \
    || fail "record body could not be read"
  cmp -s "$expected" "$actual" \
    || fail "record body did not preserve trailing and blank-line bytes"
  rec2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "no trailing newline") \
    || fail "second inbox write failed"
  last_byte=$(LC_ALL=C tail -c 1 "$rec2" | od -An -t x1 | tr -d '[:space:]')
  [ "$last_byte" = 0a ] \
    || fail "a newly written record must end with a newline, got final byte $last_byte"
  expected2="$state/expected-no-newline.body"
  actual2="$state/actual-no-newline.body"
  printf '%s' "no trailing newline" > "$expected2"
  inbox_lib "$state" fm_task_inbox_body "$rec2" > "$actual2" \
    || fail "second record body could not be read"
  cmp -s "$expected2" "$actual2" \
    || fail "record body added a trailing newline"
  printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nlegacy record without terminator' \
    > "$state/legacy.msg"
  expected="$state/expected-legacy.body"
  actual="$state/actual-legacy.body"
  printf '%s' 'legacy record without terminator' > "$expected"
  inbox_lib "$state" fm_task_inbox_body "$state/legacy.msg" > "$actual" \
    || fail "a legacy record without a final newline could not be read"
  cmp -s "$expected" "$actual" \
    || fail "legacy record body was not preserved byte-exact"
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  doorbell2=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec2")
  [ "$doorbell" = "$doorbell2" ] \
    || fail "every record in one inbox should ring the same drain-all doorbell"
  assert_contains "$doorbell" "list \"\$FM_TASK_INBOX\"/*.msg" "doorbell should list all unhandled records through FM_TASK_INBOX"
  assert_contains "$doorbell" "'t1.inbox' steering inbox" "doorbell should quote and name the inbox"
  assert_contains "$doorbell" "numeric order" "doorbell should require ordered processing"
  assert_contains "$doorbell" "handled/" "doorbell should name the handled dir"
  assert_contains "$doorbell" "Firstmate instruction waiting" "doorbell should be self-describing"
  case "$doorbell" in
    *$'\n'*) fail "the doorbell must be a single line" ;;
  esac
  mkdir -p "$state/t1.inbox/handled"
  mv -f "$rec2" "$state/t1.inbox/handled/${rec2##*/}"
  doorbell3=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$state/t1.inbox/handled/${rec2##*/}")
  [ "$doorbell3" = "$doorbell" ] \
    || fail "a record already acknowledged into handled/ must still ring its own inbox, got: $doorbell3"
  pass "inbox: a steer is written durably and round-trips byte-exact with a self-describing doorbell"
}

# The doorbell may land in a pane whose agent has exited, where it is a shell
# command line. Execute the real line in real shells and assert it is inert:
# exit 0, no output, and nothing in the inbox touched.
test_doorbell_is_a_shell_noop() {
  local state task rec doorbell sh out before after marker
  state="$TMP_ROOT/noop/state"
  task="x; touch marker; #'s space"
  marker="$state/marker"
  mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" "$task" "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  case "$doorbell" in
    ': '*) ;;
    *) fail "the doorbell must start with the shell no-op prefix, got: $doorbell" ;;
  esac
  assert_contains "$doorbell" "'\\''s space.inbox'" \
    "the doorbell should escape an embedded single quote in its quoted inbox name"
  before=$(ls -R "$state/$task.inbox")
  for sh in sh bash zsh; do
    command -v "$sh" >/dev/null 2>&1 || continue
    out=$(cd "$state" && FM_TASK_INBOX="$state/$task.inbox" "$sh" -c "$doorbell" 2>&1) \
      || fail "$sh executed the hostile-path doorbell with a non-zero status: $out"
    [ -z "$out" ] || fail "$sh produced output while executing the hostile-path doorbell: $out"
    [ ! -e "$marker" ] || fail "$sh executed shell syntax embedded in the inbox name"
  done
  # An interactive-style zsh with the line fed on stdin, the closest portable
  # stand-in for a dead pane's login shell reading typed keystrokes.
  if command -v zsh >/dev/null 2>&1; then
    out=$(cd "$state" && printf '%s\n' "$doorbell" | FM_TASK_INBOX="$state/$task.inbox" zsh -s 2>&1) \
      || fail "zsh reading the hostile-path doorbell from stdin failed: $out"
    [ -z "$out" ] || fail "zsh printed while reading the hostile-path doorbell: $out"
    [ ! -e "$marker" ] || fail "zsh executed shell syntax from the stdin doorbell"
  fi
  after=$(ls -R "$state/$task.inbox")
  [ "$before" = "$after" ] || fail "executing the doorbell changed the inbox:"$'\n'"$after"
  [ -f "$rec" ] || fail "executing the doorbell removed the unhandled record"
  pass "inbox: a hostile-name doorbell executes as a no-op in bare shells"
}

test_doorbell_rejects_terminal_controls() {
  local dir state task rec doorbell control label log marker rc
  dir="$TMP_ROOT/control-path"
  state="$dir/state"
  marker="$dir/marker"
  mkdir -p "$state"
  make_watch_stubs "$dir" >/dev/null
  for label in etx esc; do
    case "$label" in
      etx) control=$'\003' ;;
      esc) control=$'\033' ;;
    esac
    task="${control}touch marker; # $label"
    rec=$(inbox_lib "$state" fm_task_inbox_write "$state" "$task" "please continue")
    doorbell=
    rc=0
    doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec") || rc=$?
    [ "$rc" -ne 0 ] || fail "a $label inbox name should make doorbell construction fail"
    [ -z "$doorbell" ] || fail "a rejected $label inbox name emitted doorbell bytes"
    log="$dir/$label.send.log"; : > "$log"
    rc=0
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" \
      inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
    [ "$rc" = 2 ] || fail "a rejected $label inbox name should return send-failed status 2, got $rc"
    [ ! -s "$log" ] || fail "a $label inbox name reached send-keys:"$'\n'"$(cat "$log")"
    [ ! -e "$marker" ] || fail "a $label inbox name executed its crafted command"
    [ -f "$rec" ] || fail "rejecting a $label inbox name removed the durable record"
  done
  pass "inbox: terminal-control inbox names are rejected without typing"
}

# fm_task_inbox_ring against a backend whose agent classifies dead or missing:
# nothing is typed and the distinct return code lets callers route to recovery.
# An unreadable endpoint still rings, so a blind classifier never starves a
# live worker.
test_ring_skips_dead_agent() {
  local dir state rec log rc
  dir="$TMP_ROOT/ring-dead"
  state="$dir/state"
  mkdir -p "$state"
  make_watch_stubs "$dir" >/dev/null
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  log="$dir/send.log"; : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_AGENT=zsh \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 3 ] || fail "a dead agent should return 3 from the ring, got $rc"
  [ ! -s "$log" ] || fail "a dead pane was typed into:"$'\n'"$(cat "$log")"
  [ -f "$rec" ] || fail "skipping the ring must leave the durable record in place"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_MISSING=1 \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 3 ] || fail "a missing endpoint should return 3 from the ring, got $rc"
  [ ! -s "$log" ] || fail "a missing endpoint was typed into:"$'\n'"$(cat "$log")"
  [ -f "$rec" ] || fail "skipping a missing endpoint must leave the durable record in place"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_AGENT=claude \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 0 ] || fail "a live agent should still be rung, got $rc"
  grep -qF 'Firstmate instruction waiting' "$log" || fail "a live agent did not receive the doorbell"
  : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 0 ] || fail "an endpoint the classifier cannot see should still be rung, got $rc"
  grep -qF 'Firstmate instruction waiting' "$log" || fail "an unclassifiable endpoint did not receive the doorbell"
  pass "inbox: the ring skips dead or missing endpoints and still rings live or unclassifiable endpoints"
}

# A fake tmux whose pane is a Claude-style composer that keeps its content in
# FM_FAKE_COMPOSER: literal input appends to it, capture renders it wrapped
# between rules, and Enter submits it (logged as SUBMIT) unless
# FM_FAKE_DROP_ENTERS still holds a count of Enters to swallow.
make_composer_stub() {  # <dir>
  mkdir -p "$1/fakebin"
  cat > "$1/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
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
      printf '%s' "$1" >> "$FM_FAKE_COMPOSER"
    elif [ "${1:-}" = Enter ]; then
      drops=$(cat "$FM_FAKE_DROP_ENTERS" 2>/dev/null || echo 0)
      if [ "$drops" -gt 0 ]; then
        echo $((drops - 1)) > "$FM_FAKE_DROP_ENTERS"
      elif [ -s "$FM_FAKE_COMPOSER" ]; then
        printf 'SUBMIT: %s\n' "$(cat "$FM_FAKE_COMPOSER")" >> "$FM_SEND_LOG"
        : > "$FM_FAKE_COMPOSER"
      fi
    fi
    exit 0 ;;
  display-message)
    case "$*" in *cursor_y*) printf '%s\n' "${FM_FAKE_TRANSCRIPT:-● done}" | awk 'END { print NR + 1 }'; exit 0 ;; esac
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    rule=$(printf '─%.0s' $(seq 64))
    printf '%s\n%s\n' "${FM_FAKE_TRANSCRIPT:-● done}" "$rule"
    if [ -s "$FM_FAKE_COMPOSER" ]; then
      fold -w 60 "$FM_FAKE_COMPOSER" | awk 'NR == 1 { print "❯ " $0; next } { print "  " $0 }'
    else
      printf '❯ \n'
    fi
    printf '%s\n  ? for shortcuts\n' "$rule"
    exit 0 ;;
  list-windows) printf 'fm-t1\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$1/fakebin/tmux"
}

# The stuck-doorbell deadlock: a doorbell whose Enter never landed sits in the
# composer, and a ring that skipped every pending composer blocked all later
# rings. Our own exact doorbell is submitted instead; any other pending text
# still skips untouched; and a lost Enter after typing gets one retry.
test_ring_submits_its_own_stuck_doorbell() {
  local dir state rec doorbell log composer drops rc other
  dir="$TMP_ROOT/ring-stuck"
  state="$dir/state"
  mkdir -p "$state"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"; drops="$dir/drops"
  ring() {
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_FAKE_DROP_ENTERS="$drops" inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1
  }

  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a composer holding our own stuck doorbell should be submitted, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the stuck doorbell should be submitted exactly once, not retyped:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "the stuck doorbell was left in the composer"

  : > "$log"; printf '%s' "$doorbell" > "$composer"; echo 1 > "$drops"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a stuck doorbell whose first Enter is lost should still report rung, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the retry Enter should submit the stuck doorbell once, not retype it:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "a lost Enter left the stuck doorbell unsubmitted"

  for other in 'a half-typed draft' "$doorbell and a draft"; do
    : > "$log"; printf '%s' "$other" > "$composer"
    rc=0; ring || rc=$?
    [ "$rc" = 1 ] || fail "other pending text should skip the ring, got rc $rc for: $other"
    [ ! -s "$log" ] || fail "other pending text was submitted:"$'\n'"$(cat "$log")"
    [ "$(cat "$composer")" = "$other" ] || fail "other pending text was changed: $(cat "$composer")"
  done

  : > "$log"; : > "$composer"; echo 1 > "$drops"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a ring whose first Enter is lost should still report rung, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the retry Enter should submit the doorbell once:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "a lost Enter left the doorbell unsubmitted"
  pass "inbox: the ring submits its own stuck doorbell, skips other pending text, and retries a lost Enter once on both paths"
}

# The stuck-doorbell submit defers only when the native verdict is busy and the
# recorded task's shared classifier does not overrule it. Neither a stale native
# `busy` (a Herdr `working` left over a Claude pane whose hooks report idle) nor
# a stale recorded `busy` (an interrupted turn that fired no Stop hook) may keep
# skipping our own doorbell in an idle worker's composer.
test_ring_stuck_doorbell_needs_native_and_recorded_busy() {
  local dir state rec doorbell log composer gen rc native
  dir="$TMP_ROOT/ring-stuck-busy"
  state="$dir/state"
  mkdir -p "$state"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"
  # Ring with the backend's native read pinned to <verdict>.
  ring_native() {  # <verdict>
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_FAKE_DROP_ENTERS="$dir/drops" FM_STATE_OVERRIDE="$state" \
      FM_FAKE_NATIVE="$1" bash -c '
        . "$1"
        fm_backend_busy_state() { printf "%s" "$FM_FAKE_NATIVE"; }
        fm_task_inbox_ring tmux sess:fm-t1 "$2" fm-t1
      ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$rec"
  }

  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring_native busy || rc=$?
  [ "$rc" = 1 ] || fail "with no task metadata the native busy verdict should still skip, got rc $rc"
  [ ! -s "$log" ] || fail "a native-busy pane without metadata was submitted to:"$'\n'"$(cat "$log")"

  printf 'harness=claude\nbackend=tmux\nwindow=sess:fm-t1\n' > "$state/t1.meta"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" t1) || fail "busy arm failed"
  "$ROOT/bin/fm-busy-event.sh" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop \
    || fail "busy apply idle failed"
  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring_native busy || rc=$?
  [ "$rc" = 0 ] || fail "an idle recorded worker should get its stuck doorbell submitted despite native busy, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the stuck doorbell should be submitted once:"$'\n'"$(cat "$log")"

  "$ROOT/bin/fm-busy-event.sh" apply "$state" t1 busy --gen "$gen" --source claude-hook --event user-prompt-submit \
    || fail "busy apply busy failed"
  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring_native busy || rc=$?
  [ "$rc" = 1 ] || fail "a recorded busy worker should keep its stuck doorbell pending, got rc $rc"
  [ ! -s "$log" ] || fail "a recorded busy worker was submitted to:"$'\n'"$(cat "$log")"
  [ "$(cat "$composer")" = "$doorbell" ] || fail "the pending doorbell was changed: $(cat "$composer")"

  for native in idle unknown; do
    : > "$log"; printf '%s' "$doorbell" > "$composer"
    rc=0; ring_native "$native" || rc=$?
    [ "$rc" = 0 ] || fail "a stale recorded busy should not block the stuck doorbell on a native-$native pane, got rc $rc"
    [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
      || fail "the stuck doorbell should be submitted once on a native-$native pane:"$'\n'"$(cat "$log")"
  done

  printf 'harness=pi\nbackend=tmux\nwindow=sess:fm-t1\n' > "$state/t1.meta"
  "$ROOT/bin/fm-busy-event.sh" arm "$state" t1 >/dev/null || fail "busy re-arm failed"
  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring_native busy || rc=$?
  [ "$rc" = 1 ] || fail "a launching worker should keep its stuck doorbell pending, got rc $rc"
  rc=0
  FM_FAKE_TRANSCRIPT=$'Error: No API key found for lab-oauth.\n\nUse /login to log into a provider via OAuth or API key.' \
    ring_native busy || rc=$?
  [ "$rc" = 0 ] || fail "a launch seed whose prompt was rejected should not block the stuck doorbell, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the rejected launch's stuck doorbell should be submitted once:"$'\n'"$(cat "$log")"
  pass "inbox: the stuck-doorbell submit defers only to a native busy the recorded verdict does not overrule"
}

make_herdr_composer_stub() {  # <dir>
  mkdir -p "$1/fakebin"
  cat > "$1/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
render() {
  local rule prompt='❯ '
  if [ -n "$FM_FAKE_HERDR_SCREEN" ] && [ -s "$FM_FAKE_COMPOSER" ]; then
    printf '%s\n' "$FM_FAKE_HERDR_SCREEN"
    return
  fi
  rule=$(printf '─%.0s' $(seq 40))
  printf '● transcript line\n%s\n' "$rule"
  [ "$FM_FAKE_HERDR_AGENT" != pi ] || prompt=
  if [ -s "$FM_FAKE_COMPOSER" ]; then
    fold -s -w 38 "$FM_FAKE_COMPOSER" | awk -v prompt="$prompt" 'NR == 1 { print prompt $0; next } { print "  " $0 }'
  else
    printf '%s\n' "$prompt"
  fi
  if [ "$FM_FAKE_HERDR_LOWER_RULE" = 1 ]; then printf '%s\n' "$rule"; else printf '\n'; fi
  printf '  ⏵⏵ auto mode on (shift+tab to\n  cycle)\n'
}
case "${1:-} ${2:-}" in
  'status --json')
    printf '{"client":{"version":"0.8.0","protocol":19},"server":{"running":true}}\n'; exit 0 ;;
  'agent get')
    [ -n "$FM_FAKE_HERDR_AGENT" ] || exit 1
    printf '{"result":{"agent":{"agent":"%s","agent_status":"idle"}}}\n' "$FM_FAKE_HERDR_AGENT"; exit 0 ;;
  'pane read')
    case " $* " in
      *' --source visible '*) printf 'READ\n' >> "$FM_SEND_LOG"; render; exit 0 ;;
    esac ;;
  'pane send-keys')
    [ "${4:-}" = enter ] || exit 1
    printf 'ENTER\n' >> "$FM_SEND_LOG"
    if [ -n "$FM_FAKE_DROP_ENTER" ] && [ ! -e "$FM_FAKE_DROP_ENTER" ]; then
      : > "$FM_FAKE_DROP_ENTER"
    elif [ -s "$FM_FAKE_COMPOSER" ]; then
      printf 'SUBMIT: %s\n' "$(cat "$FM_FAKE_COMPOSER")" >> "$FM_SEND_LOG"
      : > "$FM_FAKE_COMPOSER"
    fi
    exit 0 ;;
  'pane send-text')
    printf 'TYPED: %s\n' "$4" >> "$FM_SEND_LOG"; exit 0 ;;
esac
exit 1
SH
  chmod +x "$1/fakebin/herdr"
}

test_herdr_ring_submits_its_own_truncated_doorbell() {
  local dir state rec doorbell log composer rc expected_rc sample scenario rule draft_rule transcript_screen screen=
  local prefix=': Firstmate instruction waiting: list' agent=claude lower_rule=1 drop_enter=
  dir="$TMP_ROOT/ring-herdr-narrow"
  state="$dir/state"
  mkdir -p "$state"
  make_herdr_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"
  ring_herdr() {
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_FAKE_HERDR_AGENT="$agent" FM_FAKE_HERDR_LOWER_RULE="$lower_rule" FM_FAKE_DROP_ENTER="$drop_enter" \
      FM_FAKE_HERDR_SCREEN="$screen" \
      inbox_lib "$state" fm_task_inbox_ring herdr default:w1:p2 "$rec" fm-t1
  }

  # shellcheck disable=SC2016
  for sample in "$doorbell" ': Firstmate instruction waiting:' "$prefix" \
    ': Firstmate instruction waiting: list "$FM_TASK_INBOX"/*.msg in your'; do
    : > "$log"; printf '%s' "$sample" > "$composer"
    ring_herdr || fail "a narrow Herdr Claude pane should submit its own doorbell: $sample"
    [ "$(sed '/^READ$/d' "$log")" = "ENTER"$'\n'"SUBMIT: $sample" ] && [ ! -s "$composer" ] \
      || fail "the Herdr doorbell should get one Enter without typing: $(cat "$log")"
  done

  rule=$(printf '─%.0s' $(seq 44))
  transcript_screen=$(printf '%s\n' '● transcript line' '──────────' "$rule" "❯"$'\302\240'"$prefix" "$rule")
  screen=$transcript_screen
  : > "$log"; printf '%s' "$prefix" > "$composer"
  ring_herdr || fail "an older transcript rule should not block the clipped Claude doorbell"
  [ "$(sed '/^READ$/d' "$log")" = "ENTER"$'\n'"SUBMIT: $prefix" ] && [ ! -s "$composer" ] \
    || fail "the clipped doorbell below the transcript rule should get one Enter without typing: $(cat "$log")"

  for scenario in unreadable missing-rule blank-draft blank-prefix-draft quoted-draft indented-rule pi-quote; do
    agent=claude; lower_rule=1; sample=$prefix; screen=; expected_rc=1
    case "$scenario" in
      unreadable) agent= ;;
      missing-rule) lower_rule=0 ;;
      blank-draft) sample+=$'\n\ndo not send: half-written note' ;;
      blank-prefix-draft)
        sample+=$'\n\n"$FM_TASK_INBOX"/*.msg'
        screen=$(printf '%s\n' "$rule" "❯"$'\302\240'"$prefix" '' "  ${sample##*$'\n'}" "$rule")
        ;;
      quoted-draft) sample=$'do not send this\n──────────\n❯ '"$prefix" ;;
      indented-rule)
        draft_rule=$(printf '─%.0s' $(seq 40))
        sample=$'first line of draft\n\n'"${draft_rule}────"$'\n'"$prefix"
        screen=$(printf '%s\n' "$rule" $'❯\302\240first line of draft' '' \
          "  $draft_rule" '  ────' "  $prefix" "$rule")
        expected_rc=2
        ;;
      pi-quote) agent=pi; sample="❯ $prefix" ;;
    esac
    : > "$log"; printf '%s' "$sample" > "$composer"
    rc=0; ring_herdr || rc=$?
    [ "$rc" = "$expected_rc" ] && [ -z "$(sed '/^READ$/d' "$log")" ] && [ "$(cat "$composer")" = "$sample" ] \
      || fail "the ring must leave $scenario untouched (rc=$rc): $(cat "$log")"
  done

  agent=claude; lower_rule=1; screen=$transcript_screen; drop_enter="$dir/dropped-enter"
  : > "$log"; printf '%s' "$prefix" > "$composer"
  ring_herdr || fail "a lost Enter should trigger a confirmed retry"
  [ "$(sed -n '/^ENTER$/,$p' "$log")" = $'ENTER\nREAD\nENTER\n'"SUBMIT: $prefix" ] \
    && [ ! -s "$composer" ] || fail "the retry must read back the composer between Enters: $(cat "$log")"
  pass "inbox: Herdr Claude recovers a wrapped or clipped doorbell and leaves other input untouched"
}

test_idempotent_write_dedups_exact_body() {
  local state r1 r2 r3 r4 count text
  state="$TMP_ROOT/idem/state"; mkdir -p "$state"
  text=$'re-runnable steer\nsecond line'
  r1=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent write failed"
  [ "$r1" = "$state/t1.inbox/001.msg" ] || fail "first idempotent write should create 001.msg, got $r1"
  # Re-running the same enqueue (the safe recovery after an ambiguous remote
  # transport failure) lands on the SAME record, never a duplicate.
  r2=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent re-run failed"
  [ "$r2" = "$r1" ] || fail "an identical re-run should return the existing record, got $r2"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "an identical re-run must not enqueue a duplicate, found $count records"
  # A different body - two logical requests differ at least by their embedded
  # correlation token - still enqueues normally.
  r3=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'re-runnable steer\nsecond line changed') \
    || fail "idempotent write of a different body failed"
  [ "$r3" = "$state/t1.inbox/002.msg" ] || fail "a different body should enqueue a new record, got $r3"
  # A body the worker already acknowledged still dedups: the re-run reports
  # the handled record rather than re-delivering an instruction that was
  # already acted on.
  mv "$r1" "$state/t1.inbox/handled/"
  r4=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent re-run after the ack failed"
  [ "$r4" = "$state/t1.inbox/handled/001.msg" ] \
    || fail "a re-run of an acknowledged steer should land on the handled record, got $r4"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "a re-run of an acknowledged steer must not re-enqueue it, found $count unhandled records"
  pass "inbox: the idempotent enqueue dedups an exact re-run onto the same record, handled or not"
}

# Count expensive operations through the real public enqueue path, including
# subprocesses, rather than asserting how the prefilter is implemented.
counted_idempotent_write() {  # <state> <text> <delivery-mode> <log>
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1"
    for fn in fm_task_inbox_body fm_task_inbox_is_fire_and_forget; do
      eval "$(declare -f "$fn" | sed "1s/$fn/_original_$fn/")"
    done
    fm_task_inbox_body() {
      printf "body\n" >> "$operation_log"
      _original_fm_task_inbox_body "$@"
    }
    fm_task_inbox_is_fire_and_forget() {
      printf "mode\n" >> "$operation_log"
      _original_fm_task_inbox_is_fire_and_forget "$@"
    }
    cmp() {
      printf "cmp\n" >> "$operation_log"
      command cmp "$@"
    }
    operation_log=$5
    fm_task_inbox_write_idempotent "$2" t1 "$3" "$4"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$@"
}

test_idempotent_write_prefilters_history() {
  local state dir i dest mode location text rec result log kind count before after
  state="$TMP_ROOT/idem-scale/state"
  dir="$state/t1.inbox"
  mkdir -p "$dir/handled"
  # Most records have unrelated first lines, in both pending and handled history.
  for ((i=1; i<=1000; i++)); do
    dest="$dir"
    [ "$i" -le 500 ] || dest="$dir/handled"
    printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nunrelated %s\n' "$i" > "$dest/$i.msg"
  done
  text=$'-literal [.*] needle\nsecond line\n\n'
  for mode in '' fire-and-forget; do
    for location in pending handled; do
      rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text" "$mode")
      if [ "$location" = handled ]; then
        mv "$rec" "$dir/handled/"
        rec="$dir/handled/${rec##*/}"
      fi
      before=$(find "$dir" -name '*.msg' -exec cksum {} + | LC_ALL=C sort)
      log="$state/operations"
      : > "$log"
      result=$(counted_idempotent_write "$state" "$text" "$mode" "$log") \
        || fail "large-history retry failed ($mode/$location)"
      [ "$result" = "$rec" ] || fail "large-history retry returned $result instead of $rec"
      for kind in mode body cmp; do
        count=$(grep -cFx "$kind" "$log" || true)
        [ "$count" -le 4 ] || fail "unrelated history caused $count $kind operations"
      done
      after=$(find "$dir" -name '*.msg' -exec cksum {} + | LC_ALL=C sort)
      [ "$before" = "$after" ] || fail "retry changed or pruned durable history"
      # Keep each exact target unique while exercising both locations and modes.
      text="${text}next"$'\n'
    done
  done
  pass "inbox: unrelated pending and handled history avoids per-record parsing and comparison"
}

test_idempotent_write_prefilter_preserves_exact_bodies() {
  local state mode text rec result previous count
  state="$TMP_ROOT/idem-prefilter-bodies/state"
  mkdir -p "$state/t1.inbox/handled"
  # Legacy records include an empty body and an unterminated final line.
  printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\n' > "$state/t1.inbox/handled/001.msg"
  printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nlegacy\nunterminated' > "$state/t1.inbox/002.msg"
  result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 '')
  [ "$result" = "$state/t1.inbox/handled/001.msg" ] || fail "empty legacy retry did not dedup"
  result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'legacy\nunterminated')
  [ "$result" = "$state/t1.inbox/002.msg" ] || fail "unterminated legacy retry did not dedup"
  for text in '' $'\n' $'\nleading blank' 'same first line' $'same first line\ndifferent body' $'same first line\ndifferent body\n\n' '--' 'schema=fm-task-inbox.v1'; do
    previous=''
    for mode in '' fire-and-forget; do
      rec=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode") \
        || fail "exact-body fixture write failed"
      [ "$rec" != "$previous" ] || fail "different delivery modes collapsed"
      result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode")
      [ "$result" = "$rec" ] || fail "exact-body pending retry did not dedup"
      case "$rec" in
        */handled/*) ;;
        *) mv "$rec" "$state/t1.inbox/handled/" ;;
      esac
      previous="$state/t1.inbox/handled/${rec##*/}"
      result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode")
      [ "$result" = "$state/t1.inbox/handled/${rec##*/}" ] || fail "exact-body handled retry did not dedup"
    done
  done
  count=$(find "$state/t1.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 17 ] || fail "distinct bodies or modes collapsed: found $count records"
  pass "inbox: prefilter preserves multiline, blank, legacy and delivery-mode exact matching"
}

test_idempotent_write_prefilter_error_preserves_retry() {
  local state rec result
  state="$TMP_ROOT/idem-prefilter-error/state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 'retry after grep error')
  result=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    grep() {
      case "$1" in
        -lFx) return 2 ;;
        *) command grep "$@" ;;
      esac
    }
    fm_task_inbox_write_idempotent "$2" t1 "retry after grep error"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state") \
    || fail "prefilter error prevented a safe retry"
  [ "$result" = "$rec" ] || fail "prefilter error duplicated the request"
  pass "inbox: a prefilter error falls back without duplicating an exact retry"
}

test_idempotent_write_follows_ack_before_prefilter_open() {
  local state dir mode rec handled result text log before after count
  text=$'acknowledge before grep opens pending\nexact body\n\n'
  for mode in '' fire-and-forget; do
    state="$TMP_ROOT/idem-ack-before-grep-${mode:-ordinary}/state"
    dir="$state/t1.inbox"
    mkdir -p "$dir/handled"
    rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text" "$mode") \
      || fail "prefilter race fixture write failed"
    handled="$dir/handled/${rec##*/}"
    # Keep unrelated history in both directories so even a reversed scan has
    # real files to inspect. Compare record bytes independently of the ack move.
    inbox_lib "$state" fm_task_inbox_write "$state" t1 'unrelated pending' >/dev/null
    result=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 'unrelated handled')
    mv "$result" "$dir/handled/"
    before=$(find "$dir" -name '*.msg' -exec cksum {} + | awk '{print $1, $2}' | LC_ALL=C sort)
    log="$state/prefilter-order"
    result=$(FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      pending=$4
      inbox=${pending%/*}
      handled="$inbox/handled/${pending##*/}"
      log=$6
      grep() {
        [ "${1:-}" = -lFx ] || { command grep "$@"; return $?; }
        local arg location= saw_pending=0 rc=0
        for arg in "$@"; do
          case "${arg%/*}" in
            "$inbox") location=pending ;;
            "$inbox/handled") location=handled ;;
          esac
          [ "$arg" != "$pending" ] || saw_pending=1
        done
        printf "%s\n" "$location" >> "$log"
        if [ "$location" = pending ]; then
          # The actual grep argument list already contains the pending path,
          # but command grep has not opened it yet. Acknowledge at that boundary.
          [ "$saw_pending" = 1 ] && [ -f "$pending" ] && [ ! -e "$handled" ] || return 99
          mv "$pending" "$handled" || return 99
          printf "ack-before-open\n" >> "$log"
        fi
        command grep "$@" || rc=$?
        if [ "$location" = pending ] && [ "$rc" = 2 ] && [ ! -e "$pending" ] && [ -f "$handled" ]; then
          printf "pending-open-missed\n" >> "$log"
        fi
        return "$rc"
      }
      fm_task_inbox_write_idempotent "$2" t1 "$3" "$5"
    ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$text" "$rec" "$mode" "$log") \
      || fail "retry failed during acknowledgement before prefilter open ($mode)"
    [ "$(cat "$log")" = $'pending\nack-before-open\npending-open-missed\nhandled' ] \
      || fail "prefilter did not scan pending before handled across the ack boundary ($mode): $(cat "$log")"
    [ "$result" = "$handled" ] || fail "retry did not return the acknowledged record ($mode): $result"
    inbox_lib "$state" fm_task_inbox_body "$handled" > "$state/body"
    printf '%s' "$text" > "$state/expected-body"
    cmp -s "$state/expected-body" "$state/body" || fail "ack race changed the exact body ($mode)"
    count=$(find "$dir" -name '*.msg' | wc -l | tr -d ' ')
    [ "$count" = 3 ] || fail "ack race created or removed a record ($mode): $count"
    after=$(find "$dir" -name '*.msg' -exec cksum {} + | awk '{print $1, $2}' | LC_ALL=C sort)
    [ "$before" = "$after" ] || fail "ack race changed durable record history ($mode)"
  done
  pass "inbox: pending prefilter precedes handled and finds an ack before grep opens the record in both modes"
}

test_idempotent_write_follows_concurrent_ack() {
  local state rec result count text
  state="$TMP_ROOT/idem-ack-race/state"; mkdir -p "$state"
  text="acknowledge while dedup scans"
  rec=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "race fixture write failed"
  result=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    eval "$(declare -f fm_task_inbox_body | sed "1s/fm_task_inbox_body/_original_fm_task_inbox_body/")"
    fm_task_inbox_body() {
      candidate=$1
      case "$candidate" in
        */handled/*) ;;
        *) mv "$candidate" "${candidate%/*}/handled/" || return 1
           candidate="${candidate%/*}/handled/${candidate##*/}" ;;
      esac
      _original_fm_task_inbox_body "$candidate"
    }
    fm_task_inbox_write_idempotent "$2" t1 "$3"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$text") \
    || fail "idempotent enqueue failed while acknowledgement moved its candidate"
  [ "$result" = "$state/t1.inbox/handled/${rec##*/}" ] \
    || fail "dedup did not follow the concurrently acknowledged record: $result"
  count=$(find "$state/t1.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "acknowledgement racing dedup created a duplicate record"
  pass "inbox: idempotent enqueue follows a record concurrently moved to handled"
}

test_handled_mv_dedups_by_sequence() {
  local state r1 r2 oldest r3
  state="$TMP_ROOT/dedup/state"; mkdir -p "$state"
  r1=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "first")
  r2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "second")
  [ "$r2" = "$state/t1.inbox/002.msg" ] || fail "second record should be 002.msg, got $r2"
  oldest=$(inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1)
  [ "$oldest" = "$r1" ] || fail "oldest unhandled should be 001, got $oldest"
  mv "$r1" "$state/t1.inbox/handled/"
  oldest=$(inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1)
  [ "$oldest" = "$r2" ] || fail "after the ack mv the oldest should advance to 002, got $oldest"
  # Re-acking the same message is a no-op: the record is already retired and
  # nothing re-lists it as unhandled.
  mv "$state/t1.inbox/001.msg" "$state/t1.inbox/handled/" 2>/dev/null \
    && fail "a second mv of an acked record should find nothing to move"
  mv "$r2" "$state/t1.inbox/handled/"
  if inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1 >/dev/null; then
    fail "a fully handled inbox should report no unhandled record"
  fi
  # An acknowledged sequence is never reissued, so a message is processed at
  # most once per worker lifetime even if every doorbell is duplicated.
  r3=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "third")
  [ "$r3" = "$state/t1.inbox/003.msg" ] || fail "a handled sequence was reissued: $r3"
  pass "inbox: the handled mv is the idempotent ack and sequences are never reissued"
}

test_concurrent_writers_never_clobber() {
  local state i pids=() count
  state="$TMP_ROOT/race/state"; mkdir -p "$state"
  for i in 1 2 3 4 5 6; do
    inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer number $i" >/dev/null &
    pids+=($!)
  done
  for i in "${pids[@]}"; do
    wait "$i" || fail "a concurrent inbox write failed"
  done
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 6 ] || fail "6 concurrent writes should yield 6 records, got $count:"$'\n'"$(ls "$state/t1.inbox")"
  for i in 1 2 3 4 5 6; do
    grep -rqF "steer number $i" "$state/t1.inbox" \
      || fail "steer number $i was lost in the concurrent write race"
  done
  pass "inbox: concurrent writers serialize on the sequence lock and lose nothing"
}

test_writer_retries_after_a_vanished_lock_collision() {
  local state fakebin marker rec real_ln
  state="$TMP_ROOT/vanished-lock-race/state"
  fakebin="$TMP_ROOT/vanished-lock-race/fakebin"
  marker="$TMP_ROOT/vanished-lock-race/first-ln-failed"
  mkdir -p "$state" "$fakebin"
  real_ln=$(command -v ln)
  cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
set -u
if [ ! -e "$FM_FAKE_LN_MARKER" ]; then
  : > "$FM_FAKE_LN_MARKER"
  exit 1
fi
exec "$FM_REAL_LN" "$@"
SH
  chmod +x "$fakebin/ln"

  rec=$(PATH="$fakebin:$PATH" FM_REAL_LN="$real_ln" FM_FAKE_LN_MARKER="$marker" \
    inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer after collision") \
    || fail "a writer abandoned an acquisition whose competing lock had already vanished"
  [ -f "$rec" ] || fail "the retry after a vanished lock collision did not write its record"
  pass "inbox: a writer retries when a competing lock vanishes after its failed claim"
}

test_ladder_writes_ignore_vanished_inbox() {
  local state rec
  state="$TMP_ROOT/vanished/state"; mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "retired task")
  rm -rf "$state/t1.inbox"
  inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec" \
    || fail "ring bookkeeping should ignore a concurrently removed inbox"
  inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$rec" \
    || fail "escalation bookkeeping should ignore a concurrently removed inbox"
  [ ! -e "$state/t1.inbox" ] || fail "bookkeeping recreated a retired task inbox"
  pass "inbox: ladder bookkeeping ignores a concurrently removed inbox"
}

# bounded <inbox-dir> <out> <command...>: run a host inbox operation, failing
# instead of hanging when it blocks on a FIFO the worker planted. On a timeout
# every FIFO in the inbox is opened for writing so the blocked reader can end.
bounded() {
  local dir=$1 out=$2 pid waited=0 f
  shift 2
  "$@" >"$out" 2>/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    for f in "$dir"/* "$dir"/.[!.]*; do
      [ ! -p "$f" ] || { : >"$f"; } 2>/dev/null &
    done
    wait "$pid"
    fail "a host inbox operation blocked on a worker-planted FIFO: $*"
  fi
  wait "$pid"
}

# A sandboxed worker can write its own inbox (bin/fm-spawn.sh binds it
# read-write), so it can plant a FIFO, a symlink or an oversized file at any name
# there. The host keeps its bookkeeping outside the inbox and reads a record
# only as a bounded regular file: it never blocks on a planted FIFO (one stuck
# watcher read stalls supervision for the whole fleet), never follows a planted
# symlink to read or write a file outside the sandbox, and never reads past the
# record bound.
test_host_never_blocks_on_or_follows_planted_inbox_entries() {
  local state dir rec victim victim_dir mark out
  state="$TMP_ROOT/planted/state"; mkdir -p "$state"
  out="$TMP_ROOT/planted/out"
  victim="$TMP_ROOT/planted/victim"
  victim_dir="$TMP_ROOT/planted/victim-dir"
  printf 'schema=fm-task-inbox.v1\ndelivery=fire-and-forget\n--\nhost secret\n' > "$victim"
  mkdir -p "$victim_dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer") || fail "write failed"
  dir="$state/t1.inbox"
  age_path "$rec"
  for mark in .ring-state .busy-state .escalated .retry-ring; do
    mkfifo "$dir/$mark"
  done
  mkfifo "$dir/002.msg"
  ln -s "$victim" "$dir/003.msg"
  dd if=/dev/zero of="$dir/004.msg" bs=1 count=0 seek=$((64 * 1024 * 1024)) 2>/dev/null

  FM_TASK_INBOX_GRACE_SECS=0 bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_due_action "$state" t1 \
    || fail "the due check failed beside planted entries"
  [ "$(cat "$out")" = "ring $rec" ] || fail "the due check should ring the real record, got: $(cat "$out")"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_body "$dir/002.msg" \
    && fail "a planted FIFO record read as a body"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_body "$dir/003.msg" \
    && fail "a planted symlink record was followed"
  ! grep -q 'host secret' "$out" || fail "the host read a file outside the sandbox through a planted symlink"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_is_fire_and_forget "$dir/003.msg" \
    && fail "a planted symlink record's target decided its delivery mode"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_body "$dir/004.msg" \
    && fail "an oversized planted record read as a body"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "steer" \
    || fail "an idempotent enqueue failed beside planted entries"
  [ "$(cat "$out")" = "$rec" ] || fail "an idempotent retry should land on the existing record, got: $(cat "$out")"

  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_record_busy "$state" t1 "$rec" \
    || fail "busy bookkeeping failed beside planted entries"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec" \
    || fail "ring bookkeeping failed beside planted entries"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$rec" \
    || fail "escalation bookkeeping failed beside planted entries"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$rec" \
    || fail "retry bookkeeping failed beside planted entries"
  for mark in ring-state busy-state escalated retry-ring; do
    [ ! -e "$dir/.$mark" ] || fail "the host left the worker-planted legacy .$mark in place"
    [ -f "$state/.t1.inbox-$mark" ] && [ ! -L "$state/.t1.inbox-$mark" ] \
      || fail "$mark bookkeeping is not a host-only regular file beside the inbox"
    [ "$(cut -f1 "$state/.t1.inbox-$mark")" = "${rec##*/}" ] || fail "$mark lost its bookkeeping"
  done
  [ "$(cat "$victim")" = $'schema=fm-task-inbox.v1\ndelivery=fire-and-forget\n--\nhost secret' ] \
    || fail "a host write reached a planted symlink's target"

  ln -s "$victim_dir" "$dir/.seq.lock"
  inbox_lib "$state" fm_task_inbox_write "$state" t1 "second steer" >/dev/null \
    || fail "an enqueue failed over a planted lock symlink"
  [ -d "$victim_dir" ] && [ -z "$(ls -A "$victim_dir")" ] \
    || fail "the sequence lock wrote through or removed a planted symlink's target"
  [ -z "$(find "$dir" -maxdepth 1 \( -name '.seq.lock.*' -o -name '.lock-probe.*' -o -name '.fm-task-inbox-write.*' \))" ] \
    || fail "the host left its own files inside the worker-writable inbox: $(ls -A "$dir")"
  pass "inbox: the host never blocks on, follows, or writes inside planted inbox entries"
}

# Before the marks moved beside the inbox they lived inside it as .<mark>. An
# upgrade keeps a pending retry ring and each ladder mark, and drops the old file.
test_legacy_inbox_marks_migrate_once() {
  local state dir fire rec out mark
  state="$TMP_ROOT/legacy-marks/state"; mkdir -p "$state" "$TMP_ROOT/legacy-marks/config"
  out="$TMP_ROOT/legacy-marks/out"
  : > "$TMP_ROOT/legacy-marks/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$TMP_ROOT/legacy-marks/config"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  dir="$state/t1.inbox"
  age_path "$fire"
  printf '%s\n' "${fire##*/}" > "$dir/.retry-ring"
  FM_TASK_INBOX_GRACE_SECS=60 bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_due_action "$state" t1 \
    || fail "the due check failed on a legacy retry mark"
  [ ! -e "$dir/.retry-ring" ] || fail "the legacy retry mark was left in the inbox"
  [ "$(cat "$state/.t1.inbox-retry-ring")" = "${fire##*/}" ] || fail "the legacy retry mark was not carried over"
  age_path "$state/.t1.inbox-retry-ring"
  [ "$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)" = "retry $fire" ] \
    || fail "a retry ring owed before the upgrade was lost"
  unset FM_CONFIG_OVERRIDE

  mv "$fire" "$dir/handled/"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer")
  printf '%s\t2\t100\n' "${rec##*/}" > "$dir/.ring-state"
  printf '%s\t4\t100\n' "${rec##*/}" > "$dir/.busy-state"
  printf '%s\n' "${rec##*/}" > "$dir/.escalated"
  inbox_lib "$state" fm_task_inbox_due_action "$state" t1 >/dev/null
  [ "$(cat "$state/.t1.inbox-ring-state")" = "${rec##*/}"$'\t2\t100' ] || fail "the legacy ring ladder was not carried over"
  [ "$(cat "$state/.t1.inbox-busy-state")" = "${rec##*/}"$'\t4\t100' ] || fail "the legacy busy streak was not carried over"
  [ "$(cat "$state/.t1.inbox-escalated")" = "${rec##*/}" ] || fail "the legacy escalation was not carried over"
  for mark in ring-state busy-state escalated; do
    [ ! -e "$dir/.$mark" ] || fail "the legacy .$mark was left in the inbox"
  done
  pass "inbox: legacy in-inbox marks are carried beside the inbox once"
}

# A legacy mark name inside the worker-writable inbox is never read through a
# symlink or a FIFO: the host neither blocks nor copies a host file into its marks.
test_planted_legacy_marks_are_dropped_unread() {
  local state dir rec victim out mark
  state="$TMP_ROOT/legacy-planted/state"; mkdir -p "$state"
  out="$TMP_ROOT/legacy-planted/out"
  victim="$TMP_ROOT/legacy-planted/victim"
  printf 'host secret\n' > "$victim"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer")
  dir="$state/t1.inbox"
  ln -s "$victim" "$dir/.retry-ring"
  ln -s "$victim" "$dir/.escalated"
  mkfifo "$dir/.ring-state" "$dir/.busy-state"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_due_action "$state" t1 \
    || fail "the due check failed beside planted legacy marks"
  for mark in ring-state busy-state escalated retry-ring; do
    [ ! -e "$dir/.$mark" ] && [ ! -L "$dir/.$mark" ] || fail "a planted legacy .$mark was left in the inbox"
    [ ! -e "$state/.t1.inbox-$mark" ] || fail "a planted legacy .$mark was carried over"
  done
  [ "$(cat "$victim")" = "host secret" ] || fail "removing a planted legacy mark touched its symlink target"
  pass "inbox: planted legacy marks are dropped without being read or followed"
}

# A sandboxed task never held a legacy mark, so its worker-writable inbox is not
# consulted; an unsandboxed legacy value outside the host's own bounds is
# dropped, so no carried count can break the watcher's arithmetic.
test_legacy_marks_untrusted_values_are_not_carried() {
  local state dir rec out bad
  state="$TMP_ROOT/legacy-untrusted/state"; mkdir -p "$state"
  out="$TMP_ROOT/legacy-untrusted/out"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer")
  dir="$state/t1.inbox"
  age_path "$rec"
  printf 'sandbox=strict\n' > "$state/t1.meta"
  printf '%s\t09999999999999999999999999\t1\n' "${rec##*/}" > "$dir/.ring-state"
  FM_TASK_INBOX_GRACE_SECS=0 bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_due_action "$state" t1 \
    || fail "the due check failed beside a sandboxed worker's planted legacy mark"
  [ "$(cat "$out")" = "ring $rec" ] || fail "a planted legacy mark steered a sandboxed task's ladder: $(cat "$out")"
  bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec" \
    || fail "ring bookkeeping died after a sandboxed worker planted a legacy mark"
  [ "$(cut -f2 "$state/.t1.inbox-ring-state")" = 1 ] || fail "a sandboxed worker's planted count reached the ladder"
  [ -f "$dir/.ring-state" ] || fail "the host touched a sandboxed task's legacy path"

  rm -f "$state/t1.meta" "$state/.t1.inbox-ring-state"
  for bad in "${rec##*/}"$'\t09999999999999999999999999\t1' "${rec##*/}"$'\t99999999999999999999\t1' \
    "${rec##*/}"$'\t1\t1x' "${rec##*/}"$'\t-1\t1' 'x.msg'; do
    printf '%s\n' "$bad" > "$dir/.ring-state"
    FM_TASK_INBOX_GRACE_SECS=0 bounded "$dir" "$out" inbox_lib "$state" fm_task_inbox_due_action "$state" t1 \
      || fail "the due check failed on legacy value: $bad"
    [ "$(cat "$out")" = "ring $rec" ] || fail "legacy value $bad changed the due action: $(cat "$out")"
    [ ! -e "$dir/.ring-state" ] || fail "an out-of-bounds legacy value was left in the inbox: $bad"
    [ ! -e "$state/.t1.inbox-ring-state" ] || fail "an out-of-bounds legacy value was carried over: $bad"
  done
  pass "inbox: legacy marks are ignored for sandboxed tasks and bounded when carried"
}

# A mark a concurrent writer publishes while the legacy value is being read is
# newer than the legacy one, so the migration keeps it and drops the legacy file.
test_legacy_mark_never_replaces_a_concurrent_mark() {
  local state dir old new
  state="$TMP_ROOT/legacy-race/state"; mkdir -p "$state"
  old=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "old" fire-and-forget)
  new=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "new" fire-and-forget)
  dir="$state/t1.inbox"
  printf '%s\n' "${old##*/}" > "$dir/.retry-ring"
  # shellcheck disable=SC2016 # the single-quoted script expands in its own shell
  FM_STATE_OVERRIDE="$state" RACE_STATE="$state" RACE_REC="$new" timeout 10 bash -c '
    . "$1"
    eval "_orig$(declare -f _fm_task_inbox_read)"
    _fm_task_inbox_read() { _orig_fm_task_inbox_read "$@"; fm_task_inbox_mark_retry "$RACE_STATE" t1 "$RACE_REC"; }
    _fm_task_inbox_migrate_marks "$RACE_STATE" t1
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" || fail "the racing migration failed"
  [ "$(cat "$state/.t1.inbox-retry-ring")" = "${new##*/}" ] || fail "the migration replaced a newer retry mark"
  [ ! -e "$dir/.retry-ring" ] || fail "the superseded legacy mark was left in the inbox"
  [ -z "$(find "$state" -maxdepth 1 -name '.fm-task-inbox-write.*')" ] || fail "the migration left its temp file"
  pass "inbox: a migrated legacy mark never replaces a concurrently written mark"
}

test_fire_and_forget_records_never_enter_the_ladder() {
  local state fire tracked action
  state="$TMP_ROOT/fire-and-forget/state"; mkdir -p "$state"
  fire=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a fire-and-forget record entered the re-ring ladder: $action"
  tracked=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "tracked steer")
  age_path "$tracked"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "escalate $tracked 0" ] \
    || fail "a fire-and-forget record hid the later tracked steer: $action"
  [ -f "$fire" ] || fail "excluding fire-and-forget from escalation removed its durable record"
  pass "inbox: fire-and-forget records stay durable and outside the ladder"
}

test_fire_and_forget_retry_is_owed_once() {
  local state fire tracked action
  state="$TMP_ROOT/faf-retry/state"; mkdir -p "$state" "$TMP_ROOT/faf-retry/config"
  : > "$TMP_ROOT/faf-retry/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$TMP_ROOT/faf-retry/config"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  action=$(FM_TASK_INBOX_GRACE_SECS=3600 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a retry inside grace should be quiet, got: $action"
  age_path "$state/.t1.inbox-retry-ring"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "retry $fire" ] || fail "an aged retry mark should be due its ring, got: $action"
  # An ordinary record's ladder rings the same inbox, so the retry waits behind it.
  tracked=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "tracked steer")
  age_path "$tracked"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $tracked" ] || fail "a pending ordinary record should own the ring, got: $action"
  mv "$tracked" "$state/t1.inbox/handled/"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "retry $fire" ] || fail "the retry should resume once the ordinary record is handled, got: $action"
  # Once spent, the record is quiet for good: no second retry and no escalation.
  inbox_lib "$state" fm_task_inbox_clear_retry "$state" t1 "$fire"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a spent retry rang or escalated again: $action"
  # An acknowledged record drops its mark.
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/.t1.inbox-retry-ring"
  mv "$fire" "$state/t1.inbox/handled/"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an acknowledged record's retry should be dropped, got: $action"
  [ ! -e "$state/.t1.inbox-retry-ring" ] || fail "an acknowledged record kept its retry mark"
  unset FM_CONFIG_OVERRIDE
  pass "inbox: a fire-and-forget record whose ring did not land is owed exactly one retry"
}

# A retry mark is ignored while config/wait-no-turns is absent.
test_fire_and_forget_retry_is_quiet_without_the_flag() {
  local state fire action
  state="$TMP_ROOT/faf-retry-off/state"; mkdir -p "$state" "$TMP_ROOT/faf-retry-off/config"
  export FM_CONFIG_OVERRIDE="$TMP_ROOT/faf-retry-off/config"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/.t1.inbox-retry-ring"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an absent flag still owed a retry ring, got: $action"
  [ -e "$state/.t1.inbox-retry-ring" ] || fail "an absent flag removed a retry mark it should have left"
  unset FM_CONFIG_OVERRIDE
  pass "inbox: without config/wait-no-turns a fire-and-forget retry mark stays quiet"
}

test_ring_ladder_policy() {
  local state rec action
  state="$TMP_ROOT/ladder/state"; mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "do the thing")
  # Within grace: quiet.
  action=$(FM_TASK_INBOX_GRACE_SECS=3600 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a fresh unhandled message inside grace should be quiet, got: $action"
  # Past grace: one ring is due.
  age_path "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $rec" ] || fail "an aged unhandled message should be due a ring, got: $action"
  # A just-recorded ring holds the spacing: quiet until another grace elapses.
  inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a ring within the spacing window should be quiet, got: $action"
  # Backdate the ladder: the next ring becomes due, and at the budget the
  # action turns into a single escalation.
  printf '001.msg\t1\t100\n' > "$state/.t1.inbox-ring-state"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $rec" ] || fail "an aged ladder should ring again, got: $action"
  printf '001.msg\t3\t100\n' > "$state/.t1.inbox-ring-state"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "escalate $rec 3" ] || fail "a spent ring budget should escalate, got: $action"
  # Escalation fires at most once per message.
  inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an escalated message should stay quiet for recovery, got: $action"
  # The acknowledgement resets the ladder: the next message starts fresh.
  mv "$rec" "$state/t1.inbox/handled/"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a handled inbox should be quiet, got: $action"
  [ ! -e "$state/.t1.inbox-escalated" ] || fail "the ack should clear the escalation marker"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "next thing")
  age_path "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $rec" ] || fail "the next message should start a fresh ladder, got: $action"
  pass "inbox: the re-ring ladder paces by grace, escalates once, and resets on ack"
}

setup_watch_case() {  # <name> -> echoes case dir; state in <dir>/state
  local name=$1 dir
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/state"
  make_watch_stubs "$dir" >/dev/null
  fm_write_meta "$dir/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=grok"
  printf '%s\n' "$dir"
}

idle_capture() {  # <dir>
  printf '╭────╮\n│    │\n╰────╯\n' > "$1/idle.capture"
  printf '%s\n' "$1/idle.capture"
}

test_watcher_rerings_idle_pane_quietly() {
  local dir state out log pid rec
  dir=$(setup_watch_case rering)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  local i=0
  while [ "$i" -lt 100 ]; do
    grep -qF 'Firstmate instruction waiting' "$log" 2>/dev/null && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your 't1.inbox' steering inbox" "$log" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never re-rang the doorbell:"$'\n'"$(cat "$log")"; }
  kill -0 "$pid" 2>/dev/null \
    || fail "a healthy re-ring must not wake firstmate (watcher exited):"$'\n'"$(cat "$out")"
  [ ! -s "$state/.wake-queue" ] \
    || { kill "$pid" 2>/dev/null; fail "a healthy re-ring queued a wake:"$'\n'"$(cat "$state/.wake-queue")"; }
  # The acknowledgement silences the ladder: no further doorbells after the mv.
  mv "$rec" "$state/t1.inbox/handled/"
  sleep 2.5
  : > "$log"
  sleep 2.5
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ ! -s "$log" ] || fail "the watcher kept ringing after the ack:"$'\n'"$(cat "$log")"
  pass "watcher: an unhandled aged message on an idle pane re-rings without waking firstmate, and the ack silences it"
}

# A fresh process for each check proves the busy budget survives watcher restarts.
busy_steer_check() {  # <case-dir> [capture] [busy-max] [busy-turn-max-secs]
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_SEND_LOG="$1/send.log" \
    FM_CONFIG_OVERRIDE="$1/config" \
    FM_FAKE_TMUX_CAPTURE="${2:-$1/busy.capture}" FM_BUSY_REGEX=BUSYTOKEN \
    FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_BUSY_MAX="${3-2}" \
    FM_BUSY_TURN_MAX_SECS="${4-}" \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$1/check.out" 2>&1
}

busy_case() {
  local dir rec
  dir=$(setup_watch_case "$1")
  printf 'some output\nBUSYTOKEN active\n' > "$dir/busy.capture"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "please continue")
  age_path "$rec"
  printf '%s' "$dir"
}

test_watcher_waits_on_busy_pane() {
  local dir wakes
  dir=$(busy_case busywait)
  mkdir -p "$dir/config"
  busy_steer_check "$dir" "" ''
  [ ! -s "$dir/state/.wake-queue" ] || fail "first busy deferral must wait"
  busy_steer_check "$dir" "" ''
  grep -q 'stuck-busy after 2 consecutive busy-deferred due doorbells' "$dir/state/.wake-queue" \
    || fail "without the flag, two busy deferrals did not escalate across watcher restart"
  [ ! -s "$dir/send.log" ] || fail "busy escalation typed into the pane"
  wakes=$(wc -l < "$dir/state/.wake-queue")
  busy_steer_check "$dir" "" ''
  [ "$(wc -l < "$dir/state/.wake-queue")" = "$wakes" ] || fail "busy escalation repeated"
  [ -f "$dir/state/t1.inbox/001.msg" ] || fail "busy escalation lost the steer"
  pass "watcher: busy deferrals survive restart, escalate once at the bound, and never type"
}

test_watcher_busy_bound_poll_loop() {
  local dir state pid i count=0
  dir=$(busy_case busy-bound-loop)
  state="$dir/state"
  mkdir -p "$dir/config"
  : > "$dir/config/task-inbox-busy-bound"
  watch_bg "$state" "$dir/fakebin" "$dir/watch.out" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_FAKE_TMUX_CAPTURE="$dir/busy.capture" \
    FM_BUSY_REGEX=BUSYTOKEN FM_BUSY_TURN_MAX_SECS=3600 FM_SEND_LOG="$dir/send.log"
  pid=$!
  for ((i=0; i<200; i++)); do
    count=$(cut -f2 "$state/.t1.inbox-busy-state" 2>/dev/null || true)
    [ "${count:-0}" -lt 2 ] || break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
  [ "${count:-0}" -ge 2 ] || fail "watcher did not defer two due doorbells"
  [ ! -s "$state/.wake-queue" ] || fail "watcher poll loop escalated before the busy time bound"
  printf '001.msg\t%s\t%s\n' "$count" "$(( $(date +%s) - 3601 ))" > "$state/.t1.inbox-busy-state"
  watch_bg "$state" "$dir/fakebin" "$dir/watch.out" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_CONFIG_OVERRIDE="$dir/config" FM_FAKE_TMUX_CAPTURE="$dir/busy.capture" \
    FM_BUSY_REGEX=BUSYTOKEN FM_BUSY_TURN_MAX_SECS=3600 FM_SEND_LOG="$dir/send.log"
  pid=$!
  wait_watcher_gone "$pid" 200 || { kill "$pid" 2>/dev/null; fail "watcher did not surface the expired busy run"; }
  wait "$pid" 2>/dev/null || true
  grep -q 'stuck-busy after [0-9]*s and .*consecutive busy-deferred due doorbells' "$state/.wake-queue" \
    || fail "watcher lost the busy time or deferral count"
  [ "$(wc -l < "$state/.wake-queue" | tr -d ' ')" = 1 ] || fail "watcher did not queue exactly one busy-bound alert"
  [ ! -s "$dir/send.log" ] || fail "watcher typed into the busy pane"
  pass "watcher: executable poll loop defers a busy steer and resumes its durable bound after restart"
}

test_watcher_busy_time_bound() {  # [time-bound override] [busy-max]
  local dir real_date check bound=${1:-3600}
  dir=$(busy_case "busy-time-bound-$bound")
  mkdir -p "$dir/config"
  : > "$dir/config/task-inbox-busy-bound"
  real_date=$(command -v date)
  cat > "$dir/fakebin/date" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = +%s ]; then
  cat "$dir/now"
else
  exec "$real_date" "\$@"
fi
SH
  chmod +x "$dir/fakebin/date"
  printf '2000000000\n' > "$dir/now"
  busy_steer_check "$dir" "" "${2-2}" "${1-}"
  printf '%s\n' "$((2000000000 + bound - 1))" > "$dir/now"
  for check in 1 2; do
    busy_steer_check "$dir" "" "${2-2}" "${1-}"
    [ ! -s "$dir/state/.wake-queue" ] || fail "opted-in busy steer escalated before the ${bound}s bound"
  done
  printf '%s\n' "$((2000000000 + bound))" > "$dir/now"
  busy_steer_check "$dir" "" "${2-2}" "${1-}"
  grep -q "stuck-busy after ${bound}s.*4 consecutive busy-deferred due doorbells" "$dir/state/.wake-queue" \
    || fail "opted-in busy steer did not report elapsed time and deferrals at the bound"
  busy_steer_check "$dir" "" "${2-2}" "${1-}"
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "busy time bound repeated escalation"
  [ ! -s "$dir/send.log" ] || fail "busy time bound typed into the pane"
  [ -f "$dir/state/t1.inbox/001.msg" ] || fail "busy time bound lost the unread steer"
  pass "watcher: opted-in busy steer survives restarts silently until the time bound, then escalates once"
}

test_watcher_busy_time_bound_unreadable() {
  local dir
  dir=$(busy_case busy-time-unreadable)
  mkdir -p "$dir/config"
  : > "$dir/config/task-inbox-busy-bound"
  busy_steer_check "$dir" "" 99 1h
  grep -q 'stuck-busy' "$dir/state/.wake-queue" 2>/dev/null \
    || fail "a non-numeric busy time bound silenced the stuck-busy alert"
  busy_steer_check "$dir" "" 99 1h
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "unreadable busy time bound repeated escalation"
  pass "watcher: an opted-in busy steer with a non-numeric time bound alerts once instead of never"
}

test_watcher_busy_time_legacy_record() {
  local dir since before after old_since
  dir=$(busy_case busy-time-legacy)
  mkdir -p "$dir/config"
  : > "$dir/config/task-inbox-busy-bound"
  for old_since in '' invalid 0 9999999999 99999999999999999999999; do
    printf '001.msg\t1\t%s\n' "$old_since" > "$dir/state/.t1.inbox-busy-state"
    before=$(date +%s)
    busy_steer_check "$dir"
    after=$(date +%s)
    [ ! -s "$dir/state/.wake-queue" ] || fail "legacy or invalid busy start escalated immediately"
    since=$(cut -f3 "$dir/state/.t1.inbox-busy-state")
    [ "$since" -ge "$before" ] && [ "$since" -le "$after" ] || fail "busy start was not initialized durably"
    [ "$(cut -f2 "$dir/state/.t1.inbox-busy-state")" = 2 ] || fail "initializing the busy start reset its count"
  done
  pass "watcher: legacy or invalid busy timestamps start a durable time bound without resetting the count"
}

test_watcher_busy_budget_resets_on_ring_and_ack() {
  local dir rec mode=${1:-count}
  dir=$(busy_case "busy-reset-$mode")
  if [ "$mode" = time ]; then
    mkdir -p "$dir/config"
    : > "$dir/config/task-inbox-busy-bound"
  fi
  busy_steer_check "$dir"
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -q 'Firstmate instruction waiting' "$dir/send.log" || fail "idle transition did not ring"
  [ ! -e "$dir/state/.t1.inbox-busy-state" ] || fail "idle transition retained the busy record"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "delivered ring did not reset busy budget"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "next steer")
  # An acknowledged predecessor must not donate an expired time bound.
  printf '001.msg\t1\t1\n' > "$dir/state/.t1.inbox-busy-state"
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "ack did not reset busy budget for already queued successor"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  busy_steer_check "$dir"
  [ ! -e "$dir/state/.t1.inbox-busy-state" ] || fail "empty inbox retained busy budget"
  pass "watcher: delivery and acknowledgement reset the durable busy $mode budget"
}

test_watcher_busy_bookkeeping_failure_surfaces() {
  local dir
  dir=$(busy_case busy-unwritable)
  mkdir "$dir/state/.t1.inbox-busy-state"
  busy_steer_check "$dir"
  grep -q 'bookkeeping unwritable' "$dir/state/.wake-queue" \
    || fail "unwritable busy budget silently deferred forever"
  [ ! -s "$dir/send.log" ] || fail "bookkeeping failure typed into busy pane"
  pass "watcher: unwritable busy bookkeeping surfaces without typing"
}

# Fail only the busy-state unlink, leaving reads and escalation-marker writes
# available. Unlike directory permissions, this fault also works as root in CI.
block_busy_reset() {  # <case-dir>
  local real_rm
  real_rm=$(command -v rm)
  cat > "$1/fakebin/rm" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in */.t1.inbox-busy-state) exit 1 ;; esac
done
exec "$real_rm" "\$@"
SH
  chmod +x "$1/fakebin/rm"
}

test_watcher_successor_busy_reset_failure_surfaces() {
  local mode=$1 dir rec check capture
  dir=$(busy_case "successor-reset-failure-$mode")
  busy_steer_check "$dir"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "queued successor")
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  block_busy_reset "$dir"
  capture=$(idle_capture "$dir")
  [ "$mode" != busy ] || capture="$dir/busy.capture"
  for check in 1 2 3; do
    busy_steer_check "$dir" "$capture"
    if [ "$mode" = busy ] && [ "$check" = 1 ]; then
      [ ! -s "$dir/state/.wake-queue" ] || fail "successor inherited its predecessor's busy count"
      continue
    fi
    [ "$(wc -l < "$dir/state/.wake-queue" 2>/dev/null | tr -d ' ')" = 1 ] \
      || fail "$mode successor must surface once, including check $check"
  done
  [ "$(cat "$dir/state/.t1.inbox-escalated")" = "${rec##*/}" ] \
    || fail "reset failure did not mark the successor as escalated"
  case "$mode" in
    idle)
      grep -q 'steering-inbox busy bookkeeping unwritable' "$dir/state/.wake-queue" || fail "successor lost the reset failure reason"
      [ "$(cut -f1 "$dir/state/.t1.inbox-busy-state")" = 001.msg ] || fail "successor fixture did not retain predecessor state"
      ;;
    busy)
      grep -q 'stuck-busy after 2 consecutive' "$dir/state/.wake-queue" || fail "successor did not get its own busy budget"
      ;;
  esac
  [ ! -s "$dir/send.log" ] || fail "reset failure tried delivery before reporting the error"
  [ -f "$rec" ] || fail "reset failure lost the queued successor"
  pass "watcher: $mode successor surfaces once despite unremovable predecessor bookkeeping"
}

test_watcher_nonbusy_reset_failure_escalates_once() {
  local mode=$1 dir rec capture check
  dir=$(busy_case "reset-failure-$mode")
  rec="$dir/state/t1.inbox/001.msg"
  busy_steer_check "$dir"
  block_busy_reset "$dir"
  capture=$(idle_capture "$dir")
  if [ "$mode" = protected ]; then
    printf '╭──────────────────╮\n│ captain draft    │\n╰──────────────────╯\n' > "$capture"
  fi
  for check in 1 2 3; do
    busy_steer_check "$dir" "$capture"
    [ "$(grep -c 'steering-inbox busy bookkeeping unwritable' "$dir/state/.wake-queue" 2>/dev/null)" = 1 ] \
      || fail "$mode reset failure repeated or lost its wake on check $check"
  done
  [ "$(cat "$dir/state/.t1.inbox-escalated")" = 001.msg ] || fail "$mode reset failure was not marked escalated"
  [ ! -s "$dir/send.log" ] || fail "$mode reset failure typed into the pane"
  [ -f "$rec" ] || fail "$mode reset failure lost the unhandled instruction"
  # The marker belongs to this record, not the next one after repair and ack.
  rm "$dir/fakebin/rm"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "after repair")
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -q 'Firstmate instruction waiting' "$dir/send.log" || fail "$mode repair did not restore delivery"
  [ "$(cut -f1 "$dir/state/.t1.inbox-ring-state")" = "${rec##*/}" ] || fail "$mode repair lost the delivery ladder"
  pass "watcher: persistent $mode busy-reset failure escalates once and later instructions still deliver"
}

test_watcher_busy_limit_validation() {
  local limit=$1 expected=$2 dir check
  dir=$(busy_case "busy-limit-$limit")
  for ((check=1; check<expected; check++)); do
    busy_steer_check "$dir" "$dir/busy.capture" "$limit"
    [ ! -s "$dir/state/.wake-queue" ] || fail "busy limit '$limit' escalated early at $check"
  done
  busy_steer_check "$dir" "$dir/busy.capture" "$limit"
  grep -q "stuck-busy after $expected consecutive" "$dir/state/.wake-queue" 2>/dev/null \
    || fail "busy limit '$limit' did not escalate at $expected"
  busy_steer_check "$dir" "$dir/busy.capture" "$limit"
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "busy limit '$limit' repeated escalation"
  [ ! -s "$dir/send.log" ] || fail "busy limit '$limit' typed into the pane"
  pass "watcher: busy limit '$limit' escalates exactly once at $expected"
}

test_watcher_retry_ignores_busy_reset_failure() {
  local dir rec check
  dir=$(busy_case retry-reset-failure)
  busy_steer_check "$dir"
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "one-shot steer" fire-and-forget)
  inbox_lib "$dir/state" fm_task_inbox_mark_retry "$dir/state" t1 "$rec"
  block_busy_reset "$dir"
  for check in 1 2 3; do
    FM_CONFIG_OVERRIDE="$dir/config" busy_steer_check "$dir" "$(idle_capture "$dir")"
    [ ! -s "$dir/state/.wake-queue" ] || fail "fire-and-forget retry escalated a busy reset failure on check $check"
  done
  [ "$(grep -c 'Firstmate instruction waiting' "$dir/send.log")" = 1 ] || fail "fire-and-forget retry did not ring exactly once"
  [ ! -e "$dir/state/.t1.inbox-retry-ring" ] || fail "fire-and-forget retry kept its retry mark"
  [ ! -e "$dir/state/.t1.inbox-escalated" ] || fail "fire-and-forget retry entered escalation"
  [ -f "$rec" ] || fail "fire-and-forget retry lost its instruction"
  pass "watcher: unremovable obsolete busy state does not block or escalate a fire-and-forget retry"
}

test_watcher_successor_escalation_stays_quiet() {
  local mode=$1 dir rec agent='' missing=0 check
  dir=$(busy_case "successor-$mode")
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -q 'Firstmate instruction waiting' "$dir/send.log" || fail "predecessor did not ring"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "queued successor")
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  case "$mode" in
    busy)
      busy_steer_check "$dir"
      [ ! -s "$dir/state/.wake-queue" ] || fail "successor escalated on its first busy check"
      ;;
    dead) agent=zsh ;;
    missing) missing=1 ;;
    unwritable) mkdir "$dir/state/.t1.inbox-busy-state" ;;
  esac
  FM_FAKE_TMUX_AGENT="$agent" FM_FAKE_TMUX_MISSING="$missing" busy_steer_check "$dir"
  grep -qF "$rec" "$dir/state/.wake-queue" || fail "$mode successor did not escalate"
  for check in 1 2 3; do
    FM_FAKE_TMUX_AGENT="$agent" FM_FAKE_TMUX_MISSING="$missing" busy_steer_check "$dir"
    [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] \
      || fail "$mode successor escalation repeated on check $check with stale predecessor ring history"
  done
  [ "$(cut -f1 "$dir/state/.t1.inbox-ring-state")" = 001.msg ] \
    || fail "$mode successor changed the predecessor's delivery history"
  [ "$(wc -l < "$dir/send.log" | tr -d ' ')" = 1 ] || fail "$mode successor was typed into"
  [ -f "$rec" ] || fail "$mode successor lost its unhandled instruction"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "next instruction")
  [ "$(FM_TASK_INBOX_GRACE_SECS=0 inbox_lib "$dir/state" fm_task_inbox_due_action "$dir/state" t1)" = "ring $rec" ] \
    || fail "$mode successor escalation suppressed the next instruction"
  pass "watcher: $mode successor escalates once despite stale predecessor ring history"
}

test_watcher_nonbusy_attempt_resets_busy_streak() {
  local mode=$1 dir capture send_fail=0
  dir=$(busy_case "busy-reset-$mode")
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "$mode first busy check escalated"
  capture=$(idle_capture "$dir")
  case "$mode" in
    protected)
      printf '╭──────────────────╮\n│ captain draft    │\n╰──────────────────╯\n' > "$capture"
      ;;
    failed) send_fail=1 ;;
  esac
  FM_FAKE_TMUX_SEND_FAIL="$send_fail" busy_steer_check "$dir" "$capture"
  case "$mode" in
    protected) [ ! -s "$dir/send.log" ] || fail "protected composer was typed into" ;;
    failed) grep -q '^send failed$' "$dir/send.log" || fail "delivery failure was not exercised" ;;
  esac
  [ "$(cut -f2 "$dir/state/.t1.inbox-ring-state")" = 1 ] \
    || fail "$mode delivery did not consume one ordinary attempt"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "$mode non-busy delivery did not reset the busy streak"
  busy_steer_check "$dir"
  grep -q 'stuck-busy after 2 consecutive' "$dir/state/.wake-queue" \
    || fail "$mode fresh busy streak did not escalate at the bound"
  [ "$(cut -f2 "$dir/state/.t1.inbox-ring-state")" = 1 ] \
    || fail "$mode busy checks changed the ordinary attempt ladder"
  [ -f "$dir/state/t1.inbox/001.msg" ] || fail "$mode lost the unhandled instruction"
  pass "watcher: a non-busy $mode delivery breaks the busy streak and preserves the attempt ladder"
}

test_report_read_refuses_a_swapped_symlink_fifo_and_directory() {
  local dir rc out
  dir="$TMP_ROOT/report-read"
  mkdir -p "$dir"
  printf 'host secret\n' > "$dir/secret"
  printf 'line one\nno trailing newline' > "$dir/report.md"
  [ "$(timeout 10 "$ROOT/bin/fm-report-read.sh" "$dir/report.md" | od -An -c)" = "$(od -An -c < "$dir/report.md")" ] \
    || fail "fm-report-read.sh did not print a regular report byte-exact"
  [ -f "$dir/report.md" ] && [ ! -L "$dir/report.md" ] || fail "setup: report.md is not a regular file"
  ln -s "$dir/secret" "$dir/swap"
  mv -f "$dir/swap" "$dir/report.md"
  set +e
  out=$(timeout 10 "$ROOT/bin/fm-report-read.sh" "$dir/report.md" 2>/dev/null)
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "a symlink swapped in after the regular-file check was not refused (rc=$rc)"
  case "$out" in *'host secret'*) fail "fm-report-read.sh followed a symlink to a host file" ;; esac
  rm -f "$dir/report.md"
  mkfifo "$dir/report.md"
  set +e; timeout 10 "$ROOT/bin/fm-report-read.sh" "$dir/report.md" >/dev/null 2>&1; rc=$?; set -e
  [ "$rc" -eq 1 ] || fail "a FIFO report was not refused promptly (rc=$rc)"
  rm -f "$dir/report.md"
  mkdir "$dir/report.md"
  set +e; timeout 10 "$ROOT/bin/fm-report-read.sh" "$dir/report.md" >/dev/null 2>&1; rc=$?; set -e
  [ "$rc" -eq 1 ] || fail "a directory report was not refused (rc=$rc)"
  pass "fm-report-read.sh prints a regular report byte-exact and refuses a swapped-in symlink, a FIFO and a directory"
}

test_watcher_quiet_on_healthy_inbox() {
  local dir state out log pid
  dir=$(setup_watch_case healthy)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  mkdir -p "$state/t1.inbox/handled"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  sleep 4
  kill -0 "$pid" 2>/dev/null || fail "the watcher exited on a healthy empty inbox:"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ ! -s "$log" ] || fail "an empty inbox rang a doorbell:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] || fail "an empty inbox queued a wake:"$'\n'"$(cat "$state/.wake-queue")"
  pass "watcher: a healthy or empty inbox stays completely silent"
}

test_watcher_ack_silences_unwritable_ladder() {
  local dir state out log pid rec rings i=0
  dir=$(setup_watch_case ack-unwritable-ladder)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  mkdir "$state/.t1.inbox-ring-state"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_ACK_RECORD="$rec" FM_TASK_INBOX_RING_MAX=99
  pid=$!
  while [ "$i" -lt 100 ]; do
    [ -f "$state/t1.inbox/handled/001.msg" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  [ -f "$state/t1.inbox/handled/001.msg" ] \
    || { kill "$pid" 2>/dev/null; fail "the doorbell stub did not acknowledge the record"; }
  sleep 2
  kill -0 "$pid" 2>/dev/null \
    || fail "the watcher escalated ladder failure after the record was acknowledged:"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "acknowledgement should silence retries, got $rings doorbells:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] \
    || fail "an acknowledged record queued a bookkeeping wake:"$'\n'"$(cat "$state/.wake-queue")"
  pass "watcher: acknowledgement silences an unwritable ladder without a stale wake"
}

test_watcher_surfaces_unwritable_ladder() {
  local dir state out log pid rec rings wakes
  dir=$(setup_watch_case unwritable-ladder)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  mkdir "$state/.t1.inbox-ring-state"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher silently retried with unwritable ladder bookkeeping"; }
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected one doorbell before the bookkeeping wake, got $rings:"$'\n'"$(cat "$log")"
  wakes=$(grep -cF 'steering-inbox ladder bookkeeping unwritable' "$state/.wake-queue" || true)
  [ "$wakes" = 1 ] \
    || fail "expected exactly one bookkeeping-unwritable stale wake, got $wakes:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF "$state/.t1.inbox-ring-state cannot be written" "$state/.wake-queue" \
    || fail "the stale wake did not identify the unwritable ladder:"$'\n'"$(cat "$state/.wake-queue")"
  [ -f "$rec" ] || fail "the unhandled record disappeared during bookkeeping failure"
  grep -qF 'stale:' "$out" \
    || fail "the watcher should exit through the ordinary stale wake:"$'\n'"$(cat "$out")"
  pass "watcher: unwritable ladder bookkeeping surfaces a stale wake after the doorbell"
}

test_watcher_pays_fire_and_forget_retry_once() {
  local dir state out log pid fire rings i=0
  dir=$(setup_watch_case faf-retry)
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/.t1.inbox-retry-ring"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_CONFIG_OVERRIDE="$dir/config" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=1
  pid=$!
  while [ "$i" -lt 100 ]; do
    grep -qF 'Firstmate instruction waiting' "$log" 2>/dev/null && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  sleep 3
  kill -0 "$pid" 2>/dev/null \
    || fail "a fire-and-forget retry must not wake firstmate (watcher exited):"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected exactly one retry ring, got $rings:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] || fail "a fire-and-forget retry queued a wake:"$'\n'"$(cat "$state/.wake-queue")"
  [ ! -e "$state/.t1.inbox-retry-ring" ] || fail "the watcher did not spend the retry mark"
  [ ! -e "$state/.t1.inbox-ring-state" ] || fail "a fire-and-forget retry entered the re-ring ladder"
  [ -f "$fire" ] || fail "the retry ring removed the durable record"
  pass "watcher: a fire-and-forget record's owed retry rings exactly once and never escalates"
}

# One watcher inbox check against an idle pane, through the production watcher
# functions, so a status log the case writes is not also read as a wake.
steer_check_once() {  # <case-dir>
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_SEND_LOG="$1/send.log" \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$1")" FM_TASK_INBOX_GRACE_SECS=1 \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" >/dev/null 2>&1
}

test_watcher_holds_retry_while_the_worker_decides() {
  local dir state log fire rings
  dir=$(setup_watch_case faf-retry-decision)
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$dir/config"
  state="$dir/state"; log="$dir/send.log"; : > "$log"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/.t1.inbox-retry-ring"
  printf 'needs-decision [key=pick]: ship alpha or beta?\n' > "$state/t1.status"
  steer_check_once "$dir"
  steer_check_once "$dir"
  [ ! -s "$log" ] || fail "the retry rang a worker waiting on its own decision:"$'\n'"$(cat "$log")"
  [ -e "$state/.t1.inbox-retry-ring" ] || fail "the held retry lost its mark"

  printf 'resolved [key=pick]: alpha\n' >> "$state/t1.status"
  steer_check_once "$dir"
  steer_check_once "$dir"
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected exactly one retry ring once the decision closed, got $rings:"$'\n'"$(cat "$log")"
  [ ! -e "$state/.t1.inbox-retry-ring" ] || fail "the watcher did not spend the retry mark"
  unset FM_CONFIG_OVERRIDE
  pass "watcher: a fire-and-forget retry waits out the worker's own decision, then rings once"
}

test_watcher_retry_keeps_a_newer_mark() {
  local dir state log fire newer rings
  dir=$(setup_watch_case faf-retry-newer)
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$dir/config"
  state="$dir/state"; log="$dir/send.log"; : > "$log"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/.t1.inbox-retry-ring"
  newer=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "newer steer" fire-and-forget)
  FM_RING_MARKS_RETRY="$newer" steer_check_once "$dir"
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected the owed retry to ring once, got $rings:"$'\n'"$(cat "$log")"
  [ "$(cat "$state/.t1.inbox-retry-ring" 2>/dev/null)" = "${newer##*/}" ] \
    || fail "the spent retry removed a newer record's mark written during its ring"
  age_path "$state/.t1.inbox-retry-ring"
  steer_check_once "$dir"
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 2 ] || fail "the newer record's retry did not ring, got $rings:"$'\n'"$(cat "$log")"
  [ ! -e "$state/.t1.inbox-retry-ring" ] || fail "the watcher did not spend the newer retry mark"
  unset FM_CONFIG_OVERRIDE
  pass "watcher: spending a retry keeps a newer record's mark written during its ring"
}

test_watcher_escalates_once_after_budget() {
  local dir state out log pid rec rings
  dir=$(setup_watch_case escalate)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=1
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never escalated a spent ring budget"; }
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected exactly 1 doorbell before escalation, got $rings:"$'\n'"$(cat "$log")"
  grep -qF 'unread firstmate instruction' "$state/.wake-queue" \
    || fail "the escalation should queue a stale wake naming the unread instruction:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF "$rec" "$state/.wake-queue" \
    || fail "the stale wake should name the record path:"$'\n'"$(cat "$state/.wake-queue")"
  [ "$(grep -cF 'unread firstmate instruction' "$state/.wake-queue")" = 1 ] \
    || fail "the escalation must fire exactly once:"$'\n'"$(cat "$state/.wake-queue")"
  grep -qF 'stale:' "$out" || fail "the watcher should exit through the ordinary stale wake:"$'\n'"$(cat "$out")"
  pass "watcher: a spent ring budget emits exactly one ordinary stale wake for recovery"
}

test_watcher_dead_pane_escalates_once_without_ringing() {
  local dir state out log pid rec
  dir=$(setup_watch_case dead-pane)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_FAKE_TMUX_AGENT=zsh FM_TASK_INBOX_RING_MAX=99
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never surfaced a dead pane's unhandled instruction"; }
  [ ! -s "$log" ] || fail "a dead pane was typed into:"$'\n'"$(cat "$log")"
  [ "$(grep -cF 'unread firstmate instruction' "$state/.wake-queue" 2>/dev/null || true)" = 1 ] \
    || fail "a dead pane should surface exactly one stale wake:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF "agent has exited" "$state/.wake-queue" \
    || fail "the stale wake should say the agent has exited:"$'\n'"$(cat "$state/.wake-queue")"
  grep -qF "$rec" "$state/.wake-queue" || fail "the stale wake should name the record path"
  [ -f "$rec" ] || fail "the durable record must survive for recovery"
  [ "$(cat "$state/.t1.inbox-escalated")" = "${rec##*/}" ] \
    || fail "the escalation marker should suppress further surfacing of this record"
  [ ! -e "$state/.t1.inbox-ring-state" ] || fail "a dead pane must not enter the re-ring ladder"
  # The ladder is capped: nothing further is due for this record, so no later
  # poll rings the dead pane or queues a second wake.
  [ "$(inbox_lib "$state" fm_task_inbox_due_action "$state" t1)" = quiet ] \
    || fail "a dead pane already surfaced must be quiet on later polls"
  pass "watcher: a positively dead pane is never typed into and surfaces exactly one stale wake"
}

test_watcher_dead_pane_ignores_stale_busy_state() {
  local dir state out log pid rec
  dir=$(setup_watch_case dead-pane-busy)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  printf 'some output\nBUSYTOKEN active\n' > "$dir/busy.capture"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$dir/busy.capture" \
    FM_FAKE_TMUX_AGENT=zsh FM_BUSY_REGEX=BUSYTOKEN FM_TASK_INBOX_RING_MAX=99
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "stale busy state hid a dead pane's unhandled instruction"; }
  [ ! -s "$log" ] || fail "a busy-marked dead pane was typed into:"$'\n'"$(cat "$log")"
  [ "$(grep -cF 'unread firstmate instruction' "$state/.wake-queue" 2>/dev/null || true)" = 1 ] \
    || fail "a busy-marked dead pane should surface exactly once:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  [ -f "$rec" ] || fail "the durable record must survive stale busy-state recovery"
  [ "$(cat "$state/.t1.inbox-escalated")" = "${rec##*/}" ] \
    || fail "stale busy-state recovery should suppress repeated surfacing"
  pass "watcher: dead-pane recovery overrides stale busy state"
}

test_write_is_durable_and_exact
test_doorbell_is_a_shell_noop
test_doorbell_rejects_terminal_controls
test_ring_skips_dead_agent
test_ring_submits_its_own_stuck_doorbell
test_ring_stuck_doorbell_needs_native_and_recorded_busy
test_herdr_ring_submits_its_own_truncated_doorbell
test_idempotent_write_dedups_exact_body
test_idempotent_write_prefilters_history
test_idempotent_write_prefilter_preserves_exact_bodies
test_idempotent_write_prefilter_error_preserves_retry
test_idempotent_write_follows_ack_before_prefilter_open
test_idempotent_write_follows_concurrent_ack
test_handled_mv_dedups_by_sequence
test_concurrent_writers_never_clobber
test_writer_retries_after_a_vanished_lock_collision
test_ladder_writes_ignore_vanished_inbox
test_host_never_blocks_on_or_follows_planted_inbox_entries
test_legacy_inbox_marks_migrate_once
test_planted_legacy_marks_are_dropped_unread
test_legacy_marks_untrusted_values_are_not_carried
test_legacy_mark_never_replaces_a_concurrent_mark
test_fire_and_forget_records_never_enter_the_ladder
test_fire_and_forget_retry_is_owed_once
test_fire_and_forget_retry_is_quiet_without_the_flag
test_ring_ladder_policy
test_watcher_rerings_idle_pane_quietly
test_watcher_waits_on_busy_pane
test_watcher_busy_bound_poll_loop
test_watcher_busy_time_bound
test_watcher_busy_time_bound 60 99
test_watcher_busy_time_bound_unreadable
test_watcher_busy_time_legacy_record
test_watcher_busy_budget_resets_on_ring_and_ack
test_watcher_busy_budget_resets_on_ring_and_ack time
test_watcher_busy_bookkeeping_failure_surfaces
test_watcher_successor_busy_reset_failure_surfaces idle
test_watcher_successor_busy_reset_failure_surfaces busy
test_watcher_nonbusy_reset_failure_escalates_once idle
test_watcher_nonbusy_reset_failure_escalates_once protected
test_watcher_busy_limit_validation 999999999999999999999999999999 2
test_watcher_busy_limit_validation 1000000000 2
test_watcher_busy_limit_validation 0 2
test_watcher_busy_limit_validation 000 2
test_watcher_busy_limit_validation '' 2
test_watcher_busy_limit_validation invalid 2
test_watcher_busy_limit_validation 1 1
test_watcher_busy_limit_validation 3 3
test_watcher_retry_ignores_busy_reset_failure
test_watcher_successor_escalation_stays_quiet busy
test_watcher_successor_escalation_stays_quiet dead
test_watcher_successor_escalation_stays_quiet missing
test_watcher_successor_escalation_stays_quiet unwritable
test_watcher_nonbusy_attempt_resets_busy_streak protected
test_watcher_nonbusy_attempt_resets_busy_streak failed
test_report_read_refuses_a_swapped_symlink_fifo_and_directory
test_watcher_quiet_on_healthy_inbox
test_watcher_ack_silences_unwritable_ladder
test_watcher_surfaces_unwritable_ladder
test_watcher_pays_fire_and_forget_retry_once
test_watcher_holds_retry_while_the_worker_decides
test_watcher_retry_keeps_a_newer_mark
test_watcher_escalates_once_after_budget
test_watcher_dead_pane_escalates_once_without_ringing
test_watcher_dead_pane_ignores_stale_busy_state
