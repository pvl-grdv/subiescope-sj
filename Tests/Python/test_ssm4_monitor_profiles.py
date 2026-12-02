"""Regression tests for the SSM4 28.6 saved monitor settings reader."""
import hashlib
from pathlib import Path
import struct
import tempfile
import unittest

from tools.read_ssm4_monitor_profiles import display_members, profile_members, read_profiles


def section(payload):
    return struct.pack("<I", len(payload)) + payload


def profile(families, members):
    header = section(bytes.fromhex("05 10 19") + bytes(69))
    directory = bytes(12) + struct.pack("<I", len(families))
    directory += b"".join(struct.pack("<I", family) for family in families)
    rows = bytes(5) + struct.pack("<I", len(members))
    rows += b"".join(struct.pack("<IH", *member) for member in members)
    return header + section(directory) + section(rows) + section(bytes(16)) + bytes(80)


def display(channels):
    header = section(bytes.fromhex("0b 10 12") + bytes(60))
    rows = bytes(60) + struct.pack("<I", len(channels))
    rows += b"".join(struct.pack("<H", channel) + bytes(62) for channel in channels)
    return header + section(rows) + section(bytes(4)) * 2 + section(bytes(21)) + bytes(80)


class MonitorProfilesTest(unittest.TestCase):
    def test_order_and_hashes_across_two_families(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            source = profile([20, 10], [(20, 5), (10, 5), (20, 1)])
            (directory / "sample.FDSF").write_bytes(source)
            for family, channels in [(20, [5, 1]), (10, [5])]:
                (directory / f"sample_{family}.FPDS").write_bytes(display(channels))
            first, second = list(read_profiles(directory))
            self.assertEqual((first["family"], first["local_channel_ids"]), (20, "5 1"))
            self.assertEqual((second["family"], second["local_channel_ids"]), (10, "5"))
            self.assertEqual(first["families_in_profile"], 2)
            self.assertEqual(first["channel_count"], 2)
            self.assertEqual(first["fdsf_sha256"], hashlib.sha256(source).hexdigest())
            self.assertEqual(first["fpds_sha256"], hashlib.sha256(display([5, 1])).hexdigest())

    def test_invalid_membership(self):
        for families, members in [
            ([10, 10], [(10, 7)]),
            ([10], [(10, 7), (10, 7)]),
            ([10, 20], [(10, 7)]),
            ([10], [(20, 7)]),
        ]:
            with self.subTest(families=families, members=members), self.assertRaises(ValueError):
                profile_members(profile(families, members))

    def test_truncated_and_oversized_extents(self):
        for raw, reader, count_offset in [
            (profile([10], [(10, 5)]), profile_members, 76 + 16),
            (display([5]), display_members, 67 + 64),
        ]:
            for cut in (2, len(raw) // 2, len(raw) - 1):
                with self.subTest(reader=reader, cut=cut), self.assertRaises(ValueError):
                    reader(raw[:cut])
            damaged = bytearray(raw)
            struct.pack_into("<I", damaged, count_offset, 0xffffffff)
            with self.assertRaises(ValueError):
                reader(damaged)

    def test_missing_disagreeing_and_orphan_display(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            (directory / "sample.FDSF").write_bytes(profile([10], [(10, 1), (10, 2)]))
            with self.assertRaisesRegex(ValueError, "sample_10.FPDS"):
                list(read_profiles(directory))
            path = directory / "sample_10.FPDS"
            path.write_bytes(display([2, 1]))
            with self.assertRaisesRegex(ValueError, "disagree"):
                list(read_profiles(directory))
            path.write_bytes(display([1, 2]))
            (directory / "extra.FPDS").write_bytes(display([3]))
            with self.assertRaisesRegex(ValueError, "extra.FPDS"):
                list(read_profiles(directory))
