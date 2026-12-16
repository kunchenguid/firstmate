"""Prove an hc terminal is agent-free and optionally submit a shell line.

Use the recorded core's socket without starting a server. The attach stream
sends literal bytes to an idle shell even if hc retained the exited TUI's
bracketed-paste or keyboard modes. See herdr-core's schema/README.md for wire
generation 1. The stream is used only for the relaunch command.
`submitted` means hc accepted the line. bin/fm-spawn.sh proves the shell ran it.
"""

import json
import os
import re
import runpy
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

# The launch line and its staged file are POSIX shell, so only POSIX shells qualify.
SHELLS = {b"ash", b"bash", b"dash", b"ksh", b"mksh", b"sh", b"zsh"}
FRAME = struct.Struct("<IBI")
DATA, CLOSE = 0, 2


def linux_process(pid, command=False):
    proc = Path("/proc", str(pid))
    env = (proc / "environ").read_bytes().split(b"\0")
    if not command:
        return env
    argv = (proc / "cmdline").read_bytes().split(b"\0")[:-1]
    return os.readlink(os.fsencode(proc / "exe")), argv, env


def is_shell(exe, argv):
    # A binary replaced by a package upgrade reads back as "<path> (deleted)".
    if exe.endswith(b" (deleted)"):
        exe = exe[:-len(b" (deleted)")]
    return (argv and os.path.basename(exe) in SHELLS
            and os.path.basename(argv[0]).lstrip(b"-") in SHELLS
            and all(arg in {b"-i", b"-l", b"-il", b"-li", b"--login"} for arg in argv[1:]))


def process_gone(pid):
    try:
        os.getsid(pid)
    except ProcessLookupError:
        return True
    if sys.platform == "linux":
        # The process can become a zombie after ps and during an environ read.
        try:
            status = Path("/proc", str(pid), "stat").read_bytes().rsplit(b") ", 1)[1][:1]
        except FileNotFoundError:
            return True
        return status in {b"Z", b"X"}
    status = subprocess.run(["ps", "-p", str(pid), "-o", "stat="],
                            check=False, capture_output=True, timeout=5)
    return status.returncode == 0 and status.stdout.lstrip().startswith(b"Z")


def read_environment(read_process, pid):
    # Exec and exit can race an environment read while the process table is
    # busy. Retry a live PID briefly and keep a persistent error inconclusive.
    for attempt in range(3):
        try:
            return read_process(pid)
        except OSError:
            if process_gone(pid):
                return ()
            if attempt == 2:
                raise
            time.sleep(0.02)


def terminal_processes(root, processes):
    children = {}
    for pid, (_, parent, _) in processes.items():
        children.setdefault(parent, []).append(pid)
    tree = set()
    pending = [root] if root is not None else []
    while pending:
        pid = pending.pop()
        if pid not in tree:
            tree.add(pid)
            pending.extend(children.get(pid, ()))
    return tree


def linux_mounts(pid):
    mounts = {}
    for line in Path("/proc", str(pid), "mountinfo").read_bytes().splitlines():
        device, source, target = line.split(b" ")[2:5]
        mounts[unescape_mount_path(target)] = (device, unescape_mount_path(source))
    return mounts


def unescape_mount_path(path):
    return re.sub(rb"\\([0-7]{3})", lambda match: bytes([int(match[1], 8)]), path)


def worktree_mount(worktree):
    # Identify the recorded checkout by its kernel mount device and root,
    # even when the host stores the checkout on a separate filesystem.
    path = os.fsencode(os.path.realpath(worktree))
    mounts = linux_mounts("self")
    ancestor = max((target for target in mounts
                    if path == target or path.startswith(target.rstrip(b"/") + b"/")), key=len)
    device, source = mounts[ancestor]
    suffix = path[len(ancestor):].lstrip(b"/")
    return (device, os.path.join(source, suffix).rstrip(b"/") or b"/"), mounts[b"/"]


def in_worktree_container(pid, scope):
    worktree, host_root = scope
    mounts = linux_mounts(pid)
    # A slot bind-mounts the recorded checkout into a different root filesystem.
    # A host-wide mount visible in the probe's own root does not identify a slot.
    return mounts.get(b"/") != host_root and worktree in mounts.values()


def process_state(terminal, socket_path, task, inbox, worktree):
    snapshot = subprocess.check_output(
        ["ps", "-axo", "uid=,pid=,ppid=,stat="], timeout=5,
        env={**os.environ, "LC_ALL": "C"},
    )
    processes = {}
    for row in snapshot.splitlines():
        uid, pid, ppid, state = row.split()
        if not state.startswith(b"Z"):
            processes[int(pid)] = (int(uid), int(ppid), state)
    if os.getpid() not in processes:
        return "unreadable"

    if sys.platform == "linux":
        read_process = linux_process
    elif sys.platform == "darwin":
        procargs = runpy.run_path(str(Path(__file__).with_name("fm-procinfo.py")))["procargs_and_env"]

        def read_process(pid, command=False):
            data = procargs(pid)
            if data is None:
                os.getsid(pid)  # ESRCH is the only safe unreadable-process exception.
                raise PermissionError
            return data if command else data[2]
    else:
        return "unreadable"

    address_marker = b"HC_TERMINAL_ID=" + os.fsencode(terminal["address"])
    socket_prefix = b"HC_TERMINAL_SOCKET="
    try:
        core = os.stat(socket_path)
    except OSError:
        core = None

    def names_core_socket(env):
        # A process may name the same socket by another path, such as through a symlink.
        for entry in env:
            if entry.startswith(socket_prefix):
                path = entry[len(socket_prefix):]
                if path == os.fsencode(socket_path):
                    return True
                try:
                    other = os.stat(path)
                except OSError:
                    return False
                return core is not None and (other.st_dev, other.st_ino) == (core.st_dev, core.st_ino)
        return False
    inbox_marker = b"FM_TASK_INBOX=" + os.fsencode(inbox)
    task_marker = b"FM_TASK_ID=" + os.fsencode(task)

    shell_chain = set()
    root_pid = terminal["pid"]
    if terminal["state"] == "live":
        foreground = terminal.get("foreground") or {}
        pid = foreground.get("pid")
        if not isinstance(pid, int) or pid <= 0 or not isinstance(root_pid, int) or root_pid <= 0:
            return "unreadable"
        session = os.getsid(root_pid)
        if os.getsid(pid) != session or os.getpgid(pid) != pid:
            return "unreadable"
        while pid in processes and pid not in shell_chain:
            uid, parent, pstate = processes[pid]
            if uid != os.geteuid() or pstate[:1] in (b"T", b"t"):
                return "unreadable"
            exe, argv, env = read_process(pid, command=True)
            if address_marker not in env or not names_core_socket(env):
                return "unreadable"
            # hc spawns lease their worktree through treehouse's subshell.
            treehouse_parent = shell_chain and os.path.basename(exe) == b"treehouse" and b"get" in argv[1:]
            if not is_shell(exe, argv) and not treehouse_parent:
                return "occupied"
            shell_chain.add(pid)
            if pid == root_pid:
                break
            pid = parent
        if root_pid not in shell_chain:
            return "unreadable"
    else:
        if (terminal["state"] != "finished" or terminal.get("foreground") is not None
                or not isinstance(terminal.get("finished_ms"), int)):
            return "unreadable"
        # hc retains the old program PID in finished records. Its eventual
        # reuse as a session ID can only make this check refuse recovery.
        session = root_pid
        if session is not None and (not isinstance(session, int) or session <= 0):
            return "unreadable"

    tree = terminal_processes(root_pid, processes)
    slot = worktree_mount(worktree) if sys.platform == "linux" and worktree else None
    for pid, (uid, _, _) in processes.items():
        if pid in shell_chain:
            continue
        try:
            if pid in tree or (session is not None and os.getsid(pid) == session):
                return "occupied"
        except ProcessLookupError:
            continue
        if uid != os.geteuid():
            try:
                if slot is not None and in_worktree_container(pid, slot):
                    return "unreadable"
            except OSError:
                pass
            continue
        try:
            env = read_environment(read_process, pid)
        except ProcessLookupError:
            continue
        except OSError as error:
            try:
                if slot is None or not in_worktree_container(pid, slot):
                    continue
            except FileNotFoundError:
                continue
            print(f"error: hc relaunch could not inspect process {pid} in the task's slot "
                  f"({error.strerror or 'unavailable'})",
                  file=sys.stderr)
            return "unreadable"
        if inbox_marker in env or (address_marker in env and names_core_socket(env)):
            return "occupied"
        # A slot launcher can forward the task ID without the host inbox or core socket.
        if slot is not None and task_marker in env:
            try:
                if in_worktree_container(pid, slot):
                    return "occupied"
            except OSError:
                pass

    return "idle" if shell_chain else "finished"


def request(number, method, **params):
    return json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": params}).encode()


def run(sock, socket_path, address, home, task, inbox, line, worktree, keep):
    def send(channel, kind, payload):
        sock.sendall(FRAME.pack(channel, kind, len(payload)) + payload)

    def result(reply, number):
        if reply.get("id") != number or "result" not in reply:
            raise ValueError("hc did not confirm the requested operation")
        return reply["result"]

    def state(terminal):
        labels = terminal["labels"]
        if (terminal["address"] != address or labels.get("firstmate.task") != f"fm-{task}"
                or labels.get("firstmate.home") != home):
            return "foreign"
        verdict = process_state(terminal, socket_path, task, inbox, worktree)
        if verdict == "idle" and bool(terminal.get("keep")) != keep:
            return "unreadable"
        return verdict

    deadline = time.monotonic() + 15

    def frame(stream):
        sock.settimeout(max(0.001, deadline - time.monotonic()))
        channel, kind, size = FRAME.unpack(stream.read(FRAME.size))
        if size > 16 * 1024 * 1024:
            raise ValueError("invalid hc frame length")
        payload = stream.read(size)
        if len(payload) != size:
            raise ValueError("incomplete hc frame")
        return channel, kind, payload

    def framed_result(stream, number):
        while time.monotonic() < deadline:
            channel, kind, payload = frame(stream)
            if (channel, kind) == (0, DATA):
                return result(json.loads(payload), number)
        raise ValueError("hc did not return a framed reply")

    sock.settimeout(5)
    sock.connect(socket_path)
    with sock.makefile("rb") as stream:
        sock.sendall(request(1, "hello", generation=1, framed=line is not None) + b"\n")
        hello = result(json.loads(stream.readline(65536)), 1)
        if hello.get("generation") != 1:
            return "unreadable"
        if line is None:
            sock.sendall(request(2, "terminal.get", terminal=address) + b"\n")
            return state(result(json.loads(stream.readline(256 * 1024)), 2))

        # Attaching leaves the current size alone until this viewer types.
        # Reuse the terminal's dimensions from the shell snapshot.
        send(0, DATA, request(2, "terminal.get", terminal=address))
        terminal = framed_result(stream, 2)
        verdict = state(terminal)
        if verdict != "idle":
            return verdict
        send(0, DATA, request(3, "terminal.attach", terminal=address,
                              cols=terminal["cols"], rows=terminal["rows"]))
        # The initial paint may arrive before the attach reply.
        attachment = framed_result(stream, 3)
        attached_terminal = attachment["terminal"]
        if any(attached_terminal[key] != terminal[key] for key in ("address", "state", "pid", "labels", "foreground", "keep")):
            return "unreadable"
        verdict = state(attached_terminal)
        if verdict != "idle":
            return verdict
        attached = attachment["channel"]
        if not isinstance(attached, int) or attached <= 0:
            return "unreadable"
        # Leave time to read the confirmation. A line sent after the deadline
        # could start a worker that this helper then reports as unreadable.
        if deadline - time.monotonic() < 3:
            return "unreadable"
        # Clear any partial input before submitting, including bytes from a
        # previously failed TUI-mode paste into the shell. Ctrl+E first moves
        # to the end of the line, because Bash's emacs-mode Ctrl+U deletes only
        # the text before the cursor. In a shell without line editing, the tty's
        # kill character discards the stray Ctrl+E with the rest of the line.
        send(attached, DATA, b"\x05\x15" + line + b"\r")
        send(attached, CLOSE, b"")
        while time.monotonic() < deadline:
            channel, kind, payload = frame(stream)
            if (channel, kind) == (attached, CLOSE):
                return "submitted" if not payload else "unreadable"
        return "unreadable"


if __name__ == "__main__":
    try:
        socket_path, address, home, task, inbox, operation, worktree, keep = sys.argv[1:]
        line = sys.stdin.buffer.read(4096) if operation == "submit" else None
        if line is not None and (not line or len(line) >= 4096 or any(byte < 32 for byte in line)):
            raise ValueError("invalid shell line")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            print(run(client, socket_path, address, home, task, inbox, line, worktree, keep == "1"))
    except (OSError, AttributeError, KeyError, TypeError, ValueError, struct.error, subprocess.SubprocessError):
        print("unreadable")
