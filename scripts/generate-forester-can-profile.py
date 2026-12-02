#!/usr/bin/env python3
"""Reproduce the bundled offline Forester profile from pinned public MIT sources.

No network, vehicle I/O, imports of executable upstream code or runtime Python dependency.
The two exact DBC files were obtained independently from commaai/opendbc, not a private archive.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
DEST = ROOT / "Sources/SSMKit/Resources/CAN"
REVISION = "341fb3d99334f1245018d89ca6aae981f07a63ae"
SOURCES = [
    ("_subaru_preglobal_2015.dbc", "opendbc/dbc/generator/subaru/_subaru_preglobal_2015.dbc",
     "68481791fb9d6f91945b05af1fc7f01175416dcd"),
    ("subaru_forester_2017.dbc", "opendbc/dbc/generator/subaru/subaru_forester_2017.dbc",
     "34dc730a58bd3dfc78e40440171c8096e61315d7"),
    ("LICENSE.opendbc", "LICENSE", "f1fd199c632b14a8917580bbb2e2624291d6a428"),
]
NUMBER = r"[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?"
SIGNAL = re.compile(r'^\s*SG_\s+(\w+)\s*:\s*(\d+)\|(\d+)@([01])([+-])\s*'
                    rf'\(({NUMBER}),({NUMBER})\)\s*\[({NUMBER})\|({NUMBER})\]\s*"([^"\\]*)"')
MESSAGE = re.compile(r"^BO_\s+(\d+)\s+(\w+):\s+(\d+)\s+")
VALUE = re.compile(r"^VAL_\s+(\d+)\s+(\w+)\s+(.*);$")
ENUM = re.compile(r'(-?\d+)\s+"([^"\\]*)"')


def generate():
    messages = []
    enums = []
    provenance = []
    originals = []
    for filename, upstream_path, expected in SOURCES:
        raw = (DEST / "Upstream" / filename).read_bytes()
        blob = hashlib.sha1(b"blob " + str(len(raw)).encode() + b"\0" + raw).hexdigest()
        if blob != expected:
            raise ValueError(f"Source bytes changed: {filename}: {blob} != {expected}")
        url = f"https://github.com/commaai/opendbc/blob/{REVISION}/{upstream_path}"
        originals.append({"file": f"Upstream/{filename}", "sourceURL": url, "gitBlobSHA": blob,
                          "sha256": hashlib.sha256(raw).hexdigest(), "bytes": len(raw)})
        if filename.endswith(".dbc"):
            provenance.append({"sourceURL": url, "revision": REVISION, "license": "MIT",
                               "attribution": "Copyright (c) 2020, Comma.ai, Inc.", "gitBlobSHA": blob})
            current = None
            for line in raw.decode("utf-8").splitlines():
                if match := MESSAGE.match(line):
                    address, name, dlc = match.groups()
                    current = {"id": int(address), "name": name, "dlc": int(dlc),
                               "isExtended": False, "signals": []}
                    messages.append(current)
                elif match := SIGNAL.match(line):
                    if current is None:
                        raise ValueError("Signal without message")
                    name, start, bits, endian, sign, factor, offset, low, high, unit = match.groups()
                    current["signals"].append({"name": name, "startBit": int(start), "bitLength": int(bits),
                        "byteOrder": "littleEndian" if endian == "1" else "bigEndian",
                        "isSigned": sign == "-", "factor": float(factor), "offset": float(offset),
                        "minimum": float(low), "maximum": float(high), "unit": unit or None,
                        "valueDescriptions": {}})
                elif line.lstrip().startswith("SG_ "):
                    raise ValueError(f"Unsupported signal syntax: {line}")
                elif match := VALUE.match(line):
                    address, name, values = match.groups()
                    enums.append((int(address), name, dict(ENUM.findall(values))))
    for address, name, values in enums:
        message = next(m for m in messages if m["id"] == address)
        signal = next(s for s in message["signals"] if s["name"] == name)
        signal["valueDescriptions"] = values
    messages.sort(key=lambda item: item["id"])
    assert len(messages) == 28
    assert sum(len(m["signals"]) for m in messages) == 145
    assert sum(s["byteOrder"] == "bigEndian" for m in messages for s in m["signals"]) == 5
    profile = {
        "id": "opendbc.forester-sj-2017-2018", "name": "Forester SJ 2017–2018 (opendbc)",
        "platform": "SUBARU_FORESTER_PREGLOBAL", "modelYears": [2017, 2018],
        "verification": "Upstream definitions; not validated on the connected vehicle. Offline decoding only.",
        "provenance": provenance, "messages": messages,
    }
    manifest = {"sourceRepository": "https://github.com/commaai/opendbc", "revision": REVISION,
                "license": "MIT", "licenseFile": "Upstream/LICENSE.opendbc", "originals": originals,
                "generatedFile": "forester-sj-2017-opendbc.json", "messages": 28, "signals": 145,
                "changes": "Flattened IMPORT and normalized DBC metadata to JSON; units and formulas retained."}
    return {"forester-sj-2017-opendbc.json": profile, "source-manifest.json": manifest}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if generated files differ; write nothing")
    args = parser.parse_args()
    for name, contents in generate().items():
        output = json.dumps(contents, ensure_ascii=False, indent=2) + "\n"
        path = DEST / name
        if args.check:
            if not path.exists() or path.read_text(encoding="utf-8") != output:
                raise SystemExit(f"Generated file differs: {path.relative_to(ROOT)}")
        else:
            path.write_text(output, encoding="utf-8")
    print("Forester profile: 28 messages, 145 signals; exact source hashes verified.")


if __name__ == "__main__":
    main()
