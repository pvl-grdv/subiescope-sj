#!/usr/bin/env python3
"""Verify a staged or extracted macOS app without connecting to a vehicle."""

import argparse
import csv
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import sys
import tempfile


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)


def check_snapshot_cli(binary):
    with tempfile.TemporaryDirectory(prefix="subiescope-snapshots-") as temporary:
        directory = Path(temporary) / "Diagnostic Snapshots"

        def snapshots(*args):
            return subprocess.run([str(binary), "snapshots", *args, "--directory", str(directory), "--json"],
                                  text=True, capture_output=True, timeout=15)

        listing = snapshots("list")
        require(listing.returncode == 0 and json.loads(listing.stdout) == [], "Expected an empty snapshot history")
        latest = snapshots("latest")
        require(latest.returncode != 0 and "no last diagnostic session" in latest.stderr, "Expected a missing session")
        require(not directory.exists(), "Reading snapshots created a diagnostic directory")

        saved_id = "11111111-1111-4111-8111-111111111111"
        latest_id = "22222222-2222-4222-8222-222222222222"
        report = {"id": "sample", "section": "checks", "title": "Sample check", "capturedAt": 0.125,
                  "rows": [{"label": "Example", "value": "12.5 V"}]}
        snapshot = {"id": saved_id, "vehicle": {"name": "Demo car"}, "reports": [report]}
        (directory / "Saved").mkdir(parents=True)
        (directory / "Saved" / f"{saved_id}.json").write_text(json.dumps(snapshot))
        (directory / "latest.json").write_text(json.dumps({**snapshot, "id": latest_id}))

        listing = snapshots("list")
        require(listing.returncode == 0 and [item["id"] for item in json.loads(listing.stdout)] == [saved_id],
                "Expected the saved snapshot in the history")
        for command, expected in [(("latest",), latest_id), (("show", saved_id), saved_id)]:
            result = snapshots(*command)
            require(result.returncode == 0, f"Snapshot read failed: {result.stderr}")
            body = json.loads(result.stdout)
            require(body["id"] == expected and body["reports"][0]["rows"] == report["rows"], "Incorrect snapshot")
            require(body["reports"][0]["capturedAt"] == "2001-01-01T00:00:00.125Z", "Incorrect report timestamp")
        missing = snapshots("show", latest_id)
        require(missing.returncode != 0 and "no saved snapshot" in missing.stderr, "Expected a missing saved copy")

        portable = Path(temporary) / "Workshop session.json"
        engine = {"id": "example-engine", "name": "Example engine"}
        engine_report = {**report, "id": "example", "section": "codes", "block": engine, "capturedAt": 757382400.64}
        portable.write_text(json.dumps({**snapshot, "reports": [report, engine_report]}))
        original = portable.read_bytes()

        def open_snapshot(*options):
            return subprocess.run([str(binary), "snapshots", "open", str(portable), "--json", *options],
                                  capture_output=True, text=True, timeout=15)

        index = open_snapshot("--modules")
        require(index.returncode == 0, f"Could not list snapshot modules: {index.stderr}")
        body = json.loads(index.stdout)
        require(body["snapshotID"] == saved_id and body["capturedAt"] == "2025-01-01T00:00:00.640Z" and
                {module["id"]: module["reportCount"] for module in body["modules"]} ==
                {"example-engine": 1, "unassigned": 1}, "Incorrect module summary")
        detail = open_snapshot("--module", engine["id"])
        require(detail.returncode == 0, f"Could not select a snapshot module: {detail.stderr}")
        selected, = json.loads(detail.stdout)["modules"]
        require(selected["id"] == engine["id"] and [item["id"] for item in selected["reports"]] == ["example"]
                and selected["reports"][0]["rows"] == report["rows"], "Incorrect module detail")
        require(open_snapshot("--module", "missing").returncode != 0, "An unknown module must fail")
        require(portable.read_bytes() == original, "Opening a snapshot modified its source")

        precise_reports = [{**report, "id": str(i), "capturedAt": 757382400 + fractional}
                           for i, fractional in enumerate([0.123456, 0.123456789])]
        portable.write_text(json.dumps({**snapshot, "reports": precise_reports}))
        export = open_snapshot()
        require(export.returncode == 0, f"Could not export precise report times: {export.stderr}")
        times = [item["capturedAt"] for item in json.loads(export.stdout)["reports"]]
        require(times == ["2025-01-01T00:00:00.123456Z", "2025-01-01T00:00:00.1234568Z"],
                f"Unexpected report timestamps: {times}")
        portable.write_text(export.stdout)
        reopened = open_snapshot()
        require(reopened.returncode == 0 and json.loads(reopened.stdout) == json.loads(export.stdout),
                "Report timestamps changed on re-opening the CLI export")


def check_telematics_cli(binary):
    with tempfile.TemporaryDirectory(prefix="subiescope-telematics-") as temporary:
        root = Path(temporary)
        before, after = (root / f"{name}.json" for name in ("before", "after"))
        vehicle = {"name": "Bench vehicle", "vin": "TESTVEHICLE000001"}
        block = {"id": "can-776-77E", "name": "Telematics"}

        def write(file, captured, status, car=vehicle):
            report = {"id": "dcm-factory-mode", "section": "checks", "title": "Telematics",
                      "block": block, "capturedAt": captured + 1, "rows": [{
                          "label": "Subscription", "value": str(status),
                          "measurement": {"id": "dcm.subscription-status", "value": status, "unit": "status", "measuredAt": captured}
                      }]}
            file.write_text(json.dumps({"id": "11111111-1111-4111-8111-111111111111",
                                        "vehicle": car, "reports": [report]}))

        def compare(*options):
            return subprocess.run([str(binary), "telematics", "compare", str(before), str(after), "--json", *options],
                                  capture_output=True, text=True, timeout=15)

        write(before, 10, 2)
        write(after, 200, 0)
        result = compare()
        require(result.returncode == 0, f"Could not compare telematics readings: {result.stderr}")
        comparison = json.loads(result.stdout)
        require(comparison["before"]["statusByte"] == 2 and comparison["after"]["statusByte"] == 0
                and comparison["vinMatch"] is True, "Expected the original DCM readings")
        require("sleepObservedByOperator" not in comparison and "measuredDarkCurrentMA" not in comparison,
                "The two readings alone must not imply sleep or a current measurement")
        observed = json.loads(compare("--sleep-observed", "--dark-current-ma", "21.5").stdout)
        require(observed["sleepObservedByOperator"] is True and observed["measuredDarkCurrentMA"] == 21.5,
                "Operator observations must be preserved separately")
        require(compare("--dark-current-ma", "nan").returncode != 0, "Invalid measurements must fail")
        # Imported display text can be stale or inconsistent with the measurement.
        # A valid status can also come from a partial report.
        labels = ("Factory", "Communication check", "Unsubscribed", "Subscribed", "Restricted",
                  "Normal", "eCall off", "eCall on")
        for raw, expected in [*enumerate(labels), (8, "Unknown"), (255, "Unknown")]:
            write(after, 200, raw)
            saved = json.loads(after.read_text())
            report = saved["reports"][0]
            report["rows"][0]["value"] = "Factory" if raw else "Unsubscribed"
            report["note"] = "Unavailable reads: DTCs"
            after.write_text(json.dumps(saved))
            observed = json.loads(compare().stdout)["after"]
            require(observed["status"] == expected and observed["statusByte"] == raw,
                    f"DCM status label must follow measured byte {raw}, got {observed['status']}")
            text = run(str(binary), "telematics", "compare", str(before), str(after))
            require(f"{expected} ({raw})" in text, "Text output must also use the measured status")
        require(observed.get("reportNote") == report["note"] and report["note"] in text,
                "Partial DCM reports must keep their warning in both formats")
        require("reportNote" not in comparison["after"], "Complete reports have no warning")
        write(after, 200, 0, {"name": "Bench vehicle"})
        require(json.loads(compare().stdout).get("vinMatch") is None, "Missing VIN must stay unknown")
        write(after, 200, 0, {"name": "Other vehicle", "vin": "TESTVEHICLE000002"})
        require(compare().returncode != 0, "Conflicting VINs must not be compared")
        write(after, 10, 0)
        saved = json.loads(after.read_text())
        saved["reports"][0]["capturedAt"] = 999
        after.write_text(json.dumps(saved))
        require(compare().returncode != 0, "Reopening the same reading must not count as a later result")


def check_recording_cli(binary):
    with tempfile.TemporaryDirectory(prefix="subiescope-recording-") as temporary:
        file = Path(temporary) / "Bench session.csv"
        original = b"Time (s),Engine Speed (rpm),Oil Temperature (degC)\n20,700,\n20.5,,84.5\n21,950,85\n"
        file.write_bytes(original)

        def recording(*args):
            return subprocess.run([str(binary), "recording", args[0], file.name, "--json", *args[1:]],
                                  cwd=temporary, text=True, capture_output=True, timeout=15)

        summary = recording("inspect")
        require(summary.returncode == 0, f"Could not inspect recording: {summary.stderr}")
        body = json.loads(summary.stdout)
        require(body["durationSeconds"] == 1 and body["rowCount"] == 3 and
                [(c["units"], c["present"], c["missing"]) for c in body["columns"]] ==
                [("rpm", 2, 1), ("degC", 2, 1)], "Incorrect units, duration or missing sample counts")
        selected = recording("samples", "--column", "1", "--from", "0.5", "--to", "1")
        require(selected.returncode == 0, f"Could not select recorded samples: {selected.stderr}")
        body = json.loads(selected.stdout)
        require(body["matchingRowCount"] == 2 and not body["truncated"] and
                body["samples"] == [{"timeSeconds": 0.5, "values": [None]}, {"timeSeconds": 1, "values": [950]}],
                "Recording samples lost a timestamp or filled an empty value")
        limited = recording("samples", "--limit", "1")
        require(limited.returncode == 0 and json.loads(limited.stdout)["truncated"], "Expected truncation notice")
        require(recording("samples", "--column", "3").returncode != 0, "An unknown recording column must fail")
        result = subprocess.run([str(binary), "monitor", file.name, "--compare", file.name, "--samples", "--json"],
                                cwd=temporary, text=True, capture_output=True, timeout=15)
        require(result.returncode == 0, f"Could not compare trips: {result.stderr}")
        monitor = json.loads(result.stdout)
        require(len(monitor["sharedIDs"]) == 2 and len(monitor["trips"]) == 2, "Data Monitor lost matching channels")
        speed = monitor["trips"][0]["channels"][0]
        require(speed["stats"]["gaps"] == 1 and [p["time"] for p in speed["points"]] == [0, 1],
                "Data Monitor filled a gap or moved a sample")
        require(file.read_bytes() == original, "Reading a recording modified its source")


def check_microsd_cli(binary):
    profile = Path(__file__).resolve().parents[1] / "configs/adc-only/logcfg.txt"
    with tempfile.TemporaryDirectory(prefix="subiescope-card-") as folder:
        command = [str(binary), "microsd", "prepare-adc", folder]
        subprocess.run(command, check=True, text=True, capture_output=True, timeout=15)
        config = Path(folder) / "logcfg.txt"
        require(config.read_bytes() == profile.read_bytes(), "Packaged CLI exported the wrong ADC configuration")
        existing = b"existing configuration"
        config.write_bytes(existing)
        repeat = subprocess.run(command, text=True, capture_output=True, timeout=15)
        require(repeat.returncode != 0 and config.read_bytes() == existing, "Packaged CLI replaced a configuration")


def check_can_recording_cli(binary):
    with tempfile.TemporaryDirectory(prefix="subiescope-thermal-") as folder:
        log = Path(folder) / "frames.log"

        def recording(mode, *options):
            return subprocess.run([str(binary), "recording", mode, str(log), *options], text=True,
                                  capture_output=True, timeout=15)

        def thermal(*options):
            return recording("thermal", *options)

        log.write_text("(9.000000003) op2 368#0000408200000000\n"
                       "(9.000000002) op2 149#00003F0000000000\n"
                       "(9.000000003) can1 368#0000807800000000\n"
                       "(9.000000004) op2 360#0000FFFF00000000\n"
                       "malformed line\n")
        summary = thermal("--json")
        require(summary.returncode == 0, f"Could not summarize thermal log: {summary.stderr}")
        body = json.loads(summary.stdout)
        require(body["profileID"] == "subiescope.forester-sj", "Thermal import reported an unexpected vehicle profile")
        channels = {(row["interface"], row["signal"]): row for row in body["channels"]}
        require(body["malformedLines"] == 1 and len(channels) == 6 and
                channels["op2", "CVTF_Temp"]["maximum"] == 80 and channels["can1", "CVTF_Temp"]["maximum"] == 70 and
                channels["op2", "TCM_Requested_RPM"]["minimum"] == 504, "Thermal summary mixed readings or buses")

        samples = thermal("--csv")
        require(samples.returncode == 0, f"Could not export thermal log: {samples.stderr}")
        rows = list(csv.DictReader(samples.stdout.splitlines()))
        require([row["source_line"] for row in rows] == ["2", "1", "1", "3", "3", "4"] and
                rows[0]["timestamp"] == "9.000000002" and rows[-1]["signal"] == "Cold_Shift_Request",
                "Thermal export repeated a missing reading or lost timestamp order")

        log.write_text("unsupported file contents\n")
        require(thermal().returncode != 0, "An unrecognized thermal recording must fail")
        # Distinct interfaces force multiple importer windows at the series limit.
        captures = (
            ("thermal", "368#0000008200000000", {"CVTF_Temp": 80, "AT_OIL_TEMP_Command": 0}),
            ("brakes", "0D1#00003700", {"Brake_Pedal": 55}),
        )
        for mode, frame, values in captures:
            count = 513
            log.write_text("".join(f"(1.{index:09d}) bus{index} {frame}\n" for index in range(count)))
            summary = recording(mode, "--json")
            require(summary.returncode == 0, f"Could not summarize all {mode} windows: {summary.stderr}")
            body = json.loads(summary.stdout)
            channels = {
                (row["interface"], row["signal"]): (row["samples"], row["minimum"], row["maximum"])
                for row in body["channels"]
            }
            expected = {(f"bus{index}", signal): (1, value, value)
                        for index in range(count) for signal, value in values.items()}
            duration_nanoseconds = round(body["durationSeconds"] * 1_000_000_000)
            require(body["framesRead"] == count and duration_nanoseconds == count - 1
                    and len(body["channels"]) == len(expected) and channels == expected,
                    f"Incomplete {mode} summary across windows")

            export = recording(mode, "--csv")
            require(export.returncode == 0, f"Could not export all {mode} windows: {export.stderr}")
            rows = list(csv.DictReader(export.stdout.splitlines()))
            observations = {
                (row["interface"], row["signal"]): (int(row["source_line"]), row["timestamp"], float(row["value"]))
                for row in rows
            }
            expected_observations = {
                (f"bus{index}", signal): (index + 1, f"1.{index:09d}", value)
                for index in range(count) for signal, value in values.items()
            }
            require(len(rows) == len(expected_observations) and observations == expected_observations,
                    f"Incorrect {mode} observations across windows")


def check_module_replay_cli(binary):
    with tempfile.TemporaryDirectory(prefix="subiescope-modules-") as temporary:
        folder = Path(temporary)
        frames = folder / "Bench.can.log"
        journal = folder / "Bench.events.jsonl"
        frames.write_text("(1.000000) bench 140#0102\n")
        events = [{"kind": "started"}, {"kind": "marker", "text": "Module read sets: A"},
                  {"kind": "read-set-result", "ecuFamily": "A", "readSetStatus": "identified"},
                  {"kind": "read-set-result", "ecuFamily": "A", "readSetStatus": "unsupported",
                   "diagnosticIdentifier": 15, "payload": [127, 34, 49]}]

        def inspect(path, *args):
            result = subprocess.run([str(binary), "recording", "session", str(path), "--json", *args],
                                    text=True, capture_output=True, timeout=15, check=True)
            return json.loads(result.stdout)

        for marker, state in [("Module read sets finished", "complete"),
                              ("Module read sets stopped: Cancelled", "interrupted")]:
            records = events + [{"kind": "marker", "text": marker}, {"kind": "stopped"}]
            data = "".join(json.dumps(dict(row, schemaVersion=1)) + "\n" for row in records)
            journal.write_text(data)
            summary = inspect(frames)
            require(summary["state"] == state and summary["frameCount"] == 1 and
                    summary["readStatusCounts"] == {"identified": 1, "unsupported": 1} and
                    "readResults" not in summary, "Unexpected module session summary")
            detail = inspect(journal, "--reads")
            first, second = detail.pop("readResults")
            require(detail == summary and first["ecuFamily"] == "A" and second["diagnosticIdentifier"] == 15
                    and second["payload"] == [127, 34, 49], "Missing module result or raw reply")
            require(journal.read_text() == data, "Replay modified the event journal")


def check_catalog_cli(binary):
    with tempfile.TemporaryDirectory(prefix="subiescope-catalog-") as temporary:
        folder = Path(temporary)
        profile = "Synthetic reference"
        fixture = folder / "sample.json"
        fixture.write_text(json.dumps({"schema_version": 1, "profile": profile, "ecus": [{
            "id": "100", "system": "Bench meter", "dtm": [
                {"channel_id": "7", "pid": "5", "label": "First meter", "unit": "V", "support_check_count": 2},
                {"channel_id": "8", "pid": "5", "label": "Second meter", "unit": "mV"}],
            "dtc": [{"code": "QA01", "label": "Fixture fault"}]}]}))

        def query(command, *options, source=fixture, expected_success=True):
            result = subprocess.run([str(binary), "catalog", command, "--source", str(source), "--json", *options],
                                    cwd=folder, text=True, capture_output=True, timeout=15)
            if not expected_success:
                require(result.returncode != 0 and result.stderr.strip(), f"Expected catalog error for {command} {options}")
                return
            require(result.returncode == 0, f"Catalog {command} failed: {result.stderr}")
            return json.loads(result.stdout)["rows"]

        require([row["id"] for row in query("profiles")] == [profile], "Missing exported profile")
        require([row["system"] for row in query("ecus", "--profile", profile)] == ["Bench meter"], "Wrong ECU")
        rows = query("parameters", "--ecu", "100", "--search", "meter")
        require([(r["channelID"], r["pid"], r["unit"]) for r in rows] == [("7", "5", "V"), ("8", "5", "mV")],
                "Parameter lookup lost channel identity or units")
        require(rows[0].get("exportedSupportCheckCount") == 2 and "conditions" not in rows[0],
                "Legacy support count was lost or interpreted as evaluated conditions")
        codes = query("codes", "--ecu", "100", "--search", "QA01")
        require([(r["code"], r["label"]) for r in codes] == [("QA01", "Fixture fault")], "Wrong trouble code")
        require(query("procedures", "--ecu", "100") == [], "Unexpected procedure for a synthetic profile")
        require(query("parameters", "--ecu", "100", "--search", "absent") == [], "Expected an empty search result")
        query("ecus", "--profile", "unknown", expected_success=False)
        query("parameters", "--ecu", "missing", expected_success=False)
        query("profiles", source=folder / "missing.json", expected_success=False)

        db = folder / "NA/DB"
        db.mkdir(parents=True)
        table = db / "VehicleSystem.xml"
        first = '<Vehicle Id="1" PubNo="Demo" Comment="First"><System Name="Meter"><Ecu Id="11"/></System></Vehicle>'
        other = '<Vehicle Id="2" PubNo="Demo" Comment="Other"><System Name="Sensor"><Ecu Id="12"/></System></Vehicle>'
        table.write_text(f"<VehicleSystemTable>{first}{other}</VehicleSystemTable>")
        profiles = query("profiles", source=table)
        require(len(profiles) == 2, "Expected the two test XML profiles")
        identifiers = {row["vehicleID"]: row["id"] for row in profiles}
        require(set(identifiers) == {"1", "2"}, "Catalog profiles have unexpected vehicle IDs")
        table.write_text(f"<VehicleSystemTable>{other}{first}</VehicleSystemTable>")
        for name, root in [("M_English.xml", "DiagWordsTable"), ("Component.xml", "ComponentTable"),
                           ("Parameter.xml", "ParameterTable")]:
            (db / name).write_text(f"<{root}/>")
        ecus = query("ecus", "--profile", identifiers["1"], source=db)
        require([row["id"] for row in ecus] == ["11"], "Reordering XML profiles changed the selected vehicle")


def check_macho(binary, architectures, app):
    require(binary.is_file() and os.access(binary, os.X_OK), f"Missing executable: {binary}")
    actual_archs = set(run("lipo", "-archs", str(binary)).split())
    require(actual_archs == architectures, f"Wrong architectures in {binary.name}: {actual_archs}; expected {architectures}")
    run("codesign", "--verify", "--strict", "--verbose=2", str(binary))

    load_commands = run("otool", "-l", str(binary))
    minimums = re.findall(r"\bminos\s+(\d+(?:\.\d+){0,2})", load_commands)
    require(minimums, f"Cannot determine deployment target for {binary.name}")
    for version in minimums:
        parts = tuple(map(int, version.split(".")))
        require((parts + (0, 0))[:3] <= (27, 0, 0), f"{binary.name} requires macOS {version}, above the advertised 27.0 minimum")

    # Catch accidentally shipping a dependency on the build machine or Homebrew.
    # A dylib's own install ID also appears in otool -L's output.
    for line in run("otool", "-L", str(binary)).splitlines():
        if " (compatibility version " not in line:
            continue
        dependency = line.strip().split(" (compatibility version ", 1)[0]
        if dependency.startswith(("/System/Library/", "/usr/lib/", "@rpath/libswift")):
            continue
        if dependency == f"@rpath/{binary.name}" and binary.suffix == ".dylib":
            continue
        if dependency.startswith("@loader_path/"):
            target = (binary.parent / dependency.removeprefix("@loader_path/")).resolve()
            require(target.is_relative_to(app) and target.is_file(), f"Unresolved bundled dependency: {dependency}")
            continue
        raise RuntimeError(f"Unbundled dependency in {binary.name}: {dependency}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--architectures", help="Space-separated architectures; defaults to the embedded build manifest")
    parser.add_argument("--expected-build-number", help="Expected CFBundleVersion from the CI run")
    parser.add_argument("--require-driver", action="store_true")
    parser.add_argument("--require-no-definitions", action="store_true")
    args = parser.parse_args()
    require(sys.platform == "darwin", "App signature and Mach-O verification requires macOS.")
    app = args.app.resolve()
    resources = app / "Contents/Resources"

    info_path = app / "Contents/Info.plist"
    require(info_path.is_file(), "Missing Contents/Info.plist")
    run("plutil", "-lint", str(info_path))
    with info_path.open("rb") as file:
        info = plistlib.load(file)
    for key, expected in {
        "CFBundleExecutable": "SubieScope",
        "CFBundlePackageType": "APPL",
        "LSMinimumSystemVersion": "27.0",
        "NSPrincipalClass": "NSApplication",
    }.items():
        require(info.get(key) == expected, f"Unexpected {key}: {info.get(key)!r}")
    require(info.get("CFBundleIdentifier"), "Missing bundle identifier")
    require((resources / "AppIcon.icns").is_file(), "Missing app icon")
    require((resources / "LICENSE").is_file(), "Missing application license")

    metadata = json.loads((resources / "build-info.json").read_text())
    require(metadata["version"] == info["CFBundleShortVersionString"], "Build manifest and app version differ")
    require(metadata["minimum_macos"] == info["LSMinimumSystemVersion"], "Deployment target differs from build manifest")
    require(metadata["build_number"] == info["CFBundleVersion"], "Build manifest and app build number differ")
    if args.expected_build_number is not None:
        require(info["CFBundleVersion"] == args.expected_build_number,
                f"Expected build {args.expected_build_number}, found {info['CFBundleVersion']}")
    architectures = set((args.architectures or " ".join(metadata["architectures"])).split())
    require(architectures == {"arm64"}, "Invalid architecture list")
    require(architectures == set(metadata["architectures"]), "Requested architectures differ from build manifest")
    products = metadata["executables"]
    require({"SubieScope", "subiescope-cli"} <= set(products), "App or CLI missing from executable manifest")
    require(len(products) == len(set(products)), "Duplicate executable in build manifest")
    actual_products = {path.name for path in (app / "Contents/MacOS").iterdir() if path.is_file()}
    require(actual_products == set(products), "Executable files differ from the build manifest")
    for product in products:
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", product), f"Unsafe executable name: {product}")
        check_macho(app / "Contents/MacOS" / product, architectures, app)

    bundles = metadata["resource_bundles"]
    require("SubieScope_SSMKit.bundle" in bundles, "SSMKit resources absent from the manifest")
    for name in bundles:
        require(Path(name).name == name and name.endswith(".bundle"), f"Unsafe resource bundle name: {name}")
        require((resources / name).is_dir(), f"Missing SwiftPM resource bundle: {name}")
    ssm_bundle = resources / "SubieScope_SSMKit.bundle"
    # SwiftPM's native and Xcode build systems can use different bundle layouts.
    roots = [ssm_bundle, ssm_bundle / "Contents/Resources"]
    for name in (
        "TroubleCodes/trouble_codes.json",
        "ExtendedPIDs/subaru_mode22.json",
        "Kernels/ssmk_can_tp_sh7058.bin",
        "Cars/dyno_cars.json",
        "Cars/known_ecus.json",
        "CAN/forester-sj-2017-opendbc.json",
        "CAN/source-manifest.json",
        "CAN/Upstream/_subaru_preglobal_2015.dbc",
        "CAN/Upstream/subaru_forester_2017.dbc",
        "CAN/Upstream/LICENSE.opendbc",
        "DiagnosticCandidates/forester-research.json",
        "DiagnosticCandidates/Source/manifest.json",
        "DiagnosticCandidates/LICENSE-CC-BY-SA-4.0.txt",
    ):
        require(any((root / name).is_file() for root in roots), f"Missing SSMKit resource: {name}")
    definitions = list(ssm_bundle.glob("**/Definitions/*.xml"))
    require(bool(definitions) == metadata["definitions_bundled"], "Definition files differ from build manifest")
    if args.require_no_definitions:
        require(not definitions, "RomRaider XML definitions must not be distributed in this artifact")

    bundled_driver = metadata["j2534_driver_bundled"]
    if args.require_driver:
        require(bundled_driver, "The artifact requires the bundled J2534 driver")
    if bundled_driver:
        framework_dir = app / "Contents/Frameworks"
        for name in ("libj2534.dylib", "libusb-1.0.0.dylib"):
            check_macho(framework_dir / name, architectures, app)
        third_party = resources / "ThirdParty"
        provenance = json.loads((third_party / "provenance.json").read_text())
        require(set(provenance["architectures"]) == architectures, "Driver provenance architectures differ")
        for name in ("openport-j2534/LICENSE", "openport-j2534/NOTICE", "libusb/LICENSE", "rebuild-driver.sh"):
            require((third_party / name).is_file(), f"Missing third-party notice or build script: {name}")
        for name in ("openport_j2534", "libusb"):
            dependency = provenance[name]
            source = (third_party / dependency["source_archive"]).resolve()
            require(source.is_relative_to(third_party) and source.is_file(), f"Missing corresponding source for {name}")
            require(hashlib.sha256(source.read_bytes()).hexdigest() == dependency["source_sha256"], f"Source checksum mismatch for {name}")

    run("codesign", "--verify", "--deep", "--strict", "--verbose=2", str(app))
    signature = run("codesign", "--display", "--verbose=4", str(app))
    if metadata["signing"] == "ad-hoc":
        require("Signature=adhoc" in signature, "Expected an ad-hoc application signature")

    if platform.machine() in architectures:
        # Help does not discover ports, load definitions, or connect to a car.
        # The existing CLI reports usage with exit status 1 for unknown commands.
        cli = subprocess.run([str(app / "Contents/MacOS/subiescope-cli"), "--help"], text=True, capture_output=True, timeout=15)
        require(cli.returncode in (0, 1) and "usage: subiescope-cli" in cli.stdout, f"Packaged CLI did not start: {cli.stderr}")
        check_snapshot_cli(app / "Contents/MacOS/subiescope-cli")
        check_telematics_cli(app / "Contents/MacOS/subiescope-cli")
        check_recording_cli(app / "Contents/MacOS/subiescope-cli")
        check_can_recording_cli(app / "Contents/MacOS/subiescope-cli")
        check_module_replay_cli(app / "Contents/MacOS/subiescope-cli")
        check_microsd_cli(app / "Contents/MacOS/subiescope-cli")
        check_catalog_cli(app / "Contents/MacOS/subiescope-cli")
        if bundled_driver:
            # Resolve the relocated dependency; deliberately call no PassThru API.
            library = ctypes.CDLL(str(app / "Contents/Frameworks/libj2534.dylib"))
            for symbol in (
                "PassThruOpen", "PassThruClose", "PassThruConnect", "PassThruDisconnect",
                "PassThruReadMsgs", "PassThruWriteMsgs", "PassThruStartPeriodicMsg",
                "PassThruStopPeriodicMsg", "PassThruStartMsgFilter", "PassThruStopMsgFilter",
                "PassThruSetProgrammingVoltage", "PassThruReadVersion", "PassThruGetLastError",
                "PassThruIoctl",
            ):
                require(getattr(library, symbol, None) is not None, f"Missing J2534 entry point: {symbol}")
    else:
        print("Runtime loading skipped: this Mac's architecture is not in the bundle.")
    print(f"Verified {app.name}: {', '.join(sorted(architectures))}; {len(products)} executables; J2534 bundled={bundled_driver}.")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(f"App verification failed: {error}", file=sys.stderr)
        sys.exit(1)
