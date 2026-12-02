"""CLI entry points; no connection is made by doctor/catalog/summarize."""
# SPDX-License-Identifier: GPL-3.0-or-later
import argparse
import ctypes
from datetime import datetime, timezone
import glob
import json
import math
from pathlib import Path
import platform
import sys

from .coexist import comparison_metadata
from .j2534 import find_library, PassThruMessage, UPSTREAM_COMMIT
from .live import capture, sha256_file
from .obd import PARAMETERS, PROFILES, profile_pids
from .report import summarize


def _bounded(value, minimum, maximum, label):
    number = float(value)
    if not math.isfinite(number) or not minimum <= number <= maximum:
        raise argparse.ArgumentTypeError(f"{label} must be between {minimum} and {maximum}")
    return number


def _pids(value):
    try:
        result = list(dict.fromkeys(int(item.strip(), 16) for item in value.split(",")))
    except ValueError as error:
        raise argparse.ArgumentTypeError("Use comma-separated hexadecimal Mode01 PIDs") from error
    if not result or any(pid not in PARAMETERS for pid in result):
        raise argparse.ArgumentTypeError("Only registered measurement PIDs are allowed; see doctor --parameters")
    return result


def _print_summary(summary):
    if "received_frames" in summary:
        print(f"Stop: {summary['stop_reason']} | CAN frames: {summary['received_frames']} | "
              f"distinct IDs: {len(summary['can_ids'])} | overflows: {summary['buffer_overflows']}")
    else:
        print(f"Stop: {summary['stop_reason']} | valid samples: {summary['valid_samples']} | "
              f"total: {summary['aggregate_hz']:.2f} Hz | timeouts: {summary['response_timeouts']} | "
              f"overflows: {summary['buffer_overflows']}")
    for pid, parameter in summary["parameters"].items():
        gap = parameter["max_gap_s"]
        gap_text = f"{gap:.3f}s" if gap is not None else "n/a"
        print(f"  {pid} {parameter['name']}: {parameter['samples']} samples, "
              f"{parameter['rate_hz']:.2f} Hz, maximum gap {gap_text}")
    if "comparison" in summary:
        label = "ECM charging" if summary.get("comparison_preset") == "charging" else "ATF"
        print(f"  {label}: {summary['valid_samples']}/{summary['requests']} replies")
        for name, phase in summary["comparison"].items():
            print(f"  {name}: {phase['frames']} raw frames, {'complete' if phase['completed'] else 'incomplete'}")
            for identifier, stream in phase["streams"].items():
                rate = stream["rate_hz"]
                gap = stream["gaps"]["max_ms"]
                if rate is not None and gap is not None:
                    print(f"    {identifier}: {rate:.1f} Hz, max gap {gap:.1f} ms")
    for error in summary["errors"]:
        print(f"  {error}", file=sys.stderr)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m subarukit", description="Measured Subaru read-only diagnostic captures")
    sub = parser.add_subparsers(dest="command", required=True)
    doctor = sub.add_parser("doctor", help="Inspect host/library paths without opening the adapter")
    doctor.add_argument("--library")
    doctor.add_argument("--parameters", action="store_true")
    live = sub.add_parser("live", help="Capture bounded Mode01 engine live values through bisak J2534")
    listen = sub.add_parser("listen", help="Record raw CAN without sending requests; OpenPort may still ACK",
                            description="Receive classic CAN frames. OpenPort firmware 1.17.4877 can still ACK frames.")
    coexist = sub.add_parser("coexist", help="Compare raw CAN and diagnostic readings on one OpenPort",
                             description="Stationary Forester SJ NA MY2017 with the verified ECM or TCM route.")
    coexist.add_argument("--preset", choices=("atf", "charging"), default="atf",
                         help="Four TCM ATF reads (default) or three rounds of three ECM charging reads")
    coexist.add_argument("--confirm-parked-12002", action="store_true",
                         help="Confirm the vehicle is parked and the engine ECU has been identified as family 12002")
    for command in (live, listen, coexist):
        command.add_argument("--library", help="Absolute path to reviewed libj2534.dylib")
        command.add_argument("--confirm-500k", action="store_true", help="Confirm the vehicle diagnostic bus is 500 kbit/s")
        if command is not coexist:
            command.add_argument("--duration", type=lambda v: _bounded(v, 1, 600, "Duration"),
                                 default=10.0 if command is listen else 120.0)
        command.add_argument("--watchdog", type=lambda v: _bounded(v, .25, 30, "Native call watchdog"), default=5.0)
        command.add_argument("--output", help="New capture directory (existing directories are never overwritten)")
        command.add_argument("--note", default="", help="Record adapter, vehicle, ignition, engine and comparison conditions")
    group = live.add_mutually_exclusive_group()
    group.add_argument("--profile", choices=tuple(PROFILES), default="baseline")
    group.add_argument("--pids", type=_pids, help="Subset of registered hexadecimal Mode01 PIDs")
    live.add_argument("--rate", type=lambda v: _bounded(v, 0.5, 10, "Aggregate request rate"), default=5.0)
    live.add_argument("--timeout", type=lambda v: _bounded(v, .05, 5, "ECU timeout"), default=1.0)
    report = sub.add_parser("summarize", help="Summarize a capture directory or events.jsonl offline")
    report.add_argument("path")
    report.add_argument("--json", action="store_true")
    catalog = sub.add_parser("catalog", help="Inspect candidate OBDb definitions offline; never sends them")
    catalog.add_argument("--year", type=int, default=2017)
    catalog.add_argument("--search", default="")
    catalog.add_argument("--json", action="store_true")
    from . import ssm4_command
    ssm4_command.add_arguments(sub.add_parser("ssm4", help="Browse or export the offline Forester 17MY DTM/DTC profile"))
    args = parser.parse_args(argv)
    try:
        if args.command == "ssm4":
            return ssm4_command.run(args)
        if args.command == "doctor":
            library = find_library(args.library)
            details = {"platform": platform.platform(), "machine": platform.machine(), "python": sys.version.split()[0],
                       "library": str(library) if library else None,
                       "library_sha256": sha256_file(library) if library else None,
                       "reviewed_upstream_commit": UPSTREAM_COMMIT,
                       "native_ulong_bytes": ctypes.sizeof(ctypes.c_ulong),
                       "message_struct_bytes": ctypes.sizeof(PassThruMessage),
                       "serial_ports": sorted(glob.glob("/dev/cu.usbmodem*")), "device_opened": False}
            if args.parameters:
                details["parameters"] = [{"pid": f"{p.pid:02X}", "name": p.name, "unit": p.unit} for p in PARAMETERS.values()]
                details["profiles"] = {name: [f"{pid:02X}" for pid in pids] for name, pids in PROFILES.items()}
            print(json.dumps(details, indent=2))
            return 0
        if args.command == "summarize":
            summary = summarize(args.path)
            print(json.dumps(summary, indent=2, ensure_ascii=False)) if args.json else _print_summary(summary)
            return 0 if summary["stop_reason"] == "completed" else 2
        if args.command == "catalog":
            from .catalog import load_catalog
            definitions = load_catalog(year=args.year)
            if args.json:
                print(json.dumps(definitions.to_dict(), indent=2, ensure_ascii=False))
            else:
                print(json.dumps(definitions.summary(), indent=2, ensure_ascii=False))
                print("Offline candidates only. Source year/debug markers do not verify this vehicle.")
                needle = args.search.casefold()
                for command in definitions.commands:
                    for signal in command.signals:
                        if needle and needle not in (signal.name + " " + signal.signal_id).casefold():
                            continue
                        print(f"{command.request_header}->{command.response_header or '?'} "
                              f"{command.request_hex} {signal.signal_id}: {signal.name} [{signal.unit}] "
                              f"({command.applicability})")
            return 0
        if not args.confirm_500k:
            parser.error(f"{args.command} requires --confirm-500k after verifying the bus; no bitrate probing is performed")
        if args.command == "coexist" and args.preset == "charging" and not args.confirm_parked_12002:
            parser.error("The charging preset requires --confirm-parked-12002")
        if args.command == "live" and args.watchdog <= args.timeout:
            parser.error("--watchdog must exceed --timeout (default 5 seconds includes driver overhead)")
        if platform.system() not in ("Darwin", "Linux"):
            parser.error("This native-long binding is reviewed for macOS/Linux bisak only")
        library = find_library(args.library)
        if library is None:
            parser.error("Reviewed J2534 library not found; use --library /absolute/path/libj2534.dylib")
        output = args.output or str(Path("evidence/can") / datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S-%fZ"))
        config = {"mode": args.command, "library": str(library), "output": output,
                  "duration": sum(comparison_metadata(args.preset)["phases"].values()) if args.command == "coexist" else args.duration,
                  "watchdog": args.watchdog, "note": args.note}
        if args.command == "live":
            config.update(profile="custom" if args.pids else args.profile, pids=args.pids or profile_pids(args.profile),
                          rate=args.rate, timeout=args.timeout)
        elif args.command == "listen":
            print("Listening without application transmissions. OpenPort firmware can still acknowledge CAN frames.", flush=True)
        else:
            config["preset"] = args.preset
            readings = "twelve ECM charging reads" if args.preset == "charging" else "four TCM ATF reads"
            print(f"Forester SJ NA MY2017: passive baseline, dual channels idle, then up to {readings}.",
                  flush=True)
        summary, output_path = capture(config)
        _print_summary(summary)
        print(f"Capture: {output_path}")
        return 0 if summary["stop_reason"] == "completed" else 2
    except (OSError, ValueError, RuntimeError) as error:
        print(f"Error: {error}", file=sys.stderr)
        return 2
