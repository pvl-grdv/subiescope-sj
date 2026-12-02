"""List read functions recorded in the ECU files of an English SSM4 28.6 project."""

import argparse
import csv
from hashlib import sha256
from pathlib import Path
import struct
import sys


# Read-related DIAG_FREEZE detail IDs in the OEM training GetEcuFuncList.ini.
READ_DTC_CODES = {1, 2, 3, 4, 5, 6, 42, 43, 57, 501, 502, 511}


def read_ecu_functions(data):
    """Return the saved ECU family and the map of function IDs to detail IDs."""
    if len(data) < 7 or data[4:7] != b"\x06\x10\x02":
        raise ValueError("unsupported or incomplete FPSI")
    header_end = 4 + struct.unpack_from("<I", data)[0]
    end = len(data) - 96
    if header_end < 7 or header_end + 4 > end:
        raise ValueError("invalid FPSI header extent")
    identity = header_end + 4
    start = identity + struct.unpack_from("<I", data, header_end)[0]
    if start + 8 > end or any(data[end:]):
        raise ValueError("invalid FPSI function directory or trailer")
    if identity + 27 > start or data[identity + 6:identity + 13] != b"\x03\0\0\0ALL":
        raise ValueError("unsupported FPSI ECU identifier block")
    family = struct.unpack_from("<I", data, identity + 13)[0]
    name_size = struct.unpack_from("<I", data, identity + 23)[0]
    if identity + 27 + name_size > start:
        raise ValueError("truncated FPSI ECU identifier block")

    measure, count = struct.unpack_from("<II", data, start)
    pos = start + 8
    if count > (end - pos) // 6:
        raise ValueError("invalid FPSI function count")
    details_total = 0
    functions = {}
    for _ in range(count):
        if pos + 6 > end:
            raise ValueError("truncated FPSI function record")
        function, size = struct.unpack_from("<HI", data, pos)
        pos += 6
        if function in functions or size > (end - pos) // 2:
            raise ValueError("invalid FPSI function record")
        functions[function] = struct.unpack_from(f"<{size}H", data, pos)
        pos += 2 * size
        details_total += size
    if pos != end or measure != 3 * (count + details_total):
        raise ValueError("FPSI function counts disagree with directory extent")
    return family, functions


def numeric_list(values):
    return " ".join(str(n) for n in sorted(values))


def inspect_project(project):
    paths = sorted(project.glob("ECU/*/*.FPSI"), key=lambda p: (int(p.parent.name), p.name))
    if not paths:
        raise ValueError(f"{project}: no saved ECU records")
    for path in paths:
        data = path.read_bytes()
        try:
            family, functions = read_ecu_functions(data)
        except ValueError as exc:
            raise ValueError(f"{path}: {exc}") from exc
        if family != int(path.parent.name):
            raise ValueError(f"{path}: inconsistent saved ECU family")
        yield {
            "project": project.name,
            "family": family,
            "function_count": len(functions),
            "dtc_freeze_listed": int(1 in functions),
            "read_dtc_freeze_detail_ids": numeric_list(set(functions.get(1, ())) & READ_DTC_CODES),
            "data_monitor_listed": int(2 in functions),
            "data_monitor_detail_ids": numeric_list(functions.get(2, ())),
            "multi_data_monitor_listed": int(10 in functions),
            "communication_monitor_listed": int(17 in functions),
            "onboard_monitor_listed": int(908 in functions),
            "obd_vehicle_info_listed": int(909 in functions),
            "recordings": sum(p.is_file() for p in (path.parent / "DataMonitor").glob("*.SSIF")),
            "fpsi": path.relative_to(project).as_posix(),
            "fpsi_sha256": sha256(data).hexdigest(),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("projects", nargs="+", type=Path)
    args = parser.parse_args()
    try:
        rows = [row for project in args.projects for row in inspect_project(project)]
    except (ValueError, OSError) as exc:
        parser.exit(1, f"{exc}\n")
    writer = csv.DictWriter(sys.stdout, rows[0].keys(), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
