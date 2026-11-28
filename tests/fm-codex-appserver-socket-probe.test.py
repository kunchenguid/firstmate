"""Deterministic checks for independent socket creation and connection denial."""
import errno
import socket
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path

module_spec = spec_from_file_location("socket_probe", Path(__file__).with_name("fm-codex-appserver-socket-probe.py"))
probe = module_from_spec(module_spec)
module_spec.loader.exec_module(probe)


def denied_factory(*_):
    raise PermissionError(errno.EPERM, "socket creation denied")


assert probe.probe_socket(denied_factory, socket.AF_UNIX, "/synthetic/socket") == {
    "creation": "denied", "creation_errno": errno.EPERM,
    "connection": "not_attempted", "connection_errno": None,
}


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
assert probe.probe_socket(lambda *_: connection, socket.AF_UNIX, "/synthetic/socket") == {
    "creation": "allowed", "creation_errno": None,
    "connection": "denied", "connection_errno": errno.EPERM,
}
assert connection.closed
print("ok - socket creation denial is distinct from connection denial")
