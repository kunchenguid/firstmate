#!/usr/bin/env python3
"""Validate a Vibe 3.2.4 model and thinking-level pin using its config loader.

Usage: fm-vibe-config.py <vibe-executable> <worktree> <model-alias-or-default> [effort-or-default] [launch-env-allowlist] [configuration-json]
       fm-vibe-config.py --check-update-modal <installed-version>
       fm-vibe-config.py --home
       fm-vibe-config.py --environment <vibe-executable> [launch-env-allowlist] [worktree]
       fm-vibe-config.py --launch <configuration-json> <sessions-dir> <vibe-executable> [args...]
Validation prints the canonical Vibe model alias only after both pins resolve cleanly.
The packaged Python entrypoint is required; validation prints no configuration
or credential. --environment emits non-secret configuration (env bindings plus
credential env-var names to unset) for the private launch file.
Validation and launch must use the same absolute VIBE_HOME (default ~/.vibe),
worker directory, and invocation-only project trust so project defaults cannot
change the model after an effort pin was accepted.
Adapter-owned home, update checks, and journal location are bound explicitly.
Ambient MISTRAL_API_KEY and any provider api_key_env_var configured in
Vibe's native startup configuration layers are unset
in both preflight and launch so Vibe reads credentials deterministically from
$VIBE_HOME/.env (or its OAuth store) without caller-vs-pane divergence.
Other VIBE_* settings follow the worker launch environment policy.
Every explicit effort, including off, must belong to the resolved model's
thinking_levels; default leaves Vibe's configured thinking level unchanged.
"""
import asyncio
import contextlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys

_ENV_NAME_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


class ValidationError(ValueError):
    """Actionable model or effort pin refusal."""


def _version_tuple(raw):
    parts = re.findall(r"\d+", str(raw))
    return tuple(int(p) for p in parts) if parts else ()


def _read_update_cache(cache_path):
    in_section = False
    values = {}
    for raw in cache_path.read_text(errors="replace").splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            in_section = line[1:-1].strip() == "update_cache"
            continue
        if not in_section or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        if key in ("latest_version", "dismissed_version"):
            values[key] = val.strip()
    return values


def vibe_home():
    return Path(os.environ.get("VIBE_HOME") or (Path.home() / ".vibe")).expanduser().resolve()


def _add_credential_var(names, value, source):
    if value is None:
        return
    if not isinstance(value, str):
        raise ValidationError(f"error: Vibe {source} has a non-string api_key_env_var")
    var = value.strip()
    if not var:
        return
    if _ENV_NAME_RE.fullmatch(var) is None:
        raise ValidationError(f"error: Vibe {source} has an invalid api_key_env_var name '{var}'")
    names.add(var)


def credential_vars(orchestrator):
    names = {"MISTRAL_API_KEY"}
    for provider in orchestrator.config.providers:
        _add_credential_var(names, provider.api_key_env_var, "startup configuration")
    for layer in orchestrator.layers:
        data = layer.cached_data
        if data is None:
            continue
        for document in layer.merge_documents(data.model_dump()):
            for provider in document.get("providers", []):
                _add_credential_var(names, provider.get("api_key_env_var"), "startup configuration")
    return sorted(names)


async def discover_credential_vars():
    orchestrator, _ = await startup_configuration()
    return credential_vars(orchestrator)


def read_configuration(raw):
    data = json.loads(raw)
    if not isinstance(data, dict):
        raise ValueError("invalid Vibe launch configuration")
    if set(data.keys()) != {"env", "unset"}:
        raise ValueError("invalid Vibe launch configuration")
    env_map = data["env"]
    unset_list = data["unset"]
    if not isinstance(env_map, dict) or not {"HOME", "VIBE_HOME"} <= env_map.keys() or any(
        not isinstance(key, str) or not isinstance(value, str)
        or (key != "HOME" and not key.upper().startswith("VIBE_"))
        for key, value in env_map.items()
    ):
        raise ValueError("invalid Vibe launch configuration")
    if not isinstance(unset_list, list) or any(
        not isinstance(name, str) or _ENV_NAME_RE.fullmatch(name) is None
        for name in unset_list
    ):
        raise ValueError("invalid Vibe launch configuration")
    return {"env": env_map, "unset": sorted({*unset_list, "MISTRAL_API_KEY"})}


def vibe_environment(home, sessions_dir="", allowlist=None, configuration=None):
    env = dict(os.environ)
    unset_upper = {"MISTRAL_API_KEY"}
    if configuration is not None:
        unset_upper.update(name.upper() for name in configuration["unset"])
        env = {key: value for key, value in env.items() if key != "HOME" and not key.upper().startswith("VIBE_")}
        env.update(configuration["env"])
    if allowlist:
        path = Path(allowlist)
        if not path.is_file():
            raise ValidationError("error: config/launch-env-allowlist must be a readable regular file")
        with path.open(encoding="utf-8", newline="") as stream:
            names = [name for name in stream.read().split("\n") if name and not name.startswith("#")]
        if any(_ENV_NAME_RE.fullmatch(name) is None for name in names):
            raise ValidationError("error: config/launch-env-allowlist must contain one environment name per line, blank lines, or # comments")
        retained = {"HOME", "PATH", *names}
        env = {key: value for key, value in env.items() if key in retained}
        forbidden = [name for name in names if name.upper() in unset_upper]
        refuse_credential_forwarding(forbidden)
    owned = {"VIBE_HOME", "VIBE_ACTIVE_MODEL", "VIBE_ENABLE_UPDATE_CHECKS", "VIBE_SESSION_LOGGING__SAVE_DIR"}
    env = {
        key: value for key, value in env.items()
        if key.upper() not in owned and key.upper() not in unset_upper
    }
    env["VIBE_HOME"] = str(home)
    env.setdefault("HOME", str(Path.home()))
    env["VIBE_ENABLE_UPDATE_CHECKS"] = "false"
    if sessions_dir:
        env["VIBE_SESSION_LOGGING__SAVE_DIR"] = sessions_dir
    return env


def check_update_modal(installed_version):
    cache_path = vibe_home() / "cache.toml"
    if not cache_path.is_file():
        return 0
    try:
        update_cache = _read_update_cache(cache_path)
    except OSError:
        return 0
    latest = update_cache.get("latest_version", "")
    dismissed = update_cache.get("dismissed_version", "")
    if not latest or dismissed == latest:
        return 0
    cur_t = _version_tuple(installed_version)
    lat_t = _version_tuple(latest)
    if cur_t and lat_t and lat_t > cur_t:
        print(
            f"error: Vibe {installed_version} has a cached update prompt ({installed_version} -> {latest}) "
            f"in {cache_path} that blocks unattended startup; run 'vibe' once and choose "
            "'Continue with current version' before spawning",
            file=sys.stderr,
        )
        return 1
    return 0


async def startup_configuration(alias="", effort=""):
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        from vibe.app_server._auto_approve_option import resolve_start_auto_approve
        from vibe.app_server._cached_layers import apply_cached_layers
        from vibe.app_server._model_catalog_service import ModelCatalogService
        from vibe.app_server._org_config_service import OrgConfigService
        from vibe.app_server._session_model import set_session_active_model_override, set_session_reasoning_effort_override
        from vibe.app_server.protocol import SessionOptions
        from vibe.core.agents.manager import AgentManager
        from vibe.core.config import load_dotenv_values
        from vibe.core.config.default_orchestrator import build_default_orchestrator
        from vibe.core.config.harness_files import get_harness_files_manager, init_harness_files_manager

        load_dotenv_values()
        init_harness_files_manager("user", "project")
        manager = get_harness_files_manager().for_session(Path.cwd()).trusting(Path.cwd())
        orchestrator = await build_default_orchestrator(harness_files=manager)
        base_credentials = {name.upper() for name in credential_vars(orchestrator)}
        for name in list(os.environ):
            if name.upper() in base_credentials:
                del os.environ[name]
        load_dotenv_values()
        await apply_cached_layers(
            orchestrator,
            OrgConfigService(),
            model_catalog=ModelCatalogService(),
        )
        requested_model = ""
        if alias and alias != "default":
            requested_model = orchestrator.config.resolve_model_name(alias)
            failures = await set_session_active_model_override(orchestrator, alias, reason="worker model pin")
            if failures:
                raise ValidationError(f"error: Vibe model '{alias}' is not available in the installed configuration; refusing fallback")
        agents = await asyncio.to_thread(AgentManager, orchestrator.copy(), harness_files=manager)
        options = resolve_start_auto_approve(SessionOptions(auto_approve=True), agents)
        await asyncio.to_thread(AgentManager, orchestrator, harness_files=manager, initial_policy=options.approval_policy)
        if effort and effort != "default":
            failures = await set_session_reasoning_effort_override(orchestrator, effort.strip().lower(), reason="worker thinking pin")
            if failures:
                raise ValidationError(f"error: Vibe effort '{effort}' could not be applied to the native startup configuration")

    return orchestrator, requested_model


async def validate(alias, effort):
    orchestrator, requested_model = await startup_configuration(alias, effort)
    config = orchestrator.config
    model = config.get_active_model()

    if alias and alias != "default":
        if config.active_model != model.alias:
            raise ValidationError(
                f"error: Vibe model '{alias}' is not available in the installed configuration; refusing fallback"
            )
        if requested_model != model.alias:
            raise ValidationError(
                f"error: Vibe model '{alias}' is overridden by native startup configuration (effective: '{model.alias}'); refusing fallback"
            )

    if effort and effort != "default":
        levels = [str(level).strip().lower() for level in (getattr(model, "thinking_levels", None) or ())]
        requested = effort.strip().lower()
        if not requested or requested not in levels:
            supported = ", ".join(levels) if levels else "none"
            raise ValidationError(
                f"error: Vibe model '{model.alias}' does not support effort '{effort}' (supported: {supported})"
            )
        if model.thinking != requested:
            raise ValidationError(
                f"error: Vibe effort '{effort}' is overridden by native startup configuration (effective: '{model.thinking}')"
            )

    print(model.alias)


def refuse_credential_forwarding(names):
    if names:
        joined = ", ".join(names)
        raise ValidationError(
            f"error: vibe cannot launch when config/launch-env-allowlist forwards {joined}; "
            "Vibe reads credentials from $VIBE_HOME/.env so preflight and execution match"
        )


def packaged_interpreter(executable):
    with Path(executable).resolve().open() as entry:
        shebang = entry.readline().strip()
    interpreter = shebang.removeprefix("#!")
    if not shebang.startswith("#!/") or not Path(interpreter).is_file():
        raise ValueError("not a packaged Python entrypoint")
    return interpreter


def installed_command(interpreter, worktree, args, env):
    result = subprocess.run(
        [interpreter, str(Path(__file__).resolve()), *args],
        cwd=worktree,
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    if result.returncode:
        msg = result.stderr.strip().splitlines()[-1] if result.stderr.strip() else ""
        if msg.startswith("error: "):
            raise ValidationError(msg)
        raise ValueError("installed config loader failed")
    return result.stdout.strip()


def main():
    if sys.argv[1:] == ["--home"]:
        print(vibe_home())
        return 0
    if sys.argv[1:2] == ["--environment"]:
        try:
            executable = sys.argv[2]
            allowlist = str(Path(sys.argv[3]).absolute()) if len(sys.argv) > 3 and sys.argv[3] else ""
            worktree = sys.argv[4] if len(sys.argv) > 4 else str(Path.cwd())
            env = dict(os.environ, VIBE_HOME=str(vibe_home()))
            payload = installed_command(
                packaged_interpreter(executable), worktree, ["--installed-environment", allowlist], env,
            )
            print(json.dumps(read_configuration(payload), sort_keys=True))
        except ValidationError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        except (IndexError, OSError, ValueError, subprocess.SubprocessError):
            print("error: Vibe launch configuration could not be bound with its installed Python config loader", file=sys.stderr)
            return 1
        return 0
    if sys.argv[1:2] == ["--installed-environment"]:
        try:
            allowlist = sys.argv[2] if len(sys.argv) > 2 else ""
            env = vibe_environment(vibe_home(), allowlist=allowlist)
            os.environ.clear()
            os.environ.update(env)
            unset = asyncio.run(discover_credential_vars())
            cred_upper = {name.upper() for name in unset}
            if allowlist:
                with Path(allowlist).open(encoding="utf-8", newline="") as stream:
                    names = stream.read().split("\n")
                refuse_credential_forwarding([name for name in names if name.upper() in cred_upper])
            payload = {
                "env": {key: value for key, value in env.items() if (key == "HOME" or key.upper().startswith("VIBE_")) and key.upper() not in cred_upper},
                "unset": unset,
            }
            print(json.dumps(payload, sort_keys=True))
        except ValidationError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        except Exception:
            print("error: Vibe launch configuration could not be bound with its installed Python config loader", file=sys.stderr)
            return 1
        return 0
    if sys.argv[1:2] == ["--launch"]:
        if len(sys.argv) < 5:
            print("usage: fm-vibe-config.py --launch <configuration-json> <sessions-dir> <vibe-executable> [args...]", file=sys.stderr)
            return 2
        raw_configuration, sessions_dir, executable = sys.argv[2:5]
        configuration = read_configuration(raw_configuration)
        os.execve(
            executable,
            sys.argv[4:],
            vibe_environment(configuration["env"]["VIBE_HOME"], sessions_dir=sessions_dir, configuration=configuration),
        )
    if len(sys.argv) < 3 or (sys.argv[1] not in ("--installed", "--check-update-modal") and len(sys.argv) < 4):
        print(
            "usage: fm-vibe-config.py <vibe-executable> <worktree> <model-alias-or-default> [effort-or-default] [launch-env-allowlist] [configuration-json]",
            file=sys.stderr,
        )
        return 2
    if sys.argv[1] == "--check-update-modal":
        return check_update_modal(sys.argv[2])
    if sys.argv[1] == "--installed":
        alias = sys.argv[2]
        effort = sys.argv[3] if len(sys.argv) > 3 else ""
        try:
            asyncio.run(validate(alias, effort))
        except ValidationError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        except Exception:
            print(
                "error: Vibe model pin could not be verified with its installed Python config loader; refusing fallback",
                file=sys.stderr,
            )
            return 1
        return 0

    executable = sys.argv[1]
    worktree = sys.argv[2]
    alias = sys.argv[3]
    effort = sys.argv[4] if len(sys.argv) > 4 else ""
    allowlist = str(Path(sys.argv[5]).absolute()) if len(sys.argv) > 5 and sys.argv[5] else None
    try:
        interpreter = packaged_interpreter(executable)
        if len(sys.argv) > 6:
            configuration = read_configuration(sys.argv[6])
        else:
            configuration = read_configuration(installed_command(
                interpreter, worktree, ["--installed-environment", allowlist or ""],
                dict(os.environ, VIBE_HOME=str(vibe_home())),
            ))
        env = vibe_environment(configuration["env"]["VIBE_HOME"], allowlist=allowlist, configuration=configuration)
        output = installed_command(
            interpreter, worktree, ["--installed", alias or "default", effort or "default"], env,
        )
        lines = output.splitlines()
        if len(lines) != 1 or not lines[0].strip():
            raise ValueError("unexpected loader output")
        print(lines[0].strip())
        return 0
    except ValidationError as exc:
        print(str(exc), file=sys.stderr)
        return 1
    except (OSError, ValueError, subprocess.SubprocessError):
        print(
            "error: Vibe model pin could not be verified with its installed Python config loader; refusing fallback",
            file=sys.stderr,
        )
        return 1


if __name__ == "__main__":
    sys.exit(main())
