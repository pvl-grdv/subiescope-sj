"""Deterministic scheduling regressions; no native library or vehicle is used."""
import unittest
from unittest.mock import patch

from subarukit.j2534 import Received
from subarukit.polling import CaptureError, Poller


class Clock:
    def __init__(self):
        self.now = 0.0

    def monotonic(self):
        return self.now

    def advance(self, seconds):
        self.now += max(0.0, seconds)


class Stop:
    def __init__(self, clock):
        self.clock = clock

    def is_set(self):
        return False

    def wait(self, seconds):
        self.clock.advance(seconds)
        return False


class SyntheticDriver:
    """Successful writes enqueue real-shaped replies; delays advance a fake clock."""

    def __init__(self, clock, write_delay=0.0, battery_delay=0.0):
        self.clock = clock
        self.write_delay = write_delay
        self.battery_delay = battery_delay
        self.queue = []
        self.sends = []
        self.read_calls = 0

    def write_pid(self, pid, timeout_ms):
        self.sends.append((self.clock.now, pid, timeout_ms))
        self.clock.advance(self.write_delay)
        payload = {
            0x00: bytes.fromhex("410008100000"),  # coolant and RPM only
            0x05: bytes.fromhex("410582"),
            0x0C: bytes.fromhex("410C0BB8"),
        }[pid]
        self.queue.append(Received(6, 0, 0, bytes.fromhex("000007E8") + payload, 0))

    def read_messages(self, timeout_ms):
        self.read_calls += 1
        if self.queue:
            messages, self.queue = self.queue, []
            return 9, messages  # A partial timeout still carries a valid reply.
        self.clock.advance(timeout_ms / 1000)
        return 16, []

    def battery_voltage(self):
        self.clock.advance(self.battery_delay)
        return 12.5


class PollingTimingTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.events = []
        patcher = patch("subarukit.polling.time.monotonic", self.clock.monotonic)
        patcher.start()
        self.addCleanup(patcher.stop)

    def emit(self, event, **fields):
        self.events.append({"event": event, "elapsed_s": self.clock.now, **fields})

    def poller(self, driver, rate=5.0, timeout=0.1):
        return Poller(driver, self.emit, Stop(self.clock), rate, timeout)

    def test_ecu_response_budget_starts_after_successful_native_write(self):
        # A successful native call can include adapter/OS latency. It must not
        # consume the separate ECU response budget or prevent reading its reply.
        driver = SyntheticDriver(self.clock, write_delay=0.11)
        payload, latency_ms = self.poller(driver).exchange(0x0C, "live")
        self.assertEqual(payload, bytes.fromhex("410C0BB8"))
        self.assertGreaterEqual(driver.read_calls, 1)
        self.assertGreaterEqual(latency_ms, 110)
        self.assertFalse(any(e["event"] == "response_timeout" for e in self.events))

    def test_voltage_read_cannot_start_another_request_after_capture_deadline(self):
        driver = SyntheticDriver(self.clock, battery_delay=0.4)
        self.poller(driver).capture([0x0C, 0x05], duration=5.3)
        poll_start = next(e["elapsed_s"] for e in self.events if e["event"] == "poll_start")
        deadline = poll_start + 5.3
        live_sends = [(stamp, pid) for stamp, pid, _ in driver.sends if pid != 0]
        self.assertTrue(live_sends)
        self.assertTrue(all(stamp < deadline for stamp, _ in live_sends),
                        f"New measurement request after deadline {deadline}: {live_sends[-3:]}")

    def test_finished_capture_without_any_live_sample_is_not_success(self):
        # Both settings are accepted by the CLI. Capability discovery leaves
        # the next permitted send at 2 seconds, beyond this 1-second capture.
        driver = SyntheticDriver(self.clock)
        with self.assertRaises(CaptureError):
            self.poller(driver, rate=0.5).capture([0x0C, 0x05], duration=1.0)
        self.assertFalse(any(e["event"] == "sample" for e in self.events))

    def test_slow_successful_calls_do_not_cause_catch_up_bursts(self):
        driver = SyntheticDriver(self.clock, write_delay=0.35)
        self.poller(driver, rate=5.0, timeout=0.5).capture([0x0C, 0x05], duration=1.5)
        times = [stamp for stamp, _, _ in driver.sends]
        self.assertGreaterEqual(len(times), 3)
        self.assertTrue(all(b - a >= 0.2 for a, b in zip(times, times[1:])))


if __name__ == "__main__":
    unittest.main()
