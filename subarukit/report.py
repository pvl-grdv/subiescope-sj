"""Offline, streaming summaries of SubaruKit event logs."""
# SPDX-License-Identifier: GPL-3.0-or-later
from collections import Counter, defaultdict
import json
import math
from pathlib import Path
from statistics import median

from .coexist import CHARGING_PHASES, CHARGING_WATCH_IDS, PHASES, WATCH_IDS
from .listen import raw_frame


def _valid_event(event, fallback_time):
    if not isinstance(event, dict) or not isinstance(event.get("event"), str):
        raise ValueError("Event must be an object with a string event name")
    stamp = float(event.get("elapsed_s", fallback_time))
    if not math.isfinite(stamp) or stamp < 0:
        raise ValueError("Invalid event time")
    kind = event["event"]
    if kind == "sample":
        for field in ("pid", "name", "unit"):
            if not isinstance(event.get(field), str):
                raise ValueError(f"Invalid sample {field}")
        for field in ("elapsed_s", "value", "latency_ms"):
            value = event[field]
            if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
                raise ValueError(f"Invalid sample {field}")
        if event["latency_ms"] < 0:
            raise ValueError("Invalid sample latency")
    elif kind == "session_end" and not isinstance(event.get("reason"), str):
        raise ValueError("Invalid completion record")
    return kind, stamp


def _stats(values):
    if not values:
        return {"median_ms": None, "p95_ms": None, "max_ms": None}
    ordered = sorted(values)
    return {"median_ms": median(ordered), "p95_ms": ordered[max(0, math.ceil(len(ordered) * .95) - 1)],
            "max_ms": ordered[-1]}


def summarize(path: str | Path) -> dict:
    path = Path(path)
    if path.is_dir():
        path = path / "events.jsonl"
    counts = Counter()
    samples = defaultdict(list)
    latencies = []
    poll_start = poll_end = last_good = None
    first_sample = last_sample = None
    max_sample_gap = 0
    last_api = None
    last_driver_error = None
    reason = "incomplete"
    elapsed = 0.0
    errors = []
    live_requests = 0
    bad_lines = 0
    session = None
    can_ids = Counter()
    excluded_rx = 0
    phase = None
    comparison = {}
    phases = PHASES
    watched_ids = WATCH_IDS
    timestamps = defaultdict(list)
    with path.open(encoding="utf-8") as stream:
        for number, line in enumerate(stream, 1):
            try:
                event = json.loads(line)
                kind, stamp = _valid_event(event, elapsed)
            except (ValueError, TypeError, KeyError):
                bad_lines += 1
                errors.append(f"Unreadable event line {number}; possible interrupted write")
                continue
            elapsed = max(elapsed, stamp)
            counts[kind] += 1
            if kind == "session":
                session = event
                if event.get("comparison_preset") == "charging":
                    phases, watched_ids = CHARGING_PHASES, CHARGING_WATCH_IDS
            elif kind == "phase" and session and session.get("mode") == "coexist" and event.get("name") in phases:
                phase = event["name"]
                comparison[phase] = {"frames": 0, "completed": False}
            elif kind == "phase_end" and phase and event.get("name") == phase:
                comparison[phase]["completed"] = True
                phase = None
            elif kind == "rx" and session and session.get("mode") in ("listen", "coexist"):
                try:
                    frame = raw_frame(event)
                    if phase and frame is not None and frame[0] in watched_ids:
                        timestamp = event["timestamp_us"]
                        if type(timestamp) is not int or timestamp < 0:
                            raise ValueError("Invalid adapter timestamp")
                        timestamps[phase, frame[0]].append(timestamp)
                except (ValueError, KeyError, TypeError):
                    bad_lines += 1
                    errors.append(f"Malformed raw receive event on line {number}")
                    continue
                if frame is not None:
                    identifier, _ = frame
                    can_ids[identifier] += 1
                    last_good = stamp
                    if phase is not None:
                        comparison[phase]["frames"] += 1
                else:
                    excluded_rx += 1
            elif kind == "api_begin":
                last_api = event.get("api")
            elif kind == "driver_diagnostic" and event.get("code") not in (0, 9, 16):
                last_driver_error = {key: event.get(key) for key in ("api", "code", "description")}
            elif kind == "request" and event.get("phase") == "live":
                live_requests += 1
            elif kind == "poll_start":
                poll_start = stamp
            elif kind == "poll_end":
                poll_end = stamp
            elif kind == "sample":
                samples[event["pid"]].append(event)
                latencies.append(event["latency_ms"])
                last_good = stamp
                if first_sample is None:
                    first_sample = stamp
                if last_sample is not None:
                    max_sample_gap = max(max_sample_gap, stamp - last_sample)
                last_sample = stamp
            elif kind == "error":
                errors.append(event.get("message", "Unknown worker error"))
            elif kind == "session_end":
                reason = event["reason"]
    if bad_lines and reason == "completed":
        reason = "damaged_log"
    exposure = max(0, (poll_end if poll_end is not None else elapsed) - poll_start) if poll_start is not None else 0
    parameters = {}
    for pid, values in sorted(samples.items()):
        times = [v["elapsed_s"] for v in values]
        gaps = [b - a for a, b in zip(times, times[1:])]
        parameters[pid] = {"name": values[0]["name"], "unit": values[0]["unit"], "samples": len(values),
                           "rate_hz": len(values) / exposure if exposure else 0,
                           "max_gap_s": max(gaps) if gaps else None,
                           "age_at_end_s": elapsed - times[-1], "last_value": values[-1]["value"],
                           "latency": _stats([v["latency_ms"] for v in values])}
    summary = {"stop_reason": reason, "elapsed_s": elapsed, "poll_duration_s": exposure,
            "requests": counts["request"], "measurement_requests": live_requests,
            "valid_samples": counts["sample"], "aggregate_hz": counts["sample"] / exposure if exposure else 0,
            "indications": counts["indication"], "ignored_messages": counts["ignored_message"] + counts["unsolicited"],
            "response_timeouts": counts["response_timeout"], "negative_responses": counts["negative_response"],
            "buffer_overflows": counts["buffer_overflow"], "last_api": last_api,
            "last_driver_error": last_driver_error,
            "last_good_elapsed_s": last_good, "last_good_age_s": elapsed - last_good if last_good is not None else None,
            "max_sample_gap_s": max_sample_gap if counts["sample"] > 1 else None,
            "latency": _stats(latencies), "parameters": parameters, "errors": errors, "bad_log_lines": bad_lines,
            "session": session}
    if session and session.get("mode") in ("listen", "coexist"):
        summary.update(received_frames=sum(can_ids.values()), can_ids=dict(sorted(can_ids.items())),
                       excluded_receive_events=excluded_rx)
    if session and session.get("mode") == "coexist":
        if session.get("comparison_preset") == "charging":
            summary["comparison_preset"] = "charging"
        for name, phase_result in comparison.items():
            streams = {}
            for identifier in watched_ids:
                times = timestamps[name, identifier]
                deltas = [b - a for a, b in zip(times, times[1:])]
                backwards = sum(delta < 0 for delta in deltas)
                gaps = [delta / 1000 for delta in deltas if delta >= 0]
                span = sum(deltas)
                streams[identifier] = {"count": len(times), "timestamp_reversals": backwards,
                                       "rate_hz": len(deltas) * 1_000_000 / span if span > 0 and not backwards else None,
                                       "gaps": _stats(gaps)}
            phase_result["streams"] = streams
        summary["comparison"] = comparison
    return summary
