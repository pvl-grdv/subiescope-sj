"""Look up localized SSM4 28.6 display text in a regional U_*.ddb file."""

import argparse
from pathlib import Path
import struct


def unpack_block(data, expected):
    """Expand the literal/reference stream. References can overlap their output."""
    output = bytearray()
    pos = 0
    while pos < len(data):
        flags = data[pos]
        pos += 1
        for bit in range(8):
            if pos == len(data):
                break
            if flags & (1 << bit):
                output.append(data[pos])
                pos += 1
            else:
                if pos + 2 > len(data):
                    raise ValueError("truncated dictionary reference")
                low, packed = data[pos:pos + 2]
                pos += 2
                window_index = low | ((packed & 0xF0) << 4)
                distance = ((0xFEE + len(output) - window_index - 1) % 4096) + 1
                if distance > len(output):
                    raise ValueError("reference precedes dictionary output")
                for _ in range(3 + (packed & 0x0F)):
                    output.append(output[-distance])
            if len(output) > expected:
                raise ValueError("dictionary block exceeds its declared size")
    if len(output) != expected:
        raise ValueError("dictionary block size mismatch")
    return output


def read_dictionary(data):
    if len(data) < 52 or data[10:28] != b"DiagTool DataCtrl\0":
        raise ValueError("unsupported dictionary header")
    first, second = struct.unpack_from("<II", data, 36)
    if first != 52 or not first < second < len(data):
        raise ValueError("invalid dictionary block offsets")
    blocks = []
    counts = []
    for number, (start, end) in enumerate(((first, second), (second, len(data)))):
        if start + 15 >= end:
            raise ValueError("truncated dictionary block")
        tag, count, size, expanded = struct.unpack_from("<HIII", data, start)
        if tag != 0x100 + number or data[start + 14] != 0xFF or start + 10 + size != end:
            raise ValueError("unsupported dictionary block layout")
        blocks.append(unpack_block(memoryview(data)[start + 15:end], expanded))
        counts.append(count)
    text, names = blocks
    count = counts[0]
    if counts[1] != count or len(names) != 164 * count or len(text) < 6 * count:
        raise ValueError("invalid string directory dimensions")
    strings = memoryview(text)[6 * count:]
    cursor = 0
    result = {}
    for i in range(count):
        offset, size = struct.unpack_from("<IH", text, i * 6)
        name_data, ordinal = struct.unpack_from("<160sI", names, i * 164)
        name = name_data.decode("utf-16-le").partition("\0")[0]
        if ordinal != i + 1 or not name or name in result or offset != cursor:
            raise ValueError("invalid string directory entry")
        cursor += size
        if cursor > len(strings):
            raise ValueError("string outside dictionary")
        value = bytes(strings[offset:cursor]).decode("utf-16-le")
        if value and not value.endswith("\0"):
            raise ValueError("unterminated string")
        result[name] = value[:-1]
    if cursor != len(strings):
        raise ValueError("unconsumed string data")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dictionary", type=Path)
    parser.add_argument("string_id", help="display identifier, such as IDS_AB_001_001_TEXT")
    args = parser.parse_args()
    try:
        dictionary = read_dictionary(args.dictionary.read_bytes())
        print(dictionary[args.string_id])
    except (OSError, ValueError, KeyError) as exc:
        parser.exit(1, f"{args.dictionary}: {exc}\n")


if __name__ == "__main__":
    main()
