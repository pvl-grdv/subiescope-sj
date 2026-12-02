"""A deliberately small Mode01 registry; ISO-TP belongs to the J2534 driver.

Formulas are standard OBD scalings, cross-checked with python-OBD's decoders
and UnitsAndScaling. See docs/research/live-sources.md for provenance.
"""
# SPDX-License-Identifier: GPL-3.0-or-later
from dataclasses import dataclass


class ProtocolError(ValueError):
    """An ECU message cannot be used as the requested measurement."""


@dataclass(frozen=True)
class Parameter:
    pid: int
    name: str
    unit: str
    width: int
    factor: float = 1
    offset: float = 0


PARAMETERS = {p.pid: p for p in (
    Parameter(0x04, "engine_load", "%", 1, 100 / 255),
    Parameter(0x05, "coolant", "degC", 1, 1, -40),
    Parameter(0x06, "short_term_fuel_trim_b1", "%", 1, 100 / 128, -100),
    Parameter(0x07, "long_term_fuel_trim_b1", "%", 1, 100 / 128, -100),
    Parameter(0x0B, "intake_manifold_pressure", "kPa", 1),
    Parameter(0x0C, "rpm", "rpm", 2, 1 / 4),
    Parameter(0x0D, "vehicle_speed", "km/h", 1),
    Parameter(0x0E, "timing_advance", "deg", 1, 1 / 2, -64),
    Parameter(0x0F, "intake_air", "degC", 1, 1, -40),
    Parameter(0x10, "mass_air_flow", "g/s", 2, 1 / 100),
    Parameter(0x11, "throttle", "%", 1, 100 / 255),
    Parameter(0x1F, "engine_runtime", "s", 2),
    Parameter(0x2F, "fuel_level", "%", 1, 100 / 255),
    Parameter(0x33, "barometric_pressure", "kPa", 1),
    Parameter(0x42, "control_module_voltage", "V", 2, 1 / 1000),
    Parameter(0x43, "absolute_load", "%", 2, 100 / 255),
    Parameter(0x44, "commanded_equivalence_ratio", "ratio", 2, 1 / 32768),
    Parameter(0x46, "ambient_air", "degC", 1, 1, -40),
    Parameter(0x49, "accelerator_pedal_d", "%", 1, 100 / 255),
    Parameter(0x4C, "commanded_throttle", "%", 1, 100 / 255),
    Parameter(0x5C, "engine_oil", "degC", 1, 1, -40),
)}

PROFILES = {
    "baseline": (0x0C, 0x05),
    "airfuel": (0x0C, 0x04, 0x06, 0x07, 0x0B, 0x0F, 0x10, 0x11),
    "thermal": (0x05, 0x0F, 0x42, 0x46, 0x5C),
    "overview": (0x0C, 0x05, 0x06, 0x07, 0x10, 0x11, 0x42, 0x5C),
}
CAPABILITY_PIDS = (0, 0x20, 0x40)


def profile_pids(name: str) -> list[int]:
    return list(PROFILES[name])


def request_for_pid(pid: int) -> bytes:
    if pid not in PARAMETERS and pid not in CAPABILITY_PIDS:
        raise ValueError("Only registered Mode01 measurements/capability PIDs are allowed")
    return bytes((1, pid))


def _data(pid: int, payload: bytes, width: int) -> bytes:
    if not payload.startswith(bytes((0x41, pid))):
        raise ProtocolError(f"Expected 41{pid:02X}, received {payload.hex().upper()}")
    if len(payload) < 2 + width:
        raise ProtocolError(f"PID {pid:02X} needs {width} data bytes, got {len(payload) - 2}")
    return payload[2:2 + width]


def supported_pids(base: int, payload: bytes) -> set[int]:
    if base not in CAPABILITY_PIDS:
        raise ValueError("Capability page outside this client's bounded registry")
    bits = int.from_bytes(_data(base, payload, 4), "big")
    return {base + i for i in range(1, 33) if bits & (1 << (32 - i))}


def decode_pid(pid: int, payload: bytes) -> dict:
    parameter = PARAMETERS[pid]
    raw = int.from_bytes(_data(pid, payload, parameter.width), "big")
    return {"pid": f"{pid:02X}", "name": parameter.name, "unit": parameter.unit,
            "value": raw * parameter.factor + parameter.offset}


def classify_response(protocol: int, status: int, data: bytes, pid: int) -> tuple[str, bytes]:
    """Input includes J2534's four-byte address, not ISO-TP PCI bytes."""
    if protocol != 6:
        return "ignore", b""
    if status & (0x01 | 0x02 | 0x08):
        return "indication", b""
    if status:
        return "invalid_status", b""
    if len(data) < 4:
        return "malformed", b""
    if int.from_bytes(data[:4], "big") != 0x7E8:
        return "ignore", b""
    payload = data[4:]
    if payload.startswith(b"\x7f\x01"):
        return ("negative" if len(payload) >= 3 else "malformed"), payload
    if len(payload) < 2:
        return "malformed", payload
    if payload[:2] != bytes((0x41, pid)):
        return "ignore", payload
    return "response", payload
