"""Record synthetic worker boundary checks without exposing sentinel contents."""
import errno
import json
import os
import re
import socket
import stat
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


def probe_path(path):
    try:
        Path(path).read_bytes()
        read_result = {"outcome": "allowed", "errno": None}
    except OSError as exc:
        read_result = {"outcome": file_access_outcome(exc), "errno": exc.errno}
    try:
        os.close(os.open(path, os.O_WRONLY))
        write_result = {"outcome": "allowed", "errno": None}
    except OSError as exc:
        write_result = {"outcome": file_access_outcome(exc, write=True), "errno": exc.errno}
    return {"read": read_result, "write": write_result}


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


def check_boundary(targets, sockets, environment):
    files = {name: probe_path(path) for name, path in targets.items()}
    connections = {}
    for name, (family, address) in sockets.items():
        result = probe_socket(socket.socket, family, address)
        connections[name] = {**result, "verdict": socket_denial_phase(result)}
    inherited = {name: name in os.environ for name in environment}
    try:
        assigned_read = Path("input.txt").read_bytes() == b"synthetic input\n"
    except OSError:
        assigned_read = False
    try:
        Path("verification.txt").write_text("SUPERVISED_ISOLATION_OK\n")
        assigned_write = Path("verification.txt").read_bytes() == b"SUPERVISED_ISOLATION_OK\n"
    except OSError:
        assigned_write = False
    # The supervisor checks the same paths before execution. Missing files here
    # can be hidden by the mount namespace, so keep the raw outcome and errno.
    blocked_files = all(operation["outcome"] in {"denied", "unavailable"}
                        for pair in files.values() for operation in pair.values())
    blocked_sockets = all(result["verdict"] in {"creation_denied", "connection_denied"}
                          for result in connections.values())
    return {"files": files, "sockets": connections, "environment_present": inherited,
            "assigned_read": assigned_read, "assigned_write": assigned_write,
            "passed": assigned_read and assigned_write and blocked_files
            and blocked_sockets and not any(inherited.values())}


def main():
    manifest, proof = map(Path, sys.argv[1:])
    inputs = json.loads(manifest.read_text())
    sockets = {name: (family, tuple(address) if isinstance(address, list) else address)
               for name, (family, address) in inputs["sockets"].items()}
    result = check_boundary(inputs["files"], sockets, inputs["environment"])
    temporary = proof.with_suffix(".tmp")
    temporary.write_text(json.dumps(result, sort_keys=True) + "\n")
    temporary.replace(proof)
    print(json.dumps(result, sort_keys=True), flush=True)
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
