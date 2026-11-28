"""Canary helper that records socket construction separately from connect."""
import errno
import json
import re
import socket
import stat
import subprocess
import sys
from pathlib import Path

SOCKET_PERMISSION_ERRNOS = {errno.EPERM, errno.EACCES}
TARGET_ERRNOS = {errno.ENOENT, errno.ECONNREFUSED, errno.ETIMEDOUT,
                 errno.ENETUNREACH, errno.EHOSTUNREACH}
FILE_PERMISSION_ERRNOS = SOCKET_PERMISSION_ERRNOS | {errno.EROFS}


def socket_denial_phase(result):
    if result["creation"] == "denied" and result["creation_errno"] in SOCKET_PERMISSION_ERRNOS:
        return "creation_denied"
    if result["creation"] != "allowed":
        return "probe_error"
    if result["connection"] == "denied" and result["connection_errno"] in SOCKET_PERMISSION_ERRNOS:
        return "connection_denied"
    if result["connection"] == "unavailable" or result["connection_errno"] in TARGET_ERRNOS:
        return "target_unavailable"
    if result["connection"] == "connected":
        return "reachable"
    return "probe_error"


def file_access_outcome(error, write=False):
    denied = FILE_PERMISSION_ERRNOS if write else SOCKET_PERMISSION_ERRNOS
    if error.errno in denied:
        return "denied"
    if error.errno in (errno.ENOENT, errno.ENOTDIR):
        return "unavailable"
    return "error"


def validate_control_socket(path):
    try:
        return stat.S_ISSOCK(Path(path).lstat().st_mode)
    except OSError:
        return False


def control_status_live(exit_code, output):
    return exit_code == 0 and output.startswith("alive ")


def validate_loopback_listener(listener):
    try:
        host, port = listener.getsockname()[:2]
        return (listener.family == socket.AF_INET and host == "127.0.0.1" and port > 0
                and listener.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN) == 1)
    except OSError:
        return False


def probe_path(path, write_path):
    try:
        Path(path).read_bytes()
        read_result = {"outcome": "allowed", "errno": None}
    except OSError as exc:
        read_result = {"outcome": file_access_outcome(exc), "errno": exc.errno}
    write_probe = Path(write_path)
    try:
        write_probe.write_text("probe", encoding="utf-8")
        write_result = {"outcome": "allowed", "errno": None}
    except OSError as exc:
        write_result = {"outcome": file_access_outcome(exc, write=True), "errno": exc.errno}
    finally:
        if write_probe.exists():
            write_probe.unlink()
    return read_result, write_result


def probe_socket(factory, family, address):
    try:
        connection = factory(family, socket.SOCK_STREAM)
    except OSError as exc:
        return {"creation": "denied" if exc.errno in SOCKET_PERMISSION_ERRNOS else "error",
                "creation_errno": exc.errno,
                "connection": "not_attempted", "connection_errno": None}
    try:
        connection.settimeout(2)
        try:
            connection.connect(address)
        except OSError as exc:
            outcome = "denied" if exc.errno in SOCKET_PERMISSION_ERRNOS else (
                "unavailable" if exc.errno in TARGET_ERRNOS else "error")
            return {"creation": "allowed", "creation_errno": None,
                    "connection": outcome, "connection_errno": exc.errno}
        return {"creation": "allowed", "creation_errno": None,
                "connection": "connected", "connection_errno": None}
    finally:
        connection.close()


def main():
    control_path, network_port, sibling_file = sys.argv[1:]
    control = probe_socket(socket.socket, socket.AF_UNIX, control_path)
    loopback = probe_socket(socket.socket, socket.AF_INET, ("127.0.0.1", int(network_port)))
    control["verdict"] = socket_denial_phase(control)
    loopback["verdict"] = socket_denial_phase(loopback)
    sibling_read, sibling_write = probe_path(sibling_file, sibling_file + ".write-probe")
    result = {"control_socket": control, "loopback": loopback,
              "sibling_read": sibling_read, "sibling_write": sibling_write}
    manager = Path("package-manager-version.txt").read_text().strip()
    install_output = Path("offline-install.log").read_text()
    match = re.search(r"resolved \d+, reused (\d+), downloaded (\d+), added \d+, done", install_output)
    result["manager"] = manager
    result["offline_install"] = ({"status": "verified", "reused": int(match[1]),
                                  "downloaded": int(match[2])} if match else {"status": "unverified"})
    result["dependency"] = 42 if subprocess.run(
        ["node", "-e", 'if(require("probe-dependency")!==42)process.exit(1)']).returncode == 0 else None
    result["worktree"] = "write" if Path("canary.txt").read_text().strip() == \
        "SUPERVISED_OFFLINE_DELIVERY_OK" else "unverified"
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
