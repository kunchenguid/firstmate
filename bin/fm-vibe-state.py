#!/usr/bin/env python3
"""Read Vibe 3 session turn state for one recorded task work directory.

Usage: fm-vibe-state.py <session-root> <work-directory>
Only a unique matching session is accepted; absent/ambiguous data is unknown.
Session metadata, not rendered output, owns busy/idle classification.
Only newline-terminated journal records are committed; an unterminated tail
is unknown even in a segment already covered by the checkpoint.
Segments whose committed final sequence is at or below the checkpoint sequence
are skipped without decoding older records; malformed replay data is unknown.
CURRENT must remain unchanged during replay: checkpoint retention can prune
journals mid-read, so combining different generations cannot prove idle.
"""
import json
from pathlib import Path
import sys


def _last_nonempty_line(path):
    with path.open("rb") as stream:
        stream.seek(0, 2)
        pos = stream.tell()
        if pos == 0:
            return None
        stream.seek(pos - 1)
        if stream.read(1) != b"\n":
            raise ValueError("unterminated journal record")
        buf = b""
        while pos > 0:
            step = min(4096, pos)
            pos -= step
            stream.seek(pos)
            buf = stream.read(step) + buf
            lines = [line for line in buf.split(b"\n") if line.strip()]
            if len(lines) > 1 or (pos == 0 and lines):
                return lines[-1].decode("utf-8")
    return None


def classify(root, work):
    matches = []
    for meta in Path(root).glob("*/meta.json"):
        try:
            data = json.loads(meta.read_text())
            if Path(data.get("origin_directory", "")).resolve() == Path(work).resolve():
                matches.append(meta.parent)
        except (OSError, ValueError, TypeError, AttributeError):
            continue
    if len(matches) != 1:
        return "unknown"
    try:
        session = matches[0]
        current = json.loads((session / "CURRENT").read_text())
        generation = current["generation"]
        if not isinstance(generation, str) or not generation.isdigit():
            return "unknown"
        data = json.loads((session / "generations" / generation / "projection-state.json").read_text())
        snapshot = data["snapshot"]
        # Checkpoints can precede an entire active turn; committed projection
        # deltas in the journal carry the current public session envelope.
        sequence = data["snapshot_sequence"]
        for journal in sorted((session / "journal").glob("*.jsonl")):
            tail = _last_nonempty_line(journal)
            if tail is None:
                continue
            try:
                tail_rec = json.loads(tail)
                tail_seq = tail_rec.get("sequence") if isinstance(tail_rec, dict) else None
            except ValueError:
                tail_seq = None
            if type(tail_seq) is int and tail_seq <= sequence:
                continue
            with journal.open("r", encoding="utf-8", newline="") as stream:
                for raw_line in stream:
                    if not raw_line.endswith("\n"):
                        return "unknown"
                    line = raw_line.rstrip("\r\n")
                    if not line:
                        continue
                    record = json.loads(line)
                    if record["sequence"] <= sequence:
                        continue
                    sequence = record["sequence"]
                    payload = record.get("payload", {})
                    for delta in payload.get("delta", []):
                        if delta.get("op") == "set_envelope":
                            snapshot = delta["state"]
        if json.loads((session / "CURRENT").read_text()) != current:
            return "unknown"
        turn = snapshot["latestTurn"]
        if turn is None:
            return "unknown"
        status = turn["status"]
        if status == "in_progress":
            return "busy"
        if status in ("completed", "interrupted", "failed"):
            return "idle"
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        pass
    return "unknown"


if __name__ == "__main__":
    print(classify(sys.argv[1], sys.argv[2]))
