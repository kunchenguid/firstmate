#!/usr/bin/env bash
# Portable Vibe 3.2.4 worker identity, lifecycle, composer, Rex/Herdr, and journal regressions.
set -eu
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$ROOT/bin/fm-composer-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$ROOT/bin/fm-agent-process-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-vibe-harness)
HARNESS="$ROOT/bin/fm-harness.sh"
mkdir -p "$TMP_ROOT/names"
ln -s /bin/bash "$TMP_ROOT/names/vibe-rs"
ln -s /bin/bash "$TMP_ROOT/names/vibe-rs-helper"
# shellcheck disable=SC2016
out=$(CLAUDECODE=1 "$TMP_ROOT/names/vibe-rs" -c '"$1"; :' _ "$HARNESS")
[ "$out" = vibe ] || fail "native Vibe ancestry lost to foreign marker: $out"
# shellcheck disable=SC2016
out=$("$TMP_ROOT/names/vibe-rs-helper" -c '"$1" ancestry "$$"; :' _ "$HARNESS")
[ "$out" != 'comm vibe' ] || fail 'helper name claimed Vibe identity'
[ "$(fm_agent_process_classify_name /usr/bin/vibe-rs)" = agent ] || fail 'Vibe liveness lost'
[ "$(fm_agent_process_classify_name vibe-rs-helper)" = other ] || fail 'helper claimed as agent'
pass 'anchored Vibe identity and liveness'

[ "$(fm_control_interrupt_key vibe)" = Escape ] || fail 'wrong interrupt key'
[ "$(fm_control_interrupt_repeat vibe)" = 1 ] || fail 'wrong interrupt repeat'
[ -z "$(fm_control_interrupt_clear_key vibe)" ] || fail 'interrupt must preserve drafts'
[ "$(fm_control_exit_command vibe)" = /exit ] || fail 'wrong exit command'
fm_control_harness_supports_kind vibe ship || fail 'ship refused'
fm_control_harness_supports_kind vibe scout || fail 'scout refused'
! fm_control_harness_supports_kind vibe secondmate || fail 'secondmate accepted'
pass 'worker-only Vibe lifecycle'

rule=$(printf '─%.0s' $(seq 1 80))
screen_302() {
  printf '%s\n' "$rule accept edits · auto-approve ─" "> $1" '' '' "$rule" '/project [PID 123] 15k/800k tokens (2%)'
}
screen_324() {
  local prefix='← sessions · '
  [ -z "$1" ] || prefix=''
  printf '%s\n' "$rule Mistral 5 Flash (Preview)[low] · auto approve ─" "> $1" "$rule" "${prefix}/project   ctx ▏      11.5k/400k"
}
caps=$'styled=1\ncursor=0\nidentity=1\nvibe=ask'
for fn in screen_302 screen_324; do
  [ "$(fm_composer_classify_screen "$caps" "$($fn '')")" = need-identity ] || fail "$fn: Vibe shape did not require identity"
  [ "$(fm_composer_classify_screen "$caps" "$($fn '')" '' $'vibe\tidle')" = empty ] || fail "$fn: Vibe ruled empty composer lost"
  [ "$(fm_composer_classify_screen "$caps" "$($fn 'unsent draft')" '' $'vibe\tidle')" = pending ] || fail "$fn: Vibe draft not preserved"
  [ "$(fm_composer_classify_screen $'vibe=1' "$($fn '')")" = empty ] || fail "$fn: proven Vibe capability lost"
  ordinary=$(fm_composer_classify_screen $'styled=1\ncursor=0\nidentity=0' "$($fn '')")
  [ "$ordinary" != empty ] || fail "$fn: unproven Vibe lookalike authorized injection"
  for identity in $'claude\tidle' $'pi\tidle' probe-absent; do
    [ "$(fm_composer_classify_screen "$caps" "$($fn '')" '' "$identity")" = "$ordinary" ] || fail "$fn: non-Vibe identity did not fall through"
  done
  [ "$(fm_vibe_screen_state "$(printf '⠋ Generating… (2s Esc/Ctrl+C to interrupt)\n'; $fn '')")" = busy ] || fail "$fn: delivery busy shape lost"
  [ "$(fm_vibe_screen_state "$($fn '')")" = idle ] || fail "$fn: idle shape lost"
done
# Trailing blank padding rows below the footer stay valid; extra text does not.
padded_324=$(printf '%s\n\n\n' "$(screen_324 '')")
[ "$(fm_vibe_composer_state "$padded_324")" = empty ] || fail 'padded Vibe 3.2.4 viewport lost empty verdict'
# Vibe 3.2.4 bottom rule with right-aligned Ctrl+X navigate hint also classifies empty/pending.
hint_bottom_empty=$(printf '%s\n' "$rule Mistral 5 Flash (Preview)[low] · auto approve ─" '> ' "$rule Ctrl+X navigate ─" '← sessions · /project   ctx ▎      13.4k/400k')
hint_bottom_pending=$(printf '%s\n' "$rule Mistral 5 Flash (Preview)[low] · auto approve ─" '> draft' "$rule Ctrl+X navigate ─" '/project   ctx ▎      13.4k/400k')
[ "$(fm_vibe_composer_state "$hint_bottom_empty")" = empty ] || fail 'Vibe 3.2.4 Ctrl+X navigate bottom rule lost empty verdict'
[ "$(fm_vibe_composer_state "$hint_bottom_pending")" = pending ] || fail 'Vibe 3.2.4 Ctrl+X navigate bottom rule lost pending verdict'
overlay_324=$(printf '%s\n%s\n' "$(screen_324 '')" 'modal overlay below footer')
[ "$(fm_vibe_composer_state "$overlay_324")" = unknown ] || fail 'overlay below Vibe footer read as empty'
for label in 'task' 'ask me anything' 'auto-approve extra' 'auto approve extra'; do
  lookalike=$(printf '%s\n' "$rule $label ─" '> ' "$rule" '/project   ctx ▏      11.5k/400k')
  [ "$(fm_vibe_screen_state "$lookalike")" = unknown ] || fail "loose approval label accepted: $label"
done
[ "$(fm_vibe_composer_state "$rule")" = unknown ] || fail 'partial redraw read as empty'
# Vibe 3.2.4 startup update modal is recognized as a blocking dialog.
update_modal=$(printf '%s\n' \
  '   ┌────────────────────────────────────────────────────────────────────┐' \
  '   │                                                                    │' \
  '   │                   A new Vibe release is available                  │' \
  '   │                            3.2.4 → 3.2.7                           │' \
  '   │                                                                    │' \
  '   │            Update now      Continue with current version           │' \
  '   │                                                                    │' \
  '   │                      ←→ navigate  Enter select                     │' \
  '   │                                                                    │' \
  '   └────────────────────────────────────────────────────────────────────┘')
multiline_rule_draft=$(printf '%s\n' \
  '── auto approve ────────────────────────────────────────────' \
  '> ' \
  '────' \
  'still typing below rule' \
  '─────────────────────────────── Ctrl+X navigate ────────────' \
  '← sessions · ~/project                                    ctx ▏ 12k/256k')
[ "$(fm_vibe_screen_state "$multiline_rule_draft")" = idle ] || fail 'multiline draft with separator broke screen state'
[ "$(fm_vibe_composer_state "$multiline_rule_draft")" = pending ] || fail 'multiline draft with ─ separator misread as empty'
[ "$(fm_composer_classify_screen $'vibe=1' "$multiline_rule_draft")" = pending ] || fail 'classified multiline draft with ─ separator as non-pending'
[ "$(fm_composer_blocking_dialog "$update_modal")" = 'Vibe update prompt' ] || fail 'Vibe update modal not detected'
[ "$(fm_composer_classify_screen $'vibe=1' "$update_modal")" = unknown ] || fail 'Vibe update modal not refused'
pass 'Vibe 3.0.2/3.2.4 ruled composer, pending draft, padding, update modal and delivery busy shape'

vibe_busy='⠋ Generating… (2s Esc/Ctrl+C to interrupt)'
printf '%s' "$vibe_busy" | FM_BUSY_REGEX='' fm_busy_lines_match vibe || fail 'Vibe busy footer lost'
! printf '%s' "$vibe_busy" | FM_BUSY_REGEX='' fm_busy_lines_match || fail 'harness-less default claimed Vibe busy footer'
pass 'Vibe busy footer stays in its own delivery arm'

python3 "$ROOT/tests/fm-vibe-state.test.py" || fail 'Vibe session-state regression failed'
pass 'Vibe semantic session state and journal updates'

# Rex composer identity and capability gating for Vibe 3.2.4.
# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/backends/rex.sh
. "$ROOT/bin/backends/rex.sh"
(
  rex_caps=$(fm_backend_rex_composer_caps 40 1)
  assert_contains "$rex_caps" 'vibe=ask' 'rex composer caps missing vibe=ask'
  FM_BACKEND_REX_CHAIN=$'foreground\t42\tvibe-rs\t/opt/vibe/_bin/vibe-rs\tvibe'
  fm_backend_rex_process_chain() { return 0; }
  fm_backend_rex_native_state() { printf 'done'; }
  [ "$(fm_backend_rex_composer_identity 's:b')" = $'vibe\tdone' ] || fail 'Rex Vibe identity lost on OSC 7501 done'
  fm_backend_rex_native_state() { printf 'working'; }
  [ "$(fm_backend_rex_composer_identity 's:b')" = $'vibe\tworking' ] || fail 'Rex Vibe identity lost on OSC 7501 working'
  FM_BACKEND_REX_CHAIN=$'foreground\t42\tvibe-rs-helper\t/usr/bin/vibe-rs-helper\tvibe-rs-helper'
  ! fm_backend_rex_composer_identity 's:b' >/dev/null 2>&1 || fail 'Rex helper process claimed Vibe identity'
  FM_BACKEND_REX_CHAIN=$'foreground\t42\tvibe-rs\t/opt/vibe/_bin/vibe-rs\tvibe'
  fm_backend_rex_native_state() { printf 'done'; }
  [ "$(fm_backend_rex_composer_classify 's:b' "$(screen_324 '')" '')" = empty ] || fail 'Rex Vibe 3.2.4 empty composer lost'
  [ "$(fm_backend_rex_composer_classify 's:b' "$(screen_324 'unsent draft')" '')" = pending ] || fail 'Rex Vibe 3.2.4 draft lost'
  FM_BACKEND_REX_CHAIN=$'foreground\t42\tbash\t/bin/bash\t-bash'
  ordinary_rex=$(fm_composer_classify_screen $'styled=1\ncursor=0\nidentity=0' "$(screen_324 '')")
  [ "$(fm_backend_rex_composer_classify 's:b' "$(screen_324 '')" '')" = "$ordinary_rex" ] || fail 'Rex non-Vibe lookalike did not fall through'
)
pass 'Rex Vibe identity probe, OSC 7501 status, composer classification and lookalike fallthrough'

# Herdr does not yet catalog Vibe: exact foreground evidence fills that gap,
# but a failed process read cannot be taken as proof that no agent remains.
# shellcheck source=bin/backends/herdr.sh
. "$ROOT/bin/backends/herdr.sh"
STATE="$TMP_ROOT/herdr-state"
mkdir -p "$STATE"
printf 'backend=herdr\nwindow=lab:w1:p1\nharness=vibe\n' > "$STATE/vibe.meta"
fm_backend_herdr_pane_presence_state() { printf present; }
probe_mode=vibe
probe_shell_pid=$$
probe_calls="$TMP_ROOT/process-calls"
fm_backend_herdr_cli() {
  if [ "$2" = agent ]; then
    printf '%s' '{"error":{"code":"agent_not_found"}}'
  else
    printf 'process-info\n' >> "$probe_calls"
    case "$probe_mode" in
      vibe|foreign)
        local pane=w1:p1
        [ "$probe_mode" != foreign ] || pane=w2:p1
        jq -nc --arg pane "$pane" --argjson pid "$probe_shell_pid" '{result:{type:"pane_process_info",process_info:{pane_id:$pane,shell_pid:$pid,foreground_processes:[{pid:999999,name:"vibe-rs",argv0:"vibe-rs"}]}}}' ;;
      malformed) printf '%s' '{"result":{"type:"pane_process_info","process_info":{"pane_id":"w1:p1","foreground_processes":[]}}}' ;;
      shell|empty)
        jq -nc --arg mode "$probe_mode" --argjson pid "$probe_shell_pid" '{result:{type:"pane_process_info",process_info:{pane_id:"w1:p1",shell_pid:$pid,foreground_processes:(if $mode == "empty" then [] else [{pid:$pid,name:"bash",argv0:"bash"}] end)}}}' ;;
      *) return 1 ;;
    esac
  fi
}
[ "$(fm_backend_herdr_pane_agent_state lab w1:p1)" = live ] || fail 'Herdr foreground Vibe lost'
for probe_mode in shell empty; do
  [ "$(fm_backend_herdr_pane_agent_state lab w1:p1)" = no-agent ] || fail 'shell or empty handoff claimed as Vibe'
done
# An empty foreground cannot hide a verified descendant outside its group.
mkfifo "$TMP_ROOT/vibe-input"
exec 9<> "$TMP_ROOT/vibe-input"
"$TMP_ROOT/names/vibe-rs" -c 'while IFS= read -r line; do :; done' <&9 &
probe_child=$!
probe_mode=empty
[ "$(fm_backend_herdr_pane_agent_state lab w1:p1)" = live ] || fail 'empty handoff hid live Vibe descendant'
kill "$probe_child" 2>/dev/null || true
wait "$probe_child" 2>/dev/null || true
exec 9>&-
for probe_mode in foreign unavailable malformed; do
  [ "$(fm_backend_herdr_pane_agent_state lab w1:p1)" = unknown ] || fail 'unreadable or foreign process evidence claimed absence'
done
# Unregistered non-Vibe and unrecorded panes keep their original semantics
# and must not consume a process-info response or inspect another pane.
printf 'backend=herdr\nwindow=lab:w1:p1\nharness=pi\n' > "$STATE/vibe.meta"
: > "$probe_calls"
[ "$(fm_backend_herdr_pane_agent_state lab w1:p1)" = no-agent ] || fail 'non-Vibe agent_not_found changed'
[ ! -s "$probe_calls" ] || fail 'non-Vibe fallback read process-info'
[ "$(fm_backend_herdr_pane_agent_state lab w2:p1)" = no-agent ] || fail 'unrecorded pane agent_not_found changed'
[ ! -s "$probe_calls" ] || fail 'unrecorded fallback read process-info'
pass 'recorded Vibe liveness, empty handoff, uncertain reads and unchanged shared Herdr semantics'
(
  fm_backend_herdr_visible_capture_ansi() { screen_324 ''; }
  fm_backend_herdr_composer_identity() { printf 'claude\tidle'; }
  ordinary=$(fm_composer_classify_screen $'styled=1\ncursor=0\nidentity=0' "$(screen_324 '')")
  printf 'backend=herdr\nwindow=lab:w1:p1\nharness=vibe\n' > "$STATE/vibe.meta"
  [ "$(fm_backend_herdr_composer_state lab:w1:p1)" = empty ] || fail 'recorded Vibe composer capability lost'
  printf 'backend=herdr\nwindow=lab:w1:p1\nharness=claude\n' > "$STATE/vibe.meta"
  [ "$(fm_backend_herdr_composer_state lab:w1:p1)" = "$ordinary" ] || fail 'recorded non-Vibe lookalike authorized injection'
  [ "$(fm_backend_herdr_composer_state lab:w2:p1)" = "$ordinary" ] || fail 'unrecorded Vibe lookalike authorized injection'
)
pass 'Herdr composer capability bound to exact recorded Vibe endpoint'

# Spawn envelope, model/effort config validation, and refusal paths.
case_dir="$TMP_ROOT/spawn"
fakebin=$(make_spawn_fakebin "$case_dir/fake" claude)
# Fake packaged Python interpreter that simulates Vibe 3.2.4's config loader.
cat > "$case_dir/fake-vibe-python" <<'PY'
#!/usr/bin/env python3
import os, sys, types
# Provide minimal stub modules for fm-vibe-config.py --installed
models = {
    "mistral-5-0-flash": types.SimpleNamespace(
        alias="mistral-5-0-flash",
        name="mistral-5-0-flash",
        thinking_levels=["low", "high", "max"],
    ),
    "mistral-large-4": types.SimpleNamespace(
        alias="mistral-large-4",
        name="mistral/mistral-large-4",
        thinking_levels=["off", "low", "medium", "high", "max"],
    ),
}
aliases = {"mistral-5-flash": "mistral-5-0-flash"}

class FakeConfig:
    def __init__(self, requested):
        resolved = aliases.get(requested, requested)
        if not requested:
            self.active_model = "mistral-5-0-flash"
            self._missing_pin = ""
        elif resolved in models:
            self.active_model = resolved
            self._missing_pin = ""
        else:
            self.active_model = ""
            self._missing_pin = requested
    def resolve_model_name(self, name):
        return aliases.get(name, name)
    def get_active_model(self):
        return models[self.active_model or "mistral-5-0-flash"]

for name in (
    "vibe", "vibe.app_server", "vibe.app_server._cached_layers",
    "vibe.app_server._model_catalog_service", "vibe.app_server._org_config_service",
    "vibe.core", "vibe.core.config", "vibe.core.config.default_orchestrator",
    "vibe.core.config.harness_files",
):
    sys.modules[name] = types.ModuleType(name)

async def apply_cached_layers(orch, org_config, *, model_catalog):
    return None
async def build_default_orchestrator():
    return types.SimpleNamespace(config=FakeConfig(os.environ.get("VIBE_ACTIVE_MODEL", "")))

sys.modules["vibe.app_server._cached_layers"].apply_cached_layers = apply_cached_layers
sys.modules["vibe.app_server._model_catalog_service"].ModelCatalogService = object
sys.modules["vibe.app_server._org_config_service"].OrgConfigService = object
sys.modules["vibe.core.config.default_orchestrator"].build_default_orchestrator = build_default_orchestrator
sys.modules["vibe.core.config.harness_files"].init_harness_files_manager = lambda *a, **k: None

script = sys.argv[1]
sys.argv = sys.argv[1:]
with open(script) as fh:
    code = compile(fh.read(), script, "exec")
exec(code, {"__name__": "__main__", "__file__": script})
PY
chmod +x "$case_dir/fake-vibe-python"
printf '#!%s\nimport sys\nprint("vibe 3.2.4")\n' "$case_dir/fake-vibe-python" > "$fakebin/vibe"
chmod +x "$fakebin/vibe"
home="$case_dir/home"
proj="$case_dir/source"
wt="$case_dir/worker"
fm_test_spawn_home "$home" vibe
fm_git_worktree "$proj" "$wt" fm/vibe-default
fm_test_spawn_brief "$home" vibe-default
out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-default "$proj" --scout --harness vibe --backend tmux) || fail "default spawn refused: $out"
launch=$(cat "$case_dir/launch")
assert_contains "$launch" '--trust --auto-approve' 'native trust/approval missing'
assert_contains "$launch" 'VIBE_ENABLE_UPDATE_CHECKS=false' 'update check suppression missing'
assert_contains "$launch" 'encode launch-brief' 'typed launch brief missing'
assert_contains "$launch" 'VIBE_SESSION_LOGGING__SAVE_DIR=' 'generation-local journal missing'
case "$launch" in *--worktree*) fail 'Vibe-owned worktree requested' ;; esac

fm_test_spawn_brief "$home" vibe-pinned
out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch-pinned" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-pinned "$proj" --scout --harness vibe --model mistral-5-flash --effort low --backend tmux) || fail "pinned spawn refused: $out"
launch_pinned=$(cat "$case_dir/launch-pinned")
assert_contains "$launch_pinned" "--model 'mistral-5-0-flash'" 'canonical model alias flag missing'
assert_contains "$launch_pinned" "--thinking 'low'" 'validated thinking level flag missing'

fm_test_spawn_brief "$home" vibe-effort-off
out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch-off" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-effort-off "$proj" --scout --harness vibe --model mistral-large-4 --effort off --backend tmux) || fail "effort=off spawn refused for supporting model: $out"
assert_contains "$(cat "$case_dir/launch-off")" "--thinking 'off'" 'thinking=off flag missing'

fm_test_spawn_brief "$home" claude-effort-off
if out=$(fm_test_run_spawn "$home" "$wt" "$fakebin" claude-effort-off "$proj" --scout --harness claude --effort off --backend tmux); then
  fail 'non-vibe harness accepted --effort off'
fi
assert_contains "$out" '--effort off is supported only for vibe' 'wrong non-vibe --effort off refusal'

# fm-control relaunch accepts --effort off for supporting Vibe models and refuses
# it on non-vibe harnesses or unsupported Vibe models before stopping anything.
mkdir -p "$case_dir/vibe-home-clean"
fm_test_spawn_brief "$home" vibe-ctrl-off
printf 'backend=tmux\nwindow=firstmate:fm-vibe-ctrl-off\nharness=vibe\nkind=scout\nworktree=%s\nproject=%s\n' "$wt" "$proj" > "$home/state/vibe-ctrl-off.meta"
if out=$(VIBE_HOME="$case_dir/vibe-home-clean" FM_HOME="$home" PATH="$fakebin:$PATH" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --harness claude --effort off 2>&1); then
  fail 'fm-control relaunch accepted --effort off on claude'
fi
assert_contains "$out" '--effort off is supported only for vibe' 'wrong fm-control non-vibe --effort off refusal'
if out=$(VIBE_HOME="$case_dir/vibe-home-clean" FM_HOME="$home" PATH="$fakebin:$PATH" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --model mistral-5-flash --effort off 2>&1); then
  fail 'fm-control relaunch accepted --effort off on unsupported Vibe model'
fi
assert_contains "$out" 'does not support effort' 'wrong fm-control unsupported Vibe --effort off refusal'

# Undismissed cached update in VIBE_HOME/cache.toml refuses before launch; dismissed passes.
mkdir -p "$case_dir/vibe-home-blocked" "$case_dir/vibe-home-dismissed"
printf '[update_cache]\nlatest_version = "3.2.9"\ndismissed_version = "3.2.7"\n' > "$case_dir/vibe-home-blocked/cache.toml"
printf '[update_cache]\nlatest_version = "3.2.9"\ndismissed_version = "3.2.9"\n' > "$case_dir/vibe-home-dismissed/cache.toml"
fm_test_spawn_brief "$home" vibe-update-blocked
if out=$(VIBE_HOME="$case_dir/vibe-home-blocked" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-update-blocked "$proj" --scout --harness vibe --backend tmux); then
  fail 'undismissed cached update modal accepted'
fi
assert_contains "$out" 'cached update prompt (3.2.4 -> 3.2.9)' 'wrong cached update modal refusal'
fm_test_spawn_brief "$home" vibe-update-dismissed
out=$(VIBE_HOME="$case_dir/vibe-home-dismissed" FM_FAKE_LAUNCH_LOG="$case_dir/launch-dismissed" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-update-dismissed "$proj" --scout --harness vibe --backend tmux) || fail "dismissed cached update refused: $out"

for kind in bad-effort bad-model secondmate bad-backend version; do
  id="vibe-$kind"
  fm_test_spawn_brief "$home" "$id"
  backend=tmux
  case "$kind" in
    bad-effort) args=(--scout --model mistral-5-flash --effort xhigh) ;;
    bad-model) args=(--scout --model nonexistent-model) ;;
    secondmate) args=(--secondmate) ;;
    bad-backend) backend=zellij; args=(--scout) ;;
    version) printf '#!/bin/sh\nprintf "vibe 9.0.0\\n"\n' > "$fakebin/vibe"; args=(--scout) ;;
  esac
  if out=$(fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --harness vibe --backend "$backend" "${args[@]}"); then fail "$kind accepted"; fi
  case "$kind" in
    bad-effort) assert_contains "$out" 'does not support effort' 'wrong effort refusal' ;;
    bad-model) assert_contains "$out" 'not available in the installed configuration' 'wrong model refusal' ;;
    secondmate) assert_contains "$out" 'crewmate/scout adapter only' 'wrong secondmate refusal' ;;
    bad-backend) assert_contains "$out" 'tmux, herdr, and rex backends only' 'wrong backend refusal' ;;
    version) assert_contains "$out" 'requires live adapter verification' 'wrong version refusal' ;;
  esac
done
pass 'Vibe 3.2.4 launch envelope, alias/thinking validation and unsupported effort/model/secondmate/backend/version refusals'
