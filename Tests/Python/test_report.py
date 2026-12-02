"""Synthetic journal recovery and rate-accounting checks; no vehicle claims."""
import json
from pathlib import Path
import tempfile
import unittest

from subarukit.report import summarize


def sample(stamp, pid="0C", value=750):
    return {"event": "sample", "elapsed_s": stamp, "pid": pid,
            "name": "rpm" if pid == "0C" else "coolant",
            "unit": "rpm" if pid == "0C" else "degC",
            "value": value, "latency_ms": 4.0}


class ReportTests(unittest.TestCase):
    def report(self, records, raw_tail=""):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "events.jsonl"
            path.write_text("".join(json.dumps(e) + "\n" for e in records) + raw_tail,
                            encoding="utf-8")
            return summarize(path)

    def test_invalid_sample_record_is_skipped_without_losing_valid_samples(self):
        result = self.report([
            {"event": "session", "elapsed_s": 0},
            {"event": "poll_start", "elapsed_s": 0.1},
            sample(0.2),
            {"event": "sample", "elapsed_s": 0.3, "pid": "0C"},
            {"event": "poll_end", "elapsed_s": 0.5},
            {"event": "session_end", "elapsed_s": 0.6, "reason": "completed"},
        ])
        self.assertEqual(result["bad_log_lines"], 1)
        self.assertEqual(result["valid_samples"], 1)
        self.assertEqual(result["parameters"]["0C"]["samples"], 1)
        self.assertNotEqual(result["stop_reason"], "completed")

    def test_malformed_event_shape_is_reported_without_traceback(self):
        for invalid in ([], None, {"event": []},
                        {"event": "session_end", "elapsed_s": 0.3}):
            with self.subTest(invalid=invalid):
                result = self.report([
                    {"event": "poll_start", "elapsed_s": 0.1},
                    sample(0.2),
                    invalid,
                ])
                self.assertEqual(result["valid_samples"], 1)
                self.assertGreaterEqual(result["bad_log_lines"], 1)
                self.assertNotEqual(result["stop_reason"], "completed")

    def test_truncated_tail_preserves_preceding_evidence(self):
        result = self.report([
            {"event": "poll_start", "elapsed_s": 0.1},
            sample(0.2),
            {"event": "api_begin", "elapsed_s": 0.3, "api": "PassThruReadMsgs"},
        ], raw_tail='{"event":"sample","elapsed_s":0.4')
        self.assertEqual(result["valid_samples"], 1)
        self.assertEqual(result["bad_log_lines"], 1)
        self.assertEqual(result["last_api"], "PassThruReadMsgs")
        self.assertNotEqual(result["stop_reason"], "completed")

    def test_rates_exclude_discovery_and_normal_cleanup_time(self):
        result = self.report([
            {"event": "session", "elapsed_s": 0},
            {"event": "request", "elapsed_s": 0.2, "phase": "capabilities"},
            {"event": "poll_start", "elapsed_s": 1},
            {"event": "request", "elapsed_s": 1.09, "phase": "live"},
            sample(1.1),
            {"event": "request", "elapsed_s": 1.29, "phase": "live"},
            sample(1.3, "05", 90),
            {"event": "poll_end", "elapsed_s": 1.5},
            {"event": "session_end", "elapsed_s": 2, "reason": "completed"},
        ])
        self.assertEqual(result["requests"], 3)
        self.assertEqual(result["measurement_requests"], 2)
        self.assertAlmostEqual(result["poll_duration_s"], 0.5)
        self.assertAlmostEqual(result["aggregate_hz"], 4)
        self.assertAlmostEqual(result["parameters"]["0C"]["rate_hz"], 2)
        self.assertAlmostEqual(result["parameters"]["05"]["rate_hz"], 2)
        self.assertAlmostEqual(result["last_good_age_s"], 0.7)


if __name__ == "__main__":
    unittest.main()
