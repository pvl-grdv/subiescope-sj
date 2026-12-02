# SPDX-License-Identifier: GPL-3.0-or-later
import os
import tempfile
import unittest
from pathlib import Path

from tools.opendbc_archive import blob_id, generate, verify
from tools.inspect_can_log import inspect
from tools.probe_openpilot_route import DEFAULT, urls

class TestOpendbcArchive(unittest.TestCase):
    @unittest.skipUnless(os.environ.get("SUBARUKIT_DATA_ROOT"), "requires the SubaruKit evidence checkout")
    def test_archived_sources(self):
        result = verify()
        self.assertGreater(result["branches"], 0)
        self.assertEqual(result["generated_dbc"], 5)

    def test_git_blob_hash(self):
        self.assertEqual(blob_id(b""), "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391")

    def test_import_generation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "_common.dbc").write_text("BO_ 2 Steering: 8 XXX\n", encoding="utf-8")
            (root / "model.dbc").write_text('CM_ "IMPORT _common.dbc";\nBO_ 3 Test: 4 XXX\n', encoding="utf-8")
            data = generate(root, "model.dbc").decode("utf-8")
            self.assertIn("BO_ 2 Steering: 8 XXX", data)
            self.assertIn("BO_ 3 Test: 4 XXX", data)
            self.assertNotIn('CM_ "IMPORT', data)

class TestCanLog(unittest.TestCase):
    def test_inventory(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "test.log"
            p.write_text("(1.000000) can0 002#01020304\n(2.000000) can0 002#0102\n"
                         "(1.500000) can1 140#FF\nbad\n(3.0) can0 002#123\n", encoding="utf-8")
            result = inspect(p)
            self.assertEqual(result["frames"], 3)
            self.assertEqual(result["invalid_lines"], 2)
            self.assertEqual(result["timestamp_reversals"], 1)
            self.assertEqual(result["unique_ids"], 2)
            self.assertEqual(dict(result["dlc_counts"]), {"002/4": 1, "002/2": 1, "140/1": 1})

    def test_public_route_paths(self):
        self.assertEqual(list(urls(DEFAULT, 0)), list(urls(DEFAULT.replace("/", "|"), 0)))
        self.assertTrue(list(urls(DEFAULT, 1))[0].endswith("/1/rlog.bz2"))
        with self.assertRaises(ValueError):
            list(urls("../bad", 0))
        with self.assertRaises(ValueError):
            list(urls(DEFAULT, -1))

if __name__ == "__main__":
    unittest.main()
