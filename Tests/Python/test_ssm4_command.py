"""Exercise offline catalog lookup and export through the CLI."""
import io
import json
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

from subarukit.cli import main


class SSM4CommandTests(unittest.TestCase):
    def setUp(self):
        self.profile = {
            "schema_version": 1, "profile": "NA-Forester-17MY", "ecus": [
                {"id": "101", "system": "Synthetic", "dtm": [
                    {"channel_id": "4", "pid": "$ABCD", "label": "Sample", "unit": "V"}],
                 "dtc": [{"code": "B0001", "label": "Test fault"}]},
                {"id": "102", "system": "Empty", "dtm": [], "dtc": []},
            ],
        }

    def run_cli(self, *args):
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch("subarukit.ssm4_command.export_forester_profile", return_value=self.profile), \
                patch("subarukit.cli.find_library", side_effect=AssertionError("hardware lookup")), \
                redirect_stdout(stdout), redirect_stderr(stderr):
            result = main(["ssm4", *args])
        return result, stdout.getvalue(), stderr.getvalue()

    def test_lookup_and_summary(self):
        self.assertIn("102\tEmpty\t0\t0", self.run_cli()[1])
        for query, label in (("0xabcd", "Sample"), ("B0001", "Test fault")):
            status, output, _ = self.run_cli("--ecu", "101", "--search", query)
            self.assertEqual(status, 0)
            self.assertIn(label, output)
        self.assertEqual(self.run_cli("--ecu", "999")[0], 2)

    def test_export_only_full_profile_to_new_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "profile.json"
            self.assertEqual(self.run_cli("--ecu", "101", "--export", str(path))[0], 2)
            self.assertFalse(path.exists())
            self.assertEqual(self.run_cli("--export", str(path))[0], 0)
            self.assertEqual(json.loads(path.read_text()), self.profile)
            path.write_text("existing")
            self.assertEqual(self.run_cli("--export", str(path))[0], 2)
            self.assertEqual(path.read_text(), "existing")
