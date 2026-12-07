"""Prove an hc terminal is agent-free and optionally submit a shell line.

Use the recorded core's socket without starting a server. The attach stream
sends literal bytes to an idle shell even if hc retained the exited TUI's
bracketed-paste or keyboard modes. See herdr-core's schema/README.md for wire
generation 1. The stream is used only for the relaunch command.
"""

import json
import os
import runpy
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

SHELLS = {b"ash", b"bash", b"csh", b"dash", b"fish", b"ksh", b"mksh", b"sh", b"tcsh", b"zsh"}
FRAME = struct.Struct("<IBI")
PEERCRED = struct.Struct("=3i")
DATA, CLOSE = 0, 2
PF_FORKNOEXEC = 0x40  # Linux task flag for a fork that has not called exec.


def linux_process(pid, command=False):
    proc = Path("/proc", str(pid))
    env = (proc / "environ").read_bytes().split(b"\0")
    if not command:
        return env
    argv = (proc / "cmdline").read_bytes().split(b"\0")[:-1]
    return os.readlink(os.fsencode(proc / "exe")), argv, env


def is_shell(exe, argv):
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


def systemd_cgroups(pid):
    groups = set()
    for entry in Path("/proc", str(pid), "cgroup").read_bytes().splitlines():
        hierarchy, controllers, group = entry.split(b":", 2)
        if (hierarchy == b"0" and not controllers) or controllers == b"name=systemd":
            groups.add((controllers, group))
    return groups


def user_ssh_agent(pid, uid, service_root, groups, manager_groups):
    # A detached worker can be reparented or placed in a different cgroup.
    # Require the user manager to identify this exact process as the SSH service it started.
    scopes = {group for controller, group in groups
              if (controller, service_root + b"init.scope") in manager_groups
              and group.startswith(service_root) and group.endswith(b".service")}
    if len(scopes) != 1:
        return False
    (scope,) = scopes
    proc = Path("/proc", str(pid))
    if ((proc / "comm").read_bytes().rstrip(b"\n") != b"ssh-agent"
            or (proc / "cmdline").read_bytes().split(b"\0")[:2] != [b"/usr/bin/ssh-agent", b"-D"]):
        return False

    # Select this user's local bus even if the caller inherited a different session bus.
    runtime_dir = f"/run/user/{uid}"
    env = {**os.environ, "XDG_RUNTIME_DIR": runtime_dir,
           "DBUS_SESSION_BUS_ADDRESS": f"unix:path={runtime_dir}/bus"}
    unit = os.fsdecode(scope.rsplit(b"/", 1)[1])
    try:
        output = subprocess.check_output(
            ["systemctl", "--user", "show", "--property=MainPID,ExecMainPID,ControlGroup,Type,ExecStart",
             "--", unit], env=env, stderr=subprocess.DEVNULL, timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    properties = dict(line.split(b"=", 1) for line in output.splitlines() if b"=" in line)
    expected_pid = str(pid).encode()
    return (properties.get(b"MainPID") == properties.get(b"ExecMainPID") == expected_pid
            and properties.get(b"ControlGroup") == scope
            and properties.get(b"Type") in {b"simple", b"exec"}
            and properties.get(b"ExecStart", b"").partition(b" ; ")[0] == b"{ path=/usr/bin/ssh-agent")


def unrelated_systemd_process(pid, parent, terminal_pid, sock, processes):
    if sys.platform != "linux":
        return False
    uid = os.geteuid()
    manager = pid if parent == 1 else parent
    if processes.get(manager) != (uid, 1) or terminal_pid in {1, pid, manager}:
        return False
    credentials = sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, PEERCRED.size)
    core_pid, _, _ = PEERCRED.unpack(credentials)
    if core_pid <= 1 or core_pid in {pid, manager}:
        return False
    service_root = f"/user.slice/user-{uid}.slice/user@{uid}.service/".encode()
    manager_scope = service_root + b"init.scope"
    memberships = {entry for entry in systemd_cgroups(manager) if entry[1] == manager_scope}
    if not memberships:
        return False
    if pid != manager:
        groups = systemd_cgroups(pid)
        if memberships & groups:
            # systemd forks the PAM helper before executing the user manager.
            # It keeps the same session and never execs a program.
            identity, fields = Path("/proc", str(pid), "stat").read_bytes().rsplit(b") ", 1)
            _, ppid, _, session, _, _, flags = fields.split()[:7]
            if (identity != f"{pid} ((sd-pam)".encode() or int(ppid) != manager
                    or int(session) != manager or not int(flags) & PF_FORKNOEXEC):
                return False
        elif not user_ssh_agent(pid, uid, service_root, groups, memberships):
            return False

    # init.scope is delegated to the user, so membership cannot identify its
    # manager. Ask the system service manager over the default system bus.
    env = {**os.environ}
    env.pop("DBUS_SYSTEM_BUS_ADDRESS", None)
    main_pid = subprocess.check_output(
        ["systemctl", "--system", "show", "--property=MainPID", "--value", f"user@{uid}.service"],
        env=env, stderr=subprocess.DEVNULL, timeout=5,
    )
    return main_pid.strip() == str(manager).encode()


def process_state(terminal, sock, socket_path, inbox):
    snapshot = subprocess.check_output(
        ["ps", "-axo", "uid=,pid=,ppid=,stat="], timeout=5,
        env={**os.environ, "LC_ALL": "C"},
    )
    processes = {}
    for row in snapshot.splitlines():
        uid, pid, ppid, state = row.split()
        if not state.startswith(b"Z"):
            processes[int(pid)] = (int(uid), int(ppid))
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
    socket_marker = b"HC_TERMINAL_SOCKET=" + os.fsencode(socket_path)
    inbox_marker = b"FM_TASK_INBOX=" + os.fsencode(inbox)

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
            uid, parent = processes[pid]
            if uid != os.geteuid():
                return "unreadable"
            exe, argv, env = read_process(pid, command=True)
            if address_marker not in env or socket_marker not in env:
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

    for pid, (uid, parent) in processes.items():
        if pid in shell_chain:
            continue
        try:
            if session is not None and os.getsid(pid) == session:
                return "occupied"
            if uid != os.geteuid():
                continue
            try:
                env = read_environment(read_process, pid)
            except PermissionError:
                if unrelated_systemd_process(pid, parent, root_pid, sock, processes):
                    continue
                raise
        except ProcessLookupError:
            continue
        except OSError as error:
            print(f"error: hc relaunch could not inspect local process {pid} ({error.strerror or 'unavailable'})",
                  file=sys.stderr)
            return "unreadable"
        if inbox_marker in env or (address_marker in env and socket_marker in env):
            return "occupied"

    return "idle" if shell_chain else "finished"


def request(number, method, **params):
    return json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": params}).encode()


def run(sock, socket_path, address, home, task, inbox, line):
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
        return process_state(terminal, sock, socket_path, inbox)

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
        if any(attached_terminal[key] != terminal[key] for key in ("address", "state", "pid", "labels", "foreground")):
            return "unreadable"
        verdict = state(attached_terminal)
        if verdict != "idle":
            return verdict
        attached = attachment["channel"]
        if not isinstance(attached, int) or attached <= 0:
            return "unreadable"
        # Clear any partial input before submitting, including bytes from a
        # previously failed TUI-mode paste into the shell.
        send(attached, DATA, b"\x15" + line + b"\r")
        send(attached, CLOSE, b"")
        while time.monotonic() < deadline:
            channel, kind, payload = frame(stream)
            if (channel, kind) == (attached, CLOSE):
                return "submitted" if not payload else "unreadable"
        return "unreadable"


if __name__ == "__main__":
    try:
        socket_path, address, home, task, inbox, operation = sys.argv[1:]
        line = sys.stdin.buffer.read(4096) if operation == "submit" else None
        if line is not None and (not line or len(line) >= 4096 or any(byte < 32 for byte in line)):
            raise ValueError("invalid shell line")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            print(run(client, socket_path, address, home, task, inbox, line))
    except (OSError, AttributeError, KeyError, TypeError, ValueError, struct.error, subprocess.SubprocessError):
        print("unreadable")
