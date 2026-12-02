# SPDX-License-Identifier: GPL-3.0-or-later
"""Pinned, offline-only OBDb catalog; no transport or polling permission.

The bundled definitions are CC-BY-SA-4.0 data, independently of this code's
license. The decoder deliberately supports only the reviewed Mode 22, 11-bit,
numeric format subset. It consumes an already assembled diagnostic payload,
including 62 + DID, not a CAN frame or an adapter's text output.
"""
from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path
import re
from types import MappingProxyType
from typing import Any, Mapping


DATA_DIR = Path(__file__).resolve().parents[1] / "data" / "obdb"
APPLICABILITY_STATES = ("explicit_inclusion", "unspecified", "candidate", "excluded")
_COMMAND_KEYS = frozenset({"hdr", "rax", "cmd", "freq", "dbg", "dbgfilter", "filter", "signals", "tmo", "fcm1"})
_SIGNAL_KEYS = frozenset({"id", "name", "path", "fmt", "suggestedMetric"})
_FORMAT_KEYS = frozenset({"bix", "len", "sign", "min", "max", "mul", "div", "add", "unit", "nullmin", "nullmax"})


class CatalogError(ValueError):
    """A source, provenance, or unreviewed schema feature was rejected."""


class DecodeError(CatalogError):
    """The supplied offline response does not match the reviewed definition."""


def _object(value: Any, label: str) -> Mapping[str, Any]:
    if not isinstance(value, Mapping) or any(not isinstance(k, str) for k in value):
        raise CatalogError(f"{label} must be an object with string keys")
    return value


def _keys(value: Mapping[str, Any], allowed: frozenset[str], required: set[str], label: str) -> None:
    unknown = set(value) - allowed
    missing = required - set(value)
    if unknown or missing:
        raise CatalogError(f"{label}: unsupported keys {sorted(unknown)}; missing keys {sorted(missing)}")


def _number(value: Any, label: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise CatalogError(f"{label} must be a finite number")
    try:
        number = float(value)
    except (OverflowError, ValueError) as exc:
        raise CatalogError(f"{label} must be a finite number") from exc
    if not math.isfinite(number):
        raise CatalogError(f"{label} must be a finite number")
    return number


def _integer(value: Any, label: str, low: int, high: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or not low <= value <= high:
        raise CatalogError(f"{label} must be an integer in {low}..{high}")
    return value


def _text(value: Any, label: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise CatalogError(f"{label} must be a nonempty string")
    return value


def _hex(value: Any, width: int, label: str, maximum: int | None = None) -> str:
    if not isinstance(value, str) or re.fullmatch(rf"[0-9a-fA-F]{{{width}}}", value) is None:
        raise CatalogError(f"{label} must contain exactly {width} hexadecimal digits")
    if maximum is not None and int(value, 16) > maximum:
        raise CatalogError(f"{label} exceeds the reviewed 11-bit CAN range")
    return value.upper()


def _filter(value: Any) -> Mapping[str, Any]:
    value = _object(value, "year filter")
    _keys(value, frozenset({"from", "to", "years"}), set(), "year filter")
    result: dict[str, Any] = {}
    for key in ("from", "to"):
        if key in value:
            result[key] = _integer(value[key], f"filter.{key}", 1900, 2100)
    if "years" in value:
        if not isinstance(value["years"], (list, tuple)):
            raise CatalogError("filter.years must be a list")
        years = tuple(_integer(y, "filter year", 1900, 2100) for y in value["years"])
        if len(set(years)) != len(years):
            raise CatalogError("filter.years contains duplicate years")
        result["years"] = years
    return MappingProxyType(result)


def year_matches(year_filter: Mapping[str, Any], year: int) -> bool:
    """OBDb filter union: explicit years OR interval/outside interval.

    The OBDb debug-filter calculator treats from <= to as an inclusive
    interval, from > to as two outer ranges, and an empty filter as all years.
    This operation alone says nothing about whether a filter is for debugging.
    """
    year = _integer(year, "model year", 1900, 2100)
    f = _filter(year_filter)
    if year in f.get("years", ()):
        return True
    if "from" in f and "to" in f:
        if f["from"] <= f["to"]:
            return f["from"] <= year <= f["to"]
        return year >= f["from"] or year <= f["to"]
    if "from" in f:
        return year >= f["from"]
    if "to" in f:
        return year <= f["to"]
    return not f.get("years")


def _format(value: Any) -> Mapping[str, Any]:
    value = _object(value, "signal fmt")
    _keys(value, _FORMAT_KEYS, {"len", "max", "unit"}, "signal fmt")
    length = _integer(value["len"], "fmt.len", 1, 32)
    offset = _integer(value.get("bix", 0), "fmt.bix", 0, 2047)
    if offset + length > 2048:
        raise CatalogError("signal extends beyond the reviewed 256-byte data limit")
    if "sign" in value and not isinstance(value["sign"], bool):
        raise CatalogError("fmt.sign must be boolean")
    _text(value["unit"], "fmt.unit")
    for key in ("min", "max", "mul", "div", "add", "nullmin", "nullmax"):
        if key in value:
            _number(value[key], f"fmt.{key}")
    if value.get("div", 1) == 0:
        raise CatalogError("fmt.div must not be zero")
    if value.get("min", 0) > value["max"]:
        raise CatalogError("fmt.min exceeds fmt.max")
    return MappingProxyType(dict(value))


@dataclass(frozen=True)
class Signal:
    signal_id: str
    name: str
    path: str | None
    fmt: Mapping[str, Any]
    suggested_metric: str | None = None

    @property
    def unit(self) -> str:
        return self.fmt["unit"]

    def to_dict(self) -> dict[str, Any]:
        return {"id": self.signal_id, "name": self.name, "path": self.path,
                "unit": self.unit, "fmt": dict(self.fmt), "suggested_metric": self.suggested_metric}


@dataclass(frozen=True)
class Command:
    source_index: int
    request_header: str
    response_header: str | None
    identifier: str
    interval_seconds: float
    signals: tuple[Signal, ...]
    year: int
    year_filter: Mapping[str, Any] | None
    debug_filter: Mapping[str, Any] | None
    debug: bool
    timeout_hex: str | None
    flow_control: bool
    applicability: str
    applicability_reason: str

    @property
    def request_hex(self) -> str:
        return "22" + self.identifier

    @property
    def positive_response_prefix(self) -> str:
        return "62" + self.identifier

    @property
    def command_id(self) -> str:
        parts = [self.request_header]
        if self.response_header is not None:
            parts.append(self.response_header)
        parts.append(self.request_hex)
        qualifiers = []
        if self.timeout_hex is not None:
            qualifiers.append("t=" + self.timeout_hex)
        if self.flow_control:
            qualifiers.append("fc=1")
        return ".".join(parts) + ("|" + ",".join(qualifiers) if qualifiers else "")

    @property
    def decoded_span_bytes(self) -> int:
        return (max(s.fmt.get("bix", 0) + s.fmt["len"] for s in self.signals) + 7) // 8

    @property
    def upstream_debug_for_year(self) -> bool:
        return self.debug or (self.debug_filter is not None and year_matches(self.debug_filter, self.year))

    @property
    def live_enabled(self) -> bool:
        # Catalog membership can never authorize live traffic.
        return False

    @property
    def verified_on_target(self) -> bool:
        return False

    def to_dict(self) -> dict[str, Any]:
        def plain_filter(f: Mapping[str, Any] | None) -> dict[str, Any] | None:
            return None if f is None else {k: list(v) if k == "years" else v for k, v in f.items()}

        return {
            "command_id": self.command_id, "source_pointer": f"/commands/{self.source_index}",
            "request_header": self.request_header, "response_header": self.response_header,
            "request_hex": self.request_hex, "positive_response_prefix": self.positive_response_prefix,
            "interval_seconds": self.interval_seconds, "timeout_hex": self.timeout_hex,
            "flow_control": self.flow_control, "decoded_span_bytes": self.decoded_span_bytes,
            "filter": plain_filter(self.year_filter), "dbg": self.debug,
            "dbgfilter": plain_filter(self.debug_filter),
            "upstream_debug_for_year": self.upstream_debug_for_year,
            "applicability": self.applicability, "applicability_reason": self.applicability_reason,
            "live_enabled": False, "verified_on_target": False,
            "signals": [s.to_dict() for s in self.signals],
        }


@dataclass(frozen=True)
class Catalog:
    year: int
    commands: tuple[Command, ...]
    source: Mapping[str, Any]

    @property
    def signals(self) -> tuple[Signal, ...]:
        return tuple(s for c in self.commands for s in c.signals)

    def find_signal(self, signal_id: str) -> tuple[Command, Signal]:
        for command in self.commands:
            for signal in command.signals:
                if signal.signal_id == signal_id:
                    return command, signal
        raise KeyError(signal_id)

    def summary(self) -> dict[str, Any]:
        counts = Counter(c.applicability for c in self.commands)
        return {
            "model_year": self.year, "commands": len(self.commands), "signals": len(self.signals),
            "commands_by_applicability": {key: counts[key] for key in APPLICABILITY_STATES},
            "commands_without_response_header": sum(c.response_header is None for c in self.commands),
            "live_enabled_commands": 0, "verified_on_target_commands": 0,
        }

    def to_dict(self) -> dict[str, Any]:
        return {"schema_version": 1, "vehicle": "Subaru Forester", "model_year": self.year,
                "license": "CC-BY-SA-4.0", "source": dict(self.source),
                "summary": self.summary(), "commands": [c.to_dict() for c in self.commands]}


def normalize_signalset(document: Mapping[str, Any], *, year: int = 2017,
                        source: Mapping[str, Any] | None = None) -> Catalog:
    """Normalize the reviewed data subset without creating a live profile.

    `filter` is a positive applicability constraint; `dbgfilter` is a debug
    condition. Unknown formats, services, sessions, addressing schemes and
    synthetic expressions stop the import instead of being silently ignored.
    """
    year = _integer(year, "model year", 1900, 2100)
    document = _object(document, "signalset")
    _keys(document, frozenset({"ecu", "commands"}), {"commands"}, "signalset")
    if not isinstance(document["commands"], list):
        raise CatalogError("commands must be a list")
    if "ecu" in document:
        if not isinstance(document["ecu"], list):
            raise CatalogError("ecu must be a list")
        for ecu in document["ecu"]:
            ecu = _object(ecu, "ecu")
            _keys(ecu, frozenset({"hdr", "type"}), {"hdr", "type"}, "ecu")
            _hex(ecu["hdr"], 3, "ecu.hdr", 0x7FF)
            _text(ecu["type"], "ecu.type")

    commands: list[Command] = []
    signal_ids: set[str] = set()
    command_ids: set[str] = set()
    for index, raw in enumerate(document["commands"]):
        raw = _object(raw, "command")
        _keys(raw, _COMMAND_KEYS, {"hdr", "cmd", "freq", "signals"}, "command")
        request_header = _hex(raw["hdr"], 3, "hdr", 0x7FF)
        response_header = _hex(raw["rax"], 3, "rax", 0x7FF) if "rax" in raw else None
        cmd = _object(raw["cmd"], "cmd")
        _keys(cmd, frozenset({"22"}), {"22"}, "cmd (only reviewed Mode 22 is supported)")
        identifier = _hex(cmd["22"], 4, "Mode 22 identifier")
        interval = _number(raw["freq"], "freq (seconds)")
        if interval <= 0:
            raise CatalogError("freq must be positive seconds")
        for key in ("dbg", "fcm1"):
            if key in raw and not isinstance(raw[key], bool):
                raise CatalogError(f"{key} must be boolean")
        debug = raw.get("dbg", False)
        year_filter = _filter(raw["filter"]) if "filter" in raw else None
        debug_filter = _filter(raw["dbgfilter"]) if "dbgfilter" in raw else None
        if year_filter is not None and not year_matches(year_filter, year):
            applicability, reason = "excluded", "Source filter excludes the requested model year."
        elif debug or (debug_filter is not None and year_matches(debug_filter, year)):
            applicability = "candidate"
            reason = ("Source dbg=true: no positive model-year support is established."
                      if debug else "Source dbgfilter matches this year: unknown or unsupported configuration; not positive inclusion.")
        elif year_filter is not None and ("from" in year_filter or "to" in year_filter or year_filter.get("years")):
            applicability, reason = "explicit_inclusion", "Source filter includes this year; the target car is still unverified."
        else:
            applicability, reason = "unspecified", "No positive source year filter; absence of a debug match is not target-car verification."
        raw_signals = raw["signals"]
        if not isinstance(raw_signals, list) or not raw_signals:
            raise CatalogError("each command needs a nonempty signals list")
        signals = []
        for item in raw_signals:
            item = _object(item, "signal")
            _keys(item, _SIGNAL_KEYS, {"id", "name", "fmt"}, "signal")
            signal_id = _text(item["id"], "signal id")
            if signal_id in signal_ids:
                raise CatalogError(f"duplicate signal id: {signal_id}")
            signal_ids.add(signal_id)
            signals.append(Signal(signal_id, _text(item["name"], "signal name"),
                                  _text(item["path"], "signal path") if "path" in item else None,
                                  _format(item["fmt"]),
                                  _text(item["suggestedMetric"], "suggestedMetric") if "suggestedMetric" in item else None))
        command = Command(index, request_header, response_header, identifier, interval, tuple(signals),
                          year, year_filter, debug_filter, debug,
                          _hex(raw["tmo"], 2, "tmo") if "tmo" in raw else None,
                          raw.get("fcm1", False), applicability, reason)
        if command.command_id in command_ids:
            raise CatalogError(f"duplicate command: {command.command_id}")
        command_ids.add(command.command_id)
        commands.append(command)
    return Catalog(year, tuple(commands), MappingProxyType(dict(source or {})))


def _json(path: Path, *, source_bytes: bytes | None = None) -> Any:
    def pairs(items: list[tuple[str, Any]]) -> dict[str, Any]:
        result = {}
        for key, value in items:
            if key in result:
                raise CatalogError(f"duplicate JSON key: {key}")
            result[key] = value
        return result

    def invalid_constant(value: str) -> None:
        raise CatalogError(f"invalid JSON constant: {value}")

    try:
        content = path.read_text(encoding="utf-8") if source_bytes is None else source_bytes.decode("utf-8")
        return json.loads(content, object_pairs_hook=pairs, parse_constant=invalid_constant)
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        raise CatalogError(f"Cannot read {path.name}: {exc}") from exc


def load_catalog(*, year: int = 2017, data_dir: Path | str = DATA_DIR) -> Catalog:
    """Load and check the bundled source/fixture hashes, entirely offline."""
    directory = Path(data_dir).resolve()
    manifest = _object(_json(directory / "manifest.json"), "manifest")
    if manifest.get("schema_version") != 1 or manifest.get("license") != "CC-BY-SA-4.0":
        raise CatalogError("unreviewed manifest schema or source license")
    if manifest.get("source_file") != "default.json" or not isinstance(manifest.get("files"), list):
        raise CatalogError("manifest must identify the reviewed default.json source")
    seen: set[str] = set()
    verified_source: bytes | None = None
    for entry in manifest["files"]:
        entry = _object(entry, "manifest file")
        name = _text(entry.get("file"), "manifest filename")
        path = (directory / name).resolve()
        if not path.is_relative_to(directory) or name in seen:
            raise CatalogError("duplicate or escaping manifest path")
        seen.add(name)
        _hex(entry.get("commit"), 40, "source commit")
        _hex(entry.get("sha256"), 64, "source sha256")
        _hex(entry.get("git_blob_sha"), 40, "source blob sha")
        if entry.get("license") != "CC-BY-SA-4.0":
            raise CatalogError("unreviewed file license")
        try:
            data = path.read_bytes()
        except OSError as exc:
            raise CatalogError(f"Cannot read source file: {name}") from exc
        blob = b"blob " + str(len(data)).encode("ascii") + b"\x00" + data
        if (len(data) != entry.get("bytes") or hashlib.sha256(data).hexdigest() != entry["sha256"]
                or hashlib.sha1(blob).hexdigest() != entry["git_blob_sha"]):
            raise CatalogError(f"Source integrity mismatch: {name}")
        if name == "default.json":
            verified_source = data
    if (not {"default.json", "LICENSE", "signals.schema.json", "command-support-2017.yaml"} <= seen
            or verified_source is None):
        raise CatalogError("manifest is missing required source or license evidence")
    # Parse exactly the bytes whose digests passed; do not reopen a mutable file.
    return normalize_signalset(_json(directory / "default.json", source_bytes=verified_source), year=year, source=manifest)


def decode_response(command: Command, payload: bytes, *, response_header: str) -> dict[str, float | None]:
    """Decode an offline, reassembled 62+DID response with exact bounds.

    Unknown receive addresses, negative/wrong responses, truncation and trailing
    bytes are rejected. The bit span is derived from definitions; it is not a
    claim that the ECU always sends exactly that many bytes. Unlike the upstream
    display decoder, out-of-range scaled values raise instead of being clamped.
    """
    if not isinstance(payload, bytes):
        raise DecodeError("payload must be bytes, including the positive service and DID")
    if command.response_header is None:
        raise DecodeError("source has no explicit response header; refusing to guess one")
    try:
        received = _hex(response_header, 3, "response header", 0x7FF)
    except CatalogError as exc:
        raise DecodeError(str(exc)) from exc
    if received != command.response_header:
        raise DecodeError("response header does not match the source definition")
    prefix = bytes.fromhex(command.positive_response_prefix)
    if not payload.startswith(prefix):
        raise DecodeError("response must begin with the exact positive service and identifier")
    data = payload[len(prefix):]
    if len(data) != command.decoded_span_bytes:
        raise DecodeError(f"expected exactly {command.decoded_span_bytes} data bytes; received {len(data)}")
    result: dict[str, float | None] = {}
    packed = int.from_bytes(data, "big")
    for signal in command.signals:
        try:
            fmt = _format(signal.fmt)
        except CatalogError as exc:
            raise DecodeError(str(exc)) from exc
        width, offset = fmt["len"], fmt.get("bix", 0)
        shift = len(data) * 8 - offset - width
        if shift < 0:
            raise DecodeError("signal exceeds the response data")
        raw = (packed >> shift) & ((1 << width) - 1)
        if fmt.get("sign", False) and raw & (1 << (width - 1)):
            raw -= 1 << width
        try:
            value = raw * fmt.get("mul", 1) / fmt.get("div", 1) + fmt.get("add", 0)
        except OverflowError as exc:
            raise DecodeError(f"{signal.signal_id}: arithmetic overflow while scaling") from exc
        if not math.isfinite(value):
            raise DecodeError(f"{signal.signal_id}: nonfinite scaled value")
        if value < fmt.get("min", 0) or value > fmt["max"]:
            raise DecodeError(f"{signal.signal_id}: scaled value outside the source range")
        if (("nullmin" in fmt and value <= fmt["nullmin"])
                or ("nullmax" in fmt and value >= fmt["nullmax"])):
            result[signal.signal_id] = None
        else:
            result[signal.signal_id] = float(value)
    return result
