# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline tests for the external Forester reference inventory."""
import hashlib
from pathlib import Path
from subprocess import run
import sys
from tempfile import TemporaryDirectory
import unittest
import warnings
from zipfile import ZipFile

from tools import analyze_forester_capture as capture


class ForesterCaptureTest(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.archive = self.directory / "capture.zip"
        self.dbc = self.directory / "reference.dbc"
        self.dbc.write_text("BO_ 328 Transmission: 8 XXX\n SG_ Gear : 0|4@1+ (1,0) [0|15] \"\" XXX\n"
                            "BO_ 1 Empty: 2 XXX\nBO_ 2 Absent: 8 XXX\n")

    def write_logs(self, members):
        with ZipFile(self.archive, "w") as archive:
            for name, data in members:
                archive.writestr(name, data)

    def test_exact_times_malformed_and_file_boundaries(self):
        first = (b"(17000000000.000001) can0 148#0B00000000006600\n"
                 b"(17000000000.000003) can0 148#0B00000000001100\n")
        self.write_logs([("a.log", first), ("__MACOSX/._noise.log", "junk"),
                         ("._junk.log", "junk"), ("b.log",
                          b"(18000000000.1) can0 148#0C\n(bad)\xff\n"
                          b"(18000000001.000002) can0 148#ABC\n"
                          b"(18000000002.000002) can0 148##0123\n"
                          b"(18000000003.000002) can0 800#00\n"
                          b"(18000000004.000002) can0 148#001122334455667788\n"
                          b"(18000000005.000002) can0 148#0C\n")])
        report = capture.analyze_archive(self.archive, self.dbc)
        a, b = report["files"]["a.log"], report["files"]["b.log"]
        self.assertEqual(set(report["files"]), {"a.log", "b.log"})
        self.assertEqual(a["first_us"], 17000000000000001)
        self.assertEqual(a["sha256"], hashlib.sha256(first).hexdigest())
        self.assertEqual(a["ids"]["148"]["median_period_us"], 2)
        self.assertIsNone(b["ids"]["148"]["median_period_us"])
        self.assertEqual(b["invalid_lines"], 5)
        self.assertEqual(report["total_frames"], 4)
        self.assertEqual(a["id_148_bytes"]["byte_6"], {"11": 1, "66": 1})
        self.assertEqual(b["id_148_bytes"], {"byte_0": {"0C": 2}, "byte_6": {}})

    def test_interleaved_interfaces_and_singletons_do_not_add_intervals(self):
        self.write_logs([("a.log", "(1.000000) can0 001#00\n(1.000010) can1 001#00\n"
                          "(1.000030) can0 001#00\n"), ("b.log", "(2.000000) can0 001#00\n")])
        files = capture.analyze_archive(self.archive, self.dbc)["files"]
        self.assertEqual(files["a.log"]["interfaces"], {"can0": 2, "can1": 1})
        self.assertEqual(files["a.log"]["ids"]["001"]["median_period_us"], 30)
        self.assertEqual(files["b.log"]["ids"]["001"]["intervals"], 0)

    def test_timestamp_reversals_and_equal_timestamps(self):
        self.write_logs([("t.log", "".join(f"(1.{t}) can0 001#20\n"
                         for t in ["100001", "100001", "100000", "100004"]))])
        entry = capture.analyze_archive(self.archive, self.dbc)["files"]["t.log"]
        self.assertEqual((entry["timestamp_reversals"], entry["equal_timestamps"]), (1, 1))
        self.assertEqual(entry["ids"]["001"]["median_period_us"], 2)

    def test_dbc_distinguishes_missing_unknown_empty_and_short(self):
        self.write_logs([("a.log", "(1.0) can0 001#0102\n(1.1) can0 148#0B\n(1.2) can0 0AB#\n")])
        report = capture.analyze_archive(self.archive, self.dbc)
        ids = report["ids"]
        self.assertEqual(ids["148"]["dlc_counts"], {"1": 1})
        self.assertEqual(ids["148"]["dbc_status"], "length mismatch")
        self.assertEqual(ids["001"]["dbc"]["signals"], 0)
        self.assertEqual(ids["001"]["dbc_status"], "empty definition")
        self.assertEqual(ids["0AB"]["dbc_status"], "unknown")
        self.assertEqual(report["absent_dbc_ids"]["002"]["name"], "Absent")
        self.assertEqual(report["dbc_coverage_counts"],
                         {"empty definition": 1, "length mismatch": 1, "unknown": 1})
        self.assertIn("0x0AB", capture.inventory_markdown(report))

    def test_duplicate_log_member_raises(self):
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", UserWarning)
            self.write_logs([("a.log", ""), ("a.log", "")])
        with self.assertRaisesRegex(ValueError, "uplicate"):
            capture.analyze_archive(self.archive, self.dbc)

    def test_accessory_subset_extra_ids_are_timed_relative_to_file(self):
        log = "(1.0) can0 001#00\n"
        members = [(f"attack-free/accessory-{n}.log", log) for n in (1, 2, 3)]
        members.append(("attack-free/accessory-4.log", log + "(2.0) can0 005#00\n(2.1) can0 005#00\n"))
        self.write_logs(members)
        profile = capture.analyze_archive(self.archive, self.dbc)["accessory_4_comparison"]
        self.assertEqual(profile["common_ids"], ["001"])
        self.assertEqual(profile["extra_frames"], 2)
        self.assertEqual([profile["first_extra_offset_us"], profile["last_extra_offset_us"]], [1000000, 1100000])

    def test_check_detects_modified_output_without_overwriting(self):
        self.write_logs([("a.log", "(1.0) can0 001#0011\n")])
        out = self.directory / "inventory.json"
        args = [sys.executable, capture.__file__, "--archive", str(self.archive), "--dbc", str(self.dbc),
                "--json", str(out), "--markdown", str(self.directory / "inventory.md")]
        self.assertEqual(run(args, capture_output=True).returncode, 0)
        self.assertEqual(run(args + ["--check"], capture_output=True).returncode, 0)
        out.write_text("changed\n")
        self.assertNotEqual(run(args + ["--check"], capture_output=True).returncode, 0)
        self.assertEqual(out.read_text(), "changed\n")
