import importlib.util
import hashlib
import io
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError


spec = importlib.util.spec_from_file_location(
    "fetch_definitions", Path(__file__).resolve().parents[1] / "fetch-definitions.py"
)
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)


class LoggerDownloadTests(unittest.TestCase):
    def test_forbidden_forum_uses_verified_mirror(self):
        expected = b"synthetic logger fixture\n"
        forbidden = HTTPError("https://example.invalid", 403, "Forbidden", {}, None)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "Sources/SSMKit/Resources/Definitions" / fetch.LOGGER
            with (
                patch("sys.argv", ["fetch-definitions.py"]),
                patch.object(fetch, "ROOT", root),
                patch.object(fetch, "LOGGER_SHA", hashlib.sha256(expected).hexdigest()),
                patch.object(fetch, "official_logger", side_effect=forbidden),
                patch.object(fetch, "urlopen", return_value=io.BytesIO(b"unexpected contents")) as mirror,
            ):
                with self.assertRaisesRegex(ValueError, "Unexpected contents"):
                    fetch.main()
                self.assertFalse(target.exists())

                mirror.return_value = io.BytesIO(expected)
                fetch.main()
                self.assertEqual(target.read_bytes(), expected)
