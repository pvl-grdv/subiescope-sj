# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline catalog tests; published fixtures do not validate the target car."""
from __future__ import annotations

import copy
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from subarukit.catalog import (
    CatalogError, DATA_DIR, DecodeError, decode_response, load_catalog,
    normalize_signalset, year_matches,
)


ROOT = Path(__file__).resolve().parents[2]


def specimen(**command_updates):
    """Artificial protocol input for validation tests, never a vehicle claim."""
    command = {
        "hdr": "7A3", "rax": "7AB", "cmd": {"22": "1234"}, "freq": 1,
        "signals": [{"id": "TEST_VALUE", "name": "Synthetic test value",
                     "fmt": {"len": 8, "max": 255, "unit": "scalar"}}],
    }
    command.update(command_updates)
    return {"commands": [command]}


class CatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.catalog = load_catalog()

    def test_snapshot_counts_and_2017_debug_semantics(self):
        summary = self.catalog.summary()
        self.assertEqual(summary["commands"], 140)
        self.assertEqual(summary["signals"], 162)
        self.assertEqual(summary["commands_by_applicability"], {
            "explicit_inclusion": 0, "unspecified": 0, "candidate": 140, "excluded": 0,
        })
        self.assertEqual(summary["commands_without_response_header"], 5)
        explicit_debug_years = [c for c in self.catalog.commands
                                if c.debug_filter and 2017 in c.debug_filter.get("years", ())]
        self.assertEqual(len(explicit_debug_years), 32)
        self.assertTrue(all(c.applicability == "candidate" for c in explicit_debug_years))
        self.assertTrue(all(c.upstream_debug_for_year for c in self.catalog.commands))
        self.assertFalse(any(c.live_enabled or c.verified_on_target for c in self.catalog.commands))

    def test_pinned_license_and_source_identity(self):
        self.assertEqual(self.catalog.source["license"], "CC-BY-SA-4.0")
        source = next(f for f in self.catalog.source["files"] if f["file"] == "default.json")
        self.assertEqual(source["commit"], "dc607d172e52c4d575463457e0ff19828b982e0a")
        self.assertEqual(hashlib.sha256((DATA_DIR / "default.json").read_bytes()).hexdigest(), source["sha256"])
        self.assertIn("Attribution-ShareAlike 4.0 International", (DATA_DIR / "LICENSE").read_text())

    def test_year_filter_union_and_inclusive_edges(self):
        cases = [
            ({"to": 2014, "years": [2017], "from": 2019}, {2014, 2017, 2019}, {2015, 2016, 2018}),
            ({"from": 2015, "to": 2018, "years": [2021]}, {2015, 2017, 2018, 2021}, {2014, 2019}),
            ({"from": 2017, "to": 2017}, {2017}, {2016, 2018}),
            ({"years": [2017]}, {2017}, {2016, 2018}),
            ({"from": 2017}, {2017, 2018}, {2016}),
            ({"to": 2017}, {2016, 2017}, {2018}),
            ({}, {2016, 2017, 2018}, set()),
            ({"years": []}, {2016, 2017, 2018}, set()),
        ]
        for condition, included, excluded in cases:
            for year in included:
                with self.subTest(condition=condition, year=year):
                    self.assertTrue(year_matches(condition, year))
            for year in excluded:
                with self.subTest(condition=condition, year=year):
                    self.assertFalse(year_matches(condition, year))

    def test_applicability_is_distinct_from_debug_and_validation(self):
        cases = [
            ({}, "unspecified"),
            ({"filter": {}}, "unspecified"),
            ({"filter": {"years": []}}, "unspecified"),
            ({"filter": {"years": [2017]}}, "explicit_inclusion"),
            ({"filter": {"from": 2014, "to": 2018}}, "explicit_inclusion"),
            ({"filter": {"years": [2018]}}, "excluded"),
            ({"dbg": True}, "candidate"),
            ({"dbgfilter": {"years": [2017]}}, "candidate"),
            ({"dbgfilter": {}}, "candidate"),
            ({"dbgfilter": {"years": [2018]}}, "unspecified"),
            ({"filter": {"years": [2017]}, "dbgfilter": {"years": [2017]}}, "candidate"),
            ({"filter": {"years": [2018]}, "dbg": True}, "excluded"),
        ]
        for updates, status in cases:
            with self.subTest(updates=updates):
                command = normalize_signalset(specimen(**updates)).commands[0]
                self.assertEqual(command.applicability, status)
                self.assertFalse(command.live_enabled)
                self.assertFalse(command.verified_on_target)

    def test_cvt_header_unit_formula_and_debug_filter_are_preserved(self):
        command, signal = self.catalog.find_signal("FORESTER_CVT_T")
        self.assertEqual(command.command_id, "7A3.7AB.2210D2")
        self.assertEqual(command.request_hex, "2210D2")
        self.assertEqual(command.positive_response_prefix, "6210D2")
        self.assertEqual(command.decoded_span_bytes, 1)
        self.assertEqual(signal.unit, "celsius")
        self.assertEqual(signal.fmt["add"], -50)
        self.assertEqual(dict(command.debug_filter), {"to": 2024, "from": 2027})
        self.assertEqual(command.applicability, "candidate")

    def test_source_tamper_fails_before_normalization(self):
        with tempfile.TemporaryDirectory() as folder:
            local = Path(folder) / "obdb"
            shutil.copytree(DATA_DIR, local)
            path = local / "default.json"
            path.write_bytes(path.read_bytes() + b" ")
            with self.assertRaisesRegex(CatalogError, "integrity mismatch"):
                load_catalog(data_dir=local)

    def test_load_parses_verified_bytes_after_source_file_changes(self):
        with tempfile.TemporaryDirectory() as folder:
            local = Path(folder) / "obdb"
            shutil.copytree(DATA_DIR, local)
            source_path = (local / "default.json").resolve()
            original_read_bytes = Path.read_bytes
            replacement = json.loads(original_read_bytes(source_path))
            for command in replacement["commands"]:
                for signal in command["signals"]:
                    if signal["id"] == "FORESTER_CVT_T":
                        signal["fmt"]["add"] = -49
            replacement_bytes = json.dumps(replacement).encode("utf-8")

            def replace_file_after_read(path):
                data = original_read_bytes(path)
                if path == source_path:
                    path.write_bytes(replacement_bytes)
                return data

            with patch.object(Path, "read_bytes", replace_file_after_read):
                catalog = load_catalog(data_dir=local)
            _, signal = catalog.find_signal("FORESTER_CVT_T")
            self.assertEqual(signal.fmt["add"], -50)
            self.assertEqual(original_read_bytes(source_path), replacement_bytes)

    def test_unknown_formats_and_command_semantics_fail_closed(self):
        commands = [
            {"cmd": {"2E": "1234"}}, {"cmd": {"22": "1234", "01": "05"}},
            {"hdr": "18DA10F1"}, {"rax": "FFF"}, {"din": "03"},
            {"dout": "01"}, {"eax": "F1"}, {"proto": "14230"},
            {"freq": 0}, {"dbg": "false"}, {"dbgfilter": {"exclude": [2017]}},
        ]
        for updates in commands:
            with self.subTest(updates=updates), self.assertRaises(CatalogError):
                normalize_signalset(specimen(**updates))
        for updates in (
            {"formula": "__import__('os')"}, {"blsb": True}, {"map": {"0": "OFF"}},
            {"div": 0}, {"len": 0}, {"len": 33}, {"len": True}, {"bix": -1},
            {"sign": 1}, {"mul": float("inf")}, {"add": float("nan")}, {"max": -1},
        ):
            document = specimen()
            document["commands"][0]["signals"][0]["fmt"].update(updates)
            with self.subTest(updates=updates), self.assertRaises(CatalogError):
                normalize_signalset(document)
        document = specimen()
        document["synthetics"] = [{"formula": "unknown"}]
        with self.assertRaises(CatalogError):
            normalize_signalset(document)

    def test_duplicate_commands_and_signals_are_rejected(self):
        document = specimen()
        document["commands"].append(copy.deepcopy(document["commands"][0]))
        with self.assertRaisesRegex(CatalogError, "duplicate signal"):
            normalize_signalset(document)
        document["commands"][1]["signals"][0]["id"] = "SECOND_TEST"
        with self.assertRaisesRegex(CatalogError, "duplicate command"):
            normalize_signalset(document)

    def test_committed_catalog_is_reproducible(self):
        completed = subprocess.run([sys.executable, "tools/import_obdb.py", "--check"],
                                   cwd=ROOT, capture_output=True, text=True, check=False)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(json.loads(completed.stdout)["live_enabled_commands"], 0)
        with tempfile.TemporaryDirectory() as folder:
            local = Path(folder) / "obdb"
            shutil.copytree(DATA_DIR, local)
            original = (local / "default.json").read_bytes()
            rejected = subprocess.run(
                [sys.executable, "tools/import_obdb.py", "--data-dir", str(local),
                 "--output", str(local / "default.json")],
                cwd=ROOT, capture_output=True, text=True, check=False,
            )
            self.assertEqual(rejected.returncode, 1)
            self.assertIn("overwrite an original", rejected.stderr)
            self.assertEqual((local / "default.json").read_bytes(), original)


class DecoderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.catalog = load_catalog()
        cls.cvt, _ = cls.catalog.find_signal("FORESTER_CVT_T")

    def test_published_other_year_fixtures(self):
        fixtures = json.loads((DATA_DIR / "decoder-fixtures.json").read_text())
        self.assertEqual(len(fixtures["cases"]), 22)
        commands = {c.command_id: c for c in self.catalog.commands}
        for case in fixtures["cases"]:
            with self.subTest(source=case["source_file"], response=case["payload_hex"]):
                self.assertNotEqual(case["model_year"], 2017)
                result = decode_response(commands[case["command_id"]], bytes.fromhex(case["payload_hex"]),
                                         response_header=case["response_header"])
                for key, expected in case["expected_values"].items():
                    if expected is None:
                        self.assertIsNone(result[key])
                    else:
                        self.assertAlmostEqual(result[key], expected, places=8)

    def test_wrong_reply_id_and_missing_source_address_are_rejected(self):
        for header in ("7AA", "0x7AB", "18DAF110", "FFF"):
            with self.subTest(header=header), self.assertRaises(DecodeError):
                decode_response(self.cvt, bytes.fromhex("6210D242"), response_header=header)
        document = specimen()
        del document["commands"][0]["rax"]
        no_reply = normalize_signalset(document).commands[0]
        with self.assertRaisesRegex(DecodeError, "refusing to guess"):
            decode_response(no_reply, bytes.fromhex("62123442"), response_header="7AB")

    def test_wrong_prefix_negative_truncated_and_extra_bytes_are_rejected(self):
        for payload in ("", "7F2231", "2210D242", "6210D342", "6210D2", "6210D24200", "046210D242"):
            with self.subTest(payload=payload), self.assertRaises(DecodeError):
                decode_response(self.cvt, bytes.fromhex(payload), response_header="7AB")
        with self.assertRaises(DecodeError):
            decode_response(self.cvt, "6210D242", response_header="7AB")

    def test_msb_bit_offset_twos_complement_and_scaling_order(self):
        document = specimen()
        document["commands"][0]["signals"][0]["fmt"] = {
            "bix": 3, "len": 10, "sign": True, "mul": 2, "div": 4, "add": 10,
            "min": -300, "max": 300, "unit": "scalar",
        }
        command = normalize_signalset(document).commands[0]
        # Artificial bits 101[1010010101]101 -> unsigned 661 -> signed -363.
        self.assertEqual(decode_response(command, bytes.fromhex("621234B4AD"), response_header="7AB"),
                         {"TEST_VALUE": -171.5})

    def test_range_failures_are_reported_instead_of_clamped(self):
        document = specimen()
        document["commands"][0]["signals"][0]["fmt"]["max"] = 5
        command = normalize_signalset(document).commands[0]
        with self.assertRaisesRegex(DecodeError, "outside the source range"):
            decode_response(command, bytes.fromhex("6212340A"), response_header="7AB")

    def test_arithmetic_overflow_is_a_decode_error(self):
        document = specimen()
        document["commands"][0]["signals"][0]["fmt"].update({
            "len": 32, "max": 1e308, "mul": 10**300,
        })
        command = normalize_signalset(document).commands[0]
        with self.assertRaisesRegex(DecodeError, "overflow") as raised:
            decode_response(command, bytes.fromhex("621234FFFFFFFF"), response_header="7AB")
        self.assertIsInstance(raised.exception.__cause__, OverflowError)

    def test_unknown_unit_is_preserved_not_guessed(self):
        _, signal = self.catalog.find_signal("FORESTER_ACTUAL_SECONDARY_PRESSURE")
        self.assertEqual(signal.unit, "unknown")


if __name__ == "__main__":
    unittest.main()
