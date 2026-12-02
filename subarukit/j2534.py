"""Thin binding for the pinned bisak openport-j2534 native-long ABI.

Use only inside the supervised worker. This is deliberately not a generic
Windows J2534 binding or a replacement OpenPort/ISO-TP implementation.
"""
# SPDX-License-Identifier: GPL-3.0-or-later
import ctypes as C
from dataclasses import dataclass
import os
from pathlib import Path

from .obd import request_for_pid

UPSTREAM_COMMIT = "364440ee8652035415971ab0692aa1cb80b23fae"
U = C.c_ulong
P = C.POINTER
ISO15765 = 6
CAN = 5
CAN_ID_BOTH = 0x800
SNIFF_MODE = 0x10000000
FRAME_PAD = 0x40
MAX_DATA = 4128


class PassThruMessage(C.Structure):
    _fields_ = [(name, U) for name in (
        "ProtocolID", "RxStatus", "TxFlags", "Timestamp", "DataSize", "ExtraDataIndex"
    )] + [("Data", C.c_ubyte * MAX_DATA)]


class Config(C.Structure):
    _fields_ = [("Parameter", U), ("Value", U)]


class ConfigList(C.Structure):
    _fields_ = [("NumOfParams", U), ("ConfigPtr", P(Config))]


@dataclass(frozen=True)
class Received:
    protocol: int
    status: int
    timestamp_us: int
    data: bytes
    extra_data_index: int


class DriverError(RuntimeError):
    def __init__(self, api: str, code: int, description: str = ""):
        self.api, self.code = api, code
        super().__init__(f"{api} returned J2534 error {code} (0x{code:02X}): {description}")


def find_library(explicit: str | None = None) -> Path | None:
    """No dlopen/device access; return an existing, explicitly identifiable file."""
    if explicit:
        path = Path(explicit).expanduser().resolve()
        return path if path.is_file() else None
    configured = os.environ.get("SUBARUKIT_J2534_LIBRARY")
    candidates = [configured] if configured else []
    candidates += ["/opt/homebrew/lib/libj2534.dylib",
                   "/usr/local/lib/libj2534.dylib"]
    return next((Path(p).resolve() for p in candidates if p and Path(p).is_file()), None)


def _message(address: int, payload: bytes = b"") -> PassThruMessage:
    raw = address.to_bytes(4, "big") + payload
    message = PassThruMessage()
    message.ProtocolID = ISO15765
    message.TxFlags = FRAME_PAD
    message.DataSize = len(raw)
    message.Data[:len(raw)] = raw
    return message


class J2534:
    def __init__(self, library: str, emit):
        self.emit = emit
        self.device = self.channel = self.filter = None
        self.lib = C.CDLL(library)
        signatures = {
            "PassThruOpen": [C.c_void_p, P(U)],
            "PassThruClose": [U],
            "PassThruConnect": [U, U, U, U, P(U)],
            "PassThruDisconnect": [U],
            "PassThruReadMsgs": [U, P(PassThruMessage), P(U), U],
            "PassThruWriteMsgs": [U, P(PassThruMessage), P(U), U],
            "PassThruStartMsgFilter": [U, U, P(PassThruMessage), P(PassThruMessage), P(PassThruMessage), P(U)],
            "PassThruStopMsgFilter": [U, U],
            "PassThruReadVersion": [U, P(C.c_char), P(C.c_char), P(C.c_char)],
            "PassThruGetLastError": [P(C.c_char)],
            "PassThruIoctl": [U, U, C.c_void_p, C.c_void_p],
        }
        for name, args in signatures.items():
            function = getattr(self.lib, name)
            function.argtypes = args
            function.restype = C.c_long

    def _call(self, name, *args, allow=(0,), detail=None):
        self.emit("api_begin", api=name, detail=detail)
        rc = int(getattr(self.lib, name)(*args))
        self.emit("api_end", api=name, code=rc)
        if rc not in allow:
            description = self._diagnostic(name, rc) if name != "PassThruGetLastError" else ""
            raise DriverError(name, rc, description)
        return rc

    def _diagnostic(self, api, code):
        error = C.create_string_buffer(80)
        # Same thread, before the next ordinary API clears the driver's error.
        # This call itself remains under the process watchdog.
        result = self._call("PassThruGetLastError", error, allow=range(256))
        description = error.value.decode("utf-8", errors="replace") if result == 0 else f"GetLastError returned {result}"
        self.emit("driver_diagnostic", api=api, code=code, description=description)
        return description

    def open(self):
        handle = U()
        self._call("PassThruOpen", None, C.byref(handle))
        self.device = handle.value

    def version(self) -> dict:
        firmware, library, api = (C.create_string_buffer(80) for _ in range(3))
        self._call("PassThruReadVersion", self.device, firmware, library, api)
        return {name: value.value.decode("ascii", errors="replace") for name, value in (
            ("firmware", firmware), ("library", library), ("api", api)
        )}

    def battery_voltage(self) -> float:
        millivolts = U()
        self._call("PassThruIoctl", self.device, 3, None, C.byref(millivolts), detail="READ_VBATT")
        return millivolts.value / 1000

    def connect(self):
        self.channel, self.filter = self.connect_iso(0x7E0, 0x7E8)

    def connect_iso(self, request_id: int, response_id: int) -> tuple[int, int]:
        handle = U()
        self._call("PassThruConnect", self.device, ISO15765, 0, 500000, C.byref(handle),
                   detail="ISO15765 500000 bit/s, 11-bit IDs")
        channel = handle.value
        if channel == self.channel:
            raise RuntimeError("Raw CAN and ISO15765 returned the same channel handle")
        settings = (Config * 2)(Config(0x1E, 0), Config(0x1F, 0))
        config = ConfigList(2, settings)
        self._call("PassThruIoctl", channel, 2, C.byref(config), None, detail="BS=0, STMIN=0")
        mask, pattern, flow = (_message(a) for a in (0xFFFFFFFF, response_id, request_id))
        self._call("PassThruStartMsgFilter", channel, 3, C.byref(mask), C.byref(pattern),
                   C.byref(flow), C.byref(handle),
                   detail=f"exact {response_id:03X} receive / {request_id:03X} flow control")
        return channel, handle.value

    def connect_listener(self):
        handle = U()
        self._call("PassThruConnect", self.device, CAN, SNIFF_MODE | CAN_ID_BOTH,
                   500000, C.byref(handle), detail="raw CAN receive, 500000 bit/s, 11/29-bit IDs")
        self.channel = handle.value
        # A PASS_FILTER with zero mask/pattern accepts all IDs. It does not
        # install a flow-control message on the raw channel.
        match_all = PassThruMessage()
        match_all.ProtocolID = CAN
        match_all.DataSize = 4
        self._call("PassThruStartMsgFilter", self.channel, 1, C.byref(match_all),
                   C.byref(match_all), None, C.byref(handle), detail="raw CAN pass-all receive filter")
        self.filter = handle.value

    def write_pid(self, pid: int, timeout_ms: int):
        self.write_request(self.channel, 0x7E0, request_for_pid(pid), timeout_ms,
                           pid=f"{pid:02X}", detail=f"Mode01 PID {pid:02X}")

    def write_request(self, channel, address: int, payload: bytes, timeout_ms: int, *, pid=None, detail=None):
        message = _message(address, payload)
        count = U(1)
        self.emit("tx", pid=pid or payload.hex().upper(), data=bytes(message.Data[:message.DataSize]).hex().upper())
        self._call("PassThruWriteMsgs", channel, C.byref(message), C.byref(count), timeout_ms,
                   detail=detail or f"channel {channel}")
        if count.value != 1:
            raise RuntimeError(f"WriteMsgs acknowledged {count.value} messages, expected one")

    def read_messages(self, timeout_ms: int = 20, *, channel=None) -> tuple[int, list[Received]]:
        buffer = (PassThruMessage * 16)()
        count = U(16)
        # Inspect all returned data even on error: upstream may return partial data.
        channel = self.channel if channel is None else channel
        rc = self._call("PassThruReadMsgs", channel, buffer, C.byref(count), timeout_ms,
                        allow=range(256), detail=f"channel {channel}, up to 16, timeout {timeout_ms} ms")
        if count.value > len(buffer):
            raise RuntimeError("Driver returned an invalid message count")
        messages = []
        for message in buffer[:count.value]:
            size, extra = message.DataSize, message.ExtraDataIndex
            if size > MAX_DATA or extra > size or (extra and extra < 4):
                self.emit("invalid_rx", protocol=message.ProtocolID, status=message.RxStatus,
                          data_size=size, extra_data_index=extra, timestamp_us=message.Timestamp,
                          data=bytes(message.Data[:min(size, MAX_DATA)]).hex().upper())
                raise RuntimeError("Driver returned invalid message size/ExtraDataIndex")
            raw = bytes(message.Data[:size])
            self.emit("rx", channel=channel, protocol=message.ProtocolID, status=message.RxStatus,
                      timestamp_us=message.Timestamp, extra_data_index=extra, data=raw.hex().upper())
            effective = raw[:extra] if extra else raw
            messages.append(Received(message.ProtocolID, message.RxStatus, message.Timestamp, effective, extra))
        self.emit("rx_batch", channel=channel, code=rc, count=len(messages))
        if rc not in (0, 16):
            # Preserve partial bytes BEFORE another native call could itself stall.
            self._diagnostic("PassThruReadMsgs", rc)
        return rc, messages

    def close_channel(self, channel, message_filter):
        self._call("PassThruStopMsgFilter", channel, message_filter)
        self._call("PassThruDisconnect", channel)

    def close(self):
        """Normal shutdown only. On faults the worker exits without device resets."""
        if self.channel is not None:
            self.close_channel(self.channel, self.filter)
            self.channel = self.filter = None
        if self.device is not None:
            # The upstream implementation resets channels during normal Close.
            self._call("PassThruClose", self.device)
            self.device = None
