# SPDX-License-Identifier: GPL-3.0-or-later
"""Synthetic offline boundaries; these tests do not validate a vehicle signal."""
from __future__ import annotations

import copy
from contextlib import redirect_stderr
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "tools/analyze_forester_corpus.py"
CATALOG = ROOT / "data/protocols/forester-sj/can-catalog.json"


class ForesterCaptureTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.input_root = self.directory / "input"
        self.input_root.mkdir()
        self.runs = 0

    def put(self, name, content):
        path = self.input_root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content.encode("ascii") if isinstance(content, str) else content)
        return path

    def run_cli(self, expected=0, *, root=None, catalog=None, output=None):
        self.runs += 1
        destination = output or self.directory / f"report-{self.runs}.json"
        args = [sys.executable, str(TOOL), str(root or self.input_root),
                "--output", str(destination)]
        if catalog is not None:
            args.extend(["--catalog", str(catalog)])
        result = subprocess.run(args, cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(result.returncode, expected, result.stderr)
        report = json.loads(destination.read_text()) if destination.exists() else None
        return result, report, destination

    @staticmethod
    def stream(report, address, interface="can0", frame_format="standard", file_index=0):
        return next(item for item in report["files"][file_index]["streams"]
                    if (item["arbitration_id"], item["interface"], item["frame_format"])
                    == (address, interface, frame_format))

    @staticmethod
    def signal(stream, name):
        return next(item for item in stream["signals"] if item["name"] == name)

    def test_interface_and_frame_format_preserve_distinct_streams(self):
        # Merging solely on numeric ID would lose two identities and decode an EFF ID.
        self.put("attack-free/a.log", "(1.000000) can0 002#0000000000000000\n"
                 "(1.000001) can1 002#0000000000000000\n"
                 "(1.000002) can0 00000002#0000000000000000\n"
                 "(1.000003) can0 7AA#00\n")
        self.put("injected/ignored.log", "this must not be read\n")
        self.put("ignored.log", "this must not be read either\n")
        _, report, _ = self.run_cli()
        self.assertEqual(report["totals"]["frames"], 4)
        self.assertEqual(len(report["files"][0]["streams"]), 4)
        self.assertTrue(self.stream(report, 2)["known_to_catalog"])
        self.assertFalse(self.stream(report, 2, frame_format="extended")["known_to_catalog"])
        self.assertEqual(self.stream(report, 2, interface="can1")["frames"], 1)
        unknown = report["totals"]["unknown_streams"]
        self.assertEqual([(s["frame_format"], s["arbitration_id"]) for s in unknown],
                         [("extended", 2), ("standard", 1962)])
        self.assertNotIn(2, report["files"][0]["absent_known_ids"])
        self.assertIn(881, report["files"][0]["absent_known_ids"])

    def test_epoch_microseconds_hash_and_original_line_are_exact(self):
        raw = (b"(1673041759.094262) can0 777#00\r\n\r\n"
               b" (1673041759.094263) can0 777#01 \r\n"
               b"(1673041759.094265) can0 777#03\n")
        self.put("attack-free/a.log", raw)
        _, report, _ = self.run_cli()
        observed = report["files"][0]
        self.assertEqual(observed["sha256"], hashlib.sha256(raw).hexdigest())
        self.assertEqual(observed["byte_length"], len(raw))
        self.assertEqual(observed["blank_lines"], 1)
        self.assertEqual(observed["first_timestamp_us"], 1673041759094262)
        self.assertEqual(observed["last_timestamp_us"], 1673041759094265)
        self.assertEqual(observed["span_us"], 3)
        intervals = self.stream(report, 0x777)["intervals_us"]
        self.assertEqual((intervals["count"], intervals["minimum"], intervals["maximum"]),
                         (2, 1, 2))
        self.assertEqual(intervals["mean"], {"numerator": 3, "denominator": 2})
        example = intervals["largest_gap_example"]["previous"]
        self.assertEqual(example["line_number"], 3)
        self.assertEqual(example["line"], " (1673041759.094263) can0 777#01 ")
        self.assertEqual(example["timestamp"], "1673041759.094263")
        self.assertEqual(example["payload_hex"], "01")

    def test_timing_aggregation_never_bridges_files(self):
        self.put("attack-free/a.log", "(1.000000) can0 777#00\n(1.000001) can0 777#00\n")
        self.put("extra-attack-free/b.log", "(9000.000000) can0 777#00\n(9000.000003) can0 777#00\n")
        _, report, _ = self.run_cli()
        timing = report["totals"]["streams"][0]["intervals_us"]
        self.assertEqual((timing["count"], timing["sum"], timing["maximum"]), (2, 4, 3))
        self.assertEqual(timing["mean"], {"numerator": 4, "denominator": 2})

    def test_time_reversal_and_recovery_split_interval_segments(self):
        self.put("attack-free/a.log", "(1.000002) can0 777#00\n(1.000001) can0 777#01\n"
                 "(1.000004) can0 777#02\n(1.000006) can0 777#03\n")
        _, report, _ = self.run_cli()
        observed = report["files"][0]
        stream = self.stream(report, 0x777)
        self.assertEqual(observed["timestamp_reversals"], 1)
        self.assertEqual(observed["span_us"], 5)
        self.assertEqual(stream["timestamp_reversals"], 1)
        self.assertEqual(stream["intervals_us"]["count"], 1)
        self.assertEqual(stream["intervals_us"]["minimum"], 2)
        self.assertEqual(stream["intervals_us"]["excluded_discontinuity_count"], 2)
        self.assertEqual(observed["reversal_examples"][0]["delta_us"], -1)

    def test_malformed_unsupported_rows_are_reported_and_fail_cli(self):
        cases = [
            ("garbage", "malformed_row"),
            ("(bad) can0 123#00", "invalid_timestamp"),
            ("(1.0000001) can0 123#00", "timestamp_precision"),
            ("(1.0) can0 12#00", "identifier_width"),
            ("(1.0) can0 0123#00", "identifier_width"),
            ("(1.0) can0 800#00", "identifier_range"),
            ("(1.0) can0 ZZZ#00", "invalid_identifier"),
            ("(1.0) can0 123#R", "remote_frame"),
            ("(1.0) can0 123#R8", "remote_frame"),
            ("(1.0) can0 40000123#00", "remote_frame"),
            ("(1.0) can0 20000080#0000000000000000", "error_frame"),
            ("(1.0) can0 80000123#00", "identifier_range"),
            ("(1.0) can0 123##100", "can_fd_frame"),
            ("(1.0) can0 123#0", "odd_payload_length"),
            ("(1.0) can0 123#000000000000000000", "payload_too_long"),
            ("(1.0) can0 123#GG", "non_hex_payload"),
        ]
        raw = "\n".join(line for line, _ in cases).encode("ascii")
        raw += b"\n\xff\n(1.0) can0 777#\n"
        self.put("attack-free/bad.log", raw)
        _, report, _ = self.run_cli(expected=1)
        self.assertEqual(report["validation_status"], "invalid_input_data")
        self.assertEqual(report["totals"]["frames"], 1)
        self.assertEqual(report["totals"]["invalid_lines"], 17)
        observed = report["files"][0]
        expected = {"non_ascii_row": 1}
        for _, reason in cases:
            expected[reason] = expected.get(reason, 0) + 1
        self.assertEqual(observed["invalid_reasons"], expected)
        self.assertEqual(observed["invalid_examples"]["non_ascii_row"][0]["raw_line_hex"], "ff0a")

    def test_excessive_timestamp_digits_are_counted_without_losing_valid_rows(self):
        raw = ("(1.0) can0 777#00\n(" + "9" * 5000 + ".000000) can0 777#01\n"
               "(1.1) can0 777#02\n").encode("ascii")
        source = self.put("attack-free/a.log", raw)
        _, report, _ = self.run_cli(expected=1)
        self.assertEqual(report["totals"]["frames"], 2)
        self.assertEqual(report["totals"]["invalid_lines"], 1)
        self.assertEqual(report["files"][0]["invalid_reasons"], {"invalid_timestamp": 1})
        self.assertEqual(report["files"][0]["invalid_examples"]["invalid_timestamp"][0]["line_number"], 2)
        self.assertEqual(source.read_bytes(), raw)

    def test_complete_short_field_is_flagged_and_incomplete_field_is_rejected(self):
        self.put("attack-free/short.log", "(1.000000) can0 002#FF\n"
                 "(1.000001) can0 002#FF9C\n")
        _, report, _ = self.run_cli()
        stream = self.stream(report, 2)
        angle = self.signal(stream, "Steering_Angle")
        self.assertEqual(stream["dlc_counts"], {"1": 1, "2": 1})
        self.assertEqual(stream["dlc_mismatch_frames"], 2)
        self.assertEqual(angle["samples_extracted"], 1)
        self.assertEqual(angle["samples_extracted_from_dlc_mismatch"], 1)
        self.assertEqual(angle["samples_rejected_incomplete"], 1)
        self.assertEqual(angle["raw_minimum"], -100)
        self.assertEqual(angle["scaled_minimum_decimal"], "-10")
        self.assertFalse(angle["examples"]["minimum_raw"]["dlc_matches_catalog"])
        self.assertEqual(angle["examples"]["incomplete"][0]["payload_hex"], "FF")
        self.assertEqual(angle["examples"]["minimum_raw"]["line_number"], 2)

    def test_signed_non_aligned_intel_and_negative_scaling(self):
        self.put("attack-free/a.log", "(1.0) can0 371#000000E0FF000000\n"
                 "(1.1) can0 371#0000002000000000\n")
        _, report, _ = self.run_cli()
        torque = self.signal(self.stream(report, 0x371), "Steer_Torque_Sensor")
        self.assertEqual((torque["raw_minimum"], torque["raw_maximum"]), (-1, 1))
        self.assertEqual((torque["scaled_minimum_decimal"], torque["scaled_maximum_decimal"]),
                         ("-1", "1"))
        self.assertEqual(torque["examples"]["minimum_raw"]["scaled_decimal"], "1")

    def test_non_aligned_signed_motorola_uses_explicit_catalog_geometry(self):
        catalog = json.loads(CATALOG.read_text())
        message = copy.deepcopy(catalog["messages"][0])
        signal = message["signals"][0]
        message["signals"] = [signal]
        signal.update(start_bit=4, bit_length=12, factor=0.5, offset=1,
                      declared_minimum=-10, declared_maximum=10)
        signal["dbc_numeric_tokens"] = {"factor": "0.5", "offset": "1",
                                        "minimum": "-10", "maximum": "10"}
        signal["derived_layout"] = {
            "payload_bit_positions_lsb0_msb_first": [4, 3, 2, 1, 0, 15, 14, 13, 12, 11, 10, 9],
            "minimum_payload_bytes": 2, "raw_integer_minimum": -2048,
            "raw_integer_maximum": 2047,
            "representable_physical_minimum_decimal": "-1023",
            "representable_physical_maximum_decimal": "1024", "range_review_flags": [],
        }
        catalog["messages"] = [message]
        custom = self.directory / "synthetic-catalog.json"
        custom.write_text(json.dumps(catalog))
        self.put("attack-free/a.log", "(1.0) can0 002#1FD8000000000000\n")
        _, report, _ = self.run_cli(catalog=custom)
        value = self.signal(self.stream(report, 2), "Steering_Angle")
        self.assertEqual(value["raw_minimum"], -20)
        self.assertEqual(value["scaled_minimum_decimal"], "-9")
        self.assertEqual(value["out_of_declared_bounds_count"], 0)

    def test_steering_bounds_are_exact_and_anomaly_examples_are_bounded(self):
        rows = ["(1.000000) can0 371#0000000000008000\n"] * 20
        rows += ["(1.000001) can0 371#0000000000FF7F00\n",
                 "(1.000002) can0 371#0000000000000000\n"]
        self.put("attack-free/a.log", "".join(rows))
        _, report, _ = self.run_cli()
        angle = self.signal(self.stream(report, 0x371), "Steering_Angle")
        self.assertEqual((angle["raw_minimum"], angle["raw_maximum"]), (-32768, 32767))
        self.assertEqual((angle["scaled_minimum_decimal"], angle["scaled_maximum_decimal"]),
                         ("-1081.311", "1081.344"))
        self.assertEqual(angle["above_declared_maximum_count"], 20)
        self.assertEqual(angle["below_declared_minimum_count"], 1)
        self.assertEqual(angle["out_of_declared_bounds_count"], 21)
        self.assertLessEqual(len(angle["examples"]["out_of_declared_bounds"]), 3)
        self.assertEqual(angle["examples"]["out_of_declared_bounds"][0]["scaled_decimal"], "1081.344")

    def test_small_field_distribution_retains_upstream_labels_and_dlc_flags(self):
        self.put("attack-free/drive modes/park.log", "(1.0) can0 148#000000000000FF00\n"
                 "(1.1) can0 148#000000000000EF00\n"
                 "(1.2) can0 148#00000000000000\n")
        _, report, _ = self.run_cli()
        stream = self.stream(report, 0x148)
        gear = self.signal(stream, "Gear")["distribution"]
        gear2 = self.signal(stream, "Gear_2")["distribution"]
        self.assertEqual([(r["raw"], r["count"], r["upstream_label"]) for r in gear],
                         [(0, 1, "N"), (15, 2, "P")])
        self.assertEqual(gear[0]["dlc_mismatch_count"], 1)
        self.assertEqual([(r["raw"], r["count"]) for r in gear2], [(0, 1), (14, 1), (15, 1)])
        self.assertEqual(self.signal(stream, "Paddle_Shift")["samples_rejected_incomplete"], 1)

    def test_variable_bit_masks_do_not_mix_payload_lengths(self):
        self.put("attack-free/a.log", "(1.0) can0 777#0000\n(1.1) can0 777#0102\n"
                 "(1.2) can0 777#FF\n(1.3) can0 777#FE\n")
        _, report, _ = self.run_cli()
        masks = self.stream(report, 0x777)["payload_variation_by_dlc"]
        self.assertEqual(masks["1"]["variable_bits_mask_hex"], "01")
        self.assertEqual(masks["2"]["variable_bits_mask_hex"], "0102")
        self.assertEqual(masks["2"]["frames"], 2)

    def test_json_is_deterministic_and_contains_only_relative_input_paths(self):
        self.put("extra-attack-free/z.log", "(1.0) can0 777#00\n")
        self.put("attack-free/a.log", "(1.0) can0 777#00\n")
        _, first, path1 = self.run_cli()
        _, second, path2 = self.run_cli()
        self.assertEqual(path1.read_bytes(), path2.read_bytes())
        self.assertEqual(first, second)
        self.assertEqual([f["path"] for f in first["files"]],
                         ["attack-free/a.log", "extra-attack-free/z.log"])
        self.assertNotIn(str(self.directory), path1.read_text())

    def test_missing_empty_and_non_benign_only_inputs_fail(self):
        for root in (self.directory / "missing", self.input_root):
            with self.subTest(root=root.name):
                result, report, _ = self.run_cli(expected=2, root=root)
                self.assertIsNone(report)
                self.assertIn("input", result.stderr.lower())
        self.put("injected/a.log", "(1.0) can0 777#00\n")
        _, report, _ = self.run_cli(expected=2)
        self.assertIsNone(report)

    def test_empty_log_produces_failure_report(self):
        self.put("attack-free/empty.log", "\n")
        _, report, _ = self.run_cli(expected=1)
        self.assertEqual(report["validation_status"], "invalid_input_data")
        self.assertEqual(report["files"][0]["file_errors"], ["no_valid_frames"])

    def test_symlink_in_benign_tree_is_rejected(self):
        target = self.put("injected/a.log", "(1.0) can0 777#00\n")
        selected = self.input_root / "attack-free/a.log"
        selected.parent.mkdir()
        selected.symlink_to(target)
        result, report, _ = self.run_cli(expected=2)
        self.assertIsNone(report)
        self.assertIn("symlink", result.stderr.lower())

    def test_output_must_not_overwrite_an_original_log(self):
        original = b"(1.0) can0 777#00\n"
        path = self.put("attack-free/a.log", original)
        result = subprocess.run([sys.executable, str(TOOL), str(self.input_root),
                                 "--output", str(path)], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertEqual(path.read_bytes(), original)
        self.assertIn("output", result.stderr.lower())

    def test_output_must_not_overwrite_a_hard_linked_original_log(self):
        original = b"(1.0) can0 777#00\n"
        source = self.put("attack-free/a.log", original)
        output = self.directory / "report.json"
        output.hardlink_to(source)
        result = subprocess.run([sys.executable, str(TOOL), str(self.input_root),
                                 "--output", str(output)], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(source.read_bytes(), original)
        self.assertEqual(result.returncode, 2)
        self.assertIn("output", result.stderr.lower())

    def test_output_must_not_overwrite_a_hard_linked_catalog(self):
        self.put("attack-free/a.log", "(1.0) can0 777#00\n")
        # Use a disposable copy; a regression must never damage the real catalog.
        source = self.directory / "catalog.json"
        original = CATALOG.read_bytes()
        source.write_bytes(original)
        output = self.directory / "report.json"
        output.hardlink_to(source)
        result = subprocess.run([sys.executable, str(TOOL), str(self.input_root),
                                 "--catalog", str(source), "--output", str(output)],
                                cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(source.read_bytes(), original)
        self.assertEqual(result.returncode, 2)
        self.assertIn("output", result.stderr.lower())

    def test_new_log_output_must_not_contaminate_selected_input_directories(self):
        self.put("attack-free/a.log", "(1.0) can0 777#00\n")
        for directory in ("attack-free", "extra-attack-free"):
            with self.subTest(directory=directory):
                output = self.input_root / directory / "nested" / "report.LOG"
                try:
                    result, report, _ = self.run_cli(expected=2, output=output)
                    self.assertIsNone(report)
                    self.assertFalse(output.exists())
                    self.assertIn("output", result.stderr.lower())
                finally:
                    output.unlink(missing_ok=True)

    def test_successful_report_replacement_preserves_a_previous_report_hard_link(self):
        self.put("attack-free/a.log", "(1.0) can0 777#00\n")
        output = self.directory / "report.json"
        previous = b'{"previous_report": true}\n'
        output.write_bytes(previous)
        backup = self.directory / "previous-report.json"
        backup.hardlink_to(output)
        _, report, _ = self.run_cli(output=output)
        self.assertEqual(report["totals"]["frames"], 1)
        self.assertEqual(backup.read_bytes(), previous)

    def test_failed_atomic_replacement_preserves_previous_report_and_removes_temporary(self):
        from tools import analyze_forester_corpus as capture

        self.put("attack-free/a.log", "(1.0) can0 777#00\n")
        output = self.directory / "report.json"
        previous = b'{"previous_report": true}\n'
        output.write_bytes(previous)
        existing_paths = set(self.directory.iterdir())
        # Inject a filesystem replacement failure while exercising real analysis,
        # serialization, temporary-file writes and cleanup.
        with patch("os.replace", side_effect=OSError("synthetic replacement failure")):
            with redirect_stderr(io.StringIO()) as errors:
                status = capture.main([str(self.input_root), "--output", str(output)])
        self.assertEqual(status, 2)
        self.assertIn("synthetic replacement failure", errors.getvalue())
        self.assertEqual(output.read_bytes(), previous)
        self.assertEqual(set(self.directory.iterdir()), existing_paths)


if __name__ == "__main__":
    unittest.main()
