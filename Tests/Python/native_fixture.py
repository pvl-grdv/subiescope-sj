"""Compile an independent synthetic C ABI fixture; never touch hardware."""
from pathlib import Path
import platform
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]


def compile_fixture(directory: Path) -> Path:
    compiler = shutil.which("cc")
    if not compiler:
        raise unittest.SkipTest("C compiler required for native ABI integration tests")
    library = directory / ("fake.dylib" if platform.system() == "Darwin" else "fake.so")
    flags = ["-dynamiclib"] if platform.system() == "Darwin" else ["-shared", "-fPIC"]
    subprocess.run([compiler, "-std=c11", "-Wall", "-Wextra", "-Werror", *flags,
                    str(ROOT / "Tests/Python/fixtures/fake_j2534.c"), "-o", str(library)],
                   check=True, capture_output=True, text=True)
    return library
