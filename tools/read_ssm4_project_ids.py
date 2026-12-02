"""Read ECU names and SSMIDs from an English SSM4 28.6 saved project."""

import argparse
import csv
from hashlib import sha256
from pathlib import Path
import struct
import sys


def read_table(data, tag):
    if len(data) < 92 or data[4:7] != tag:
        raise ValueError("unsupported saved table")
    header_end = 4 + struct.unpack_from("<I", data)[0]
    if header_end + 8 > len(data):
        raise ValueError("incomplete table header")
    size, sections = struct.unpack_from("<II", data, header_end)
    end = header_end + 4 + size
    pos = header_end + 8
    if end + 80 != len(data) or any(data[end:]):
        raise ValueError("invalid saved table extent")

    def pair():
        nonlocal pos
        if pos + 8 > end:
            raise ValueError("truncated table record")
        result = struct.unpack_from("<II", data, pos)
        pos += 8
        return result

    result = {}
    for _ in range(sections):
        slot, count = pair()
        if slot in result:
            raise ValueError("duplicate table section")
        values = []
        for _ in range(count):
            key, length = pair()
            if pos + length > end:
                raise ValueError("truncated table string")
            values.append((key, data[pos:pos + length].decode("cp1252")))
            pos += length
        result[slot] = values
    if pos != end:
        raise ValueError("inconsistent saved table size")
    return result


def project_ids(project):
    files = sorted(project.glob("ECU/*/*.FPSI"), key=lambda p: int(p.parent.name))
    if not files:
        raise ValueError("no saved ECU records")
    for path in files:
        data = path.read_bytes()
        if len(data) < 121 or data[4:7] != b"\x06\x10\x02" or data[100:107] != b"\x03\0\0\0ALL":
            raise ValueError(f"{path}: unsupported ECU record")
        family, selector, text_id, size = struct.unpack_from("<IHII", data, 107)
        if family != int(path.parent.name) or 121 + size > len(data):
            raise ValueError(f"{path}: inconsistent ECU record")
        name = data[121:121 + size].decode("cp1252")
        strings = read_table(path.with_suffix(".SLTF").read_bytes(), b"\x02\x10\x24")
        if (text_id, name) not in strings.get(1, []):
            raise ValueError(f"{path}: English system label mismatch")
        detail = path.with_suffix(".SMLF")
        ssmid = ""
        state = "missing_table"
        if detail.is_file():
            records = read_table(detail.read_bytes(), b"\x02\x10\x2a").get(6, [])
            if records:
                ssmid = records[0][1]
            state = "stored" if ssmid else "empty"
        yield {
            "family": family, "system": name, "selector": selector, "name_id": text_id,
            "ssmid": ssmid, "ssmid_state": state, "fpsi": path.relative_to(project).as_posix(),
            "fpsi_sha256": sha256(data).hexdigest(),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path)
    args = parser.parse_args()
    try:
        rows = list(project_ids(args.project))
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{exc}\n")
    writer = csv.DictWriter(sys.stdout, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
