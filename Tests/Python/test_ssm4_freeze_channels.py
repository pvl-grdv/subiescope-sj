"""Offline signature and corroboration boundaries for saved freeze-frame descriptors."""
import struct
import tempfile
import unittest
from pathlib import Path

from tools.read_ssm4_freeze_channels import descriptors, read_project


def section(data):
    return struct.pack("<I", len(data)) + data


def word(key, value):
    return struct.pack("<I", key) + section(value)


def descriptor(local=315, kind=2, unit=b"V", name=b"Power supply"):
    return (
        struct.pack("<H", local) + word(80, name) + bytes(4) +
        word(0, b"") + word(90 if unit else 0, unit) + bytes([kind, 0])
    )


def container(body):
    return section(b"\x0b\x10\x03") + body + bytes(80)


LABELS = {80: "Power supply from stale buffer", 90: "Voltage"}


class FreezeChannelTest(unittest.TestCase):
    def test_independent_name_unit_membership_and_kind(self):
        numeric = descriptor()
        enum = descriptor(4, 1, b"")
        unrelated_entry = descriptor(9, 0, b"")
        data = container(numeric + enum + unrelated_entry)
        self.assertEqual(list(descriptors(data, {315, 4, 9}, LABELS)), [
            (315, (80, "Power supply", 90, "V", "numeric"), 7),
            (4, (80, "Power supply", 0, "", "enum"), 7 + len(numeric)),
        ])
        self.assertEqual(list(descriptors(data, {315}, {80: "Power supply"})), [])
        self.assertEqual(list(descriptors(data, {315}, {80: "Other", 90: "V"})), [])
        self.assertEqual(list(descriptors(data, {316}, LABELS)), [])

    def test_incomplete_fields_and_bad_container(self):
        self.assertEqual(list(descriptors(container(descriptor()[:-1]), {315}, LABELS)), [])
        for invalid in (b"", section(b"bad") + bytes(80), b"\xff" * 4 + container(b"")[4:],
                        container(b"")[:-1] + b"\x01"):
            with self.subTest(invalid=invalid[:7]):
                with self.assertRaises(ValueError):
                    list(descriptors(invalid, {315}, LABELS))

    def test_recorded_crosscheck_and_offsets(self):
        with tempfile.TemporaryDirectory() as temp:
            project = Path(temp)
            folder = project / "ECU/200/DTC"
            folder.mkdir(parents=True)
            raw = descriptor()
            (folder / "001.FPDF").write_bytes(container(raw + raw))
            body = struct.pack("<III", 1, 1, 2) + word(80, b"Power supply X") + word(90, b"V")
            (folder / "001.SLTF").write_bytes(section(b"\x02\x10\x24") + section(body) + bytes(80))
            profile = [{"family": "200", "local_channel_ids": "315"}]
            record = {"family": "200", "saved_channel": "315", "display_name": "Power supply",
                      "name_id": "80", "unit": "V", "unit_id": "90",
                      "value_type": "numeric", "recording": "001"}
            row, = read_project(project, profile, [record])
            self.assertEqual(row["matching_monitor_recording"], "001")
            self.assertEqual(row["fpdf_byte_offsets"], f"7 {7 + len(raw)}")
            with self.assertRaisesRegex(ValueError, "recorded monitor descriptor differs"):
                list(read_project(project, profile, [dict(record, unit="A")]))


if __name__ == "__main__":
    unittest.main()
