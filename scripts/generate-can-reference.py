#!/usr/bin/env python3
"""Regenerate synthetic decoding expectations using pinned public opendbc code.

No vehicle I/O or application decoder is used. Run --check in CI. The vendored
dbc.py is byte-exact MIT upstream source; AST selection loads only its definition
parser and bit extractor, excluding unrelated vehicle/checksum dependencies.
Checksum hooks are explicitly disabled: these vectors test arithmetic only.
"""

import argparse
import ast
from dataclasses import dataclass, field
from functools import cache
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import types


ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "Tests/Fixtures/CAN"
UPSTREAM = ROOT / "Sources/SSMKit/Resources/CAN/Upstream"
REVISION = "341fb3d99334f1245018d89ca6aae981f07a63ae"
BLOBS = {
    "_subaru_preglobal_2015.dbc": "68481791fb9d6f91945b05af1fc7f01175416dcd",
    "subaru_forester_2017.dbc": "34dc730a58bd3dfc78e40440171c8096e61315d7",
}


def verify_blob(path, expected):
    content = path.read_bytes()
    actual = hashlib.sha1(f"blob {len(content)}\0".encode() + content).hexdigest()
    if actual != expected:
        raise ValueError(f"Pinned upstream Git blob changed: {path.name}")
    return content.decode("utf-8")


def reference_parser():
    path = FIXTURES / "upstream-dbc.py"
    source = verify_blob(path, "e1f9651c54c2cb3a9b656148d501a13ec4473477")
    classes = {"SignalType", "Signal", "Msg", "Val", "DBC"}
    constants = {"BO_RE", "SG_RE", "SGM_RE", "VAL_RE", "VAL_SPLIT_RE"}
    selected = []
    for node in ast.parse(source, filename=str(path)).body:
        if isinstance(node, ast.ClassDef) and node.name in classes:
            selected.append(node)
        elif isinstance(node, ast.Assign) and any(
            isinstance(target, ast.Name) and target.id in constants for target in node.targets
        ):
            selected.append(node)
    module = types.ModuleType("subiescope_opendbc_arithmetic_reference")
    sys.modules[module.__name__] = module
    module.__dict__.update({
        "dataclass": dataclass, "field": field, "cache": cache, "os": os, "re": re,
        # Deliberate scope: no integrity assertion or other vehicle code executes.
        "get_checksum_state": lambda _name: None,
        "set_signal_type": lambda *_args: None,
    })
    exec(compile(ast.Module(body=selected, type_ignores=[]), str(path), "exec"), module.__dict__)
    original_class = module.DBC.__wrapped__  # upstream @cache wraps the class
    return object.__new__(original_class)


def expected_fixture():
    parser = reference_parser()
    source = "\n".join(verify_blob(UPSTREAM / name, sha) for name, sha in BLOBS.items())
    parser._parse_content("subaru_forester_2017_generated", source)
    assert len(parser.msgs) == 28
    assert sum(len(message.sigs) for message in parser.msgs.values()) == 145
    patterns = [
        bytes(8), bytes([255] * 8), bytes([170] * 8), bytes([85] * 8),
        bytes([1, 2, 4, 8, 16, 32, 64, 128]), bytes([241, 127, 128, 17, 214, 43, 156, 101]),
    ]
    vectors = []
    for message in sorted(parser.msgs.values(), key=lambda item: item.address):
        for pattern in patterns:
            payload = pattern[:message.size]
            expected = []
            for signal in message.sigs.values():
                raw = signal.get_raw_value(payload)
                signed = raw
                if signal.is_signed and raw & (1 << (signal.size - 1)):
                    signed -= 1 << signal.size
                expected.append({
                    "name": signal.name, "rawBits": raw, "rawValue": signed,
                    "value": signed * signal.factor + signal.offset,
                })
            vectors.append({"messageID": message.address, "payload": list(payload), "signals": expected})
    return {
        "upstreamRevision": REVISION,
        "source": "Synthetic payloads; original pinned opendbc parser and Signal.get_raw_value. No capture, checksum or vehicle validation.",
        "vectors": vectors,
    }


def main():
    argument_parser = argparse.ArgumentParser(description=__doc__)
    argument_parser.add_argument("--check", action="store_true")
    arguments = argument_parser.parse_args()
    fixture = expected_fixture()
    content = json.dumps(fixture, indent=2, ensure_ascii=False, allow_nan=False) + "\n"
    target = FIXTURES / "opendbc-reference.json"
    if arguments.check:
        if not target.is_file() or target.read_text() != content:
            raise SystemExit("CAN reference fixture differs; run scripts/generate-can-reference.py")
    else:
        target.write_text(content)
    comparisons = sum(len(vector["signals"]) for vector in fixture["vectors"])
    print(f"Verified pinned opendbc oracle: {len(fixture['vectors'])} synthetic frames / {comparisons} field expectations.")


if __name__ == "__main__":
    main()
