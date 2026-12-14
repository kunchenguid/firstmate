#!/usr/bin/env bash
# fm-control.sh: the agent lifecycle CONTROL plane.
#
# These tests pin the control plane's observable behavior hermetically - a
# stubbed session provider, no real agent - through the executable interface
# firstmate actually calls:
#   1. Adapter contract: every verified harness gets its own verified exit
#      command and interrupt key, delivered as bytes to the endpoint.
#   2. Backend capability: a backend that cannot deliver the harness's
#      interrupt key, and a backend with no recovery-grade agent-state
#      classifier, both refuse instead of acting blind.
#   3. Exact-id scoping: a window label, an explicit endpoint, an unknown id,
#      and a record bound to another task are all refused.
#   4. Verb allowlist: no arbitrary text, no raw keys, no resume.
#   5. Lifecycle states: busy interrupts first, idle does not, already-stopped
#      is idempotent success, and an agent that does not stop fails closed.
#   6. Marker non-regression: a control command to a kind=secondmate task
#      carries NO from-firstmate marker and opens no pending-reply expectation,
#      while fm-send's marking of the same task is untouched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-operational-input.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SEND="$ROOT/bin/fm-send.sh"
# fm_test_tmproot's own cleanup trap fires when its command substitution exits,
# so recreate the root before resolving it and clean it up from this file's trap.
TMP_ROOT=$(fm_test_tmproot fm-control)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
trap 'rm -rf "$TMP_ROOT"' EXIT

VERIFIED_HARNESSES="claude codex opencode pi pi-signed grok kimi cursor muse omp devin commandcode cortex"

# The expectation table, written out independently of the implementation so a
# silent change to either side shows up here. The fourth field is the composer
# clear that must FOLLOW the interrupt key, empty for every adapter that leaves
# its composer empty on cancel.
verified_adapter_contract() {  # <harness> -> exit command, interrupt key, repeat, clear key
  case "$1" in
    claude) printf '/exit\tEscape\t1\t\n' ;;
    codex) printf '/quit\tEscape\t1\t\n' ;;
    opencode) printf '/exit\tEscape\t2\t\n' ;;
    pi) printf '/quit\tEscape\t1\t\n' ;;
    pi-signed) printf '/quit\tEscape\t1\t\n' ;;
    omp) printf '/quit\tEscape\t1\t\n' ;;
    devin) printf '/quit\tEscape\t2\t\n' ;;
    commandcode|cortex) printf '/quit\tEscape\t1\t\n' ;;
    grok) printf '/exit\tC-c\t1\t\n' ;;
    kimi) printf '/exit\tEscape\t1\t\n' ;;
    cursor) printf '/exit\tEscape\t1\t\n' ;;
    muse) printf '/exit\tEscape\t1\tC-u\n' ;;
    *) return 1 ;;
  esac
}

# --- fake session provider --------------------------------------------------
#
# A tmux stub whose whole model is four files under $FM_FAKE_DIR:
#   command  the pane's foreground process name, which IS the agent-state
#            classifier's input (bin/backends/tmux.sh).
#   cwd      the pane's current path.
#   literal  every `send-keys -l` payload, one per line - exactly what was
#            typed into the composer.
#   keys     every named key send, one per line.
#   pane     optional capture-pane override, for an adapter whose busy verdict
#            is read from the rendered tail.
#   key-times  every named key with its wall-clock send time.
#   devin    optional Devin screen model, which capture-pane renders as the
#            rows devin 3000.11.1 draws: `running`, `armed`, `cancelled`,
#            `idle`, `primed`, or `picker`. Escape moves running->armed (the
#            `esc again` hint), armed->cancelled, primed (an idle agent whose
#            last Escape was a moment ago) ->picker, and picker->idle unless
#            FM_FAKE_DEVIN_PICKER_STUCK is set. Real sleeps apply while it
#            exists, so key-times carry the true gap between presses.
# Two transitions make it a lifecycle model rather than a recorder: a literal
# that is the harness's exit command flips `command` to a shell (the agent
# stopped), and a literal carrying a launch brief flips it to the value in
# `becomes` (a new agent came up). FM_FAKE_NEVER_DIES suppresses the first, so
# a stubborn agent can be tested too.
make_tmux_stub() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
# The rows devin 3000.11.1 renders for each modelled screen (live capture).
devin_screen() {  # <running|armed|cancelled|idle|picker>
  # The idle placeholder is dark truecolor text, as Devin draws it.
  local composer=$'❭ \e[38;2;124;124;124mAsk Devin to build features, fix bugs, or work on your code\e[0m'
  case "$1" in
    running|armed)
      printf ' ○ Running command\n │ $ sleep 30\n'
      if [ "$1" = armed ]; then
        printf '⢀⣀ Running tools · 6s (esc again to interrupt)\n'
      else
        printf '⢀⡄ Running tools · 6s (esc twice to interrupt)\n'
      fi
      composer='❭ Guide Devin while it works'
      ;;
    cancelled) printf ' ✗ Canceled due to user interrupt\n ✱ Canceled. What should Devin do?\n' ;;
    idle) printf ' done\n' ;;
    picker)
      printf ' done\nRevert to step:\n────\n/ Type to search\n────\n❭ Step 1\n  Append the line...\n'
      printf 'type search · ↑↓ select · ↵ revert · esc cancel\n'
      return 0
      ;;
  esac
  printf '──── (bypass permissions on) ─\n%s\n────\nSWE-2 Medium\n' "$composer"
}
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
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      printf '%s\n' "$payload" >> "$D/literal"
      if [ -z "${FM_FAKE_NEVER_DIES:-}" ] \
         && { [ "$payload" = /exit ] || [ "$payload" = /quit ]; }; then
        printf 'zsh' > "$D/command"
      fi
      case "$payload" in
        *'encode launch-brief'* | *'Firstmate operational input waiting: read'*) cat "$D/becomes" > "$D/command" ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
      printf '%s %s\n' "$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" "$payload" >> "$D/key-times"
      if [ "$payload" = Escape ] && [ -e "$D/composer-after-interrupt" ]; then
        if [ -s "$D/composer-after-interrupt" ]; then
          cat "$D/composer-after-interrupt" > "$D/composer"
        else
          rm -f "$D/composer"
        fi
      fi
      if [ "$payload" = Escape ] && [ -f "$D/pane-after-interrupt" ]; then
        cat "$D/pane-after-interrupt" > "$D/pane"
      fi
      if [ "$payload" = Escape ] && [ -f "$D/devin" ]; then
        case "$(cat "$D/devin")" in
          running) printf armed > "$D/devin" ;;
          armed) printf cancelled > "$D/devin" ;;
          primed) printf picker > "$D/devin" ;;
          picker) [ -n "${FM_FAKE_DEVIN_PICKER_STUCK:-}" ] || printf idle > "$D/devin" ;;
        esac
      fi
      if [ -n "${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" ] \
         && { [ "$payload" = Escape ] || [ "$payload" = C-c ]; }; then
        printf 'zsh' > "$D/command"
      fi
      if [ -n "${FM_FAKE_SECOND_CTRL_C_STOPS_AGENT:-}" ] && [ "$payload" = C-c ]; then
        if [ -e "$D/first-ctrl-c" ]; then
          printf 'zsh' > "$D/command"
        else
          : > "$D/first-ctrl-c"
        fi
      fi
      if [ "$payload" = Escape ] && [ -n "${FM_FAKE_MUSE_LOG:-}" ]; then
        if [ -n "${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" ]; then
          : > "$D/muse-ack-pending"
        else
          printf '%s\n' '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"terminal","terminal":"cancelled","reason":null}}}' >> "$FM_FAKE_MUSE_LOG"
        fi
      fi
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*)
          # A modelled Devin screen parks the cursor on its composer row.
          if [ -f "$D/devin" ]; then
            devin_screen "$(cat "$D/devin")" | awk '/^❭ /{ print NR - 1; exit }'
          else
            printf '1\n'
          fi
          exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    [ -z "${FM_FAKE_COMPOSER_READ_FAIL:-}" ] || exit 1
    if [ -f "$D/after-enter" ] && [ -f "$D/keys" ] && grep -qx Enter "$D/keys"; then
      # after-enter-late holds how many captures after Enter still show the
      # ordinary pane, for a screen that renders after the submit has read it.
      late=0
      [ ! -f "$D/after-enter-late" ] || late=$(cat "$D/after-enter-late")
      if [ "$late" -gt 0 ]; then
        printf '%s' "$((late - 1))" > "$D/after-enter-late"
      else
        cat "$D/after-enter"
        exit 0
      fi
    fi
    if [ -f "$D/devin" ]; then devin_screen "$(cat "$D/devin")"
    elif [ -f "$D/pane" ]; then cat "$D/pane"
    elif [ -s "$D/composer" ]; then printf '╭────╮\n│ %s  │\n╰────╯\n' "$(cat "$D/composer")"
    else printf '╭────╮\n│    │\n╰────╯\n'; fi
    exit 0 ;;
  list-windows)
    if [ -f "$D/windows" ]; then cat "$D/windows"; fi
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_FAKE_DIR/devin" ]; then exec /bin/sleep "$@"; fi
if [ -n "${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" ] \
   && [ -e "$FM_FAKE_DIR/muse-ack-pending" ]; then
  rm -f "$FM_FAKE_DIR/muse-ack-pending"
  printf 'zsh' > "$FM_FAKE_DIR/command"
  printf '%s\n' '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"terminal","terminal":"cancelled","reason":null}}}' >> "$FM_FAKE_MUSE_LOG"
fi
exit 0
SH
  chmod +x "$fb/sleep"
  printf '%s\n' "$fb"
}

# new_case <name> -> echoes a case dir holding home/, fake/, and fakebin.
new_case() {
  local dir="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'zsh' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  make_tmux_stub "$dir" >/dev/null
  printf '%s\n' "$dir"
}

# add_task <case-dir> <id> <harness> [kind] [backend] [window]
# Builds the task's worktree (a real git worktree so the relaunch checkpoint
# has something to account for), its brief, and its state/<id>.meta.
add_task() {
  local dir=$1 id=$2 harness=$3 kind=${4:-ship} backend=${5:-tmux}
  local window=${6:-fmses:fm-$id}
  local home="$dir/home" proj="$dir/proj-$id" wt="$dir/wt-$id"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  printf '# brief for %s\n' "$id" > "$home/data/$id/brief.md"
  {
    echo "window=$window"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$harness"
    echo "kind=$kind"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    [ "$backend" = tmux ] || echo "backend=$backend"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
}

# run_control <case-dir> <args...>: run fm-control against the case's home with
# the stubbed provider on PATH. Echoes combined output; returns its exit code.
run_control() {
  local dir=$1; shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_SETTLE_WAIT=0.05 \
    FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_FAKE_MUSE_LOG="${FM_FAKE_MUSE_LOG:-}" \
    FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK="${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" \
    FM_FAKE_INTERRUPT_STOPS_AGENT="${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" \
    FM_FAKE_SECOND_CTRL_C_STOPS_AGENT="${FM_FAKE_SECOND_CTRL_C_STOPS_AGENT:-}" \
    FM_FAKE_DEVIN_PICKER_STUCK="${FM_FAKE_DEVIN_PICKER_STUCK:-}" \
    FM_CONTROL_EXPECTED_SPAWN_GEN="${FM_CONTROL_EXPECTED_SPAWN_GEN:-}" \
    FM_CONTROL_REQUIRE_RECORD="${FM_CONTROL_REQUIRE_RECORD:-}" \
    FM_CONTROL_REQUIRE_TOKEN="${FM_CONTROL_REQUIRE_TOKEN:-}" \
    FM_TEST_ORCA_BOOT_EPOCH="${FM_TEST_ORCA_BOOT_EPOCH:-2000}" \
    "$CONTROL" "$@" 2>&1
}

alive_as() {  # <case-dir> <command-name>
  printf '%s' "$2" > "$1/fake/command"
}

literals() {  # <case-dir>
  cat "$1/fake/literal"
}

# Every named key EXCEPT Enter, which is submission mechanics shared with every
# text send rather than a control-plane key.
keys_sent() {  # <case-dir>
  grep -v '^Enter$' "$1/fake/keys" || true
}

# --- 1. adapter contract across every verified harness -----------------------

test_exit_types_each_harness_verified_command() {
  local dir out rc harness expected key repeat clear
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "exit-$harness")
    add_task "$dir" t1 "$harness"
    case "$harness" in
      cursor) alive_as "$dir" cursor-agent ;;
      commandcode) alive_as "$dir" command-code ;;
      *) alive_as "$dir" "$harness" ;;
    esac
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 0 "$rc" "exit on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    [ "$(literals "$dir")" = "$expected" ] \
      || fail "exit on $harness should type exactly '$expected', got: $(literals "$dir")"
    assert_contains "$out" "stopped t1 harness=$harness" "exit should report the stop for $harness"
  done
  pass "fm-control exit: every verified harness gets its own verified exit command"
}

# OpenCode's composer exit key changed between major lines: 1.x exits on the
# typed /exit, 2.x on a raw Ctrl-C. Spawn records the detected major in meta;
# fm-control must send the key the recorded version's TUI understands. The
# default adapter contract above (no opencode_version) already proves the
# version-agnostic /exit fallback; this locks both recorded branches.
test_opencode_exit_matches_recorded_major() {
  local dir out rc
  # 1.x: the recorded major keeps the typed /exit command.
  dir=$(new_case exit-opencode1)
  add_task "$dir" t1 opencode
  printf 'opencode_version=1.18.32\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" opencode
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on a recorded OpenCode 1.x task should succeed"$'\n'"$out"
  [ "$(literals "$dir")" = /exit ] \
    || fail "OpenCode 1.x exit must type /exit, got: $(literals "$dir")"
  [ -z "$(keys_sent "$dir")" ] \
    || fail "OpenCode 1.x exit must send no control key, got: $(keys_sent "$dir")"
  assert_contains "$out" "stopped t1 harness=opencode" "OpenCode 1.x exit should report the stop"

  # 2.x: the recorded major clears the composer with Ctrl-U, then exits on a
  # raw Ctrl-C, and types nothing. An agent that stops on that Ctrl-C gets no
  # second one.
  dir=$(new_case exit-opencode2)
  add_task "$dir" t1 opencode
  printf 'opencode_version=2.0.21\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" opencode
  out=$(FM_FAKE_INTERRUPT_STOPS_AGENT=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on a recorded OpenCode 2.x task should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir" | paste -sd' ' -)" = "C-u C-c" ] \
    || fail "OpenCode 2.x exit must send Ctrl-U then one Ctrl-C, got keys: $(keys_sent "$dir")"
  [ -z "$(literals "$dir")" ] \
    || fail "OpenCode 2.x exit must type no composer text, got: $(literals "$dir")"
  assert_contains "$out" "stopped t1 harness=opencode" "OpenCode 2.x exit should report the stop"
  pass "fm-control exit: a recorded OpenCode major picks /exit (1.x) or Ctrl-U then Ctrl-C (2.x)"
}

# An OpenCode 2 TUI whose first Ctrl-C only clears leftover composer text stays
# alive; exit sends exactly one more Ctrl-C and then confirms the stop.
test_opencode2_exit_retries_ctrl_c_once() {
  local dir out rc
  dir=$(new_case exit-opencode2-retry)
  add_task "$dir" t1 opencode
  printf 'opencode_version=2.0.22\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" opencode
  out=$(FM_FAKE_SECOND_CTRL_C_STOPS_AGENT=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on an OpenCode 2.x task needing a second Ctrl-C should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir" | paste -sd' ' -)" = "C-u C-c C-c" ] \
    || fail "OpenCode 2.x exit must retry Ctrl-C once while the agent lives, got keys: $(keys_sent "$dir")"
  assert_contains "$out" "stopped t1 harness=opencode" "OpenCode 2.x exit should report the stop after the retry"

  dir=$(new_case exit-opencode2-stuck)
  add_task "$dir" t1 opencode
  printf 'opencode_version=2.0.22\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" opencode
  out=$(run_control "$dir" t1 exit); rc=$?
  [ "$rc" -ne 0 ] || fail "exit on an OpenCode 2.x agent that never stops must fail"$'\n'"$out"
  [ "$(keys_sent "$dir" | paste -sd' ' -)" = "C-u C-c C-c" ] \
    || fail "OpenCode 2.x exit must retry Ctrl-C only once, got keys: $(keys_sent "$dir")"
  assert_contains "$out" "exit=unconfirmed" "a still-alive OpenCode 2.x agent must report an unconfirmed exit"
  pass "fm-control exit: OpenCode 2.x retries Ctrl-C exactly once while the agent is still alive"
}

test_interrupt_sends_each_harness_verified_key() {
  local dir out rc harness expected key repeat clear got want
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "int-$harness")
    add_task "$dir" t1 "$harness"
    # Devin sends its second press only onto a running turn.
    [ "$harness" != devin ] || printf running > "$dir/fake/devin"
    case "$harness" in
      cursor) alive_as "$dir" cursor-agent ;;
      commandcode) alive_as "$dir" command-code ;;
      *) alive_as "$dir" "$harness" ;;
    esac
    out=$(run_control "$dir" t1 interrupt); rc=$?
    expect_code 0 "$rc" "interrupt on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    want=$(for _ in $(seq 1 "$repeat"); do printf '%s\n' "$key"; done)
    [ -z "$clear" ] || want="$want"$'\n'"$clear"
    got=$(keys_sent "$dir")
    [ "$got" = "$want" ] \
      || fail "interrupt on $harness should send $repeat x $key${clear:+ then $clear}, got: $got"
    [ -z "$(literals "$dir")" ] \
      || fail "interrupt on $harness must type no text, got: $(literals "$dir")"
  done
  pass "fm-control interrupt: every verified harness gets its own verified key and repeat count"
}

devin_as() {  # <case-dir> <screen>
  alive_as "$1" devin
  printf '%s' "$2" > "$1/fake/devin"
}

# Seconds between the first two named keys sent.
first_key_gap() {  # <case-dir>
  awk 'NR == 1 { a = $1 } NR == 2 { printf "%.3f", $1 - a; exit }' "$1/fake/key-times"
}

test_devin_interrupt_invalidates_busy() {
  local dir out gap
  dir=$(new_case devin-busy)
  add_task "$dir" t1 devin
  devin_as "$dir" running
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  out=$(run_control "$dir" t1 interrupt) || fail "Devin interrupt failed: $out"
  assert_contains "$out" 'cancel=unconfirmed' 'Devin cancellation must not claim semantic confirmation'
  assert_grep 'state=unknown source=fm-interrupt' "$dir/home/state/t1.busy-state" 'cancelled Devin turn stayed busy'
  [ "$(cat "$dir/fake/devin")" = cancelled ] || fail "the second press should have cancelled the armed turn"
  gap=$(first_key_gap "$dir")
  awk -v g="$gap" 'BEGIN{exit !(g >= 0.5)}' \
    || fail "Devin's second Escape came ${gap}s after the first; under 0.5s a turn ending between them pairs into the revert picker"
  pass "fm-control Devin interrupt: second press only after the armed hint, then busy invalidated without fabricating idle"
}

# The revert-picker hazard: on an idle Devin a fast double Escape opens the
# /revert picker, where Enter reverts file changes. A turn that ended just
# before the interrupt must get exactly one Escape and keep its busy record.
test_devin_idle_interrupt_sends_one_press() {
  local dir out before
  dir=$(new_case devin-idle)
  add_task "$dir" t1 devin
  devin_as "$dir" idle
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt) || fail "an idle Devin interrupt should still deliver: $out"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "an idle Devin must receive exactly one Escape, never the pair that opens its revert picker, got: $(keys_sent "$dir")"
  assert_contains "$out" 'cancel=not-running' 'an unarmed Devin interrupt must say no running turn was cancelled'
  [ "$(cat "$dir/home/state/t1.busy-state")" = "$before" ] \
    || fail "an interrupt that cancelled nothing must not rewrite Devin's busy record"
  [ "$(cat "$dir/fake/devin")" = idle ] || fail "the idle Devin screen changed: $(cat "$dir/fake/devin")"
  pass "fm-control Devin interrupt: an idle agent gets one Escape and reports not-running"
}

test_devin_exit_after_turn_ended_types_quit_once() {
  local dir out rc
  dir=$(new_case devin-exit-race)
  add_task "$dir" t1 devin
  devin_as "$dir" idle
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a Devin whose turn already ended should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "exit on a Devin whose turn already ended must send one Escape, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = /quit ] || fail "exit should type /quit once, got: $(literals "$dir")"
  pass "fm-control Devin exit: a busy record whose turn already ended never opens the revert picker"
}

test_devin_interrupt_dismisses_revert_picker() {
  local dir out
  dir=$(new_case devin-picker)
  add_task "$dir" t1 devin
  devin_as "$dir" primed
  out=$(run_control "$dir" t1 interrupt) || fail "a Devin interrupt that opened the picker should close it: $out"
  assert_contains "$out" 'cancel=not-running revert-picker=dismissed' 'the dismissed picker should be reported'
  [ "$(cat "$dir/fake/devin")" = idle ] || fail "the revert picker was left open: $(cat "$dir/fake/devin")"
  [ -z "$(literals "$dir")" ] || fail "nothing may be typed into the revert picker, got: $(literals "$dir")"
  ! grep -qx Enter "$dir/fake/keys" || fail "Enter reverts in the picker and must never be sent"
  pass "fm-control Devin interrupt: a revert picker a press opened is closed with Escape, never Enter"
}

test_devin_stuck_picker_refuses_and_exit_types_nothing() {
  local dir out rc
  dir=$(new_case devin-stuck)
  add_task "$dir" t1 devin
  devin_as "$dir" primed
  out=$(FM_FAKE_DEVIN_PICKER_STUCK=1 run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "a revert picker that will not close must fail the interrupt"$'\n'"$out"
  assert_contains "$out" 'never Enter' 'the refusal should warn against Enter'
  dir=$(new_case devin-exit-picker)
  add_task "$dir" t1 devin
  devin_as "$dir" picker
  out=$(FM_FAKE_DEVIN_PICKER_STUCK=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "exit must refuse while the revert picker is open"$'\n'"$out"
  [ -z "$(literals "$dir")" ] || fail "exit typed into the revert picker: $(literals "$dir")"
  ! grep -qx Enter "$dir/fake/keys" || fail "exit pressed Enter in the revert picker"
  pass "fm-control Devin: an open revert picker refuses every typed command"
}

# A recorded harness can carry a raw launch command's basename, so the tables
# are reached through one prefix rule rather than an exact string match.
test_harness_family_resolution() {
  local pair recorded want got
  for pair in claude:claude claude-latest:claude codex:codex codex-cli:codex \
      opencode:opencode grok:grok grok-2:grok kimi:kimi cursor:cursor \
      cursor-agent:cursor muse:muse muse-bin-0.1.0:muse pi:pi \
      pi-signed:pi-signed omp:omp devin:devin; do
    recorded=${pair%%:*}
    want=${pair#*:}
    got=$(fm_control_harness_family "$recorded") \
      || fail "'$recorded' should resolve to the $want adapter"
    [ "$got" = "$want" ] || fail "'$recorded' should resolve to $want, got '$got'"
  done
  fm_control_harness_family someagent \
    && fail "an unrecognized launch command must not be guessed into an adapter family"
  fm_control_harness_family '' \
    && fail "an empty harness must not resolve to an adapter family"
  # The signed adapter is a distinct launch profile, not a pi variant.
  [ "$(fm_control_harness_family pi-signed)" != "$(fm_control_harness_family pi)" ] \
    || fail "pi-signed must not collapse into pi"
  # omp is exact: an omp* prefix would claim unrelated commands such as ompd.
  fm_control_harness_family ompd \
    && fail "ompd must not be guessed into the omp adapter"
  fm_control_harness_family comp \
    && fail "comp must not be guessed into the omp adapter"
  pass "fm-control-lib: a recorded harness resolves to its verified adapter without guessing"
}

test_prefixed_recorded_harness_reaches_each_control_verb() {
  local dir out rc
  dir=$(new_case prefixed-interrupt)
  add_task "$dir" t1 grok-2
  alive_as "$dir" grok-2
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "interrupt should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(keys_sent "$dir")" = C-c ] \
    || fail "a grok-prefixed task should receive grok's interrupt key"
  assert_contains "$out" "harness=grok" \
    "interrupt should report the verified adapter that supplied its mechanics"

  dir=$(new_case prefixed-exit)
  add_task "$dir" t1 grok-2
  alive_as "$dir" grok-2
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(literals "$dir")" = /exit ] \
    || fail "a grok-prefixed task should receive grok's exit command"
  assert_contains "$out" "stopped t1 harness=grok" \
    "exit should report the verified adapter that supplied its mechanics"
  pass "fm-control: prefixed recorded harnesses reach interrupt and exit mechanics"
}

test_opencode_interrupts_twice_and_others_once() {
  # The one adapter that differs, asserted through the delivered keys rather
  # than the table, so a regression in either shows up here.
  local dir
  dir=$(new_case int-double)
  add_task "$dir" t1 opencode
  alive_as "$dir" opencode
  run_control "$dir" t1 interrupt >/dev/null
  [ "$(keys_sent "$dir" | wc -l | tr -d ' ')" = 2 ] \
    || fail "opencode should receive a double Escape"
  dir=$(new_case int-single)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  run_control "$dir" t1 interrupt >/dev/null
  [ "$(keys_sent "$dir" | wc -l | tr -d ' ')" = 1 ] \
    || fail "claude should receive a single Escape"
  pass "fm-control interrupt: opencode needs a double Escape, claude a single one"
}

test_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case unverified)
  add_task "$dir" t1 someagent
  alive_as "$dir" someagent
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unverified harness should refuse"
  assert_contains "$out" "no verified control mechanics" "refusal should name the missing verification"
  [ -z "$(literals "$dir")" ] || fail "an unverified harness must receive no bytes"
  pass "fm-control: a harness with no verified control mechanics is refused, not guessed at"
}

# --- 2. backend capability matrix -------------------------------------------

test_backend_key_capability_matrix() {
  local backend key
  for backend in tmux herdr zellij cmux paseo rex tern; do
    # C-u is the composer clear muse's interrupt needs; every session provider
    # but Orca normalizes it (bin/backends/*.sh).
    for key in Escape Enter C-c C-u; do
      fm_control_backend_supports_key "$backend" "$key" \
        || fail "$backend should be able to deliver $key"
    done
  done
  fm_control_backend_supports_key orca Escape \
    && fail "Orca must not claim Escape without a verified harness identity"
  fm_control_backend_supports_key orca C-u \
    && fail "Orca must not claim composer clear without a verified harness identity"
  fm_control_backend_supports_key orca Escape droid || fail "Orca Droid must deliver Escape"
  fm_control_backend_supports_key orca C-u droid || fail "Orca Droid must clear its composer"
  fm_control_backend_supports_key orca Escape droid term-1 "" \
    && fail "Orca Droid with an empty label must not claim Escape"
  fm_control_backend_supports_key orca C-u droid term-1 "" \
    && fail "Orca Droid with an empty label must not claim composer clear"
  fm_control_backend_supports_key orca Escape droid term-1 \
    && fail "Orca Droid with an omitted label must not claim Escape"
  fm_control_backend_supports_key orca Escape droid term-1 fm-x \
    && fail "Orca Droid without a sourced recorded-identity check must not claim Escape"
  fm_control_backend_supports_key orca C-c || fail "orca should deliver C-c"
  fm_control_backend_supports_key orca Enter || fail "orca should deliver Enter"
  pass "fm-control-lib: the backend key matrix matches each adapter's real send-key surface"
}

# A verified adapter is not automatically verified for every task kind, and the
# check has to sit on the pre-stop side of a relaunch: muse has no primary
# supervision protocol, so bin/fm-spawn.sh refuses it for a secondmate, and
# discovering that only after the running agent was stopped would strand the
# secondmate with no agent at all.
test_harness_kind_capability() {
  local harness
  for harness in $VERIFIED_HARNESSES; do
    fm_control_harness_supports_kind "$harness" ship \
      || fail "$harness should be able to run a ship task"
    fm_control_harness_supports_kind "$harness" scout \
      || fail "$harness should be able to run a scout task"
  done
  fm_control_harness_supports_kind muse secondmate \
    && fail "muse has no primary supervision protocol and must not claim a secondmate"
  fm_control_harness_supports_kind commandcode secondmate \
    && fail "commandcode has no primary supervision protocol and must not claim a secondmate"
  for harness in claude codex opencode pi pi-signed grok kimi omp; do
    fm_control_harness_supports_kind "$harness" secondmate \
      || fail "$harness should be able to run a secondmate"
  done
  fm_control_harness_supports_kind someagent ship \
    && fail "an unverified harness must not claim any kind"
  pass "fm-control-lib: adapter capability is per task kind, not per adapter alone"
}

test_orca_refuses_an_escape_harness_interrupt() {
  local dir out rc standin agent
  standin=$(fm_agent_standin "$TMP_ROOT/standin-bin") \
    || { pass "SKIP: Orca Escape interrupt (no agent stand-in survives here)"; return 0; }
  dir=$(new_case orca-escape)
  add_orca_closed_task "$dir" t1 claude
  # The terminal is connected and its session runs a live claude, so the
  # interrupt reaches the key check rather than stopping at the state check.
  ln -sf "$standin" "$dir/fake/claude"
  bash -c '"$0" 600 & wait' "$dir/fake/claude" >/dev/null 2>&1 &
  agent=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(pgrep -P "$agent" 2>/dev/null)" ] && break; sleep 0.1; done
  sed 's/"connected":false,"writable":false,"exitCause":{"kind":"operator_close"}/"connected":true,"writable":true,"exitCause":null/' \
    "$dir/fake/orca-show" > "$dir/fake/orca-show.new" && mv "$dir/fake/orca-show.new" "$dir/fake/orca-show"
  printf '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty-1","pid":%s}]}]}}\n' "$agent" > "$dir/fake/orca-memory"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  pkill -P "$agent" 2>/dev/null || true
  kill "$agent" 2>/dev/null || true
  expect_code 1 "$rc" "an Escape harness on orca should refuse"
  assert_contains "$out" "cannot deliver" \
    "claude-on-orca has no viewport, so interrupt proceeds as on 187a6ddf and refuses the Escape key"
  [ -z "$(keys_sent "$dir")" ] || fail "no lifecycle key may be sent when the backend cannot deliver it: $(keys_sent "$dir")"
  pass "fm-control interrupt: a backend that cannot deliver Escape refuses instead of sending a key"
}

test_orca_droid_interrupt_refuses_when_the_visible_pane_cannot_be_read() {
  local dir out rc wt fifo shell_pid
  dir=$(new_case orca-droid-capture-fail)
  add_orca_droid_task "$dir" >/dev/null
  wt=$(cd "$dir/wt-t1" && pwd -P)
  printf '{"ok":true,"result":{"terminal":{"handle":"term-1","ptyId":"pty-1","connected":true,"writable":true,"exitCause":null,"executionHostId":"local","worktreePath":"%s"}}}\n' \
    "$wt" > "$dir/fake/orca-show"
  fifo="$dir/fake/hold"
  mkfifo "$fifo"
  bash -c 'exec 3<>"$0"; read -r _ <&3' "$fifo" >/dev/null 2>&1 &
  shell_pid=$!
  printf '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty-1","pid":%s}]}]}}\n' \
    "$shell_pid" > "$dir/fake/orca-memory"
  rm -f "$dir/fake/screen.json"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  kill "$shell_pid" 2>/dev/null || true
  wait "$shell_pid" 2>/dev/null || true
  expect_code 1 "$rc" "Orca Droid interrupt must refuse when the visible pane cannot be read"$'\n'"$out"
  [ -z "$(keys_sent "$dir")" ] || fail "no lifecycle key may be sent when the Droid pane cannot be read: $(keys_sent "$dir")"
  [ -z "$(literals "$dir")" ] || fail "no text may be typed when the Droid pane cannot be read: $(literals "$dir")"
  if grep -q -- '--text' "$dir/fake/orca.log" 2>/dev/null; then
    fail "a failed Droid viewport must not send into the terminal: $(cat "$dir/fake/orca.log")"
  fi
  pass "fm-control interrupt: Orca Droid capture failure refuses without sending keys"
}

test_droid_secondmate_relaunch_refuses_before_stopping() {
  local dir out rc before
  dir=$(new_case droid-secondmate-relaunch)
  add_task "$dir" t1 claude secondmate
  printf '%s\n' t1 > "$dir/wt-t1/.fm-secondmate-home"
  alive_as "$dir" claude
  before=$(cat "$dir/home/state/t1.meta")
  out=$(FM_DROID_SECONDMATE_ORCA=1 run_control "$dir" t1 relaunch --harness droid --model kimi-k3); rc=$?
  expect_code 1 "$rc" "Droid replacement on tmux should refuse"$'\n'"$out"
  assert_contains "$out" "Droid secondmate wake admission requires Orca" "refusal should identify the unsupported route"
  [ -z "$(literals "$dir")" ] && [ ! -s "$dir/fake/keys" ] ||
    fail "a refused Droid replacement must send the prior mate nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the prior mate must remain running"
  [ "$(cat "$dir/home/state/t1.meta")" = "$before" ] || fail "the prior mate's record must remain unchanged"
  [ ! -e "$dir/home/state/t1.control-relaunch" ] || fail "refusal must open no replacement transaction"
  pass "fm-control relaunch: an unsupported Droid route leaves the prior mate running and registered"
}

test_orca_droid_secondmate_relaunch_preflight_refuses_before_stopping() {
  local dir out rc before
  dir=$(new_case orca-droid-secondmate-preflight)
  add_task "$dir" t1 droid secondmate orca "term-1"
  printf '%s\n' t1 > "$dir/wt-t1/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/home" > "$dir/wt-t1/.fm-secondmate-parent"
  {
    sed 's|^window=.*|window=fm-t1|' "$dir/home/state/t1.meta"
    echo "terminal=term-1"
    echo "orca_worktree_id=wt-1::$dir/wt-t1"
    echo "home=$dir/wt-t1"
    echo "busy_gen=gen-original"
    echo "spawn_gen=gen-original"
    echo "orca_wake_incarnation=inc-original"
    echo "orca_wake_process=proc-original"
  } > "$dir/home/state/t1.meta.new"
  mv "$dir/home/state/t1.meta.new" "$dir/home/state/t1.meta"
  cat > "$dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_DIR/orca.log"
exit 1
SH
  chmod +x "$dir/fakebin/orca"
  # The operator disabled Droid hooks, so the replacement could never acknowledge.
  mkdir -p "$dir/wt-t1/.factory"
  printf '{"hooksDisabled": true}\n' > "$dir/wt-t1/.factory/settings.json"
  before=$(cat "$dir/home/state/t1.meta")
  out=$(FM_DROID_SECONDMATE_ORCA=1 run_control "$dir" t1 relaunch --harness droid --model kimi-k3.1-pro); rc=$?
  expect_code 1 "$rc" "a Droid secondmate replacement that fails preflight should refuse"$'\n'"$out"
  assert_contains "$out" "hooks are disabled" "refusal should name the failed admission input"
  [ ! -s "$dir/fake/orca.log" ] || fail "a refused replacement must not reach the live Orca terminal"
  [ "$(cat "$dir/home/state/t1.meta")" = "$before" ] || fail "the prior mate's record and delivery binding must remain unchanged"
  [ ! -e "$dir/home/state/t1.control-relaunch" ] || fail "refusal must open no replacement transaction"
  pass "fm-control relaunch: a failed Droid secondmate preflight leaves the prior mate registered and untouched"
}

test_orca_droid_relaunch_refuses_a_non_droid_replacement_before_stopping() {
  local dir out rc before
  dir=$(new_case orca-droid-switch)
  add_task "$dir" t1 droid ship orca "term-1"
  {
    sed 's|^window=.*|window=fm-t1|' "$dir/home/state/t1.meta"
    echo "terminal=term-1"
    echo "orca_worktree_id=wt-1::/orca/wt-1"
    echo "busy_gen=gen-original"
    echo "spawn_gen=gen-original"
  } > "$dir/home/state/t1.meta.new"
  mv "$dir/home/state/t1.meta.new" "$dir/home/state/t1.meta"
  # Any Orca call is logged: a refusal must not reach the live terminal.
  cat > "$dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_DIR/orca.log"
exit 1
SH
  chmod +x "$dir/fakebin/orca"
  before=$(cat "$dir/home/state/t1.meta")
  out=$(run_control "$dir" t1 relaunch --harness claude --note x); rc=$?
  expect_code 1 "$rc" "relaunching Orca Droid onto claude should refuse"$'\n'"$out"
  assert_contains "$out" "only Droid's start and stop can be verified" \
    "the refusal should name the unverifiable replacement"
  if grep -Eq 'send|close' "$dir/fake/orca.log" 2>/dev/null; then
    fail "a refused relaunch must not interrupt or close the Orca Droid worker: $(cat "$dir/fake/orca.log")"
  fi
  [ "$(cat "$dir/home/state/t1.meta")" = "$before" ] \
    || fail "a refused relaunch must leave the worker's record and generation untouched"
  [ ! -e "$dir/home/state/t1.control-relaunch" ] || fail "a refused relaunch must not open a transaction"
  pass "fm-control relaunch: Orca Droid refuses a non-Droid replacement before stopping the worker"
}

add_orca_droid_task() {  # <case-dir>
  local dir=$1 state="$1/home/state" gen wt
  add_task "$dir" t1 droid ship orca "term-1"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" t1 --state idle --source droid-hook --event stop) \
    || fail "could not arm the Orca Droid busy generation"
  {
    sed 's|^window=.*|window=fm-t1|' "$state/t1.meta"
    echo "terminal=term-1"
    echo "orca_worktree_id=wt-1::/orca/wt-1"
    echo "busy_gen=$gen"
  } > "$state/t1.meta.new"
  mv "$state/t1.meta.new" "$state/t1.meta"
  wt=$(cd "$dir/wt-t1" && pwd -P)
  printf '%s\n' "$gen" > "$dir/fake/gen"
  printf '%s\n' "$state/t1.droid-session-end" > "$dir/fake/marker"
  printf '%s\n' "$wt" > "$dir/fake/droid-cwd"
  node -e 'const fs = require("fs");
process.stdout.write(JSON.stringify({ ok: true, result: { terminal: {
  source: "screen", tail: fs.readFileSync(process.argv[1], "utf8").replace(/\n$/, "").split("\n") } } }));' \
    "$ROOT/tests/fixtures/droid/idle-orca-0.230.0.txt" > "$dir/fake/screen.json"
  cat > "$dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
D=$FM_FAKE_DIR
printf '%s\n' "$*" >> "$D/orca.log"
case "$*" in
  "terminal read --terminal term-1 --screen --json") cat "$D/screen.json" ;;
  "terminal read --terminal term-1 --limit "*) printf '{"ok":true,"result":{"terminal":{"tail":[]}}}' ;;
  "terminal show --terminal term-1 --json") cat "$D/orca-show" ;;
  "diagnostics memory --json") cat "$D/orca-memory" ;;
  "terminal send --terminal term-1 --text /exit --json")
    if [ ! -e "$D/no-marker" ]; then
      cat "$D/gen" > "$(cat "$D/marker")"
    fi
    : > "$D/exited"
    printf '{"ok":true}'
    ;;
  "terminal send --terminal term-1 "*) printf '{"ok":true}' ;;
  *) exit 1 ;;
esac
SH
  cat > "$dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
[ ! -e "$FM_FAKE_DIR/exited" ] || exit 1
printf 'p4242\nn%s\n' "$(cat "$FM_FAKE_DIR/droid-cwd")"
SH
  chmod +x "$dir/fakebin/orca" "$dir/fakebin/lsof"
  printf '%s\n' "$gen"
}

# With a `droid` on PATH, the fake Orca's missing --screen support is the first
# refusal after fm-spawn --relaunch admits the task.
ORCA_DROID_PAST_ADMISSION="requires 'orca terminal read --screen'"
orca_droid_preflight_stops_after_admission() {  # <case-dir>
  printf '#!/usr/bin/env bash\nexit 0\n' > "$1/fakebin/droid"
  chmod +x "$1/fakebin/droid"
}

test_orca_droid_second_exit_is_idempotent() {
  local dir out rc gen
  dir=$(new_case orca-droid-exit)
  gen=$(add_orca_droid_task "$dir")
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on Orca Droid should succeed"$'\n'"$out"
  assert_contains "$out" "stopped t1 harness=droid" "the first exit should report the stop"
  grep -qx "busy_gen=$gen" "$dir/home/state/t1.meta" \
    || fail "Orca Droid exit must keep the retired busy_gen its stop proof binds to"
  cmp -s "$dir/fake/gen" "$dir/home/state/t1.busy-gen" \
    || fail "Orca Droid exit must preserve its stop-proof generation until replacement"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "a second exit on Orca Droid should succeed"$'\n'"$out"
  assert_contains "$out" "already-stopped" "the second exit should be idempotent"
  [ "$(grep -c -- '--text /exit' "$dir/fake/orca.log")" = 1 ] \
    || fail "the second exit must not type another exit command: $(cat "$dir/fake/orca.log")"
  pass "fm-control exit: a second exit on a stopped Orca Droid is idempotent success"
}

test_orca_droid_exit_then_relaunch_is_admitted() {
  local dir out
  dir=$(new_case orca-droid-relaunch)
  add_orca_droid_task "$dir" >/dev/null
  out=$(run_control "$dir" t1 exit) \
    || fail "exit on Orca Droid should succeed"$'\n'"$out"
  : > "$dir/fake/orca.log"
  printf '{"ok":true,"result":{"terminal":{"handle":"term-1","ptyId":"pty-1","connected":true,"writable":true,"exitCause":null,"executionHostId":"local","worktreePath":"%s"}}}\n' \
    "$(cd "$dir/wt-t1" && pwd -P)" > "$dir/fake/orca-show"
  orca_droid_preflight_stops_after_admission "$dir"
  out=$(run_control "$dir" t1 relaunch --harness droid --note x)
  assert_not_contains "$out" "SessionEnd proof" \
    "an exited Orca Droid must pass relaunch's stop proof"
  assert_not_contains "$out" "rather than a positively classified state" \
    "relaunch's exit step must see the stopped Orca Droid as stopped"
  assert_contains "$out" "$ORCA_DROID_PAST_ADMISSION" \
    "fm-spawn --relaunch must get past its stop and terminal checks"
  pass "fm-control relaunch: an exited Orca Droid is admitted for a Droid replacement"
}

test_orca_droid_live_exit_without_marker_preserves_relaunch_proof() {
  local flow dir out rc gen wt fifo shell_pid
  for flow in separate combined; do
    dir=$(new_case "orca-droid-no-marker-$flow")
    gen=$(add_orca_droid_task "$dir")
    wt=$(cd "$dir/wt-t1" && pwd -P)
    : > "$dir/fake/no-marker"
    cp "$dir/home/state/t1.busy-state" "$dir/fake/prior-busy-state"
    printf '{"ok":true,"result":{"terminal":{"handle":"term-1","ptyId":"pty-1","connected":true,"writable":true,"exitCause":null,"executionHostId":"local","worktreePath":"%s"}}}\n' \
      "$wt" > "$dir/fake/orca-show"
    fifo="$dir/fake/hold"
    mkfifo "$fifo"
    bash -c 'exec 3<>"$0"; read -r _ <&3' "$fifo" >/dev/null 2>&1 &
    shell_pid=$!
    printf '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty-1","pid":%s}]}]}}\n' \
      "$shell_pid" > "$dir/fake/orca-memory"
    if [ "$flow" = separate ]; then
      out=$(run_control "$dir" t1 exit); rc=$?
      if [ "$rc" -ne 0 ]; then
        kill "$shell_pid" 2>/dev/null || true
        wait "$shell_pid" 2>/dev/null || true
        fail "a live Droid exit without a marker should succeed"$'\n'"$out"
      fi
      assert_contains "$out" "stopped t1" "exit must observe the live Droid stop"
      [ "$(cat "$dir/home/state/t1.busy-gen")" = "$gen" ] \
        || fail "exit must preserve the current stop-proof generation"
      cmp -s "$dir/fake/prior-busy-state" "$dir/home/state/t1.busy-state" \
        || fail "exit must preserve the current idle record for replacement admission"
      out=$(run_control "$dir" t1 exit); rc=$?
      expect_code 0 "$rc" "a second marker-free exit must remain idempotent"$'\n'"$out"
      assert_contains "$out" "already-stopped" "the second exit must retain its stop proof"
    fi
    orca_droid_preflight_stops_after_admission "$dir"
    out=$(run_control "$dir" t1 relaunch --harness droid --note x)
    kill "$shell_pid" 2>/dev/null || true
    wait "$shell_pid" 2>/dev/null || true
    [ -e "$dir/fake/exited" ] || fail "the live Droid must receive its exit command"
    [ ! -e "$dir/home/state/t1.droid-session-end" ] || fail "the marker-free exit must not synthesize a marker"
    assert_not_contains "$out" "has no current-generation SessionEnd proof" \
      "replacement admission must retain the marker-free stop proof ($flow)"
    assert_contains "$out" "$ORCA_DROID_PAST_ADMISSION" \
      "replacement admission must get past its stop and terminal checks ($flow)"
    [ "$(grep -c -- '--text /exit' "$dir/fake/orca.log")" = 1 ] \
      || fail "the stopped Droid must receive exactly one exit command ($flow)"
  done
  pass "fm-control relaunch: live marker-free Droid exits retain proof for separate and combined replacement admission"
}

test_unverified_state_backends_refuse_stop_verbs() {
  local dir out rc backend
  for backend in zellij cmux tern; do
    dir=$(new_case "nostate-$backend")
    case "$backend" in
      zellij)
        add_task "$dir" t1 claude ship zellij "sess:7"
        {
          echo "zellij_session=sess"
          echo "zellij_tab_id=1"
          echo "zellij_pane_id=7"
        } >> "$dir/home/state/t1.meta"
        ;;
      cmux)
        add_task "$dir" t1 claude ship cmux "ws1:surface1"
        {
          echo "cmux_workspace_id=ws1"
          echo "cmux_surface_id=surface1"
        } >> "$dir/home/state/t1.meta"
        ;;
      tern)
        add_task "$dir" t1 claude ship tern "9007199254740993:9223372036854775807"
        {
          echo "tern_session_id=9007199254740993"
          echo "tern_tab_id=9007199254740995"
          echo "tern_block_id=9223372036854775807"
        } >> "$dir/home/state/t1.meta"
        ;;
    esac
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 1 "$rc" "exit on $backend should refuse"$'\n'"$out"
    assert_contains "$out" "no recovery-grade agent-state classifier" \
      "the $backend refusal should name the missing stop proof"
    [ -z "$(literals "$dir")" ] || fail "$backend must receive no exit command"
    out=$(run_control "$dir" t1 relaunch --note x); rc=$?
    expect_code 1 "$rc" "relaunch on $backend should refuse"$'\n'"$out"
    assert_contains "$out" "no recovery-grade agent-state classifier" \
      "the $backend relaunch refusal should name the missing stop proof"
  done
  pass "fm-control: a backend that cannot prove an agent stopped refuses exit and relaunch"
}

# bin/fm-spawn.sh refuses a Command Code or agy launch off tmux and herdr, but
# only after a relaunch has stopped the old agent, so fm-control must refuse a
# relaunch onto either there while the running agent is untouched.
test_backend_restricted_relaunch_off_tmux_and_herdr_refuses_before_stopping() {
  local dir out rc backend meta_before target
  for target in commandcode agy; do
  for backend in zellij cmux orca tern; do
    dir=$(new_case "$target-relaunch-$backend")
    case "$backend" in
      zellij)
        add_task "$dir" t1 claude ship zellij "sess:7"
        printf 'zellij_session=sess\nzellij_tab_id=1\nzellij_pane_id=7\n' >> "$dir/home/state/t1.meta"
        ;;
      cmux)
        add_task "$dir" t1 claude ship cmux "ws1:surface1"
        printf 'cmux_workspace_id=ws1\ncmux_surface_id=surface1\n' >> "$dir/home/state/t1.meta"
        ;;
      tern)
        add_task "$dir" t1 claude ship tern "9007199254740993:9223372036854775807"
        printf 'tern_session_id=9007199254740993\ntern_tab_id=9007199254740995\ntern_block_id=9223372036854775807\n' >> "$dir/home/state/t1.meta"
        ;;
      orca)
        add_task "$dir" t1 claude ship orca "term-1"
        sed 's|^window=.*|window=fm-t1|' "$dir/home/state/t1.meta" > "$dir/home/state/t1.meta.new"
        printf 'terminal=term-1\norca_worktree_id=wt-1::/orca/wt-1\n' >> "$dir/home/state/t1.meta.new"
        mv "$dir/home/state/t1.meta.new" "$dir/home/state/t1.meta"
        ;;
    esac
    alive_as "$dir" claude
    # Isolate HOME so a missing real ~/.claude is not a tooling signal.
    mkdir -p "$dir/user-home/.claude"
    meta_before=$(cat "$dir/home/state/t1.meta")
    out=$(HOME="$dir/user-home" run_control "$dir" t1 relaunch --harness "$target" --note x); rc=$?
    expect_code 1 "$rc" "a $target relaunch on $backend should refuse"$'\n'"$out"
    # zellij and cmux refuse every relaunch earlier, for want of a stop proof.
    [ "$backend" != orca ] || assert_contains "$out" "verified on the tmux and herdr backends only; relaunching onto '$target'" \
      "the $target relaunch refusal on $backend should name the verified backends"
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
      || fail "a refused $target relaunch on $backend must send the running agent nothing"
    [ "$(cat "$dir/fake/command")" = claude ] \
      || fail "the running agent on $backend must still be running"
    [ "$(cat "$dir/home/state/t1.meta")" = "$meta_before" ] \
      || fail "a refused $target relaunch on $backend must leave the task record unchanged"
    [ ! -e "$dir/home/state/t1.control-relaunch" ] && [ ! -e "$dir/home/state/t1.control-relaunch.meta-prior" ] \
      || fail "a refused $target relaunch on $backend must open no relaunch transaction"
  done
  done
  pass "fm-control relaunch: commandcode and agy off tmux and herdr are refused before the running agent is stopped"
}


test_state_verified_backends_are_exactly_tmux_herdr_orca_and_rex() {
  fm_control_backend_state_verified tmux || fail "tmux has a recovery-grade classifier"
  fm_control_backend_state_verified herdr || fail "herdr has a recovery-grade classifier"
  fm_control_backend_state_verified orca || fail "orca has a recovery-grade classifier"
  fm_control_backend_state_verified rex || fail "rex has a recovery-grade classifier"
  local backend
  for backend in zellij cmux paseo tern; do
    fm_control_backend_state_verified "$backend" \
      && fail "$backend has no recovery-grade classifier and must not claim one"
  done
  pass "fm-control-lib: stop-proving verbs are gated on the backends that really classify agent state"
}

# --- 3. exact-id scoping ----------------------------------------------------

test_window_label_is_refused_with_the_exact_id() {
  local dir out rc
  dir=$(new_case label)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" fm-t1 exit); rc=$?
  expect_code 1 "$rc" "a window label should refuse"
  assert_contains "$out" "pass the exact task id 't1'" "the refusal should name the exact id"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: a legacy window label is refused and the exact task id is named"
}

test_explicit_endpoint_is_refused() {
  local dir out rc
  dir=$(new_case endpoint)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" "fmses:fm-t1" exit); rc=$?
  expect_code 1 "$rc" "an explicit endpoint should refuse"
  assert_contains "$out" "exact task id only" "the refusal should name the exact-id rule"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: an explicit backend endpoint is never a control target"
}

test_unknown_task_is_refused() {
  local dir out rc
  dir=$(new_case unknown)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t2 exit); rc=$?
  expect_code 1 "$rc" "an unknown task should refuse"
  assert_contains "$out" "no task 't2'" "the refusal should name the missing task"
  pass "fm-control: an unrecorded task id is refused"
}

test_expected_spawn_gen_binds_interrupt() {
  local dir out rc
  dir=$(new_case genbind)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf 'spawn_gen=s100.1\n' >> "$dir/home/state/t1.meta"
  out=$(FM_CONTROL_EXPECTED_SPAWN_GEN=s999.1 run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "an interrupt bound to a stale spawn_gen should refuse"
  assert_contains "$out" "spawn_gen no longer matches" "the stale-generation refusal should name the binding"
  [ -z "$(keys_sent "$dir")" ] || fail "a stale-generation interrupt must send no keys"
  out=$(FM_CONTROL_EXPECTED_SPAWN_GEN=s100.1 run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "an interrupt bound to the current spawn_gen should proceed: $out"
  assert_contains "$(keys_sent "$dir")" "Escape" "the bound interrupt did not deliver its key"
  pass "fm-control: FM_CONTROL_EXPECTED_SPAWN_GEN refuses a relaunched worker and admits the recorded generation"
}

test_unremovable_stale_lease_refuses_with_exit_6() {
  local dir out rc
  dir=$(new_case stalelease)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  # A stale lease the guard cannot remove (a directory where the lease file
  # belongs) is a lease refusal before anything is sent, so it exits 6.
  mkdir -p "$dir/home/state/.lease-t1/held"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 6 "$rc" "an unremovable stale lease should refuse with the lease exit: $out"
  assert_contains "$out" "could not be removed" "the refusal should name the stale lease"
  [ -z "$(keys_sent "$dir")" ] || fail "a refused interrupt must send no keys"
  pass "fm-control: a stale lease the guard cannot remove refuses with exit 6 before sending anything"
}

test_required_record_token_binds_interrupt() {
  local dir out rc rec
  dir=$(new_case recbind)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  rec="$dir/home/pause-record"
  # A record that is gone (resumed) or carries another token (replaced) is
  # refused under the lock before any key, as an interrupt that outlived its
  # pass would find it.
  out=$(FM_CONTROL_REQUIRE_RECORD="$rec" FM_CONTROL_REQUIRE_TOKEN=tok-a run_control "$dir" t1 interrupt); rc=$?
  expect_code 7 "$rc" "an interrupt bound to a removed record should refuse with exit 7"
  assert_contains "$out" "no longer holds the caller's token" "the refusal should name the record binding"
  printf 'id=t1\ntoken=tok-b\nstate=paused\n' > "$rec"
  out=$(FM_CONTROL_REQUIRE_RECORD="$rec" FM_CONTROL_REQUIRE_TOKEN=tok-a run_control "$dir" t1 interrupt); rc=$?
  expect_code 7 "$rc" "an interrupt bound to a replaced record should refuse with exit 7"
  [ -z "$(keys_sent "$dir")" ] || fail "a refused record-bound interrupt must send no keys"
  printf 'id=t1\ntoken=tok-a\nstate=paused\n' > "$rec"
  out=$(FM_CONTROL_REQUIRE_RECORD="$rec" FM_CONTROL_REQUIRE_TOKEN=tok-a run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "an interrupt bound to its still-current record should proceed: $out"
  assert_contains "$(keys_sent "$dir")" "Escape" "the record-bound interrupt did not deliver its key"
  pass "fm-control: FM_CONTROL_REQUIRE_RECORD refuses a removed or replaced record and admits the current one"
}

test_record_bound_to_another_task_is_refused() {
  local dir out rc
  dir=$(new_case foreign)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$dir/home/state/t1.meta" \
    > "$dir/home/state/t1.meta.tmp"
  mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a record bound to another task should refuse"
  assert_contains "$out" "belongs to task other" "the refusal should name the conflicting binding"
  [ -z "$(literals "$dir")" ] || fail "a foreign record must receive no bytes"
  pass "fm-control: a record whose endpoint identity names another task is refused"
}

# A remotely placed secondmate's agent runs on another host, so none of the
# postconditions this plane verifies could be read for it here. Endpoint
# validation would refuse the record anyway - `window=remote:<id>` can never
# match a local backend's shape - but it would blame malformed metadata for a
# correctly configured route, so the placement is named instead. Every verb
# refuses, and none of them reaches a local endpoint.
test_remote_secondmate_is_refused_by_placement() {
  local dir out rc verb
  for verb in interrupt exit relaunch; do
    dir=$(new_case "remote-$verb")
    add_task "$dir" t1 claude secondmate
    alive_as "$dir" claude
    {
      grep -v '^window=' "$dir/home/state/t1.meta"
      echo "window=remote:t1"
      echo "home=$dir/wt-t1"
      echo "remote_host=example.invalid"
      echo "remote_root=/srv/fm"
      echo "remote_backend=herdr"
      echo "remote_target=fm:pane-1"
    } > "$dir/home/state/t1.meta.tmp"
    mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
    if [ "$verb" = relaunch ]; then
      out=$(run_control "$dir" t1 "$verb" --note "x"); rc=$?
    else
      out=$(run_control "$dir" t1 "$verb"); rc=$?
    fi
    expect_code 1 "$rc" "$verb on a remotely placed secondmate should refuse"
    assert_contains "$out" "remotely placed secondmate on example.invalid" \
      "the $verb refusal should name the remote placement, not blame the record"
    assert_not_contains "$out" "malformed" \
      "a correctly configured remote route must not be reported as malformed"
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
      || fail "$verb on a remote secondmate must reach no local endpoint"
  done
  pass "fm-control: a remotely placed secondmate is refused by placement, not by a metadata complaint"
}

hold_lifecycle_lock() {  # <lock-path>
  local lifecycle_lock_path=$1
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_lock_try_acquire "$lifecycle_lock_path" || return 1
  sleep 30
}

test_interrupt_and_exit_lock_before_task_state_resolution() {
  local case_dir out rc verb lifecycle_lock_path holder i
  for verb in interrupt exit; do
    case_dir=$(new_case "locked-$verb")
    add_task "$case_dir" t1 claude
    alive_as "$case_dir" claude
    lifecycle_lock_path="$case_dir/home/state/.control-t1.lock"
    hold_lifecycle_lock "$lifecycle_lock_path" &
    holder=$!
    i=0
    while [ ! -e "$lifecycle_lock_path" ] && [ "$i" -lt 100 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -e "$lifecycle_lock_path" ] || fail "could not stage the lifecycle lock for $verb"
    sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$case_dir/home/state/t1.meta" \
      > "$case_dir/home/state/t1.meta.tmp"
    mv "$case_dir/home/state/t1.meta.tmp" "$case_dir/home/state/t1.meta"
    out=$(run_control "$case_dir" t1 "$verb"); rc=$?
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    expect_code 5 "$rc" "$verb should refuse a held lifecycle lock with its distinct exit"
    assert_contains "$out" "another lifecycle action is already running" \
      "$verb should serialize before reading mutable task state"
    [ -z "$(literals "$case_dir")" ] || fail "contended $verb must type no command"
    [ -z "$(keys_sent "$case_dir")" ] || fail "contended $verb must send no control key"
  done
  pass "fm-control: interrupt and exit lock before task-state resolution"
}

# --- 4. verb allowlist ------------------------------------------------------

test_verb_allowlist_is_closed() {
  local dir out rc
  dir=$(new_case verbs)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 restart); rc=$?
  expect_code 2 "$rc" "an unknown verb should be a usage error"
  assert_contains "$out" "is not a control verb" "the refusal should say so"
  assert_contains "$out" "interrupt" "the refusal should list the allowed verbs"
  out=$(run_control "$dir" t1 --key); rc=$?
  expect_code 2 "$rc" "a raw key is not a control verb"
  out=$(run_control "$dir" t1 clear); rc=$?
  expect_code 2 "$rc" "clear is not a control verb"
  out=$(run_control "$dir" t1 "please stop what you are doing"); rc=$?
  expect_code 2 "$rc" "arbitrary text is not a control verb"
  [ -z "$(literals "$dir")" ] || fail "a refused verb must send nothing"
  [ -z "$(keys_sent "$dir")" ] || fail "a refused verb must send no keys"
  pass "fm-control: the verb list is closed - no raw keys, arbitrary text, or clear verb"
}

test_resume_is_refused_with_its_reason() {
  local dir out rc
  dir=$(new_case resume)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t1 resume); rc=$?
  expect_code 2 "$rc" "resume should be refused"
  assert_contains "$out" "not deterministic across the verified adapters" \
    "the refusal should explain why resume is excluded"
  assert_contains "$out" "relaunch" "the refusal should point at the deterministic alternative"
  pass "fm-control: resume is refused with the determinism reason and the alternative"
}

test_relaunch_only_flags_are_rejected_on_other_verbs() {
  local dir out rc
  dir=$(new_case flags)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 exit --harness codex); rc=$?
  expect_code 1 "$rc" "--harness should not apply to exit"
  assert_contains "$out" "apply to 'relaunch' only" "the refusal should scope the flags"
  pass "fm-control: profile and note flags belong to relaunch only"
}

# --- 5. lifecycle states ----------------------------------------------------

test_already_stopped_exit_is_idempotent() {
  local dir out rc
  dir=$(new_case idempotent)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an already-stopped agent should succeed"
  assert_contains "$out" "already-stopped t1" "the outcome should say it was already stopped"
  [ -z "$(literals "$dir")" ] || fail "an already-stopped agent must not be sent an exit command"
  pass "fm-control exit: an already-stopped agent is idempotent success with no bytes sent"
}

# The watcher's automatic relaunch must never revive a worker stopped on
# purpose, so exit records the stop for a ship or scout before it stops the
# agent; a secondmate has its own liveness path and gets no marker.
test_exit_records_the_intentional_stop_marker_for_crew_only() {
  local dir out rc kind
  for kind in ship scout secondmate; do
    dir=$(new_case "stop-marker-$kind")
    add_task "$dir" t1 claude "$kind"
    alive_as "$dir" claude
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 0 "$rc" "exit on a $kind should succeed"$'\n'"$out"
    if [ "$kind" = secondmate ]; then
      [ ! -e "$dir/home/state/.crew-stopped-t1" ] || fail "exit wrote a crew stop marker for a secondmate"
    else
      grep -q "$(printf '^[0-9][0-9]*\texit$')" "$dir/home/state/.crew-stopped-t1" 2>/dev/null \
        || fail "exit on a $kind did not record its intentional stop: $(cat "$dir/home/state/.crew-stopped-t1" 2>&1)"
    fi
  done
  pass "fm-control exit: a ship or scout records its intentional stop for the watcher, a secondmate does not"
}

# A refused exit leaves the agent running, so the stop marker it wrote first
# must go with the refusal or the watcher would leave a later crash dead; a
# marker an earlier deliberate stop left belongs to that stop and stays.
test_refused_exit_leaves_no_intentional_stop_marker() {
  local dir out rc
  dir=$(new_case stop-marker-refused)
  add_task "$dir" t1 claude ship
  : > "$dir/fake/windows"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an exit whose endpoint cannot be proven gone must refuse"$'\n'"$out"
  [ ! -e "$dir/home/state/.crew-stopped-t1" ] \
    || fail "a refused exit left its intentional-stop marker: $(cat "$dir/home/state/.crew-stopped-t1" 2>&1)"
  printf '1\texit\n' > "$dir/home/state/.crew-stopped-t1"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "the repeated exit should refuse the same way"$'\n'"$out"
  [ "$(cat "$dir/home/state/.crew-stopped-t1" 2>/dev/null)" = "$(printf '1\texit')" ] \
    || fail "a refused exit removed or rewrote the marker an earlier deliberate stop left"
  pass "fm-control exit: a refused exit removes only the stop marker it wrote itself"
}
test_missing_tmux_endpoint_refuses_rather_than_claiming_a_stop() {
  local dir out rc
  dir=$(new_case gone)
  add_task "$dir" t1 claude
  : > "$dir/fake/windows"
  out=$(run_control "$dir" t1 exit); rc=$?
  # `missing` on tmux is not a finding about the endpoint. A task record carries
  # no socket identity for it, and any inventory describes only the tmux server
  # this process addresses, so a window that is merely on a server this seat
  # cannot reach is indistinguishable from one that was destroyed. exit refuses
  # rather than claim a stop it cannot see, and sends nothing to an address it
  # cannot trust. Reclaim of a destroyed endpoint is Herdr and Orca only
  # (docs/agent-control.md "Reclaiming a task whose endpoint is gone").
  expect_code 1 "$rc" "a tmux endpoint whose absence cannot be proven must refuse"
  assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
  [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint exit cannot trust"
  pass "fm-control exit: an unprovable tmux endpoint refuses instead of claiming the agent stopped"
}

# add_orca_closed_task <case-dir> <id> [harness]: an Orca task whose recorded terminal
# Orca reports closed in the task's own worktree, whose session Orca no longer
# sweeps, and whose worktree holds no process. An orca stub on the case's
# fakebin answers those reads and records any send as a literal, and an lsof
# stub answers the working-directory scan from fake/lsof, failing without it.
add_orca_closed_task() {
  local dir=$1 id=$2 harness=${3:-claude} wt
  add_task "$dir" "$id" "$harness" ship orca term-1
  wt=$(grep '^worktree=' "$dir/home/state/$id.meta" | cut -d= -f2-)
  wt=$(cd -P "$wt" && pwd -P)
  # Orca records its endpoint as terminal=, beside a window label.
  {
    sed "s|^window=.*|window=fm-$id|" "$dir/home/state/$id.meta"
    echo "terminal=term-1"
    echo "orca_worktree_id=wt-1::$wt"
  } > "$dir/home/state/$id.meta.new"
  mv "$dir/home/state/$id.meta.new" "$dir/home/state/$id.meta"
  printf '{"ok":true,"result":{"terminal":{"handle":"term-1","ptyId":"pty-1","connected":false,"writable":false,"exitCause":{"kind":"operator_close"},"executionHostId":"local","worktreePath":"%s"}}}\n' \
    "$wt" > "$dir/fake/orca-show"
  printf '{"ok":true,"result":{"worktrees":[{"sessions":[]}]}}\n' > "$dir/fake/orca-memory"
  printf 'p%s\nn%s\n' "$$" "$dir" > "$dir/fake/lsof"
  cat > "$dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
D=$FM_FAKE_DIR
case "$1 $2" in
  "terminal show")
    cat "$D/orca-show"
    exit "$(cat "$D/orca-show.exit" 2>/dev/null || echo 0)"
    ;;
  "diagnostics memory") cat "$D/orca-memory" ;;
  "terminal send")
    prev=
    for a in "$@"; do
      [ "$prev" != --text ] || printf '%s\n' "$a" >> "$D/literal"
      prev=$a
    done
    printf '{"ok":true}\n'
    ;;
  *) printf '{"ok":true}\n' ;;
esac
SH
  cat > "$dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
[ -f "$FM_FAKE_DIR/lsof" ] || exit 1
cat "$FM_FAKE_DIR/lsof"
SH
  chmod +x "$dir/fakebin/orca" "$dir/fakebin/lsof"
}

test_closed_orca_terminal_exit_reports_endpoint_gone() {
  local dir out rc
  dir=$(new_case orca-gone)
  add_orca_closed_task "$dir" t1
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on a closed, agent-free Orca terminal should succeed"$'\n'"$out"
  assert_contains "$out" "endpoint-gone" "the outcome should say the endpoint is gone"
  [ -z "$(literals "$dir")" ] || fail "a closed Orca terminal must not be sent an exit command"
  pass "fm-control exit: a closed Orca terminal with no agent left reports endpoint-gone and sends nothing"
}

# add_orca_stale_task <case-dir> <id>: an Orca task whose recorded terminal
# the post-reboot runtime no longer recognizes, recorded before the boot
# the kernel fixture names in the tests below.
add_orca_stale_task() {
  local dir=$1 id=$2
  add_orca_closed_task "$dir" "$id" "${3:-claude}"
  cat > "$dir/fakebin/awk" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 2 ] && [ "$2" = /proc/stat ]; then
  printf '%s\n' "${FM_TEST_ORCA_BOOT_EPOCH:-2000}"
  exit 0
fi
SH
  printf 'exec %q "$@"\n' "$(command -v awk)" >> "$dir/fakebin/awk"
  cat > "$dir/fakebin/sysctl" <<'SH'
#!/usr/bin/env bash
[ "$*" = '-n kern.boottime' ] || exit 1
printf '{ sec = %s, usec = 0 }\n' "${FM_TEST_ORCA_BOOT_EPOCH:-2000}"
SH
  chmod +x "$dir/fakebin/awk" "$dir/fakebin/sysctl"
  printf '{"ok":false,"error":{"code":"terminal_handle_stale","message":"terminal handle stale"}}\n' \
    > "$dir/fake/orca-show"
  echo 1 > "$dir/fake/orca-show.exit"
  echo "spawn_gen=s1000.4242.99" >> "$dir/home/state/$id.meta"
}

test_stale_orca_terminal_exit_reports_endpoint_gone_after_reboot() {
  local harness dir out rc
  for harness in claude droid; do
    dir=$(new_case "$harness"-orca-reboot-gone)
    add_orca_stale_task "$dir" t1 "$harness"
    out=$(FM_TEST_ORCA_BOOT_EPOCH=2000 run_control "$dir" t1 exit); rc=$?
    expect_code 0 "$rc" "exit on a pre-boot stale Orca terminal with no agent left should succeed"$'\n'"$out"
    assert_contains "$out" "endpoint-gone" "the outcome should say the endpoint is gone"
    [ -z "$(literals "$dir")" ] || fail "a stale Orca terminal must not be sent an exit command"
  done
  pass "fm-control exit: a stale Orca handle recorded before the host reboot reports endpoint-gone and sends nothing"
}

test_stale_orca_terminal_exit_refuses_a_surviving_agent_after_reboot() {
  local harness dir out rc standin agent wt
  standin=$(fm_agent_standin "$TMP_ROOT/standin-bin") \
    || { pass "SKIP: Orca reboot surviving-agent exit (no agent stand-in survives here)"; return 0; }
  for harness in claude droid; do
    dir=$(new_case "$harness"-orca-reboot-survivor)
    add_orca_stale_task "$dir" t1 "$harness"
    wt=$(grep '^worktree=' "$dir/home/state/t1.meta" | cut -d= -f2-)
    ln -sf "$standin" "$dir/fake/claude"
    bash -c '"$0" 600 & wait' "$dir/fake/claude" >/dev/null 2>&1 &
    agent=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(pgrep -P "$agent" 2>/dev/null)" ] && break; sleep 0.1; done
    printf 'p%s\nn%s\n' "$(pgrep -P "$agent" | head -1)" "$wt" > "$dir/fake/lsof"
    out=$(FM_TEST_ORCA_BOOT_EPOCH=2000 run_control "$dir" t1 exit); rc=$?
    pkill -P "$agent" 2>/dev/null || true
    kill "$agent" 2>/dev/null || true
    expect_code 1 "$rc" "exit must refuse a reboot-stale handle while an agent survives in its worktree"$'\n'"$out"
    assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
    assert_contains "$out" "an agent process still runs in" "the refusal should name the surviving agent"
    [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint exit cannot trust"
  done
  pass "fm-control exit: a reboot-stale Orca handle refuses while an agent survives in the recorded worktree"
}

test_stale_orca_terminal_exit_refuses_without_a_postdating_boot() {
  local harness dir out rc
  for harness in claude droid; do
    dir=$(new_case "$harness"-orca-reboot-unproven)
    add_orca_stale_task "$dir" t1 "$harness"
    out=$(FM_TEST_ORCA_BOOT_EPOCH=500 run_control "$dir" t1 exit); rc=$?
    expect_code 1 "$rc" "exit must refuse a stale handle the host boot does not postdate"$'\n'"$out"
    assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
    assert_contains "$out" "does not postdate" "the refusal should name the boot that does not postdate the handle"
    [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint exit cannot trust"
  done
  pass "fm-control exit: a stale Orca handle refuses when the host boot does not postdate its recorded evidence"
}

test_closed_orca_droid_exit_requires_session_end() {
  local dir out rc
  dir=$(new_case orca-droid-closed-no-marker)
  add_orca_closed_task "$dir" t1 droid
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a closed Droid terminal without SessionEnd must still refuse"$'\n'"$out"
  assert_not_contains "$out" "endpoint-gone" "closed Droid terminals must retain their non-reboot stop proof"
  [ -z "$(literals "$dir")" ] || fail "an unproven Droid endpoint must receive no input"
  pass "fm-control exit: closed Droid terminals retain their SessionEnd requirement"
}

# add_orca_connected_shell_task <case-dir> <id>: a connected Orca Droid
# terminal in its own worktree whose busy record is the current
# generation's idle droid-hook record, with no SessionEnd marker. The
# caller supplies the real shell session root in orca-memory.
add_orca_connected_shell_task() {
  local dir=$1 id=$2 wt gen
  add_orca_closed_task "$dir" "$id" droid
  wt=$(grep '^worktree=' "$dir/home/state/$id.meta" | cut -d= -f2-)
  wt=$(cd -P "$wt" && pwd -P)
  printf '{"ok":true,"result":{"terminal":{"handle":"term-1","ptyId":"pty-1","connected":true,"writable":true,"exitCause":null,"executionHostId":"local","worktreePath":"%s"}}}\n' \
    "$wt" > "$dir/fake/orca-show"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" "$id" idle \
    --gen "$gen" --source droid-hook --event stop >/dev/null
  echo "busy_gen=$gen" >> "$dir/home/state/$id.meta"
  printf '%s\n' "$gen" > "$dir/fake/connected-gen"
}

orca_connected_shell_run() {  # <case-dir> -> sets out and rc
  local dir=$1 fifo shell_pid
  fifo="$dir/fake/hold"
  mkfifo "$fifo"
  bash -c 'exec 3<>"$0"; read -r _ <&3' "$fifo" >/dev/null 2>&1 &
  shell_pid=$!
  printf '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty-1","pid":%s}]}]}}\n' \
    "$shell_pid" > "$dir/fake/orca-memory"
  out=$(run_control "$dir" t1 exit); rc=$?
  kill "$shell_pid" 2>/dev/null || true
  wait "$shell_pid" 2>/dev/null || true
}

# orca_exited_root_memory: Orca's sweep names, as the session root of pty-1, a
# real process that has exited and been reaped, while the terminal is still
# reported connected (observed on Orca 1.4.244).
orca_exited_root_memory() {  # <case-dir>
  local pid
  sleep 0 &
  pid=$!
  wait "$pid" 2>/dev/null || true
  [ -z "$(ps -p "$pid" -o pid= 2>/dev/null)" ] || fail "fixture pid $pid must be absent from the process table"
  printf '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty-1","pid":%s}]}]}}\n' \
    "$pid" > "$1/fake/orca-memory"
}

test_connected_orca_terminal_with_an_exited_root_exit_reports_stopped() {
  local dir out rc wt variant
  for variant in codex droid-idle droid-busy droid-live-scan; do
    dir=$(new_case "orca-exited-root-$variant")
    case "$variant" in
      droid*)
        add_orca_connected_shell_task "$dir" t1
        wt=$(grep '^worktree=' "$dir/home/state/t1.meta" | cut -d= -f2-)
        ;;
      *)
        add_orca_closed_task "$dir" t1 codex
        wt=$(grep '^worktree=' "$dir/home/state/t1.meta" | cut -d= -f2-)
        printf '{"ok":true,"result":{"terminal":{"handle":"term-1","ptyId":"pty-1","connected":true,"writable":true,"exitCause":null,"executionHostId":"local","worktreePath":"%s"}}}\n' \
          "$(cd -P "$wt" && pwd -P)" > "$dir/fake/orca-show"
        ;;
    esac
    case "$variant" in
      droid-busy)
        # A Droid that died mid-turn: its last record is the prompt's busy one.
        "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy \
          --gen "$(cat "$dir/fake/connected-gen")" --source droid-hook --event user-prompt-submit >/dev/null
        ;;
      droid-live-scan) printf 'p999\nn%s\n' "$(cd -P "$wt" && pwd -P)" >> "$dir/fake/lsof" ;;
    esac
    orca_exited_root_memory "$dir"
    out=$(run_control "$dir" t1 exit); rc=$?
    [ -z "$(literals "$dir")" ] || fail "a connected $variant terminal whose session root exited must not be sent an exit command"
    if [ "$variant" = droid-live-scan ]; then
      expect_code 1 "$rc" "exit must refuse while a Droid process works in the worktree"$'\n'"$out"
      assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
      assert_contains "$out" "a droid process working in" "the refusal should name the Droid scan"
      continue
    fi
    expect_code 0 "$rc" "exit on a connected $variant terminal whose session root exited should succeed"$'\n'"$out"
    assert_contains "$out" endpoint-gone "a connected $variant terminal whose session root exited should report endpoint-gone"
    [ ! -e "$dir/home/state/t1.droid-session-end" ] || fail "the absence proof must not synthesize a SessionEnd marker"
  done
  pass "fm-control exit: a connected Orca terminal whose session root exited reports endpoint-gone without a Droid idle record, refuses a live Droid in the worktree, and sends nothing"
}

test_connected_orca_droid_shell_exit_reports_already_stopped() {
  local dir out rc wt
  dir=$(new_case orca-droid-connected-shell)
  add_orca_connected_shell_task "$dir" t1
  orca_connected_shell_run "$dir"
  expect_code 0 "$rc" "exit on a connected owned Droid shell with no marker but a dead tree, idle current record, and clean scan should succeed"$'\n'"$out"
  assert_contains "$out" "already-stopped" "the connected-shell proof should report the agent already stopped"
  [ -z "$(literals "$dir")" ] || fail "a proven-stopped Droid shell must not be sent an exit command"
  [ ! -e "$dir/home/state/t1.droid-session-end" ] || fail "the absence proof must not synthesize a SessionEnd marker"
  wt=$(grep '^worktree=' "$dir/home/state/t1.meta" | cut -d= -f2-)
  [ -d "$wt" ] || fail "the connected-shell exit must preserve the worktree"
  pass "fm-control exit: a connected owned Droid shell proves the agent stopped without a SessionEnd marker"
}

test_connected_orca_droid_shell_exit_refuses_wrong_generation_and_live_scan() {
  local dir out rc wt gen
  dir=$(new_case orca-droid-connected-wrong-gen)
  add_orca_connected_shell_task "$dir" t1
  printf 'g-other-generation\n' > "$dir/home/state/t1.droid-session-end"
  orca_connected_shell_run "$dir"
  expect_code 1 "$rc" "a SessionEnd marker from another generation must refuse the connected-shell proof"$'\n'"$out"
  assert_not_contains "$out" "already-stopped" "a wrong-generation marker must not report a stop"
  [ -z "$(literals "$dir")" ] || fail "a wrong-generation endpoint must receive no input"

  dir=$(new_case orca-droid-connected-live-scan)
  add_orca_connected_shell_task "$dir" t1
  wt=$(grep '^worktree=' "$dir/home/state/t1.meta" | cut -d= -f2-)
  printf 'p999\nn%s\n' "$wt" > "$dir/fake/lsof"
  orca_connected_shell_run "$dir"
  expect_code 1 "$rc" "a live Droid process in the worktree must refuse the connected-shell proof"$'\n'"$out"
  assert_not_contains "$out" "already-stopped" "a live worktree process must not report a stop"
  [ -z "$(literals "$dir")" ] || fail "an endpoint with a live worktree process must receive no input"
  gen=$(cat "$dir/fake/connected-gen")
  [ -n "$gen" ] || fail "connected-shell fixture lost its generation"
  pass "fm-control exit: the connected-shell proof refuses a wrong-generation marker and a live worktree process"
}

test_closed_orca_terminal_exit_refuses_without_the_worktree_scan() {
  local dir out rc
  dir=$(new_case orca-noscan)
  add_orca_closed_task "$dir" t1
  rm -f "$dir/fake/lsof"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "exit must refuse when a surviving agent in the worktree cannot be ruled out"$'\n'"$out"
  assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
  assert_contains "$out" "could not be read" "the refusal should name the scan that failed"
  [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint exit cannot trust"
  pass "fm-control exit: a closed Orca terminal refuses when the worktree scan cannot be read"
}

test_interrupt_sends_no_keys_when_the_visible_pane_cannot_be_read() {
  local dir out rc
  dir=$(new_case capture-fail-interrupt)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(FM_FAKE_COMPOSER_READ_FAIL=1 run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupt must refuse when the visible pane cannot be read"$'\n'"$out"
  assert_contains "$out" "could not read the visible pane" \
    "a failed pane read must refuse rather than send a lifecycle key"
  [ -z "$(keys_sent "$dir")" ] || fail "no lifecycle key may be sent when the pane cannot be read: $(keys_sent "$dir")"
  [ -z "$(literals "$dir")" ] || fail "no text may be typed when the pane cannot be read: $(literals "$dir")"
  pass "fm-control interrupt: an unreadable pane sends no keys"
}

test_busy_exit_sends_no_keys_when_the_visible_pane_cannot_be_read() {
  local dir out rc gen
  dir=$(new_case capture-fail-busy-exit)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(FM_FAKE_COMPOSER_READ_FAIL=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "busy exit must refuse when the visible pane cannot be read"$'\n'"$out"
  assert_contains "$out" "could not read the visible pane" \
    "a failed pane read must refuse rather than interrupt first"
  [ -z "$(keys_sent "$dir")" ] || fail "no interrupt key may be sent when the pane cannot be read: $(keys_sent "$dir")"
  [ -z "$(literals "$dir")" ] || fail "no exit command may be typed when the pane cannot be read: $(literals "$dir")"
  pass "fm-control exit: an unreadable pane sends no keys even when the agent is busy"
}

test_interrupt_refuses_when_no_agent_runs() {
  local dir out rc
  dir=$(new_case nointerrupt)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupting a stopped agent should refuse"
  assert_contains "$out" "nothing to interrupt" "the refusal should say there is no agent"
  [ -z "$(keys_sent "$dir")" ] || fail "no key should reach a stopped agent"
  pass "fm-control interrupt: refuses when no agent is running rather than keying a shell"
}

test_ambiguous_endpoint_refuses() {
  local dir out rc
  dir=$(new_case ambiguous)
  add_task "$dir" t1 claude
  alive_as "$dir" some-unrelated-process
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unattributed endpoint should refuse"
  assert_contains "$out" "positively classified" "the refusal should name the missing attribution"
  [ -z "$(literals "$dir")" ] || fail "an unattributed endpoint must receive no bytes"
  pass "fm-control exit: an endpoint whose process cannot be attributed refuses"
}

test_busy_agent_is_interrupted_before_the_exit_command() {
  local dir out rc
  dir=$(new_case busy)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  # Arm the semantic busy contract and record a busy turn, exactly as the
  # harness's own lifecycle hook would.
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a busy agent should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir")" = "Escape" ] \
    || fail "a busy agent should be interrupted once before its exit command, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should follow the interrupt"
  pass "fm-control exit: a busy agent receives interrupt delivery before the exit command"
}

test_busy_exit_after_interrupt_clears_the_composer() {
  local dir out rc gen
  dir=$(new_case busy-cleared)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf 'i' > "$dir/fake/composer"
  : > "$dir/fake/composer-after-interrupt"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "a busy agent whose composer is empty after interrupt should exit"$'\n'"$out"
  [ "$(keys_sent "$dir")" = "Escape" ] \
    || fail "the interrupt should still be delivered first, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should follow a cleared composer"
  pass "fm-control exit: a busy agent whose composer is empty after interrupt still exits"
}

test_busy_exit_refuses_text_that_returns_after_interrupt() {
  local dir out rc gen
  dir=$(new_case busy-returns)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf 'i' > "$dir/fake/composer-after-interrupt"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "text that returns after interrupt must refuse"$'\n'"$out"
  assert_contains "$out" "composer visibly holds pending text" \
    "the refusal should name the pending composer text"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "pending text after interrupt must leave the old agent running"
  assert_no_grep "/exit" "$dir/fake/literal" \
    "the exit command must not be concatenated onto text that returned after interrupt"
  pass "fm-control exit: text that comes back after the interrupt still refuses"
}

test_busy_exit_refuses_a_usage_limit_pane_after_interrupt() {
  local dir out rc gen
  dir=$(new_case busy-limit-after)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf '%s\n' \
    'You have hit your weekly limit for Opus.' \
    '' \
    ' ❯ 1. Switch to Sonnet' \
    '   2. Wait for the limit to reset' \
    '   3. Buy more credits' \
    '' \
    'Enter to confirm · Esc to cancel' > "$dir/fake/pane-after-interrupt"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a usage-limit pane after interrupt must refuse"$'\n'"$out"
  assert_contains "$out" "usage-limit screen" \
    "the refusal should name the usage-limit screen"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a usage-limit pane after interrupt must leave the old agent running"
  assert_no_grep "/exit" "$dir/fake/literal" \
    "the exit command must not be typed into a usage-limit pane that appeared after interrupt"
  grep -qx Enter "$dir/fake/keys" \
    && fail "Enter must not be sent into a usage-limit pane after interrupt: $(cat "$dir/fake/keys")"
  pass "fm-control exit: a usage-limit pane that appears after interrupt still refuses"
}

exit_picker_screen() {
  printf '%s\n' \
    'Background work is running' \
    '❯ 1. Exit and stop tasks' \
    'The following will stop when you exit:' \
    'shell · sleep 300' \
    '  2. Move to background and exit' \
    '  3. Stay' \
    'Enter to confirm · Esc to cancel'
}

test_exit_refuses_an_open_background_picker() {
  local dir out rc
  dir=$(new_case open-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/pane"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an open exit picker should refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "Esc" "the refusal must not name a dismissal key"
  [ ! -s "$dir/fake/literal" ] || fail "an open picker must not be typed into"
  [ ! -s "$dir/fake/keys" ] || fail "an open picker must receive no keys"
  pass "fm-control exit: an already-open background-task picker is not typed into"
}

test_exit_refuses_the_confirming_enter() {
  local dir out rc enters
  dir=$(new_case confirm-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/after-enter"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "the confirming Enter should refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "Esc" "the refusal must not name a dismissal key"
  [ "$(literals "$dir")" = /exit ] || fail "the exit command should still be typed, got '$(literals "$dir")'"
  enters=$(grep -c '^Enter$' "$dir/fake/keys" || true)
  [ "$enters" -eq 1 ] || fail "only the submitting Enter should be sent, got $enters"
  pass "fm-control exit: the Enter that opens the background-task picker is not followed by a confirming Enter"
}

# The submit reads a cleared composer before the picker renders, so it reports
# delivery and no read inside it sees the picker. Exit's own read after the
# stop wait times out must still name the dialog.
test_exit_names_a_picker_that_renders_after_the_submit() {
  local dir out rc enters
  dir=$(new_case late-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/after-enter"
  printf '1' > "$dir/fake/after-enter-late"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "a picker that renders after the submit should refuse"$'\n'"$out"
  [ "$(cat "$dir/fake/after-enter-late")" = 0 ] \
    || fail "the submit should have read the ordinary pane once after Enter"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "did not stop within" \
    "a recognised picker must not fall back to the generic timeout message"
  enters=$(grep -c '^Enter$' "$dir/fake/keys" || true)
  [ "$enters" -eq 1 ] || fail "only the submitting Enter should be sent, got $enters"
  pass "fm-control exit: a picker that renders after the submit returned is named when the stop wait times out"
}

test_idle_agent_is_not_interrupted() {
  local dir out rc gen
  dir=$(new_case idle)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source fm-spawn --event seed)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an idle agent should succeed"$'\n'"$out"
  [ -z "$(keys_sent "$dir")" ] \
    || fail "an idle agent needs no interrupt, got keys: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should still be sent"
  pass "fm-control exit: an idle agent goes straight to its exit command"
}

test_exit_drops_meta_busy_gen_with_the_sidecar() {
  local dir out rc gen changed
  dir=$(new_case codex-retire)
  add_task "$dir" t1 codex
  alive_as "$dir" codex
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  grep -v '^busy_gen=' "$dir/home/state/t1.meta" > "$dir/expected.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a codex agent should succeed"$'\n'"$out"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire the busy sidecar and record"
  changed=$(diff "$dir/expected.meta" "$dir/home/state/t1.meta") \
    || fail "exit should drop only busy_gen from the task record:"$'\n'"$changed"
  pass "fm-control exit: retiring a codex incarnation drops busy_gen with the sidecar"
}

test_interrupt_without_acknowledgement_preserves_busy_state() {
  local dir gen before after out rc
  dir=$(new_case unconfirmed)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "an interrupt without acknowledgement should still deliver"$'\n'"$out"
  after=$(cat "$dir/home/state/t1.busy-state")
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "an interrupt must leave the task record's busy_gen in place"
  [ "$after" = "$before" ] || fail "an unconfirmed interrupt must preserve adapter-owned busy state"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "the result should distinguish delivery proof from unconfirmed cancellation"
  assert_not_contains "$out" "cancel=confirmed" \
    "an adapter without acknowledgement must not report cancellation"
  pass "fm-control interrupt: unconfirmed delivery preserves observed busy state"
}

test_muse_interrupt_confirms_adapter_acknowledgement() {
  local dir root log out rc
  dir=$(new_case confirmed)
  add_task "$dir" t1 muse
  alive_as "$dir" muse
  root="$dir/muse-sessions"
  log="$root/2026/08/08/session-1/session.jsonl"
  mkdir -p "$(dirname "$log")"
  printf '%s\n' \
    "{\"schema_version\":1,\"payload_type\":\"runtime.session.metadata\",\"payload\":{\"kind\":\"metadata\",\"record\":{\"workspace_root\":\"$dir/wt-t1\"}}}" \
    '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"started","prompt":"work"}}}' > "$log"
  printf 'sessions_root=%s\nworkspace_root=%s\nbinding_id=test\n' \
    "$root" "$dir/wt-t1" > "$dir/home/state/t1.muse-session"
  out=$(FM_FAKE_MUSE_LOG="$log" run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "muse interrupt should observe its adapter acknowledgement"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=confirmed" \
    "the result should report muse's cancelled terminal acknowledgement"
  pass "fm-control interrupt: muse confirms cancellation from its session log"
}

test_interrupt_revalidates_agent_after_acknowledgement_wait() {
  local dir root log out rc
  dir=$(new_case ack-race)
  add_task "$dir" t1 muse
  alive_as "$dir" muse
  root="$dir/muse-sessions"
  log="$root/2026/08/08/session-1/session.jsonl"
  mkdir -p "$(dirname "$log")"
  printf '%s\n' \
    "{\"schema_version\":1,\"payload_type\":\"runtime.session.metadata\",\"payload\":{\"kind\":\"metadata\",\"record\":{\"workspace_root\":\"$dir/wt-t1\"}}}" \
    '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"started","prompt":"work"}}}' > "$log"
  printf 'sessions_root=%s\nworkspace_root=%s\nbinding_id=test\n' \
    "$root" "$dir/wt-t1" > "$dir/home/state/t1.muse-session"
  out=$(FM_FAKE_MUSE_LOG="$log" FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK=1 \
    run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupt should fail when the agent stops during acknowledgement polling"
  assert_contains "$out" "agent is 'dead' after its interrupt key" \
    "the final postcondition should observe the agent after acknowledgement polling"
  assert_not_contains "$out" "interrupt-delivered" \
    "a stale pre-wait liveness proof must not be published"
  pass "fm-control interrupt: postconditions are revalidated after acknowledgement polling"
}

test_exit_accepts_agent_stopped_by_busy_interrupt() {
  local dir out rc gen
  dir=$(new_case interrupt-stops)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(FM_FAKE_INTERRUPT_STOPS_AGENT=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should accept a busy agent stopped by interrupt"$'\n'"$out"
  assert_contains "$out" "stopped t1 harness=claude" \
    "the authoritative gone-state should complete exit successfully"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "exit should deliver the busy agent's interrupt sequence"
  [ -z "$(literals "$dir")" ] \
    || fail "exit should not type a command after interrupt already stopped the agent"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire busy wiring for an agent stopped by interrupt"
  pass "fm-control exit: an interrupt-stopped agent satisfies the gone-state postcondition"
}

test_agent_that_does_not_stop_fails_closed() {
  local dir out rc gen
  dir=$(new_case stubborn)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "an agent that ignores its exit command should fail closed"
  assert_contains "$out" "did not stop" "the failure should say the agent did not stop"
  assert_contains "$out" "exit-delivered t1 interrupt=delivered verified=agent-alive cancel=unconfirmed exit-command=delivered agent-state=alive exit=unconfirmed" \
    "the failure should distinguish delivered lifecycle input from the unconfirmed exit"
  assert_not_contains "$out" "nothing was changed" \
    "the failure must not deny the lifecycle input that was delivered"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "a stubborn busy agent should receive its interrupt sequence"
  [ "$(literals "$dir")" = /exit ] \
    || fail "a stubborn busy agent should receive its exit command"
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "a failed exit must leave busy_gen in the task record"
  pass "fm-control exit: a stubborn agent reports delivered input and an unconfirmed exit"
}

test_grok_interrupt_without_acknowledgement_reports_unconfirmed() {
  local dir out rc
  dir=$(new_case nosettle)
  add_task "$dir" t1 grok
  alive_as "$dir" grok
  printf '╭────╮\n│    │\n╰────╯\n Ctrl+c:cancel\n' > "$dir/fake/pane"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "grok interrupt delivery should not depend on inferred cancellation"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "a rendered busy hint is not a cancellation acknowledgement"
  pass "fm-control interrupt: grok reports delivery without claiming cancellation"
}

test_grok_idle_footer_does_not_confirm_cancellation() {
  local dir out rc
  dir=$(new_case settles)
  add_task "$dir" t1 grok
  alive_as "$dir" grok
  printf '╭────╮\n│    │\n╰────╯\n Shift+Tab:mode │ Ctrl+.:shortcuts\n' > "$dir/fake/pane"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "grok interrupt delivery should succeed"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "an idle footer is not an explicit cancellation acknowledgement"
  [ "$(keys_sent "$dir")" = "C-c" ] || fail "grok should receive C-c, got: $(keys_sent "$dir")"
  pass "fm-control interrupt: grok's idle footer does not confirm cancellation"
}

# --- 6. marker non-regression -----------------------------------------------

test_secondmate_control_command_carries_no_marker() {
  local dir out rc typed home
  dir=$(new_case sm-marker)
  home="$dir/home"
  add_task "$dir" domain claude secondmate
  # A secondmate's worktree IS its home; give it the marker its records need.
  printf '%s\n' domain > "$dir/wt-domain/.fm-secondmate-home"
  alive_as "$dir" claude
  out=$(run_control "$dir" domain exit); rc=$?
  expect_code 0 "$rc" "exiting a secondmate's agent should succeed"$'\n'"$out"
  typed=$(literals "$dir")
  [ "$typed" = "/exit" ] \
    || fail "a secondmate control command must be the bare exit command, got: $typed"
  case "$typed" in
    *"$FM_FROMFIRST_MARK"*) fail "a control command must never carry the from-firstmate marker" ;;
  esac
  case "$typed" in
    *corr=*) fail "a control command must never carry a pending-reply correlation id" ;;
  esac
  [ -z "$(find "$home/state/pending-replies" -type f 2>/dev/null | head -n 1)" ] \
    || fail "a control command must not open a pending-reply expectation"
  pass "fm-control: a lifecycle command to a secondmate is unmarked and opens no reply expectation"
}

test_fm_send_still_marks_the_same_secondmate_task() {
  local dir log out rc
  dir=$(new_case sm-send)
  add_task "$dir" domain claude secondmate
  log="$dir/fake/sendlog"
  : > "$log"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_SEND_SETTLE=0 FM_ROOT_OVERRIDE="$dir/home" \
    "$SEND" domain "audit the build" 2>&1); rc=$?
  expect_code 0 "$rc" "fm-send to a secondmate should still succeed"$'\n'"$out"
  # The marked steer rides fm-send's durable inbox plane; only the doorbell is
  # typed, so the marker is asserted on the recorded body.
  case "$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" \
    "$dir/home/state/domain.inbox/001.msg")" in
    "$FM_FROMFIRST_MARK"*) : ;;
    *) fail "fm-send must still mark a kind=secondmate target: $(literals "$dir")" ;;
  esac
  pass "fm-control's arrival leaves fm-send's from-firstmate marking untouched"
}

# Only an adapter whose runtime records an exact per-pane agent session has a
# relaunch resume form, and only a reference its OWN agent reported may be
# handed to it: resuming another adapter's reference would inject that agent's
# conversation into this launch. Every other pair must print nothing so the
# relaunch stays a fresh session exactly as it does today.
test_relaunch_resume_flag_is_per_adapter_and_reference_owner() {
  local got harness label want
  # (harness | registered agent label | expected flag) lines, written out
  # independently of the implementation.
  local cases='pi|pi|--session
pi-signed|pi|--session
pi||
pi-signed||
pi|codex|
pi-signed|claude|
claude|claude|
codex|codex|
opencode|opencode|
omp|omp|
grok|grok|
kimi|kimi|
cursor|cursor|
muse|muse|
rovo|rovo|
agy|agy|'
  while IFS='|' read -r harness label want; do
    [ -n "$harness" ] || continue
    got=$(fm_control_relaunch_resume_flag "$harness" "$label") \
      || fail "the resume-flag lookup must never fail; it did for '$harness'/'$label'"
    [ "$got" = "$want" ] \
      || fail "$harness with a '$label' registration should print '$want', got '$got'"
  done <<EOF
$cases
EOF
  pass "fm-control-lib: only a runtime's own recorded session has a relaunch resume form"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit
fi

test_exit_types_each_harness_verified_command
test_opencode_exit_matches_recorded_major
test_opencode2_exit_retries_ctrl_c_once
test_interrupt_sends_each_harness_verified_key
test_devin_interrupt_invalidates_busy
test_devin_idle_interrupt_sends_one_press
test_devin_exit_after_turn_ended_types_quit_once
test_devin_interrupt_dismisses_revert_picker
test_devin_stuck_picker_refuses_and_exit_types_nothing
test_opencode_interrupts_twice_and_others_once
test_unverified_harness_is_refused
test_harness_family_resolution
test_relaunch_resume_flag_is_per_adapter_and_reference_owner
test_prefixed_recorded_harness_reaches_each_control_verb
test_backend_key_capability_matrix
test_harness_kind_capability
test_orca_refuses_an_escape_harness_interrupt
test_orca_droid_interrupt_refuses_when_the_visible_pane_cannot_be_read
test_droid_secondmate_relaunch_refuses_before_stopping
test_orca_droid_secondmate_relaunch_preflight_refuses_before_stopping
test_orca_droid_relaunch_refuses_a_non_droid_replacement_before_stopping
test_orca_droid_second_exit_is_idempotent
test_orca_droid_exit_then_relaunch_is_admitted
test_orca_droid_live_exit_without_marker_preserves_relaunch_proof
test_unverified_state_backends_refuse_stop_verbs
test_backend_restricted_relaunch_off_tmux_and_herdr_refuses_before_stopping
test_state_verified_backends_are_exactly_tmux_herdr_orca_and_rex
test_window_label_is_refused_with_the_exact_id
test_explicit_endpoint_is_refused
test_unknown_task_is_refused
test_expected_spawn_gen_binds_interrupt
test_required_record_token_binds_interrupt
test_unremovable_stale_lease_refuses_with_exit_6
test_record_bound_to_another_task_is_refused
test_remote_secondmate_is_refused_by_placement
test_interrupt_and_exit_lock_before_task_state_resolution
test_verb_allowlist_is_closed
test_resume_is_refused_with_its_reason
test_relaunch_only_flags_are_rejected_on_other_verbs
test_already_stopped_exit_is_idempotent
test_exit_records_the_intentional_stop_marker_for_crew_only
test_refused_exit_leaves_no_intentional_stop_marker
test_missing_tmux_endpoint_refuses_rather_than_claiming_a_stop
test_closed_orca_terminal_exit_reports_endpoint_gone
test_closed_orca_terminal_exit_refuses_without_the_worktree_scan
test_closed_orca_droid_exit_requires_session_end
test_connected_orca_droid_shell_exit_reports_already_stopped
test_connected_orca_terminal_with_an_exited_root_exit_reports_stopped
test_connected_orca_droid_shell_exit_refuses_wrong_generation_and_live_scan
test_stale_orca_terminal_exit_reports_endpoint_gone_after_reboot
test_stale_orca_terminal_exit_refuses_a_surviving_agent_after_reboot
test_stale_orca_terminal_exit_refuses_without_a_postdating_boot
test_interrupt_sends_no_keys_when_the_visible_pane_cannot_be_read
test_busy_exit_sends_no_keys_when_the_visible_pane_cannot_be_read
test_interrupt_refuses_when_no_agent_runs
test_ambiguous_endpoint_refuses
test_busy_agent_is_interrupted_before_the_exit_command
test_busy_exit_after_interrupt_clears_the_composer
test_busy_exit_refuses_text_that_returns_after_interrupt
test_busy_exit_refuses_a_usage_limit_pane_after_interrupt
test_idle_agent_is_not_interrupted
test_exit_drops_meta_busy_gen_with_the_sidecar
test_exit_refuses_an_open_background_picker
test_exit_refuses_the_confirming_enter
test_exit_names_a_picker_that_renders_after_the_submit
test_interrupt_without_acknowledgement_preserves_busy_state
test_muse_interrupt_confirms_adapter_acknowledgement
test_interrupt_revalidates_agent_after_acknowledgement_wait
test_exit_accepts_agent_stopped_by_busy_interrupt
test_agent_that_does_not_stop_fails_closed
test_grok_interrupt_without_acknowledgement_reports_unconfirmed
test_grok_idle_footer_does_not_confirm_cancellation
test_secondmate_control_command_carries_no_marker
test_fm_send_still_marks_the_same_secondmate_task
