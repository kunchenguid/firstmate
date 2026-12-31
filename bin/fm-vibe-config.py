#!/usr/bin/env python3
"""Validate a Vibe 3.2.4 model and thinking-level pin using its config loader.

Usage: fm-vibe-config.py <vibe-executable> <worktree> <model-alias-or-default> [effort-or-default] [launch-env-allowlist] [configuration-json]
       fm-vibe-config.py --check-update-modal <installed-version>
       fm-vibe-config.py --home
       fm-vibe-config.py --environment [launch-env-allowlist]
       fm-vibe-config.py --launch <configuration-json> <sessions-dir> <vibe-executable> [args...]
Validation prints the canonical Vibe model alias only after both pins resolve cleanly.
The packaged Python entrypoint is required; validation prints no configuration
or credential. --environment emits configuration for the private launch file.
Validation and launch must use the same absolute VIBE_HOME (default ~/.vibe),
worker directory, and invocation-only project trust so project defaults cannot
change the model after an effort pin was accepted.
Adapter-owned home, update checks, and journal location are bound explicitly.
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


def read_configuration(raw):
    data = json.loads(raw)
    if not isinstance(data, dict) or not {"HOME", "VIBE_HOME"} <= data.keys() or any(
        not isinstance(key, str) or not isinstance(value, str)
        or (key != "HOME" and not key.upper().startswith("VIBE_"))
        for key, value in data.items()
    ):
        raise ValueError("invalid Vibe launch configuration")
    return data


def vibe_environment(home, sessions_dir="", allowlist=None, configuration=None):
    env = dict(os.environ)
    if configuration is not None:
        env = {key: value for key, value in env.items() if key != "HOME" and not key.upper().startswith("VIBE_")}
        env.update(configuration)
    if allowlist:
        path = Path(allowlist)
        if not path.is_file():
            raise ValidationError("error: config/launch-env-allowlist must be a readable regular file")
        with path.open(encoding="utf-8", newline="") as stream:
            names = [name for name in stream.read().split("\n") if name and not name.startswith("#")]
        if any(re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name) is None for name in names):
            raise ValidationError("error: config/launch-env-allowlist must contain one environment name per line, blank lines, or # comments")
        forbidden = [name for name in names if name.upper() == "MISTRAL_API_KEY" or name.upper().startswith("VIBE_")]
        if forbidden:
            joined = ", ".join(forbidden)
            raise ValidationError(
                f"error: vibe cannot launch when config/launch-env-allowlist forwards {joined}; "
                "destination-pane Vibe credentials and VIBE_* overrides cannot be verified before launch"
            )
        retained = {"HOME", "PATH", *names}
        env = {key: value for key, value in env.items() if key in retained}
    owned = {"VIBE_HOME", "VIBE_ACTIVE_MODEL", "VIBE_ENABLE_UPDATE_CHECKS", "VIBE_SESSION_LOGGING__SAVE_DIR"}
    env = {key: value for key, value in env.items() if key.upper() not in owned}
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


async def validate(alias, effort):
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        from vibe.app_server._cached_layers import apply_cached_layers
        from vibe.app_server._model_catalog_service import ModelCatalogService
        from vibe.app_server._org_config_service import OrgConfigService
        from vibe.app_server._session_model import set_session_active_model_override, set_session_reasoning_effort_override
        from vibe.core.agents.manager import AgentManager
        from vibe.core.config.default_orchestrator import build_default_orchestrator
        from vibe.core.config.harness_files import get_harness_files_manager, init_harness_files_manager

        init_harness_files_manager("user", "project")
        manager = get_harness_files_manager().for_session(Path.cwd()).trusting(Path.cwd())
        orchestrator = await build_default_orchestrator(harness_files=manager)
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
        await asyncio.to_thread(AgentManager, orchestrator, harness_files=manager, initial_policy="auto-approve")
        if effort and effort != "default":
            failures = await set_session_reasoning_effort_override(orchestrator, effort.strip().lower(), reason="worker thinking pin")
            if failures:
                raise ValidationError(f"error: Vibe effort '{effort}' could not be applied to the native startup configuration")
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


def main():
    if sys.argv[1:] == ["--home"]:
        print(vibe_home())
        return 0
    if sys.argv[1:2] == ["--environment"]:
        try:
            env = vibe_environment(vibe_home(), allowlist=sys.argv[2] if len(sys.argv) > 2 else None)
            print(json.dumps({key: value for key, value in env.items() if key == "HOME" or key.upper().startswith("VIBE_")}, sort_keys=True))
        except ValidationError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        except (OSError, ValueError):
            print("error: Vibe launch configuration could not be bound", file=sys.stderr)
            return 1
        return 0
    if sys.argv[1:2] == ["--launch"]:
        if len(sys.argv) < 5:
            print("usage: fm-vibe-config.py --launch <configuration-json> <sessions-dir> <vibe-executable> [args...]", file=sys.stderr)
            return 2
        raw_configuration, sessions_dir, executable = sys.argv[2:5]
        configuration = read_configuration(raw_configuration)
        os.execve(executable, sys.argv[4:], vibe_environment(configuration["VIBE_HOME"], sessions_dir=sessions_dir, configuration=configuration))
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
            env = vibe_environment(vibe_home())
            os.environ.clear()
            os.environ.update(env)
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
    allowlist = sys.argv[5] if len(sys.argv) > 5 else None
    try:
        with Path(executable).resolve().open() as entry:
            shebang = entry.readline().strip()
        interpreter = shebang.removeprefix("#!")
        if not shebang.startswith("#!/") or not Path(interpreter).is_file():
            raise ValueError("not a packaged Python entrypoint")
        configuration = read_configuration(sys.argv[6]) if len(sys.argv) > 6 else None
        home = configuration["VIBE_HOME"] if configuration is not None else vibe_home()
        env = vibe_environment(home, allowlist=allowlist, configuration=configuration)
        result = subprocess.run(
            [interpreter, str(Path(__file__).resolve()), "--installed", alias or "default", effort or "default"],
            cwd=worktree,
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        if result.returncode:
            msg = result.stderr.strip().splitlines()[-1] if result.stderr.strip() else ""
            if msg.startswith("error: "):
                print(msg, file=sys.stderr)
                return 1
            raise ValueError("validation failed")
        lines = result.stdout.splitlines()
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
