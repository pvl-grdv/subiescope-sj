"""End-to-end subprocess/ctypes tests. Every value comes from a synthetic DLL."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

from native_fixture import ROOT, compile_fixture


class LiveCaptureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.library = compile_fixture(Path(cls.temp.name))
        cls.serial = 0

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def run_capture(self, scenario="normal", extra=(), command="live"):
        type(self).serial += 1
        path = Path(self.temp.name) / f"capture-{self.serial}"
        trace = Path(self.temp.name) / f"native-{self.serial}.jsonl"
        env = dict(os.environ, FAKE_J2534_SCENARIO=scenario, FAKE_J2534_TRACE=str(trace),
                   FAKE_J2534_STALL_MS="15000")
        started = time.monotonic()
        result = subprocess.run([
            sys.executable, "-m", "subarukit", command, "--library", str(self.library),
            "--confirm-500k", "--duration", "1.2", *(("--rate", "5", "--timeout", "0.15") if command == "live" else ()),
            "--watchdog", "1.5", "--output", str(path), "--note", "synthetic offline fixture",
            *extra,
        ], cwd=ROOT, env=env, text=True, capture_output=True, timeout=8)
        elapsed = time.monotonic() - started
        self.assertTrue((path / "summary.json").exists(), result.stdout + result.stderr)
        summary = json.loads((path / "summary.json").read_text())
        events = [json.loads(line) for line in (path / "events.jsonl").read_text().splitlines()]
        self.assertTrue(trace.is_file(), f"{result.stderr} {summary}")
        calls = [json.loads(line) for line in trace.read_text().splitlines()]
        return result, summary, events, calls, elapsed, path

    def test_listen_records_raw_frames_with_no_requests_or_flow_control(self):
        result, summary, events, calls, _, path = self.run_capture(command="listen")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(summary["can_ids"], {"123": 1, "00000123": 1})
        self.assertEqual(summary["received_frames"], 2)
        self.assertEqual(summary["excluded_receive_events"], 1)
        self.assertEqual(summary["requests"], 0)
        self.assertFalse(any(e["event"] in ("tx", "request") for e in events))
        self.assertNotIn("PassThruWriteMsgs", [c["api"] for c in calls])
        connection, = [c for c in calls if c["api"] == "PassThruConnect"]
        self.assertEqual((connection["protocol"], connection["flags"], connection["baud"]), (5, 0x10000800, 500000))
        filt, = [c for c in calls if c["api"] == "PassThruStartMsgFilter"]
        self.assertEqual((filt["type"], filt["flow_size"]), (1, 0))
        self.assertEqual({c["ioctl"] for c in calls if c["api"] == "PassThruIoctl"}, {3})
        self.assertEqual((path / "frames.log").read_text().splitlines(),
                         ["(0.001000) op2 123#1234", "(0.002000) op2 00000123#"])
        self.assertFalse((path / "samples.csv").exists())

    def test_listen_empty_bus_and_overflow_keep_distinct_outcomes(self):
        result, summary, _, _, _, path = self.run_capture("no_response", command="listen")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(summary["received_frames"], 0)
        self.assertEqual((path / "frames.log").read_text(), "")
        result, summary, _, calls, _, _ = self.run_capture("overflow", command="listen")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((summary["buffer_overflows"], summary["received_frames"]), (1, 2))
        self.assertNotIn("PassThruClose", [c["api"] for c in calls])

    def test_listen_refused_flags_do_not_fall_back_to_active_channel(self):
        result, summary, _, calls, _, _ = self.run_capture("reject_listen", command="listen")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(summary["stop_reason"], "error")
        self.assertEqual(summary["last_driver_error"]["api"], "PassThruConnect")
        self.assertEqual([c["protocol"] for c in calls if c["api"] == "PassThruConnect"], [5])
        self.assertFalse(any(c["api"] in ("PassThruStartMsgFilter", "PassThruWriteMsgs") for c in calls))

    def test_capture_filters_indications_and_reports_per_parameter_rates(self):
        # Leave enough time for five samples even when the worker starts
        # slowly on a hosted runner. Keep the same request and sample checks.
        result, summary, events, calls, _, path = self.run_capture(extra=("--duration", "2.5"))
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertEqual(summary["stop_reason"], "completed")
        self.assertGreaterEqual(summary["valid_samples"], 5)
        samples = [e for e in events if e["event"] == "sample"]
        self.assertEqual({e["pid"] for e in samples}, {"05", "0C"})
        self.assertEqual({e["value"] for e in samples}, {90, 750})
        self.assertGreater(summary["indications"], summary["valid_samples"])
        self.assertTrue(summary["parameters"]["0C"]["max_gap_s"] > 0)
        starts = [e["t_monotonic"] for e in events if e["event"] == "request"]
        self.assertTrue(all(b - a >= 0.18 for a, b in zip(starts, starts[1:])))
        self.assertTrue((path / "samples.csv").read_text().startswith("utc,elapsed_s,pid,name,value,unit,latency_ms"))
        self.assertEqual(calls[-1]["api"], "PassThruClose")

    def test_missing_supported_pid_is_skipped_not_transmitted(self):
        result, summary, events, _, _, _ = self.run_capture(extra=("--profile", "thermal"))
        self.assertEqual(result.returncode, 0)
        request_pids = {e["pid"] for e in events if e["event"] == "request"}
        self.assertNotIn("46", request_pids)  # fixture does not support ambient temperature
        capability = next(e for e in events if e["event"] == "capabilities")
        self.assertIn("46", capability["skipped"])

    def test_timeout_wrong_ecu_and_wrong_pid_cannot_claim_success_or_reset(self):
        for scenario in ("no_response", "wrong_pid", "wrong_ecu", "negative", "overflow", "disconnect"):
            with self.subTest(scenario=scenario):
                result, summary, _, calls, _, _ = self.run_capture(scenario)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(summary["valid_samples"], 0)
                self.assertNotEqual(summary["stop_reason"], "completed")
                self.assertEqual(sum(c["api"] == "PassThruOpen" for c in calls), 1)
                self.assertFalse(any(c["api"] == "PassThruClose" for c in calls))

    def test_stalled_native_calls_are_killed_and_last_api_is_preserved(self):
        for scenario, expected_api in [("stall_read", "PassThruReadMsgs"),
                                       ("stall_write", "PassThruWriteMsgs"),
                                       ("stall_open", "PassThruOpen")]:
            with self.subTest(scenario=scenario):
                result, summary, events, calls, elapsed, _ = self.run_capture(scenario)
                self.assertNotEqual(result.returncode, 0)
                self.assertLess(elapsed, 4)
                self.assertEqual(summary["stop_reason"], "watchdog")
                self.assertEqual(summary["last_api"], expected_api)
                self.assertTrue(any(e["event"] == "watchdog" for e in events))
                self.assertEqual(sum(c["api"] == "PassThruOpen" for c in calls), 1)

    def test_stale_pid_is_logged_but_valid_reply_can_complete(self):
        result, summary, _, _, _, _ = self.run_capture("stale_pid")
        self.assertEqual(result.returncode, 0)
        self.assertGreater(summary["ignored_messages"], 0)
        self.assertGreater(summary["valid_samples"], 0)

    def test_worker_crash_does_not_crash_parent_or_lose_evidence(self):
        result, summary, _, calls, elapsed, _ = self.run_capture("crash")
        self.assertNotEqual(result.returncode, 0)
        self.assertLess(elapsed, 4)
        self.assertEqual(summary["stop_reason"], "worker_crash")
        self.assertEqual(sum(c["api"] == "PassThruOpen" for c in calls), 1)


if __name__ == "__main__":
    unittest.main()
