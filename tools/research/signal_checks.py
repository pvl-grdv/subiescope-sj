#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Reproduce selected offline signal checks on the published Forester recordings."""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import re
import struct
from zipfile import ZipFile


import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from forester_reference_zip import verified_members

DBC = Path(__file__).resolve().parents[2] / "data/opendbc/generated/subaru_forester_2017_generated.dbc"
DBC_SHA256 = "0f7d0860fef0cbf091d7c6f4cf585667d7a1a350e3ba6a0284328fa6d1e7b2d7"
SOURCE = "https://doi.org/10.11583/DTU.24805506.v1"
DBC_SOURCE = ("https://github.com/commaai/opendbc/tree/341fb3d99334f1245018d89ca6aae981f07a63ae/"
              "opendbc/dbc/generator/subaru")
# This fixture contains only classic standard-ID frames with one channel, in microseconds.
FRAME = re.compile(rb"\((\d+)\.(\d{6})\) can0 ([0-7][0-9A-F]{2})#((?:[0-9A-F]{2}){0,8})")
SELECTED = {"148", "140", "360", "371", "0D4", "002", "0D0", "0D1", "141"}
PEERS = {"steer_371": "steer_002", "steer_002": "steer_0d0", "wheel_mean": "speed_0d1", "rpm_141": "rpm_140"}
SUMMARY = "summary_n_min_p01_p50_p99_max"


def file_hash(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def dbc_messages(path):
    messages = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        declaration = re.match(r"BO_ (\d+) (\w+): (\d+)", line)
        if declaration:
            address, name, length = declaration.groups()
            message = {"name": name, "dlc": int(length), "signals": []}
            messages[f"{int(address):03X}"] = message
        elif line.startswith(" SG_ "):
            message["signals"].append(line.split()[1])
    return messages


def summarize(hist):
    """Compute quantiles from exact value counts without storing individual samples."""
    items = sorted(hist.items())
    n = sum(hist.values())
    quantiles = []
    for fraction in (0, .01, .5, .99, 1):
        index = round((n - 1) * fraction)
        count = 0
        for value, frequency in items:
            count += frequency
            if count > index:
                quantiles.append(value)
                break
    return [n, *quantiles]


def selected_values(address, payload):
    if address == "140":
        return {"rpm_140": int.from_bytes(payload[2:4], "little") & 0x3fff}
    if address == "141":
        return {"rpm_141": int.from_bytes(payload[4:6], "little") & 0xfff}
    if address == "360":
        return {"oil": payload[2] - 40, "coolant": payload[3] - 40}
    if address == "002":
        return {"steer_002": int.from_bytes(payload[:2], "big", signed=True) * .1}
    if address == "371":
        return {"steer_371": int.from_bytes(payload[5:7], "little", signed=True) * -.033}
    if address == "0D0":
        return {"steer_0d0": int.from_bytes(payload[:2], "little", signed=True) * -.1}
    if address == "0D1":
        return {"speed_0d1": int.from_bytes(payload[:2], "little") * .05625}
    if address == "0D4":
        wheels = struct.unpack("<4H", payload)
        values = {k: v * .0592 for k, v in zip(("fl", "fr", "rl", "rr"), wheels)}
        values["wheel_mean"] = sum(wheels) / 4 * .0592
        values["wheel_spread"] = (max(wheels) - min(wheels)) * .0592
        return values
    raise ValueError(f"Unexpected selected ID {address}")


def check_log(stream, name, counts, messages):
    hist = defaultdict(Counter)
    gears = Counter()
    gear_examples = {}
    extrema = {}
    previous = {}
    diag_counts = Counter()
    first_371_outlier = None
    last_002_line = None
    for index, line in enumerate(stream, 1):
        text = line.rstrip(b"\r\n")
        match = FRAME.fullmatch(text)
        if not match:
            raise ValueError(f"{name}:{index}: unexpected frame format")
        seconds, fraction, address_bytes, hexadecimal = match.groups()
        address = address_bytes.decode("ascii")
        length = len(hexadecimal) // 2
        counts[address][str(length)] += 1
        if address in {"767", "76F", "7C2", "7CA"}:
            diag_counts[address] += 1
        if address not in SELECTED:
            continue
        if length != messages[address]["dlc"]:
            raise ValueError(f"{name}:{index}: length mismatch on selected ID {address}")
        payload = bytes.fromhex(hexadecimal.decode("ascii"))
        if address == "148":
            key = f"{payload[0]:02X}/{payload[6] & 15:X}/{payload[6] >> 4:X}"
            gears[key] += 1
            hist["Manual_Gear"][payload[0] >> 4] += 1
            hist["Paddle_Shift"][(payload[7] >> 4) & 3] += 1
            if key not in gear_examples:
                gear_examples[key] = [index, text.decode("ascii")]
            continue
        timestamp = int(seconds) * 1_000_000 + int(fraction)
        for field, value in selected_values(address, payload).items():
            value = round(value, 6)
            hist[field][value] += 1
            if field not in extrema:
                example = [index, text.decode("ascii")]
                extrema[field] = [value, example, value, example]
            if value < extrema[field][0]:
                extrema[field][:2] = [value, [index, text.decode("ascii")]]
            if value > extrema[field][2]:
                extrema[field][2:] = [value, [index, text.decode("ascii")]]
            if field == "steer_002":
                last_002_line = (index, text)
            if field == "steer_371" and abs(value) > 600 and first_371_outlier is None:
                first_371_outlier = {"value": value, "line": [index, text.decode("ascii")]}
                if "steer_002" in previous:
                    previous_time, previous_angle = previous["steer_002"]
                    elapsed = timestamp - previous_time
                    if 0 <= elapsed <= 20_500:
                        previous_index, previous_text = last_002_line
                        first_371_outlier["prior_002"] = {"elapsed_us": elapsed, "value": previous_angle,
                                                         "line": [previous_index, previous_text.decode("ascii")]}
            previous[field] = (timestamp, value)
            peer = PEERS.get(field)
            if peer in previous:
                peer_timestamp, peer_value = previous[peer]
                if 0 <= timestamp - peer_timestamp <= 20_500:
                    difference = round(abs(value - peer_value), 6)
                    hist[f"{field}__absdiff_vs_previous_{peer}"][difference] += 1
    log = {"Manual_Gear_counts": hist.get("Manual_Gear", {}), "Paddle_Shift_counts": hist.get("Paddle_Shift", {}),
           "gear_by_b0_gear_gear2": gears, "gear_examples": gear_examples,
           SUMMARY: {key: summarize(values) for key, values in hist.items()},
           "extreme_examples": extrema, "diagnostic_like_counts": diag_counts,
           "first_371_outside_declared_limits": first_371_outlier,
           "steer_371_outside_DBC_declared_limits": sum(n for angle, n in hist.get("steer_371", {}).items()
                                                         if abs(angle) > 600)}
    return log, gears, hist


def summarize_group(gears, values):
    conditional = defaultdict(Counter)
    disagree = {}
    for key, count in gears.items():
        byte0, gear, gear2 = key.split("/")
        conditional[byte0][gear] += count
        if gear != gear2:
            disagree[key] = count
    steering = values.get("steer_002", {})
    return {"Manual_Gear_counts": values.get("Manual_Gear", {}), "Paddle_Shift_counts": values.get("Paddle_Shift", {}),
            "0x148_frames": sum(gears.values()), "byte0_then_Gear_counts": conditional,
            "Gear_vs_Gear_2_disagree": sum(disagree.values()), "Gear_vs_Gear_2_disagree_triples": disagree,
            "steering_outside_DBC_declared_limits": sum(n for angle, n in steering.items() if abs(angle) > 500),
            "steer_371_outside_DBC_declared_limits": sum(n for angle, n in values.get("steer_371", {}).items()
                                                         if abs(angle) > 600),
            SUMMARY: {field: summarize(hist) for field, hist in values.items()}}


def coverage(counts, messages):
    matched = counts.keys() & messages.keys()
    unknown = counts.keys() - messages.keys()
    exact = {addr: counts[addr][str(messages[addr]["dlc"])] for addr in matched}
    described = {addr for addr in matched if messages[addr]["signals"]}
    mismatched = {addr: counts[addr] for addr in matched if any(
        int(length) != messages[addr]["dlc"] for length in counts[addr])}
    return {"dbc_sha256": DBC_SHA256, "observed_ids": len(counts), "dbc_ids": len(messages),
            "mapped_ids": sorted(matched), "missing_dbc_ids": sorted(messages.keys() - counts.keys()),
            "unknown_ids": sorted(unknown), "unknown_frames": sum(sum(counts[a].values()) for a in unknown),
            "signal_less": {a: counts[a] for a in matched - described}, "length_mismatches": mismatched,
            "matched_dlcs_with_signals": sum(exact[a] for a in described),
            "mapped_frames": sum(sum(counts[a].values()) for a in matched),
            "signal_count_prior_to_dlc_filter": sum(len(messages[a]["signals"]) for a in described),
            "matched_full_length_signal_count": sum(len(messages[a]["signals"]) for a in described if exact[a])}


def analyze(archive_path, dbc_path):
    input_hash = file_hash(archive_path)
    dbc_hash = file_hash(dbc_path)
    if dbc_hash != DBC_SHA256:
        raise ValueError(f"{dbc_path.name}: expected SHA-256 {DBC_SHA256}, found {dbc_hash}")
    messages = dbc_messages(dbc_path)
    counts = defaultdict(Counter)
    group_gears = defaultdict(Counter)
    group_values = defaultdict(lambda: defaultdict(Counter))
    logs = {}
    with ZipFile(archive_path) as archive:
        members = verified_members(archive, include_extra=False)
        for name, member in sorted(members.items()):
            with archive.open(member) as stream:
                log, gears, hist = check_log(stream, name, counts, messages)
            logs[name] = log
            if "/drive modes/" in name:
                group = "named_modes"
            elif "/attack-free-" in name:
                group = "four_long_drives"
            else:
                group = "accessory"
            for category in (group, "all_logs"):
                group_gears[category].update(gears)
                for field, values in hist.items():
                    group_values[category][field].update(values)
    return {"source": {"archive_sha256": input_hash, "dbc_sha256": dbc_hash, "dataset": SOURCE,
                       "dbc_source": DBC_SOURCE, "dataset_license": "CC BY 4.0", "dbc_license": "MIT",
                       "scope": "Offline checks against 12 reference recordings. Filename labels are the only selector ground truth. Physical signal calibration and applicability to other vehicles remain unverified."},
            "coverage": coverage(counts, messages), "logs": logs, "fields_and_units": FIELDS_AND_UNITS,
            "groups": {k: summarize_group(gears, group_values[k]) for k, gears in group_gears.items()}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, required=True, help="DTU can-log ZIP or the 12 normal Forester logs in a ZIP")
    parser.add_argument("--dbc", type=Path, default=DBC)
    parser.add_argument("--output", type=Path, default=Path("signal-checks.json"))
    parser.add_argument("--check", action="store_true", help="compare with the saved report without writing")
    args = parser.parse_args()
    report = json.dumps(analyze(args.archive, args.dbc), indent=2, sort_keys=True) + "\n"
    if args.check:
        if args.output.read_bytes() != report.encode("utf-8"):
            raise SystemExit(f"{args.output.name} differs from regenerated output")
        print(f"{args.output.name} verified")
    else:
        args.output.write_bytes(report.encode("utf-8"))


FIELDS_AND_UNITS = {
    "manual_and_paddle": (
        "0x148 Manual_Gear = byte0 >> 4 (DBC 4|4@1+), Paddle_Shift = (byte7 >> 4) & 3 "
        "(DBC 60|2@1+). Zero throughout describes the extracted bits. Paddle fitment, use and field "
        "validity on the recording vehicle remain unverified. The Gear values alone cannot distinguish "
        "an actual ratio, a commanded ratio or a simulated CVT step."
    ),
    "rpm_140": '0x140 Engine_RPM: (byte2 + 256*byte3) & 0x3fff; source unit blank, rpm from signal name.',
    "rpm_141": '0x141 Engine_RPM: (byte4 + 256*byte5) & 0x0fff; source unit blank, rpm from signal name.',
    "oil_and_coolant": '0x360 Oil_Temp = byte2 - 40, Coolant_Temp = byte3 - 40; source units blank.',
    "steer_002": '0x002 Steering_Angle = big-endian signed 16-bit word at bytes 0..1 times 0.1 degree.',
    "steer_371": "0x371 Steering_Angle = little-endian signed 16-bit word at bytes 5..6 times -0.033; upstream unit blank and declared limits -600 to 600. Comparison to prior 0x002 is asynchronous and uncalibrated.",
    "steer_0d0": '0x0D0 Steering_Angle = little-endian signed 16-bit word at bytes 0..1 times -0.1; source unit blank.',
    "wheels": '0x0D4 FL,FR,RL,RR = unsigned little-endian words at byte pairs 0..1,2..3,4..5,6..7 times 0.0592 KPH.',
    "wheel_spread_and_mean": 'Difference of max and min, and arithmetic mean, respectively, across four scaled wheel fields, KPH.',
    "speed_0d1": '0x0D1 Speed = unsigned little-endian word at bytes 0..1 times 0.05625 KPH.',
    "gear": '0x148 Gear uses low nibble of byte6; Gear_2 uses high nibble. Gear value table gives 0=N,1..6=D,14=R,15=P. The low nibble of byte0 has no upstream definition. Aggregate keys for byte0/Gear/Gear_2 are uppercase hex; counts are frames.',
    "pairing": 'Optional cross-field comparisons take absolute difference against latest earlier frame of the other ID within 20.5 ms of current sample, resetting at file boundary.',
    "quantiles": 'Nearest rank to p*(n-1), zero-based, using Python round including ties-to-even; first n, then min,p01,p50,p99,max.',
    "line_examples": 'One-based line numbers within original ZIP paths; extreme examples are first occurrences of each extremum.',
}


if __name__ == "__main__":
    main()
