#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Read a classic candump file offline and export selected Forester SJ DBC candidates."""

import argparse
from collections import Counter
from contextlib import nullcontext
import csv
from pathlib import Path
import sys

if __package__:
    from .analyze_forester_corpus import CandidateField, Catalog, DEFAULT_CATALOG, InvalidRow, parse_row
else:
    from analyze_forester_corpus import CandidateField, Catalog, DEFAULT_CATALOG, InvalidRow, parse_row


# Scope is the first stationary comparison. All bit positions and arithmetic
# come from the checked-in upstream catalog. Keep duplicate references distinct.
SIGNALS = {
    0x002: ("Steering_Angle", "COUNTER"),
    0x0D1: ("Speed",),
    0x0D2: ("Brake_Light",),
    0x0D4: ("FL", "FR", "RL", "RR"),
    0x140: ("Engine_RPM", "COUNTER"),
    0x141: ("Engine_RPM",),
    0x144: ("Brake_Pedal_On",),
    0x148: ("Gear", "Gear_2", "COUNTER"),
    0x152: ("Brake_Light",),
    0x360: ("Oil_Temp", "Coolant_Temp"),
}
COLUMNS = ("line", "timestamp_s", "interface", "frame_format", "can_id", "dlc", "payload_hex",
           "status", "reference_dlc", "message", "signal", "raw", "source_scaled", "source_unit", "choice")


def reference_fields(catalog):
    fields = {}
    for identifier, names in SIGNALS.items():
        definitions = {s["name"]: s for s in catalog.messages[identifier]["signals"]}
        fields[identifier] = [CandidateField(definitions[name]) for name in names]
    return fields


def decode_stream(source, output, errors):
    catalog = Catalog(DEFAULT_CATALOG)
    fields = reference_fields(catalog)
    writer = csv.writer(output, lineterminator="\n")
    writer.writerow(COLUMNS)
    counts = Counter()
    for line, data in enumerate(source, 1):
        try:
            frame = parse_row(data, "", line)
        except InvalidRow as exc:
            counts["invalid"] += 1
            print(f"line {line}: {exc}", file=errors)
            continue
        if frame is None:
            continue
        identifier = frame.arbitration_id
        standard = frame.frame_format == "standard"
        can_id = f"{identifier:03X}" if standard else f"{identifier:08X}"
        dlc = len(frame.payload)
        row = (line, frame.timestamp, frame.interface, frame.frame_format, can_id, dlc, frame.payload_hex)
        message = catalog.messages.get(identifier) if standard else None
        ref_dlc = message["declared_dlc"] if message else ""
        name = message["name"] if message else ""
        if message is None:
            status = "raw_unknown_id"
        elif dlc != ref_dlc:
            status = "raw_dlc_mismatch"
        elif identifier not in fields:
            status = "raw_unselected"
        else:
            status = "reference_candidate"
        counts[status] += 1
        if status == "reference_candidate":
            value = int.from_bytes(frame.payload, "little")
            for field in fields[identifier]:
                raw = field.raw(value)
                writer.writerow((*row, status, ref_dlc, name, field.name, raw, field.physical(raw),
                                 field.source["unit"], field.choices.get(raw, "")))
        else:
            writer.writerow((*row, status, ref_dlc, name, "", "", "", "", ""))
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", help="classic candump file, or - for standard input")
    args = parser.parse_args()
    try:
        stream = nullcontext(sys.stdin.buffer) if args.capture == "-" else Path(args.capture).open("rb")
        with stream as source:
            counts = decode_stream(source, sys.stdout, sys.stderr)
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{exc}\n")
    valid = sum(counts.values()) - counts["invalid"]
    print(f"{valid} CAN frames, {counts['reference_candidate']} decoded by reference, "
          f"{counts['raw_unknown_id']} unknown, {counts['raw_unselected']} outside selected signals, "
          f"{counts['raw_dlc_mismatch']} length mismatches, {counts['invalid']} invalid lines", file=sys.stderr)
    return int(not valid or counts["invalid"] > 0)


if __name__ == "__main__":
    sys.exit(main())
