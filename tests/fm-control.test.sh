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
. "$ROOT/bin/fm-marker-lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SEND="$ROOT/bin/fm-send.sh"
# fm_test_tmproot's own cleanup trap fires when its command substitution exits,
# so recreate the root before resolving it and clean it up from this file's trap.
TMP_ROOT=$(fm_test_tmproot fm-control)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
trap 'rm -rf "$TMP_ROOT"' EXIT

VERIFIED_HARNESSES="claude codex opencode pi pi-signed grok kimi cursor muse omp devin commandcode cortex abacusai"

# The expectation table, written out independently of the implementation so a
# silent change to either side shows up here. The fourth field is the composer
# clear that must FOLLOW the interrupt key, empty for every adapter that leaves
# its composer empty on cancel.
verified_adapter_contract() {  # <harness> -> exit command, interrupt key, repeat, clear key
  case "$1" in
    claude) printf '/exit\tEscape\t1\t\n' ;;
    abacusai) printf '/exit\tEscape\t1\t\n' ;;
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
#   cursor   optional zero-based cursor row for that pane, so a modelled
#            screen can park the cursor inside the shape under test.
#   key-times  every named key with its wall-clock send time.
#   on-escape, on-capture  optional executables run on each Escape key and each
#            capture-pane, for an event that must land at that exact moment.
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
      if [ "$payload" = Escape ] && [ -x "$D/on-escape" ]; then "$D/on-escape"; fi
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
          elif [ -f "$D/cursor" ]; then
            cat "$D/cursor"; printf '\n'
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
    if [ -x "$D/on-capture" ]; then "$D/on-capture"; fi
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
    if [ -f "$D/devin" ]; then devin_screen "$(cat "$D/devin")"; elif [ -f "$D/pane" ]; then cat "$D/pane"; else printf '╭────╮\n│    │\n╰────╯\n'; fi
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

# abacusai fires no hook on an interrupt, so fm-control settles its busy record
# from the version-pinned screen read: idle only when the screen proves no turn
# runs on the recorded verified version, unknown otherwise, and never fabricated
# over a newer vendor event.
abacusai_case() {  # <name> <version> <screen-rows...>
  local dir name=$1 version=$2
  shift 2
  dir=$(new_case "$name")
  add_task "$dir" t1 abacusai
  printf 'abacusai_version=%s\n' "$version" >> "$dir/home/state/t1.meta"
  alive_as "$dir" abacusai
  printf '%s\n' "$@" > "$dir/fake/pane"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy --gen "$gen" \
    --source abacusai-hook --event user-prompt-submit >/dev/null
  printf '%s\n' "$dir"
}

test_abacusai_interrupt_settles_busy_from_pinned_screen() {
  local dir out gen status_row='────────────── Example Model • /work/project'
  dir=$(abacusai_case abacusai-idle 2.10.23 '◌ 1 abandoned (ctrl+o to expand)' '● Interrupted by user' "$status_row" '❯' '────')
  out=$(run_control "$dir" t1 interrupt) || fail "abacusai interrupt failed: $out"
  assert_contains "$out" 'cancel=unconfirmed screen=idle' 'abacusai interrupt did not report the screen read'
  assert_grep 'state=idle source=abacusai-screen event=interrupt' "$dir/home/state/t1.busy-state" 'interrupted abacusai turn stayed busy'
  [ "$(keys_sent "$dir")" = Escape ] || fail "abacusai interrupt should send one Escape, got: $(keys_sent "$dir")"
  dir=$(abacusai_case abacusai-working 2.10.23 ' ↑ Scripting... 9s (esc/ctrl+c to interrupt)' "$status_row" '❯ enter to queue · ctrl+x ctrl+s to steer' '────')
  out=$(run_control "$dir" t1 interrupt) || fail "abacusai interrupt failed: $out"
  assert_contains "$out" 'screen=working' 'a still-running abacusai turn was not reported'
  assert_grep 'state=unknown source=abacusai-screen event=interrupt' "$dir/home/state/t1.busy-state" 'a still-running abacusai turn was not invalidated'
  dir=$(abacusai_case abacusai-unpinned 2.11.0 '● Interrupted by user' "$status_row" '❯' '────')
  out=$(run_control "$dir" t1 interrupt) || fail "abacusai interrupt failed: $out"
  assert_contains "$out" 'screen=unverified-version' 'an unverified abacusai version trusted the screen'
  assert_grep 'state=unknown source=abacusai-screen event=interrupt' "$dir/home/state/t1.busy-state" 'an unverified abacusai version closed the record idle'
  pass "fm-control abacusai interrupt: one Escape, idle only from the pinned screen read, unknown otherwise"
}

# abacusai_busy_after_read <case-dir> <event>: after the Escape, abacusai's
# viewport is read once for the Rewind picker and then by the settle read. At
# that settle read, which still shows the idle pane, <event> lands as a busy
# hook; every later read shows the running turn the event belongs to.
# post-key-captures counts the reads so the test can prove the retry read
# again.
abacusai_busy_after_read() {  # <case-dir> <event>
  local dir=$1 event=$2
  printf '%s\n' ' ↑ Scripting... 9s (esc/ctrl+c to interrupt)' '────────────── Example Model • /work/project' \
    '❯ enter to queue · ctrl+x ctrl+s to steer' '────' > "$dir/fake/working"
  cat > "$dir/fake/on-capture" <<SH
#!/bin/sh
[ -e "$dir/fake/keys" ] || exit 0
n=\$(( \$(cat "$dir/fake/post-key-captures" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$n" > "$dir/fake/post-key-captures"
if [ "\$n" -eq 2 ]; then
  : > "$dir/fake/fired"
  exec "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy --current-gen --source abacusai-hook --event $event
fi
[ "\$n" -lt 3 ] || cp "$dir/fake/working" "$dir/fake/pane"
SH
  chmod +x "$dir/fake/on-capture"
}

test_abacusai_interrupt_keeps_newer_and_idle_records() {
  local dir out before status_row='────────────── Example Model • /work/project'
  # The turn's own Stop lands with the Escape: the screen read must not
  # overwrite that newer vendor event.
  dir=$(abacusai_case abacusai-race 2.10.23 '● done' "$status_row" '❯' '────')
  printf '#!/bin/sh\nexec "%s" apply "%s" t1 idle --current-gen --source abacusai-hook --event stop --turn-ended\n' \
    "$ROOT/bin/fm-busy-event.sh" "$dir/home/state" > "$dir/fake/on-escape"
  chmod +x "$dir/fake/on-escape"
  out=$(run_control "$dir" t1 interrupt) || fail "abacusai interrupt failed: $out"
  assert_contains "$out" 'screen=superseded' 'a hook that landed after the Escape was overwritten'
  assert_grep 'state=idle source=abacusai-hook event=stop' "$dir/home/state/t1.busy-state" 'the newer Stop record was not kept'
  # A late PostToolUse from the interrupted turn over a screen that still reads
  # idle when read again is not a reason to leave the record busy: the idle
  # close is retried against the fresh seq.
  dir=$(abacusai_case abacusai-busy-race 2.10.23 '● Interrupted by user' "$status_row" '❯' '────')
  printf '#!/bin/sh\nexec "%s" apply "%s" t1 busy --current-gen --source abacusai-hook --event post-tool-use\n' \
    "$ROOT/bin/fm-busy-event.sh" "$dir/home/state" > "$dir/fake/on-escape"
  chmod +x "$dir/fake/on-escape"
  out=$(run_control "$dir" t1 interrupt) || fail "abacusai interrupt failed: $out"
  assert_contains "$out" 'screen=idle' 'a busy event landing after the Escape left the record superseded'
  assert_grep 'state=idle source=abacusai-screen event=interrupt' "$dir/home/state/t1.busy-state" 'a busy event landing after the Escape stayed busy over an idle screen'
  # A busy event landing between the idle screen read and the write, from a
  # turn that is running (a queued prompt's UserPromptSubmit, or a PostToolUse
  # from work the Escape did not stop), shows on the screen read again: the
  # record must stay busy, never closed idle.
  local event
  for event in user-prompt-submit post-tool-use; do
    dir=$(abacusai_case "abacusai-$event-after-read" 2.10.23 '● Interrupted by user' "$status_row" '❯' '────')
    abacusai_busy_after_read "$dir" "$event"
    out=$(run_control "$dir" t1 interrupt) || fail "abacusai interrupt failed: $out"
    [ -e "$dir/fake/fired" ] || fail "the $event fixture never fired at the settle read"
    [ "$(cat "$dir/fake/post-key-captures")" -ge 3 ] || fail "the idle close was not retried with a fresh screen read after $event"
    assert_contains "$out" 'screen=superseded' "a $event after the idle read was overwritten"
    assert_grep "state=busy source=abacusai-hook event=$event" "$dir/home/state/t1.busy-state" "a running turn's $event after the idle read was recorded idle"
  done
  # A late PostToolUse on the Escape followed by that UserPromptSubmit still
  # leaves the new turn busy.
  dir=$(abacusai_case abacusai-tool-then-submit 2.10.23 '● Interrupted by user' "$status_row" '❯' '────')
  printf '#!/bin/sh\nexec "%s" apply "%s" t1 busy --current-gen --source abacusai-hook --event post-tool-use\n' \
    "$ROOT/bin/fm-busy-event.sh" "$dir/home/state" > "$dir/fake/on-escape"
  chmod +x "$dir/fake/on-escape"
  abacusai_busy_after_read "$dir" user-prompt-submit
  out=$(run_control "$dir" t1 interrupt) || fail "abacusai interrupt failed: $out"
  [ -e "$dir/fake/fired" ] || fail 'the UserPromptSubmit fixture never fired after the Escape'
  assert_contains "$out" 'screen=superseded' 'a UserPromptSubmit after a late PostToolUse was overwritten'
  assert_grep 'state=busy source=abacusai-hook event=user-prompt-submit' "$dir/home/state/t1.busy-state" 'a new turn after a late PostToolUse was recorded idle'
  # An Escape on a worker its own Stop already closed keeps that record when
  # the screen proves nothing either way (here a typed draft).
  dir=$(abacusai_case abacusai-kept 2.10.23 '● done' "$status_row" '❯ a draft the captain typed' '────')
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 idle --current-gen --source abacusai-hook --event stop >/dev/null
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt) || fail "abacusai interrupt failed: $out"
  assert_contains "$out" 'screen=unknown record=kept' 'an idle record was downgraded by an undecided screen'
  [ "$(cat "$dir/home/state/t1.busy-state")" = "$before" ] || fail 'the kept idle record changed'
  # A stray Escape that opens the Rewind picker is closed with one more Escape,
  # never Enter, after the press gap.
  dir=$(abacusai_case abacusai-rewind 2.10.23 '● Interrupted by user' "$status_row" '❯' '────')
  printf '%s\n' '● Generation cancelled' ' Rewind to an earlier point' ' ↑/↓ select · Enter choose · Esc cancel' '❯ Run the command' > "$dir/fake/rewind"
  cp "$dir/fake/pane" "$dir/fake/idle"
  cat > "$dir/fake/on-escape" <<SH
#!/bin/sh
if [ -e "$dir/fake/escaped" ]; then cp "$dir/fake/idle" "$dir/fake/pane"; else : > "$dir/fake/escaped"; cp "$dir/fake/rewind" "$dir/fake/pane"; fi
SH
  chmod +x "$dir/fake/on-escape"
  out=$(run_control "$dir" t1 interrupt) || fail "abacusai interrupt failed: $out"
  assert_contains "$out" 'revert-picker=dismissed' 'the Rewind picker was not dismissed'
  assert_contains "$out" 'screen=idle' 'the dismissed picker did not settle idle'
  [ "$(keys_sent "$dir" | tr '\n' ' ')" = 'Escape Escape ' ] || fail "expected two Escapes and nothing else, got: $(keys_sent "$dir" | tr '\n' ' ')"
  pass "fm-control abacusai interrupt: a newer non-busy hook wins, a late PostToolUse over a still-idle screen is closed idle, a running turn's busy event after the read stays busy, an idle record is kept, and the Rewind picker closes with Escape"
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
    && fail "orca's terminal API has no Escape and must not claim it"
  fm_control_backend_supports_key orca C-u \
    && fail "orca's terminal API has no composer clear and must not claim one"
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
  local dir out rc
  dir=$(new_case orca-escape)
  add_task "$dir" t1 claude ship orca "term-1"
  # Orca records its endpoint as terminal=, which endpoint validation requires.
  {
    cat "$dir/home/state/t1.meta"
    echo "terminal=term-1"
    echo "orca_worktree_id=wt-1::/orca/wt-1"
  } > "$dir/home/state/t1.meta.new"
  sed 's|^window=.*|window=fm-t1|' "$dir/home/state/t1.meta.new" > "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "an Escape harness on orca should refuse"
  assert_contains "$out" "cannot deliver" "refusal should name the undeliverable key"
  pass "fm-control interrupt: a backend that cannot deliver the harness's key refuses instead of sending another"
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

# bin/fm-spawn.sh refuses a Command Code launch off tmux and herdr, but only
# after a relaunch has stopped the old agent, so fm-control must refuse a
# relaunch onto commandcode there while the running agent is untouched.
test_commandcode_relaunch_off_tmux_and_herdr_refuses_before_stopping() {
  local dir out rc backend meta_before
  for backend in zellij cmux orca tern; do
    dir=$(new_case "cc-relaunch-$backend")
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
    meta_before=$(cat "$dir/home/state/t1.meta")
    out=$(run_control "$dir" t1 relaunch --harness commandcode --note x); rc=$?
    expect_code 1 "$rc" "a commandcode relaunch on $backend should refuse"$'\n'"$out"
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
      || fail "a refused commandcode relaunch on $backend must send the running agent nothing"
    [ "$(cat "$dir/fake/command")" = claude ] \
      || fail "the running agent on $backend must still be running"
    [ "$(cat "$dir/home/state/t1.meta")" = "$meta_before" ] \
      || fail "a refused commandcode relaunch on $backend must leave the task record unchanged"
    [ ! -e "$dir/home/state/t1.control-relaunch" ] && [ ! -e "$dir/home/state/t1.control-relaunch.meta-prior" ] \
      || fail "a refused commandcode relaunch on $backend must open no relaunch transaction"
  done
  pass "fm-control relaunch: commandcode off tmux and herdr is refused before the running agent is stopped"
}

test_hermes_profile_refusals_preserve_running_worker() {
  local dir out rc before
  dir=$(new_case hermes-preflight)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  before=$(cat "$dir/home/state/t1.meta")
  out=$(run_control "$dir" t1 relaunch --harness hermes --model unsupported --note x); rc=$?
  expect_code 1 "$rc" "Hermes must refuse a model override before stopping: $out"
  assert_contains "$out" 'profile-owned' 'Hermes model diagnostic missing'
  [ -z "$(literals "$dir")$(keys_sent "$dir")" ] || fail 'invalid Hermes model stopped the current worker'
  mkdir -p "$dir/profile"
  printf '#!/bin/sh\nprintf "%%s\\n" "%s/config.yaml"\n' "$dir/profile" > "$dir/fakebin/hermes"
  chmod +x "$dir/fakebin/hermes"
  printf '{"pid":%s,"gateway_state":"running","restart_requested":false,"active_agents":1,"updated_at":"%s"}\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)" > "$dir/profile/gateway_state.json"
  out=$(run_control "$dir" t1 relaunch --harness hermes --note x); rc=$?
  expect_code 1 "$rc" "Hermes must refuse a mid-turn gateway before stopping: $out"
  assert_contains "$out" 'gateway' 'Hermes gateway diagnostic missing'
  [ -z "$(literals "$dir")$(keys_sent "$dir")" ] || fail 'Hermes gateway refusal stopped the current worker'
  [ "$(cat "$dir/home/state/t1.meta")" = "$before" ] || fail 'Hermes preflight changed task metadata'
  pass 'fm-control relaunch: Hermes profile model and gateway refusals preserve the current worker'
}

test_state_verified_backends_are_exactly_tmux_herdr_and_rex() {
  fm_control_backend_state_verified tmux || fail "tmux has a recovery-grade classifier"
  fm_control_backend_state_verified herdr || fail "herdr has a recovery-grade classifier"
  fm_control_backend_state_verified rex || fail "rex has a recovery-grade classifier"
  local backend
  for backend in zellij orca cmux paseo tern; do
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
    expect_code 1 "$rc" "$verb should refuse a held lifecycle lock"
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

# A stop the control plane made is a park the watcher must not re-alarm, so both
# a real stop and an idempotent one leave the park record behind.
test_exit_records_a_park_for_the_watcher() {
  local dir out rc park
  dir=$(new_case park)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  park="$dir/home/state/t1.control-parked"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a live agent should succeed"$'\n'"$out"
  grep -Eq '^parked_at=[0-9]+ outcome=stopped$' "$park" 2>/dev/null \
    || fail "a stop should leave a park record naming it"
  rm -f "$park"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an already-stopped agent should succeed"$'\n'"$out"
  grep -Eq '^parked_at=[0-9]+ outcome=already-stopped$' "$park" 2>/dev/null \
    || fail "an idempotent stop should still park the worker"
  pass "fm-control exit: a stop leaves the park record the watcher reads as deliberate"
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
  # cannot trust. Reclaim of a destroyed endpoint is Herdr-only
  # (docs/agent-control.md "Reclaiming a task whose endpoint is gone").
  expect_code 1 "$rc" "a tmux endpoint whose absence cannot be proven must refuse"
  assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
  [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint exit cannot trust"
  pass "fm-control exit: an unprovable tmux endpoint refuses instead of claiming the agent stopped"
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

# Issue #5000: a Pi worker parked on Codex's usage-limit banner, whose
# recorded status never followed the failed turn. The modelled pane is the
# shape pi 0.85.1 draws (banner, blank, solid rule, blank composer, solid
# rule, footer) with a stale `Working...` transcript row above it, which is
# what makes the tmux identity probe report the pi as working - the same stale
# status herdr's integration leaves behind. exit must still type /quit: the
# banner over the empty pair proves the turn ended. The counter-case pins the
# boundary the banner does not cross: the same stale status over any other
# error text keeps refusing without typing a byte.
test_pi_parked_on_codex_usage_limit_banner_still_exits() {
  local dir out rc banner
  banner='Error: Codex error: The usage limit has been reached'
  dir=$(new_case pibanner)
  add_task "$dir" t1 pi
  alive_as "$dir" pi
  printf 'Working...\n hello there\n\n %s\n\n────────────────────────\n\n────────────────────────\n/wt\n0.0%%/272k (auto)   gpt-5.5 • medium\n' "$banner" > "$dir/fake/pane"
  printf '6' > "$dir/fake/cursor"
  # The modelled screen is pi 0.85.1's; the fixture executable supplies that
  # version through the same --version path production uses.
  printf '#!/bin/sh\nprintf "0.85.1\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a pi parked on the Codex usage-limit banner should succeed"$'\n'"$out"
  [ "$(literals "$dir")" = "/quit" ] || fail "the exit command should be typed over the settled banner, got: $(literals "$dir")"
  # The same screen under a pi release outside the adapter's pin set is not
  # proof: the version-pinned adapter refuses and nothing is typed.
  dir=$(new_case pibanner-unpinned)
  add_task "$dir" t1 pi
  alive_as "$dir" pi
  printf 'Working...\n hello there\n\n %s\n\n────────────────────────\n\n────────────────────────\n/wt\n0.0%%/272k (auto)   gpt-5.5 • medium\n' "$banner" > "$dir/fake/pane"
  printf '6' > "$dir/fake/cursor"
  printf '#!/bin/sh\nprintf "0.0.1\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  out=$(run_control "$dir" t1 exit); rc=$?
  [ "$rc" -ne 0 ] || fail "an unpinned pi release must not prove the banner screen empty"$'\n'"$out"
  [ -z "$(literals "$dir")" ] || fail "nothing may be typed under an unpinned pi release, got: $(literals "$dir")"
  # With no override, fm-control names the task's recorded Pi executable to the
  # adapter, so only that executable's release decides. A pi-signed worker on a
  # pinned pi-signed exits over the banner even beside an unpinned pi, and a pi
  # worker on that same install keeps the refusal.
  local exe_harness want_quit
  for exe_harness in pi-signed pi; do
    dir=$(new_case "pibanner-recorded-$exe_harness")
    add_task "$dir" t1 "$exe_harness"
    alive_as "$dir" pi
    printf 'Working...\n hello there\n\n %s\n\n────────────────────────\n\n────────────────────────\n/wt\n0.0%%/272k (auto)   gpt-5.5 • medium\n' "$banner" > "$dir/fake/pane"
    printf '6' > "$dir/fake/cursor"
    printf '#!/bin/sh\nprintf "%%s\\n" 9.9.9\n' > "$dir/fakebin/pi"
    printf '#!/bin/sh\nprintf "%%s\\n" 1.0.0\n' > "$dir/fakebin/pi-signed"
    chmod +x "$dir/fakebin/pi" "$dir/fakebin/pi-signed"
    out=$(unset FM_COMPOSER_PI_EXECUTABLE; run_control "$dir" t1 exit); rc=$?
    want_quit=0
    [ "$exe_harness" = pi-signed ] && want_quit=1
    if [ "$want_quit" = 1 ]; then
      expect_code 0 "$rc" "a recorded pi-signed worker on a pinned pi-signed should exit over the banner"$'\n'"$out"
      [ "$(literals "$dir")" = "/quit" ] || fail "the pi-signed worker should receive /quit, got: $(literals "$dir")"
    else
      [ "$rc" -ne 0 ] || fail "a recorded pi worker on an unpinned pi must keep the refusal"$'\n'"$out"
      [ -z "$(literals "$dir")" ] || fail "nothing may be typed for the unpinned pi worker, got: $(literals "$dir")"
    fi
  done
  dir=$(new_case pibanner-other)
  add_task "$dir" t1 pi
  alive_as "$dir" pi
  printf 'Working...\n hello there\n\n Error: Codex error: Something else went wrong\n\n────────────────────────\n\n────────────────────────\n/wt\n0.0%%/272k (auto)   gpt-5.5 • medium\n' > "$dir/fake/pane"
  printf '6' > "$dir/fake/cursor"
  printf '#!/bin/sh\nprintf "0.85.1\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  out=$(run_control "$dir" t1 exit); rc=$?
  [ "$rc" -ne 0 ] || fail "a stale working status over an unrecognized error must still refuse"$'\n'"$out"
  assert_contains "$out" "not proven empty" "the refusal should name the unproven composer"
  [ -z "$(literals "$dir")" ] || fail "nothing may be typed into an unproven composer, got: $(literals "$dir")"
  pass "fm-control exit: a pi parked on the Codex usage-limit banner with a stale working status still receives /quit on a pinned pi release, while any other error text or an unpinned release keeps the refusal"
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

test_claude_session_resume_needs_a_recorded_transcript_backed_session() {
  local d root glob_root harness rid wt id other got
  d=$(fm_test_tmproot claude-resume)
  mkdir -p "$d"
  root="$d/claude"
  wt="$d/worktree"
  id=0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d
  other=ffffffff-eeee-4ddd-8ccc-bbbbbbbbbbbb
  mkdir -p "$root/sessions" "$root/projects/-some-worktree"
  printf '{"pid":4242,"sessionId":"%s","cwd":"%s"}\n' "$id" "$wt" > "$root/sessions/4242.json"
  printf '{"pid":4343,"sessionId":"%s","cwd":"%s/elsewhere"}\n' "$other" "$d" > "$root/sessions/4343.json"
  printf '{"pid":4444,"sessionId":"not-a-uuid","cwd":"%s"}\n' "$wt" > "$root/sessions/4444.json"

  got=$(fm_control_claude_session_id "$root" "$wt" 4343 9999 4444 4242) \
    || fail "the worktree's session file was not found among the candidate pids"
  [ "$got" = "$id" ] || fail "expected session $id from the matching cwd, got '$got'"
  fm_control_claude_session_id "$root" "$wt" 4343 4444 9999 >/dev/null \
    && fail "a foreign cwd, a malformed id, and a missing file must each yield no session"

  harness=claude rid=$id
  fm_control_claude_resumable_session "$root" "$harness" "$rid" >/dev/null \
    && fail "a session without a transcript must not be resumable"
  : > "$root/projects/-some-worktree/$id.jsonl"
  got=$(fm_control_claude_resumable_session "$root" "$harness" "$rid") \
    || fail "a recorded session with a transcript must be resumable"
  [ "$got" = "$id" ] || fail "expected resumable session $id, got '$got'"

  glob_root="$d/claude[work]"
  mkdir -p "$glob_root/projects/-some-worktree"
  : > "$glob_root/projects/-some-worktree/$id.jsonl"
  got=$(fm_control_claude_resumable_session "$glob_root" claude "$id") \
    || fail "a Claude root whose name holds glob characters must still find its transcript"
  [ "$got" = "$id" ] || fail "expected resumable session $id under the bracketed root, got '$got'"

  harness=pi rid=$id
  fm_control_claude_resumable_session "$root" "$harness" "$rid" >/dev/null \
    && fail "a record whose harness is not claude must not resume"
  harness=claude rid=
  fm_control_claude_resumable_session "$root" "$harness" "$rid" >/dev/null \
    && fail "a record with no session id must not resume"
  harness=claude rid=../../etc
  fm_control_claude_resumable_session "$root" "$harness" "$rid" >/dev/null \
    && fail "a malformed session id must not resume"
  pass "fm-control-lib: a Claude relaunch resumes only a recorded, transcript-backed session of the same harness"
}

test_exit_types_each_harness_verified_command
test_opencode_exit_matches_recorded_major
test_opencode2_exit_retries_ctrl_c_once
test_interrupt_sends_each_harness_verified_key
test_devin_interrupt_invalidates_busy
test_abacusai_interrupt_settles_busy_from_pinned_screen
test_abacusai_interrupt_keeps_newer_and_idle_records
test_devin_idle_interrupt_sends_one_press
test_devin_exit_after_turn_ended_types_quit_once
test_devin_interrupt_dismisses_revert_picker
test_devin_stuck_picker_refuses_and_exit_types_nothing
test_opencode_interrupts_twice_and_others_once
test_unverified_harness_is_refused
test_harness_family_resolution
test_relaunch_resume_flag_is_per_adapter_and_reference_owner
test_claude_session_resume_needs_a_recorded_transcript_backed_session
test_prefixed_recorded_harness_reaches_each_control_verb
test_backend_key_capability_matrix
test_harness_kind_capability
test_orca_refuses_an_escape_harness_interrupt
test_unverified_state_backends_refuse_stop_verbs
test_commandcode_relaunch_off_tmux_and_herdr_refuses_before_stopping
test_hermes_profile_refusals_preserve_running_worker
test_state_verified_backends_are_exactly_tmux_herdr_and_rex
test_window_label_is_refused_with_the_exact_id
test_explicit_endpoint_is_refused
test_unknown_task_is_refused
test_record_bound_to_another_task_is_refused
test_remote_secondmate_is_refused_by_placement
test_interrupt_and_exit_lock_before_task_state_resolution
test_verb_allowlist_is_closed
test_resume_is_refused_with_its_reason
test_relaunch_only_flags_are_rejected_on_other_verbs
test_already_stopped_exit_is_idempotent
test_exit_records_a_park_for_the_watcher
test_missing_tmux_endpoint_refuses_rather_than_claiming_a_stop
test_interrupt_refuses_when_no_agent_runs
test_ambiguous_endpoint_refuses
test_busy_agent_is_interrupted_before_the_exit_command
test_idle_agent_is_not_interrupted
test_exit_drops_meta_busy_gen_with_the_sidecar
test_pi_parked_on_codex_usage_limit_banner_still_exits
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
