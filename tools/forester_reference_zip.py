"""Verify the normal Forester logs in the DTU can-log ZIP or an extracted subset."""
import hashlib
import json
from pathlib import Path


OVERLAY = Path(__file__).resolve().parents[1] / "data/protocols/forester-sj/capture-overlay.json"
PREFIXES = ("can-log/2017-subaru-forester/", "2017-subaru-forester/", "")


def verified_members(archive, include_extra=True):
    expected = json.loads(OVERLAY.read_text())["capture"]["members_sha256"]
    if not include_extra:
        expected = {name: digest for name, digest in expected.items() if name.startswith("attack-free/")}
    selected = {}
    for member in archive.infolist():
        name = next(member.filename[len(prefix):] for prefix in PREFIXES if member.filename.startswith(prefix))
        if name not in expected:
            continue
        if name in selected:
            raise ValueError(f"Duplicate reference log: {name}")
        with archive.open(member) as stream:
            digest = hashlib.sha256()
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        if digest.hexdigest() != expected[name]:
            raise ValueError(f"Reference log SHA-256 mismatch: {name}")
        selected[name] = member
    missing = expected.keys() - selected.keys()
    if missing:
        raise ValueError(f"Missing reference logs: {', '.join(sorted(missing))}")
    return selected
