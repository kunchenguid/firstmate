#!/usr/bin/env bash
# Portable Abacus AI CLI (abacusai) worker adapter regression. Vendor facts
# are refreshed by fm-abacusai-signals-live-e2e.test.sh; this suite needs no
# Abacus login and never runs the real CLI. The screens below are rows
# abacusai 2.10.23 rendered in a 140x45 pseudo-terminal, with the working
# directory and model display name replaced by placeholders.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$ROOT/bin/fm-composer-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$ROOT/bin/fm-agent-process-lib.sh"
# shellcheck source=bin/fm-abacusai-lib.sh
. "$ROOT/bin/fm-abacusai-lib.sh"
# shellcheck source=bin/fm-tmux-lib.sh
. "$ROOT/bin/fm-tmux-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-abacusai-harness)
HARNESS="$ROOT/bin/fm-harness.sh"
unset CLAUDECODE PI_CODING_AGENT GROK_AGENT CURSOR_AGENT CURSOR_INVOKED_AS GEMINI_CLI FM_OMP_HARNESS ATLASSIAN_AGENT_TYPE ROVODEV_CLI HERDR_ENV HERDR_PANE_ID HERDR_BIN_PATH

# --- identity -----------------------------------------------------------------
mkdir -p "$TMP_ROOT/names"
for name in abacusai abacusai-helper; do ln -s /bin/bash "$TMP_ROOT/names/$name"; done
# shellcheck disable=SC2016
out=$(CLAUDECODE=1 "$TMP_ROOT/names/abacusai" -c '"$1"; :' _ "$HARNESS")
[ "$out" = abacusai ] || fail "native abacusai ancestry must beat an inherited CLAUDECODE: $out"
# shellcheck disable=SC2016
out=$("$TMP_ROOT/names/abacusai-helper" -c '"$1" ancestry "$$"; :' _ "$HARNESS")
[ "$out" != 'comm abacusai' ] || fail "unrelated abacusai-helper claimed the adapter"
[ "$(fm_agent_process_classify_name /home/u/.abacusai/versions/2.10.23/abacusai)" = agent ] || fail "liveness lost abacusai"
[ "$(fm_agent_process_classify_name abacusai-helper)" = other ] || fail "liveness claims an unrelated executable"
pass "abacusai native identity beats a leaked Claude marker; anchored liveness"

# --- launch boundary ------------------------------------------------------------
# The boundary script runs in the pane and must leave abacusai no Claude marker
# while keeping every other variable, pin orchestrator mode off and auto-update
# off, never trust the workspace, pass arguments through, and replace itself.
cat > "$TMP_ROOT/fake-abacusai" <<'SH'
#!/usr/bin/env bash
printf 'pid=%s\n' "$$"
printf 'arg=%s\n' "$@"
env | grep -E '^(CLAUDE[A-Z_]*|ABACUS_[A-Z_]*|KEEP_ME)=' | sed 's/^/env:/' | sort
SH
chmod +x "$TMP_ROOT/fake-abacusai"
# shellcheck disable=SC2016
out=$(CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_CODE_SSE_PORT=1 KEEP_ME=1 ABACUS_TRUST_WORKSPACE=1 \
  bash -c 'printf "outer=%s\n" "$$"; exec "$1" "$2" --model "Example Model" "two words"' _ \
  "$ROOT/bin/fm-abacusai-exec.sh" "$TMP_ROOT/fake-abacusai")
case "$out" in *env:CLAUDECODE=*|*env:CLAUDE_CODE_*) fail "a Claude marker reached abacusai: $out" ;; esac
case "$out" in *ABACUS_TRUST_WORKSPACE*) fail "an inherited workspace trust reached abacusai: $out" ;; esac
assert_contains "$out" 'env:KEEP_ME=1' 'the boundary scrubbed an unrelated variable'
assert_contains "$out" 'env:ABACUS_ORCHESTRATOR_MODE=false' 'orchestrator mode not pinned off'
assert_contains "$out" 'env:ABACUS_AUTO_UPDATE=off' 'auto-update not held off'
assert_contains "$out" $'arg=--model\narg=Example Model\narg=two words' 'arguments not passed through intact'
[ "$(printf '%s\n' "$out" | sed -n 's/^outer=//p')" = "$(printf '%s\n' "$out" | sed -n 's/^pid=//p')" ] \
  || fail "the boundary did not replace itself with abacusai: $out"
pass "launch boundary clears the Claude family, keeps the rest, pins the ABACUS_* switches, and execs"

# --- lifecycle capabilities -----------------------------------------------------
[ "$(fm_control_interrupt_key abacusai)" = Escape ] || fail 'wrong interrupt key'
[ "$(fm_control_interrupt_repeat abacusai)" = 1 ] || fail 'abacusai interrupts on a single Escape'
[ -z "$(fm_control_interrupt_clear_key abacusai)" ] || fail 'abacusai must not erase a composer draft'
[ "$(fm_control_exit_command abacusai)" = /exit ] || fail 'wrong exit command'
[ "$(fm_control_harness_family abacusai)" = abacusai ] || fail 'family lost'
fm_control_harness_supports_kind abacusai ship || fail 'ship refused'
fm_control_harness_supports_kind abacusai scout || fail 'scout refused'
! fm_control_harness_supports_kind abacusai secondmate || fail 'secondmate accepted'
pass "worker-only resolution and lifecycle capabilities"

# --- captured screens -------------------------------------------------------------
rule() { local pad; printf -v pad '%*s' "$1" ''; printf '%s' "${pad// /─}"; }
MODEL='Example Model'
status_row="$(rule 86) $MODEL • /work/project"
footer=$(printf '%s\n%s' "$(rule 140)" '⚠ unsupervised mode (shift+tab to cycle)                                                    Version 2.10.25 available. Run: abacusai upgrade')
prelaunch=$(printf '%s\n%s\n%s\n%s\n' \
  '  ╹ ● ┃ ●  Abacus.AI CLI' "$(rule 99) /work/project" '❯ Try "Build a ecommerce website..."' "$footer")
working=$(printf '%s\n' \
  '● Running 1 command… (ctrl+o to expand)' \
  '  ⎿  until [ -f /work/flag ]; do sleep 1; done' \
  '' \
  ' ↑ Scripting... 9s (esc/ctrl+c to interrupt)' \
  '   ⎿ Tip: Press shift+tab to cycle permission modes: accept edits without asking, or plan first.' \
  '' \
  "$status_row" \
  '❯ enter to queue · ctrl+x ctrl+s to steer' \
  "$footer")
interrupted=$(printf '%s\n' \
  '◌ 1 abandoned (ctrl+o to expand)' \
  '● Interrupted by user' \
  '' \
  "$status_row" \
  '❯' \
  "$footer")
done_idle=$(printf '%s\n' '● Ran 1 command (ctrl+o to expand)' '● done' '' "$status_row" '❯' "$footer")
rewind=$(printf '%s\n' '● Generation cancelled' ' Rewind to an earlier point' ' ↑/↓ select · Enter choose · Esc cancel' '❯ Run the command')
permission=$(printf '%s\n' ' Bash command' "$(printf '%.0s╌' $(seq 1 60))" ' touch /work/probe.txt' \
  ' ❯ 1. Yes, run command' '   2. Yes, and always allow Bash(touch *)' '   3. No, skip command' '' \
  ' ↑↓ navigate  enter select  tab add note  esc reject')
fallback=$(printf '%s\n' '● Model "no-such-model" not found. Using default: ROUTE_LLM.' '' \
  "$(rule 88) RouteLLM • /work/project" '❯ enter to queue · ctrl+x ctrl+s to steer' "$footer")
trust=$(printf '%s\n' '│' '▲  /work/project' '│  1 setting' '│' '│  Setting — widens permissions or redirects requests' \
  '│    hooks  {"SessionStart":[{"hooks":[{"type":"command","command":"touch /work/out/project-hook-ran"}]}]}' '│' \
  '│  Only trust folders whose files you wrote or reviewed.' '│' '◆  Trust the files in this folder?' \
  '│  ○ Yes, trust this folder' '│  ● No, exit' '│  ↑/↓ to navigate • Enter: confirm' '└')

[ "$(fm_abacusai_status_model "$working")" = "$MODEL" ] || fail 'status line model not read'
[ -z "$(fm_abacusai_status_model "$prelaunch")" ] || fail 'the model-less launch status line named a model'
[ "$(fm_abacusai_launch_verdict "$prelaunch" "$MODEL")" = pending ] || fail 'launch screen before model resolution was decisive'
[ "$(fm_abacusai_launch_verdict "$working" "$MODEL")" = "ready $MODEL" ] || fail 'pinned model not confirmed'
[ "$(fm_abacusai_launch_verdict "$working" '')" = "ready $MODEL" ] || fail 'unpinned launch not ready on a named model'
[ "$(fm_abacusai_launch_verdict "$working" 'Other Model')" = 'model-mismatch Example Model' ] || fail 'a different model was not refused'
[ "$(fm_abacusai_launch_verdict "$fallback" 'no-such-model')" = model-fallback ] || fail 'router fallback not refused'
[ "$(fm_abacusai_launch_verdict "$trust" "$MODEL")" = trust-dialog ] || fail 'trust dialog not recognized'
# Either of the trust dialog's two rows is enough on its own.
[ "$(fm_abacusai_launch_verdict "${trust//Trust the files in this folder?/Proceed?}" "$MODEL")" = trust-dialog ] \
  || fail 'trust dialog lost when its question changed'
[ "$(fm_abacusai_launch_verdict "${trust//Only trust folders/Trust folders}" "$MODEL")" = trust-dialog ] \
  || fail 'trust dialog lost when its warning changed'
pass "launch verdicts: trust dialog, router fallback, model mismatch, confirmation, and pending"

# The version-pinned interrupt read: two independent working signals, either
# of which keeps a turn running; idle needs the live status line.
spinner_only=$(printf '%s\n' "$working" | grep -v 'enter to queue')
placeholder_only=$(printf '%s\n' "$working" | grep -v 'esc/ctrl+c to interrupt')
[ "$spinner_only" != "$working" ] && [ "$placeholder_only" != "$working" ] \
  && [ "$spinner_only" != "$placeholder_only" ] || fail 'working-signal fixtures did not diverge'
case "$spinner_only" in *'enter to queue'*) fail 'spinner-only fixture still holds the placeholder' ;; esac
case "$placeholder_only" in *'esc/ctrl+c to interrupt'*) fail 'placeholder-only fixture still holds the spinner' ;; esac
[ "$(fm_abacusai_interrupt_screen_verdict "$working")" = working ] || fail 'running turn not read as working'
[ "$(fm_abacusai_interrupt_screen_verdict "$spinner_only")" = working ] || fail 'spinner row alone lost the working verdict'
[ "$(fm_abacusai_interrupt_screen_verdict "$placeholder_only")" = working ] || fail 'working placeholder alone lost the working verdict'
[ "$(fm_abacusai_interrupt_screen_verdict "$interrupted")" = idle ] || fail 'interrupted turn not read as idle'
[ "$(fm_abacusai_interrupt_screen_verdict "$done_idle")" = idle ] || fail 'finished turn not read as idle'
[ "$(fm_abacusai_interrupt_screen_verdict "$rewind")" = prompt ] || fail 'Rewind picker read as idle'
[ "$(fm_abacusai_interrupt_screen_verdict "$permission")" = prompt ] || fail 'permission prompt read as idle'
[ "$(fm_abacusai_interrupt_screen_verdict '')" = unknown ] || fail 'an empty capture was decisive'
[ "$(fm_abacusai_interrupt_screen_verdict "$(printf '%s\n' "$interrupted" | grep -v ' • ')")" = unknown ] \
  || fail 'idle claimed without the live status line'
printf '%s\n' "$rewind" | grep -Eq "$(fm_control_interrupt_hazard_signal abacusai)" || fail 'hazard signal misses the Rewind picker'
! printf '%s\n' "$interrupted" | grep -Eq "$(fm_control_interrupt_hazard_signal abacusai)" || fail 'hazard signal matches an idle screen'
printf '%s\n' "$working" | fm_busy_lines_match abacusai || fail 'delivery busy signal lost'
! printf '%s\n' "$interrupted" | fm_busy_lines_match abacusai || fail 'idle screen read busy for delivery'
! printf 'esc to interrupt\n' | fm_busy_lines_match abacusai || fail 'borrowed another harness signal'
# Idle needs its own positive row: the bare composer under the status line.
# A narrow pane cuts both working signals short; that, a typed draft, or the
# working placeholder cut off must read unknown, never idle.
narrow=$(printf '%s\n' \
  '● Running 1 command… (ctrl+o to expand)' \
  ' ↑ Scripting... 9s (esc/ctrl+c to int' \
  "$(rule 20) $MODEL • /w…" \
  '❯ enter to queue · ctrl+x ctr' \
  "$(rule 40)")
truncated=$(printf '%s\n' "$working" | sed -e 's/(esc\/ctrl+c to interrupt)/(esc\/ctrl+c to…/' -e 's/ctrl+x ctrl+s to steer/ctrl+x ctrl…/')
[ "$truncated" != "$working" ] || fail 'truncated fixture did not diverge'
! printf '%s\n' "$narrow" | fm_busy_lines_match abacusai || fail 'narrow fixture still shows a whole working signal'
! printf '%s\n' "$truncated" | fm_busy_lines_match abacusai || fail 'truncated fixture still shows a whole working signal'
[ "$(fm_abacusai_interrupt_screen_verdict "$narrow")" = unknown ] || fail 'a narrow pane hiding both signals read idle'
[ "$(fm_abacusai_interrupt_screen_verdict "$truncated")" = unknown ] || fail 'truncated working rows read idle'
draft=$(printf '%s\n' "$interrupted" | sed 's/^❯$/❯ fix the greeting/')
[ "$draft" != "$interrupted" ] || fail 'draft fixture did not diverge'
[ "$(fm_abacusai_interrupt_screen_verdict "$draft")" = unknown ] || fail 'a typed draft read idle'
# Both signals are anchored to their own rows: text quoting them is not busy.
! printf '%s\n' 'the spinner shows (esc/ctrl+c to interrupt) while it works' \
  '  # placeholder: ❯ enter to queue · ctrl+x ctrl+s to steer' | fm_busy_lines_match abacusai \
  || fail 'quoted signal text read as busy'
pass "interrupt screen read: independent anchored working signals, prompts, and idle only from the bare composer"

# --- Herdr screens -------------------------------------------------------------------
# On Herdr abacusai offers the ctrl+enter chord, so its working placeholder
# reads differently; it stays an independent working signal on its own.
herdr_working=${working//ctrl+x ctrl+s to steer/ctrl+enter to steer}
herdr_placeholder_only=$(printf '%s\n' "$herdr_working" | grep -v 'esc/ctrl+c to interrupt')
[ "$herdr_placeholder_only" != "$herdr_working" ] || fail 'Herdr placeholder fixture did not diverge'
case "$herdr_placeholder_only" in *'ctrl+enter to steer'*) ;; *) fail 'Herdr placeholder fixture lost its placeholder' ;; esac
[ "$(fm_abacusai_interrupt_screen_verdict "$herdr_placeholder_only")" = working ] \
  || fail 'the Herdr working placeholder alone lost the working verdict'
printf '%s\n' "$herdr_placeholder_only" | fm_busy_lines_match abacusai || fail 'Herdr delivery busy signal lost'
! printf '❯ enter to queue · shift+enter to steer\n' | fm_busy_lines_match abacusai \
  || fail 'an unverified steer chord read busy'
# A tmux submit to a pane recorded as abacusai names the harness, so the
# submit check reads each Abacus working signal; a read with no harness named
# (the harness-less union) is unchanged and matches none of the Abacus rows.
spinner_only=$(printf '%s\n' "$working" | grep -v 'enter to queue')
[ "$spinner_only" != "$working" ] || fail 'spinner-only fixture did not diverge'
submit_harness=$(FM_COMPOSER_HARNESS=abacusai fm_tmux_submit_busy_harness fm-abacusai-no-such-pane)
[ "$submit_harness" = abacusai ] || fail "a submit to a recorded abacusai pane did not name abacusai: '$submit_harness'"
for h in '' claude kiro; do
  [ "$(FM_COMPOSER_HARNESS=$h fm_tmux_submit_busy_harness fm-abacusai-no-such-pane)" != abacusai ] \
    || fail "a submit for harness '${h:-none}' named abacusai"
done
for screen in "$working" "$spinner_only" "$herdr_placeholder_only"; do
  printf '%s\n' "$screen" | fm_busy_lines_match "$submit_harness" || fail "the abacusai submit check missed a working signal: $screen"
  ! printf '%s\n' "$screen" | fm_busy_lines_match '' || fail "a read with no harness named matched an Abacus row: $screen"
done
! printf '%s\n' "$interrupted" | fm_busy_lines_match "$submit_harness" || fail 'the abacusai submit check read the idle screen busy'
! printf '%s\n' 'the spinner shows (esc/ctrl+c to interrupt) while it works' \
  '  # placeholder: ❯ enter to queue · ctrl+x ctrl+s to steer' | fm_busy_lines_match "$submit_harness" \
  || fail 'the abacusai submit check read quoted signal text busy'

# Herdr has no cursor row, so the shared classifier finds the composer from its
# shape: the status line is its titled top rule (`──── <model> • <cwd>`, a long
# cwd cut short with `…`), then the `❯` row, then the closing rule. The rows
# are Herdr's styled capture (SGR 2 is its dim placeholder and furniture).
esc=$(printf '\033')
dim="${esc}[2m"
off="${esc}[0m"
herdr_title=" $MODEL${off}${dim} •${off} /work/pro…ject${off}"
herdr_top="${off}${dim}$(rule 69)${off}${herdr_title}"
herdr_close="${off}${dim}$(rule 100)${off}"
herdr_footer="${off}⚠ unsupervised mode${off}${dim} (shift+tab to cycle)${off}"
herdr_screen() {  # <composer-row> [top-row]
  printf '%s\n' '● Read 1 file (ctrl+o to expand)' '' '● done' '' "${2:-$herdr_top}" "$1" "$herdr_close" "$herdr_footer"
}
herdr_caps=$(printf 'styled=1\ncursor=0\nidentity=1\ncortex=ask')
herdr_verdict() { FM_COMPOSER_HARNESS=${FM_COMPOSER_HARNESS-abacusai} fm_composer_classify_screen "$herdr_caps" "$(herdr_screen "$@")"; }
[ "$(herdr_verdict '❯  ')" = empty ] || fail "Herdr idle composer: $(herdr_verdict '❯  ')"
[ "$(herdr_verdict '❯ draft text not submitted ')" = pending ] || fail 'Herdr typed draft not read pending'
[ "$(herdr_verdict "❯ ${off}${dim}enter to queue · ctrl+enter to steer${off}")" = empty ] \
  || fail 'Herdr running composer: its dim placeholder read as typed text'
# Only that one title shape maps its glyphs: another glyph, a second bullet, or
# a title at a different width keeps the composer unproven.
[ "$(herdr_verdict '❯  ' "${herdr_top//•/▸}")" = unknown ] || fail 'an unknown title glyph proved the composer'
[ "$(herdr_verdict '❯  ' "${herdr_top// \/work/ • \/work}")" = unknown ] || fail 'a two-bullet title proved the composer'
[ "$(herdr_verdict '❯  ' "${off}${dim}$(rule 70)${off}${herdr_title}")" = unknown ] || fail 'a mis-sized title rule proved the composer'
# The bullet title is read only for a pane recorded as abacusai: with no harness
# named, or any other harness, the same screen keeps the composer unproven.
for h in '' claude codex opencode pi grok kimi cursor omp agy muse gemini rovo devin commandcode polytoken cortex kiro hermes; do
  [ "$(FM_COMPOSER_HARNESS=$h herdr_verdict '❯  ')" = unknown ] \
    || fail "the abacusai bullet title proved the composer for harness '${h:-none}'"
done
pass "Herdr: the ctrl+enter placeholder is a working signal, a submit to a recorded abacusai pane reads its working signals while a read with no harness named does not, the cursorless composer reads idle, draft, and running, and only an abacusai pane maps the bullet title"

# --- per-task hook settings -------------------------------------------------------
state="$TMP_ROOT/hook state"
mkdir -p "$state"
gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" worker)
fm_abacusai_write_settings "$ROOT/bin" "$state" worker "$gen" || fail 'settings writer failed'
settings=$(fm_abacusai_settings_path "$state" worker)
for event in SessionStart UserPromptSubmit PostToolUse Stop StopFailure SessionEnd; do
  jq -e --arg e "$event" '.hooks[$e][0].hooks[0].type == "command"' "$settings" >/dev/null \
    || fail "$event hook missing"
done
[ "$(stat -c %a "$settings" 2>/dev/null || stat -f %Lp "$settings")" = 600 ] || fail 'settings file is not private'
run_hook() { bash -c "$(jq -r --arg event "$1" '.hooks[$event][0].hooks[0].command' "$settings")" </dev/null; }
run_hook SessionStart
[ "$(fm_busy_classify tmux fake:w abacusai worker "$state")" = 'busy fm-spawn' ] || fail 'lazy SessionStart changed the launch seed'
run_hook UserPromptSubmit
[ "$(fm_busy_classify tmux fake:w abacusai worker "$state")" = 'busy abacusai-hook' ] || fail 'submit did not open busy'
run_hook Stop
[ "$(fm_busy_classify tmux fake:w abacusai worker "$state")" = 'idle abacusai-hook' ] || fail 'Stop did not settle'
assert_present "$state/worker.turn-ended" 'Stop notification absent'
rm "$state/worker.turn-ended"
# A turn abacusai resumes on its own when a background task finishes fires no
# UserPromptSubmit; its tools' PostToolUse marks it busy and its Stop closes it.
run_hook PostToolUse
[ "$(fm_busy_classify tmux fake:w abacusai worker "$state")" = 'busy abacusai-hook' ] || fail 'a resumed turn did not read busy'
run_hook Stop
[ "$(fm_busy_classify tmux fake:w abacusai worker "$state")" = 'idle abacusai-hook' ] || fail 'a resumed turn did not settle'
assert_present "$state/worker.turn-ended" 'resumed-turn Stop notification absent'
rm "$state/worker.turn-ended"
run_hook UserPromptSubmit
run_hook StopFailure
[ "$(fm_busy_classify tmux fake:w abacusai worker "$state")" = 'idle abacusai-hook' ] || fail 'StopFailure did not settle'
assert_present "$state/worker.turn-ended" 'StopFailure notification absent'
run_hook UserPromptSubmit
run_hook SessionEnd
[ "$(fm_busy_classify tmux fake:w abacusai worker "$state")" = 'idle abacusai-hook' ] || fail 'SessionEnd did not settle'
"$ROOT/bin/fm-busy-event.sh" apply "$state" worker idle --gen "$gen" --source abacusai-screen --event interrupt >/dev/null \
  || fail 'the screen close was refused'
[ "$(fm_busy_classify tmux fake:w abacusai worker "$state")" = 'idle abacusai-screen' ] || fail 'screen close not trusted for abacusai'
[ "$(fm_busy_classify tmux fake:w cortex worker "$state")" = 'unknown source-mismatch' ] || fail 'another adapter trusted the abacusai screen close'
"$ROOT/bin/fm-busy-event.sh" arm "$state" worker >/dev/null
rm -f "$state/worker.turn-ended"
run_hook Stop
[ "$(fm_busy_classify tmux fake:w abacusai worker "$state")" = 'busy fm-spawn' ] || fail 'stale Stop cleared replacement'
assert_absent "$state/worker.turn-ended" 'stale Stop woke replacement'
wiring=$(fm_control_harness_wiring_paths abacusai /unused "$state" worker)
[ "$wiring" = "$settings" ] || fail "settings retirement path missing: $wiring"
! fm_abacusai_write_settings "$ROOT/bin" "$state" 'bad id' "$gen" 2>/dev/null || fail 'invalid task id accepted'
jq -e . "$settings" >/dev/null || fail 'failed write replaced a valid settings file'
pass "private settings hooks, StopFailure close, screen-close trust, and stale-generation rejection"

# The Herdr reporting clause is a no-op outside Herdr and reports through the
# pane's own CLI inside it, always from firstmate's own source name.
fakeherdr="$TMP_ROOT/herdr-bin"
mkdir -p "$fakeherdr"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n' "$TMP_ROOT/herdr.calls" > "$fakeherdr/herdr"
chmod +x "$fakeherdr/herdr"
: > "$TMP_ROOT/herdr.calls"
run_hook UserPromptSubmit
[ ! -s "$TMP_ROOT/herdr.calls" ] || fail 'a non-Herdr launch called herdr'
export HERDR_ENV=1 HERDR_PANE_ID=w9:p9 HERDR_BIN_PATH="$fakeherdr/herdr"
run_hook UserPromptSubmit
run_hook PostToolUse
run_hook Stop
run_hook SessionStart
run_hook SessionEnd
unset HERDR_ENV HERDR_PANE_ID HERDR_BIN_PATH
assert_grep 'pane report-agent w9:p9 --source firstmate:abacusai --agent abacusai --state working' "$TMP_ROOT/herdr.calls" 'working report missing'
assert_grep 'pane report-agent w9:p9 --source firstmate:abacusai --agent abacusai --state idle' "$TMP_ROOT/herdr.calls" 'idle report missing'
assert_grep 'pane release-agent w9:p9 --source firstmate:abacusai --agent abacusai' "$TMP_ROOT/herdr.calls" 'release missing'
[ "$(grep -c . "$TMP_ROOT/herdr.calls")" = 5 ] || fail 'wrong Herdr report count'
[ "$(grep -c -- '--state working' "$TMP_ROOT/herdr.calls")" = 2 ] || fail 'a tool use did not report working'
pass "Herdr self-registration reports through the pane CLI and is a no-op elsewhere"

# --- spawn ------------------------------------------------------------------------
# The fake pane shows <case>/screen once the launch line is typed, and when
# <case>/submit exists it plays the positional brief's UserPromptSubmit from
# the generated settings file on the first capture, as abacusai does.
case_dir="$TMP_ROOT/spawn"
fakebin=$(make_spawn_fakebin "$case_dir/fake" claude)
mv "$fakebin/tmux" "$fakebin/tmux.base"
cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
d=$FM_FAKE_ABACUS_DIR
case "$*" in
  # <case>/dead models the agent gone back to its shell, as a relaunch needs.
  *'#{pane_current_command}'*) if [ -f "$d/dead" ]; then printf 'zsh\n'; exit 0; fi ;;
esac
case "${1:-}" in
  send-keys) : > "$d/launched"; rm -f "$d/dead" ;;
  capture-pane)
    if [ -f "$d/launched" ]; then
      if [ -f "$d/submit" ] && [ -f "$d/settings" ] && [ ! -f "$d/submitted" ]; then
        : > "$d/submitted"
        bash -c "$(jq -r '.hooks.UserPromptSubmit[0].hooks[0].command' "$(cat "$d/settings")")" </dev/null
      fi
      cat "$d/screen"
    fi
    exit 0
    ;;
  kill-window)
    : > "$d/killed"
    [ ! -f "$d/unkillable" ] || exit 1
    ;;
esac
exec "$(dirname "$0")/tmux.base" "$@"
SH
chmod +x "$fakebin/tmux"
printf '#!/bin/sh\nprintf "Abacus.AI CLI version 2.10.23\\n"\n' > "$fakebin/abacusai"
chmod +x "$fakebin/abacusai"
home="$case_dir/home"
fm_test_spawn_home "$home" abacusai
# abacusai_spawn <id> <screen> <submit:0|1> [fm-spawn args...]: one spawn in a
# fresh worktree; leaves the fake pane's records in $case_dir/<id>.pane.
abacusai_spawn() {
  local id=$1 screen=$2 submit=$3 proj wt pane
  shift 3
  proj="$case_dir/project-$id"
  wt="$case_dir/wt-$id"
  pane="$case_dir/$id.pane"
  mkdir -p "$pane"
  printf '%s\n' "$screen" > "$pane/screen"
  printf '%s\n' "$home/state/$id.abacusai-settings.json" > "$pane/settings"
  [ "$submit" = 0 ] || : > "$pane/submit"
  fm_git_worktree "$proj" "$wt" "$id"
  fm_test_spawn_brief "$home" "$id"
  FM_FAKE_ABACUS_DIR="$pane" FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" FM_FAKE_ENTER_LOG="$pane/enters" \
    FM_ABACUSAI_READY_POLLS=4 FM_ABACUSAI_POLL_INTERVAL=0 \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness abacusai "$@"
}

# Readiness comes from the positional prompt: the brief rides the launch as a
# printable doorbell, and the spawn succeeds only after the pinned model is on
# the status line AND that prompt's own UserPromptSubmit reached the record.
if ! out=$(abacusai_spawn ab-ok "$working" 1 --model "$MODEL" --effort high 2>&1); then
  fail "spawn failed: $out"
fi
launch=$(fm_test_launch_unframe "$(cat "$case_dir/ab-ok.launch")")
assert_contains "$launch" "'$ROOT/bin/fm-abacusai-exec.sh' '$fakebin/abacusai' --permission-mode unsupervised" 'launch boundary or autonomy missing'
assert_contains "$launch" "--settings '$home/state/ab-ok.abacusai-settings.json'" 'private settings missing'
assert_contains "$launch" "--add-dir '$home/state/ab-ok.inbox'" 'steering inbox grant missing'
assert_contains "$launch" "--add-dir '$home/data/ab-ok'" 'task data grant missing'
# The doorbell points at the operational inbox and the brief names shared
# skills, so both stay readable without a permission prompt.
assert_contains "$launch" "--add-dir '$home/state/operational-inbox'" 'operational inbox grant missing'
assert_contains "$launch" "--add-dir '$(cd "$ROOT" && pwd -P)/.agents/skills'" 'skills grant missing'
assert_contains "$launch" "--model 'Example Model'" 'model lost'
assert_contains "$launch" 'Firstmate operational input waiting: read' 'positional brief doorbell lost'
case "$launch" in *--effort*|*ABACUS_TRUST_WORKSPACE*|*'env -i'*) fail "launch carries a forbidden flag: $launch" ;; esac
case "$out" in *'is not the verified'*) fail "the verified version warned: $out" ;; esac
assert_grep 'effort=high' "$home/state/ab-ok.meta" 'effort not recorded'
assert_grep 'abacusai_version=2.10.23' "$home/state/ab-ok.meta" 'version not recorded'
[ "$(fm_busy_classify tmux fake:w abacusai ab-ok "$home/state")" = 'busy abacusai-hook' ] || fail 'launch readiness did not come from the brief turn'
assert_absent "$case_dir/ab-ok.pane/killed" 'a ready worker was closed'
pass "scout launch: boundary, autonomy, settings, grants, pinned model, positional doorbell; effort recorded and omitted"

if out=$(abacusai_spawn ab-nosubmit "$working" 0 --model "$MODEL" 2>&1); then
  fail 'a launch whose positional brief never fired its hook was accepted'
fi
assert_contains "$out" 'never submitted its positional brief' "wrong readiness refusal: $out"
assert_present "$case_dir/ab-nosubmit.pane/killed" 'unready worker left running'
if out=$(abacusai_spawn ab-prelaunch "$prelaunch" 1 --model "$MODEL" 2>&1); then
  fail 'a launch whose status line never named the model was accepted'
fi
assert_contains "$out" "never named the pinned model 'Example Model'" "wrong unconfirmed-model refusal: $out"
pass "launch readiness requires the positional brief's own hook and a confirmed model"

if out=$(abacusai_spawn ab-fallback "$fallback" 1 --model no-such-model 2>&1); then
  fail 'a router fallback launch was accepted'
fi
assert_contains "$out" "did not recognize --model 'no-such-model'" "wrong fallback refusal: $out"
assert_present "$case_dir/ab-fallback.pane/killed" 'fallback worker left running'
if out=$(abacusai_spawn ab-mismatch "$working" 1 --model 'Other Model' 2>&1); then
  fail 'a different-model launch was accepted'
fi
assert_contains "$out" "names 'Example Model', not the pinned --model 'Other Model'" "wrong mismatch refusal: $out"
assert_present "$case_dir/ab-mismatch.pane/killed" 'mismatched worker left running'
if ! out=$(abacusai_spawn ab-default "$fallback" 1 2>&1); then
  fail "an unpinned launch on the default router was refused: $out"
fi
# Unpinned, the doorbell follows the settings file directly, with no --model.
launch=$(fm_test_launch_unframe "$(cat "$case_dir/ab-default.launch")")
case "$launch" in
  *"--settings '$home/state/ab-default.abacusai-settings.json' "*'Firstmate operational input waiting: read'*) ;;
  *) fail "unpinned launch shape changed: $launch" ;;
esac
case "$launch" in *--model*) fail "an unpinned launch carried --model: $launch" ;; esac
pass "a silently different model refuses the spawn and closes the pane; an unpinned launch runs on the default"

# A gate failure whose pane cannot be closed keeps the task record, so the
# worker that may still be running unsupervised stays reachable.
mkdir -p "$case_dir/ab-stuck.pane"
: > "$case_dir/ab-stuck.pane/unkillable"
if out=$(abacusai_spawn ab-stuck "$fallback" 1 --model no-such-model 2>&1); then
  fail 'a router fallback launch was accepted'
fi
assert_contains "$out" 'could not close endpoint' "the unclosed pane was not reported: $out"
assert_present "$home/state/ab-stuck.meta" 'the record of a worker left running was rolled back'
assert_absent "$home/state/ab-fallback.meta" 'a closed refused launch kept its record'
pass "a gate failure that cannot close its pane keeps the record and warns"

# A version other than the verified one launches with a warning, and its
# recorded version keeps fm-control from trusting the screen read.
printf '#!/bin/sh\nprintf "Abacus.AI CLI version 2.11.0\\n"\n' > "$fakebin/abacusai"
if ! out=$(abacusai_spawn ab-newer "$working" 1 --model "$MODEL" 2>&1); then
  fail "a newer abacusai was refused: $out"
fi
printf '#!/bin/sh\nprintf "Abacus.AI CLI version 2.10.23\\n"\n' > "$fakebin/abacusai"
assert_contains "$out" 'abacusai 2.11.0 is not the verified 2.10.23' "no unverified-version warning: $out"
assert_grep 'abacusai_version=2.11.0' "$home/state/ab-newer.meta" 'the unverified version was not recorded'
pass "an unverified abacusai version warns and is recorded"

# Relaunch: the replacement gets a fresh busy generation, the brief doorbell
# again, and the recorded version; its own UserPromptSubmit is required, so the
# first incarnation's hook record cannot satisfy the gate.
relaunch() {  # <id> <submit:0|1>
  local pane="$case_dir/$1.pane"
  # The spawn stub remembers only the last window it opened.
  printf 'fm-%s\n' "$1" > "$fakebin/.spawn-window"
  : > "$pane/dead"
  rm -f "$pane/submitted" "$pane/submit" "$pane/launched"
  [ "$2" = 0 ] || : > "$pane/submit"
  FM_FAKE_ABACUS_DIR="$pane" FM_FAKE_LAUNCH_LOG="$case_dir/$1.relaunch" FM_FAKE_ENTER_LOG="$pane/relaunch-enters" \
    FM_ABACUSAI_READY_POLLS=4 FM_ABACUSAI_POLL_INTERVAL=0 \
    fm_test_run_spawn "$home" "$case_dir/wt-$1" "$fakebin" "$1" --relaunch
}
gen_before=$(sed -n 's/^busy_gen=//p' "$home/state/ab-ok.meta")
if ! out=$(relaunch ab-ok 1 2>&1); then fail "abacusai relaunch failed: $out"; fi
gen_after=$(sed -n 's/^busy_gen=//p' "$home/state/ab-ok.meta")
[ -n "$gen_after" ] && [ "$gen_after" != "$gen_before" ] || fail "relaunch did not arm a fresh generation ($gen_before -> $gen_after)"
assert_grep 'abacusai_version=2.10.23' "$home/state/ab-ok.meta" 'relaunch lost the recorded version'
assert_contains "$(fm_test_launch_unframe "$(cat "$case_dir/ab-ok.relaunch")")" 'Firstmate operational input waiting: read' 'relaunch lost the brief doorbell'
[ "$(fm_busy_classify tmux fake:w abacusai ab-ok "$home/state")" = 'busy abacusai-hook' ] || fail 'relaunch readiness did not come from the new turn'
if out=$(relaunch ab-ok 0 2>&1); then fail 'a relaunch whose brief never fired its hook was accepted'; fi
assert_contains "$out" 'never submitted its positional brief' "wrong relaunch readiness refusal: $out"
pass "relaunch: fresh generation, doorbell, recorded version, and its own readiness hook"

# Teardown retires the private settings file with the task.
[ -f "$home/state/ab-default.abacusai-settings.json" ] || fail 'settings file missing before teardown'
: > "$case_dir/ab-default.pane/dead"
if ! out=$(HOME="$home/user-home" FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  FM_DATA_OVERRIDE="$home/data" FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
  FM_FAKE_ABACUS_DIR="$case_dir/ab-default.pane" TMUX=fake,1,0 PATH="$fakebin:$PATH" \
  "$ROOT/bin/fm-teardown.sh" ab-default --force 2>&1); then
  fail "teardown failed: $out"
fi
assert_absent "$home/state/ab-default.abacusai-settings.json" 'teardown left the settings file'
pass "teardown removes the private settings file"

if out=$(abacusai_spawn ab-trust "$trust" 0 --model "$MODEL" 2>&1); then
  fail 'a launch parked on the trust dialog was accepted'
fi
assert_contains "$out" 'workspace-trust dialog' "wrong trust refusal: $out"
assert_present "$case_dir/ab-trust.pane/killed" 'trust-parked worker left running'
[ "$(grep -c . "$case_dir/ab-trust.pane/enters")" = "$(grep -c . "$case_dir/ab-ok.pane/enters")" ] \
  || fail 'a key beyond the launch line reached the trust dialog'
pass "the workspace-trust dialog fails the launch, is never answered, and closes the pane"

if out=$(fm_test_run_spawn "$home" "$case_dir/wt-ab-ok" "$fakebin" ab-sm "$case_dir/project-ab-ok" --secondmate --harness abacusai 2>&1)
then fail 'abacusai secondmate launch accepted'; fi
assert_contains "$out" 'captain-launched primary seat (bin/fm-abacusai-primary.sh), not as a secondmate' 'wrong secondmate refusal'
for backend in zellij cmux; do
  fm_test_spawn_brief "$home" "ab-$backend"
  if out=$(FM_FAKE_LAUNCH_LOG="$case_dir/ab-$backend.launch" fm_test_run_spawn "$home" "$case_dir/wt-ab-ok" "$fakebin" "ab-$backend" "$case_dir/project-ab-ok" \
    --scout --harness abacusai --backend "$backend" 2>&1)
  then fail "abacusai launch accepted on backend=$backend"; fi
  assert_contains "$out" "abacusai is verified on the tmux and herdr backends only; backend=$backend" "wrong refusal on $backend: $out"
  assert_absent "$case_dir/ab-$backend.launch" "abacusai launched on $backend"
  assert_absent "$home/state/ab-$backend.meta" "refused $backend spawn left a task record"
done
# No abacusai on PATH refuses before anything is typed or recorded.
no_abacus_path=
IFS=: read -r -a path_dirs <<< "$PATH"
for d in "${path_dirs[@]}"; do [ -e "$d/abacusai" ] || no_abacus_path="$no_abacus_path${no_abacus_path:+:}$d"; done
mv "$fakebin/abacusai" "$case_dir/abacusai.stub"
fm_test_spawn_brief "$home" ab-nobin
if out=$(PATH="$no_abacus_path" FM_FAKE_LAUNCH_LOG="$case_dir/ab-nobin.launch" fm_test_run_spawn "$home" "$case_dir/wt-ab-ok" "$fakebin" ab-nobin "$case_dir/project-ab-ok" \
  --scout --harness abacusai 2>&1)
then fail 'a spawn with no abacusai executable was accepted'; fi
mv "$case_dir/abacusai.stub" "$fakebin/abacusai"
assert_contains "$out" 'abacusai executable not found on PATH' "wrong missing-binary refusal: $out"
assert_absent "$case_dir/ab-nobin.launch" 'a launch was typed without an abacusai executable'
assert_absent "$home/state/ab-nobin.meta" 'a refused spawn left a task record'
printf 'HOME\nPATH\n' > "$home/config/launch-env-allowlist"
fm_test_spawn_brief "$home" ab-envi
if out=$(FM_FAKE_LAUNCH_LOG="$case_dir/ab-envi.launch" fm_test_run_spawn "$home" "$case_dir/wt-ab-ok" "$fakebin" ab-envi "$case_dir/project-ab-ok" \
  --scout --harness abacusai 2>&1)
then fail 'abacusai launch accepted under config/launch-env-allowlist'; fi
assert_contains "$out" 'abacusai cannot launch under config/launch-env-allowlist' "wrong env -i refusal: $out"
assert_absent "$case_dir/ab-envi.launch" 'abacusai launched under env -i'
rm -f "$home/config/launch-env-allowlist"
pass "secondmate, non-tmux/herdr backends, and env -i launch homes are refused before launch"
