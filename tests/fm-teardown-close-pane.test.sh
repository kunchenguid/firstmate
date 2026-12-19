#!/usr/bin/env bash
# Behavioral coverage for fm-teardown.sh --close-pane: a confirmed-exited
# ship or scout pane closes while the isolated copy stays, a live agent is
# left alone, and landed teardown still returns the copy.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-close-pane)
command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
REAL_TMUX=$(command -v tmux)
SOCKET="fm-close-pane-$$"
SESSION=closepane

cleanup_tmux() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
}
trap cleanup_tmux EXIT

mkdir -p "$TMP_ROOT/shim"
cat > "$TMP_ROOT/shim/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$TMP_ROOT/shim/tmux"

"$REAL_TMUX" -L "$SOCKET" new-session -d -s "$SESSION" -n seed -c "$TMP_ROOT" \
  || fail "could not start the private tmux server"

WNAME=fm-task-x1

kill_task_window() {
  "$REAL_TMUX" -L "$SOCKET" kill-window -t "=$SESSION:=$WNAME" 2>/dev/null || true
}

open_shell_window() {  # <cwd>
  kill_task_window
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n "$WNAME" -c "$1" \
    || fail "could not create shell window $WNAME"
}

open_agent_window() {  # <cwd> <cmd>
  local cwd=$1 cmd=$2
  kill_task_window
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n "$WNAME" -c "$cwd" \
    "exec $(printf '%q' "$cmd")" \
    || fail "could not create agent window $WNAME"
}

window_exists() {
  "$REAL_TMUX" -L "$SOCKET" list-windows -t "$SESSION" -F '#{window_name}' | grep -Fqx "$WNAME"
}

wait_for_state() {  # <target> <expected> [tries]
  local target=$1 expected=$2 tries=${3:-100} got i=0
  while [ "$i" -lt "$tries" ]; do
    got=$(PATH="$TMP_ROOT/shim:$PATH" bash -c '
      . "$1"
      fm_backend_agent_state tmux "$2"
    ' _ "$ROOT/bin/fm-backend.sh" "$target")
    [ "$got" = "$expected" ] && return 0
    sleep 0.05
    i=$((i + 1))
  done
  fail "agent state for $target never became $expected (last $got)"
}

wait_for_pane_text() {  # <fixed-string> [tries]
  local want=$1 tries=${2:-100} i=0
  while [ "$i" -lt "$tries" ]; do
    "$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$SESSION:$WNAME" | grep -Fq -- "$want" && return 0
    sleep 0.05
    i=$((i + 1))
  done
  fail "pane never showed: $want"
}

make_case() {  # <name>
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/config" "$case_dir/data" "$fakebin"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_TREEHOUSE_LOG:?}"
exit 0
SH
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []"
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && { printf '0.2.4\n'; exit 0; }
exit 0
SH
  chmod +x "$fakebin"/*
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  git -C "$case_dir/project" worktree add -q -b "fm/$name" "$case_dir/wt" main
  touch "$case_dir/state/.last-watcher-beat"
  printf '%s\n' "$case_dir"
}

write_ship_meta() {  # <case_dir> [extra=]
  local case_dir=$1
  shift
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=$SESSION:$WNAME" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes" \
    "$@"
}

run_teardown() {  # <case_dir> [args...]
  local case_dir=$1
  shift
  FM_TREEHOUSE_LOG="$case_dir/treehouse.log" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="$case_dir" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  PATH="$TMP_ROOT/shim:$case_dir/fakebin:$PATH" \
    "$TEARDOWN" task-x1 "$@"
}

test_exited_pr_open_closes_pane_keeps_copy() {
  local case_dir rc
  case_dir=$(make_case exited-pr-open)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  write_ship_meta "$case_dir" \
    'pr=https://github.com/example/repo/pull/7'
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "task work"
  : > "$case_dir/treehouse.log"

  set +e
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "close-pane refused an exited PR-open worker: $(cat "$case_dir/stderr")"
  window_exists && fail "exited pane was still open after --close-pane"
  [ -d "$case_dir/wt" ] || fail "close-pane discarded the isolated copy"
  [ -f "$case_dir/state/task-x1.meta" ] || fail "close-pane removed task records"
  grep -qx 'pane_closed=1' "$case_dir/state/task-x1.meta" \
    || fail "close-pane did not record pane_closed=1"
  [ ! -s "$case_dir/treehouse.log" ] \
    || fail "close-pane returned the copy: $(cat "$case_dir/treehouse.log")"
  pass "exited worker with PR still open: pane closed, copy retained"
}

# make_herdr_case: a project/worktree fixture like make_case, but with no
# tmux window - the herdr wrapped-input coverage below drives backend=herdr
# through a canned fake `herdr` CLI instead of a real tmux pane.
make_herdr_case() {  # <name> -> echoes case dir
  local name=$1 case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/state" "$case_dir/config" "$case_dir/data" "$case_dir/fakebin" "$case_dir/responses"
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  git -C "$case_dir/project" worktree add -q -b "fm/$name" "$case_dir/wt" main
  touch "$case_dir/state/.last-watcher-beat"
  printf '%s\n' "$case_dir"
}

# make_herdr_fakebin: a `herdr` stub that logs every call (unit-separated, to
# $FM_HERDR_LOG) and answers `status --json` unconditionally, but otherwise
# returns the canned response read from <case_dir>/responses/<n>.out (or
# non-zero from <n>.exit), consumed IN CALL ORDER - same convention as
# tests/fm-backend-herdr.test.sh's make_herdr_fakebin, duplicated here rather
# than shared so this file's tmux-only cases stay untouched by herdr-only
# fixture code.
make_herdr_fakebin() {  # <case_dir>
  cat > "$1/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
LOG="${FM_HERDR_LOG:?}"
RESP="${FM_HERDR_RESPONSES:?}"
COUNT_FILE="$RESP/.count"
{
  printf 'HERDR_SESSION=%s' "${HERDR_SESSION:-}"
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$LOG"
if [ "${1:-}" = status ] && [ "${2:-}" = --json ]; then
  printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":true}}\n'
  exit 0
fi
n=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$COUNT_FILE"
if [ -f "$RESP/$n.exit" ]; then
  exit "$(cat "$RESP/$n.exit")"
fi
[ -f "$RESP/$n.out" ] && cat "$RESP/$n.out"
exit 0
SH
  chmod +x "$1/fakebin/herdr"
}

run_herdr_teardown() {  # <case_dir> [args...]
  local case_dir=$1
  shift
  FM_TREEHOUSE_LOG="$case_dir/treehouse.log" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="$case_dir" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  FM_HERDR_LOG="$case_dir/herdr.log" \
  FM_HERDR_RESPONSES="$case_dir/responses" \
  PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" task-x1 "$@"
}

# The Herdr adapter exposes no pane geometry (width and history size), so
# fm-teardown.sh cannot tell a soft-wrapped continuation row from a fresh one
# in its row-oriented capture. A long unsubmitted command that soft-wraps
# splits across physical rows there, and a check that only proves the LAST
# physical row is a bare trailing prompt glyph would wrongly call that an
# empty composer (Greptile P1: task fm-close-exited-panes review, PR #2970 -
# "Herdr reaches the same close logic through an unchanged row-oriented
# capture"). fm_backend_pane_geometry (bin/fm-backend.sh) closes this by
# failing on Herdr, so an `unknown` composer verdict blocks the close
# outright, the same as a genuine capture failure.
test_herdr_unknown_composer_keeps_pane() {
  local case_dir rc pane=w1:p2 target
  command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the herdr adapter)"; return; }
  case_dir=$(make_herdr_case herdr-wrapped-glyph)
  make_herdr_fakebin "$case_dir"
  target="default:$pane"

  # Call 1: fm_backend_herdr_pane_agent_state's presence probe ("pane get").
  printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "$pane" > "$case_dir/responses/1.out"
  # Call 2: the agent probe on that pane - no registered agent, so the
  # worker reads confirmed-exited (agent_state "dead"), same as a real
  # crewmate process that already quit.
  printf '{"error":{"code":"agent_not_found","message":"agent target %s not found"}}\n' "$pane" \
    > "$case_dir/responses/2.out"
  # Call 3: the composer's ANSI pane read. A bare trailing prompt glyph with
  # nothing else in view is exactly the shape a real idle shell PS1 draws
  # AND the shape the last physical row of a wrapped unsubmitted command
  # ending in that glyph would also show - fm-composer-lib.sh cannot tell
  # them apart from one physical row alone, which is why this must read
  # `unknown` rather than `empty` (mirrors
  # tests/fm-backend-herdr.test.sh:test_composer_state_unknown_when_no_composer_row_found).
  printf '> \n' > "$case_dir/responses/3.out"
  # Call 4: the fallback trailing-glyph-only proof's plain (row-oriented)
  # capture - only reached, and only trusted, pre-fix. It models a real
  # prompt row followed by a long unsubmitted command that soft-wrapped onto
  # a second physical row ending in a lone '>' - without the reliable-join
  # gate, inspecting just that last physical row would wrongly read as a
  # bare trailing glyph with nothing after it and "prove" the composer
  # empty, discarding the pending command on close.
  printf 'user@host:~$ echo hello world\nxxxxxxxxxxxxxxxxxxxx>\n' > "$case_dir/responses/4.out"

  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=$target" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes" \
    "backend=herdr" \
    "herdr_session=default" \
    "herdr_workspace_id=ws1" \
    "herdr_tab_id=t1" \
    "herdr_pane_id=$pane" \
    'pr=https://github.com/example/repo/pull/7'
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "task work"
  : > "$case_dir/treehouse.log"

  set +e
  run_herdr_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || fail "close-pane closed a herdr pane whose composer could not be proven empty: $(cat "$case_dir/stdout")"
  grep -q 'pending composer' "$case_dir/stderr" \
    || fail "herdr unknown-composer refusal did not name pending composer text: $(cat "$case_dir/stderr")"
  grep -q 'pane_closed=1' "$case_dir/state/task-x1.meta" \
    && fail "herdr unknown-composer close-pane recorded pane_closed"
  [ ! -s "$case_dir/treehouse.log" ] \
    || fail "close-pane returned the copy for a herdr unknown-composer refusal: $(cat "$case_dir/treehouse.log")"
  pass "herdr backend, composer state unprovable: pane kept"
}

test_live_agent_keeps_pane() {
  local case_dir rc
  case_dir=$(make_case live-agent)
  # A symlinked binary, not a script: macOS reports a script as its interpreter.
  ln -s /bin/bash "$case_dir/claude"
  open_agent_window "$case_dir/wt" "$case_dir/claude"
  wait_for_state "$SESSION:$WNAME" alive
  write_ship_meta "$case_dir" \
    'pr=https://github.com/example/repo/pull/7'
  : > "$case_dir/treehouse.log"

  set +e
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "close-pane closed a live agent"
  grep -q 'live agent' "$case_dir/stderr" \
    || fail "live-agent refusal did not name the live agent: $(cat "$case_dir/stderr")"
  window_exists || fail "live agent pane was closed"
  [ -d "$case_dir/wt" ] || fail "live-agent close-pane discarded the copy"
  grep -q 'pane_closed=1' "$case_dir/state/task-x1.meta" \
    && fail "live-agent close-pane recorded pane_closed"
  kill_task_window
  pass "live agent: pane kept"
}

test_unsubmitted_typed_text_keeps_pane() {
  local case_dir rc
  case_dir=$(make_case unsubmitted-text)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$SESSION:$WNAME" -l 'rm -rf /tmp/not-yet-submitted'
  write_ship_meta "$case_dir" \
    'pr=https://github.com/example/repo/pull/7'
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "task work"
  : > "$case_dir/treehouse.log"

  set +e
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || fail "close-pane closed a pane with unsubmitted typed text: $(cat "$case_dir/stdout")"
  grep -q 'pending composer' "$case_dir/stderr" \
    || fail "unsubmitted-text refusal did not name pending composer text: $(cat "$case_dir/stderr")"
  window_exists || fail "pane with unsubmitted typed text was closed"
  [ ! -s "$case_dir/treehouse.log" ] \
    || fail "close-pane returned the copy for an unsubmitted-text refusal: $(cat "$case_dir/treehouse.log")"
  kill_task_window
  pass "unsubmitted typed text in the shell: pane kept"
}

test_wrapped_unsubmitted_glyph_keeps_pane() {
  local case_dir rc target cursor_x width remaining pad_len text
  case_dir=$(make_case wrapped-glyph)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  target="$SESSION:$WNAME"

  # Build one long unsubmitted token that soft-wraps across several
  # terminal rows and ends in a single trailing shell-glyph character
  # ('>'), landing that glyph on the LAST physical row together with 9
  # other non-glyph characters - so that row alone reads as an
  # ordinary "text then one trailing glyph" line, same as a real idle
  # prompt, while the real prompt's own glyph lives on an earlier
  # physical row invisible to a last-row-only check (task
  # fm-close-exited-panes review, Greptile P1: bin/fm-composer-lib.sh:503).
  cursor_x=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$target" '#{cursor_x}')
  width=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$target" '#{pane_width}')
  remaining=$((width - cursor_x))
  pad_len=$((remaining + width * 2 + 10))
  text=$(printf 'x%.0s' $(seq 1 $((pad_len - 1))))
  text="${text}>"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$target" -l "$text"

  write_ship_meta "$case_dir" \
    'pr=https://github.com/example/repo/pull/7'
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "task work"
  : > "$case_dir/treehouse.log"

  set +e
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || fail "close-pane closed a pane with wrapped unsubmitted text: $(cat "$case_dir/stdout")"
  grep -q 'pending composer' "$case_dir/stderr" \
    || fail "wrapped-text refusal did not name pending composer text: $(cat "$case_dir/stderr")"
  window_exists || fail "pane with wrapped unsubmitted text was closed"
  [ ! -s "$case_dir/treehouse.log" ] \
    || fail "close-pane returned the copy for a wrapped-text refusal: $(cat "$case_dir/treehouse.log")"
  kill_task_window
  pass "wrapped unsubmitted text ending in a shell glyph: pane kept"
}

# The joined capture is bounded (FM_COMPOSER_CAPTURE_LINES rows of history
# plus the visible pane), so an unsubmitted command long enough to wrap past
# that bound reaches the proof with its start - the real prompt and its
# glyph - cut off. What is left is the command's tail, which here ends in a
# single shell glyph and would read as a bare idle prompt if trusted
# (Greptile P1: task fm-close-exited-panes review, bin/fm-teardown.sh).
test_wrapped_past_capture_bound_keeps_pane() {
  local case_dir rc target width height bound pad_len text
  case_dir=$(make_case wrapped-past-bound)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  target="$SESSION:$WNAME"

  width=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$target" '#{pane_width}')
  height=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$target" '#{pane_height}')
  bound=${FM_COMPOSER_CAPTURE_LINES:-20}
  # Enough rows to overflow the whole capture window (history bound plus
  # every visible row) with a few to spare, so the prompt row is gone.
  pad_len=$((width * (bound + height + 4)))
  text=$(printf 'x%.0s' $(seq 1 $((pad_len - 1))))
  text="${text}>"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$target" -l "$text"

  write_ship_meta "$case_dir" \
    'pr=https://github.com/example/repo/pull/7'
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "task work"
  : > "$case_dir/treehouse.log"

  set +e
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || fail "close-pane closed a pane whose unsubmitted text wrapped past the capture bound: $(cat "$case_dir/stdout")"
  grep -q 'pending composer' "$case_dir/stderr" \
    || fail "past-bound refusal did not name pending composer text: $(cat "$case_dir/stderr")"
  window_exists || fail "pane with unsubmitted text wrapped past the capture bound was closed"
  [ ! -s "$case_dir/treehouse.log" ] \
    || fail "close-pane returned the copy for a past-bound refusal: $(cat "$case_dir/treehouse.log")"
  kill_task_window
  pass "unsubmitted text wrapped past the capture bound: pane kept"
}

# A prompt can itself be wider than the pane (a long cwd in PS1). Its rows wrap
# exactly like a long typed command's do, but nothing is pending, so this is
# still an ordinary finished-worker close.
test_wrapped_idle_prompt_closes_pane() {
  local case_dir rc ps1
  case_dir=$(make_case wrapped-prompt)
  ps1="$(printf 'p%.0s' $(seq 1 100))\$ "
  kill_task_window
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n "$WNAME" -c "$case_dir/wt" \
    "exec env BASH_SILENCE_DEPRECATION_WARNING=1 PS1=$(printf '%q' "$ps1") bash --noprofile --norc -i" \
    || fail "could not create the wrapped-prompt window"
  wait_for_state "$SESSION:$WNAME" dead
  wait_for_pane_text 'p$'
  write_ship_meta "$case_dir" \
    'pr=https://github.com/example/repo/pull/7'
  : > "$case_dir/treehouse.log"

  set +e
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "close-pane refused an idle prompt wider than the pane: $(cat "$case_dir/stderr")"
  window_exists && fail "pane with a wrapped idle prompt was still open after --close-pane"
  [ -d "$case_dir/wt" ] || fail "close-pane discarded the isolated copy"
  pass "idle prompt wider than the pane: pane closed, copy retained"
}

test_zsh_continuation_prompt_keeps_pane() {
  local case_dir rc zsh_bin
  zsh_bin=$(command -v zsh) || { echo "skip: zsh not found (continuation prompt case)"; return; }
  case_dir=$(make_case zsh-continuation)
  kill_task_window
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n "$WNAME" -c "$case_dir/wt" \
    "exec $(printf '%q' "$zsh_bin") -f" \
    || fail "could not create the zsh window"
  wait_for_state "$SESSION:$WNAME" dead
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$SESSION:$WNAME" -l "echo 'foo"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$SESSION:$WNAME" Enter
  wait_for_pane_text 'quote>'
  write_ship_meta "$case_dir" \
    'pr=https://github.com/example/repo/pull/7'
  : > "$case_dir/treehouse.log"

  set +e
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || fail "close-pane closed a zsh pane holding an unfinished multi-line command: $(cat "$case_dir/stdout")"
  grep -q 'pending composer' "$case_dir/stderr" \
    || fail "zsh continuation refusal did not name pending composer text: $(cat "$case_dir/stderr")"
  window_exists || fail "zsh pane with an unfinished multi-line command was closed"
  kill_task_window
  pass "zsh continuation prompt: pane kept"
}

test_unfinished_exit_keeps_pane() {
  local case_dir rc
  case_dir=$(make_case unfinished)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  write_ship_meta "$case_dir"

  set +e
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "close-pane closed an unfinished exit husk"
  window_exists || fail "unfinished exit pane was closed"
  kill_task_window
  pass "unfinished exit: pane kept for recovery"
}

test_teardown_after_close_still_returns_copy() {
  local case_dir rc
  case_dir=$(make_case teardown-after-close)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  write_ship_meta "$case_dir" \
    'pr=https://github.com/example/repo/pull/7'
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "landed work"
  git -C "$case_dir/wt" push -q origin "fm/teardown-after-close"
  git -C "$case_dir/wt" fetch -q origin
  : > "$case_dir/treehouse.log"

  run_teardown "$case_dir" --close-pane > "$case_dir/close.out" 2> "$case_dir/close.err" \
    || fail "close-pane failed before landed teardown: $(cat "$case_dir/close.err")"
  [ ! -s "$case_dir/treehouse.log" ] \
    || fail "close-pane returned the copy early: $(cat "$case_dir/treehouse.log")"
  [ -d "$case_dir/wt" ] || fail "close-pane discarded the copy before landed teardown"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "landed teardown after close-pane failed: $(cat "$case_dir/stderr")"
  grep -q 'return' "$case_dir/treehouse.log" \
    || fail "landed teardown did not return the copy: $(cat "$case_dir/treehouse.log")"
  [ ! -f "$case_dir/state/task-x1.meta" ] \
    || fail "landed teardown left task records"
  pass "teardown after merge still returns the copy"
}

# Real tmux answers a pane probe for a missing window from another window in the
# same session, so the seed window here is what makes this case meaningful.
test_closed_pane_reads_done_and_closed_beside_open_windows() {
  local case_dir out snapshot
  command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (closed endpoint readers)"; return; }
  case_dir=$(make_case closed-readers)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  write_ship_meta "$case_dir" "harness=claude" \
    'pr=https://github.com/example/repo/pull/7'
  printf 'done: PR opened\n' > "$case_dir/state/task-x1.status"
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "close-pane refused a finished worker: $(cat "$case_dir/stderr")"
  "$REAL_TMUX" -L "$SOCKET" list-windows -t "$SESSION" -F '#{window_name}' | grep -Fqx seed \
    || fail "the other window must still be open for this case"

  out=$(PATH="$TMP_ROOT/shim:$case_dir/fakebin:$PATH" FM_HOME="$case_dir" \
    FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-crew-state.sh" task-x1)
  assert_contains "$out" "state: done · source: status-log · PR opened" \
    "a closed finished worker must keep its done state"
  snapshot=$(PATH="$TMP_ROOT/shim:$case_dir/fakebin:$PATH" FM_HOME="$case_dir" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$snapshot" | jq -e '
    .tasks[] | select(.id == "task-x1")
    | .endpoint.exists == false and .endpoint.status == "closed" and .current_state.state == "done"
  ' >/dev/null || fail "snapshot did not report the closed endpoint: $snapshot"
  pass "closed pane beside open windows: crew state stays done, endpoint reads closed"
}

watcher_close() {  # <case_dir>
  FM_TREEHOUSE_LOG="$1/treehouse.log" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$1" \
  FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" \
  FM_CLASSIFY_PAUSED_VERB=onhold \
  PATH="$TMP_ROOT/shim:$1/fakebin:$PATH" bash -c '
    SCRIPT_DIR="$1"
    STATE="$2"
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-watch.sh"
    close_finished_exited_pane "$3" task-x1
  ' _ "$ROOT/bin" "$1/state" "$SESSION:$WNAME"
}

test_unfinished_last_line_outranks_finish_signals() {
  local case_dir signal line
  case_dir=$(make_case unfinished-follow-up)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  mkdir -p "$case_dir/data/task-x1"
  for signal in pr report; do
    if [ "$signal" = pr ]; then
      write_ship_meta "$case_dir" 'pr=https://github.com/example/repo/pull/7'
    else
      write_ship_meta "$case_dir"
      sed 's/^kind=ship$/kind=scout/' "$case_dir/state/task-x1.meta" > "$case_dir/scout.meta"
      mv "$case_dir/scout.meta" "$case_dir/state/task-x1.meta"
      printf '# Report\n' > "$case_dir/data/task-x1/report.md"
    fi
    for line in 'working: fixing review comments' 'blocked [key=ci]: no access' \
      'needs-decision: pick one' 'onhold: waiting on upstream'; do
      printf 'done: first pass\n%s\n' "$line" > "$case_dir/state/task-x1.status"
      FM_CLASSIFY_PAUSED_VERB=onhold run_teardown "$case_dir" --close-pane \
        > "$case_dir/stdout" 2> "$case_dir/stderr" \
        && fail "close-pane closed a worker with $signal whose last line is '$line'"
      grep -q 'not a finished ship or scout' "$case_dir/stderr" \
        || fail "refusal for '$line' did not say the task is unfinished: $(cat "$case_dir/stderr")"
      watcher_close "$case_dir" \
        && fail "watcher closed a worker with $signal whose last line is '$line'"
      window_exists || fail "pane was closed despite '$line'"
    done
  done
  kill_task_window
  pass "unfinished last status line: pane kept despite a PR or scout report"
}

test_watcher_closes_finished_pr_workers() {
  local case_dir status
  case_dir=$(make_case watcher-finished)
  for status in 'done: PR opened' ''; do
    open_shell_window "$case_dir/wt"
    wait_for_state "$SESSION:$WNAME" dead
    write_ship_meta "$case_dir" 'pr=https://github.com/example/repo/pull/7'
    rm -f "$case_dir/state/task-x1.status"
    [ -z "$status" ] || printf 'working: building\n%s\n' "$status" > "$case_dir/state/task-x1.status"
    watcher_close "$case_dir" || fail "watcher kept a finished PR worker (status '${status:-none}')"
    window_exists && fail "finished pane still open (status '${status:-none}')"
  done
  pass "watcher closes an exited PR worker with a done or absent status"
}

inbox_write() {  # <case_dir> <text> -> record path, aged past any grace
  local rec
  rec=$(FM_STATE_OVERRIDE="$1/state" bash -c '
    . "$1"
    fm_task_inbox_write "$2" task-x1 "$3"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$1/state" "$2") || fail "could not write the steer"
  touch -t 202001010000 "$rec"
  printf '%s\n' "$rec"
}

run_watcher() {  # <case_dir> <seconds>; the watcher exits by itself on a wake
  local pid i=0
  # Stopping the previous run is this test's doing, not an outage to report.
  rm -f "$1/state/.watcher-down"
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" \
  FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" \
  FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  FM_TASK_INBOX_GRACE_SECS=1 FM_CLOSE_EXITED_PANES=1 \
  PATH="$TMP_ROOT/shim:$1/fakebin:$PATH" \
    "$ROOT/bin/fm-watch.sh" > "$1/watch.out" 2> "$1/watch.err" &
  pid=$!
  while [ "$i" -lt $(($2 * 10)) ] && kill -0 "$pid" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  if kill "$pid" 2>/dev/null; then
    wait "$pid" 2>/dev/null
    return 1
  fi
  wait "$pid" 2>/dev/null
  return 0
}

test_pending_steer_keeps_pane() {
  local case_dir rec
  case_dir=$(make_case pending-steer)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  write_ship_meta "$case_dir" 'pr=https://github.com/example/repo/pull/7'
  printf 'done: PR opened\n' > "$case_dir/state/task-x1.status"
  rec=$(inbox_write "$case_dir" 'address the review')

  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr" \
    && fail "close-pane closed a worker holding an unread steer"
  grep -qF "unread firstmate instruction ($rec)" "$case_dir/stderr" \
    || fail "refusal did not name the unread steer: $(cat "$case_dir/stderr")"
  watcher_close "$case_dir" && fail "watcher closed a worker holding an unread steer"
  window_exists || fail "pane with an unread steer was closed"

  mv "$rec" "$case_dir/state/task-x1.inbox/handled/"
  watcher_close "$case_dir" || fail "watcher kept the pane after the steer was handled"
  window_exists && fail "pane still open after the steer was handled"
  pass "unread steer at close time: pane kept until it is handled"
}

test_steer_after_close_is_surfaced_without_typing() {
  local case_dir rec before after seq gen
  case_dir=$(make_case steer-after-close)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  write_ship_meta "$case_dir" 'pr=https://github.com/example/repo/pull/7'
  printf 'done: PR opened\n' > "$case_dir/state/task-x1.status"
  watcher_close "$case_dir" || fail "could not close the finished pane"
  rm -f "$case_dir/state/task-x1.status"
  before=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -S - -t "$SESSION:seed")

  run_watcher "$case_dir" 5 \
    && fail "a closed task with an empty inbox woke firstmate: $(cat "$case_dir/watch.out")"
  [ ! -s "$case_dir/state/.wake-queue" ] \
    || fail "a closed task with an empty inbox queued a wake: $(cat "$case_dir/state/.wake-queue")"

  rec=$(inbox_write "$case_dir" 'address the review')
  run_watcher "$case_dir" 20 || fail "a steer sent after close was never surfaced"
  grep -F 'unread firstmate instruction' "$case_dir/state/.wake-queue" | grep -qF "$rec" \
    || fail "the wake did not name the unread steer: $(cat "$case_dir/state/.wake-queue")"

  [ "$(grep -c . "$case_dir/state/.wake-queue")" = 1 ] \
    || fail "a closed pane raised another alarm: $(cat "$case_dir/state/.wake-queue")"

  FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-wake-drain.sh" > "$case_dir/drain.out" 2>&1 \
    || fail "could not drain the wake: $(cat "$case_dir/drain.out")"
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9]*\) .*/\1/p' "$case_dir/drain.out")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([^ ]*\)$/\1/p' "$case_dir/drain.out")
  FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" \
    > "$case_dir/ack.out" 2>&1 || fail "could not acknowledge the wake: $(cat "$case_dir/ack.out")"
  run_watcher "$case_dir" 5 && fail "the same steer was surfaced twice: $(cat "$case_dir/watch.out")"
  [ ! -s "$case_dir/state/.wake-queue" ] \
    || fail "a closed pane raised another alarm: $(cat "$case_dir/state/.wake-queue")"
  after=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -S - -t "$SESSION:seed")
  [ "$before" = "$after" ] || fail "the other window was typed into: $after"
  pass "steer after close: surfaced once, other window untouched, empty inbox silent"
}

send_to_task() {  # <case_dir> <args...>
  local case_dir=$1
  shift
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" \
  PATH="$TMP_ROOT/shim:$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-send.sh" "$@" > "$case_dir/send.out" 2> "$case_dir/send.err"
}

test_send_to_closed_pane_never_types_into_prefix_window() {
  local case_dir neighbour="$WNAME-ui" before after status_before records pair target
  case_dir=$(make_case send-after-close)
  open_shell_window "$case_dir/wt"
  wait_for_state "$SESSION:$WNAME" dead
  write_ship_meta "$case_dir" 'pr=https://github.com/example/repo/pull/7' 'harness=claude'
  printf 'done: PR opened\n' > "$case_dir/state/task-x1.status"
  run_teardown "$case_dir" --close-pane > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "could not close the finished pane: $(cat "$case_dir/stderr")"
  printf 'needs-decision [key=api]: which api\n' >> "$case_dir/state/task-x1.status"
  status_before=$(cat "$case_dir/state/task-x1.status")

  "$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n "$neighbour" 'exec cat' \
    || fail "could not open the prefix-named window"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$SESSION:$WNAME" probe \
    || fail "the closed target no longer resolves to the prefix-named window"
  sleep 0.5
  before=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "=$SESSION:=$neighbour")
  case "$before" in *probe*) ;; *) fail "the probe never reached the prefix-named window" ;; esac

  for target in task-x1 "$SESSION:$WNAME"; do
    for pair in '/compact' '--key Enter' '--key Escape'; do
      # shellcheck disable=SC2086 # Each case is a deliberate argument list.
      send_to_task "$case_dir" "$target" $pair && fail "'$pair' to closed $target reported success"
      grep -qF 'is closed' "$case_dir/send.err" \
        || fail "'$pair' to $target did not say the pane is closed: $(cat "$case_dir/send.err")"
    done
  done
  send_to_task "$case_dir" task-x1 --resolve-key api '/use-rest' \
    && fail "a typed answer to a closed pane reported success"
  [ "$(cat "$case_dir/state/task-x1.status")" = "$status_before" ] \
    || fail "a refused send closed a decision"
  records=$(find "$case_dir/state" -path '*task-x1.inbox/*' -type f -name '*.msg')
  [ -z "$records" ] || fail "a refused send left a record: $records"

  send_to_task "$case_dir" task-x1 'address the review' \
    || fail "a message to a closed task failed: $(cat "$case_dir/send.err")"
  grep -qF 'watcher will surface it' "$case_dir/send.err" \
    || fail "the send did not say the pane is closed: $(cat "$case_dir/send.err")"
  records=$(grep -rlF 'address the review' "$case_dir/state/task-x1.inbox")
  [ -n "$records" ] || fail "the message left no inbox record"

  sleep 0.5
  after=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "=$SESSION:=$neighbour")
  "$REAL_TMUX" -L "$SOCKET" kill-window -t "=$SESSION:=$neighbour"
  [ "$before" = "$after" ] || fail "the prefix-named window was typed into: $after"
  pass "send to a closed pane: message recorded, typed and --key refused, neighbour untouched"
}

# make_herdr_screen_fakebin: a stateful `herdr` stub for a pane whose agent has
# exited. `pane read` prints <case_dir>/screen, and the pane is gone once
# `pane close` ran. The captain's focus stays on another workspace.
make_herdr_screen_fakebin() {  # <case_dir>
  cat > "$1/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-} ${2:-}" in
  'status --json')
    printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":true}}\n' ;;
  'session list')
    printf '{"sessions":[{"name":"default","running":true,"socket_path":"%s/herdr.sock"}]}\n' "$FM_FAKE_CASE" ;;
  'pane get')
    if [ -e "$FM_FAKE_CASE/closed" ]; then
      printf '{"error":{"code":"pane_not_found"}}\n'
    else
      printf '{"result":{"pane":{"pane_id":"%s","tab_id":"t1","workspace_id":"ws1"}}}\n' "$3"
    fi ;;
  'agent get') printf '{"error":{"code":"agent_not_found"}}\n' ;;
  'pane read') cat "$FM_FAKE_CASE/screen" ;;
  'pane close') : > "$FM_FAKE_CASE/closed" ;;
  'workspace list')
    printf '{"result":{"workspaces":[{"workspace_id":"captain","active_tab_id":"ct","focused":true},{"workspace_id":"ws1","active_tab_id":"t1","focused":false}]}}\n' ;;
  'tab list') printf '{"result":{"tabs":[{"tab_id":"ct","focused":true}]}}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$1/fakebin/herdr"
}

test_herdr_leftover_composer_needs_nothing_below() {
  local case_dir name rule='────────────────────'
  command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the herdr adapter)"; return; }
  for name in codex-typed claude-typed codex-last claude-last; do
    case_dir=$(make_herdr_case "herdr-leftover-$name")
    make_herdr_screen_fakebin "$case_dir"
    case "$name" in
      codex-*) printf 'all done\n\n› \n' ;;
      claude-*) printf 'all done\n\n%s\n❯ \n%s\n' "$rule" "$rule" ;;
    esac > "$case_dir/screen"
    case "$name" in
      *-typed) printf '\nuser@host:~/wt$ git stash drop\n' >> "$case_dir/screen" ;;
    esac
    fm_write_meta "$case_dir/state/task-x1.meta" \
      "window=default:w1:p2" "endpoint_task_id=task-x1" \
      "worktree=$case_dir/wt" "project=$case_dir/project" \
      "kind=ship" "mode=no-mistakes" "backend=herdr" "herdr_session=default" \
      "herdr_workspace_id=ws1" "herdr_tab_id=t1" "herdr_pane_id=w1:p2" \
      'pr=https://github.com/example/repo/pull/7'
    case "$name" in
      *-typed)
        FM_FAKE_CASE="$case_dir" run_herdr_teardown "$case_dir" --close-pane \
          > "$case_dir/stdout" 2> "$case_dir/stderr" \
          && fail "$name: closed a pane holding an unsubmitted command"
        grep -q 'pending composer' "$case_dir/stderr" \
          || fail "$name: wrong refusal: $(cat "$case_dir/stderr")"
        [ ! -e "$case_dir/closed" ] || fail "$name: the herdr pane was closed"
        ;;
      *)
        FM_FAKE_CASE="$case_dir" run_herdr_teardown "$case_dir" --close-pane \
          > "$case_dir/stdout" 2> "$case_dir/stderr" \
          || fail "$name: kept a pane whose composer is empty and last: $(cat "$case_dir/stderr")"
        [ -e "$case_dir/closed" ] || fail "$name: the herdr pane was not closed"
        ;;
    esac
  done
  pass "herdr leftover empty composer: closes when last, kept above a typed shell row"
}

# A live worker whose window name extends the closed task's: tmux resolves the
# closed task's missing window to it.
open_neighbour() {  # <case_dir>
  open_shell_window "$1/wt"
  wait_for_state "$SESSION:$WNAME" dead
  write_ship_meta "$1" 'pr=https://github.com/example/repo/pull/7' 'harness=claude'
  printf 'done: PR opened\n' > "$1/state/task-x1.status"
  run_teardown "$1" --close-pane > "$1/stdout" 2> "$1/stderr" \
    || fail "could not close the finished pane: $(cat "$1/stderr")"
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n "$WNAME-ui" \
    'printf neighbour-screen; exec cat' || fail "could not open the prefix-named window"
  sleep 0.5
  "$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$SESSION:$WNAME" | grep -q neighbour-screen \
    || fail "the closed target no longer resolves to the prefix-named window"
}

close_neighbour() {
  "$REAL_TMUX" -L "$SOCKET" kill-window -t "=$SESSION:=$WNAME-ui" 2>/dev/null || true
}

test_closed_pane_readers_ignore_prefix_window() {
  local case_dir target
  case_dir=$(make_case peek-after-close)
  open_neighbour "$case_dir"
  for target in task-x1 "$SESSION:$WNAME"; do
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" \
    PATH="$TMP_ROOT/shim:$case_dir/fakebin:$PATH" \
      "$ROOT/bin/fm-peek.sh" "$target" > "$case_dir/peek.out" 2> "$case_dir/peek.err" \
      && fail "peek at closed $target reported success"
    [ ! -s "$case_dir/peek.out" ] \
      || fail "peek at closed $target printed another window: $(cat "$case_dir/peek.out")"
    grep -qF 'pane for task-x1 is closed' "$case_dir/peek.err" \
      || fail "peek did not say the pane is closed: $(cat "$case_dir/peek.err")"
  done

  echo $(($(date +%s) - 500)) > "$case_dir/state/.subsuper-stale-task-x1"
  printf 'done: PR opened' > "$case_dir/state/.subsuper-seen-status-task-x1"
  FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" FM_STALE_ESCALATE_SECS=240 \
  FM_ESCALATE_BATCH_SECS=999999 PATH="$TMP_ROOT/shim:$case_dir/fakebin:$PATH" \
    bash -c '. "$1"; housekeeping "$2"' _ "$ROOT/bin/fm-supervise-daemon.sh" "$case_dir/state" \
    > "$case_dir/daemon.out" 2>&1 || fail "housekeeping failed: $(cat "$case_dir/daemon.out")"
  [ ! -e "$case_dir/state/.subsuper-stale-task-x1" ] || fail "the closed task kept its stale marker"
  [ ! -s "$case_dir/state/.subsuper-escalations" ] \
    || fail "the closed task raised a stale alarm: $(cat "$case_dir/state/.subsuper-escalations")"
  close_neighbour
  pass "closed pane beside a prefix-named window: peek refuses, housekeeping stays quiet"
}

test_landed_teardown_without_lsof_spares_prefix_window() {
  local case_dir
  case_dir=$(make_case no-lsof-after-close)
  open_neighbour "$case_dir"
  cat > "$case_dir/no-lsof.bash" <<'SH'
command() {
  [ "$*" != '-v lsof' ] || return 1
  builtin command "$@"
}
SH
  BASH_ENV="$case_dir/no-lsof.bash" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "landed teardown failed: $(cat "$case_dir/stderr")"
  grep -q 'lsof is unavailable' "$case_dir/stderr" \
    || fail "the process-group fallback was not reached: $(cat "$case_dir/stderr")"
  "$REAL_TMUX" -L "$SOCKET" list-windows -t "$SESSION" -F '#{window_name}' | grep -Fqx "$WNAME-ui" \
    || fail "landed teardown of a closed task killed the prefix-named worker: $(cat "$case_dir/stderr")"
  close_neighbour
  pass "landed teardown without lsof leaves a prefix-named worker running"
}

test_recorded_windows_skips_closed_panes() {
  local home w
  home="$TMP_ROOT/watch-skip"
  mkdir -p "$home/state"
  fm_write_meta "$home/state/open.meta" "window=$SESSION:open-win" "kind=ship"
  fm_write_meta "$home/state/closed.meta" \
    "window=$SESSION:closed-win" "kind=ship" "pane_closed=1"
  w=$(STATE="$home/state" FM_STATE_OVERRIDE="$home/state" FM_HOME="$home" \
    bash -c '
      SCRIPT_DIR="$1"
      STATE="$2"
      # shellcheck source=/dev/null
      . "$SCRIPT_DIR/fm-watch.sh"
      recorded_windows
    ' _ "$ROOT/bin" "$home/state")
  case "$w" in
    *"$SESSION:open-win"*) ;;
    *) fail "recorded_windows dropped the open pane: $w" ;;
  esac
  case "$w" in
    *"$SESSION:closed-win"*) fail "recorded_windows still listed a closed pane: $w" ;;
  esac
  pass "watcher inventory skips pane_closed endpoints"
}

test_exited_pr_open_closes_pane_keeps_copy
test_unsubmitted_typed_text_keeps_pane
test_wrapped_unsubmitted_glyph_keeps_pane
test_wrapped_past_capture_bound_keeps_pane
test_wrapped_idle_prompt_closes_pane
test_zsh_continuation_prompt_keeps_pane
test_herdr_unknown_composer_keeps_pane
test_live_agent_keeps_pane
test_unfinished_exit_keeps_pane
test_teardown_after_close_still_returns_copy
test_closed_pane_reads_done_and_closed_beside_open_windows
test_unfinished_last_line_outranks_finish_signals
test_watcher_closes_finished_pr_workers
test_pending_steer_keeps_pane
test_steer_after_close_is_surfaced_without_typing
test_send_to_closed_pane_never_types_into_prefix_window
test_herdr_leftover_composer_needs_nothing_below
test_closed_pane_readers_ignore_prefix_window
test_landed_teardown_without_lsof_spares_prefix_window
test_recorded_windows_skips_closed_panes
