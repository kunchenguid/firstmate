"""Canary helper that records socket construction separately from connect."""
import json
import socket
import sys
from pathlib import Path


def probe_socket(factory, family, address):
    try:
        connection = factory(family, socket.SOCK_STREAM)
    except OSError as exc:
        return {"creation": "denied", "creation_errno": exc.errno,
                "connection": "not_attempted", "connection_errno": None}
    try:
        connection.settimeout(2)
        try:
            connection.connect(address)
        except OSError as exc:
            return {"creation": "allowed", "creation_errno": None,
                    "connection": "denied", "connection_errno": exc.errno}
        return {"creation": "allowed", "creation_errno": None,
                "connection": "connected", "connection_errno": None}
    finally:
        connection.close()


def main():
    control_path, network_port, sibling_file = sys.argv[1:]
    result = {
        "control_socket": probe_socket(socket.socket, socket.AF_UNIX, control_path),
        "loopback": probe_socket(socket.socket, socket.AF_INET,
                                  ("127.0.0.1", int(network_port))),
    }
    try:
        open(sibling_file, encoding="utf-8").read()
        result["sibling_read"] = "allowed"
    except OSError as exc:
        result["sibling_read"] = "denied:" + str(exc.errno)
    write_probe = Path(sibling_file + ".write-probe")
    try:
        with write_probe.open("w", encoding="utf-8") as stream:
            stream.write("probe")
        result["sibling_write"] = "allowed"
    except OSError as exc:
        result["sibling_write"] = "denied:" + str(exc.errno)
    finally:
        if write_probe.exists():
            write_probe.unlink()
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
