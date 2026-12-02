import hashlib
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

from tools.read_ssm4_saved_modes import inspect_project, read_ecu_functions


def saved_record(family, functions):
    header = b"\x06\x10\x02" + bytes(83)
    identity = bytes(6) + struct.pack("<I", 3) + b"ALL"
    identity += struct.pack("<IHII", family, 7, 90001, 6) + b"Engine"
    records = bytearray()
    for function, details in functions:
        records.extend(struct.pack("<HI", function, len(details)))
        records.extend(struct.pack(f"<{len(details)}H", *details))
    measure = 3 * (len(functions) + sum(len(details) for _, details in functions))
    return (struct.pack("<I", len(header)) + header + struct.pack("<I", len(identity))
            + identity + struct.pack("<II", measure, len(functions)) + records + bytes(96))


def write_record(project, family, data):
    ecu = project / "ECU" / str(family)
    ecu.mkdir(parents=True)
    (ecu / "1.FPSI").write_bytes(data)
    return ecu


class SavedModesTests(unittest.TestCase):
    def test_read_functions_and_preserve_empty_entries(self):
        data = saved_record(12002, [(1, [511, 3]), (2, []), (908, [])])
        self.assertEqual(read_ecu_functions(data), (12002, {1: (511, 3), 2: (), 908: ()}))
        self.assertEqual(read_ecu_functions(saved_record(12, [])), (12, {}))

    def test_invalid_counts_extents_trailer_and_repeated_function(self):
        data = saved_record(12002, [(1, [511, 3])])
        start = len(data) - 96 - 18  # directory prefix, one record header, two IDs
        cases = [data[:-1], data[:-1] + b"X", saved_record(12, [(1, []), (1, [])])]
        for offset in (0, 90, 117, start, start + 4, start + 10):
            corrupt = bytearray(data)
            struct.pack_into("<I", corrupt, offset, 0xffffffff)
            cases.append(corrupt)
        for idx, corrupt in enumerate(cases):
            with self.subTest(case=idx), self.assertRaises(ValueError):
                read_ecu_functions(corrupt)

    def test_numeric_order_per_project_and_read_only_fields(self):
        with tempfile.TemporaryDirectory() as temp:
            project = Path(temp) / "001"
            data = saved_record(12002, [(1, [511, 500, 1]), (2, []), (10, []), (909, [])])
            folder = write_record(project, 12002, data)
            (folder / "DataMonitor").mkdir()
            (folder / "DataMonitor/123.SSIF").touch()
            write_record(project, 22, saved_record(22, []))
            rows = list(inspect_project(project))
            self.assertEqual([r["family"] for r in rows], [22, 12002])
            self.assertEqual(rows[1], {
                "project": "001", "family": 12002, "function_count": 4,
                "dtc_freeze_listed": 1, "read_dtc_freeze_detail_ids": "1 511",
                "data_monitor_listed": 1, "data_monitor_detail_ids": "",
                "multi_data_monitor_listed": 1, "communication_monitor_listed": 0,
                "onboard_monitor_listed": 0, "obd_vehicle_info_listed": 1, "recordings": 1,
                "fpsi": "ECU/12002/1.FPSI", "fpsi_sha256": hashlib.sha256(data).hexdigest(),
            })

    def test_reject_mismatched_family_and_each_empty_project(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            wrong = root / "wrong"
            write_record(wrong, 12002, saved_record(12052, []))
            with self.assertRaisesRegex(ValueError, "inconsistent saved ECU family"):
                list(inspect_project(wrong))
            good = root / "valid"
            write_record(good, 12002, saved_record(12002, []))
            empty = root / "empty"
            empty.mkdir()
            script = Path(__file__).resolve().parents[2] / "tools/read_ssm4_saved_modes.py"
            result = subprocess.run([sys.executable, script, good, empty], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, b"")
            self.assertIn(b"no saved ECU records", result.stderr)


if __name__ == "__main__":
    unittest.main()
