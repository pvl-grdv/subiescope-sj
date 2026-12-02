"""Find short, physically addressed CVT read exchanges in an existing classic candump log.

The two candidate routes and read identifiers come from cvt-validation.md.
Rows contain observed bytes and line numbers, independent of physical scaling.
"""
import argparse
import csv
from pathlib import Path
import sys

if __package__:
    from .analyze_forester_corpus import InvalidRow, parse_row
else:
    from analyze_forester_corpus import InvalidRow, parse_row


# Both catalogs cover multiple vehicle variants. Match only their published routes.
ROUTES = {
    0x7E1: (0x7E9, {0x1017, 0x1045, 0x1065, 0x1067, 0x300E, 0x30D0, 0x30DA, 0x30F8}),
    0x7A3: (0x7AB, {0x10C8, 0x10C9, 0x10CB, 0x10D2, 0x1138, 0x113A, 0x113B,
                     0x113C, 0x113E, 0x1146}),
}
REPLY_IDS = {reply for reply, _ in ROUTES.values()}
COLUMNS = ("interface", "request_line", "reply_line", "request_id", "reply_id",
           "request_payload", "reply_payload", "delay_us", "result")


def single_frame(data):
    if data and 1 <= data[0] <= len(data) - 1:
        return data[1:1 + data[0]]
    return b""


def read_pairs(stream, path):
    pending = {}
    previous = {}
    ambiguous_until = {}
    for line, raw in enumerate(stream, 1):
        try:
            frame = parse_row(raw, path, line)
        except InvalidRow as exc:
            raise ValueError(f"{path}:{line}: {exc}") from exc
        if frame is None:
            continue
        bus, timestamp = frame.interface, frame.timestamp_us
        route = frame.arbitration_id
        if timestamp < previous.get(bus, timestamp):
            for reply in REPLY_IDS:
                pending.pop((bus, reply), None)
                ambiguous_until.pop((bus, reply), None)
        previous[bus] = timestamp
        if frame.frame_format != "standard":
            continue
        if route == 0x7DF:
            for reply in REPLY_IDS:
                pending.pop((bus, reply), None)
                ambiguous_until[bus, reply] = timestamp + 1_000_000
            continue
        data = single_frame(frame.payload)
        if route in ROUTES:
            reply, _ = ROUTES[route]
            older = pending.pop((bus, reply), None)
            if ((older is not None and timestamp - older[0].timestamp_us <= 1_000_000)
                    or timestamp <= ambiguous_until.get((bus, reply), -1)):
                ambiguous_until[bus, reply] = timestamp + 1_000_000
            pending[bus, reply] = (frame, data)
            continue
        if route not in REPLY_IDS or timestamp <= ambiguous_until.get((bus, route), -1):
            continue
        exchange = pending.pop((bus, route), None)
        if exchange is None:
            continue
        request, query = exchange
        delay = timestamp - request.timestamp_us
        if (not 0 <= delay <= 1_000_000 or len(query) != 3 or query[0] != 0x22
                or int.from_bytes(query[1:], "big") not in ROUTES[request.arbitration_id][1]):
            continue
        if data.startswith(b"\x62" + query[1:]) and len(data) > 3:
            result = "positive"
        elif len(data) == 3 and data[:2] == b"\x7f\x22":
            result = "negative"
            if data[2] == 0x78:
                result = "response_pending"
                pending[bus, route] = exchange
        else:
            continue
        yield (bus, request.line_number, line, f"{request.arbitration_id:03X}", f"{route:03X}",
               query.hex().upper(), data.hex().upper(), delay, result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    args = parser.parse_args()
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(COLUMNS)
    count = 0
    try:
        with args.log.open("rb") as source:
            for row in read_pairs(source, args.log):
                writer.writerow(row)
                count += 1
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{exc}\n")
    print(f"Time-correlated response frames: {count}", file=sys.stderr)


if __name__ == "__main__":
    main()
