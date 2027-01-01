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
export VIBE_HOME="$TMP_ROOT/vibe-home"
unset VIBE_ACTIVE_MODEL VIBE_ALLOWED_MODELS vibe_allowed_models VIBE_AGENT VIBE_DEFAULT_AGENT VIBE_NOTE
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
pin_status=0
out=$(FM_SUPERVISION_ACTOR=branch FM_SUPERVISION_PRIMARY_HARNESS=vibe "$HARNESS" 2>&1) || pin_status=$?
[ "$pin_status" = 2 ] || fail 'worker-only Vibe accepted as a primary pin'
[ "$(FM_SUPERVISION_ACTOR=branch FM_SUPERVISION_PRIMARY_HARNESS=claude "$HARNESS")" = claude ] || fail 'supported primary pin lost'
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
screen_324() {
  local prefix='← sessions · '
  [ -z "$1" ] || prefix=''
  printf '%s\n' "$rule Mistral 5 Flash (Preview)[low] · auto approve ─" "> $1" "$rule" "${prefix}/project   ctx ▏      11.5k/400k"
}
screen_324_compact() {
  # Native 3.2.4 output at 140 columns with a long worktree path uses ctx 4%.
  printf '%s\n' "$rule Mistral 5 Flash (Preview)[low] · auto approve ─" "> $1" "$rule Ctrl+X navigate ─" '← sessions · /project ctx ▁ 4%'
}
caps=$'styled=1\ncursor=0\nidentity=1\nvibe=ask'
for fn in screen_324 screen_324_compact; do
  [ "$(fm_composer_classify_screen "$caps" "$($fn '')")" = need-identity ] || fail "$fn: Vibe shape did not require identity"
  [ "$(fm_composer_classify_screen "$caps" "$($fn '')" '' $'vibe\tidle')" = empty ] || fail "$fn: Vibe ruled empty composer lost"
  [ "$(fm_composer_classify_screen "$caps" "$($fn 'unsent draft')" '' $'vibe\tidle')" = pending ] || fail "$fn: Vibe draft not preserved"
  [ "$(fm_composer_classify_screen $'vibe=1' "$($fn '')")" = empty ] || fail "$fn: proven Vibe capability lost"
  ordinary=$(fm_composer_classify_screen $'styled=1\ncursor=0\nidentity=0' "$($fn '')")
  [ "$ordinary" != empty ] || fail "$fn: unproven Vibe lookalike authorized injection"
  for identity in $'claude\tidle' $'pi\tidle' probe-absent; do
    [ "$(fm_composer_classify_screen "$caps" "$($fn '')" '' "$identity")" = "$ordinary" ] || fail "$fn: non-Vibe identity did not fall through"
  done
  [ "$(fm_vibe_composer_state "$(printf '⠋ Generating… (2s Esc/Ctrl+C to interrupt)\n'; $fn '')")" = empty ] || fail "$fn: delivery busy hint obscured the composer"
done
for fn in screen_324 screen_324_compact; do
  for label in 'auto-approve' 'auto approve' 'accept edits' 'smart approve' 'ask' 'Mistral 5 Flash (Preview)[low] · auto approve'; do
    for draft in '' 'unsent draft' $'draft\n────\n/project ctx 1k/400k'; do
      nested_screen=$($fn "$(printf '%s\n%s\n> ' "$draft" "── $label ──")")
      [ "$(fm_vibe_composer_state "$nested_screen")" = unknown ] || fail "$fn: nested $label header discarded a draft"
      [ "$(fm_composer_classify_screen $'vibe=1' "$nested_screen")" = unknown ] || fail "$fn: nested $label header authorized delivery"
      [ "$(fm_composer_classify_screen "$caps" "$nested_screen" '' $'vibe\tidle')" = unknown ] || fail "$fn: nested $label header bypassed lazy identity classification"
      [ "$(fm_composer_classify_screen $'styled=1\ncursor=1\nidentity=1\nvibe=ask' "$nested_screen" 2 $'vibe\tidle')" = unknown ] || fail "$fn: nested $label header authorized cursor-based delivery"
    done
  done
done
sequential_screens=$(printf '%s\n%s\n' "$(screen_324 'previous draft')" "$(screen_324 '')")
[ "$(fm_vibe_composer_state "$sequential_screens")" = unknown ] || fail 'multiple complete composer regions authorized delivery'
footer_gap=$(printf '%s\n' "$rule auto approve ─" '> ' "$rule" 'text between bottom rule and footer' '/project ctx 1k/400k')
[ "$(fm_vibe_composer_state "$footer_gap")" = unknown ] || fail 'non-adjacent closing rule authorized delivery'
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
  [ "$(fm_vibe_composer_state "$lookalike")" = unknown ] || fail "loose approval label accepted: $label"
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
[ "$(fm_vibe_composer_state "$multiline_rule_draft")" = pending ] || fail 'multiline draft with ─ separator misread as empty'
[ "$(fm_composer_classify_screen $'vibe=1' "$multiline_rule_draft")" = pending ] || fail 'classified multiline draft with ─ separator as non-pending'
[ "$(fm_composer_blocking_dialog "$update_modal")" = 'Vibe update prompt' ] || fail 'Vibe update modal not detected'
[ "$(fm_composer_classify_screen $'vibe=1' "$update_modal")" = unknown ] || fail 'Vibe update modal not refused'
pass 'Vibe 3.2.4 ruled composer, pending draft, padding, update modal and delivery busy shape'

(
  # shellcheck source=bin/fm-tmux-lib.sh
  . "$ROOT/bin/fm-tmux-lib.sh"
  fm_tmux_composer_cursor_row() { printf 2; }
  fm_tmux_composer_capture() { printf '%s\n' "$captured_screen"; }
  fm_tmux_composer_identity() { printf 'vibe\tidle'; }
  fm_tmux_pane_is_cursor() { return 1; }
  fm_tmux_pane_is_cortex() { return 1; }
  captured_screen=$nested_screen
  [ "$(fm_tmux_composer_state fixture)" = unknown ] || fail 'tmux nested Vibe header authorized delivery'
  captured_screen=$(screen_324 '')
  [ "$(fm_tmux_composer_state fixture)" = empty ] || fail 'tmux ordinary empty Vibe composer lost'
  captured_screen=$(screen_324 'draft')
  [ "$(fm_tmux_composer_state fixture)" = pending ] || fail 'tmux ordinary Vibe draft lost'
)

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
  [ "$(fm_backend_rex_composer_classify 's:b' "$nested_screen" '')" = unknown ] || fail 'Rex nested Vibe header authorized delivery'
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
  fm_backend_herdr_visible_capture_ansi() { printf '%s\n' "$nested_screen"; }
  [ "$(fm_backend_herdr_composer_state lab:w1:p1)" = unknown ] || fail 'Herdr nested Vibe header authorized delivery'
  fm_backend_herdr_visible_capture_ansi() { screen_324 ''; }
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
import copy, fnmatch, json, os, re, sys, types
from pathlib import Path
# Provide minimal stub modules for fm-vibe-config.py --installed
models = {
    "mistral-5-0-flash": types.SimpleNamespace(
        alias="mistral-5-0-flash",
        name="mistral-5-0-flash",
        thinking_levels=["low", "high", "max"],
        thinking="low",
    ),
    "mistral-large-4": types.SimpleNamespace(
        alias="mistral-large-4",
        name="mistral/mistral-large-4",
        thinking_levels=["off", "low", "medium", "high", "max"],
        thinking="low",
    ),
}
aliases = {"mistral-5-flash": "mistral-5-0-flash"}

def configured_model(cwd=None, trusted=False):
    if cwd is not None and trusted:
        project_path = Path(cwd) / ".vibe" / "active-model"
        if project_path.is_file():
            with project_path.open() as fh:
                project_model = fh.read().strip()
            if project_model:
                return project_model
    path = os.path.join(os.environ["VIBE_HOME"], "active-model")
    if os.path.isfile(path):
        with open(path) as fh:
            return fh.read().strip()
    return "mistral-5-0-flash"

class FakeConfig:
    def __init__(self, requested):
        resolved = aliases.get(requested, requested)
        self.models = copy.deepcopy(models)
        settings = {name.upper(): value for name, value in os.environ.items()}
        self.allowed = json.loads(settings.get("VIBE_ALLOWED_MODELS", '["*"]'))
        self.active_model = resolved or "mistral-5-0-flash"
        self.pinned_thinking = set()
        self.providers = []
        for root in (Path(os.environ["VIBE_HOME"]), Path.cwd() / ".vibe"):
            path = root / "config.toml"
            if path.is_file():
                text = path.read_text()
                if text.startswith("[unclosed"):
                    raise ValueError("invalid TOML")
                self.providers.extend(types.SimpleNamespace(api_key_env_var=name) for name in re.findall(r'api_key_env_var = "([^"]+)"', text))
    def resolve_model_name(self, name):
        return aliases.get(name, name)
    def get_active_model(self):
        if self.active_model not in self.models:
            raise ValueError("unknown model")
        available = {name: model for name, model in self.models.items() if any(fnmatch.fnmatch(name, pattern) for pattern in self.allowed)}
        return available.get(self.active_model) or next(iter(available.values()))

if os.environ.get("FM_VIBE_MISSING_RESOLVER"):
    del FakeConfig.resolve_model_name

class FakeHarnessFiles:
    def __init__(self, cwd=None, trusted_root=None):
        self.cwd = cwd
        self.trusted_root = trusted_root
    def for_session(self, cwd):
        return FakeHarnessFiles(cwd, self.trusted_root)
    def trusting(self, root):
        return FakeHarnessFiles(self.cwd, root)

def record_config(config):
    assert os.environ.get("MISTRAL_API_KEY") is None, os.environ.get("MISTRAL_API_KEY")
    if os.environ.get("FM_VIBE_CONFIG_LOG"):
        with open(os.environ["FM_VIBE_CONFIG_LOG"], "w") as fh:
            json.dump({"home": os.environ.get("VIBE_HOME"), "model": config.get_active_model().alias, "cwd": os.getcwd(), "custom_credential": os.environ.get("CUSTOM_PROVIDER_API_KEY")}, fh)

class AgentManager:
    def __init__(self, orchestrator, *, harness_files, initial_policy=None):
        assert initial_policy in (None, "auto-approve")
        config = orchestrator.config
        roots = [Path(os.environ["VIBE_HOME"])]
        if harness_files.cwd == harness_files.trusted_root and harness_files.cwd is not None:
            roots.append(Path(harness_files.cwd) / ".vibe")
        for kind in ("agent", "policy"):
            for root in roots[:1] if kind == "policy" else roots:
                model_file = root / (kind + "-model")
                if model_file.is_file():
                    config.active_model = model_file.read_text().strip()
                thinking_file = root / (kind + "-thinking")
                if thinking_file.is_file():
                    model = config.get_active_model()
                    model.thinking = thinking_file.read_text().strip()
                    config.pinned_thinking.add(model.alias)
        record_config(config)

async def set_session_active_model_override(orch, alias, *, reason):
    orch.config.active_model = orch.config.resolve_model_name(alias)
    if orch.config.active_model not in orch.config.models:
        return [ValueError("unknown model")]
    return []

async def set_session_reasoning_effort_override(orch, effort, *, reason):
    model = orch.config.get_active_model()
    if model.alias not in orch.config.pinned_thinking:
        model.thinking = effort
    record_config(orch.config)
    return []

if os.path.basename(sys.argv[1]) == "vibe":
    args = sys.argv[2:]
    if "--version" in args:
        print("vibe 3.2.4")
    else:
        requested = os.environ.get("VIBE_ACTIVE_MODEL") or configured_model(Path.cwd(), "--trust" in args)
        if "--model" in args:
            requested = args[args.index("--model") + 1]
        config = FakeConfig(requested)
        AgentManager(types.SimpleNamespace(config=config), harness_files=FakeHarnessFiles(Path.cwd(), Path.cwd()), initial_policy="auto-approve")
        model = config.get_active_model()
        thinking = args[args.index("--thinking") + 1] if "--thinking" in args else ""
        if thinking and thinking not in model.thinking_levels:
            sys.exit("unsupported thinking level at launch")
        if thinking and model.alias not in config.pinned_thinking:
            model.thinking = thinking
        with open(str(Path(sys.argv[1]).with_suffix(".executed")), "w") as fh:
            json.dump({"home": os.environ.get("VIBE_HOME"), "user_home": os.environ.get("HOME"), "env_model": os.environ.get("VIBE_ACTIVE_MODEL"), "model": model.alias, "thinking": thinking, "cwd": os.getcwd(), "settings": {name: value for name, value in os.environ.items() if name.upper().startswith("VIBE_") and name not in ("VIBE_HOME", "VIBE_ENABLE_UPDATE_CHECKS", "VIBE_SESSION_LOGGING__SAVE_DIR")}, "credential": os.environ.get("MISTRAL_API_KEY"), "custom_credential": os.environ.get("CUSTOM_PROVIDER_API_KEY"), "updates": os.environ.get("VIBE_ENABLE_UPDATE_CHECKS"), "sessions": os.environ.get("VIBE_SESSION_LOGGING__SAVE_DIR")}, fh)
    sys.exit(0)

for name in (
    "vibe", "vibe.app_server", "vibe.app_server._cached_layers",
    "vibe.app_server._auto_approve_option", "vibe.app_server.protocol",
    "vibe.app_server._model_catalog_service", "vibe.app_server._org_config_service", "vibe.app_server._session_model",
    "vibe.core.agents", "vibe.core.agents.manager",
    "vibe.core", "vibe.core.config", "vibe.core.config.default_orchestrator",
    "vibe.core.config.harness_files",
):
    sys.modules[name] = types.ModuleType(name)

async def apply_cached_layers(orch, org_config, *, model_catalog):
    return None
class FakeOrchestrator:
    def __init__(self, config):
        self.config = config
        self.layers = []
    def copy(self):
        return copy.deepcopy(self)

async def build_default_orchestrator(*, harness_files=None):
    manager = harness_files or FakeHarnessFiles()
    trusted = manager.cwd is not None and manager.cwd == manager.trusted_root
    config = FakeConfig(os.environ.get("VIBE_ACTIVE_MODEL") or configured_model(manager.cwd, trusted))
    return FakeOrchestrator(config)

sys.modules["vibe.app_server._cached_layers"].apply_cached_layers = apply_cached_layers
sys.modules["vibe.app_server.protocol"].SessionOptions = lambda **kwargs: types.SimpleNamespace(approval_policy=None, **kwargs)
sys.modules["vibe.app_server._auto_approve_option"].resolve_start_auto_approve = lambda options, agents: types.SimpleNamespace(approval_policy="auto-approve")
sys.modules["vibe.app_server._model_catalog_service"].ModelCatalogService = object
sys.modules["vibe.app_server._org_config_service"].OrgConfigService = object
sys.modules["vibe.app_server._session_model"].set_session_active_model_override = set_session_active_model_override
sys.modules["vibe.app_server._session_model"].set_session_reasoning_effort_override = set_session_reasoning_effort_override
sys.modules["vibe.core.agents.manager"].AgentManager = AgentManager
sys.modules["vibe.core.config"].load_dotenv_values = lambda: None
sys.modules["vibe.core.config.default_orchestrator"].build_default_orchestrator = build_default_orchestrator
sys.modules["vibe.core.config.harness_files"].init_harness_files_manager = lambda *a, **k: None
sys.modules["vibe.core.config.harness_files"].get_harness_files_manager = FakeHarnessFiles

script = sys.argv[1]
sys.argv = sys.argv[1:]
with open(script) as fh:
    code = compile(fh.read(), script, "exec")
exec(code, {"__name__": "__main__", "__file__": script})
PY
chmod +x "$case_dir/fake-vibe-python"
printf '#!%s\nimport sys\nprint("vibe 3.2.4")\n' "$case_dir/fake-vibe-python" > "$fakebin/vibe"
chmod +x "$fakebin/vibe"
check_vibe_launch() {
  local launch_file=$1 expected_home=$2 expected_model=$3 expected_thinking=$4 validation_log=${5:-} worker=${6:-$wt} expected_credential=${7-} ambient_filter=${8-'["*flash*"]'} expected_filter=${9-} expected_settings=${10-'{}'} expected_custom_cred=${11-destination-custom-key} emitted capture
  capture="$fakebin/vibe.executed"
  emitted=$(fm_test_launch_unframe "$(cat "$launch_file")")
  (cd "$worker" && env -i PATH="$fakebin:$PATH" HOME="$case_dir/backend-home" \
    VIBE_HOME="$case_dir/vibe-home-blocked" VIBE_ACTIVE_MODEL=mistral-large-4 \
    VIBE_ALLOWED_MODELS="$ambient_filter" VIBE_AGENT=destination-worker VIBE_DEFAULT_AGENT=destination-mode VIBE_NOTE=destination-note VIBE_ENABLE_UPDATE_CHECKS=true \
    VIBE_SESSION_LOGGING__SAVE_DIR="$case_dir/foreign-sessions" MISTRAL_API_KEY=destination-credential CUSTOM_PROVIDER_API_KEY=destination-custom-key \
    /bin/sh -c "$emitted") || fail 'emitted Vibe command failed in a pre-existing backend environment'
  python3 - "$capture" "$expected_home" "$expected_model" "$expected_thinking" "$validation_log" "$worker" "$expected_credential" "$home/state" "$expected_filter" "$expected_settings" "$home/user-home" "$expected_custom_cred" <<'PY'
import json, sys
with open(sys.argv[1]) as fh:
    actual = json.load(fh)
sessions = actual.pop("sessions")
assert sessions.startswith(sys.argv[8] + "/") and ".vibe-sessions/" in sessions, sessions
settings = {"VIBE_ALLOWED_MODELS": sys.argv[9]} if sys.argv[9] else {}
settings.update(json.loads(sys.argv[10]))
assert actual == {"home": sys.argv[2], "user_home": sys.argv[11], "env_model": None, "model": sys.argv[3], "thinking": sys.argv[4], "cwd": sys.argv[6], "settings": settings, "credential": sys.argv[7] or None, "custom_credential": sys.argv[12] or None, "updates": "false"}, actual
if sys.argv[5]:
    with open(sys.argv[5]) as fh:
        validated = json.load(fh)
    assert validated == {"home": sys.argv[2], "model": sys.argv[3], "cwd": sys.argv[6], "custom_credential": None}, validated
PY
}
home="$case_dir/home"
proj="$case_dir/source"
wt="$case_dir/worker"
fm_test_spawn_home "$home" vibe
fm_git_worktree "$proj" "$wt" fm/vibe-default
fm_test_spawn_brief "$home" vibe-default
out=$(VIBE_HOME='' VIBE_ACTIVE_MODEL=mistral-large-4 FM_FAKE_LAUNCH_LOG="$case_dir/launch" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-default "$proj" --scout --harness vibe --backend tmux) || fail "default spawn refused: $out"
launch=$(cat "$case_dir/launch")
assert_contains "$launch" '--trust --auto-approve' 'native trust/approval missing'
assert_contains "$launch" '--launch' 'shared Vibe launch boundary missing'
assert_contains "$launch" 'encode launch-brief' 'typed launch brief missing'
assert_contains "$launch" '.vibe-sessions/' 'generation-local journal missing'
case "$launch" in *--worktree*) fail 'Vibe-owned worktree requested' ;; esac
check_vibe_launch "$case_dir/launch" "$home/user-home/.vibe" mistral-5-0-flash ''

fm_test_spawn_brief "$home" vibe-pinned
out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch-pinned" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-pinned "$proj" --scout --harness vibe --model mistral-5-flash --effort low --backend tmux) || fail "pinned spawn refused: $out"
launch_pinned=$(cat "$case_dir/launch-pinned")
assert_contains "$launch_pinned" "--model 'mistral-5-0-flash'" 'canonical model alias flag missing'
assert_contains "$launch_pinned" "--thinking 'low'" 'validated thinking level flag missing'
check_vibe_launch "$case_dir/launch-pinned" "$VIBE_HOME" mistral-5-0-flash low

fm_test_spawn_brief "$home" vibe-effort-only
out=$(VIBE_ACTIVE_MODEL=mistral-large-4 FM_VIBE_CONFIG_LOG="$case_dir/config-effort" FM_FAKE_LAUNCH_LOG="$case_dir/launch-effort" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-effort-only "$proj" --scout --harness vibe --effort low --backend tmux) || fail "effort-only spawn refused: $out"
check_vibe_launch "$case_dir/launch-effort" "$VIBE_HOME" mistral-5-0-flash low "$case_dir/config-effort"

for filtering in absent empty; do
  case "$filtering" in
    absent) rm -f "$home/config/launch-env-allowlist" ;;
    empty) : > "$home/config/launch-env-allowlist" ;;
  esac
  id="vibe-env-$filtering"
  fm_test_spawn_brief "$home" "$id"
  out=$(MISTRAL_API_KEY=caller-credential FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness vibe --backend tmux) || fail "$filtering: unpinned environment launch refused: $out"
  custom_cred='destination-custom-key'
  [ "$filtering" != empty ] || custom_cred=''
  check_vibe_launch "$case_dir/$id.launch" "$VIBE_HOME" mistral-5-0-flash '' '' "$wt" '' '["*large-4*"]' '' '{}' "$custom_cred"
done
rm -f "$home/config/launch-env-allowlist"

for filtering in absent empty; do
  case "$filtering" in
    absent) rm -f "$home/config/launch-env-allowlist" ;;
    empty) : > "$home/config/launch-env-allowlist" ;;
  esac
  for model_axis in omitted default; do
    id="vibe-filter-$filtering-$model_axis"
    fm_test_spawn_brief "$home" "$id"
    args=()
    [ "$model_axis" != default ] || args=(--model default)
    if [ "$filtering" = empty ]; then
      if out=$(VIBE_ALLOWED_MODELS='["*large-4*"]' FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness vibe --effort medium --backend tmux ${args[@]+"${args[@]}"}); then
        fail 'empty allowlist approved medium against a filtered-out caller setting'
      fi
      assert_contains "$out" "model 'mistral-5-0-flash' does not support effort 'medium'" 'empty allowlist did not constrain spawn validation'
      assert_absent "$case_dir/$id.launch" 'invalid filtered pin reached launch'
      assert_absent "$home/state/$id.meta" 'invalid filtered pin left a task record'
      [ "$(PATH="$fakebin:$PATH" tmux list-windows -t firstmate -F '#{window_name}')" != "fm-$id" ] || fail 'invalid filtered pin left its allocated endpoint'
      effort=low
      expected_model=mistral-5-0-flash
      expected_filter=
      custom_cred=''
    else
      effort=medium
      expected_model=mistral-large-4
      expected_filter='["*large-4*"]'
      custom_cred='destination-custom-key'
    fi
    out=$(VIBE_ALLOWED_MODELS='["*large-4*"]' FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness vibe --effort "$effort" --backend tmux ${args[@]+"${args[@]}"}) || fail "$filtering: valid filtered pin refused: $out"
    check_vibe_launch "$case_dir/$id.launch" "$VIBE_HOME" "$expected_model" "$effort" '' "$wt" '' '["*flash*"]' "$expected_filter" '{}' "$custom_cred"
  done
done
rm -f "$home/config/launch-env-allowlist"

for representation in upper lower; do
  case "$representation" in
    upper)
      filter_entry=VIBE_ALLOWED_MODELS
      expected_settings='{"VIBE_ALLOWED_MODELS":"[\"*large-4*\"]","VIBE_AGENT":"caller-worker","VIBE_DEFAULT_AGENT":"caller-mode","VIBE_NOTE":"caller-note"}'
      ;;
    lower)
      filter_entry=vibe_allowed_models
      expected_settings='{"vibe_allowed_models":"[\"*large-4*\"]","VIBE_AGENT":"caller-worker","VIBE_DEFAULT_AGENT":"caller-mode","VIBE_NOTE":"caller-note"}'
      ;;
  esac
  printf '%s\n' VIBE_HOME VIBE_ACTIVE_MODEL VIBE_ENABLE_UPDATE_CHECKS VIBE_SESSION_LOGGING__SAVE_DIR VIBE_AGENT VIBE_DEFAULT_AGENT VIBE_NOTE "$filter_entry" > "$home/config/launch-env-allowlist"
  id="vibe-allow-$representation"
  fm_test_spawn_brief "$home" "$id"
  out=$(VIBE_ACTIVE_MODEL=mistral-5-0-flash VIBE_ENABLE_UPDATE_CHECKS=true VIBE_SESSION_LOGGING__SAVE_DIR="$case_dir/caller-sessions" VIBE_ALLOWED_MODELS='["*large-4*"]' vibe_allowed_models='["*large-4*"]' VIBE_AGENT=caller-worker VIBE_DEFAULT_AGENT=caller-mode VIBE_NOTE=caller-note FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness vibe --effort medium --backend tmux) || fail "$representation: allowlisted Vibe settings were refused: $out"
  check_vibe_launch "$case_dir/$id.launch" "$VIBE_HOME" mistral-large-4 medium '' "$wt" '' '["*flash*"]' '' "$expected_settings" ''
done

# Custom provider api_key_env_var from $VIBE_HOME/config.toml is unset in both
# preflight and launch, refused in config/launch-env-allowlist, and malformed
# config.toml fails safely before launch.
custom_provider_home="$case_dir/vibe-custom-provider"
mkdir -p "$custom_provider_home"
printf '[[providers]]\nname = "custom"\napi_key_env_var = "CUSTOM_PROVIDER_API_KEY"\n' > "$custom_provider_home/config.toml"
rm -f "$home/config/launch-env-allowlist"
fm_test_spawn_brief "$home" vibe-custom-provider
out=$(VIBE_HOME="$custom_provider_home" MISTRAL_API_KEY=caller-key CUSTOM_PROVIDER_API_KEY=caller-custom-key FM_VIBE_CONFIG_LOG="$case_dir/custom-provider.config" FM_FAKE_LAUNCH_LOG="$case_dir/vibe-custom-provider.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-custom-provider "$proj" --scout --harness vibe --effort low --backend tmux) || fail "custom provider config spawn refused: $out"
check_vibe_launch "$case_dir/vibe-custom-provider.launch" "$custom_provider_home" mistral-5-0-flash low "$case_dir/custom-provider.config" "$wt" '' '["*flash*"]' '' '{}' ''

for forbidden_entry in MISTRAL_API_KEY mistral_api_key CUSTOM_PROVIDER_API_KEY custom_provider_api_key; do
  printf '%s\n' "$forbidden_entry" > "$home/config/launch-env-allowlist"
  id="vibe-forbid-${forbidden_entry//_/-}"
  fm_test_spawn_brief "$home" "$id"
  if out=$(VIBE_HOME="$custom_provider_home" FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness vibe --backend tmux); then
    fail "allowlist forwarding $forbidden_entry was accepted on spawn"
  fi
  assert_contains "$out" "config/launch-env-allowlist forwards $forbidden_entry" "wrong allowlist refusal for $forbidden_entry"
  assert_absent "$case_dir/$id.launch" "forbidden allowlist $forbidden_entry reached launch"
  assert_absent "$home/state/$id.meta" "forbidden allowlist $forbidden_entry left a task record"
done
rm -f "$home/config/launch-env-allowlist"

malformed_home="$case_dir/vibe-malformed-config"
mkdir -p "$malformed_home"
printf '[unclosed\n' > "$malformed_home/config.toml"
fm_test_spawn_brief "$home" vibe-malformed-toml
if out=$(VIBE_HOME="$malformed_home" FM_FAKE_LAUNCH_LOG="$case_dir/vibe-malformed.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-malformed-toml "$proj" --scout --harness vibe --backend tmux); then
  fail 'malformed Vibe config.toml was accepted on spawn'
fi
assert_contains "$out" 'could not be bound with its installed Python config loader' 'wrong malformed config.toml refusal'
assert_absent "$case_dir/vibe-malformed.launch" 'malformed config.toml reached launch'

configured_home="$case_dir/vibe home 'configured'"
mkdir -p "$configured_home"
printf 'mistral-large-4\n' > "$configured_home/active-model"
fm_test_spawn_brief "$home" vibe-configured-off
out=$(VIBE_HOME="$configured_home" VIBE_ACTIVE_MODEL=mistral-5-0-flash FM_VIBE_CONFIG_LOG="$case_dir/config-off" FM_FAKE_LAUNCH_LOG="$case_dir/launch-configured-off" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-configured-off "$proj" --scout --harness vibe --model default --effort off --backend tmux) || fail "configured effort=off spawn refused: $out"
check_vibe_launch "$case_dir/launch-configured-off" "$configured_home" mistral-large-4 off "$case_dir/config-off"
[ "$(VIBE_HOME=relative-vibe-home python3 "$ROOT/bin/fm-vibe-config.py" --home)" = "$PWD/relative-vibe-home" ] || fail 'relative Vibe home did not bind to the preflight directory'
tilde_home="$home/user-home/.vibe"
mkdir -p "$tilde_home"
printf 'mistral-large-4\n' > "$tilde_home/active-model"
printf '[update_cache]\nlatest_version = "3.2.9"\ndismissed_version = "3.2.7"\n' > "$tilde_home/cache.toml"
tilde='~'
[ "$(HOME="$home/user-home" VIBE_HOME="$tilde/.vibe" python3 "$ROOT/bin/fm-vibe-config.py" --home)" = "$tilde_home" ] || fail 'Vibe home did not expand the native tilde path'
ln -s "$tilde_home" "$home/user-home/vibe-link"
[ "$(HOME="$home/user-home" VIBE_HOME="$tilde/vibe-link" python3 "$ROOT/bin/fm-vibe-config.py" --home)" = "$tilde_home" ] || fail 'Vibe home did not resolve the native symlink path'
fm_test_spawn_brief "$home" vibe-tilde
if out=$(VIBE_HOME="$tilde/.vibe" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-tilde "$proj" --scout --harness vibe --effort medium --backend tmux); then
  fail 'tilde Vibe home skipped its cached update modal'
fi
assert_contains "$out" "$tilde_home/cache.toml" 'tilde Vibe home checked the wrong update cache'
printf '[update_cache]\nlatest_version = "3.2.9"\ndismissed_version = "3.2.9"\n' > "$tilde_home/cache.toml"
out=$(VIBE_HOME="$tilde/vibe-link" FM_VIBE_CONFIG_LOG="$case_dir/config-tilde" FM_FAKE_LAUNCH_LOG="$case_dir/launch-tilde" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-tilde "$proj" --scout --harness vibe --effort medium --backend tmux) || fail "native tilde Vibe home refused: $out"
check_vibe_launch "$case_dir/launch-tilde" "$tilde_home" mistral-large-4 medium "$case_dir/config-tilde"

project_slots="$case_dir/project-slots"
project_wt="$project_slots/1/project"
mkdir -p "$project_slots/1"
project_source="$case_dir/project-source"
fm_git_init_commit "$project_source"
mkdir -p "$project_source/.vibe"
printf 'mistral-5-0-flash\n' > "$project_source/.vibe/active-model"
git -C "$project_source" add .vibe/active-model
git -C "$project_source" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm 'project configuration'
fm_git_add_origin "$project_source" "$project_source.origin.git"
git -C "$project_source" worktree add --quiet -b fm/vibe-project "$project_wt"
printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$project_wt" > "$project_slots/treehouse-state.json"
for model in omitted default; do
  id="vibe-project-$model"
  fm_test_spawn_brief "$home" "$id"
  args=()
  [ "$model" != default ] || args=(--model default)
  if out=$(VIBE_HOME="$configured_home" FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" fm_test_run_spawn "$home" "$project_wt" "$fakebin" "$id" "$project_source" --scout --harness vibe --effort medium --backend tmux ${args[@]+"${args[@]}"}); then
    fail 'spawn validated medium against the user model instead of the trusted project model'
  fi
  assert_contains "$out" "model 'mistral-5-0-flash' does not support effort 'medium'" 'spawn used the wrong project configuration'
  assert_absent "$case_dir/$id.launch" 'invalid project effort reached launch'
  assert_absent "$home/state/$id.meta" 'invalid project effort left a task record'
  [ "$(PATH="$fakebin:$PATH" tmux list-windows -t firstmate -F '#{window_name}')" != "fm-$id" ] || fail 'invalid project effort left its allocated endpoint'
  assert_absent "$project_slots/1/.fm-slot-owner" 'invalid project effort left a slot claim'
done
fm_test_spawn_brief "$home" vibe-project-omitted
out=$(VIBE_HOME="$configured_home" FM_VIBE_CONFIG_LOG="$case_dir/config-project" FM_FAKE_LAUNCH_LOG="$case_dir/launch-project" fm_test_run_spawn "$home" "$project_wt" "$fakebin" vibe-project-omitted "$project_source" --scout --harness vibe --effort low --backend tmux) || fail "corrected project effort could not retry: $out"
check_vibe_launch "$case_dir/launch-project" "$configured_home" mistral-5-0-flash low "$case_dir/config-project" "$project_wt"
[ -f "$home/state/vibe-project-omitted.meta" ] || fail 'successful retry lost its task record'
[ "$(PATH="$fakebin:$PATH" tmux list-windows -t firstmate -F '#{window_name}')" = fm-vibe-project-omitted ] || fail 'successful retry lost its endpoint'
expected_claim=$(printf 'task=vibe-project-omitted\nhome=%s\n' "$home")
[ "$(cat "$project_slots/1/.fm-slot-owner")" = "$expected_claim" ] || fail 'successful retry lost its owned slot claim'
id=vibe-pin-retry
fm_test_spawn_brief "$home" "$id"
if out=$(FM_FAKE_LAUNCH_LOG="$case_dir/invalid-pin.launch" fm_test_run_spawn "$home" "$project_wt" "$fakebin" "$id" "$project_source" --scout --harness vibe --model mistral-5-flash --effort medium --backend tmux); then
  fail 'unsupported explicit Vibe thinking level was accepted'
fi
assert_contains "$out" 'does not support effort' 'wrong explicit Vibe pin refusal'
assert_absent "$case_dir/invalid-pin.launch" 'unsupported explicit Vibe pin reached launch'
assert_absent "$home/state/$id.meta" 'unsupported explicit Vibe pin left a task record'
[ "$(PATH="$fakebin:$PATH" tmux list-windows -t firstmate -F '#{window_name}')" != "fm-$id" ] || fail 'unsupported explicit Vibe pin left its allocated endpoint'
assert_absent "$project_slots/1/.fm-slot-owner" 'unsupported explicit Vibe pin left a slot claim'
out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch-pin-retry" fm_test_run_spawn "$home" "$project_wt" "$fakebin" "$id" "$project_source" --scout --harness vibe --model mistral-5-flash --effort low --backend tmux) || fail "corrected explicit Vibe pin could not retry: $out"
check_vibe_launch "$case_dir/launch-pin-retry" "$VIBE_HOME" mistral-5-0-flash low '' "$project_wt"
fm_test_spawn_brief "$home" vibe-project-pinned
out=$(VIBE_HOME="$configured_home" FM_VIBE_CONFIG_LOG="$case_dir/config-project-pinned" FM_FAKE_LAUNCH_LOG="$case_dir/launch-project-pinned" fm_test_run_spawn "$home" "$project_wt" "$fakebin" vibe-project-pinned "$project_source" --scout --harness vibe --model mistral-large-4 --effort medium --backend tmux) || fail "explicit model did not override project default: $out"
check_vibe_launch "$case_dir/launch-project-pinned" "$configured_home" mistral-large-4 medium "$case_dir/config-project-pinned" "$project_wt"
if out=$(FM_VIBE_MISSING_RESOLVER=1 python3 "$ROOT/bin/fm-vibe-config.py" "$fakebin/vibe" "$wt" mistral-5-0-flash low 2>&1); then
  fail 'an incompatible loader without the required alias resolver was accepted'
fi
assert_contains "$out" 'could not be verified with its installed Python config loader' 'wrong incompatible-loader refusal'

fm_test_spawn_brief "$home" vibe-effort-off
out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch-off" fm_test_run_spawn "$home" "$wt" "$fakebin" vibe-effort-off "$proj" --scout --harness vibe --model mistral-large-4 --effort off --backend tmux) || fail "effort=off spawn refused for supporting model: $out"
assert_contains "$(cat "$case_dir/launch-off")" "--thinking 'off'" 'thinking=off flag missing'
check_vibe_launch "$case_dir/launch-off" "$VIBE_HOME" mistral-large-4 off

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

for filtering in absent empty allowed-vibe allowed-lower forbidden-key forbidden-custom; do
  ctrl_home="$case_dir/vibe-home-clean"
  case "$filtering" in
    absent) rm -f "$home/config/launch-env-allowlist" ;;
    empty) : > "$home/config/launch-env-allowlist" ;;
    allowed-vibe) printf 'VIBE_HOME\nVIBE_ALLOWED_MODELS\n' > "$home/config/launch-env-allowlist" ;;
    allowed-lower) printf 'VIBE_HOME\nvibe_allowed_models\n' > "$home/config/launch-env-allowlist" ;;
    forbidden-key) printf 'MISTRAL_API_KEY\n' > "$home/config/launch-env-allowlist" ;;
    forbidden-custom) ctrl_home="$custom_provider_home"; printf 'CUSTOM_PROVIDER_API_KEY\n' > "$home/config/launch-env-allowlist" ;;
  esac
  if out=$(VIBE_HOME="$ctrl_home" VIBE_ALLOWED_MODELS='["*large-4*"]' vibe_allowed_models='["*large-4*"]' FM_HOME="$home" PATH="$fakebin:$PATH" FM_FAKE_ENTER_LOG="$case_dir/filter-control.enter" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --model default --effort medium 2>&1); then
    fail "$filtering: replacement proceeded without its required note"
  fi
  case "$filtering" in
    empty) assert_contains "$out" "model 'mistral-5-0-flash' does not support effort 'medium'" 'replacement used a filtered-out caller setting' ;;
    forbidden-key) assert_contains "$out" 'config/launch-env-allowlist forwards MISTRAL_API_KEY' 'replacement accepted forbidden MISTRAL_API_KEY allowlist entry' ;;
    forbidden-custom) assert_contains "$out" 'config/launch-env-allowlist forwards CUSTOM_PROVIDER_API_KEY' 'replacement accepted forbidden custom api_key_env_var allowlist entry' ;;
    absent | allowed-vibe | allowed-lower) assert_contains "$out" 'requires --note' "$filtering: replacement discarded a permitted model restriction" ;;
  esac
  assert_absent "$case_dir/filter-control.enter" 'replacement sent input before finishing preflight'
done
printf 'VIBE_ALLOWED_MODELS=value\n' > "$home/config/launch-env-allowlist"
if out=$(VIBE_HOME="$case_dir/vibe-home-clean" FM_HOME="$home" PATH="$fakebin:$PATH" FM_FAKE_ENTER_LOG="$case_dir/filter-control.enter" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --effort low 2>&1); then
  fail 'replacement accepted a malformed environment allowlist'
fi
assert_contains "$out" 'config/launch-env-allowlist must contain one environment name per line' 'replacement ignored malformed allowlist syntax'
assert_absent "$case_dir/filter-control.enter" 'replacement stopped the worker before rejecting a malformed allowlist'
rm -f "$home/config/launch-env-allowlist"

printf '.vibe/*-model\n.vibe/*-thinking\n' >> "$proj/.git/info/exclude"
for profile in agent policy; do
  for scope in home project; do
    profile_home="$case_dir/profile-$profile-$scope"
    mkdir -p "$profile_home"
    profile_root=$profile_home
    [ "$scope" != project ] || profile_root="$wt/.vibe"
    mkdir -p "$profile_root"
    printf 'mistral-5-0-flash\n' > "$profile_root/$profile-model"
    id="vibe-$profile-$scope"
    fm_test_spawn_brief "$home" "$id"
    if [ "$profile:$scope" = policy:project ]; then
      printf 'high\n' > "$profile_root/policy-thinking"
      out=$(VIBE_HOME="$profile_home" FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness vibe --model mistral-large-4 --effort low --backend tmux) || fail "project policy changed valid pins: $out"
      check_vibe_launch "$case_dir/$id.launch" "$profile_home" mistral-large-4 low
      if out=$(VIBE_HOME="$profile_home" FM_HOME="$home" PATH="$fakebin:$PATH" FM_FAKE_ENTER_LOG="$case_dir/profile-control.enter" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --model mistral-large-4 --effort low 2>&1); then
        fail 'project policy replacement proceeded without its required note'
      fi
      assert_contains "$out" 'requires --note' 'project policy changed valid replacement pins'
      assert_absent "$case_dir/profile-control.enter" 'project policy replacement stopped the old worker'
      rm -f "$profile_root/policy-model" "$profile_root/policy-thinking"
      continue
    fi
    if out=$(VIBE_HOME="$profile_home" FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness vibe --model mistral-large-4 --effort low --backend tmux); then
      fail "$profile $scope: spawn accepted an overridden model pin"
    fi
    assert_contains "$out" 'overridden by native startup configuration' "$profile $scope: wrong model override refusal"
    assert_absent "$case_dir/$id.launch" "$profile $scope: overridden pin reached launch"
    assert_absent "$home/state/$id.meta" "$profile $scope: overridden pin left a task record"
    if out=$(VIBE_HOME="$profile_home" FM_HOME="$home" PATH="$fakebin:$PATH" FM_FAKE_ENTER_LOG="$case_dir/profile-control.enter" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --model mistral-large-4 --effort low 2>&1); then
      fail "$profile $scope: replacement accepted an overridden model pin"
    fi
    assert_contains "$out" 'overridden by native startup configuration' "$profile $scope: wrong replacement model refusal"
    assert_absent "$case_dir/profile-control.enter" "$profile $scope: replacement sent input before rejecting its pin"
    printf 'mistral-large-4\n' > "$profile_root/$profile-model"
    printf 'high\n' > "$profile_root/$profile-thinking"
    if out=$(VIBE_HOME="$profile_home" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness vibe --model mistral-large-4 --effort low --backend tmux); then
      fail "$profile $scope: spawn accepted an overridden thinking pin"
    fi
    assert_contains "$out" 'overridden by native startup configuration' "$profile $scope: wrong thinking override refusal"
    if out=$(VIBE_HOME="$profile_home" FM_HOME="$home" PATH="$fakebin:$PATH" FM_FAKE_ENTER_LOG="$case_dir/profile-control.enter" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --model mistral-large-4 --effort low 2>&1); then
      fail "$profile $scope: replacement accepted an overridden thinking pin"
    fi
    assert_contains "$out" 'overridden by native startup configuration' "$profile $scope: wrong replacement thinking refusal"
    assert_absent "$case_dir/profile-control.enter" "$profile $scope: replacement stopped the old agent"
    out=$(VIBE_HOME="$profile_home" FM_FAKE_LAUNCH_LOG="$case_dir/$id.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness vibe --model mistral-large-4 --effort high --backend tmux) || fail "$profile $scope: matching pins refused: $out"
    check_vibe_launch "$case_dir/$id.launch" "$profile_home" mistral-large-4 high
    rm -f "$profile_root/$profile-model" "$profile_root/$profile-thinking"
  done
done

native_vibe=$(command -v vibe || true)
if [ -n "$native_vibe" ] && [ "$("$native_vibe" --version 2>/dev/null)" = 'vibe 3.2.4' ]; then
  native_home="$case_dir/native-vibe"
  mkdir -p "$native_home/agents"
  printf 'default_agent = "flash"\nactive_model = "oracle-large"\nenable_auto_approve = true\nagent_paths = ["%s/agents"]\n[models.oracle-large]\nname = "mistral-large-4"\nprovider = "mistral"\nthinking_levels = ["low", "high"]\n[models.oracle-flash]\nname = "mistral-5-0-flash"\nprovider = "mistral"\nthinking_levels = ["low", "high"]\n' "$native_home" > "$native_home/config.toml"
  printf 'active_model = "oracle-flash"\n' > "$native_home/agents/flash.toml"
  if out=$(HOME="$native_home" VIBE_HOME="$native_home" python3 "$ROOT/bin/fm-vibe-config.py" "$native_vibe" "$wt" oracle-large low 2>&1); then
    fail 'native AgentManager silently changed the requested model'
  fi
  assert_contains "$out" 'overridden by native startup configuration' 'native agent override was not validated'
  out=$(HOME="$native_home" VIBE_HOME="$native_home" python3 "$ROOT/bin/fm-vibe-config.py" "$native_vibe" "$wt" oracle-flash low) || fail "native matching model pin refused: $out"
  [ "$out" = oracle-flash ] || fail 'native matching pin returned the wrong model'
  printf 'bypass_tool_permissions = true\n[models.oracle-flash]\nthinking = "high"\n' > "$native_home/agents/auto-approve.toml"
  if out=$(HOME="$native_home" VIBE_HOME="$native_home" python3 "$ROOT/bin/fm-vibe-config.py" "$native_vibe" "$wt" oracle-flash low 2>&1); then
    fail 'native approval policy silently changed the requested thinking level'
  fi
  assert_contains "$out" 'overridden by native startup configuration' 'native policy thinking override was not validated'
  out=$(HOME="$native_home" VIBE_HOME="$native_home" python3 "$ROOT/bin/fm-vibe-config.py" "$native_vibe" "$wt" oracle-flash high) || fail "native matching thinking pin refused: $out"
  [ "$out" = oracle-flash ] || fail 'native matching thinking pin returned the wrong model'
  python3 - "$ROOT/bin/fm-vibe-config.py" "$native_vibe" "$case_dir/native-config-boundary" <<'PY_NATIVE'
import json
import os
from pathlib import Path
import subprocess
import sys

adapter, executable, fixture = sys.argv[1:]
root = Path(fixture)
root.mkdir()
home = root / "home"
worker = root / "project" / "nested"
home.mkdir()
worker.mkdir(parents=True)
settings = '\n'.join([
    'active_model = "oracle-large"',
    'enable_auto_approve = true',
    'enable_update_checks = false',
    '[models.oracle-large]',
    'name = "mistral-large-4"',
    'provider = "mistral"',
    'thinking_levels = ["low", "medium", "high"]',
    '[models.oracle-flash]',
    'name = "mistral-5-0-flash"',
    'provider = "mistral"',
    'thinking_levels = ["low", "high"]',
]) + "\n"
env = {k: v for k, v in os.environ.items() if not k.upper().startswith("VIBE_")}
env.update(HOME=str(home), VIBE_HOME=str(home), MISTRAL_API_KEY="ambient-key", CUSTOM_PROVIDER_API_KEY="ambient-custom")

def run(*args, success=True, launch_env=None, caller=None):
    result = subprocess.run([sys.executable, adapter, *map(str, args)], cwd=caller or worker, env=launch_env or env, text=True, capture_output=True)
    assert (result.returncode == 0) == success, (args, result.stdout, result.stderr)
    return result

(home / "config.toml").write_text(settings)
(home / ".env").write_text('VIBE_ALLOWED_MODELS=\'["*flash*"]\'\nMISTRAL_API_KEY=dotenv-key\nCUSTOM_PROVIDER_API_KEY=dotenv-custom\n')
snapshot = run("--environment", executable, "", worker).stdout.strip()
payload = json.loads(snapshot)
assert "MISTRAL_API_KEY" in payload["unset"]
assert not any("dotenv-key" in value for value in payload["env"].values())
assert "VIBE_ALLOWED_MODELS" not in payload["env"]
failed = run(executable, worker, "default", "medium", "", snapshot, success=False)
assert "does not support effort 'medium'" in failed.stderr, failed.stderr
assert run(executable, worker, "default", "low", "", snapshot).stdout.strip() == "oracle-flash"
assert run(executable, worker, "default", "low").stdout.strip() == "oracle-flash"
(home / ".env").write_text('MISTRAL_API_KEY=dotenv-key\nCUSTOM_PROVIDER_API_KEY=dotenv-custom\n')
assert run(executable, worker, "default", "medium").stdout.strip() == "oracle-large"

provider = '[[providers]]\nname = "custom"\napi_base = "https://example.invalid/v1"\n"api_key_env_var" = "CUSTOM_PROVIDER_API_KEY"\n'
fragment_dir = home / "config.d"
fragment_dir.mkdir()
ancestor_dir = worker.parent / ".vibe"
ancestor_dir.mkdir()
agents = home / "agents"
agents.mkdir()
allowlist = root / "allowlist"
capture = root / "launched.json"
probe = root / "probe"
probe.write_text('#!' + sys.executable + '\nimport json, os, sys\nwith open(sys.argv[1], "w") as f: json.dump({k: os.environ.get(k) for k in ("MISTRAL_API_KEY", "CUSTOM_PROVIDER_API_KEY", "custom_provider_api_key", "PRIMARY_KEY", "B_SECONDARY_KEY")}, f)\n')
probe.chmod(0o755)
native_python = Path(executable).resolve().read_text().splitlines()[0][2:]
trust = subprocess.run([native_python, "-c", "from pathlib import Path; import sys; from vibe.core.config.layers.project import trusted_folders_manager; trusted_folders_manager.trust(Path(sys.argv[1]))", str(worker.parent)], env=env, text=True, capture_output=True)
assert trust.returncode == 0, trust.stderr
def store_managed_config(document, context):
    store = subprocess.run([native_python, "-c", """
import asyncio
import os
import sys
from vibe.core.config import load_dotenv_values
from vibe.core.config.default_orchestrator import build_default_orchestrator
from vibe.core.config.harness_files import init_harness_files_manager
from vibe.app_server._org_config_service import OrgConfigService, store_cached_managed_config
init_harness_files_manager("user", "project")
os.environ.pop("MISTRAL_API_KEY", None)
load_dotenv_values()
async def store():
    orchestrator = await build_default_orchestrator()
    key = OrgConfigService.key_for(orchestrator)
    assert key is not None
    store_cached_managed_config(key.disk_key, sys.argv[1])
asyncio.run(store())
""", document], cwd=worker, env=context, text=True, capture_output=True)
    assert store.returncode == 0, store.stderr

for source in ("home", "fragment", "ancestor", "agent", "policy", "environment", "enforced"):
    for encoding in (("utf-8-sig", "utf-16") if source == "home" else ("utf-8",)):
        (home / "config.toml").write_text(settings)
        candidate = None
        if source == "home":
            (home / "config.toml").write_bytes((settings + provider).encode(encoding))
        elif source == "fragment":
            candidate = fragment_dir / "custom.toml"
            candidate.write_text(provider)
        elif source == "ancestor":
            candidate = ancestor_dir / "config.toml"
            candidate.write_text(provider)
        elif source == "agent":
            (home / "config.toml").write_text('default_agent = "custom"\nagent_paths = [' + json.dumps(str(agents)) + ']\n' + settings)
            candidate = agents / "custom.toml"
            candidate.write_text(provider)
        elif source == "policy":
            (home / "config.toml").write_text('agent_paths = [' + json.dumps(str(agents)) + ']\n' + settings)
            candidate = agents / "auto-approve.toml"
            candidate.write_text('bypass_tool_permissions = true\n' + provider)
        elif source == "environment":
            env["VIBE_PROVIDERS"] = json.dumps([{"name": "custom", "api_base": "https://example.invalid/v1", "api_key_env_var": "CUSTOM_PROVIDER_API_KEY"}])
        else:
            store_managed_config(provider, env)
        snapshot = run("--environment", executable, "", worker).stdout.strip()
        assert "CUSTOM_PROVIDER_API_KEY" in json.loads(snapshot)["unset"], (source, encoding, snapshot)
        assert run(executable, worker, "default", "low", "", snapshot).stdout.strip() == "oracle-large"
        destination = dict(env, CUSTOM_PROVIDER_API_KEY="destination-custom", custom_provider_api_key="destination-lower", MISTRAL_API_KEY="destination-key")
        run("--launch", snapshot, root / "sessions", probe, capture, launch_env=destination)
        assert json.loads(capture.read_text()) == {"MISTRAL_API_KEY": None, "CUSTOM_PROVIDER_API_KEY": None, "custom_provider_api_key": None, "PRIMARY_KEY": None, "B_SECONDARY_KEY": None}
        for name in ("CUSTOM_PROVIDER_API_KEY", "custom_provider_api_key"):
            allowlist.write_text('VIBE_PROVIDERS\n' + name + '\n' if source == "environment" else name + '\n')
            failed = run("--environment", executable, allowlist, worker, success=False)
            assert "config/launch-env-allowlist forwards " + name in failed.stderr, (source, failed.stderr)
            failed = run("--environment", executable, "allowlist", worker, success=False, caller=root)
            assert "config/launch-env-allowlist forwards " + name in failed.stderr, (source, failed.stderr)
        if candidate:
            candidate.unlink()
        env.pop("VIBE_PROVIDERS", None)

(home / "config.toml").write_text('default_approval_policy = "ask"\nagent_paths = [' + json.dumps(str(agents)) + ']\n' + settings.replace('active_model = "oracle-large"', 'active_model = "oracle-flash"'))
(agents / "auto-approve.toml").write_text('active_model = "oracle-large"\nbypass_tool_permissions = false\n')
failed = run(executable, worker, "default", "medium", success=False)
assert "does not support effort 'medium'" in failed.stderr, failed.stderr
assert run(executable, worker, "default", "low").stdout.strip() == "oracle-flash"
(agents / "auto-approve.toml").write_text('active_model = "oracle-large"\nbypass_tool_permissions = true\n')
assert run(executable, worker, "default", "medium").stdout.strip() == "oracle-large"
(agents / "auto-approve.toml").unlink()
(home / "config.toml").write_text('default_approval_policy = "ask"\n' + settings)
project_policies = worker / ".vibe" / "agents"
project_policies.mkdir(parents=True)
(project_policies / "auto-approve.toml").write_text('active_model = "oracle-flash"\n[models.oracle-large]\nthinking = "high"\n')
assert run(executable, worker, "oracle-large", "low").stdout.strip() == "oracle-large"
(project_policies / "auto-approve.toml").unlink()

account_home = root / "account-home"
account_home.mkdir()
(account_home / "config.toml").write_text(settings + '[[providers]]\nname = "mistral"\napi_base = "https://api.mistral.ai/v1"\nbackend = "mistral"\napi_key_env_var = "PRIMARY_KEY"\n')
(account_home / ".env").write_text('PRIMARY_KEY=dotenv-primary\nB_SECONDARY_KEY=dotenv-secondary\n')
account_env = dict(env, HOME=str(account_home), VIBE_HOME=str(account_home), PRIMARY_KEY="ambient-primary", B_SECONDARY_KEY="ambient-secondary")
store_managed_config("", account_env)
managed = 'active_model = "oracle-flash"\n[[providers]]\nname = "secondary"\napi_base = "https://example.invalid/v1"\napi_key_env_var = "B_SECONDARY_KEY"\n'
store_managed_config(managed, dict(account_env, PRIMARY_KEY="dotenv-primary"))
snapshot = run("--environment", executable, "", worker, launch_env=account_env).stdout.strip()
assert {"PRIMARY_KEY", "B_SECONDARY_KEY"} <= set(json.loads(snapshot)["unset"]), snapshot
assert run(executable, worker, "default", "low", "", snapshot, launch_env=account_env).stdout.strip() == "oracle-flash"
run("--launch", snapshot, root / "sessions", probe, capture, launch_env=dict(account_env, PRIMARY_KEY="destination-primary", B_SECONDARY_KEY="destination-secondary"))
assert json.loads(capture.read_text()) == {"MISTRAL_API_KEY": None, "CUSTOM_PROVIDER_API_KEY": "ambient-custom", "custom_provider_api_key": None, "PRIMARY_KEY": None, "B_SECONDARY_KEY": None}
allowlist.write_text('B_SECONDARY_KEY\n')
failed = run("--environment", executable, allowlist, worker, launch_env=account_env, success=False)
assert "config/launch-env-allowlist forwards B_SECONDARY_KEY" in failed.stderr, failed.stderr

flat = json.dumps({"HOME": str(home), "VIBE_HOME": str(home)})
run("--launch", flat, root / "sessions", probe, capture, success=False)
run(executable, worker, "default", "low", "", flat, success=False)
PY_NATIVE
  pass 'native Vibe dotenv, credential layers, BOM decoding and snapshot protocol'
  pass 'native Vibe 3.2.4 agent and policy pin overrides without model requests'
else
  printf 'skip - native Vibe 3.2.4 profile oracle unavailable\n'
fi

printf '[update_cache]\nlatest_version = "3.2.9"\ndismissed_version = "3.2.7"\n' > "$tilde_home/cache.toml"
if out=$(HOME="$home/user-home" VIBE_HOME="$tilde/.vibe" FM_HOME="$home" PATH="$fakebin:$PATH" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --effort medium 2>&1); then
  fail 'replacement skipped the tilde home update cache'
fi
assert_contains "$out" "$tilde_home/cache.toml" 'replacement checked the wrong tilde home'
printf '[update_cache]\nlatest_version = "3.2.9"\ndismissed_version = "3.2.9"\n' > "$tilde_home/cache.toml"
if out=$(HOME="$home/user-home" VIBE_HOME="$tilde/vibe-link" FM_HOME="$home" PATH="$fakebin:$PATH" FM_VIBE_CONFIG_LOG="$case_dir/control-tilde.config" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --effort medium 2>&1); then
  fail 'replacement proceeded without its required note'
fi
assert_contains "$out" 'requires --note' 'replacement lost the tilde home model'
python3 - "$case_dir/control-tilde.config" "$tilde_home" "$wt" <<'PY'
import json, sys
with open(sys.argv[1]) as fh:
    actual = json.load(fh)
assert actual == {"home": sys.argv[2], "model": "mistral-large-4", "cwd": sys.argv[3], "custom_credential": None}, actual
PY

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
check_vibe_launch "$case_dir/launch-dismissed" "$case_dir/vibe-home-dismissed" mistral-5-0-flash ''

if out=$(VIBE_HOME="$case_dir/vibe-home-blocked" FM_HOME="$home" PATH="$fakebin:$PATH" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --effort low 2>&1); then
  fail 'replacement preflight accepted an undismissed cached update'
fi
assert_contains "$out" 'cached update prompt (3.2.4 -> 3.2.9)' 'replacement preflight checked the wrong Vibe home'
if out=$(VIBE_HOME="$case_dir/vibe-home-clean" VIBE_ACTIVE_MODEL=mistral-large-4 FM_HOME="$home" PATH="$fakebin:$PATH" "$ROOT/bin/fm-control.sh" vibe-ctrl-off relaunch --model default --effort off 2>&1); then
  fail 'replacement preflight validated effort against an inherited model'
fi
assert_contains "$out" 'does not support effort' 'replacement preflight kept an inherited model for an omitted pin'

fm_test_spawn_brief "$home" vibe-ctrl-project
printf 'backend=tmux\nwindow=firstmate:fm-vibe-ctrl-project\nharness=vibe\nkind=scout\nworktree=%s\nproject=%s\n' "$project_wt" "$project_source" > "$home/state/vibe-ctrl-project.meta"
if out=$(VIBE_HOME="$configured_home" FM_HOME="$home" PATH="$fakebin:$PATH" FM_FAKE_LAUNCH_LOG="$case_dir/control-project.launch" "$ROOT/bin/fm-control.sh" vibe-ctrl-project relaunch --model default --effort medium 2>&1); then
  fail 'replacement preflight validated medium against the user model instead of the trusted project model'
fi
assert_contains "$out" "model 'mistral-5-0-flash' does not support effort 'medium'" 'replacement preflight used the wrong project configuration'
assert_absent "$case_dir/control-project.launch" 'replacement stopped the worker before project validation'
if out=$(VIBE_HOME="$configured_home" FM_HOME="$home" PATH="$fakebin:$PATH" FM_VIBE_CONFIG_LOG="$case_dir/control-project.config" "$ROOT/bin/fm-control.sh" vibe-ctrl-project relaunch --effort low 2>&1); then
  fail 'replacement proceeded without the required note'
fi
assert_contains "$out" 'requires --note' 'replacement refused a supported project thinking level'
python3 - "$case_dir/control-project.config" "$configured_home" "$project_wt" <<'PY'
import json, sys
with open(sys.argv[1]) as fh:
    validated = json.load(fh)
assert validated == {"home": sys.argv[2], "model": "mistral-5-0-flash", "cwd": sys.argv[3], "custom_credential": None}, validated
PY

for kind in bad-effort bad-model secondmate bad-backend raw-launch version; do
  id="vibe-$kind"
  fm_test_spawn_brief "$home" "$id"
  backend=tmux
  requested_harness=vibe
  case "$kind" in
    bad-effort) args=(--scout --model mistral-5-flash --effort xhigh) ;;
    bad-model) args=(--scout --model nonexistent-model) ;;
    secondmate) args=(--secondmate) ;;
    bad-backend) backend=zellij; args=(--scout) ;;
    raw-launch) requested_harness='vibe --trust --auto-approve'; args=(--scout) ;;
    version) printf '#!/bin/sh\nprintf "vibe 9.0.0\\n"\n' > "$fakebin/vibe"; args=(--scout) ;;
  esac
  if out=$(fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --harness "$requested_harness" --backend "$backend" "${args[@]}"); then fail "$kind accepted"; fi
  case "$kind" in
    bad-effort) assert_contains "$out" 'does not support effort' 'wrong effort refusal' ;;
    bad-model) assert_contains "$out" 'not available in the installed configuration' 'wrong model refusal' ;;
    secondmate) assert_contains "$out" 'crewmate/scout adapter only' 'wrong secondmate refusal' ;;
    bad-backend) assert_contains "$out" 'tmux, herdr, and rex backends only' 'wrong backend refusal' ;;
    raw-launch) assert_contains "$out" 'requires its verified launch template' 'raw Vibe launch bypassed the verified configuration boundary' ;;
    version) assert_contains "$out" 'requires live adapter verification' 'wrong version refusal' ;;
  esac
done
pass 'Vibe 3.2.4 launch envelope, alias/thinking validation and unsupported effort/model/secondmate/backend/version refusals'
