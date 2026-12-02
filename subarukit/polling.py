"""Serialized request scheduling; this module never loads a native library."""
# SPDX-License-Identifier: GPL-3.0-or-later
import time

from .obd import classify_response, decode_pid, supported_pids


class CaptureError(RuntimeError):
    pass


class Cancelled(Exception):
    pass


class CaptureFinished(Exception):
    pass


class Poller:
    def __init__(self, driver, emit, stop, rate: float, timeout: float):
        self.driver, self.emit, self.stop = driver, emit, stop
        self.interval, self.timeout = 1 / rate, timeout
        self.next_send = 0.0
        self.sequence = 0

    def _read(self, timeout_ms=20):
        rc, messages = self.driver.read_messages(timeout_ms)
        if rc == 18:
            self.emit("buffer_overflow", code=rc, surviving_messages=len(messages))
            raise CaptureError("Receive overflow: surviving bytes recorded; sample continuity lost")
        if rc not in (0, 9, 16):
            raise CaptureError(f"ReadMsgs error {rc}; partial raw messages retained")
        return messages

    def idle_until(self, deadline: float):
        """Drain the adapter while waiting; never build an unconsumed RX backlog."""
        while time.monotonic() < deadline:
            if self.stop.is_set():
                raise Cancelled()
            remaining = deadline - time.monotonic()
            for message in self._read(min(20, max(0, int(remaining * 1000)))):
                self.emit("unsolicited", status=message.status, data=message.data.hex().upper())
            self.stop.wait(min(0.005, max(0, deadline - time.monotonic())))

    def exchange(self, pid: int, phase: str, stop_at: float | None = None):
        self.idle_until(min(self.next_send, stop_at) if stop_at is not None else self.next_send)
        if self.stop.is_set():
            raise Cancelled()
        if stop_at is not None and time.monotonic() >= stop_at:
            raise CaptureFinished()
        self.sequence += 1
        started = time.monotonic()
        # Schedule from this actual send, not a past slot: no catch-up bursts.
        self.next_send = started + self.interval
        self.emit("request", sequence=self.sequence, pid=f"{pid:02X}", phase=phase)
        self.driver.write_pid(pid, int(self.timeout * 1000))
        # Native write and ECU wait are separate budgets. The driver may return
        # a successful write after substantial OS/adapter latency.
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            if self.stop.is_set():
                raise Cancelled()
            messages = self._read(min(20, max(0, int((deadline - time.monotonic()) * 1000))))
            matched = None
            for message in messages:
                kind, payload = classify_response(message.protocol, message.status, message.data, pid)
                if kind == "negative":
                    self.emit("negative_response", pid=f"{pid:02X}", payload=payload.hex().upper())
                    raise CaptureError(f"ECU rejected Mode01 PID {pid:02X}: {payload.hex().upper()}")
                if kind in ("invalid_status", "malformed"):
                    self.emit("invalid_response", pid=f"{pid:02X}", reason=kind)
                    raise CaptureError(f"Invalid J2534 response ({kind}); raw bytes retained")
                if kind == "response" and matched is None:
                    matched = payload
                else:
                    self.emit("indication" if kind == "indication" else "ignored_message",
                              pid=f"{pid:02X}", reason=kind, data=message.data.hex().upper())
            if matched is not None:
                return matched, (time.monotonic() - started) * 1000
            self.stop.wait(min(0.005, max(0, deadline - time.monotonic())))
        self.emit("response_timeout", pid=f"{pid:02X}", phase=phase, timeout_s=self.timeout)
        raise CaptureError(f"No matching ECU response for PID {pid:02X}; no automatic retry")

    def discover(self, requested: list[int]) -> list[int]:
        found = set()
        for base in (0, 0x20, 0x40):
            if base and (base not in found or max(requested) <= base):
                break
            payload, latency = self.exchange(base, "capabilities")
            page = supported_pids(base, payload)
            found.update(page)
            self.emit("capability_page", pid=f"{base:02X}", supported=[f"{p:02X}" for p in sorted(page)],
                      payload=payload.hex().upper(), latency_ms=latency)
        active = [p for p in requested if p in found]
        self.emit("capabilities", supported=[f"{p:02X}" for p in sorted(found)],
                  active=[f"{p:02X}" for p in active], skipped=[f"{p:02X}" for p in requested if p not in found])
        if not active:
            raise CaptureError("ECU advertises none of this profile's measurements")
        return active

    def capture(self, requested: list[int], duration: float):
        active = self.discover(requested)
        started = time.monotonic()
        end = started + duration
        battery_due = started + 5
        self.emit("poll_start", pids=[f"{p:02X}" for p in active], duration_s=duration)
        index = 0
        while time.monotonic() < end:
            if self.next_send >= end:
                self.idle_until(end)
                break
            if time.monotonic() >= battery_due:
                check_voltage(self.driver, self.emit)
                battery_due = time.monotonic() + 5
            try:
                payload, latency = self.exchange(active[index % len(active)], "live", stop_at=end)
            except CaptureFinished:
                break
            decoded = decode_pid(active[index % len(active)], payload)
            self.emit("sample", **decoded, payload=payload.hex().upper(), latency_ms=latency,
                      sequence=self.sequence)
            index += 1
        self.emit("poll_end")
        if index == 0:
            raise CaptureError("Capture ended with no live measurements; increase duration")


def check_voltage(driver, emit):
    voltage = driver.battery_voltage()
    emit("adapter_voltage", voltage_v=voltage)
    # A configurable diagnostic threshold is intentionally not a battery-health claim.
    # USB-only probes previously read ~0.3 V on the target, so this is a useful gate.
    if not 10.5 <= voltage <= 16.0:
        raise CaptureError(f"OBD supply reading {voltage:.2f} V outside capture range 10.5–16.0 V")
