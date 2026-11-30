#!/usr/bin/env bash
# Portable Droid control, process identity, and adapter-scoped busy regression.
set -u
unset FM_BUSY_REGEX
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-composer-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-agent-process-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-droid-harness)
mkdir -p "$TMP_ROOT/state"
out=$(FM_TEST_ROOT="$ROOT" FM_TEST_STATE="$TMP_ROOT/state" bash -c '
  . "$FM_TEST_ROOT/bin/fm-busy-lib.sh"
  fm_backend_capture() { printf " ⠸ Thinking...\n"; }
  fm_busy_classify tmux target droid task "$FM_TEST_STATE"
') || fail 'standalone Droid classifier failed'
[ "$out" = 'busy droid-regex' ] || fail "standalone captured Droid spinner classified as $out"
[ "$(fm_control_harnesses | sort | uniq -d)" = '' ] || fail 'control adapter registry contains duplicates'
fm_control_harness_supported droid || fail 'Droid is not a verified control adapter'
fm_control_harness_supports_kind droid ship || fail 'Droid ship capability missing'
fm_control_harness_supports_kind droid scout || fail 'Droid scout capability missing'
fm_control_harness_supports_kind droid secondmate || fail 'Droid secondmate capability missing'
[ "$(fm_control_interrupt_key droid)" = Escape ] || fail 'Droid interrupt key drifted'
[ "$(fm_control_interrupt_repeat droid)" = 1 ] || fail 'Droid interrupt repeat drifted'
[ "$(fm_control_exit_command droid)" = /quit ] || fail 'Droid exit command drifted'
[ "$(fm_control_harness_wiring_paths droid /unused "$TMP_ROOT/state" task)" = "$(printf '%s\n' "$TMP_ROOT/state/task.droid-settings.json" "$TMP_ROOT/state/task.meta.droid-model.*")" ] ||
  fail 'Droid settings not owned by control cleanup'
pass 'Droid control supports crews, scouts, and secondmates and retires task settings and accounting'
[ "$(fm_agent_process_classify_name /usr/local/bin/droid)" = agent ] || fail 'Droid process identity missing'
[ "$(fm_agent_process_classify_name /usr/local/bin/android)" = other ] || fail 'Droid substring match claims an unrelated process'
pass 'Droid process identity is anchored to the executable name'
[ "$(fm_busy_sources_for_harness droid)" = 'droid-hook fm-spawn fm-interrupt fm-recovery' ] ||
  fail 'Droid busy sources must trust droid-hook and lifecycle writers'
[ "$(FM_SUPERVISION_ACTOR=branch FM_SUPERVISION_PRIMARY_HARNESS=droid bash "$ROOT/bin/fm-harness.sh")" = droid ] ||
  fail 'supervision_primary_pin rejected droid'
[ -n "$(fm_control_interrupt_hazard_signal droid)" ] || fail 'Droid rewind-picker hazard signal missing'
[ "$(fm_busy_classify cmux target droid task "$TMP_ROOT/state" 'Executing... (Press ESC to stop)')" = 'busy droid-regex' ] ||
  fail 'Droid busy footer lost through cmux classification'
[ "$(fm_busy_classify cmux target droid task "$TMP_ROOT/state" ' ⠸ Compacting...')" = 'busy droid-regex' ] ||
  fail 'Droid Compacting spinner did not classify busy'
[ "$(fm_busy_classify cmux target droid task "$TMP_ROOT/state" 'idle composer')" = 'idle droid-regex' ] ||
  fail 'Droid idle footer did not settle'
[ "$(fm_busy_classify tmux target claude task "$TMP_ROOT/state" 'Press ESC to stop')" = 'unknown missing' ] ||
  fail 'Droid rendered fallback leaked into Claude'
if printf '%s' 'Press ESC to stop' | fm_busy_lines_match claude; then fail 'Droid delivery signature leaked into Claude'; fi
if printf '%s' 'Press ESC to stop' | fm_busy_lines_match; then fail 'Droid delivery signature leaked into the shared fallback'; fi
printf '%s' 'Press ESC to stop' | fm_busy_lines_match droid || fail 'Droid scoped delivery signature disappeared'
spinner=' ⠸ Thinking...'
[ "$(fm_busy_classify cmux target droid task "$TMP_ROOT/state" "$spinner")" = 'busy droid-regex' ] ||
  fail 'Droid working spinner alone did not classify busy'
printf '%s' "$spinner" | fm_busy_lines_match droid || fail 'Droid delivery lost the spinner-only signal'
printf '%s' "$spinner" | LC_ALL=C fm_busy_lines_match droid || fail 'Droid spinner depends on a UTF-8 locale'
if printf '%s' "$spinner" | fm_busy_lines_match claude; then fail 'Droid spinner leaked into Claude'; fi
[ "$(fm_busy_classify tmux target claude task "$TMP_ROOT/state" "$spinner")" = 'unknown missing' ] ||
  fail 'Droid spinner fallback leaked into Claude state'
pass 'Droid independent busy signals and idle are adapter-scoped, including cmux'
fm_backend_capture() { return 1; }
[ "$(fm_busy_classify tmux target droid task "$TMP_ROOT/state")" = 'unknown capture-failed' ] ||
  fail 'Droid capture failure was promoted to idle'
[ "$(fm_busy_classify tmux target droidish task "$TMP_ROOT/state" 'Press ESC to stop')" = 'unknown missing' ] ||
  fail 'Droid busy fallback claimed an unverified prefix'
pass 'Droid capture failure remains unknown and unverified prefixes are refused'

# The live Droid footer sits directly below the box; a shell or arbitrary
# activity below the same box must still refuse delivery.
caps=$'styled=0\ncursor=0\nidentity=0'
screen=$'╭──────────╮\n│ >        │\n╰──────────╯\n[⏱ 17s, context: <1%] TMUX ⧉\nworkspace main'
[ "$(fm_composer_classify_screen "$caps" "$screen")" = empty ] || fail 'Droid timer made an empty box stale'
[ "$(LC_ALL=C fm_composer_classify_screen "$caps" "$screen")" = empty ] || fail 'Droid timer classification depends on UTF-8 locale'
[ "$(fm_composer_classify_screen "$caps" "$screen"$'\n$ typed command')" = unknown ] || fail 'Droid timer hid a newer shell composer'
screen=$'╭──────────╮\n│ >        │\n╰──────────╯\nunclaimed activity'
[ "$(fm_composer_classify_screen "$caps" "$screen")" = unknown ] || fail 'arbitrary activity was accepted as a Droid footer'
pass 'Droid elapsed-time footer preserves box delivery without hiding shell or activity'

# Droid 0.237.0 leaves the terminal cursor below its composer after Stop.
# Render that placement with a real named process in a private tmux server.
test_droid_parked_cursor() {
  command -v tmux >/dev/null 2>&1 || {
    echo 'skip: tmux not found for Droid composer regression'
    exit 0
  }
  real_tmux=$(command -v tmux)
  socket="fm-droid-composer-$$"
  lab="$TMP_ROOT/composer"
  mkdir -p "$lab/bin" "$lab/shim"
  trap '"$real_tmux" -L "$socket" kill-server >/dev/null 2>&1 || true' EXIT
  for name in droid android claude; do cp "$(command -v bash)" "$lab/bin/$name"; done
  cat >"$lab/shim/tmux" <<SH
#!/usr/bin/env bash
if [ "\${FM_DROID_MASK_COMMAND:-0}" = 1 ]; then
  case "\$*" in *'#{pane_current_command}') printf 'fish\\n'; exit 0 ;; esac
fi
exec "$real_tmux" -L "$socket" "\$@"
SH
  chmod +x "$lab/shim/tmux"
  . "$ROOT/bin/fm-tmux-lib.sh"
  idle=$'╭──────────╮\n│ >        │\n╰──────────╯\n[⏱ 17s, context: <1%] TMUX ⧉\nworkspace main'
  for name in droid android claude; do
    printf '%s\n' "$idle" >"$lab/screen"
    # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
    "$real_tmux" -L "$socket" new-session -d -s "$name" -x 40 -y 10 \
      "$lab/bin/$name" -c 'cat "$1"; printf "\033[8;1H"; while IFS= read -r line; do :; done' _ "$lab/screen" ||
      fail 'cannot start private composer pane'
    for _ in $(seq 1 100); do
      current=$("$real_tmux" -L "$socket" display-message -p -t "$name" '#{pane_current_command}')
      cy=$("$real_tmux" -L "$socket" display-message -p -t "$name" '#{cursor_y}')
      [ "$current" != "$name" ] || [ "$cy" != 7 ] || break
      sleep 0.1
    done
    [ "$current" = "$name" ] && [ "$cy" = 7 ] || fail "fixture did not park $name below the box (command=$current cursor=$cy)"
    want=unknown
    [ "$name" != droid ] || want=empty
    verdict=$(PATH="$lab/shim:$PATH" fm_tmux_composer_state "$name")
    [ "$verdict" = "$want" ] || fail "$name parked composer classified $verdict, expected $want"
    # Blind tmux's name while leaving the real tty and processes intact, as
    # Fish-backed launches can report the shell instead of its Droid child.
    tty=$("$real_tmux" -L "$socket" display-message -p -t "$name" '#{pane_tty}')
    foreground=$(LC_ALL=C ps -t "${tty#/dev/}" -o pgid=,tpgid=,comm= | while read -r pgid tpgid comm; do
      [ "$pgid" != "$tpgid" ] || printf '%s\n' "${comm##*/}"
    done)
    printf '%s\n' "$foreground" | grep -qx "$name" || fail "$name fixture lacks exact foreground kernel identity"
    current=$(PATH="$lab/shim:$PATH" FM_DROID_MASK_COMMAND=1 tmux display-message -p -t "$name" '#{pane_current_command}')
    [ "$current" = fish ] || fail 'tmux command signal was not blinded'
    verdict=$(PATH="$lab/shim:$PATH" FM_DROID_MASK_COMMAND=1 fm_tmux_composer_state "$name")
    [ "$verdict" = "$want" ] || fail "$name with Fish command classified $verdict, expected $want"
    "$real_tmux" -L "$socket" kill-session -t "$name"
  done
  # Preserve user text and refuse a newer shell composer despite Droid identity.
  for variant in typed shell activity; do
    case "$variant" in
      typed)
        screen=${idle/│ >        │/│ > draft  │}
        want=pending
        ;;
      shell)
        screen="$idle"$'\n$ typed command'
        want=unknown
        ;;
      activity)
        screen=$'╭──────────╮\n│ >        │\n╰──────────╯\nunclaimed activity'
        want=unknown
        ;;
    esac
    printf '%s\n' "$screen" >"$lab/screen"
    # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
    "$real_tmux" -L "$socket" new-session -d -s droid -x 40 -y 10 \
      "$lab/bin/droid" -c 'cat "$1"; printf "\033[8;1H"; while IFS= read -r line; do :; done' _ "$lab/screen" ||
      fail 'cannot start private refusal pane'
    for _ in $(seq 1 100); do
      current=$("$real_tmux" -L "$socket" display-message -p -t droid '#{pane_current_command}')
      [ "$current" != droid ] || break
      sleep 0.1
    done
    [ "$current" = droid ] || fail 'refusal fixture lacks live Droid identity'
    verdict=$(PATH="$lab/shim:$PATH" FM_DROID_MASK_COMMAND=1 fm_tmux_composer_state droid)
    [ "$verdict" = "$want" ] || fail "$variant Droid composer classified $verdict, expected $want"
    "$real_tmux" -L "$socket" kill-session -t droid
  done
  # A background Droid must not authorize input to the foreground shell,
  # even when the old rendered composer remains on screen.
  printf '%s\n' "$idle" >"$lab/screen"
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  "$real_tmux" -L "$socket" new-session -d -s background -x 40 -y 10 \
    bash --noprofile --norc -m -c '"$1" -c "while :; do sleep 1; done" & cat "$2"; printf "\033[8;1H"; while IFS= read -r line; do :; done' _ "$lab/bin/droid" "$lab/screen" ||
    fail 'cannot start background Droid fixture'
  for _ in $(seq 1 100); do
    cy=$("$real_tmux" -L "$socket" display-message -p -t background '#{cursor_y}')
    [ "$cy" != 7 ] || break
    sleep 0.1
  done
  [ "$cy" = 7 ] || fail 'background fixture did not park its cursor below the box'
  pane=$(PATH="$lab/shim:$PATH" fm_tmux_composer_capture background)
  [ "$(fm_composer_classify_screen "$(fm_tmux_composer_caps)" "$pane" '')" = empty ] ||
    fail 'background fixture lacks a structurally empty stale composer'
  tty=$("$real_tmux" -L "$socket" display-message -p -t background '#{pane_tty}')
  background=$(LC_ALL=C ps -t "${tty#/dev/}" -o pgid=,tpgid=,comm= | while read -r pgid tpgid comm; do
    [ "${comm##*/}" != droid ] || [ "$pgid" = "$tpgid" ] || printf 'background\n'
  done)
  [ "$background" = background ] || fail 'fixture did not isolate Droid in a background process group'
  verdict=$(PATH="$lab/shim:$PATH" FM_DROID_MASK_COMMAND=1 fm_tmux_composer_state background)
  [ "$verdict" = unknown ] || fail "background Droid authorized stale composer as $verdict"

  # Mid-turn fm-send submit core must observe Droid's busy state through
  # fm_tmux_submit_busy_harness and confirm queued-Enter delivery when text stays pending.
  busy_queued=$' ⠸ Invoking tools...  (Press ESC to stop)\n╭──────────╮\n│ > steer  │\n╰──────────╯\n[⏱ 4s, context: <1%] TMUX ⧉'
  printf '%s\n' "$busy_queued" >"$lab/screen"
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  "$real_tmux" -L "$socket" new-session -d -s midturn -x 45 -y 10 \
    "$lab/bin/droid" -c 'cat "$1"; printf "\033[6;1H"; while IFS= read -r line; do :; done' _ "$lab/screen" ||
    fail 'cannot start mid-turn Droid submit pane'
  for _ in $(seq 1 100); do
    current=$("$real_tmux" -L "$socket" display-message -p -t midturn '#{pane_current_command}')
    [ "$current" != droid ] || break
    sleep 0.1
  done
  [ "$(PATH="$lab/shim:$PATH" fm_tmux_submit_busy_harness midturn)" = droid ] ||
    fail 'fm_tmux_submit_busy_harness did not map a foreground Droid pane'
  submit_verdict=$(PATH="$lab/shim:$PATH" fm_tmux_submit_core midturn steer 1 0.05 0.05)
  [ "$submit_verdict" = empty ] ||
    fail "mid-turn Droid queued-Enter submit returned '$submit_verdict', expected empty"
  "$real_tmux" -L "$socket" kill-session -t midturn
  pass 'Droid parked cursor and mid-turn submit use foreground process identity without relaxing guards'
}
(test_droid_parked_cursor) || exit 1

# Verify fm-droid-model.sh retries past short metadata lock contention and
# fm-control interrupt dismisses Droid's Rewind picker while invalidating droid-hook.
model_meta="$TMP_ROOT/state/lockrace.meta"
printf 'harness=droid\nspawn_gen=s1\neffective_model=unknown-at-spawn\n' >"$model_meta"
printf '{"model":"gpt-5.4"}\n' >"$TMP_ROOT/state/session.settings.json"
(
  . "$ROOT/bin/fm-wake-lib.sh"
  lock=$(fm_meta_lock_path "$model_meta")
  fm_lock_try_acquire "$lock" || exit 1
  sleep 0.12
  fm_lock_release "$lock"
) &
# shellcheck disable=SC2031 # Background job is in this shell, not the isolated tmux subshell above.
holder=$!
sleep 0.02
printf '{"transcript_path":"%s"}\n' "$TMP_ROOT/state/session.jsonl" |
  bash "$ROOT/bin/fm-droid-model.sh" observe "$model_meta" s1 || fail 'fm-droid-model observe failed under contention'
wait "$holder" || fail 'transient metadata lock holder failed'
[ "$(sed -n 's/^effective_model=//p' "$model_meta")" = gpt-5.4 ] ||
  fail 'fm-droid-model lost effective_model update under transient lock contention'
pass 'Droid runtime model observation retries past short metadata lock contention'

afk_home="$TMP_ROOT/afk-herdr"
mkdir -p "$afk_home/state" "$afk_home/config" "$afk_home/data"
FM_HOME="$afk_home" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null || fail 'could not enter afk posture'
if afk_out=$(FM_HOME="$afk_home" FM_SUPERVISION_ACTOR=branch FM_SUPERVISION_PRIMARY_HARNESS=droid \
  FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET=lab:pane1 \
  bash "$ROOT/bin/fm-afk-launch.sh" start 2>&1); then
  fail 'fm-afk-launch allowed unverified Herdr away-daemon launch for Droid primary'
fi
assert_contains "$afk_out" 'not yet live-verified' 'Herdr Droid away-daemon refusal omitted reason'
pass 'Herdr away-daemon launch fails closed for a Droid primary until live-verified'

# The native entries refuse the same combination: start-native, and the
# fm-afk-start.sh run a Droid primary's tracked background tool would make.
# FM_AFK_STATE_PREPARED=1 with no state/.afk keeps a regression from exec'ing
# the real daemon: it would fail on the missing state with a different reason.
native_home="$TMP_ROOT/afk-herdr-native"
mkdir -p "$native_home/state" "$native_home/config" "$native_home/data"
FM_HOME="$native_home" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null || fail 'could not enter afk posture for native entry'
if afk_out=$(FM_HOME="$native_home" FM_SUPERVISION_ACTOR=branch FM_SUPERVISION_PRIMARY_HARNESS=droid \
  FM_SUPERVISOR_BACKEND=herdr bash "$ROOT/bin/fm-afk-launch.sh" start-native 2>&1); then
  fail 'fm-afk-launch start-native allowed unverified Herdr away delivery for Droid primary'
fi
assert_contains "$afk_out" 'not yet live-verified' 'Herdr Droid start-native refusal omitted reason'
[ ! -e "$native_home/state/.afk" ] && [ ! -e "$native_home/state/.afk-daemon-terminal" ] ||
  fail 'refused Herdr Droid start-native still prepared daemon state'
if afk_out=$(FM_HOME="$native_home" FM_SUPERVISION_ACTOR=branch FM_SUPERVISION_PRIMARY_HARNESS=droid \
  FM_SUPERVISOR_BACKEND=herdr FM_AFK_STATE_PREPARED=1 bash "$ROOT/bin/fm-afk-start.sh" 2>&1); then
  fail 'fm-afk-start allowed unverified Herdr away delivery for Droid primary'
fi
assert_contains "$afk_out" 'not yet live-verified' 'Herdr Droid fm-afk-start refusal omitted reason'
pass 'Herdr away delivery fails closed for a Droid primary on the native entries too'

fm_git_worktree "$TMP_ROOT/project" "$TMP_ROOT/task" droid-trust
mkdir -p "$TMP_ROOT/user/.factory"
store="$TMP_ROOT/user/.factory/settings.json"
printf '%s\n' '{"otherSetting":"preserve","trustedFolders":{"/already-trusted":{"trustedAt":"existing"}}}' >"$store"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null || fail 'linked Droid worktree trust registration failed'
physical=$(cd "$TMP_ROOT/task" && pwd -P)
jq -e --arg path "$physical" '.otherSetting == "preserve" and .trustedFolders["/already-trusted"].trustedAt == "existing" and (.trustedFolders[$path].trustedAt | type == "string") and (.trustedFolders | length == 2)' "$store" >/dev/null ||
  fail 'Droid registration lost settings or trusted more than the exact worktree'
before=$(cat "$store")
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null || fail 'repeated Droid registration failed'
[ "$(cat "$store")" = "$before" ] || fail 'repeated Droid trust registration changed the store'
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" "$TMP_ROOT/project" "$TMP_ROOT/project" >/dev/null 2>&1; then fail 'Droid trusted the primary checkout'; fi
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" "$TMP_ROOT" "$TMP_ROOT/project" >/dev/null 2>&1; then fail 'Droid trusted a parent directory'; fi
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" "$TMP_ROOT/user" "$TMP_ROOT/project" >/dev/null 2>&1; then fail 'Droid trusted the home directory'; fi
[ "$(cat "$store")" = "$before" ] || fail 'scope refusal changed Droid settings'
jq -n --arg path "$physical" '{trustedFolders:{($path):false}}' >"$store"
before=$(cat "$store")
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null 2>&1; then fail 'Droid accepted an invalid existing task trust entry'; fi
[ "$(cat "$store")" = "$before" ] || fail 'Droid replaced an invalid existing trust entry'
printf '%s\n' '{"trustedFolders":[]}' >"$store"
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null 2>&1; then fail 'Droid accepted a malformed trust registry'; fi
[ "$(cat "$store")" = '{"trustedFolders":[]}' ] || fail 'Droid replaced malformed user settings'
printf '%s\n' 'secret-registry-value-not-json' >"$store"
before=$(cat "$store")
if out=$(HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" "$TMP_ROOT/task" "$TMP_ROOT/project" 2>&1); then
  fail 'Droid accepted invalid settings JSON'
fi
assert_not_contains "$out" 'secret-reg' 'invalid settings error exposed settings contents'
[ "$(cat "$store")" = "$before" ] || fail 'Droid replaced invalid settings JSON'
pass 'Droid trust is exact-worktree scoped, idempotent, and preserves user settings'

# Cleanup is idempotent and preserves settings outside the task's exact paths.
printf '%s\n' '{"otherSetting":"preserve","trustedFolders":{"/already-trusted":{"trustedAt":"existing"}}}' >"$store"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --receipt "$TMP_ROOT/state/cleanup.droid-trust" "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null || fail 'cleanup setup failed'
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --retire "$TMP_ROOT/state/cleanup.droid-trust" "$TMP_ROOT/state" cleanup >/dev/null || fail 'Droid trust cleanup failed'
jq -e --arg path "$physical" '.otherSetting == "preserve" and .trustedFolders["/already-trusted"].trustedAt == "existing" and (.trustedFolders | has($path) | not) and (.trustedFolders | length == 1)' "$store" >/dev/null || fail 'cleanup changed unrelated settings or retained task trust'
before=$(cat "$store")
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --retire "$TMP_ROOT/state/cleanup.droid-trust" "$TMP_ROOT/state" cleanup >/dev/null || fail 'repeated trust cleanup failed'
[ "$(cat "$store")" = "$before" ] || fail 'repeated trust cleanup changed settings'
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --remove "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null 2>&1; then fail 'unsupported unowned removal succeeded'; fi
[ "$(cat "$store")" = "$before" ] || fail 'scope refusal changed trust during cleanup'
pass 'Droid trust cleanup removes only task paths and is idempotent'

# Seeded secondmate homes are independent repositories, not crew worktrees.
secondmate="$TMP_ROOT/secondmate"
git init -q "$secondmate"
mkdir -p "$secondmate/bin" "$secondmate/data" "$secondmate/config" "$secondmate/projects"
printf '# fixture\n' >"$secondmate/AGENTS.md"
before=$(cat "$store")
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --secondmate-home "$secondmate" mate >/dev/null 2>&1; then fail 'Droid trusted an unmarked secondmate home'; fi
printf 'other-mate\n' >"$secondmate/.fm-secondmate-home"
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --secondmate-home "$secondmate" mate >/dev/null 2>&1; then fail 'Droid trusted a mismatched secondmate marker'; fi
printf 'mate\n' >"$secondmate/.fm-secondmate-home"
ln -s "$TMP_ROOT/user" "$secondmate/state"
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --secondmate-home "$secondmate" mate >/dev/null 2>&1; then fail 'Droid trusted an escaping secondmate directory'; fi
rm "$secondmate/state"
ln -s missing "$secondmate/state"
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --secondmate-home "$secondmate" mate >/dev/null 2>&1; then fail 'Droid trusted a broken secondmate directory'; fi
rm "$secondmate/state"
mkdir "$secondmate/state"
mv "$secondmate/.fm-secondmate-home" "$secondmate/marker"
ln -s marker "$secondmate/.fm-secondmate-home"
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --secondmate-home "$secondmate" mate >/dev/null 2>&1; then fail 'Droid trusted a symlinked secondmate marker'; fi
rm "$secondmate/.fm-secondmate-home"
mv "$secondmate/marker" "$secondmate/.fm-secondmate-home"
[ "$(cat "$store")" = "$before" ] || fail 'rejected secondmate scope changed settings'
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --receipt "$TMP_ROOT/state/mate.droid-trust" --secondmate-home "$secondmate" mate >/dev/null || fail 'Droid refused a valid seeded secondmate home'
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --retire "$TMP_ROOT/state/mate.droid-trust" "$TMP_ROOT/state" mate >/dev/null || fail 'Droid secondmate trust retirement failed'
[ "$(cat "$store")" = "$before" ] || fail 'secondmate retirement changed unrelated settings or retained trust'
secondmate_real=$(cd "$secondmate" && pwd -P)
jq --arg path "$secondmate_real" '.trustedFolders[$path] = {trustedAt:"user-grant"}' "$store" >"$store.new"
mv "$store.new" "$store"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --receipt "$TMP_ROOT/state/mate.droid-trust" --secondmate-home "$secondmate" mate >/dev/null || fail 'existing secondmate grant registration failed'
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --retire "$TMP_ROOT/state/mate.droid-trust" "$TMP_ROOT/state" mate >/dev/null || fail 'existing secondmate grant retirement failed'
jq -e --arg path "$secondmate_real" '.trustedFolders[$path].trustedAt == "user-grant"' "$store" >/dev/null || fail 'retirement removed a pre-existing grant'
jq --arg path "$secondmate_real" 'del(.trustedFolders[$path])' "$store" >"$store.new"
mv "$store.new" "$store"
pass 'Droid trusts only the exact safely seeded secondmate home and retires its receipt'

# Primary identity requires the exact executable, never an incidental path.
fm_harness_process_matches droid droid || fail 'Droid primary-session identity missing'
[ "$(fm_harness_path_name /opt/droid/droid)" = droid ] || fail 'Droid executable path is unrecognized'
if fm_harness_process_matches android android; then fail 'unrelated process acquired Droid primary identity'; fi
if fm_harness_path_name /opt/droid/unrelated; then fail 'incidental directory acquired Droid primary identity'; fi
pass 'Droid primary identity is exact and excludes unrelated executables and directories'

receipt="$TMP_ROOT/state/task.droid-trust"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --receipt "$receipt" "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null || fail 'receipt registration failed'
jq -e --arg path "$physical" '.schema == "fm-droid-trust.v1" and .paths == [$path] and (.acquired | has($path))' "$receipt" >/dev/null || fail 'receipt did not record acquired exact path'
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --rollback "$receipt" >/dev/null || fail 'acquired trust rollback failed'
[ ! -e "$receipt" ] || fail 'rollback retained receipt'
jq -e --arg path "$physical" '.trustedFolders | has($path) | not' "$store" >/dev/null || fail 'rollback retained acquired trust'
# A grant predating this spawn must survive its failure.
jq --arg path "$physical" '.trustedFolders[$path] = {trustedAt:"pre-existing"}' "$store" >"$store.new"
mv "$store.new" "$store"
before=$(cat "$store")
if HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --remove "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null 2>&1; then fail 'unsupported removal accepted a pre-existing grant'; fi
[ "$(cat "$store")" = "$before" ] || fail 'unsupported removal changed a pre-existing grant'
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --receipt "$receipt" "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null || fail 'existing grant receipt failed'
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --rollback "$receipt" >/dev/null || fail 'existing grant rollback failed'
[ "$(cat "$store")" = "$before" ] || fail 'rollback removed pre-existing trust'
# Preserve a grant another writer changed after acquisition.
jq --arg path "$physical" 'del(.trustedFolders[$path])' "$store" >"$store.new"
mv "$store.new" "$store"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --receipt "$receipt" "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null || fail 'changed grant receipt failed'
jq --arg path "$physical" '.trustedFolders[$path].trustedAt = "changed-by-user"' "$store" >"$store.new"
mv "$store.new" "$store"
before=$(cat "$store")
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --rollback "$receipt" >/dev/null || fail 'changed grant rollback failed'
[ "$(cat "$store")" = "$before" ] || fail 'rollback removed a grant changed by another writer'
pass 'Droid receipts roll back only unchanged newly acquired grants'

jq --arg path "$physical" 'del(.trustedFolders[$path])' "$store" >"$store.new"
mv "$store.new" "$store"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --receipt "$receipt" "$TMP_ROOT/task" "$TMP_ROOT/project" >/dev/null || fail 'retirement receipt failed'
jq --arg path "$physical" '.trustedFolders[$path].trustedAt = "changed-by-user"' "$store" >"$store.new"
mv "$store.new" "$store"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --retire "$receipt" "$TMP_ROOT/state" task >/dev/null || fail 'changed grant retirement failed'
jq -e --arg path "$physical" '.trustedFolders[$path].trustedAt == "changed-by-user"' "$store" >/dev/null || fail 'retirement removed a changed grant'

# The successor can use a physical spelling and any harness. Its receipt must
# survive retirement of the original metadata and disappearance of the copy.
ln -s "$TMP_ROOT/task" "$TMP_ROOT/task-alias"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --receipt "$receipt" "$TMP_ROOT/task-alias" "$TMP_ROOT/project" >/dev/null || fail 'logical alias registration failed'
printf 'worktree=%s\nharness=claude\n' "$physical" >"$TMP_ROOT/state/successor.meta"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --retire "$receipt" "$TMP_ROOT/state" task >/dev/null || fail 'trust transfer failed'
[ ! -e "$receipt" ] && [ -f "$TMP_ROOT/state/successor.droid-trust" ] || fail 'cleanup ownership was lost during transfer'
jq -e --arg physical "$physical" --arg logical "$TMP_ROOT/task-alias" '.trustedFolders | has($physical) and has($logical)' "$store" >/dev/null || fail 'live successor lost trust'
git -C "$TMP_ROOT/project" worktree remove --force "$TMP_ROOT/task"
HOME="$TMP_ROOT/user" "$ROOT/bin/fm-droid-trust.sh" --retire "$TMP_ROOT/state/successor.droid-trust" "$TMP_ROOT/state" successor >/dev/null || fail 'vanished worktree trust retirement failed'
jq -e --arg path "$physical" '.otherSetting == "preserve" and .trustedFolders == {"/already-trusted":{"trustedAt":"existing"}, ($path):{"trustedAt":"changed-by-user"}}' "$store" >/dev/null || fail 'final retirement changed the user grant or retained the acquired alias'
[ ! -e "$TMP_ROOT/state/successor.droid-trust" ] || fail 'final retirement retained receipt'
jq --arg path "$physical" 'del(.trustedFolders[$path])' "$store" >"$store.new"
mv "$store.new" "$store"
pass 'Droid cleanup transfers to a non-Droid successor and retires aliases after worktree removal'

# Concurrent helpers reached through different symlinks share the resolved
# store lock. Repeated registrations and removals must never lose each other.
mkdir -p "$TMP_ROOT/alias-user/.factory"
ln -s "$store" "$TMP_ROOT/alias-user/.factory/settings.json"
for i in 1 2 3 4; do
  git -C "$TMP_ROOT/project" worktree add -q "$TMP_ROOT/concurrent-$i" -b "concurrent-$i"
done
for _ in 1 2 3; do
  pids=()
  for i in 1 2 3 4; do
    user="$TMP_ROOT/user"
    [ "$((i % 2))" -eq 0 ] || user="$TMP_ROOT/alias-user"
    HOME="$user" "$ROOT/bin/fm-droid-trust.sh" --receipt "$TMP_ROOT/state/concurrent-$i.droid-trust" "$TMP_ROOT/concurrent-$i" "$TMP_ROOT/project" >/dev/null &
    # shellcheck disable=SC2031
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || fail 'concurrent registration failed'; done
  jq -e '.trustedFolders | length == 5' "$store" >/dev/null || fail 'concurrent registration lost trust'
  pids=()
  for i in 1 2 3 4; do
    user="$TMP_ROOT/user"
    [ "$((i % 2))" -eq 0 ] || user="$TMP_ROOT/alias-user"
    HOME="$user" "$ROOT/bin/fm-droid-trust.sh" --rollback "$TMP_ROOT/state/concurrent-$i.droid-trust" >/dev/null &
    # shellcheck disable=SC2031
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || fail 'concurrent removal failed'; done
  jq -e '.trustedFolders == {"/already-trusted":{"trustedAt":"existing"}}' "$store" >/dev/null || fail 'concurrent removal restored retired trust'
done
[ -L "$TMP_ROOT/alias-user/.factory/settings.json" ] || fail 'atomic write replaced the settings symlink'
pass 'Droid concurrent settings transactions serialize across symlinked stores'
