"""Export a checked SSM4 28.6.0 Data Monitor recording to CSV, entirely offline."""
import argparse
import csv
import math
import os
import struct
import sys
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from zipfile import BadZipFile, ZipFile


def require(condition, message):
    if not condition:
        raise ValueError(message)


def u32(data, offset):
    return struct.unpack_from("<I", data, offset)[0]


def string(data, offset):
    size = u32(data, offset)
    end = offset + 4 + size
    require(end <= len(data), "text crosses section boundary")
    return data[offset + 4:end].decode("cp1252"), end


@dataclass
class Channel:
    number: int
    name: str
    unit: str
    choices: dict
    width: int
    signed: bool
    multiplier: int
    divisor: int
    bias: int
    decimals: int
    name_id: int = 0
    unit_id: int = 0

    def value(self, raw):
        require(raw < 1 << self.width, f"sample exceeds width for {self.name}")
        if self.choices:
            require(raw in self.choices, f"unknown state for {self.name}: {raw}")
            return self.choices[raw]
        if self.signed and raw & (1 << (self.width - 1)):
            raw -= 1 << self.width
        return (raw * self.multiplier / self.divisor + self.bias) / 10**self.decimals


def channel_definitions(section, numbers):
    require(u32(section, 0) == len(section) - 4 and u32(section, 4) == len(numbers),
            "definition section size or channel count mismatch")
    channels = []
    cursor = 8
    for number in numbers:
        require(struct.unpack_from("<H", section, cursor)[0] == number, "channel order mismatch")
        name_id = u32(section, cursor + 2)
        name, cursor = string(section, cursor + 6)
        require(u32(section, cursor) == 0, "unsupported secondary name")
        unit_id = u32(section, cursor + 4)
        unit, cursor = string(section, cursor + 8)
        require(u32(section, cursor) == 0, "unsupported secondary unit")
        meta = cursor + 4
        kind, decimals = struct.unpack_from("<BB", section, meta)
        mul, div, bias = struct.unpack_from("<iii", section, meta + 2)
        signed, width = struct.unpack_from("<BH", section, meta + 16)
        require(kind in (1, 2) and 1 <= width <= 32 and signed in (0, 1)
                and decimals <= 9 and div > 0, "unsupported channel descriptor")
        choices = {}
        if kind == 1:
            cursor = meta + 55 + u32(section, meta + 23)
            count = u32(section, cursor)
            require(0 < count <= (len(section) - cursor) // 12, "invalid state table size")
            cursor += 4
            for _ in range(count):
                label, cursor = string(section, cursor + 4)
                key = u32(section, cursor)
                require(key not in choices, "duplicate state key")
                choices[key] = label
                cursor += 4
            require(u32(section, cursor) == 0, "unknown state table trailer")
            cursor += 4
        else:
            cursor = meta + 63
        channels.append(Channel(number, name, unit, choices, width, bool(signed), mul, div, bias,
                                decimals, name_id, unit_id))
    require(cursor == len(section), "unrecognized definition bytes")
    return channels


def decode(ssif, sdti, sdci):
    for data, tag in [(ssif, b"\x0e\x10\x55"), (sdti, b"\x00\x10\x00"), (sdci, b"\x00\x10\x5d")]:
        require(u32(data, 0) == 63 and data[4:7] == tag, "unsupported SSM4 file header")
    require(u32(sdci, 67) == 24, "unsupported SDCI section")
    version, family, width, count, first, last = struct.unpack_from("<6I", sdci, 71)
    require(version == 1 and width and count, "invalid capture dimensions")
    require(u32(sdti, 67) == 4 + count * 4 and u32(sdti, 71) == count
            and 75 + count * 4 <= len(sdti), "timestamp section mismatch")
    timestamps = struct.unpack_from(f"<{count}I", sdti, 75)
    require(first == timestamps[0] and last == timestamps[-1], "capture endpoints mismatch")
    defs, lists, ids, samples = (u32(ssif, i) for i in (75, 79, 83, 87))
    require(lists == 1 and 0 < defs < ids < samples < len(ssif), "unsupported list directory")
    require(ids + 4 + 2 * width == samples and u32(ssif, ids) == width, "invalid channel table")
    numbers = struct.unpack_from(f"<{width}H", ssif, ids + 4)
    require(len(set(numbers)) == width, "duplicate channel identifier")
    channels = channel_definitions(ssif[defs:ids-4], numbers)
    index_count = u32(ssif, 91)
    require(95 + 8 * index_count + 8 == u32(ssif, 71) <= defs, "unexpected seek directory")
    stats, end_stats = struct.unpack_from("<II", ssif, 95 + index_count * 8)
    stride = 4 + 8 * width
    start = samples + 4
    require(u32(ssif, samples) == count and start + stride * count == stats
            and stats + 24 * width == end_stats <= len(ssif), "sample or summary size mismatch")
    for entry in range(index_count):
        tick, pos = struct.unpack_from("<II", ssif, 95 + 8 * entry)
        require(start <= pos < stats and (pos - start) % stride == 0
                and u32(ssif, pos) == tick, "invalid seek entry")
    rows = []
    sums = [0.0] * width
    minima = [math.inf] * width
    maxima = [-math.inf] * width
    previous = first
    for i, timestamp in enumerate(timestamps):
        pos = start + i * stride
        require(u32(ssif, pos) == timestamp and timestamp >= previous, "sample timestamp mismatch")
        previous = timestamp
        values = []
        for j, channel in enumerate(channels):
            status, raw = struct.unpack_from("<II", ssif, pos + 4 + 8 * j)
            require(status == 0, "unrecognized sample status")
            value = channel.value(raw)
            values.append((raw, value))
            if not channel.choices:
                sums[j] += value
                minima[j] = min(minima[j], value)
                maxima[j] = max(maxima[j], value)
        rows.append((timestamp - first, values))
    for j, channel in enumerate(channels):
        if channel.choices:
            continue
        saved = struct.unpack_from("<3d", ssif, stats + 24 * j)
        computed = maxima[j], minima[j], sums[j] / count
        require(all(math.isclose(x, y, rel_tol=1e-9, abs_tol=1e-9) for x, y in zip(saved, computed)),
                f"SSM4 summary mismatch for {channel.name}")
    return family, channels, rows


def load_recording(source, ecu, recording):
    suffixes = (".SSIF", ".SDTI", ".SDCI")
    if source.suffix.upper() == ".SSIF":
        require(not recording or source.stem == recording, "recording name mismatch")
        return [source.with_suffix(suffix).read_bytes() for suffix in suffixes]
    require(ecu is not None, "specify --ecu when reading a ZIP")
    with ZipFile(source) as archive:
        paths = [PurePosixPath(n) for n in archive.namelist()]
        matches = [p for p in paths if p.suffix == ".SSIF" and
                   p.parts[-4:-1] == ("ECU", str(ecu), "DataMonitor")
                   and (not recording or p.stem == recording)]
        require(len(matches) == 1, f"expected one recording, found {len(matches)}; select with --recording")
        blobs = []
        for suffix in suffixes:
            member = matches[0].with_suffix(suffix)
            require(paths.count(member) == 1, f"missing or ambiguous {suffix} member")
            blobs.append(archive.read(str(member)))
        return blobs


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="saved .SSIF with siblings, or a public-documents ZIP")
    parser.add_argument("--ecu", type=int, help="saved ECU family (required for ZIP input)")
    parser.add_argument("--recording", help="timestamp filename stem if the ZIP contains several sessions")
    parser.add_argument("--raw", action="store_true", help="output original unsigned sample words")
    args = parser.parse_args()
    family, channels, rows = decode(*load_recording(args.source, args.ecu, args.recording))
    require(args.ecu is None or args.ecu == family, "capture ECU family mismatch")
    out = csv.writer(sys.stdout, lineterminator="\n")
    headers = [c.name + (f" [{c.unit}]" if c.unit and not args.raw else "") for c in channels]
    out.writerow(["elapsed_ms"] + headers)
    for elapsed, samples in rows:
        values = [raw if args.raw else (format(v, ".12g") if isinstance(v, float) else v)
                  for raw, v in samples]
        out.writerow([elapsed] + values)


if __name__ == "__main__":
    try:
        main()
    except BrokenPipeError:
        with open(os.devnull, "w") as sink:
            os.dup2(sink.fileno(), sys.stdout.fileno())
    except (ValueError, IndexError, struct.error, OSError, BadZipFile) as exc:
        sys.exit(f"Cannot decode recording: {exc}")
