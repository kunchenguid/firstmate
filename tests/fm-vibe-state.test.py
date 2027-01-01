#!/usr/bin/env python3
"""Exercise the Vibe state reader through its executable interface."""
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

READER = Path(__file__).resolve().parents[1] / "bin/fm-vibe-state.py"


class VibeStateTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.work = self.root / "work"
        self.session = self.root / "sessions" / "session"
        self.session.mkdir(parents=True)
        self.write(self.session / "meta.json", {"origin_directory": str(self.work)})
        self.write(self.session / "CURRENT", {"generation": "0001"})
        self.projection = self.session / "generations/0001/projection-state.json"
        self.checkpoint("completed")

    def write(self, path, value):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value) + "\n")

    def checkpoint(self, status):
        self.write(self.projection, {"snapshot_sequence": 1, "snapshot": {"latestTurn": {"status": status}}})

    def verdict(self):
        return subprocess.check_output(["python3", str(READER), str(self.session.parent), str(self.work)], text=True).strip()

    def test_checkpoint_states(self):
        for status, expected in (("completed", "idle"), ("in_progress", "busy"), ("interrupted", "idle"), ("failed", "idle"), ("running", "unknown"), ("cancelled", "unknown"), ("new_vendor_status", "unknown")):
            with self.subTest(status=status):
                self.checkpoint(status)
                self.assertEqual(self.verdict(), expected)

    def test_journal_overrides_stale_checkpoint(self):
        journal = self.session / "journal/0002.jsonl"
        self.write(journal, {"sequence": 2, "payload": {"delta": [{"op": "set_envelope", "state": {"latestTurn": {"status": "in_progress"}}}]}})
        self.assertEqual(self.verdict(), "busy")
        with journal.open("a") as stream:
            stream.write(json.dumps({"sequence": 3, "payload": {"delta": [{"op": "set_envelope", "state": {"latestTurn": {"status": "interrupted"}}}]}}) + '\n')
        self.assertEqual(self.verdict(), "idle")

    def test_ambiguous_missing_and_corrupt_are_unknown(self):
        other = self.session.parent / "other/meta.json"
        self.write(other, {"origin_directory": str(self.work)})
        self.assertEqual(self.verdict(), "unknown")
        other.unlink()
        self.projection.write_text("{")
        self.assertEqual(self.verdict(), "unknown")
        self.projection.unlink()
        self.assertEqual(self.verdict(), "unknown")

    def test_journal_unsupported_statuses_are_unknown(self):
        for status in ("running", "cancelled", "new_vendor_status"):
            with self.subTest(status=status):
                self.write(self.session / "journal/0002.jsonl", {"sequence": 2, "payload": {"delta": [{"op": "set_envelope", "state": {"latestTurn": {"status": status}}}]}})
                self.assertEqual(self.verdict(), "unknown")

    def test_incomplete_journal_does_not_claim_idle(self):
        journal = self.session / "journal/0002.jsonl"
        journal.parent.mkdir()
        journal.write_text('{"sequence":2')
        self.assertEqual(self.verdict(), "unknown")

    def test_unterminated_envelope_is_unknown_until_committed(self):
        self.checkpoint("in_progress")
        journal = self.session / "journal/0002.jsonl"
        journal.parent.mkdir()
        for sequence in (1, 2):
            with self.subTest(sequence=sequence):
                record = {"sequence": sequence, "payload": {"delta": [{"op": "set_envelope", "state": {"latestTurn": {"status": "completed"}}}]}}
                journal.write_text(json.dumps(record))
                self.assertEqual(self.verdict(), "unknown")
                with journal.open("a") as stream:
                    stream.write("\n")
                self.assertEqual(self.verdict(), "busy" if sequence == 1 else "idle")

    def test_torn_tail_after_committed_envelope_is_unknown(self):
        journal = self.session / "journal/0002.jsonl"
        self.write(journal, {"sequence": 2, "payload": {"delta": [{"op": "set_envelope", "state": {"latestTurn": {"status": "in_progress"}}}]}})
        record = {"sequence": 3, "payload": {"delta": [{"op": "set_envelope", "state": {"latestTurn": {"status": "completed"}}}]}}
        with journal.open("a") as stream:
            stream.write(json.dumps(record) + "\r")
        self.assertEqual(self.verdict(), "unknown")
        with journal.open("a") as stream:
            stream.write("\n")
        self.assertEqual(self.verdict(), "idle")

    def test_replacement_directory_ignores_previous_session(self):
        previous = self.root / "previous/session/meta.json"
        self.write(previous, {"origin_directory": str(self.work)})
        self.assertEqual(self.verdict(), "idle")

    def test_empty_tail_journal_keeps_checkpoint_state(self):
        journal = self.session / "journal/0002.jsonl"
        journal.parent.mkdir()
        journal.write_text("")
        self.assertEqual(self.verdict(), "idle")

    def test_checkpoint_publication_during_replay_is_unknown(self):
        spec = importlib.util.spec_from_file_location("vibe_state_reader", READER)
        reader = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(reader)
        journal_dir = self.session / "journal"
        journal = journal_dir / "0002.jsonl"
        original_glob = Path.glob
        for initial, latest in (("completed", "in_progress"), ("in_progress", "completed")):
            with self.subTest(initial=initial):
                self.write(self.session / "CURRENT", {"generation": "0001"})
                self.checkpoint(initial)
                self.write(journal, {"sequence": 2, "payload": {"delta": [{"op": "set_envelope", "state": {"latestTurn": {"status": latest}}}]}})

                def publish_checkpoints(path, pattern):
                    if path == journal_dir:
                        for generation in ("0002", "0003"):
                            self.write(self.session / "generations" / generation / "projection-state.json", {"snapshot_sequence": 2, "snapshot": {"latestTurn": {"status": latest}}})
                            self.write(self.session / "CURRENT", {"generation": generation})
                        self.projection.unlink()
                        journal.unlink()
                    return original_glob(path, pattern)

                with mock.patch.object(Path, "glob", publish_checkpoints):
                    self.assertEqual(reader.classify(self.session.parent, self.work), "unknown")

    def test_covered_journal_segments_are_skipped(self):
        self.write(self.projection, {"snapshot_sequence": 5, "snapshot": {"latestTurn": {"status": "completed"}}})
        journal_dir = self.session / "journal"
        journal_dir.mkdir()
        # Covered segment: last line sequence <= snapshot_sequence, so earlier
        # lines are never decoded.
        (journal_dir / "0001.jsonl").write_text(
            "not-json-at-all\n"
            + json.dumps({"sequence": 5, "payload": {"delta": []}})
            + "\n"
        )
        # Active segment: covered record <= snapshot_sequence is ignored while
        # uncovered sequence 6 is applied.
        (journal_dir / "0002.jsonl").write_text(
            json.dumps({"payload": {"delta": [{"op": "set_envelope", "state": {"latestTurn": {"status": "failed"}}}]}, "sequence": 4})
            + "\n"
            + json.dumps({"payload": {"delta": [{"op": "set_envelope", "state": {"latestTurn": {"status": "in_progress"}}}]}, "sequence": 6})
            + "\n"
        )
        self.assertEqual(self.verdict(), "busy")


if __name__ == "__main__":
    unittest.main()
