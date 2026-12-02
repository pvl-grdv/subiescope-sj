"""Read SSM4 28.6 version-2 FACL/FCLT list entries from an offline file."""

import argparse
import csv
from pathlib import Path
import struct
import sys
from typing import NamedTuple


class Entry(NamedTuple):
    section: int
    channel: int
    attribute: int
    name: str
    label: str
    extra: str


def read_group(data):
    footer = bytes.fromhex("04 00 00 00 00 00 00 00 00 00")
    if len(data) < 22 or not data.endswith(footer):
        raise ValueError("missing group header or footer")
    declared, version, header_size = struct.unpack_from("<IHI", data)
    # The shipped groups and saved custom lists use different size conventions.
    sections = {6: 9, 8: 10, 16: 14}.get(len(data) - declared)
    if len(data) - declared == 4 and header_size == 52 and len(data) >= 64:
        if struct.unpack_from("<I", data, 40)[0] != len(data):
            raise ValueError("inconsistent custom group length")
        sections = 9
    if version != 2 or sections is None:
        raise ValueError("unsupported group layout")
    offset = 12 + header_size
    end = len(data) - len(footer)

    def take(size):
        nonlocal offset
        if offset + size > end:
            raise ValueError("group field crosses the end of the list area")
        start = offset
        offset += size
        return data[start:offset]

    def word():
        return int.from_bytes(take(2), "little")

    entries = []
    for section in range(1, sections + 1):
        for _ in range(word()):
            fields = [take(word()).decode("utf-16-le") for _ in range(3)]
            channel, attribute = struct.unpack("<II", take(8))
            entries.append(Entry(section, channel, attribute, *fields))
    if offset != end:
        raise ValueError("unconsumed group data")
    return entries


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("group", type=Path)
    args = parser.parse_args()
    try:
        entries = read_group(args.group.read_bytes())
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{args.group}: {exc}\n")
    writer = csv.writer(sys.stdout)
    writer.writerow(Entry._fields)
    writer.writerows(entries)


if __name__ == "__main__":
    main()
