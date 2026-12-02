"""Receive classic CAN broadcasts through the existing supervised driver."""
# SPDX-License-Identifier: GPL-3.0-or-later
import time

from .j2534 import CAN
from .polling import Cancelled, CaptureError, check_voltage


def receive_frames(driver, emit, stop, duration):
    end = time.monotonic() + duration
    battery_due = time.monotonic() + 5
    while (remaining := end - time.monotonic()) > 0:
        if stop.is_set():
            raise Cancelled()
        if time.monotonic() >= battery_due:
            check_voltage(driver, emit)
            battery_due = time.monotonic() + 5
        # read_messages journals every returned message, including partial
        # batches with an error. The parent owns the capture files.
        status, messages = driver.read_messages(min(50, max(1, int(remaining * 1000))))
        if status == 18:
            emit("buffer_overflow", code=status, surviving_messages=len(messages))
            raise CaptureError("Receive overflow: partial batch retained; capture continuity lost")
        if status not in (0, 9, 16):
            raise CaptureError(f"ReadMsgs error {status}; partial batch retained")


def raw_frame(event):
    """Convert a raw J2534 receive event to a classic candump ID and payload."""
    status = event["status"]
    # Only a real incoming data frame can have status 0 or CAN_29BIT_ID.
    # Echoes, TxDone and other indications remain in the original journal.
    if event["protocol"] != CAN or status not in (0, 0x100):
        return None
    raw = bytes.fromhex(event["data"])
    if not 4 <= len(raw) <= 12 or event["extra_data_index"] not in (0, len(raw)):
        return None
    identifier = int.from_bytes(raw[:4], "big")
    extended = status == 0x100
    if identifier > (0x1FFFFFFF if extended else 0x7FF):
        return None
    return f"{identifier:0{8 if extended else 3}X}", raw[4:].hex().upper()
