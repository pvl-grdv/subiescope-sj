"""Verify byte-exact restoration of the chunked third-party archive."""
from hashlib import sha256
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from tools.restore_forester_archive import restore_archive


class ArchiveRestorationTest(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.manifest = self.root / "manifest.json"
        self.output = self.root / "attack-free.zip"
        (self.root / "parts").mkdir()
        self.contents = b"01234567890"
        parts = []
        for index, chunk in enumerate([b"0123", b"4567", b"890"], 1):
            path = f"parts/archive.part{index:02}"
            (self.root / path).write_bytes(chunk)
            parts.append({"path": path, "bytes": len(chunk), "sha256": sha256(chunk).hexdigest()})
        self.data = {
            "archive": {"filename": self.output.name, "bytes": 11, "sha256": sha256(self.contents).hexdigest()},
            "storage": {"kind": "split-original-zip", "part_size_bytes": 4, "parts": parts},
        }
        self.save_manifest()

    def save_manifest(self):
        self.manifest.write_text(json.dumps(self.data))

    def test_restores_exact_bytes_and_reuses_verified_output(self):
        self.assertEqual(restore_archive(self.manifest), self.output)
        self.assertEqual(self.output.read_bytes(), self.contents)
        inode = self.output.stat().st_ino
        (self.root / "parts/archive.part02").unlink()
        self.assertEqual(restore_archive(self.manifest), self.output)
        self.assertEqual(self.output.stat().st_ino, inode)

    def test_missing_part_leaves_no_partial_file(self):
        (self.root / "parts/archive.part02").unlink()
        with self.assertRaises(FileNotFoundError):
            restore_archive(self.manifest)
        self.assertEqual(sorted(p.name for p in self.root.iterdir()), ["manifest.json", "parts"])

    def test_validates_each_part_and_complete_archive_independently(self):
        for key, source in [("sha256", self.data["storage"]["parts"][1]),
                            ("bytes", self.data["storage"]["parts"][1]),
                            ("sha256", self.data["archive"]), ("bytes", self.data["archive"])]:
            with self.subTest(key=key, source=source):
                original = source[key]
                source[key] = 12 if key == "bytes" else "0" * 64
                self.save_manifest()
                with self.assertRaises(ValueError):
                    restore_archive(self.manifest)
                self.assertEqual(sorted(p.name for p in self.root.iterdir()), ["manifest.json", "parts"])
                source[key] = original

    def test_refuses_to_overwrite_existing_different_file(self):
        self.output.write_bytes(b"older evidence")
        with self.assertRaises(FileExistsError):
            restore_archive(self.manifest)
        self.assertEqual(self.output.read_bytes(), b"older evidence")

    def test_rejects_paths_outside_source_and_duplicate_members(self):
        part = self.data["storage"]["parts"][0]
        for bad in ["../elsewhere", "/tmp/elsewhere", "parts/archive.part02"]:
            with self.subTest(bad=bad):
                part["path"] = bad
                self.save_manifest()
                with self.assertRaises(ValueError):
                    restore_archive(self.manifest)
                self.assertFalse(self.output.exists())
        self.data["archive"]["filename"] = "../attacker.zip"
        part["path"] = "parts/archive.part01"
        self.save_manifest()
        with self.assertRaises(ValueError):
            restore_archive(self.manifest)
        self.assertFalse(self.output.exists())

    def test_rejects_symlinked_part_outside_partition_directory(self):
        with TemporaryDirectory() as other:
            outside = Path(other) / "file"
            outside.write_bytes(b"0123")
            part = self.root / "parts/archive.part01"
            part.unlink()
            part.symlink_to(outside)
            with self.assertRaises(ValueError):
                restore_archive(self.manifest)
            self.assertFalse(self.output.exists())
