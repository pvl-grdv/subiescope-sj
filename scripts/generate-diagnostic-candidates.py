#!/usr/bin/env python3
"""Normalize a reviewed public OBDb subset without network or vehicle access.

The retained input and derived JSON are CC-BY-SA-4.0; see the resource README.
This adapter handles only the pinned, numeric Forester subset. Unknown schema
fields require review. It never discovers modules, sends requests or configures
the source's ELM-specific timeout/flow-control hints.
"""

import argparse
import hashlib
import json
from pathlib import Path
import sys


ROOT = Path(__file__).resolve().parents[1]
RESOURCES = ROOT / "Sources/SSMKit/Resources/DiagnosticCandidates"
REVISION = "dc607d172e52c4d575463457e0ff19828b982e0a"
REPOSITORY = "https://github.com/OBDb/Subaru-Forester"
SOURCE_URL = f"{REPOSITORY}/blob/{REVISION}/signalsets/v3/default.json"
SOURCE_SHA256 = "36fc3f4acc4e388e7b7f4dbead3df7c0b5c30ecafd64704fa0987ccd344dbddc"
ATTRIBUTION = "Vehicle signal definitions by OBDb contributors (https://github.com/OBDb), CC BY-SA 4.0."
CHANGES = (
    "Selected 24 explicit-address CVT/AWD, ABS and TPMS commands; normalized "
    "into SubieScope definitions with original signal IDs, numerical formats, "
    "units and source conditions. Added candidate-only metadata and a read-once "
    "policy for TPMS identifiers. No target-vehicle compatibility is asserted."
)
SOURCE_FILES = [
    ("Source/default.json", "signalsets/v3/default.json", SOURCE_SHA256),
    ("LICENSE-CC-BY-SA-4.0.txt", "LICENSE", "8cb7fbf0c30ba8728f4d6d276238b43554f41f8b435e23141a54f58560f5844c"),
    ("Source/Fixtures/2025-cvt-temperature.yaml", "tests/test_cases/2025/commands/7A3.7AB.2210D2.yaml", "058fbea0700f9f2e1ab9cad45397d8fe9b62c8df5ad2e1e4e61da24e104551de"),
    ("Source/Fixtures/2025-awd-current.yaml", "tests/test_cases/2025/commands/7A3.7AB.2212B5.yaml", "2cf940a6761f3938f041d774106491be5a7a94b99fc4d1c94f91feae4ec82d95"),
    ("Source/Fixtures/2015-steering-angle.yaml", "tests/test_cases/2015/commands/7B0.7B8.221029|t=64,fc=1.yaml", "1dd0ae8141a69b7d1c4936b7b00f14c2cbb5adf116f74b973c49c6b5aa0b1bdd"),
    ("Source/Fixtures/2016-tire-pressure.yaml", "tests/test_cases/2016/commands/753.75B.221022|t=64,fc=1.yaml", "75c1037759c1fb4774b3e539aca54acdc61a280dfac13c5688dd0441fe80f403"),
]
GROUPS = {"7A3": ("cvtAWD", "7AB"), "7B0": ("abs", "7B8"), "753": ("tpms", "75B")}


def checked_source(path, expected_sha256):
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected_sha256:
        raise ValueError(f"SHA-256 mismatch for retained public source {path.name}")
    return data


def reviewed_fields(value, allowed, kind):
    if not isinstance(value, dict):
        raise ValueError(f"Expected an object for {kind}")
    unknown = set(value) - set(allowed)
    if unknown:
        raise ValueError(f"Unsupported {kind} fields: {sorted(unknown)}")


def signal_definition(signal):
    reviewed_fields(signal, {"id", "name", "path", "fmt", "suggestedMetric"}, "signal")
    fmt = signal["fmt"]
    reviewed_fields(fmt, {"bix", "len", "min", "max", "mul", "div", "add", "sign", "unit", "nullmin", "nullmax"}, "fmt")
    start = fmt.get("bix", 0)
    if not isinstance(start, int) or start < 0 or not 1 <= fmt["len"] <= 32:
        raise ValueError("Unsupported numeric bit span")
    return {
        "id": signal["id"], "name": signal["name"],
        "byteOffset": start // 8, "bitOffset": start % 8,
        "bitWidth": fmt["len"], "signed": fmt.get("sign", False),
        "byteOrder": "bigEndian",
        "scaling": {"multiplier": fmt.get("mul", 1), "divisor": fmt.get("div", 1), "offset": fmt.get("add", 0)},
        "unit": fmt.get("unit", "scalar"), "minimum": fmt.get("min"), "maximum": fmt.get("max"),
        "nullBounds": {"atOrBelow": fmt.get("nullmin"), "atOrAbove": fmt.get("nullmax")},
        # Codable Dictionary<Int64, String> uses alternating keys/values, even
        # when empty. This source subset has no enumeration maps; do not invent one.
        "enumeration": [],
    }


def build_catalog(source):
    provenance = {"sourceURL": SOURCE_URL, "revision": REVISION,
                  "license": "CC-BY-SA-4.0", "attribution": ATTRIBUTION, "notes": CHANGES}
    entries = []
    for command in source["commands"]:
        header = command.get("hdr")
        if header not in GROUPS:
            continue
        reviewed_fields(command, {"hdr", "rax", "cmd", "freq", "dbg", "dbgfilter", "tmo", "fcm1", "signals"}, "command")
        group, reply = GROUPS[header]
        if command.get("rax") != reply or set(command["cmd"]) != {"22"}:
            raise ValueError("The reviewed subset requires explicit routes and one Mode 22 DID")
        did_hex = command["cmd"]["22"]
        if len(did_hex) != 4:
            raise ValueError("Mode 22 identifiers must contain exactly two bytes")
        did = int(did_hex, 16)
        source_filter = command.get("dbgfilter")
        if source_filter is not None:
            reviewed_fields(source_filter, {"from", "to", "years"}, "debug filter")
        if command.get("dbg") is not True and source_filter is None:
            raise ValueError("The reviewed candidate requires its original debug condition")
        signals = [signal_definition(signal) for signal in command["signals"]]
        name = signals[0]["name"]
        if header == "753":
            name = "Four tire pressures" if did == 0x1022 else "TPMS sensor identifiers"
        condition_note = "Source debug condition: " + json.dumps(
            {key: command[key] for key in ("dbg", "dbgfilter") if key in command}, sort_keys=True)
        entries.append({
            "group": group,
            "usage": "identificationRead" if (header, did) == ("753", 0x1028) else "liveRead",
            "sourceDebug": command.get("dbg"),
            "sourceDebugFilter": source_filter,
            "sourceFrequency": command["freq"],
            "sourceTimeout": command.get("tmo"),
            "sourceFlowControlMode1": command.get("fcm1"),
            "definition": {
                "id": f"obdb.forester.{REVISION[:12]}.{header}.{did_hex}",
                "name": name, "protocolName": "uds-on-isotp",
                "requestAddress": int(header, 16), "responseAddress": int(reply, 16),
                "request": [0x22, did >> 8, did & 0xFF],
                "responsePrefix": [0x62, did >> 8, did & 0xFF],
                "signals": signals, "exactDataLength": None,
                "provenance": [provenance],
                "applicability": {
                    "models": ["Forester"], "modelYears": [], "ecuIdentifiers": [],
                    "calibrationIdentifiers": [], "markets": [],
                    "notes": "Reviewed for MY2017 research, without positive year, ECU or calibration applicability. " + condition_note,
                },
                "verification": {
                    "status": "candidate", "evidenceReferences": [],
                    "notes": "Not verified on the connected ECU. A positive reply does not verify this formula. " + condition_note,
                },
            },
        })
    if len(entries) != 24 or sum(len(e["definition"]["signals"]) for e in entries) != 30:
        raise ValueError("The reviewed 24-command / 30-signal subset changed")
    return {"schemaVersion": 1, "name": "Forester research candidates", "reviewedModelYear": 2017,
            "source": provenance, "entries": entries}


def encoded(value):
    return (json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + "\n").encode("utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Verify source hashes and deterministic output without writing")
    args = parser.parse_args()
    original_files = []
    for local_path, upstream_path, digest in SOURCE_FILES:
        data = checked_source(RESOURCES / local_path, digest)
        git_object = f"blob {len(data)}\0".encode("ascii") + data
        original_files.append({
            "file": local_path, "sourcePath": upstream_path,
            "sourceURL": f"{REPOSITORY}/blob/{REVISION}/{upstream_path}",
            "revision": REVISION, "license": "CC-BY-SA-4.0",
            "sha256": digest, "gitBlobSHA": hashlib.sha1(git_object).hexdigest(), "bytes": len(data),
        })
    source = json.loads(checked_source(RESOURCES / "Source/default.json", SOURCE_SHA256))
    outputs = {
        RESOURCES / "forester-research.json": encoded(build_catalog(source)),
        RESOURCES / "Source/manifest.json": encoded({
            "schemaVersion": 1, "attribution": ATTRIBUTION, "modifications": CHANGES,
            "originalFiles": original_files,
        }),
    }
    for path, data in outputs.items():
        if args.check:
            if not path.is_file() or path.read_bytes() != data:
                raise ValueError(f"Generated file is stale: {path.relative_to(ROOT)}")
        else:
            path.write_bytes(data)
    print("Verified public source hashes and 24 Forester research commands / 30 signals" if args.check
          else "Generated 24 Forester research commands / 30 signals from pinned public data")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError) as error:
        print(error, file=sys.stderr)
        raise SystemExit(1)
