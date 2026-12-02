"""Stage checksum-verified RomRaider files for local use. Release archives exclude them."""
import argparse
import hashlib
import io
import os
import sys
import tempfile
import zipfile
from http.cookiejar import CookieJar
from pathlib import Path
from urllib.request import HTTPCookieProcessor, build_opener, urlopen


ROOT = Path(__file__).resolve().parents[1]
LOGGER = "logger_METRIC_EN_v370.xml"
LOGGER_SHA = "1fb44a6438bf64979ea44e4302306d598da3bd33009da13cf383d7acaa5a964c"
LOGGER_MIRROR = ("https://raw.githubusercontent.com/zhuker/dash22b/"
                 "3a9f6fa45a2a2885733fca185ae2c2490338dac0/app/src/main/assets/" + LOGGER)
ROM_SHA = "6dc90001bc38ad52aaf2b45d8594b764dd5544bf438ca44d9eb641cec1a5552e"
ROM_URL = ("https://raw.githubusercontent.com/RomRaider/SubaruDefs/"
           "9b2992eba8133fe5338b89aa77b22c1bb14d6507/RomRaider/ecu/standard/ecu_defs.xml")


def official_logger():
    session = build_opener(HTTPCookieProcessor(CookieJar()))
    session.addheaders = [("User-Agent", "Mozilla/5.0")]
    with session.open("https://www.romraider.com/forum/", timeout=30):
        pass
    with session.open("https://www.romraider.com/forum/download/file.php?id=38909", timeout=60) as response:
        with zipfile.ZipFile(io.BytesIO(response.read())) as archive:
            matches = [entry for entry in archive.infolist() if Path(entry.filename).name == LOGGER]
            if len(matches) != 1:
                raise ValueError("Expected one v370 metric logger XML in the official archive")
            return archive.read(matches[0])


def official_rom():
    with urlopen(ROM_URL, timeout=60) as response:
        return response.read()


def download_logger():
    try:
        return official_logger()
    except (OSError, ValueError, zipfile.BadZipFile) as error:
        print(f"RomRaider forum download unavailable ({error}); trying the pinned mirror", file=sys.stderr)
    with urlopen(LOGGER_MIRROR, timeout=60) as response:
        return response.read()


def stage(path, digest, download):
    if path.exists():
        data = path.read_bytes()
    else:
        data = download()
    if hashlib.sha256(data.replace(b"\r", b"")).hexdigest() != digest:
        raise ValueError(f"Unexpected contents for {path.name}; check the local input or upstream source")
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as output:
            temporary = Path(output.name)
            try:
                output.write(data)
                output.close()
                os.replace(temporary, path)
            finally:
                temporary.unlink(missing_ok=True)
    print(f"Verified {path.name}")
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tests", action="store_true", help="also stage the independent XML parser and ROM test inputs")
    args = parser.parse_args()
    logger = stage(ROOT / "Sources/SSMKit/Resources/Definitions" / LOGGER, LOGGER_SHA, download_logger)
    if args.tests:
        stage(ROOT / "definitions" / LOGGER, LOGGER_SHA, lambda: logger)
        stage(ROOT / "definitions/ecu_defs.xml", ROM_SHA, official_rom)


if __name__ == "__main__":
    main()
