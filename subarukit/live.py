"""A parent-owned journal and a killable native-driver subprocess."""
# SPDX-License-Identifier: GPL-3.0-or-later
from contextlib import ExitStack
import csv
from datetime import datetime, timezone
import hashlib
import json
import multiprocessing as mp
import os
from pathlib import Path
import platform
import signal
import sys
import time

from . import __version__, coexist
from .j2534 import J2534, UPSTREAM_COMMIT
from .listen import raw_frame, receive_frames
from .polling import Cancelled, Poller, check_voltage
from .report import summarize


def sha256_file(path: str | Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _worker(config, sender, stop):
    # Ctrl-C belongs to the supervisor; it can kill an unresponsive native call.
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    try:
        import resource
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    except (ImportError, OSError, ValueError):
        pass

    def emit(event, **fields):
        sender.send({"event": event, "t_monotonic": time.monotonic(), **fields})

    def check_cancel():
        if stop.is_set():
            raise Cancelled()

    output = Path(config["output"])
    os.environ["OPENPORT_LOG"] = str(output / "driver.log")
    os.environ["OPENPORT_LOG_HEX"] = "1"
    os.environ["OPENPORT_RECORD"] = str(output / "driver-record.txt")
    reason = "completed"
    driver = None
    try:
        emit("phase", name="load_driver")
        driver = J2534(config["library"], emit)
        check_cancel()
        driver.open()
        check_cancel()
        versions = driver.version()
        emit("driver_version", **versions)
        if versions["library"] != "openport-j2534 0.5.0" or versions["api"] != "04.04":
            raise RuntimeError("This binding is reviewed only for openport-j2534 0.5.0 / API 04.04")
        check_cancel()
        check_voltage(driver, emit)
        check_cancel()
        if config.get("mode") == "coexist":
            coexist.capture_comparison(driver, emit, stop, preset=config.get("preset", "atf"))
        elif config.get("mode") == "listen":
            driver.connect_listener()
            receive_frames(driver, emit, stop, config["duration"])
        else:
            driver.connect()
            poller = Poller(driver, emit, stop, config["rate"], config["timeout"])
            poller.capture(config["pids"], config["duration"])
    except Cancelled:
        reason = "interrupted"
    except Exception as error:
        reason = "error"
        emit("error", message=f"{type(error).__name__}: {error}")
    # Explicit Close synchronizes/reset channels upstream. Do not call it after
    # an unexplained error; preserve evidence and let OS release process handles.
    if reason in ("completed", "interrupted") and driver is not None:
        try:
            driver.close()
        except Exception as error:
            reason = "error"
            emit("error", message=f"Shutdown failed: {type(error).__name__}: {error}")
    emit("worker_done", reason=reason)
    sender.close()


def capture(config: dict) -> tuple[dict, Path]:
    output = Path(config["output"]).expanduser().resolve()
    output.mkdir(parents=True, exist_ok=False)
    config = {**config, "output": str(output)}
    started = time.monotonic()
    context = mp.get_context("spawn")
    reader, sender = context.Pipe(duplex=False)
    stop = context.Event()
    process = context.Process(target=_worker, args=(config, sender, stop), name="subarukit-driver")
    reason = None
    pending_api = None
    pending_since = None
    last_activity = started
    cancel_at = None
    mixed = config.get("mode") == "coexist"
    listening = mixed or config.get("mode") == "listen"
    metadata = {"toolkit_version": __version__, "platform": platform.platform(),
                "machine": platform.machine(), "python": sys.version.split()[0],
                "library_path": config["library"], "library_sha256": sha256_file(config["library"]),
                "reviewed_upstream_commit": UPSTREAM_COMMIT, "note": config.get("note", ""),
                "transport_env": {k: v for k, v in os.environ.items() if k == "OPENPORT_DEVICE"},
                "duration_s": config["duration"], "watchdog_s": config["watchdog"]}
    if listening:
        metadata.update(mode=config["mode"], bus={"protocol": "CAN", "bitrate": 500000,
                        "id_widths": [11, 29], "filter": "PASS_FILTER", "flow_control": False,
                        "application_transmit": False, "hardware_silence_guaranteed": False})
        if mixed:
            metadata.update(coexist.comparison_metadata(config.get("preset", "atf")))
    else:
        metadata.update(profile=config["profile"], requested_pids=[f"{p:02X}" for p in config["pids"]],
                        rate_limit_hz_total=config["rate"], ecu_timeout_s=config["timeout"],
                        bus={"protocol": "ISO15765", "bitrate": 500000, "request": "7E0", "response": "7E8"})
    data_path = output / ("frames.log" if listening else "samples.csv")
    with (output / "events.jsonl").open("x", encoding="utf-8", buffering=1) as journal, \
            data_path.open("x", encoding="utf-8", newline="", buffering=1) as datafile, ExitStack() as stack:
        if not listening or mixed:
            sample_file = stack.enter_context(
                (output / "samples.csv").open("x", encoding="utf-8", newline="", buffering=1)
            ) if mixed else datafile
            fields = ["utc", "elapsed_s", "pid", "name", "value", "unit", "latency_ms", "sequence", "payload"]
            if mixed and config.get("preset") == "charging":
                fields += ["request_id", "response_id", "tx_adapter_timestamp_us", "adapter_timestamp_us"]
            writer = csv.DictWriter(sample_file, fieldnames=fields, extrasaction="ignore")
            writer.writeheader()

        def record(event):
            stamp = event.get("t_monotonic", time.monotonic())
            event = {**event, "t_monotonic": stamp, "elapsed_s": stamp - started,
                     "utc": datetime.now(timezone.utc).isoformat(timespec="milliseconds")}
            journal.write(json.dumps(event, ensure_ascii=False, allow_nan=False) + "\n")
            journal.flush()
            if listening and event["event"] == "rx":
                frame = raw_frame(event)
                if frame is not None:
                    seconds, micros = divmod(event["timestamp_us"], 1_000_000)
                    datafile.write(f"({seconds}.{micros:06d}) op2 {frame[0]}#{frame[1]}\n")
            elif event["event"] == "sample":
                writer.writerow(event)
                sample_file.flush()
                print(f"{event['elapsed_s']:7.2f}s  {event['name']:28s} "
                      f"{event['value']:9.3f} {event['unit']:6s}  {event['latency_ms']:6.1f} ms", flush=True)
            return event

        record({"event": "session", **metadata})
        try:
            process.start()
            sender.close()
            while True:
                try:
                    if reader.poll(0.05):
                        try:
                            event = reader.recv()
                        except EOFError:
                            if reason is None:
                                reason = "worker_crash"
                                record({"event": "error", "message": "Worker exited without completion; last API retained"})
                            break
                        record(event)
                        last_activity = time.monotonic()
                        if event["event"] == "api_begin":
                            pending_api, pending_since = event["api"], event["t_monotonic"]
                        elif event["event"] == "api_end":
                            pending_api = pending_since = None
                        elif event["event"] == "worker_done":
                            reason = event["reason"]
                    elif not process.is_alive():
                        if reason is None:
                            reason = "worker_crash"
                            record({"event": "error", "message": f"Worker exit {process.exitcode}; last API retained"})
                        break
                    now = time.monotonic()
                    anchor = pending_since if pending_since is not None else last_activity
                    if now - anchor > config["watchdog"] or (cancel_at is not None and now - cancel_at > config["watchdog"]):
                        reason = "watchdog"
                        record({"event": "watchdog", "last_api": pending_api, "stalled_s": now - anchor})
                        break
                except KeyboardInterrupt:
                    if cancel_at is not None:
                        reason = "interrupted_forced"
                        record({"event": "cancel_forced"})
                        break
                    cancel_at = time.monotonic()
                    record({"event": "cancel_requested"})
                    stop.set()
        finally:
            stop.set()
            if process.pid is not None:
                if reason in ("watchdog", "worker_crash", "interrupted_forced", None) and process.is_alive():
                    process.terminate()
                process.join(0.5)
                if process.is_alive():
                    process.kill()
                    process.join(0.5)
            reader.close()
            sender.close()
            record({"event": "session_end", "reason": reason or "supervisor_error",
                    "worker_exit_code": process.exitcode, "last_api_pending": pending_api})
    summary = summarize(output)
    (output / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return summary, output
