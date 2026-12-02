"""Drive the mixed CAN experiment on a deterministic, simulated bus."""
from contextlib import redirect_stderr, redirect_stdout
import csv
import io
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Event
import unittest
from unittest.mock import patch

from subarukit import cli, coexist, live
from subarukit.live import _worker as capture_worker
from subarukit.j2534 import CAN, ISO15765, Received
from subarukit.polling import CaptureError


class SimulatedAdapter:
    def __init__(self, *, atf_reply=True, raw_drops=False):
        self.now = 0
        self.atf_reply = atf_reply
        self.raw_drops = raw_drops
        self.waiting = False
        self.raw_reads_after_send = 0
        self.phase = None
        self.phase_reads = 0
        self.calls = []

    def battery_voltage(self):
        return 12.4

    def connect_listener(self):
        self.calls.append("raw")

    def connect_iso(self, request, response):
        self.calls.append(("iso", request, response))
        return 6, 601

    def write_request(self, channel, address, data, timeout_ms):
        self.calls.append(("request", channel, address, data))
        self.waiting = True
        self.raw_reads_after_send = 0

    def read_messages(self, timeout_ms, *, channel=None):
        if channel is None:
            self.now += 0.010
            self.raw_reads_after_send += self.waiting
            self.phase_reads += 1
            if self.phase == "dual_atf" and self.phase_reads <= 3:
                return 16, []
            if self.raw_drops and ("iso", 0x7E1, 0x7E9) in self.calls:
                return 16, []
            return 9, [Received(CAN, 0, int(self.now * 1e6), bytes.fromhex(can_id), 0)
                       for can_id in ("0000014000", "000000D400")]
        if self.waiting and self.atf_reply and self.raw_reads_after_send >= 2:
            self.waiting = False
            return 0, [
                Received(ISO15765, 2, 0, bytes.fromhex("000007E96210D2FF"), 0),
                Received(ISO15765, 0, 0, bytes.fromhex("000007E96210D23A"), 0),
            ]
        return 16, []

    def close_channel(self, channel, message_filter):
        self.calls.append(("close_iso", channel, message_filter))


class CoexistTests(unittest.TestCase):
    def run_simulation(self, driver, preset="atf"):
        events = []
        def emit(kind, **fields):
            events.append((kind, fields))
            if kind == "phase":
                driver.phase = fields["name"]
                driver.phase_reads = 0

        with patch.object(coexist.time, "monotonic", lambda: driver.now):
            coexist.capture_comparison(driver, emit, Event(), preset=preset)
        return events

    def test_same_device_keeps_reading_raw_while_waiting_for_each_bounded_request(self):
        driver = SimulatedAdapter()
        events = self.run_simulation(driver)
        self.assertEqual(driver.calls, ["raw", ("iso", 0x7E1, 0x7E9),
                         *[("request", 6, 0x7E1, bytes.fromhex("2210D2"))] * 4,
                         ("close_iso", 6, 601)])
        self.assertEqual([e["name"] for kind, e in events if kind == "phase"],
                         ["passive", "dual_idle", "dual_atf"])
        samples = [e for kind, e in events if kind == "sample"]
        self.assertEqual([e["value"] for e in samples], [8, 8, 8, 8])
        self.assertTrue(all(e["latency_ms"] >= 10 for e in samples))

    def test_lost_raw_traffic_after_connect_blocks_transmission(self):
        driver = SimulatedAdapter(raw_drops=True)
        with self.assertRaisesRegex(CaptureError, "dual_idle"):
            self.run_simulation(driver)
        self.assertEqual(driver.calls, ["raw", ("iso", 0x7E1, 0x7E9)])

    def test_missing_atf_reply_stops_after_one_request(self):
        driver = SimulatedAdapter(atf_reply=False)
        with self.assertRaisesRegex(CaptureError, "ATF response timeout"):
            self.run_simulation(driver)
        self.assertEqual(driver.calls, ["raw", ("iso", 0x7E1, 0x7E9),
                         ("request", 6, 0x7E1, bytes.fromhex("2210D2"))])

    def test_charging_reads_factual_fields_with_their_own_adapter_timestamps(self):
        driver = ChargingAdapter()
        events = self.run_simulation(driver, "charging")
        self.assertEqual([e["name"] for kind, e in events if kind == "phase"],
                         ["passive", "dual_idle", "dual_charging"])
        self.assertEqual(driver.calls, ["raw", ("iso", 0x7E0, 0x7E8),
                         *[("request", 6, 0x7E0, bytes.fromhex("22" + pid))
                           for pid in ("1321", "1322", "10B2", "1137") * 3], ("close_iso", 6, 601)])
        self.assertTrue(all(b - a >= 1 for a, b in zip(driver.writes, driver.writes[1:])))
        samples = [e for kind, e in events if kind == "sample"]
        self.assertEqual([round(e["value"], 3) for e in samples],
                         [13.5, -1.5, 42, 0, 13.5, 2.5, 42, 2, 13.5, -1.5, 42, 255])
        self.assertEqual([e["adapter_timestamp_us"] for e in samples], driver.reply_stamps)
        self.assertTrue(all(e["request_id"] == "7E0" and e["response_id"] == "7E8" for e in samples))
        self.assertEqual(len([e for kind, e in events if kind == "phase_end"]), 3)

    def test_charging_accepts_in_window_reply_across_uint32_adapter_clock_wrap(self):
        driver = ChargingAdapter("wrap")
        events = self.run_simulation(driver, "charging")
        samples = [e for kind, e in events if kind == "sample"]
        self.assertEqual(len(samples), 12)
        self.assertGreater(samples[0]["tx_adapter_timestamp_us"], samples[0]["adapter_timestamp_us"])
        self.assertEqual((samples[0]["adapter_timestamp_us"] - samples[0]["tx_adapter_timestamp_us"]) % 2**32, 1500)

    def test_charging_does_not_publish_or_retry_unconfirmed_exchange(self):
        for fault in ("stale", "no_tx_confirmation", "wrong_did", "negative", "overflow"):
            with self.subTest(fault=fault):
                driver = ChargingAdapter(fault)
                with self.assertRaises(CaptureError):
                    self.run_simulation(driver, "charging")
                self.assertEqual(len(driver.writes), 1)

    def test_charging_refuses_motion_before_writing_and_stops_on_subsequent_motion(self):
        for fault, expected in [("moving", 0), ("moves_after_send", 1), ("no_cvtf", 0), ("iso_never_empty", 0)]:
            with self.subTest(fault=fault):
                driver = ChargingAdapter(fault)
                with self.assertRaises(CaptureError):
                    self.run_simulation(driver, "charging")
                self.assertEqual(len(driver.writes), expected)

    def test_cli_requires_stationary_confirmation_and_records_a_complete_charging_capture(self):
        with TemporaryDirectory() as tmp:
            output = Path(tmp) / "capture"
            dummy = Path(tmp) / "synthetic.dylib"
            dummy.touch()
            args = ["coexist", "--preset", "charging", "--confirm-500k", "--library", str(dummy), "--output", str(output)]
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                cli.main(args)
            self.assertFalse(output.exists())
            with patch.object(live, "_worker", simulated_charging_worker), redirect_stdout(io.StringIO()):
                self.assertEqual(cli.main(args + ["--confirm-parked-12002"]), 0)
            with (output / "samples.csv").open() as recorded:
                rows = list(csv.DictReader(recorded))
            self.assertEqual(len(rows), 12)
            self.assertEqual({r["pid"] for r in rows}, {"1321", "1322", "10B2", "1137"})
            self.assertEqual([(r["value"], r["unit"]) for r in rows if r["pid"] == "1137"],
                             [("0", "code"), ("2", "code"), ("255", "code")])
            self.assertTrue(all(int(r["adapter_timestamp_us"]) - int(r["tx_adapter_timestamp_us"]) == 1500 for r in rows))
            summary = json.loads((output / "summary.json").read_text())
            self.assertEqual((summary["comparison_preset"], summary["requests"], summary["valid_samples"]), ("charging", 12, 12))
            self.assertEqual(summary["buffer_overflows"], 0)
            for phase in summary["comparison"].values():
                self.assertTrue(phase["completed"])
                self.assertGreater(phase["streams"]["362"]["count"], 0)
                self.assertGreater(phase["streams"]["368"]["count"], 0)
            header = json.loads((output / "events.jsonl").read_text().splitlines()[0])
            self.assertEqual(header["diagnostic"]["payloads"], ["221321", "221322", "2210B2", "221137"])
            self.assertEqual(header["phases"], {"passive": 5, "dual_idle": 5, "dual_charging": 13})
            self.assertIn(" op2 362#", (output / "frames.log").read_text())


class ChargingAdapter(SimulatedAdapter):
    def __init__(self, fault=None):
        super().__init__()
        self.fault = fault
        self.writes = []
        self.reply_stamps = []
        self.last_request = None

    def write_request(self, channel, address, data, timeout_ms):
        super().write_request(channel, address, data, timeout_ms)
        self.writes.append(self.now)
        self.last_request = data

    def read_messages(self, timeout_ms, *, channel=None):
        if channel is None:
            self.now += .01
            stamp = int(self.now * 1e6)
            moving = self.fault == "moving" or (self.fault == "moves_after_send" and self.writes)
            return 0, [Received(CAN, 0, stamp, addr.to_bytes(4, "big") +
                                bytes([1 if moving and addr == 0xD4 else 0]) + bytes(7), 0)
                       for addr in (0x140, 0xD4, 0x362, 0x368) if self.fault != "no_cvtf" or addr != 0x368]
        if self.fault == "iso_never_empty":
            return 0, [Received(ISO15765, 0, 100, bytes.fromhex("000007E8410580"), 0)]
        if not self.waiting:
            return 16, []
        self.waiting = False
        if self.fault == "overflow":
            return 18, []
        tx = int(self.writes[-1] * 1e6)
        if self.fault == "wrap":
            tx = (2**32 - 1000 + tx - int(self.writes[0] * 1e6)) % 2**32
        rx = (tx - 100 if self.fault == "stale" else tx + 1500) % 2**32
        self.reply_stamps.append(rx)
        mode_code = {4: "00", 8: "02", 12: "FF"}.get(len(self.writes), "00")
        data = {
            bytes.fromhex("221321"): "62132134BC",
            bytes.fromhex("221322"): "621322001E7EA4",
            bytes.fromhex("2210B2"): "6210B22A",
            bytes.fromhex("221137"): "621137" + mode_code,
        }[self.last_request]
        if self.last_request == bytes.fromhex("221322") and len(self.writes) == 6:
            data = "621322" + (2_002_500).to_bytes(4, "big").hex()
        if self.fault == "negative":
            data = "7F2231"
        elif self.fault == "wrong_did":
            data = "62132034BC"
        events = [] if self.fault == "no_tx_confirmation" else [Received(ISO15765, 9, tx, bytes.fromhex("000007E0"), 0)]
        return 0, events + [Received(ISO15765, 0, rx, bytes.fromhex("000007E8410580"), 0),
                            Received(ISO15765, 0, rx, bytes.fromhex("000007E8" + data), 0)]


def simulated_charging_worker(config, sender, stop):
    """Run the actual worker, supervisor and journal writer on a deterministic Python adapter."""
    clock_origin = coexist.time.monotonic()

    class Adapter(ChargingAdapter):
        def __init__(self, path, emit):
            super().__init__()
            self.emit = emit

        def open(self):
            pass

        def close(self):
            pass

        def version(self):
            return {"library": "openport-j2534 0.5.0", "api": "04.04"}

        def read_messages(self, timeout_ms, *, channel=None):
            status, messages = super().read_messages(timeout_ms, channel=channel)
            for msg in messages:
                self.emit("rx", channel=channel or 1, protocol=msg.protocol, data=msg.data.hex().upper(),
                          status=msg.status, timestamp_us=msg.timestamp_us, extra_data_index=msg.extra_data_index)
            return status, messages

    adapter = None

    def create(path, emit):
        nonlocal adapter
        adapter = Adapter(path, emit)
        return adapter

    with patch.object(live, "J2534", create), patch.object(coexist.time, "monotonic", lambda: clock_origin + (adapter.now if adapter else 0)):
        capture_worker(config, sender, stop)
