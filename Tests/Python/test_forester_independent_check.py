# SPDX-License-Identifier: GPL-3.0-or-later
"""Synthetic CLI boundaries for the independent capture check, not vehicle tests."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
METHOD = ROOT / "tools/research/independent-check.py"
DBC = ROOT / "data/opendbc/generated/subaru_forester_2017_generated.dbc"
FRAME = "(1673041759.000000) can0 777#00\n"


class ForesterIndependentCheckTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name).resolve()
        self.input_root = self.directory / "input"
        self.input_root.mkdir()
        self.runs = 0

    def put(self, name, content, *, root=None):
        path = (root or self.input_root) / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="ascii")
        return path

    def run_cli(self, *, root=None):
        self.runs += 1
        output = self.directory / f"output-{self.runs}"
        result = subprocess.run(
            [sys.executable, str(METHOD), "--root", str(root or self.input_root),
             "--dbc", str(DBC), "--output", str(output)],
            cwd=ROOT, capture_output=True, text=True,
        )
        return result, output

    def test_only_exact_benign_folders_are_scanned(self):
        # A recursive scan of the source root would include the injected records.
        self.put("attack-free/a.log", FRAME)
        self.put("attack-free/drive modes/park.log", FRAME)
        self.put("extra-attack-free/b.log", FRAME)
        self.put("attack/injected.log", FRAME * 7)
        self.put("attack/attack-free/also-injected.log", FRAME * 11)
        self.put("attack-free-copy/wrong.log", FRAME * 13)
        self.put("outside.log", FRAME * 17)
        result, output = self.run_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads((output / "independent-checks.json").read_text())
        self.assertEqual(report["aggregate"]["frames"], 3)
        self.assertEqual([f["file"] for f in report["files"]], [
            "attack-free/a.log", "attack-free/drive modes/park.log",
            "extra-attack-free/b.log",
        ])

    def test_no_benign_inputs_fail_without_writing_success_outputs(self):
        # A source tree containing only attacks must not become an empty success.
        self.put("attack/injected.log", FRAME)
        result, output = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("attack-free", result.stderr)
        self.assertFalse((output / "independent-checks.json").exists())

    def test_symlink_sources_are_rejected(self):
        # Following or silently omitting links can change the selected evidence.
        source = self.directory / "source"
        self.put("original.log", FRAME, root=source)
        for kind in ("root", "folder", "file", "nested-folder"):
            with self.subTest(kind=kind):
                root = self.directory / kind
                root.mkdir()
                self.put("attack-free/valid.log", FRAME, root=root)
                if kind == "root":
                    link = self.directory / "linked-root"
                    link.symlink_to(root, target_is_directory=True)
                    root = link
                elif kind == "folder":
                    (root / "extra-attack-free").symlink_to(source, target_is_directory=True)
                elif kind == "file":
                    (root / "attack-free/linked.log").symlink_to(source / "original.log")
                else:
                    (root / "attack-free/linked-folder").symlink_to(source, target_is_directory=True)
                result, output = self.run_cli(root=root)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn("symlink", result.stderr.lower())
                self.assertFalse((output / "independent-checks.json").exists())

    def test_exact_microsecond_tie_selects_earlier_reference(self):
        # Epoch floats put the +1 us sample closer than the -1 us sample here.
        self.put("attack-free/attack-free-3.log", (
            "(1673041759.000002) can0 002#000A000000000000\n"
            "(1673041759.000003) can0 371#0000000000FFFF00\n"
            "(1673041759.000004) can0 002#0014000000000000\n"
        ))
        result, output = self.run_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        fixtures = json.loads((output / "observed-frames.json").read_text())
        nearest = [f for f in fixtures if f["label"].startswith("nearest to")]
        self.assertTrue(nearest)
        self.assertEqual({f["line"] for f in nearest}, {1})
        self.assertEqual({f["dt_from_371_us"] for f in nearest}, {-1})
        self.assertEqual({f["dt_from_371_s"] for f in nearest}, {-0.000001})
        report = json.loads((output / "independent-checks.json").read_text())
        observed = report["files"][0]
        self.assertEqual(observed["duration_us"], 2)
        pair = observed["angle_nearest_30ms"]["002_371"]
        self.assertAlmostEqual(pair["difference"]["mean"], -0.967)
        self.assertEqual(pair["absolute_lag_us"]["min"], 1)

    def test_nearest_window_includes_30000_us_but_excludes_30001_us(self):
        # Selection and emitted nearest fixtures must use the same exact bound.
        self.put("attack-free/attack-free-3.log", (
            "(1673041759.000000) can0 002#0000000000000000\n"
            "(1673041759.030000) can0 371#0000000000FFFF00\n"
            "(1673041759.030001) can0 371#0000000000FEFF00\n"
        ))
        result, output = self.run_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads((output / "independent-checks.json").read_text())
        pair = report["files"][0]["angle_nearest_30ms"]["002_371"]
        self.assertEqual(pair["n"], 1)
        fixtures = json.loads((output / "observed-frames.json").read_text())
        nearest = [f for f in fixtures if f["label"].startswith("nearest to")]
        self.assertEqual(len(nearest), 1)
        self.assertEqual(nearest[0]["reference_371_line"], 2)
        self.assertEqual(nearest[0]["dt_from_371_us"], -30000)

    def test_malformed_or_submicrosecond_input_fails_without_outputs(self):
        # Invalid input and unsupported precision must not produce a success file.
        for bad in ("not a candump record\n", "(1673041759.0000001) can0 777#00\n"):
            with self.subTest(bad=bad):
                self.put("attack-free/bad.log", bad + FRAME)
                result, output = self.run_cli()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("bad.log", result.stderr)
                self.assertFalse((output / "independent-checks.json").exists())


if __name__ == "__main__":
    unittest.main()
