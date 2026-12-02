"""Find corroborated monitor-channel descriptors in one saved SSM4 28.6 project.

This is a bounded signature search in FPDF diagnostic records, not a full
freeze-frame parser. Other descriptor layouts, channels outside the supplied
profiles and names absent from the companion English cache will be missed.
Offsets identify the first byte of the local channel number. No stored
diagnostic values, on-wire identifiers or requests are interpreted.
"""
import argparse
from collections import defaultdict
import csv
from hashlib import sha256
from pathlib import Path
import struct
import sys

if __package__:
    from .read_ssm4_project_ids import read_table
else:
    from read_ssm4_project_ids import read_table


def unit_field(data, pos, end):
    if pos + 8 > end:
        return None
    key, length = struct.unpack_from("<II", data, pos)
    pos += 8
    if length > min(25, end - pos) or (key and not length):
        return None
    raw = data[pos:pos + length]
    if not all(32 <= byte <= 126 or byte >= 160 for byte in raw):
        return None
    return key, raw.decode("cp1252"), pos + length


def descriptors(data, wanted, labels):
    """Yield matches against independently stored family membership and text keys."""
    end = len(data) - 80
    if end < 4 or data[4:7] != b"\x0b\x10\x03" or any(data[end:]):
        raise ValueError("invalid FPDF header or trailer")
    start = 4 + struct.unpack_from("<I", data)[0]
    if not 7 <= start <= end:
        raise ValueError("invalid FPDF header size")

    for pos in range(start, end - 9):
        local, key, length = struct.unpack_from("<HII", data, pos)
        if local not in wanted or key not in labels or not 1 <= length <= 120:
            continue
        text_end = pos + 10 + length
        if text_end + 4 > end or data[text_end:text_end + 4] != bytes(4):
            continue
        raw = data[pos + 10:text_end]
        if not all(32 <= byte <= 126 or byte >= 160 for byte in raw):
            continue
        name = raw.decode("cp1252")
        # The cache can retain a previous label's suffix. FPDF supplies length.
        if not labels[key].startswith(name):
            continue
        first = unit_field(data, text_end + 4, end)
        second = unit_field(data, first[2], end) if first else None
        if not second or second[2] + 2 > end:
            continue
        unit_key, unit, after_units = second
        kind, flag = data[after_units:after_units + 2]
        if (kind, flag) not in {(1, 0), (2, 0), (2, 1), (2, 2)}:
            continue
        if kind == 1 and (unit or unit_key):
            continue
        if unit and (not unit_key or not labels.get(unit_key, "").startswith(unit)):
            continue
        yield local, (key, name, unit_key, unit, "enum" if kind == 1 else "numeric"), pos


def read_project(project, profiles, recorded):
    families = defaultdict(set)
    for row in profiles:
        families[int(row["family"])].update(map(int, row["local_channel_ids"].split()))
    recordings = {(int(row["family"]), int(row["saved_channel"])): row for row in recorded}
    paths = sorted(project.glob("ECU/*/DTC/*.FPDF"))
    if not paths:
        raise ValueError("no saved ECU diagnostic records")
    for path in paths:
        family = int(path.parent.parent.name)
        if family not in families:
            continue
        raw = path.read_bytes()
        cache = path.with_suffix(".SLTF")
        if not cache.exists():
            continue
        cache_bytes = cache.read_bytes()
        english = read_table(cache_bytes, b"\x02\x10\x24").get(1, [])
        labels = dict(english)
        if len(labels) != len(english):
            raise ValueError(f"{cache}: duplicate English text key")
        offsets = defaultdict(list)
        fields = {}
        for local, descriptor, offset in descriptors(raw, families[family], labels):
            if fields.setdefault(local, descriptor) != descriptor:
                raise ValueError(f"{path}: conflicting descriptors for local channel {local}")
            offsets[local].append(offset)
        raw_hash, cache_hash = sha256(raw).hexdigest(), sha256(cache_bytes).hexdigest()
        for local, (key, name, unit_key, unit, kind) in sorted(fields.items()):
            row = recordings.get((family, local))
            if row and (key, name, unit_key, unit, kind) != (
                int(row["name_id"]), row["display_name"], int(row["unit_id"]), row["unit"], row["value_type"]
            ):
                raise ValueError(f"{path}: recorded monitor descriptor differs for {local}")
            yield {
                "family": family, "local_channel": local, "english_name": name,
                "text_id": key, "saved_unit": unit, "unit_text_id": unit_key, "kind": kind,
                "matching_monitor_recording": row["recording"] if row else "",
                "fpdf": path.relative_to(project).as_posix(), "fpdf_sha256": raw_hash,
                "sltf": cache.relative_to(project).as_posix(), "sltf_sha256": cache_hash,
                "fpdf_byte_offsets": " ".join(map(str, offsets[local])),
            }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path)
    parser.add_argument("profiles_csv", type=Path)
    parser.add_argument("recorded_channels_csv", type=Path)
    args = parser.parse_args()
    try:
        with (args.profiles_csv.open(encoding="utf-8", newline="") as profiles,
              args.recorded_channels_csv.open(encoding="utf-8", newline="") as records):
            rows = list(read_project(args.project, csv.DictReader(profiles), csv.DictReader(records)))
    except (ValueError, OSError, KeyError, struct.error) as exc:
        parser.exit(1, f"{exc}\n")
    if not rows:
        parser.exit(1, "no corroborated channel descriptors\n")
    writer = csv.DictWriter(sys.stdout, rows[0].keys(), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
