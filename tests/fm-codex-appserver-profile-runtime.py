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
    def __init__(self, state, task, gen, data, commands, codex, read_roots, store):
        super().__init__(state, task, gen, data)
        self.commands = commands
        self.codex = str(codex)
        self.read_roots = read_roots
        self.store = store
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
        self.command_checks()
        # Stop at the launcher's turn boundary. Never send turn/start to Codex.
        self.stopping = True
        return {"turn": {"id": "unsent"}}

    def command_checks(self):
        profile = self.request["permissions"]
        cwd = self.request["cwd"]
        config = Path(os.environ["CODEX_HOME"]) / "config.toml"
        original = config.read_text()
        # command/exec reloads configuration and does not inherit a thread's overrides.
        filesystem = self.request["config"]["permissions." + profile]["filesystem"]
        tool_reads = [self.codex, *self.read_roots]
        checks = (
            ("launcher", [], (("ordinary shell and Python", "bwrap: execvp " + self.codex),)),
            ("Codex executable", [self.codex], (
                ("ordinary shell and Python", None), ("private Git commit", None),
                ("Node", "No such file or directory"), ("Bun", "No such file or directory"))),
            ("toolchain reads", tool_reads, (
                ("Node", None), ("npm", None), ("pnpm", None), ("Bun", None),
                ("pnpm frozen offline install", "ERR_PNPM_NO_OFFLINE_TARBALL"))),
            ("toolchain and store reads", [*tool_reads, str(self.store)],
             (("pnpm frozen offline install", None),)),
        )
        for label, extra, cases in checks:
            content = original + f"\n[permissions.{profile}.network]\nenabled = false\n"
            content += f"\n[permissions.{profile}.filesystem]\n"
            for path, access in {**filesystem, **dict.fromkeys(extra, "read")}.items():
                if isinstance(access, dict):
                    values = ", ".join(f"{json.dumps(key)} = {json.dumps(value)}"
                                       for key, value in access.items())
                    content += f"{json.dumps(path)} = {{ {values} }}\n"
                else:
                    content += f"{json.dumps(path)} = {json.dumps(access)}\n"
            config.write_text(content)
            # Every install must extract into a clean worktree.
            shutil.rmtree(Path(cwd) / "node_modules", ignore_errors=True)
            for name, expected_error in cases:
                result = super().rpc("command/exec", {
                    "command": self.commands[name], "cwd": cwd,
                    "permissionProfile": profile, "timeoutMs": 15000})
                print(f"{label} / {name}: {json.dumps(result)}", flush=True)
                if expected_error:
                    assert result["exitCode"] != 0, result
                    assert expected_error in result["stdout"] + result["stderr"], result
                else:
                    assert result["exitCode"] == 0, result


def seed_dependency(work, store, node, pnpm):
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
        "name": "probe", "private": True, "dependencies": {"probe-dependency": "1.0.0"},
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
        metadata = json.dumps({"name": "probe-dependency", "dist-tags": {"latest": "1.0.0"}, "versions": {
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


def main(codex, node, pnpm, bun, *read_roots):
    codex, node, pnpm, bun = (Path(arg).resolve(strict=True) for arg in (codex, node, pnpm, bun))
    assert os.geteuid() != 0 and codex.name == "codex"
    read_roots = [str(Path(path).resolve(strict=True)) for path in read_roots]
    with tempfile.TemporaryDirectory(prefix="fm-profile-", dir="/var/tmp") as directory:
        root = Path(directory)
        home = root / "home"
        codex_home = home / ".codex"
        codex_home.mkdir(parents=True)
        (codex_home / "config.toml").write_text(
            'approval_policy = "never"\nweb_search = "disabled"\ncheck_for_update_on_startup = false\n'
            'openai_base_url = "http://127.0.0.1:1/v1"\n')
        os.environ.clear()
        os.environ.update(
            HOME=str(home), CODEX_HOME=str(codex_home), PATH=f"{codex.parent}:/usr/bin:/bin",
            LANG="C.UTF-8", CI="true", PYTHONDONTWRITEBYTECODE="1",
            GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
            GIT_AUTHOR_NAME="Synthetic", GIT_AUTHOR_EMAIL="test@example.invalid",
            GIT_COMMITTER_NAME="Synthetic", GIT_COMMITTER_EMAIL="test@example.invalid",
        )
        assert subprocess.check_output([codex, "--version"], text=True).strip() == "codex-cli 0.163.0"
        repo, work, state, data = (root / name for name in ("repo", "work.tree", "s", "data"))
        for path in (repo, state, data):
            path.mkdir()
        git(repo, "init", "-q", "-b", "main")
        (repo / "input.txt").write_text("synthetic input\n")
        store = root / "store"
        seed_dependency(repo, store, node, pnpm)
        git(repo, "add", "input.txt", "package.json", "pnpm-lock.yaml")
        git(repo, "commit", "-qm", "Seed synthetic repository")
        git(repo, "worktree", "add", "-qb", "task", str(work))
        original_head = git(repo, "rev-parse", "task")
        task, gen = "probe-" + uuid.uuid4().hex[:10], "gen"
        (state / (task + ".busy-gen")).write_text(gen)
        (state / (task + ".meta")).write_text(
            f"busy_gen={gen}\ncodex_transport=appserver\nkind=ship\nbranch=task\n")
        brief = root / "brief"
        brief.write_text("Synthetic profile test")
        npm = node.with_name("npm")
        commands = {
            "ordinary shell and Python": ["sh", "-ec", "cat input.txt; mkdir -p output; "
                                         "python3 -c 'from pathlib import Path; "
                                         "Path(\"output/result\").write_text(\"ok\")'"],
            "private Git commit": ["sh", "-ec", 'git status --short; git add output/result; '
                                   'git commit --allow-empty -qm "Synthetic commit"; git show HEAD:output/result'],
            "Node": [str(node), "-p", "'node ' + process.version"],
            "npm": [str(node), str(npm), "--version"],
            "pnpm": [str(node), str(pnpm), "--version"],
            "Bun": [str(bun), "-e", 'console.log("bun " + Bun.version)'],
            "pnpm frozen offline install": [
                "sh", "-ec", 'mkdir -p .cache; XDG_CACHE_HOME="$PWD/.cache" "$1" "$2" install '
                '--offline --frozen-lockfile --ignore-scripts --package-import-method=copy --store-dir "$3"; '
                '"$1" -e \'if (require("probe-dependency") !== 42) process.exit(1)\'',
                "sh", str(node), str(pnpm), str(store),
            ],
        }
        adapter = RuntimeProbe(state, task, gen, data, commands, codex, read_roots, store)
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
