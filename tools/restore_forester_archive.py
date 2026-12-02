#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify the original Forester ZIP or restore it from an older split archive."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
from tempfile import NamedTemporaryFile


def safe_relative_path(value):
    path = PurePosixPath(value)
    if not path.parts or path.is_absolute() or ".." in path.parts or PureWindowsPath(value).drive or "\\" in value:
        raise ValueError(f"Invalid archive path: {value}")
    return path


def matches_archive(path, expected):
    if path.is_symlink() or not path.is_file() or path.stat().st_size != expected["bytes"]:
        return False
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest() == expected["sha256"]


def restore_archive(manifest_path: Path) -> Path:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    root = manifest_path.resolve().parent
    expected = manifest["archive"]
    name = safe_relative_path(expected["filename"])
    if len(name.parts) != 1:
        raise ValueError("The archive filename must be a single filename")
    output = root / name
    storage = manifest["storage"]
    if storage["kind"] == "original-zip":
        if not output.exists() and not output.is_symlink():
            raise FileNotFoundError(f"Missing original archive: {output}")
        if not matches_archive(output, expected):
            raise ValueError(f"Original archive size or SHA-256 differs: {output}")
        return output
    if storage["kind"] != "split-original-zip" or not storage["parts"]:
        raise ValueError("Expected a nonempty list of original ZIP parts")

    parts = {}
    for entry in storage["parts"]:
        rel = safe_relative_path(entry["path"])
        path = (root / rel).resolve()
        if len(rel.parts) < 2 or rel.parts[0] != "parts" or not path.is_relative_to(root / "parts"):
            raise ValueError(f"Part path escapes parts directory: {rel}")
        if path in parts:
            raise ValueError(f"Duplicate part: {rel}")
        parts[path] = entry

    if output.exists() or output.is_symlink():
        if matches_archive(output, expected):
            return output
        raise FileExistsError(f"Existing archive differs: {output}")

    whole = hashlib.sha256()
    size = 0
    temp = NamedTemporaryFile(dir=root, prefix=".restore-", delete=False)
    temp_path = Path(temp.name)
    try:
        with temp as dest:
            for path, entry in parts.items():
                digest = hashlib.sha256()
                count = 0
                with path.open("rb") as source:
                    for block in iter(lambda: source.read(1024 * 1024), b""):
                        dest.write(block)
                        digest.update(block)
                        whole.update(block)
                        count += len(block)
                if count != entry["bytes"] or digest.hexdigest() != entry["sha256"]:
                    raise ValueError(f"Part size or SHA-256 differs: {entry['path']}")
                size += count
        if size != expected["bytes"] or whole.hexdigest() != expected["sha256"]:
            raise ValueError("Assembled archive size or SHA-256 differs")
        # Atomically install verified bytes without clobbering a concurrent writer.
        try:
            os.link(temp_path, output)
        except FileExistsError:
            if not matches_archive(output, expected):
                raise
        return output
    finally:
        temp_path.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, required=True, help="Manifest with archive size, SHA-256 and optional split parts")
    args = parser.parse_args()
    try:
        path = restore_archive(args.manifest)
        expected = json.loads(args.manifest.read_text(encoding="utf-8"))["archive"]
    except (OSError, KeyError, ValueError) as error:
        parser.exit(1, f"Restore failed: {error}\n")
    print(f"Verified {path}  SHA-256 {expected['sha256']}")


if __name__ == "__main__":
    main()
