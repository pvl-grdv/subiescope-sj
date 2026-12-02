"""Bounded J2534 coexistence experiment for the verified Forester SJ route."""
# SPDX-License-Identifier: GPL-3.0-or-later
from dataclasses import dataclass
import time

from .j2534 import CAN, ISO15765
from .polling import Cancelled, CaptureError, check_voltage

REQUEST_ID = 0x7E1
RESPONSE_ID = 0x7E9
REQUEST = bytes.fromhex("22 10 D2")
POSITIVE_REPLY = bytes.fromhex("62 10 D2")
WATCH_IDS = ("140", "0D4")
CHARGING_WATCH_IDS = (*WATCH_IDS, "362", "368")
RAW_STALE_SECONDS = 0.5
PHASES = {"passive": 5, "dual_idle": 5, "dual_atf": 8}
READ_INTERVAL_SECONDS = 2
RESPONSE_TIMEOUT_SECONDS = 0.75
MAX_REQUESTS = 4


def _receive(driver, emit, timeout, channel=None):
    status, messages = driver.read_messages(timeout, channel=channel)
    if status == 18:
        emit("buffer_overflow", channel=channel, code=status, surviving_messages=len(messages))
        raise CaptureError("Receive overflow; surviving messages were retained")
    if status not in (0, 9, 16):
        raise CaptureError(f"ReadMsgs returned {status}; surviving messages were retained")
    return messages


@dataclass(frozen=True)
class Read:
    pid: str
    name: str
    width: int
    divisor: int
    offset: int
    unit: str

    @property
    def request(self):
        return bytes.fromhex("22" + self.pid)

    def decode(self, payload):
        prefix = b"\x62" + self.request[1:]
        if not payload.startswith(prefix) or len(payload) != len(prefix) + self.width:
            raise CaptureError(f"Unexpected response to {self.pid}; raw message retained")
        value = int.from_bytes(payload[len(prefix):], "big")
        return (value if self.divisor == 1 else value / self.divisor) + self.offset


ATF = Read("10D2", "ATF temperature", 1, 1, -50, "°C")
CHARGING_READS = (Read("1321", "Battery terminal voltage (ECM)", 2, 1000, 0, "V"),
                  Read("1322", "Battery charge/discharge current", 4, 1000, -2000, "A"),
                  Read("10B2", "Alternator duty command", 1, 1, 0, "%"),
                  Read("1137", "Alternator control mode", 1, 1, 0, "code"))
CHARGING_ROUNDS = 3
CHARGING_INTERVAL = 1.0
CHARGING_PHASES = {"passive": 5, "dual_idle": 5, "dual_charging": 13}


def comparison_metadata(preset):
    if preset == "atf":
        return {"phases": PHASES, "diagnostic": {
            "protocol": "ISO15765", "request": f"{REQUEST_ID:03X}", "response": f"{RESPONSE_ID:03X}",
            "payload": REQUEST.hex().upper(), "max_requests": MAX_REQUESTS,
            "interval_s": READ_INTERVAL_SECONDS, "timeout_s": RESPONSE_TIMEOUT_SECONDS}}
    if preset != "charging":
        raise ValueError("Unknown comparison preset")
    return {"comparison_preset": "charging", "phases": CHARGING_PHASES, "stationary_wheel_id": "0D4",
            "diagnostic": {"protocol": "ISO15765", "request": "7E0", "response": "7E8",
                           "payloads": [r.request.hex().upper() for r in CHARGING_READS],
                           "rounds": CHARGING_ROUNDS, "max_requests": len(CHARGING_READS) * CHARGING_ROUNDS,
                           "interval_s": CHARGING_INTERVAL, "timeout_s": RESPONSE_TIMEOUT_SECONDS}}


def _read_raw(driver, emit, watch, last_seen, charging):
    for message in _receive(driver, emit, 5):
        if message.protocol != CAN or message.status or not 4 <= len(message.data) <= 12:
            continue
        identifier = int.from_bytes(message.data[:4], "big")
        if identifier not in watch:
            continue
        if charging and len(message.data) != 12:
            raise CaptureError(f"Unexpected DLC for watched CAN ID {identifier:03X}")
        if charging and identifier == 0xD4 and any(message.data[4:]):
            raise CaptureError("Wheel speed changed; stationary charging comparison stopped")
        last_seen[identifier] = time.monotonic()


@dataclass
class PendingRead:
    read: Read
    sequence: int
    sent_at: float
    deadline: float
    tx_stamp: int | None = None

    def receive(self, message, emit, tx_id, rx_id, charging):
        address = int.from_bytes(message.data[:4], "big")
        # The bisak driver's TX-complete indication uses the outgoing address.
        if charging and address == tx_id and message.status == 9:
            if self.tx_stamp is not None:
                raise CaptureError("Ambiguous diagnostic transmit confirmation")
            self.tx_stamp = message.timestamp_us
            return False
        if address != rx_id:
            return False
        if message.status & (0x01 | 0x02 | 0x08):
            emit("indication", data=message.data.hex().upper(), status=message.status)
            return False
        payload = message.data[4:]
        if charging:
            # Other testers' functional Mode 01 replies can share 7E8.
            if payload[:1] not in (b"\x62", b"\x7f"):
                emit("unrelated_reply", data=message.data.hex().upper(), status=message.status)
                return False
            # An old positive for the same DID is not a sample. Adapter microseconds wrap at 2^32.
            if self.tx_stamp is None or (message.timestamp_us - self.tx_stamp) % 2**32 > RESPONSE_TIMEOUT_SECONDS * 1e6:
                emit("unconfirmed_reply", data=message.data.hex().upper(), adapter_timestamp_us=message.timestamp_us)
                return False
        if message.status == 0 and payload[:2] == b"\x7f\x22":
            emit("negative_response", pid=self.read.pid, payload=payload.hex().upper())
            raise CaptureError(f"Negative response during {self.read.name} read" if charging else "TCM rejected the ATF read")
        if message.status:
            raise CaptureError(f"Invalid diagnostic response during {self.read.name} read")
        if time.monotonic() >= self.deadline:
            return False
        value = self.read.decode(payload)
        if self.read.pid == "10B2" and value > 100:
            raise CaptureError("Alternator duty command outside the documented percentage range")
        timing = {"request_id": f"{tx_id:03X}", "response_id": f"{rx_id:03X}", "adapter_timestamp_us": message.timestamp_us,
                  "tx_adapter_timestamp_us": self.tx_stamp} if charging else {}
        emit("sample", pid=self.read.pid, name=self.read.name, value=value, unit=self.read.unit,
             latency_ms=(time.monotonic() - self.sent_at) * 1000, sequence=self.sequence, payload=payload.hex().upper(), **timing)
        return True


def _capture_phase(driver, emit, stop, phase, diagnostic_channel=None, *, charging=False):
    if stop.is_set():
        raise Cancelled()
    check_voltage(driver, emit)
    duration = (CHARGING_PHASES if charging else PHASES)[phase]
    emit("phase", name=phase, duration_s=duration)
    start = time.monotonic()
    end = start + duration
    next_request = start
    supply_due = start + 5
    request_sequence = 0
    schedule = CHARGING_READS * CHARGING_ROUNDS if charging else (ATF,) * MAX_REQUESTS
    tx_id, rx_id = (0x7E0, 0x7E8) if charging else (REQUEST_ID, RESPONSE_ID)
    watch = tuple(int(i, 16) for i in (CHARGING_WATCH_IDS if charging else WATCH_IDS))
    pending = None
    last_seen = {}

    def fresh(now):
        return all(now - last_seen.get(address, float("-inf")) < RAW_STALE_SECONDS for address in watch)

    active = phase in ("dual_atf", "dual_charging")
    if active:
        emit("poll_start", duration_s=duration)
    while time.monotonic() < end:
        if stop.is_set():
            raise Cancelled()
        if charging and time.monotonic() >= supply_due:
            check_voltage(driver, emit)
            supply_due = time.monotonic() + 5
        _read_raw(driver, emit, watch, last_seen, charging)
        now = time.monotonic()
        if charging and not fresh(now) and now >= start + RAW_STALE_SECONDS:
            raise CaptureError(f"Missing recent raw comparison traffic during {phase}")
        if diagnostic_channel is None:
            continue
        messages = _receive(driver, emit, 0, diagnostic_channel)
        for message in messages:
            if message.protocol != ISO15765:
                continue
            if pending is None:
                emit("unsolicited", data=message.data.hex().upper(), status=message.status)
            elif pending.receive(message, emit, tx_id, rx_id, charging):
                pending = None
        now = time.monotonic()
        if pending is not None and now >= pending.deadline:
            emit("response_timeout", pid=pending.read.pid, phase=phase, timeout_s=RESPONSE_TIMEOUT_SECONDS)
            raise CaptureError("Charging response timeout" if charging else "ATF response timeout")
        if active and pending is None and request_sequence < len(schedule) and next_request <= now < end - RESPONSE_TIMEOUT_SECONDS:
            if stop.is_set():
                raise Cancelled()
            if not fresh(now):
                if request_sequence == 0 and now < start + RAW_STALE_SECONDS:
                    continue
                raise CaptureError(f"Missing recent raw traffic on 140 or 0D4 during {phase}")
            if charging and messages:
                if now >= next_request + RAW_STALE_SECONDS:
                    raise CaptureError("ISO15765 queue remained busy before send; request not sent")
                continue
            read = schedule[request_sequence]
            request_sequence += 1
            emit("request", sequence=request_sequence, pid=read.pid, phase="live")
            sent_at = time.monotonic()
            driver.write_request(diagnostic_channel, tx_id, read.request, int(RESPONSE_TIMEOUT_SECONDS * 1000))
            next_request = time.monotonic() + CHARGING_INTERVAL if charging else sent_at + READ_INTERVAL_SECONDS
            deadline = (sent_at if charging else time.monotonic()) + RESPONSE_TIMEOUT_SECONDS
            pending = PendingRead(read, request_sequence, sent_at, deadline)
    if pending is not None:
        emit("response_timeout", pid=schedule[request_sequence - 1].pid, phase=phase, timeout_s=RESPONSE_TIMEOUT_SECONDS)
        raise CaptureError(f"Response timeout before {phase} ended")
    if active:
        emit("poll_end")
        if request_sequence != len(schedule):
            raise CaptureError(f"{phase} did not complete its scheduled requests")
    now = time.monotonic()
    if not fresh(now):
        raise CaptureError(f"Missing recent raw traffic during {phase}")
    emit("phase_end", name=phase)


def capture_comparison(driver, emit, stop, preset="atf"):
    if preset not in ("atf", "charging"):
        raise ValueError("Unknown comparison preset")
    charging = preset == "charging"
    driver.connect_listener()
    _capture_phase(driver, emit, stop, "passive", charging=charging)
    if stop.is_set():
        raise Cancelled()
    channel, message_filter = driver.connect_iso(0x7E0, 0x7E8) if charging else driver.connect_iso(REQUEST_ID, RESPONSE_ID)
    try:
        _capture_phase(driver, emit, stop, "dual_idle", channel, charging=charging)
        _capture_phase(driver, emit, stop, "dual_charging" if charging else "dual_atf", channel, charging=charging)
    except Cancelled:
        driver.close_channel(channel, message_filter)
        raise
    driver.close_channel(channel, message_filter)
