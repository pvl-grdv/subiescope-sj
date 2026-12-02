import struct
import unittest

from tools.read_ssm4_dictionary import read_dictionary, unpack_block
from tools.read_ssm4_pid_group import Entry, read_group
from tools.read_ssm4_project_ids import read_table


def literal_block(tag, raw):
    encoded = b"".join(b"\xff" + raw[i:i + 8] for i in range(0, len(raw), 8))
    return struct.pack("<HIIIB", tag, 2, len(encoded) + 5, len(raw), 255) + encoded


class ResourceTests(unittest.TestCase):
    def test_saved_property_table_preserves_section_and_string_ids(self):
        tag = bytes.fromhex("02 10 2a")
        header = struct.pack("<I", 4) + tag + b"\0"
        record = struct.pack("<II", 0, 6) + b"123ABC"
        directory = struct.pack("<III", 1, 6, 1) + record
        data = header + struct.pack("<I", len(directory)) + directory + bytes(80)
        self.assertEqual(read_table(data, tag), {6: [(0, "123ABC")]})
        with self.assertRaises(ValueError):
            read_table(data[:-1], tag)

    def test_dictionary_supports_an_empty_localized_entry(self):
        text = struct.pack("<IHIH", 0, 4, 4, 0) + "я\0".encode("utf-16-le")
        names = b"".join(struct.pack("<160sI", name.encode("utf-16-le"), ordinal)
                         for ordinal, name in enumerate(("FIRST", "EMPTY"), 1))
        first = literal_block(256, text)
        header = bytearray(52)
        header[10:28] = b"DiagTool DataCtrl\0"
        struct.pack_into("<II", header, 36, 52, 52 + len(first))
        data = header + first + literal_block(257, names)
        self.assertEqual(read_dictionary(data), {"FIRST": "я", "EMPTY": ""})
        with self.assertRaises(ValueError):
            read_dictionary(data[:-1])

    def test_dictionary_overlapping_reference(self):
        self.assertEqual(unpack_block(bytes.fromhex("01 41 ee f0"), 4), b"AAAA")
        with self.assertRaises(ValueError):
            unpack_block(bytes.fromhex("00 ee f0"), 3)

    def test_group_with_entry_after_an_empty_section(self):
        fields = b""
        for value in ("Voltage", "$1234", ""):
            encoded = value.encode("utf-16-le")
            fields += struct.pack("<H", len(encoded)) + encoded
        entry = fields + struct.pack("<II", 57, 2)
        sections = struct.pack("<HH", 0, 1) + entry + bytes(7 * 2)
        body = bytes(2) + sections + b"\x04" + bytes(9)
        data = struct.pack("<IHI", 10 + len(body) - 6, 2, 0) + body
        self.assertEqual(read_group(data), [Entry(2, 57, 2, "Voltage", "$1234", "")])
        damaged = bytearray(data)
        struct.pack_into("<H", damaged, 16, 65534)
        with self.assertRaises(ValueError):
            read_group(damaged)

    def test_custom_group_uses_two_lengths_and_empty_text_fields(self):
        header = bytearray(64)
        data = header + struct.pack("<H", 1) + bytes(6) + struct.pack("<II", 320, 0) + bytes(16)
        data += b"\x04" + bytes(9)
        struct.pack_into("<IHI", data, 0, len(data) - 4, 2, 52)
        struct.pack_into("<I", data, 40, len(data))
        self.assertEqual(read_group(data), [Entry(1, 320, 0, "", "", "")])
        data[40] ^= 1
        with self.assertRaises(ValueError):
            read_group(data)
