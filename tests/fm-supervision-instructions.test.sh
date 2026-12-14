#!/usr/bin/env bash
# Tests for harness-aware supervision instruction rendering.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-supervision-instructions)
RENDER="$ROOT/bin/fm-supervision-instructions.sh"

test_droid_protocol_is_local_secondmate_reference_only() {
  local home="$TMP_ROOT/droid-child" parent="$TMP_ROOT/droid-parent"
  local incomplete="$TMP_ROOT/droid-incomplete" out rc
  mkdir -p "$home" "$parent" "$incomplete/bin" "$incomplete/docs/supervision-protocols"

  rc=0
  out=$(FM_HOME="$home" "$RENDER" --harness droid 2>&1) || rc=$?
  expect_code 1 "$rc" "Droid protocol must refuse an ordinary primary or worker home"
  assert_contains "$out" "requires a local secondmate home" "wrong-role refusal should explain the boundary"

  printf '%s\n' droid-child > "$home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$home/.fm-secondmate-parent"
  rc=0
  out=$(FM_HOME="$home" "$RENDER" --harness droid 2>&1) || rc=$?
  expect_code 1 "$rc" "Droid protocol must refuse a remote secondmate home"

  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$home/.fm-secondmate-parent"
  rc=0
  out=$(FM_HOME="$home" FM_TASK_INBOX="$home/state/worker.inbox" "$RENDER" --harness droid 2>&1) || rc=$?
  expect_code 1 "$rc" "Droid worker in a local secondmate home must still refuse"
  assert_contains "$out" "requires the local secondmate steering inbox" "worker-role refusal should explain the inbox boundary"

  out=$(FM_HOME="$home" FM_TASK_INBOX='' "$RENDER" --harness droid --read-only 1) ||
    fail "a local secondmate should be able to read the Droid protocol"
  assert_contains "$out" 'Mode: Droid secondmate protocol reference.' 'selector did not render the Droid protocol'
  assert_contains "$out" 'WAKE_ACK_REQUIRED' 'protocol omitted the durable acknowledgement'
  assert_contains "$out" 'Do not arm a watcher' 'reference must keep watcher ownership with the parent'
  assert_contains "$out" 'own generation' 'reference must bind readiness to the launch generation'
  assert_not_contains "$out" 'Mode: Unknown harness fallback.' 'Droid must not inherit generic arm guidance'
  out=$(FM_HOME="$home" FM_TASK_INBOX="$parent/state/droid-child.inbox" "$RENDER" --harness droid --repair-line --queue-pending 1) ||
    fail "local Droid repair readback failed"
  assert_contains "$out" 'owned by the parent watcher' 'repair must keep parent ownership'
  assert_not_contains "$out" 'fm-watch-arm' 'repair must not direct an alternate arm'

  cp "$RENDER" "$ROOT/bin/fm-bash-compat-lib.sh" "$incomplete/bin/"
  rc=0
  out=$(FM_HOME="$home" "$incomplete/bin/fm-supervision-instructions.sh" --harness droid 2>&1) || rc=$?
  expect_code 1 "$rc" "an installation without the Droid protocol must refuse"
  assert_contains "$out" 'Droid secondmate protocol is missing' 'missing-file refusal should explain the boundary'
  assert_not_contains "$out" 'Mode: Unknown harness fallback.' 'missing Droid protocol must not fall back'
  pass "renderer binds the Droid protocol to a local secondmate home"
}

test_muse_primary_block() {
  local out ordinary
  out=$("$RENDER" --harness muse)
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: muse" "muse heading missing"
  assert_contains "$out" "Mode: Muse tracked-background supervision." "muse snippet missing"
  assert_contains "$out" "bin/fm-watch-arm.sh" "muse snippet missing watcher arm"
  assert_contains "$out" "tracked background" "muse snippet missing tracked background shape"
  assert_not_contains "$out" "Mode: Unknown harness fallback." "muse fell back to unknown"
  ordinary=$(printf '%s\n' "$out" | grep -F -- '- Ordinary wake:')
  assert_contains "$ordinary" "re-arm exactly one" "muse ordinary-wake line missing"
  out=$("$RENDER" --harness muse --repair-line)
  assert_contains "$out" "Muse tracked background task" "muse repair line missing"
  assert_contains "$out" "never shell &" "muse repair line missing anti-pattern guard"
  pass "renderer prints the muse primary block with tracked-background repair"
}

test_selected_harness_block_only() {
  local out
  out=$("$RENDER" --harness codex)
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: codex" "codex heading missing"
  assert_contains "$out" "Mode: Codex Stop hook." "codex snippet missing"
  assert_contains "$out" "bin/fm-watch-checkpoint.sh" "codex checkpoint helper missing"
  # shellcheck disable=SC2016 # Backticks are literal protocol markup.
  assert_contains "$out" 'poll it with `write_stdin` (empty input) until it exits' "codex must read a yielded checkpoint to completion"
  assert_contains "$out" "The Stop hook re-arms a persistent watcher or allows this turn to end." "codex must re-arm or allow the turn to end"
  assert_contains "$out" "Do not start another foreground checkpoint." "codex must not start a successor checkpoint"
  assert_contains "$out" "Send a reply as an interim message only while a checkpoint of yours is still running." "codex interim replies stay inside a running checkpoint"
  assert_contains "$out" "the final answer may end the turn" "codex may end the turn once the queue is drained"
  assert_not_contains "$out" "start exactly one successor checkpoint" "codex must not ask for a successor checkpoint"
  assert_not_contains "$out" "Never send it as the turn's final answer" "codex must not forbid the final answer after the checkpoint exits"
  assert_not_contains "$out" "Keep the turn open while supervision is needed" "codex must not hold the turn open after the checkpoint exits"
  assert_not_contains "$out" "Mode: Claude Stop-hook-owned supervision." "renderer printed the claude snippet too"
  assert_not_contains "$out" "Mode: Pi extension background wake." "renderer printed the pi snippet too"
  pass "renderer prints exactly the selected harness block"
}

test_secondmate_turn_boundary_remains_responsive() {
  local harness out
  for harness in claude codex opencode pi pi-signed grok cursor omp muse unknown; do
    out=$("$RENDER" --harness "$harness")
    # shellcheck disable=SC2016 # Backticks are literal charter markup.
    assert_contains "$out" 'In a secondmate home, apply the routed-work and return-channel rules in `data/charter.md` before the next supervision wait.' \
      "$harness supervision omitted the secondmate turn-boundary obligation"
  done
  pass "every rendered supervision protocol keeps secondmate inbox and finishes ahead of waits"
}

# A Claude home runs the host by default, so its block carries the host
# protocol with no file, exactly as with an opting-in file; an off file
# renders the plain block.
test_supervision_host_protocol_on_a_claude_home_unless_off() {
  local home config plain hosted other
  home="$TMP_ROOT/host-home"
  config="$TMP_ROOT/host-config"
  mkdir -p "$home/state" "$config"
  : > "$config/supervision-host-off"
  plain=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness claude)
  assert_not_contains "$plain" "Supervision host" "a claude home opted out by config/supervision-host-off rendered the host protocol"
  rm -f "$config/supervision-host-off"
  hosted=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness claude)
  : > "$config/supervision-host"
  assert_equals "$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness claude)" "$hosted" \
    "a claude home without config/supervision-host must render exactly what an opted-in claude home renders"
  assert_contains "$hosted" "- Supervision host: on;" "an opted-in claude home did not render the host state line"
  assert_contains "$hosted" "Mode: Claude Stop-hook-owned supervision." "the host protocol replaced the claude protocol instead of adding to it"
  assert_contains "$hosted" "supervision-host: cycle boundary" "the host protocol did not tell main how to handle a park boundary"
  assert_contains "$hosted" "never run the return from it" "the host protocol did not say a handed-back wake is not the captain's return"
  [ "$(printf '%s\n' "$hosted" | grep -vF -e '- Supervision host: on;' | head -n "$(printf '%s\n' "$plain" | wc -l)")" = "$plain" ] \
    || fail "the host protocol changed the claude block it should only append to"
  other=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness pi)
  assert_not_contains "$other" "Supervision host" "a pi primary rendered the host protocol"
  rm -f "$config/supervision-host"
  other=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness pi)
  assert_not_contains "$other" "Supervision host" "a pi primary without config/supervision-host rendered the host protocol"
  pass "renderer adds the supervision-host protocol on a claude home unless config/supervision-host-off opts it out, leaving the claude block intact"
}

# Each non-Pi arm owner gets the host protocol in its own terms, and only its
# own terms; Grok's model-owned arm command becomes the host; a home with
# config/supervision-host-off, or a non-Claude home without the file, renders exactly what
# it did before, with no tag or placeholder.
test_supervision_host_protocol_on_every_arm_owner() {
  local home config harness plain hosted body
  home="$TMP_ROOT/host-owners-home"
  config="$TMP_ROOT/host-owners-config"
  mkdir -p "$home/state" "$config"
  for harness in claude cursor agy opencode omp grok codex; do
    : > "$config/supervision-host-off"
    plain=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness "$harness")
    assert_not_contains "$plain" "Supervision host" "$harness: a home opted out by config/supervision-host-off rendered the host protocol"
    assert_not_contains "$plain" "__FM_" "$harness: a placeholder leaked into the rendered block"
    if [ "$harness" != claude ]; then
      rm -f "$config/supervision-host" "$config/supervision-host-off"
      assert_equals "$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness "$harness")" "$plain" \
        "$harness: a home without config/supervision-host must render the plain block"
    fi
    rm -f "$config/supervision-host-off"
    : > "$config/supervision-host"
    hosted=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness "$harness")
    assert_contains "$hosted" "- Supervision host: on; it takes away-posture wakes and, where the dialog mirror is verified, eligible attended wakes itself, and hands the rest to you (protocol at the end of this block)." \
      "$harness: an opted-in home did not render the host state line naming both postures it takes"
    body=$(printf '%s\n' "$hosted" | sed -n '/^Supervision host: on for this home/,$p')
    [ -n "$body" ] || fail "$harness: the host protocol is missing"
    printf '%s\n' "$body" | grep -E '^\{[a-z,]+\} ' >/dev/null && fail "$harness: a harness tag leaked into the rendered protocol: $body"
    [ "$(printf '%s\n' "$body" | grep -c 'runs the supervision host')" -eq 1 ] \
      || fail "$harness: the protocol must name exactly one arm owner: $body"
    [ "$(printf '%s\n' "$body" | grep -c '^ *Only a wake the host hands back reaches you')" -eq 1 ] \
      || fail "$harness: the protocol must name exactly one wake path: $body"
    [ "$(printf '%s\n' "$body" | grep -c '^3\. ')" -eq 1 ] || fail "$harness: the protocol must say once how the park boundary arrives: $body"
    [ "$(printf '%s\n' "$body" | grep -c '^6\. ./afk. writes only the record here')" -eq 1 ] \
      || fail "$harness: the protocol must say once what /afk does here: $body"
  done
  rm -f "$config/supervision-host"
  plain=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness grok)
  assert_contains "$plain" 'exec bin/fm-watch-arm.sh`' "grok without the file must arm the plain watcher"
  : > "$config/supervision-host-off"
  plain=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness grok)
  assert_contains "$plain" 'exec bin/fm-watch-arm.sh`' "grok with an off file must arm the plain watcher"
  rm -f "$config/supervision-host-off"
  : > "$config/supervision-host"
  hosted=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness grok)
  assert_contains "$hosted" 'exec bin/fm-supervision-host.sh park`' "grok with the file must arm the supervision host"
  assert_not_contains "$hosted" 'fm-watch-arm.sh` call' "grok with the file must re-arm the supervision host, not the plain arm"
  assert_contains "$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness grok --repair-line)" \
    'bin/fm-supervision-host.sh park as its own Grok tracked background task' "grok's repair line must name the host"
  hosted=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness codex)
  assert_contains "$hosted" 'Every foreground checkpoint runs the supervision host' "codex host protocol must name the checkpoint as the host start"
  assert_not_contains "$hosted" 'The Stop hook runs the supervision host' "codex host protocol must not claim a Stop-hook host start"
  pass "renderer gives each non-Pi arm owner the host protocol in its own terms, and grok arms the host"
}

test_unknown_fallback() {
  local out
  out=$("$RENDER" --harness not-real)
  assert_contains "$out" "primary harness: unknown" "unknown heading missing"
  assert_contains "$out" "Mode: Unknown harness fallback." "unknown fallback snippet missing"
  pass "renderer falls back to unknown.md for unverified harness names"
}

test_conditional_stanzas() {
  local home config out
  home="$TMP_ROOT/conditional-home"
  config="$TMP_ROOT/conditional-config"
  mkdir -p "$home/state" "$home/config" "$config"
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness codex --read-only 1 --afk 1 --x-mode 1)
  assert_contains "$out" "- Lock: read-only" "read-only stanza missing"
  assert_contains "$out" "- Away mode: active" "afk stanza missing"
  assert_contains "$out" "- X mode: active" "x-mode stanza missing"
  assert_contains "$out" "$config/x-mode.env" "x-mode stanza did not render the effective config path"
  assert_contains "$out" 'Mode: Codex Stop hook.' "codex snippet missing"
  assert_not_contains "$out" "Source \`config/x-mode.env\`" "snippet kept the repo-relative x-mode config path"
  pass "renderer includes read-only, afk, and effective x-mode current-state stanzas"
}

test_quiet_mode_stanzas() {
  local home config out scope
  home="$TMP_ROOT/quiet-home"
  config="$TMP_ROOT/quiet-config"
  mkdir -p "$home/state" "$config"
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness codex --afk 1 --afk-mode quiet)
  assert_contains "$out" "- Quiet mode: active" "quiet stanza missing"
  assert_contains "$out" "load /quiet" "quiet stanza did not name the /quiet skill"
  assert_contains "$out" "Ordinary captain chat does NOT exit it" "quiet stanza lost the explicit-only exit rule"
  assert_not_contains "$out" "- Away mode: active" "quiet mode incorrectly rendered as away mode"
  out=$(FM_HOME="$home" "$RENDER" --harness codex --afk 1 --afk-mode quiet --repair-line)
  assert_contains "$out" "Quiet mode owns watcher supervision; load /quiet" "quiet repair line did not name /quiet"

  out=$(FM_HOME="$home" "$RENDER" --harness codex --afk 1)
  assert_contains "$out" "- Away mode: active" "omitting --afk-mode did not default to away (regression)"
  assert_not_contains "$out" "Quiet mode" "omitting --afk-mode leaked quiet-mode text"
  scope="When this session owns supervision and no away daemon is active:"
  assert_contains "${out#*"$scope"}" "or allows this turn to end" "codex re-arm rule missing from the no-away-daemon scope"
  assert_not_contains "${out%%"$scope"*}" "or allows this turn to end" "codex re-arm rule rendered outside the no-away-daemon scope"
  assert_not_contains "$out" "it requires the turn to remain open" "codex no longer requires the turn to stay open"

  out=$(FM_HOME="$home" "$RENDER" --harness codex --afk 1 --afk-mode not-a-real-mode)
  assert_contains "$out" "- Away mode: active" "unrecognized --afk-mode value did not fall back to away"

  out=$(FM_HOME="$home" "$RENDER" --harness codex --afk 0)
  assert_contains "$out" "- Away/quiet mode: inactive" "inactive stanza missing"
  pass "renderer's away/quiet stanzas are mode-aware, default to away, and fall back safely on garbage input"
}

test_repair_lines() {
  local home out
  home="$TMP_ROOT/repair-home"
  mkdir -p "$home/state" "$home/config"
  out=$(FM_HOME="$home" FM_CODEX_WATCH_CHECKPOINT=7 "$RENDER" --harness codex --repair-line)
  assert_contains "$out" "The Stop hook re-arms a persistent watcher or allows this turn to end." "codex repair line did not re-arm or allow the turn"
  assert_contains "$out" "do not start another foreground checkpoint" "codex repair line still asks for another checkpoint"
  assert_not_contains "$out" "bin/fm-watch-checkpoint.sh" "codex repair line still names a checkpoint command"
  assert_not_contains "$out" "keep this turn open" "codex repair line still forbids ending the turn"
  assert_not_contains "$out" "a fresh beacon does not let you end the turn" "codex repair line still treats a fresh beacon as a reason to stay"

  out=$(FM_HOME="$home" "$RENDER" --harness claude --queue-pending 1 --repair-line)
  assert_contains "$out" "After draining queued wakes" "queue-pending prefix missing"
  assert_contains "$out" "watcher supervision needs Stop-owned automatic recovery" "claude pre-verification repair line is not neutral"
  assert_not_contains "$out" "is broken" "claude pre-verification repair line claimed a verified mechanism failure"
  assert_not_contains "$out" "FAILED" "claude pre-verification repair line emitted a verified failure notice"
  assert_not_contains "$out" "manual background" "claude pre-verification repair line directed a manual background arm"
  assert_not_contains "$out" "bin/fm-watch-arm.sh" "claude pre-verification repair line directed an arm command"

  : > "$home/config/x-mode.env"
  out=$(FM_HOME="$home" FM_CODEX_WATCH_CHECKPOINT=7 "$RENDER" --harness codex --x-mode 1 --repair-line)
  assert_contains "$out" "source '$home/config/x-mode.env' first" "x-mode repair line did not source the effective cadence config"
  assert_contains "$out" "The Stop hook re-arms a persistent watcher or allows this turn to end." "x-mode codex repair line lost the re-arm rule"
  out=$(FM_HOME="$ROOT" "$ROOT/bin/fm-supervision-instructions.sh" --harness codex --afk 1 --x-mode 0 --repair-line)
  assert_contains "$out" "Away mode owns watcher supervision" "away codex repair line must name its owner"
  assert_contains "$out" "does not re-arm" "away codex repair line must say the hook does not re-arm"
  assert_contains "$out" "drain the queued wakes and then stop" "away codex repair line must drain the queue and stop"
  assert_not_contains "$out" "The Stop hook re-arms" "away codex repair line must not claim a Stop-hook re-arm"

  out=$(FM_HOME="$home" "$RENDER" --harness opencode --read-only 1 --repair-line)
  assert_contains "$out" "session holding the fleet lock" "read-only repair line missing"

  out=$(FM_HOME="$home" "$RENDER" --harness pi --repair-line)
  assert_contains "$out" "Pi tool fm_watch_arm_pi" "pi repair line does not direct the model to the extension-owned tool"
  assert_not_contains "$out" "extension command /fm-watch-arm-pi" "pi repair line still directs the model to the human slash command"
  out=$(FM_HOME="$home" "$RENDER" --harness omp --repair-line)
  assert_contains "$out" "omp tool fm_watch_arm_omp" "omp repair line does not direct the model to the extension-owned tool"
  assert_contains "$out" ".omp/extensions/fm-primary-turnend-guard.ts" "omp repair line does not name its own turn-end extension"
  assert_not_contains "$out" "fm_watch_arm_pi" "omp repair line must not borrow the Pi tool"
  pass "renderer repair-line mode is harness-aware and honors conditional state"
}

test_omp_restart_guidance_depends_on_home_vs_checkout() {
  local home out
  home="$TMP_ROOT/omp-other-home"
  mkdir -p "$home/state"

  # Home is not the firstmate checkout: relaunch through the launcher.
  out=$(FM_HOME="$home" "$RENDER" --harness omp --repair-line)
  # shellcheck disable=SC2016  # backticks are literal text
  assert_contains "$out" 'relaunch through `fm <project>`' "omp repair line must direct a non-checkout home to the fm launcher"
  assert_contains "$out" "a bare omp or /resume from the firstmate checkout does not register the extensions for this home" "omp repair line omits the bare omp warning"
  assert_not_contains "$out" "restart omp inside this home" "omp repair line still tells a non-checkout home to restart omp inside it"
  out=$(FM_HOME="$home" "$RENDER" --harness omp)
  # shellcheck disable=SC2016  # backticks are literal text
  assert_contains "$out" 'exit omp and relaunch through `fm <project>`, which sets FM_HOME and --cwd' "omp protocol must direct a non-checkout home to the fm launcher"
  assert_contains "$out" "a bare omp or /resume from the firstmate checkout does not register the extensions for this home" "omp protocol omits the bare omp warning"
  assert_not_contains "$out" "restart omp inside this home" "omp protocol still tells a non-checkout home to restart omp inside it"

  # Home is the checkout itself: today's text.
  out=$(FM_HOME="$ROOT" "$RENDER" --harness omp --repair-line)
  assert_contains "$out" "restart omp inside this home" "omp repair line lost today's wording for the checkout home"
  assert_not_contains "$out" "fm <project>" "omp repair line named the launcher for the checkout home"
  out=$(env -u FM_HOME "$RENDER" --harness omp)
  assert_contains "$out" "restart omp inside this home; pass \`-e " "omp protocol lost today's wording for the checkout home"
  assert_contains "$out" "restart omp inside this home if the extensions are not loaded" "omp protocol repair step lost today's wording for the checkout home"
  assert_not_contains "$out" "fm <project>" "omp protocol named the launcher for the checkout home"
  pass "omp restart guidance names the fm launcher only when the home is not the checkout"
}

test_cross_harness_ordinary_continuation_and_repair_matrix() {
  local ordinary out

  out=$("$RENDER" --harness pi)
  assert_contains "$out" "task-level routine outcome that says the worker is still busy" "Pi instructions omitted task-level silent no-change behavior"
  assert_contains "$out" "captain outcomes are never silent" "Pi instructions allowed silent captain outcomes"
  ordinary=$(printf '%s\n' "$out" | grep -F -- '- Ordinary wake:')
  assert_contains "$ordinary" "Pi extension already owns watcher continuity" "pi ordinary-wake line does not leave continuity to the extension"
  assert_not_contains "$ordinary" "fm_watch_arm_pi" "pi ordinary-wake line incorrectly calls the recovery tool"
  out=$("$RENDER" --harness pi --repair-line)
  assert_contains "$out" "fm_watch_arm_pi" "pi recovery line lost the extension-owned repair tool"

  out=$("$RENDER" --harness omp)
  assert_contains "$out" "primary harness: omp" "omp heading missing"
  assert_contains "$out" "Mode: omp (Oh My Pi) extension background wake." "omp snippet missing"
  assert_contains "$out" "the omp extension already owns watcher continuity" "omp ordinary-wake line does not leave continuity to the extension"
  assert_contains "$out" ".omp/extensions/fm-primary-omp-watch.ts" "omp snippet did not substitute its watch extension path"
  assert_not_contains "$out" "__FM_OMP_EXT__" "omp snippet left a placeholder unsubstituted"
  assert_not_contains "$out" "__FM_OMP_TURNEND_EXT__" "omp snippet left the turn-end placeholder unsubstituted"
  assert_not_contains "$out" "project trust" "omp snippet must not carry Pi's trust prerequisite"
  out=$("$RENDER" --harness omp --repair-line)
  assert_contains "$out" "fm_watch_arm_omp" "omp recovery line lost the extension-owned repair tool"

  out=$("$RENDER" --harness opencode)
  ordinary=$(printf '%s\n' "$out" | grep -F -- '- Ordinary wake:')
  assert_contains "$ordinary" "plugin already owns watcher continuity" "opencode ordinary-wake line does not leave continuity to the plugin"
  assert_not_contains "$ordinary" "bin/fm-watch-arm.sh" "opencode ordinary-wake line incorrectly calls the recovery probe"
  out=$("$RENDER" --harness opencode --repair-line)
  assert_contains "$out" "manual recovery probe" "opencode recovery line lost its manual probe"

  out=$("$RENDER" --harness claude)
  ordinary=$(printf '%s\n' "$out" | grep -F -- '- Ordinary wake:')
  assert_contains "$ordinary" "Stop-owned auto-arm" "claude ordinary-wake line does not leave continuity to the Stop hook"
  assert_contains "$ordinary" "bin/fm-claude-stop-autoarm.sh" "claude ordinary-wake line lost the auto-arm script name"
  assert_contains "$ordinary" "do not arm another cycle" "claude ordinary-wake line does not forbid a model re-arm"
  assert_not_contains "$ordinary" "bin/fm-watch-arm.sh" "claude ordinary-wake line incorrectly calls the manual arm"
  out=$("$RENDER" --harness claude --repair-line)
  assert_contains "$out" "watcher supervision needs Stop-owned automatic recovery" "claude recovery line lost its neutral automatic-recovery guidance"
  assert_not_contains "$out" "is broken" "claude recovery line claimed failure before verification"
  assert_not_contains "$out" "bin/fm-watch-arm.sh" "claude recovery line must not create a repeatable manual arm loop"

  out=$("$RENDER" --harness agy)
  assert_contains "$out" "primary harness: agy" "agy heading missing"
  assert_contains "$out" "Mode: Antigravity Stop-hook-owned supervision." "agy mode line missing"
  assert_contains "$out" "bin/fm-turnend-guard-agy.sh" "agy block lost the Stop-hook park script name"
  ordinary=$(printf '%s\n' "$out" | grep -F -- '- Ordinary wake:')
  assert_contains "$ordinary" "bin/fm-turnend-guard-agy.sh" "agy ordinary-wake line lost the Stop-hook park script name"
  assert_not_contains "$ordinary" "bin/fm-watch-arm.sh" "agy ordinary-wake line must not call the manual arm"
  out=$("$RENDER" --harness agy --repair-line)
  assert_contains "$out" "Stop-hook park" "agy recovery line lost its Stop-hook park guidance"

  out=$("$RENDER" --harness grok)
  ordinary=$(printf '%s\n' "$out" | grep -F -- '- Ordinary wake:')
  assert_contains "$ordinary" "re-arm" "grok ordinary-wake line does not tell the model to re-arm"
  assert_contains "$ordinary" "Grok tracked background task" "grok ordinary-wake line lost tracked background ownership"
  assert_contains "$ordinary" "bin/fm-watch-arm.sh" "grok ordinary-wake line lost the background arm command"
  out=$("$RENDER" --harness grok --repair-line)
  assert_contains "$out" "Grok tracked background task" "grok recovery line lost its tracked background repair"
  assert_contains "$out" "bin/fm-watch-arm.sh" "grok recovery line lost the arm command"

  out=$("$RENDER" --harness codex)
  ordinary=$(printf '%s\n' "$out" | grep -F -- '- Ordinary wake:')
  assert_contains "$ordinary" "The Stop hook re-arms a persistent watcher" "codex ordinary-wake line lost the re-arm"
  assert_contains "$ordinary" "Do not start another foreground checkpoint" "codex ordinary-wake line still asks for a checkpoint"
  assert_not_contains "$ordinary" "bin/fm-watch-checkpoint.sh" "codex ordinary-wake line still names a checkpoint command"
  assert_not_contains "$ordinary" "bin/fm-watch-arm.sh" "codex ordinary-wake line incorrectly uses a background arm"
  out=$("$RENDER" --harness codex --repair-line)
  assert_contains "$out" "do not start another foreground checkpoint" "codex recovery line still asks for a checkpoint"
  assert_contains "$out" "The Stop hook re-arms a persistent watcher or allows this turn to end." "codex recovery line lost the re-arm rule"
  assert_not_contains "$out" "bin/fm-watch-checkpoint.sh" "codex recovery line still names a checkpoint command"

  pass "renderer preserves every harness ordinary-continuation and missing-cycle repair path"
}


test_pi_signed_preserves_identity_with_pi_supervision_protocol() {
  local out ordinary
  out=$("$RENDER" --harness pi-signed)
  assert_contains "$out" "primary harness: pi-signed" \
    "pi-signed supervision normalized the visible runtime identity to pi"
  assert_contains "$out" "Mode: Pi extension background wake." \
    "pi-signed did not reuse Pi's authoritative supervision protocol"
  ordinary=$(printf '%s\n' "$out" | grep -F -- '- Ordinary wake:')
  assert_contains "$ordinary" "Pi extension already owns watcher continuity" \
    "pi-signed ordinary-wake semantics diverged from Pi"
  out=$("$RENDER" --harness pi-signed --repair-line)
  assert_contains "$out" "Pi tool fm_watch_arm_pi" \
    "pi-signed repair semantics diverged from Pi"
  pass "pi-signed keeps its identity while sharing Pi's supervision protocol"
}

test_grok_is_background_notify() {
  local out
  out=$("$RENDER" --harness grok)
  assert_contains "$out" "Mode: Grok background-notify supervision." "grok snippet missing background-notify mode"
  assert_contains "$out" "background: true" "grok snippet missing tracked background tool instruction"
  assert_contains "$out" "synthetic_reason: task_completed" "grok snippet missing auto-wake synthetic prompt detail"
  assert_contains "$out" "bin/fm-watch-arm.sh" "grok snippet missing watcher arm"
  assert_contains "$out" "export FM_WATCH_GROK_CONTINUITY=1; exec bin/fm-watch-arm.sh" "grok snippet missing the continuity opt-in"
  assert_not_contains "$out" "__FM_X_MODE_ENV" "renderer leaked an x-mode path placeholder"
  assert_not_contains "$out" "foreground checkpoint" "grok snippet must not be Codex-style foreground checkpoint"
  out=$("$RENDER" --harness grok --repair-line)
  assert_contains "$out" "Grok tracked background task" "grok repair line is not background-notify shaped"
  pass "grok supervision is Claude-shaped background notify with passive Stop-hook backstop"
}

test_grok_command_sources_effective_config() {
  local home config out
  home="$TMP_ROOT/grok-home"
  config="$TMP_ROOT/grok-config"
  mkdir -p "$home/state" "$config"
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$config" "$RENDER" --harness grok --x-mode 1)
  assert_contains "$out" "[ -f '$config/x-mode.env' ] && . '$config/x-mode.env'; export FM_WATCH_GROK_CONTINUITY=1; exec bin/fm-watch-arm.sh" "grok arm command did not use the effective x-mode config path"
  pass "grok rendered command sources the effective x-mode config"
}

test_pi_snippet_uses_effective_extension_path() {
  local home out turnend watch
  home="$TMP_ROOT/pi-home"
  turnend="$ROOT/.pi/extensions/fm-primary-turnend-guard.ts"
  watch="$ROOT/.pi/extensions/fm-primary-pi-watch.ts"
  mkdir -p "$home/state" "$home/config"
  out=$(FM_HOME="$home" "$RENDER" --harness pi)
  assert_contains "$out" "-e $turnend -e $watch" "pi snippet did not render both effective extension launch paths"
  assert_contains "$out" "The turn-end guard extension lives at \`$turnend\`" "pi snippet did not render the turn-end guard extension path"
  assert_contains "$out" "The watcher extension lives at \`$watch\`" "pi snippet did not render the watcher extension path"
  assert_contains "$out" "MAIN must not re-drain, re-run, or acknowledge it" "pi snippet lost merged-event ownership"
  assert_contains "$out" "MAIN applies judgment about whether and how to surface, summarize, reference, or incorporate a merged sailboat outcome" "pi snippet imposed a mechanical sailboat treatment"
  assert_not_contains "$out" "__FM_PI_EXT__" "renderer leaked the Pi extension path placeholder"
  assert_not_contains "$out" "__FM_PI_TURNEND_EXT__" "renderer leaked the Pi turn-end extension path placeholder"
  assert_not_contains "$out" "state/fm-primary-pi-watch.ts" "pi snippet kept the old generated state-relative extension path"
  pass "pi supervision snippet renders the effective extension path"
}

test_context_burn_reply_contract() {
  local home out repair
  home="$TMP_ROOT/burn-home"
  mkdir -p "$home/state"
  out=$(FM_HOME="$home" "$RENDER" --harness claude)
  assert_contains "$out" "Captain-facing turn replies stay short and do not use tables." "short reply rule missing"
  assert_contains "$out" "bin/fm-context-burn.sh report" "report command missing"
  assert_contains "$out" "not a full read into this session." "bounded read rule missing"
  assert_contains "$out" "external footer, never a self-estimate." "footer measurement rule missing"
  assert_contains "$out" "more than about 30 points in 15 minutes." "burn alert rule missing"
  assert_contains "$out" "otherwise from the transcript with the handoff trigger formula" "burn fallback source missing"
  repair=$(FM_HOME="$home" "$RENDER" --harness claude --repair-line)
  assert_not_contains "$repair" "fm-context-burn.sh" "repair line gained the context-burn contract"
  pass "renderer states the short-reply and context-burn contract outside the repair line"
}

test_supervision_host_protocol_on_a_claude_home_unless_off
test_supervision_host_protocol_on_every_arm_owner
test_droid_protocol_is_local_secondmate_reference_only
test_muse_primary_block
test_selected_harness_block_only
test_secondmate_turn_boundary_remains_responsive
test_unknown_fallback
test_conditional_stanzas
test_quiet_mode_stanzas
test_repair_lines
test_omp_restart_guidance_depends_on_home_vs_checkout
test_cross_harness_ordinary_continuation_and_repair_matrix
test_pi_signed_preserves_identity_with_pi_supervision_protocol
test_grok_is_background_notify
test_grok_command_sources_effective_config
test_pi_snippet_uses_effective_extension_path
test_literal_paths_in_rendered_snippets() {
  local name home harness out quoted_config
  for name in normal 'R&D "double" '\''single'\'' home'; do
    home="$TMP_ROOT/$name"
    mkdir -p "$home/config" "$home/state"
    : > "$home/config/supervision-host-off"
    quoted_config="'$(printf '%s' "$home/config/x-mode.env" | sed "s/'/'\\\\''/g")'"
    for harness in pi pi-signed omp codex grok cursor opencode claude; do
      out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$RENDER" --harness "$harness" --x-mode 1)
      assert_not_contains "$out" '__FM_' "$harness: literal path leaked a placeholder"
      case "$harness" in
        pi|pi-signed)
          assert_contains "$out" "$home/.pi/extensions/fm-primary-pi-watch.ts" "Pi watch path changed"
          assert_contains "$out" "$home/.pi/extensions/fm-primary-turnend-guard.ts" "Pi turn-end path changed"
          ;;
        omp)
          assert_contains "$out" "$home/.omp/extensions/fm-primary-omp-watch.ts" "omp watch path changed"
          assert_contains "$out" "$home/.omp/extensions/fm-primary-turnend-guard.ts" "omp turn-end path changed"
          ;;
        grok)
          assert_contains "$out" "[ -f $quoted_config ] && . $quoted_config; export FM_WATCH_GROK_CONTINUITY=1; exec bin/fm-watch-arm.sh" "quoted config path changed"
          ;;
      esac
    done
  done
  pass "snippets preserve literal ampersands, quotes and spaces in paths across primary harnesses"
}

test_literal_paths_in_rendered_snippets

test_context_burn_reply_contract
