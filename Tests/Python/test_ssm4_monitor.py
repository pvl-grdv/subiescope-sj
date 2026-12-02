"""Synthetic offline regression fixture for the saved SSM4 monitor reader."""
import struct
import unittest

from tools.decode_ssm4_monitor import decode


def put(data, pos, fmt, *numbers):
    struct.pack_into("<" + fmt, data, pos, *numbers)


def u32(value):
    return struct.pack("<I", value)


def text(value):
    return u32(len(value)) + value


def fixture():
    # One signed 8-bit numeric channel. Raw 255 and 2 convert to -0.5 and 1.0.
    meta = bytearray(63)
    put(meta, 0, "BBiii", 2, 1, 5, 1, 0)
    put(meta, 16, "BH", 1, 8)
    descriptor = struct.pack("<HI", 101, 1) + text(b"Test") + u32(0)
    descriptor += u32(2) + text(b"u") + u32(0) + meta
    defs = 116
    ids = defs + 8 + len(descriptor) + 4
    samples = ids + 6
    stats = samples + 4 + 2 * 12
    ssif = bytearray(stats + 24)
    sdti = bytearray(83)
    sdci = bytearray(95)
    for data, tag in [(ssif, 0x55100e), (sdti, 0x1000), (sdci, 0x5d1000)]:
        put(data, 0, "II", 63, tag)
    put(ssif, 71, "8I", 103, defs, 1, ids, samples, 0, stats, stats + 24)
    put(ssif, defs, "II", len(descriptor) + 4, 1)
    ssif[defs + 8:ids - 4] = descriptor
    put(ssif, ids, "IH", 1, 101)
    put(ssif, samples, "7I", 2, 1000, 0, 255, 1050, 0, 2)
    put(ssif, stats, "ddd", 1.0, -0.5, 0.25)
    put(sdti, 67, "4I", 12, 2, 1000, 1050)
    put(sdci, 67, "7I", 24, 1, 22, 1, 2, 1000, 1050)
    return ssif, sdti, sdci


class SavedMonitorTest(unittest.TestCase):
    def test_values_and_elapsed_time(self):
        family, channels, rows = decode(*fixture())
        self.assertEqual((family, channels[0].name), (22, "Test"))
        self.assertEqual((channels[0].name_id, channels[0].unit_id), (1, 2))
        self.assertEqual(rows, [(0, [(255, -0.5)]), (50, [(2, 1.0)])])

    def test_inconsistent_summaries_and_timestamps(self):
        ssif, sdti, sdci = fixture()
        put(ssif, len(ssif) - 8, "d", 0.0)
        with self.assertRaisesRegex(ValueError, "summary mismatch"):
            decode(ssif, sdti, sdci)
        ssif, sdti, sdci = fixture()
        put(sdti, 79, "I", 1051)
        put(sdci, 91, "I", 1051)
        with self.assertRaisesRegex(ValueError, "timestamp mismatch"):
            decode(ssif, sdti, sdci)
