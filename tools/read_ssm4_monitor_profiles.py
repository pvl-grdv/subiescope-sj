"""Cross-check local channel selections in paired SSM4 28.6 FDSF and FPDS files."""
import argparse
import csv
from hashlib import sha256
from pathlib import Path
import struct
import sys


def u32(data, position):
    if position + 4 > len(data):
        raise ValueError("truncated setting file")
    return struct.unpack_from("<I", data, position)[0]


def header_end(data, signature):
    size = u32(data, 0)
    if size < len(signature) or data[4:7] != signature or size + 4 > len(data):
        raise ValueError("unsupported or truncated setting header")
    return size + 4


def check_trailer(data, position, section_sizes):
    # The supported 28.6 samples end in these sized sections and an opaque 80-byte tail.
    for size in section_sizes:
        if u32(data, position) != size:
            raise ValueError("invalid setting trailer section")
        position += size + 4
    if len(data) != position + 80:
        raise ValueError("invalid setting trailer length")


def profile_members(data):
    start = header_end(data, b"\x05\x10\x19")
    size = u32(data, start)
    family_count = u32(data, start + 16)
    end = start + 4 + size
    if not family_count or size != 16 + 4 * family_count or end > len(data):
        raise ValueError("invalid family list")
    families = [u32(data, pos) for pos in range(start + 20, end, 4)]
    if len(set(families)) != family_count:
        raise ValueError("duplicate family in profile")

    size = u32(data, end)
    count = u32(data, end + 9)
    rows_end = end + 4 + size
    if size != 9 + 6 * count or rows_end > len(data):
        raise ValueError("invalid channel selection size")
    members = list(struct.iter_unpack("<IH", data[end + 13:rows_end]))
    if len(set(members)) != count or set(families) != {family for family, _ in members}:
        raise ValueError("inconsistent family and channel lists")
    check_trailer(data, rows_end, (16,))
    return families, members


def display_members(data):
    start = header_end(data, b"\x0b\x10\x12")
    size = u32(data, start)
    count = u32(data, start + 64)
    end = start + 4 + size
    if size != 64 * (1 + count) or end > len(data):
        raise ValueError("invalid display channel list size")
    check_trailer(data, end, (4, 4, 21))
    return [struct.unpack_from("<H", data, pos)[0] for pos in range(start + 68, end, 64)]


def read_profiles(directory):
    displays = set(directory.rglob("*.FPDS"))
    profiles = sorted(directory.rglob("*.FDSF"))
    for path in profiles:
        raw = path.read_bytes()
        try:
            families, members = profile_members(raw)
        except ValueError as exc:
            raise ValueError(f"{path}: {exc}") from exc
        for family in families:
            display_path = path.with_name(f"{path.stem}_{family}.FPDS")
            if display_path not in displays:
                raise ValueError(f"{display_path}: missing companion display file")
            displays.remove(display_path)
            display = display_path.read_bytes()
            try:
                channel_ids = display_members(display)
            except ValueError as exc:
                raise ValueError(f"{display_path}: {exc}") from exc
            if [channel for member_family, channel in members if member_family == family] != channel_ids:
                raise ValueError(f"{display_path}: channel IDs disagree with {path.name}")
            yield {
                "profile": path.relative_to(directory).as_posix(),
                "family": family,
                "families_in_profile": len(families),
                "channel_count": len(channel_ids),
                "fdsf_sha256": sha256(raw).hexdigest(),
                "fpds_sha256": sha256(display).hexdigest(),
                "local_channel_ids": " ".join(str(channel) for channel in channel_ids),
            }
    if displays:
        raise ValueError(f"{min(displays)}: no matching profile")
    if not profiles:
        raise ValueError(f"{directory}: no monitor settings")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("region_directory", type=Path)
    args = parser.parse_args()
    try:
        rows = list(read_profiles(args.region_directory))
    except (ValueError, OSError) as exc:
        parser.exit(1, f"{exc}\n")
    writer = csv.DictWriter(sys.stdout, rows[0].keys(), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
