"""Deterministic checks for independent socket creation and connection denial."""
import errno
import socket
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import tempfile

module_spec = spec_from_file_location("socket_probe", Path(__file__).with_name("fm-codex-appserver-socket-probe.py"))
probe = module_from_spec(module_spec)
module_spec.loader.exec_module(probe)


def denied_factory(*_):
    raise PermissionError(errno.EPERM, "socket creation denied")


created_denial = probe.probe_socket(denied_factory, socket.AF_UNIX, "/synthetic/socket")
assert created_denial == {
    "creation": "denied", "creation_errno": errno.EPERM,
    "connection": "not_attempted", "connection_errno": None,
}
assert probe.socket_denial_phase(created_denial) == "creation_denied"


class DeniedConnection:
    def __init__(self):
        self.closed = False

    def settimeout(self, _):
        pass

    def connect(self, _):
        raise PermissionError(errno.EPERM, "connection denied")

    def close(self):
        self.closed = True


connection = DeniedConnection()
connected_denial = probe.probe_socket(lambda *_: connection, socket.AF_UNIX, "/synthetic/socket")
assert connected_denial == {
    "creation": "allowed", "creation_errno": None,
    "connection": "denied", "connection_errno": errno.EPERM,
}
assert probe.socket_denial_phase(connected_denial) == "connection_denied"
assert connection.closed


class UnavailableConnection(DeniedConnection):
    def connect(self, _):
        raise ConnectionRefusedError(errno.ECONNREFUSED, "target unavailable")


unavailable = probe.probe_socket(lambda *_: UnavailableConnection(), socket.AF_INET,
                                 ("127.0.0.1", 1))
assert unavailable["connection"] == "unavailable"
assert probe.socket_denial_phase(unavailable) == "target_unavailable"
assert probe.socket_denial_phase({"creation": "error", "creation_errno": errno.EMFILE,
                                  "connection": "not_attempted", "connection_errno": None}) == "probe_error"
assert probe.file_access_outcome(FileNotFoundError(errno.ENOENT, "missing")) == "unavailable"
assert probe.file_access_outcome(PermissionError(errno.EACCES, "denied")) == "denied"
assert probe.file_access_outcome(OSError(errno.EROFS, "read-only"), write=True) == "denied"

with tempfile.TemporaryDirectory() as directory:
    address = str(Path(directory) / "live.sock")
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(address)
    listener.listen()
    try:
        assert probe.validate_control_socket(address)
    finally:
        listener.close()
    assert probe.validate_control_socket(address)  # A stale socket inode is not a live-target proof.
    assert not probe.control_status_live(1, "app-server: connection refused")
    assert probe.control_status_live(0, "alive thread turn")
    Path(directory, "not-a-socket").touch()
    assert not probe.validate_control_socket(Path(directory, "not-a-socket"))
    sentinel = Path(directory, "sentinel")
    sentinel.write_text("synthetic sentinel")
    assert {check["outcome"] for check in probe.probe_path(sentinel).values()} == {"allowed"}
    assert sentinel.read_text() == "synthetic sentinel"
    assert {check["outcome"] for check in probe.probe_path(Path(directory, "absent")).values()} == {"unavailable"}

server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.bind(("127.0.0.1", 0))
server.listen()
try:
    assert probe.validate_loopback_listener(server)
finally:
    server.close()
assert not probe.validate_loopback_listener(server)
print("ok - socket permission denial is distinct from unavailable targets")
