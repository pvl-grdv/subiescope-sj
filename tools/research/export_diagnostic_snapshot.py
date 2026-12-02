"""Export completed, labelled SubaruKit diagnostic JSONL exchanges as a portable SubieScope snapshot.

Run from the SubieScope checkout: python3 -m tools.research.export_diagnostic_snapshot --help
"""

import argparse
import json
import math
import uuid
from datetime import datetime, timezone
from pathlib import Path

from subarukit.obd import PARAMETERS

APPLE_EPOCH = datetime(2001, 1, 1, tzinfo=timezone.utc)


def hex_text(payload):
    return payload.hex(" ").upper()


def trouble_code(pair):
    value = int.from_bytes(pair, "big")
    return f"{'PCBU'[value >> 14]}{value & 0x3FFF:04X}"


def row(label, value):
    return {"label": label, "value": value}


def observations(request, reply, *, sae16=False):
    if len(reply) == 3 and reply[:2] == bytes((0x7F, request[0])):
        return [row("Negative response", f"NRC 0x{reply[2]:02X}")]
    if not reply or reply[0] != request[0] + 0x40:
        raise ValueError("response service does not match the request")
    if request[:2] == b"\x19\x02":
        if len(request) != 3 or len(reply) < 3 or reply[1] != 2 or (len(reply) - 3) % 4:
            raise ValueError("malformed DTC status report")
        rows = [row("Status availability mask", f"0x{reply[2]:02X}")]
        for i in range(3, len(reply), 4):
            raw = hex_text(reply[i:i + 3])
            code = trouble_code(reply[i + 1:i + 3]) if sae16 and reply[i] == 0 else raw
            record = row(code, f"Status 0x{reply[i + 3]:02X}")
            record["detail"] = f"Recorded DTC: {raw}"
            rows.append(record)
        return rows if len(rows) > 1 else rows + [row("Trouble codes", "No matching records")]
    states = {b"\x03": "Confirmed", b"\x07": "Pending", b"\x0A": "Permanent"}
    if request in states:
        if len(reply) < 2 or len(reply) != 2 + 2 * reply[1]:
            raise ValueError("invalid OBD CAN trouble-code count")
        return [row(trouble_code(reply[i:i+2]), states[request]) for i in range(2, len(reply), 2)] or [
            row("Trouble codes", "No codes reported")]
    if request == b"\x01\x01":
        if len(reply) != 6 or reply[1] != 1:
            raise ValueError("malformed OBD monitor status")
        return [row("MIL", "On" if reply[2] & 0x80 else "Off"), row("Confirmed code count", str(reply[2] & 0x7F))]
    if len(request) == 3 and request[0] == 2:
        if reply[1:3] != request[1:]:
            raise ValueError("freeze-frame PID or frame number does not match")
        pid, data = request[1], reply[3:]
        if pid == 2 and len(data) == 2:
            return [row("Freeze-frame trigger", trouble_code(data) if any(data) else "No stored trigger")]
        if pid in PARAMETERS and len(data) == PARAMETERS[pid].width:
            parameter = PARAMETERS[pid]
            value = int.from_bytes(data, "big") * parameter.factor + parameter.offset
            return [row(parameter.name.replace("_", " "), f"{value:.6g} {parameter.unit}")]
        if pid % 32 == 0 and len(data) == 4:
            return [row(f"Supported PID bitmap {pid:02X}", hex_text(data))]
        if pid in PARAMETERS or pid == 2 or pid % 32 == 0:
            raise ValueError("invalid freeze-frame value length")
    return [row("Recorded response", hex_text(reply))]


def read_reports(path, index, names, sae16_blocks):
    pending = None
    stop_reason = None
    reports = []
    with path.open(encoding="utf-8") as stream:
        for line_number, line in enumerate(stream, 1):
            event = json.loads(line)
            if stop_reason is not None:
                raise ValueError(f"{path}:{line_number}: unexpected event after stop")
            kind = event["event"]
            if kind == "command" and event["command"]["operation"] == "exchange":
                if pending is not None:
                    raise ValueError(f"{path}:{line_number}: exchange missing its response")
                pending = event["command"]
            elif kind == "response":
                if pending is None:
                    raise ValueError(f"{path}:{line_number}: response without a recorded exchange")
                endpoint = pending["endpoint"]
                tx, rx = endpoint["requestID"], endpoint["responseID"]
                if rx != event["reply"]["responseID"]:
                    raise ValueError(f"{path}:{line_number}: response address does not match")
                selector = f"can-{tx:X}-{rx:X}"
                if endpoint["extendedID"]:
                    selector += "-extended"
                if endpoint["baudRate"] != 500_000:
                    selector += f"-{endpoint['baudRate']}"
                request, reply = bytes(pending["payload"]), bytes(event["reply"]["payload"])
                if not request:
                    raise ValueError(f"{path}:{line_number}: empty request")
                when = datetime.fromisoformat(event["utc"].replace("Z", "+00:00"))
                if when.tzinfo is None:
                    raise ValueError(f"{path}:{line_number}: missing time zone")
                received = event["reply"].get("receivedAt", (when - APPLE_EPOCH).total_seconds())
                if type(received) not in (int, float) or not math.isfinite(received):
                    raise ValueError(f"{path}:{line_number}: invalid helper receipt timestamp")
                diagnostic = request[0] in (0x02, 0x03, 0x07, 0x0A, 0x19) or request == b"\x01\x01"
                reports.append({
                    "id": f"recording-{index}-reply-{line_number}",
                    "title": event["name"],
                    "section": "codes" if diagnostic else "modules",
                    "block": {"id": selector, "name": names.get(selector, f"CAN {tx:X} → {rx:X}")},
                    "capturedAt": received,
                    "rows": observations(request, reply, sae16=selector in sae16_blocks),
                    "note": f"{path.parent.name}/{path.name}:{line_number} · {hex_text(request)} → {hex_text(reply)}",
                })
                pending = None
            elif kind == "stop":
                stop_reason = event["reason"]
    if stop_reason != "completed" or pending is not None or not reports:
        raise ValueError(f"{path}: expected a completed run with labelled responses")
    return reports


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=Path, nargs="+", help="ordered events.jsonl files from the same vehicle")
    parser.add_argument("--vehicle", required=True)
    parser.add_argument("--block", action="append", default=[], metavar="ID=NAME", help="display name for a recorded route")
    parser.add_argument("--sae16-block", action="append", default=[], metavar="ID",
                        help="show 00-prefixed UDS codes as SAE for a route with verified DTC format")
    args = parser.parse_args()
    try:
        names = dict(item.split("=", 1) for item in args.block)
        reports = [report for i, path in enumerate(args.logs, 1) for report in read_reports(path, i, names, args.sae16_block)]
        unknown = (set(names) | set(args.sae16_block)) - {report["block"]["id"] for report in reports}
        if unknown:
            raise ValueError("named block missing from inputs: " + ", ".join(sorted(unknown)))
        snapshot = {"vehicle": {"name": args.vehicle}, "reports": reports}
        snapshot["id"] = str(uuid.uuid5(uuid.NAMESPACE_OID, json.dumps(snapshot, sort_keys=True))).upper()
        print(json.dumps(snapshot, ensure_ascii=False, indent=2))
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(1, f"Could not export snapshot: {error}\n")


if __name__ == "__main__":
    main()
