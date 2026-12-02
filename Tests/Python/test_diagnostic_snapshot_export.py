import json
import tempfile
import unittest
from pathlib import Path

from tools.research.export_diagnostic_snapshot import observations, read_reports


class SnapshotExportTests(unittest.TestCase):
    def test_status_bytes_require_a_qualified_format_for_sae_labels(self):
        request = bytes.fromhex("19 02 FF")
        reply = bytes.fromhex("59 02 FF 00 01 23 08 99 01 23 0A")
        raw = observations(request, reply)
        qualified = observations(request, reply, sae16=True)
        self.assertEqual([row["label"] for row in raw[1:]], ["00 01 23", "99 01 23"])
        self.assertEqual(qualified[1], {"label": "P0123", "value": "Status 0x08", "detail": "Recorded DTC: 00 01 23"})
        self.assertEqual(qualified[2], raw[2])
        self.assertEqual(observations(request, bytes.fromhex("7F 19 11"))[0]["label"], "Negative response")
        with self.assertRaises(ValueError):
            observations(request, reply[:-1])

    def test_failed_missing_and_unmatched_exchanges_cannot_produce_a_snapshot(self):
        command = {"event": "command", "command": {"operation": "exchange", "payload": [3],
                   "endpoint": {"requestID": 0x700, "responseID": 0x708, "extendedID": False, "baudRate": 500000}}}
        reply = {"event": "response", "utc": "2026-01-01T15:00:00+00:00", "name": "Recorded codes",
                 "reply": {"responseID": 0x708, "payload": [0x43, 0]}}
        stop = {"event": "stop", "reason": "completed"}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "events.jsonl"

            def read(events):
                path.write_text("".join(json.dumps(event) + "\n" for event in events), encoding="utf-8")
                return read_reports(path, 1, {}, set())

            self.assertEqual(read([command, reply, stop])[0]["rows"][0]["value"], "No codes reported")
            timed = {**reply, "reply": {**reply["reply"], "receivedAt": 788972400.123456}}
            self.assertEqual(read([command, timed, stop])[0]["capturedAt"], 788972400.123456)
            other = {**reply, "reply": {**reply["reply"], "responseID": 0x709}}
            for events in ([command, stop], [command, other, stop], [reply, stop], [command, reply],
                           [command, reply, {"event": "stop", "reason": "timeout"}]):
                with self.subTest(events=events), self.assertRaises(ValueError):
                    read(events)
