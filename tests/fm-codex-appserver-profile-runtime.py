"""Check the real launcher handshake and offline commands without a model turn."""
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "bin"))
Adapter = runpy.run_path(str(ROOT / "bin/fm-codex-appserver.py"))["Adapter"]


def git(cwd, *args):
    return subprocess.check_output(["git", "-C", cwd, *args], text=True).strip()


class RuntimeProbe(Adapter):
    def __init__(self, state, task, gen, data, commands, read_paths, shell_environment):
        super().__init__(state, task, gen, data)
        self.commands = commands
        self.read_paths = read_paths
        self.shell_environment = shell_environment
        self.started = False

    def rpc(self, method, params, timeout=30):
        if method == "thread/start":
            reply = super().rpc(method, params, timeout)
            self.request = params
            self.thread_reply = reply
            return reply
        if method != "turn/start":
            return super().rpc(method, params, timeout)

        self.started = True
        reply = self.thread_reply
        print("Negotiated:", json.dumps({key: reply[key] for key in (
            "activePermissionProfile", "cwd", "runtimeWorkspaceRoots", "approvalPolicy")}), flush=True)
        self.check_retained_selector()
        self.command_checks()
        # Stop at the launcher's turn boundary. Never send turn/start to Codex.
        self.stopping = True
        return {"turn": {"id": "unsent"}}

    def check_retained_selector(self):
        # Replay the session flags without the typed profile selector, which
        # Codex's retained config rebuild does not carry forward.
        params = {**self.request, "config": dict(self.request["config"])}
        profile = params.pop("permissions")
        selector = params["config"].pop("default_permissions")
        assert selector == profile
        try:
            super().rpc("thread/start", params)
        except ValueError as exc:
            assert "does not set `default_permissions`" in str(exc), exc
            print("Selector omission reproduced:", exc, flush=True)
        else:
            raise AssertionError("Codex accepted the profile catalog without a selector")
        params["config"]["default_permissions"] = selector
        reply = super().rpc("thread/start", params)
        assert reply["activePermissionProfile"] == self.thread_reply["activePermissionProfile"], reply
        for key in ("cwd", "runtimeWorkspaceRoots", "approvalPolicy"):
            assert reply[key] == self.thread_reply[key], reply
        print("Session flags alone select the expected profile", flush=True)

    def command_checks(self):
        profile = self.request["permissions"]
        cwd = self.request["cwd"]
        config = Path(os.environ["CODEX_HOME"]) / "config.toml"
        original = config.read_text()
        # command/exec reloads configuration and does not inherit a thread's overrides.
        filesystem = self.request["config"]["permissions." + profile]["filesystem"]
        assert {path for path, access in filesystem.items() if access == "read"} == {
            ":minimal", *self.read_paths}
        content = original + f"\n[permissions.{profile}.network]\nenabled = false\n"
        content += f"\n[permissions.{profile}.filesystem]\n"
        for path, access in filesystem.items():
            if isinstance(access, dict):
                values = ", ".join(f"{json.dumps(key)} = {json.dumps(value)}"
                                   for key, value in access.items())
                content += f"{json.dumps(path)} = {{ {values} }}\n"
            else:
                content += f"{json.dumps(path)} = {json.dumps(access)}\n"
        content += "\n[shell_environment_policy.set]\n"
        for key, value in self.shell_environment.items():
            content += f"{json.dumps(key)} = {json.dumps(value)}\n"
        config.write_text(content)
        for name, (argv, expected) in self.commands.items():
            result = super().rpc("command/exec", {
                "command": argv, "cwd": cwd, "permissionProfile": profile, "timeoutMs": 15000})
            print(f"{name}: {json.dumps(result)}", flush=True)
            assert result["exitCode"] == 0 and expected in result["stdout"], result


def seed_dependency(work, store, node, pnpm, pnpm_version="10.26.2"):
    archive = io.BytesIO()
    with tarfile.open(fileobj=archive, mode="w:gz") as package:
        for name, content in (
            ("package.json", b'{"name":"probe-dependency","version":"1.0.0","main":"index.js"}'),
            ("index.js", b"module.exports = 42;"),
        ):
            entry = tarfile.TarInfo(f"package/{name}")
            entry.size = len(content)
            package.addfile(entry, io.BytesIO(content))
    tarball = archive.getvalue()
    integrity = "sha512-" + base64.b64encode(hashlib.sha512(tarball).digest()).decode()
    setup = work.parent / "seed"
    setup.mkdir()
    (setup / "package.json").write_text(json.dumps({
        "name": "probe", "private": True, "packageManager": "pnpm@" + pnpm_version,
        "dependencies": {"probe-dependency": "1.0.0"},
    }))

    class Registry(BaseHTTPRequestHandler):
        def do_GET(self):
            payload = tarball if self.path == "/fixture.tgz" else metadata
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *_args):
            pass

    with HTTPServer(("127.0.0.1", 0), Registry) as registry:
        url = f"http://127.0.0.1:{registry.server_port}"
        metadata = json.dumps({"name": "probe-dependency", "dist-tags": {"latest": "1.0.0"},
          "time": {"1.0.0": "2020-01-01T00:00:00.000Z"}, "versions": {
            "1.0.0": {"name": "probe-dependency", "version": "1.0.0",
                      "dist": {"tarball": url + "/fixture.tgz", "integrity": integrity}},
        }}).encode()
        threading.Thread(target=registry.serve_forever, daemon=True).start()
        try:
            args = [node, pnpm, "install", "--ignore-scripts", "--registry", url, "--store-dir", store]
            subprocess.run(args, cwd=setup, check=True, timeout=30)
        finally:
            registry.shutdown()
    for name in ("package.json", "pnpm-lock.yaml"):
        shutil.copyfile(setup / name, work / name)
    store_path = subprocess.check_output([node, pnpm, "store", "path", "--store-dir", store],
                                        cwd=setup, text=True).strip()
    return Path(store_path).resolve()


def main(codex, node, pnpm, bun, *read_roots):
    pnpm_version = os.environ.get("FM_PNPM_VERSION", "10.26.2")
    source_corepack = Path(os.environ.get("COREPACK_HOME") or Path.home()/".cache/node/corepack").resolve()
    corepack_shim = Path(os.environ.get("FM_COREPACK_SHIM") or shutil.which("pnpm")).resolve(strict=True)
    codex, node, pnpm = (Path(arg).resolve(strict=True) for arg in (codex, node, pnpm))
    bun = None if bun == "-" else Path(bun).resolve(strict=True)
    assert os.geteuid() != 0 and codex.name == "codex"
    read_roots = [str(Path(path).resolve(strict=True)) for path in read_roots]
    with tempfile.TemporaryDirectory(prefix="fm-profile-", dir="/var/tmp") as directory:
        root = Path(directory)
        home = root / "home"
        supervisor = root / "supervisor"
        config = supervisor / "config"
        config.mkdir(parents=True)
        launchers = root / "launchers"
        launchers.mkdir()
        corepack_home = root / "corepack-cache"
        manager_source = source_corepack / "v1/pnpm" / pnpm_version
        shutil.copytree(manager_source, corepack_home / "v1/pnpm" / pnpm_version,
                        copy_function=shutil.copy2)
        (launchers / "pnpm").symlink_to(corepack_shim)
        codex_home = home / ".codex"
        codex_home.mkdir(parents=True)
        (codex_home / "config.toml").write_text(
            'approval_policy = "never"\nweb_search = "disabled"\ncheck_for_update_on_startup = false\n'
            'openai_base_url = "http://127.0.0.1:1/v1"\n'
            '[features]\nplugins = false\napps = false\n')
        os.environ.clear()
        tool_path = [str(codex.parent), str(node.parent), str(launchers)]
        if bun:
            tool_path.append(str(bun.parent))
        tool_path.extend(("/usr/bin", "/bin"))
        os.environ.update(
            HOME=str(home), FM_HOME=str(supervisor), CODEX_HOME=str(codex_home),
            PATH=":".join(tool_path),
            LANG="C.UTF-8", CI="true", PYTHONDONTWRITEBYTECODE="1",
            GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
            GIT_AUTHOR_NAME="Synthetic", GIT_AUTHOR_EMAIL="test@example.invalid",
            GIT_COMMITTER_NAME="Synthetic", GIT_COMMITTER_EMAIL="test@example.invalid",
        )
        os.environ["COREPACK_HOME"] = str(corepack_home)
        os.environ["COREPACK_ENABLE_NETWORK"] = "0"
        assert subprocess.check_output([codex, "--version"], text=True).strip() == "codex-cli 0.163.0"
        repo, work, state, data = (root / name for name in ("repo", "work.tree", "s", "data"))
        for path in (repo, state, data):
            path.mkdir()
        git(repo, "init", "-q", "-b", "main")
        (repo / "input.txt").write_text("synthetic input\n")
        store = seed_dependency(repo, home / ".local" / "share" / "pnpm" / "store",
                                node, pnpm, pnpm_version)
        tool_reads = [str(codex), str(launchers), str(corepack_shim.parent.parent), *read_roots]
        (config / "codex-appserver-tools.json").write_text(json.dumps({
            "read_paths": tool_reads, "corepack_home": str(corepack_home),
            "pnpm_stores": {str(repo): str(store)},
        }))
        git(repo, "add", "input.txt", "package.json", "pnpm-lock.yaml")
        git(repo, "commit", "-qm", "Seed synthetic repository")
        git(repo, "worktree", "add", "-qb", "task", str(work))
        original_head = git(repo, "rev-parse", "task")
        task, gen = "probe-" + uuid.uuid4().hex[:10], "gen"
        (state / (task + ".busy-gen")).write_text(gen)
        (state / (task + ".meta")).write_text(
            f"busy_gen={gen}\ncodex_transport=appserver\nkind=ship\nbranch=task\nproject={repo}\n")
        brief = root / "brief"
        brief.write_text("Synthetic profile test")
        commands = {
            "ordinary shell and Python": (["sh", "-ec", "cat input.txt; mkdir -p output; "
                                          "python3 -c 'from pathlib import Path; "
                                          "Path(\"output/result\").write_text(\"ok\")'"], "synthetic input"),
            "private Git commit": (["sh", "-ec", 'git status --short; git add output/result; '
                                    'git commit -qm "Synthetic commit"; git show HEAD:output/result'], "ok"),
            "pnpm project version": (["pnpm", "--version"], pnpm_version),
            "pnpm frozen offline install": ([
                "sh", "-ec", 'pnpm install --offline --frozen-lockfile '
                + ('--trust-lockfile ' if pnpm_version.startswith("11.") else '')
                + '--ignore-scripts --package-import-method=copy; '
                'node -e \'if (require("probe-dependency") !== 42) process.exit(1)\'',
            ], "reused 1, downloaded 0"),
        }
        node_version = subprocess.check_output([node, "--version"], text=True).strip()
        npm_version = subprocess.check_output(["npm", "--version"], text=True).strip()
        commands["Node"] = (["node", "--version"], node_version)
        commands["npm"] = (["npm", "--version"], npm_version)
        cache_check = ('test "$XDG_CACHE_HOME" = "$PWD/.cache/firstmate-codex"; '
                       'test "$(npm config get cache)" = "$XDG_CACHE_HOME/npm"; ')
        if bun:
            commands["Bun"] = (["bun", "--version"],
                               subprocess.check_output([bun, "--version"], text=True).strip())
            cache_check += 'test "$(bun pm cache)" = "$XDG_CACHE_HOME/bun"; '
        commands["cache routing"] = (["sh", "-ec", cache_check +
                                      'npm cache verify --offline; test -d "$XDG_CACHE_HOME/npm/_cacache"'],
                                     "Cache verified")
        pnpm_active_store = store
        commands["pnpm selected store"] = (["pnpm", "store", "path"], str(pnpm_active_store))
        commands["shared store remains read-only"] = (["sh", "-ec",
            'if (echo unexpected > "$1/probe-write") 2>/dev/null; then exit 1; fi; echo read-only',
            "sh", str(store)], "read-only")
        shell_environment = {
            "XDG_CACHE_HOME": str(work / ".cache" / "firstmate-codex"),
            "npm_config_cache": str(work / ".cache" / "firstmate-codex" / "npm"),
            "BUN_INSTALL_CACHE_DIR": str(work / ".cache" / "firstmate-codex" / "bun"),
            "npm_config_store_dir": str(store),
            "pnpm_config_store_dir": str(pnpm_active_store),
        }
        if pnpm_version.startswith("11."):
            shell_environment["pnpm_config_frozen_store"] = "true"
        shell_environment.update(COREPACK_HOME=str(corepack_home), COREPACK_ENABLE_NETWORK="0")
        adapter = RuntimeProbe(state, task, gen, data, commands,
                               [*tool_reads, str(corepack_home), str(store)],
                               shell_environment)
        try:
            adapter.run(brief, work, None, None)
            assert adapter.started
            assert git(repo, "rev-parse", "task") == original_head
        finally:
            # The launcher deliberately retains unpublished ship commits.
            if adapter.private_git is not None:
                shutil.rmtree(adapter.private_root.parent)


if __name__ == "__main__":
    main(*sys.argv[1:])
