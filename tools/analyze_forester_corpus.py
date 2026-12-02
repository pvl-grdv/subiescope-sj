#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Characterize a benign classic-candump corpus using candidate catalog data.

Only regular .log files beneath attack-free/ and extra-attack-free/ are read.
This is an extraction adapter over explicit pinned bit positions, not a live
decoder. Values and labels retain upstream candidate semantics. No checksum or
counter integrity, expected period, or physical signal meaning is inferred.
"""
from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CATALOG = ROOT / "data/protocols/forester-sj/can-catalog.json"
BENIGN_DIRECTORIES = ("attack-free", "extra-attack-free")
EXAMPLE_LIMIT = 3
ROW = re.compile(r"^\(([^()]+)\)\s+(\S+)\s+([^\s#]+)#(.*)$")
TIMESTAMP = re.compile(r"^[0-9]+(?:\.[0-9]+)?$")
HEX = re.compile(r"^[0-9a-fA-F]*$")


class CaptureError(ValueError):
    """Invalid input selection or unsupported catalog metadata."""


class InvalidRow(ValueError):
    """A row with a stable machine-readable rejection reason."""


@dataclass(slots=True)
class Frame:
    timestamp: str
    timestamp_us: int
    interface: str
    frame_format: str
    arbitration_id: int
    payload: bytes
    payload_hex: str
    line: str
    path: str
    line_number: int

    @property
    def key(self):
        return self.interface, self.frame_format, self.arbitration_id

    def example(self, declared_dlc=None):
        return {"path": self.path, "line_number": self.line_number,
                "line": self.line, "timestamp": self.timestamp,
                "timestamp_us": self.timestamp_us, "interface": self.interface,
                "frame_format": self.frame_format, "arbitration_id": self.arbitration_id,
                "payload_hex": self.payload_hex, "dlc": len(self.payload),
                "declared_dlc": declared_dlc,
                "dlc_matches_catalog": (None if declared_dlc is None
                                        else len(self.payload) == declared_dlc)}


def parse_row(raw, path, line_number):
    """Parse at most 20 seconds digits and six fractional digits without rounding."""
    try:
        original = raw.decode("ascii").rstrip("\r\n")
    except UnicodeDecodeError as exc:
        raise InvalidRow("non_ascii_row") from exc
    line = original.strip()
    if not line:
        return None
    match = ROW.fullmatch(line)
    if not match:
        raise InvalidRow("malformed_row")
    timestamp, interface, identifier, payload = match.groups()
    if not TIMESTAMP.fullmatch(timestamp):
        raise InvalidRow("invalid_timestamp")
    seconds, _, fraction = timestamp.partition(".")
    # Keep pathological inputs deterministic across Python versions with and
    # without an integer-string digit guard; this exceeds any realistic epoch.
    if len(seconds) > 20:
        raise InvalidRow("invalid_timestamp")
    if len(fraction) > 6:
        raise InvalidRow("timestamp_precision")
    try:
        timestamp_us = int(seconds) * 1_000_000 + int(fraction.ljust(6, "0"))
    except ValueError as exc:
        raise InvalidRow("invalid_timestamp") from exc
    if not HEX.fullmatch(identifier):
        raise InvalidRow("invalid_identifier")
    if len(identifier) not in (3, 8):
        raise InvalidRow("identifier_width")
    address = int(identifier, 16)
    frame_format = "standard" if len(identifier) == 3 else "extended"
    if address & 0x20000000:
        raise InvalidRow("error_frame")
    if address & 0x40000000 or payload[:1].upper() == "R":
        raise InvalidRow("remote_frame")
    if address > (0x7FF if frame_format == "standard" else 0x1FFFFFFF):
        raise InvalidRow("identifier_range")
    if payload.startswith("#"):
        raise InvalidRow("can_fd_frame")
    if not HEX.fullmatch(payload):
        raise InvalidRow("non_hex_payload")
    if len(payload) % 2:
        raise InvalidRow("odd_payload_length")
    if len(payload) > 16:
        raise InvalidRow("payload_too_long")
    return Frame(timestamp, timestamp_us, interface, frame_format, address,
                 bytes.fromhex(payload), payload, original, path, line_number)


class CandidateField:
    """Compile the catalog's explicit MSB-first payload bit list, without padding."""

    def __init__(self, source):
        self.source = source
        self.name = source["name"]
        self.width = source["bit_length"]
        layout = source["derived_layout"]
        positions = layout["payload_bit_positions_lsb0_msb_first"]
        if (not 1 <= self.width <= 64 or len(positions) != self.width
                or len(set(positions)) != self.width
                or any(type(p) is not int or not 0 <= p < 64 for p in positions)):
            raise CaptureError(f"invalid catalog bit positions for {self.name}")
        self.minimum_bytes = layout["minimum_payload_bytes"]
        if self.minimum_bytes != max(positions) // 8 + 1:
            raise CaptureError(f"invalid catalog minimum byte count for {self.name}")
        self.sign_bit = (1 << (self.width - 1)) if source["is_signed"] else 0
        self.modulus = 1 << self.width
        # A contiguous descending run is one shift/mask on the little-endian
        # payload integer. Motorola byte crossings form separate runs.
        runs = []
        start = previous = positions[0]
        for position in positions[1:]:
            if position != previous - 1:
                width = start - previous + 1
                runs.append((previous, (1 << width) - 1, width))
                start = position
            previous = position
        width = start - previous + 1
        runs.append((previous, (1 << width) - 1, width))
        self.runs = tuple(runs)
        self.single_run = len(runs) == 1
        self.shift, self.mask, _ = runs[0]
        tokens = source["dbc_numeric_tokens"]
        numbers = [Decimal(tokens[key]) for key in ("factor", "offset", "minimum", "maximum")]
        if not all(number.is_finite() for number in numbers):
            raise CaptureError(f"non-finite catalog scaling for {self.name}")
        self.places = max(0, -min(number.as_tuple().exponent for number in numbers))
        self.scale = 10 ** self.places
        self.factor, self.offset, self.minimum, self.maximum = [int(n * self.scale) for n in numbers]
        if self.minimum > self.maximum:
            raise CaptureError(f"reversed catalog bounds for {self.name}")
        self.choices = {choice["raw_value"]: choice["label"]
                        for choice in source.get("value_choices", [])}

    def raw(self, payload_integer):
        if self.single_run:
            value = (payload_integer >> self.shift) & self.mask
        else:
            value = 0
            for shift, mask, width in self.runs:
                value = (value << width) | ((payload_integer >> shift) & mask)
        return value - self.modulus if value & self.sign_bit else value

    def physical(self, raw):
        scaled = raw * self.factor + self.offset
        if not self.places:
            return str(scaled)
        magnitude = str(abs(scaled)).zfill(self.places + 1)
        text = (magnitude[:-self.places] + "." + magnitude[-self.places:]).rstrip("0").rstrip(".")
        return ("-" if scaled < 0 else "") + text


class Catalog:
    def __init__(self, path):
        raw = path.read_bytes()
        data = json.loads(raw)
        self.messages = {}
        self.fields = {}
        self.skipped = {}
        for message in data["messages"]:
            address = message["arbitration_id"]
            if (type(address) is not int or not 0 <= address <= 0x7FF
                    or address in self.messages or not 0 <= message["declared_dlc"] <= 8):
                raise CaptureError("catalog requires unique standard classic-CAN message IDs")
            self.messages[address] = message
            self.fields[address] = [CandidateField(field) for field in message["signals"]
                                    if field["name"].lower() not in ("counter", "checksum")]
            self.skipped[address] = [field["name"] for field in message["signals"]
                                     if field["name"].lower() in ("counter", "checksum")]
        if not self.messages:
            raise CaptureError("catalog contains no messages")
        try:
            name = path.resolve().relative_to(ROOT).as_posix()
        except ValueError:
            name = path.name
        self.metadata = {
            "path": name, "sha256": hashlib.sha256(raw).hexdigest(), "byte_length": len(raw),
            "message_count": len(self.messages),
            "signal_count": sum(len(message["signals"]) for message in self.messages.values()),
            "analyzed_signal_count": sum(map(len, self.fields.values())),
            "upstream_defined": data.get("provenance", {}).get("upstream_defined"),
        }


class SignalStats:
    def __init__(self, field, declared_dlc):
        self.field = field
        self.declared_dlc = declared_dlc
        self.count = self.mismatch_count = self.incomplete_count = 0
        self.raw_min = self.raw_max = None
        self.below = self.above = 0
        self.min_example = self.max_example = None
        self.anomalies = []
        self.incomplete = []
        self.distribution = Counter() if field.width <= 8 else None
        self.mismatch_distribution = Counter()

    def observe(self, frame, payload_integer, mismatch):
        field = self.field
        if len(frame.payload) < field.minimum_bytes:
            self.incomplete_count += 1
            if not self.incomplete:
                self.incomplete.append(frame.example(self.declared_dlc))
            return
        value = field.raw(payload_integer)
        self.count += 1
        self.mismatch_count += mismatch
        example = None
        if self.raw_min is None or value < self.raw_min:
            self.raw_min = value
            example = self.value_example(frame, value)
            self.min_example = example
        if self.raw_max is None or value > self.raw_max:
            self.raw_max = value
            self.max_example = example or self.value_example(frame, value)
        scaled = value * field.factor + field.offset
        below, above = scaled < field.minimum, scaled > field.maximum
        self.below += below
        self.above += above
        if (below or above) and len(self.anomalies) < EXAMPLE_LIMIT:
            self.anomalies.append(example or self.value_example(frame, value))
        if self.distribution is not None:
            self.distribution[value] += 1
            if mismatch:
                self.mismatch_distribution[value] += 1

    def value_example(self, frame, value):
        return {**frame.example(self.declared_dlc), "raw": value,
                "scaled_decimal": self.field.physical(value)}

    def result(self):
        field = self.field
        low, high = self.raw_min, self.raw_max
        if field.factor < 0:
            low, high = high, low
        result = {
            "name": field.name, "minimum_payload_bytes": field.minimum_bytes,
            "bit_length": field.width, "is_signed": bool(field.sign_bit),
            "unit": field.source["unit"], "dbc_numeric_tokens": field.source["dbc_numeric_tokens"],
            "raw_representable_minimum": field.source["derived_layout"]["raw_integer_minimum"],
            "raw_representable_maximum": field.source["derived_layout"]["raw_integer_maximum"],
            "samples_extracted": self.count,
            "samples_extracted_from_dlc_mismatch": self.mismatch_count,
            "samples_rejected_incomplete": self.incomplete_count,
            "raw_minimum": self.raw_min, "raw_maximum": self.raw_max,
            "scaled_minimum_decimal": None if low is None else field.physical(low),
            "scaled_maximum_decimal": None if high is None else field.physical(high),
            "below_declared_minimum_count": self.below,
            "above_declared_maximum_count": self.above,
            "out_of_declared_bounds_count": self.below + self.above,
            "examples": {"minimum_raw": self.min_example, "maximum_raw": self.max_example,
                         "out_of_declared_bounds": self.anomalies, "incomplete": self.incomplete},
        }
        if self.distribution is not None:
            result["distribution"] = [
                {"raw": raw, "count": count, "scaled_decimal": field.physical(raw),
                 "upstream_label": field.choices.get(raw),
                 "dlc_mismatch_count": self.mismatch_distribution[raw]}
                for raw, count in sorted(self.distribution.items())]
        return result


def empty_intervals():
    return {"count": 0, "sum": 0, "minimum": None, "maximum": None,
            "zero_intervals": 0, "excluded_discontinuity_count": 0,
            "largest_gap_example": None}


def intervals_result(intervals):
    return {**intervals, "mean": (None if not intervals["count"] else
                                 {"numerator": intervals["sum"], "denominator": intervals["count"]})}


class StreamStats:
    def __init__(self, frame, catalog):
        self.key = frame.key
        self.message = catalog.messages.get(frame.arbitration_id) if frame.frame_format == "standard" else None
        self.declared_dlc = self.message["declared_dlc"] if self.message else None
        fields = catalog.fields[frame.arbitration_id] if self.message else []
        self.signals = [SignalStats(field, self.declared_dlc) for field in fields]
        self.skipped = catalog.skipped[frame.arbitration_id] if self.message else []
        self.count = self.mismatches = self.reversals = 0
        self.dlcs = Counter()
        self.variation = {}
        self.examples = {}
        self.mismatch_examples = []
        self.previous = None
        self.previous_segment = None
        self.intervals = empty_intervals()

    def observe(self, frame, segment):
        self.count += 1
        dlc = len(frame.payload)
        self.dlcs[dlc] += 1
        mismatch = self.message is not None and dlc != self.declared_dlc
        self.mismatches += mismatch
        if mismatch and len(self.mismatch_examples) < EXAMPLE_LIMIT:
            self.mismatch_examples.append(frame.example(self.declared_dlc))
        payload_integer = int.from_bytes(frame.payload, "little")
        if dlc not in self.variation:
            self.variation[dlc] = [payload_integer, 0]
            self.examples[dlc] = frame.example(self.declared_dlc)
        else:
            values = self.variation[dlc]
            values[1] |= values[0] ^ payload_integer
        if self.previous is not None:
            delta = frame.timestamp_us - self.previous.timestamp_us
            self.reversals += delta < 0
            timing = self.intervals
            if self.previous_segment != segment:
                timing["excluded_discontinuity_count"] += 1
            else:
                timing["count"] += 1
                timing["sum"] += delta
                timing["zero_intervals"] += delta == 0
                if timing["minimum"] is None or delta < timing["minimum"]:
                    timing["minimum"] = delta
                if timing["maximum"] is None or delta > timing["maximum"]:
                    timing["maximum"] = delta
                    timing["largest_gap_example"] = {
                        "interval_us": delta, "previous": self.previous.example(self.declared_dlc),
                        "current": frame.example(self.declared_dlc)}
        self.previous, self.previous_segment = frame, segment
        for signal in self.signals:
            signal.observe(frame, payload_integer, mismatch)

    def result(self):
        interface, frame_format, address = self.key
        return {
            "interface": interface, "frame_format": frame_format, "arbitration_id": address,
            "arbitration_id_hex": f"0x{address:03X}" if frame_format == "standard" else f"0x{address:08X}",
            "known_to_catalog": self.message is not None,
            "catalog_message_name": self.message["name"] if self.message else None,
            "declared_dlc": self.declared_dlc, "frames": self.count,
            "dlc_counts": {str(dlc): count for dlc, count in sorted(self.dlcs.items())},
            "dlc_mismatch_frames": self.mismatches, "dlc_mismatch_examples": self.mismatch_examples,
            "timestamp_reversals": self.reversals, "intervals_us": intervals_result(self.intervals),
            "payload_variation_by_dlc": {
                str(dlc): {"frames": self.dlcs[dlc],
                           "variable_bits_mask_hex": values[1].to_bytes(dlc, "little").hex().upper(),
                           "first_example": self.examples[dlc]}
                for dlc, values in sorted(self.variation.items())},
            "signals": [signal.result() for signal in self.signals],
            "skipped_integrity_field_names": self.skipped,
        }


def discover_inputs(root):
    if not root.is_dir():
        raise CaptureError(f"input root is missing or is not a directory: {root}")
    files = []
    for directory in BENIGN_DIRECTORIES:
        selected = root / directory
        if selected.is_symlink():
            raise CaptureError(f"input symlink is not allowed: {selected}")
        if not selected.exists():
            continue
        if not selected.is_dir():
            raise CaptureError(f"input benign path is not a directory: {selected}")
        for path in selected.rglob("*"):
            if path.is_symlink():
                raise CaptureError(f"input symlink is not allowed: {path}")
            if path.suffix.lower() == ".log":
                if not path.is_file():
                    raise CaptureError(f"input log is not an ordinary file: {path}")
                files.append(path)
    if not files:
        raise CaptureError("input has no .log files beneath attack-free/ or extra-attack-free/")
    return sorted(files, key=lambda path: path.relative_to(root).as_posix())


def analyze_file(path, root, catalog):
    relative = path.relative_to(root).as_posix()
    digest = hashlib.sha256()
    size = lines = blank = frames = reversals = segment = 0
    invalid = Counter()
    invalid_examples = {}
    reversal_examples = []
    first = previous = minimum = maximum = None
    previous_was_reversal = False
    streams = {}
    with path.open("rb") as source:
        for lines, raw in enumerate(source, 1):
            digest.update(raw)
            size += len(raw)
            try:
                frame = parse_row(raw, relative, lines)
            except InvalidRow as exc:
                reason = str(exc)
                invalid[reason] += 1
                examples = invalid_examples.setdefault(reason, [])
                if len(examples) < EXAMPLE_LIMIT:
                    examples.append({"path": relative, "line_number": lines,
                                     "line": raw.decode("ascii", errors="backslashreplace").rstrip("\r\n"),
                                     "raw_line_hex": raw.hex()})
                # Invalid data breaks timing continuity even if its time cannot be read.
                segment += 1
                continue
            if frame is None:
                blank += 1
                continue
            frames += 1
            if first is None:
                first = frame
            minimum = frame.timestamp_us if minimum is None else min(minimum, frame.timestamp_us)
            maximum = frame.timestamp_us if maximum is None else max(maximum, frame.timestamp_us)
            backwards = previous is not None and frame.timestamp_us < previous.timestamp_us
            if backwards:
                reversals += 1
                if len(reversal_examples) < EXAMPLE_LIMIT:
                    reversal_examples.append({"delta_us": frame.timestamp_us - previous.timestamp_us,
                                              "previous": previous.example(), "current": frame.example()})
            # Split before the reversed row and before the following row. This
            # conservatively avoids manufacturing a gap from an out-of-order sample.
            if backwards or previous_was_reversal:
                segment += 1
            previous_was_reversal = backwards
            stream = streams.get(frame.key)
            if stream is None:
                stream = streams[frame.key] = StreamStats(frame, catalog)
            stream.observe(frame, segment)
            previous = frame
    results = [stream.result() for _, stream in sorted(streams.items())]
    present = {stream["arbitration_id"] for stream in results if stream["known_to_catalog"]}
    interfaces = sorted({stream["interface"] for stream in results})
    return {
        "path": relative, "byte_length": size, "sha256": digest.hexdigest(), "lines": lines,
        "blank_lines": blank, "frames": frames, "invalid_lines": sum(invalid.values()),
        "invalid_reasons": dict(sorted(invalid.items())), "invalid_examples": invalid_examples,
        "file_errors": [] if frames else ["no_valid_frames"],
        "first_timestamp": first.timestamp if first else None,
        "last_timestamp": previous.timestamp if previous else None,
        "first_timestamp_us": first.timestamp_us if first else None,
        "last_timestamp_us": previous.timestamp_us if previous else None,
        "minimum_timestamp_us": minimum, "maximum_timestamp_us": maximum,
        "span_us": None if first is None else maximum - minimum,
        "elapsed_us": None if first is None else previous.timestamp_us - first.timestamp_us,
        "timestamp_reversals": reversals, "reversal_examples": reversal_examples,
        "absent_known_ids": sorted(set(catalog.messages) - present),
        "absent_known_ids_by_interface": {
            interface: sorted(set(catalog.messages) - {
                stream["arbitration_id"] for stream in results
                if stream["known_to_catalog"] and stream["interface"] == interface})
            for interface in interfaces},
        "streams": results,
    }


def summarize(files, catalog):
    totals = {name: sum(file[name] for file in files)
              for name in ("byte_length", "frames", "invalid_lines", "timestamp_reversals")}
    totals.update(files=len(files), files_with_errors=sum(bool(f["file_errors"]) for f in files))
    aggregate = {}
    for file in files:
        for stream in file["streams"]:
            key = stream["interface"], stream["frame_format"], stream["arbitration_id"]
            if key not in aggregate:
                aggregate[key] = {name: stream[name] for name in (
                    "interface", "frame_format", "arbitration_id", "arbitration_id_hex",
                    "known_to_catalog", "catalog_message_name", "declared_dlc")}
                aggregate[key].update(frames=0, dlc_mismatch_frames=0, timestamp_reversals=0,
                                      dlc_counts=Counter(), intervals_us=empty_intervals(), files_present=0)
            combined = aggregate[key]
            combined["files_present"] += 1
            for name in ("frames", "dlc_mismatch_frames", "timestamp_reversals"):
                combined[name] += stream[name]
            combined["dlc_counts"].update(stream["dlc_counts"])
            timing, addition = combined["intervals_us"], stream["intervals_us"]
            for name in ("count", "sum", "zero_intervals", "excluded_discontinuity_count"):
                timing[name] += addition[name]
            if addition["minimum"] is not None:
                if timing["minimum"] is None or addition["minimum"] < timing["minimum"]:
                    timing["minimum"] = addition["minimum"]
                if timing["maximum"] is None or addition["maximum"] > timing["maximum"]:
                    timing["maximum"] = addition["maximum"]
                    timing["largest_gap_example"] = addition["largest_gap_example"]
    streams = []
    for _, stream in sorted(aggregate.items()):
        stream["dlc_counts"] = dict(sorted(stream["dlc_counts"].items(), key=lambda item: int(item[0])))
        stream["intervals_us"] = intervals_result(stream["intervals_us"])
        streams.append(stream)
    totals["streams"] = streams
    totals["unknown_streams"] = [{key: stream[key] for key in (
        "interface", "frame_format", "arbitration_id", "arbitration_id_hex", "frames", "dlc_counts")}
        for stream in streams if not stream["known_to_catalog"]]
    known = [stream for stream in streams if stream["known_to_catalog"]]
    totals["absent_known_ids"] = sorted(set(catalog.messages) - {s["arbitration_id"] for s in known})
    totals["known_id_dlc_mismatch_frames"] = sum(s["dlc_mismatch_frames"] for s in known)
    totals["known_id_dlc_match_frames"] = sum(s["frames"] - s["dlc_mismatch_frames"] for s in known)
    totals["unknown_id_frames"] = sum(s["frames"] for s in streams if not s["known_to_catalog"])
    return totals


def analyze_root(input_root, catalog_path=DEFAULT_CATALOG):
    """Stream one file at a time; retain bounded examples and small histograms."""
    root = Path(input_root)
    paths = discover_inputs(root)
    catalog = Catalog(Path(catalog_path))
    files = [analyze_file(path, root, catalog) for path in paths]
    failed = any(file["invalid_lines"] or file["file_errors"] for file in files)
    return {
        "schema_version": 1, "analysis_kind": "offline_candidate_catalog_characterization",
        "validation_status": "invalid_input_data" if failed else "valid_classic_candump",
        "catalog": catalog.metadata,
        "method": {
            "input_subdirectories": list(BENIGN_DIRECTORIES), "input_suffix": ".log (case insensitive)",
            "timestamp_unit": "integer microseconds; more than six fractional digits rejected",
            "interval_policy": "Within each file and stream only; invalid rows and timestamp reversals break continuity; the row after a reversal starts a new segment. Mean is an exact numerator/denominator.",
            "variation_policy": "Bitwise OR of XOR against the first payload of the same stream and DLC in each file; variation does not establish meaning.",
            "extraction_policy": "Only explicit catalog bit positions fully present in actual payload bytes; all extracted values from mismatching message DLCs remain flagged; never pad.",
            "semantics": "Upstream candidate meanings, scaling, bounds and value labels; no independent physical validation or live profile activation.",
            "integrity_policy": "Fields named COUNTER or Checksum skipped; no counter or checksum validation.",
            "distribution_policy": "Exact raw-value counts for analyzed fields of at most eight bits.",
            "example_limit_per_category": EXAMPLE_LIMIT,
        },
        "files": files, "totals": summarize(files, catalog),
    }


def write_report(output, report):
    """Replace a report only after complete serialization and a successful write."""
    serialized = json.dumps(report, indent=2, sort_keys=True, allow_nan=False) + "\n"
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=output.parent,
                                         prefix=f".{output.name}.", suffix=".tmp", delete=False) as destination:
            temporary = Path(destination.name)
            destination.write(serialized)
            destination.flush()
            os.fsync(destination.fileno())
        os.replace(temporary, output)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input_root", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--catalog", type=Path, default=DEFAULT_CATALOG)
    args = parser.parse_args(argv)
    try:
        inputs = discover_inputs(args.input_root)
        output = args.output.resolve()
        originals = [*inputs, args.catalog]
        if (any(output == path.resolve() for path in originals)
                or (args.output.exists() and any(args.output.samefile(path) for path in originals))):
            raise CaptureError("output must not overwrite an original input or catalog")
        if output.suffix.lower() == ".log" and any(
                output.is_relative_to((args.input_root / directory).resolve())
                for directory in BENIGN_DIRECTORIES):
            raise CaptureError("output .log files must be outside the selected benign input directories")
        report = analyze_root(args.input_root, args.catalog)
        write_report(args.output, report)
    except (CaptureError, OSError, KeyError, TypeError, ValueError, InvalidOperation) as exc:
        print(f"analyze_forester_corpus: {exc}", file=sys.stderr)
        return 2
    if report["validation_status"] == "invalid_input_data":
        print("analyze_forester_corpus: invalid input data; inspect the written failure report", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
