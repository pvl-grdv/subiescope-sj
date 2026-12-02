"""Offline checks for the public Forester research catalog, without an adapter."""

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
RESOURCES = ROOT / "Sources/SSMKit/Resources/DiagnosticCandidates"
GENERATOR = ROOT / "scripts/generate-diagnostic-candidates.py"


class DiagnosticCandidateGenerationTests(unittest.TestCase):
    def test_bundle_has_only_explicit_address_research_candidates(self):
        path = RESOURCES / "forester-research.json"
        self.assertTrue(path.is_file(), "The bundled Forester research catalog is missing")
        catalog = json.loads(path.read_text())
        entries = catalog["entries"]
        self.assertEqual(len(entries), 24)
        self.assertEqual(sum(len(e["definition"]["signals"]) for e in entries), 30)
        self.assertEqual({e["group"] for e in entries}, {"cvtAWD", "abs", "tpms"})
        routes = {(e["definition"]["requestAddress"], e["definition"]["responseAddress"]) for e in entries}
        self.assertEqual(routes, {(0x7A3, 0x7AB), (0x7B0, 0x7B8), (0x753, 0x75B)})
        for entry in entries:
            definition = entry["definition"]
            self.assertEqual(definition["verification"]["status"], "candidate")
            self.assertEqual(definition["applicability"]["modelYears"], [])
            self.assertEqual(definition["applicability"]["ecuIdentifiers"], [])
            self.assertEqual(definition["applicability"]["calibrationIdentifiers"], [])
            self.assertIsNone(definition["exactDataLength"])

    def test_regeneration_is_offline_and_exact(self):
        self.assertTrue(GENERATOR.is_file(), "The offline catalog generator is missing")
        result = subprocess.run([sys.executable, str(GENERATOR), "--check"],
                                cwd=ROOT, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def load_generator(self):
        self.assertTrue(GENERATOR.is_file(), "The offline catalog generator is missing")
        spec = importlib.util.spec_from_file_location("diagnostic_candidates", GENERATOR)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_modified_source_bytes_are_rejected(self):
        generator = self.load_generator()
        with tempfile.TemporaryDirectory() as directory:
            altered = Path(directory) / "default.json"
            altered.write_text("{}\n")
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                generator.checked_source(altered, generator.SOURCE_SHA256)

    def test_unknown_numeric_format_is_not_silently_discarded(self):
        generator = self.load_generator()
        source = json.loads((RESOURCES / "Source/default.json").read_text())
        command = next(c for c in source["commands"] if c["hdr"] == "7A3")
        command["signals"][0]["fmt"]["unexpected_encoding"] = True
        with self.assertRaisesRegex(ValueError, "Unsupported.*fmt"):
            generator.build_catalog(source)

    def test_unknown_command_requirement_is_not_silently_discarded(self):
        generator = self.load_generator()
        source = json.loads((RESOURCES / "Source/default.json").read_text())
        command = next(c for c in source["commands"] if c["hdr"] == "7A3")
        command["session"] = "extended"
        with self.assertRaisesRegex(ValueError, "Unsupported.*command"):
            generator.build_catalog(source)


if __name__ == "__main__":
    unittest.main()
