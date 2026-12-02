#!/usr/bin/env python3
"""Verify the capture overlay against the 20 normal Forester logs from the DTU can-log ZIP. Offline only."""
import argparse
from bisect import bisect_left
from collections import Counter, defaultdict
import json
import math
from pathlib import Path
from statistics import median
from zipfile import ZipFile

if __package__:
    from .forester_reference_zip import verified_members
else:
    from forester_reference_zip import verified_members


def require(condition, message):
    if not condition:
        raise ValueError(message)


def nearest(times, t, limit):
    if not times:
        return None
    i = bisect_left(times, t)
    j = min(max(i - 1, 0), len(times) - 1)
    k = min(i, len(times) - 1)
    n = j if abs(times[j] - t) <= abs(times[k] - t) else k
    return n if abs(times[n] - t) <= limit else None


def fit(pairs):
    n = len(pairs)
    require(n > 1, 'Insufficient samples')
    mx = math.fsum(x for x, y in pairs) / n
    my = math.fsum(y for x, y in pairs) / n
    xx = math.fsum((x - mx)**2 for x, y in pairs)
    yy = math.fsum((y - my)**2 for x, y in pairs)
    xy = math.fsum((x - mx)*(y - my) for x, y in pairs)
    slope = xy / xx
    return {'n': n, 'r': xy / math.sqrt(xx * yy), 'slope': slope,
            'intercept': my - slope * mx, 'raw_min': min(x for x, y in pairs),
            'raw_max': max(x for x, y in pairs)}


def verify(archive, spec):
    counts = Counter()
    counters = {c['id']: [c['start_bit'], 0, 0] for c in spec['counters']}
    sums = {c['id']: [c['byte'], 0, 0] for c in spec['sums']}
    doors = [Counter() for _ in spec['doors']['fields']]
    cvt = {r['file']: r for r in spec['cvt']['rows']}
    seen_cvt = set()
    accel = {r['file']: r for r in spec['acceleration']['rows']}
    selected = {b'149', b'148', b'0D1', b'374', b'375', b'070', b'080', b'0D0'} | {k.encode() for k in counters} | {k.encode() for k in sums}
    with ZipFile(archive) as z:
        members = verified_members(z)
        require(len(members) == spec['capture']['files'], 'Wrong log inventory')
        for p, member in members.items():
            name = Path(p).stem
            t = defaultdict(list)
            v = defaultdict(list)
            with z.open(member) as stream:
                for row in stream:
                    stamp, interface, packet = row.split()
                    ident, payload = packet.split(b'#')
                    require(interface == b'can0', 'Unexpected interface')
                    counts[ident, len(payload)//2] += 1
                    if ident not in selected:
                        continue
                    sec, micros = stamp[1:-1].split(b'.')
                    data = bytes.fromhex(payload.decode('ascii'))
                    key = ident.decode('ascii')
                    if key in sums:
                        idx, _, _ = sums[key]
                        sums[key][1] += data[idx] == (sum(data)-data[idx]) % 256
                        sums[key][2] += 1
                    t[key].append(int(sec)*1000000 + int(micros))
                    v[key].append(int.from_bytes(data, 'little'))
            for key, entry in counters.items():
                if len(t[key]) < 3:
                    continue
                times, values = t[key], v[key]
                dt = [b-a for a,b in zip(times, times[1:])]
                limit = 1.5 * median(dt)
                start = entry[0]
                for i, delta in enumerate(dt):
                    if 0 < delta <= limit:
                        entry[2] += 1
                        entry[1] += (((values[i+1] >> start) & 15) - ((values[i] >> start) & 15)) % 16 == 1
            for i, ts in enumerate(t['375']):
                j = nearest(t['374'], ts, 200000)
                if j is not None:
                    for k, field in enumerate(spec['doors']['fields']):
                        a = (v['375'][i] >> field['start_bit']) & 1
                        b = (v['374'][j] >> field['reference_bit']) & 1
                        doors[k][f'{a}{b}'] += 1
            if name in cvt:
                pairs = []
                for i, ts in enumerate(t['149']):
                    j = nearest(t['148'], ts, 6000)
                    k = nearest(t['0D1'], ts, 15000)
                    if j is None or k is None:
                        continue
                    rpm = (v['148'][j] >> 16) & 32767
                    speed = (v['0D1'][k] & 65535) * .05625
                    if rpm > 500 and speed > 10:
                        pairs.append((v['149'][i] & 255, rpm/speed))
                actual = fit(pairs)
                for key, val in actual.items():
                    expected = cvt[name][key]
                    require(math.isclose(val, expected, rel_tol=1e-8, abs_tol=1e-8), f'{name} CVT {key}: {val} != {expected}')
                seen_cvt.add(name)
            if name in accel:
                for ident, start, reference in [('070', 0, 16), ('080', 32, 48)]:
                    pairs = []
                    kept = []
                    for i, ts in enumerate(t[ident]):
                        j = nearest(t['0D0'], ts, 15000)
                        if j is None:
                            continue
                        x = (v[ident][i] >> start) & 65535
                        y = (v['0D0'][j] >> reference) & 65535
                        if y >= 32768:
                            y -= 65536
                        pairs.append((x-32768, y))
                        if (x != 0 if ident == '070' else y != -32768):
                            kept.append((x-32768, y))
                    all_fit, subset_fit = fit(pairs), fit(kept)
                    expected = accel[name][ident]
                    actual = [len(pairs), all_fit['r'], len(pairs)-len(kept), subset_fit['r'], subset_fit['slope'], subset_fit['intercept']]
                    require(all(math.isclose(a,b,rel_tol=1e-8,abs_tol=1e-6) for a,b in zip(actual,expected)), f'{name} {ident}: {actual} != {expected}')
            print(f'Checked {p}', flush=True)
    require(counts == Counter({(f['id'].encode(), f['dlc']):f['count'] for f in spec['frames']}), 'ID/DLC counts differ')
    for c in spec['counters']:
        require(counters[c['id']][1:] == [c['plus_one'], c['eligible_pairs']], f"Counter mismatch {c['id']}")
    for c in spec['sums']:
        require(sums[c['id']][1:] == [c['matches'], c['total']], f"Sum mismatch {c['id']}")
    for k, field in enumerate(spec['doors']['fields']):
        require(all(doors[k][b] == field['n'+b] for b in ['00','01','10','11']), f"Door mismatch {field['label']}")
    require(seen_cvt == set(cvt), 'Missing long CVT file')
    print(f"PASS: {sum(counts.values())} frames, {len(counts)} ID/DLC pairs; {len(counters)} counters, {len(sums)} sum fields, {len(doors)} door candidates, {len(seen_cvt)} CVT files, 12 acceleration comparison files")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('--overlay', type=Path, default=Path(__file__).resolve().parents[1]/'data/protocols/forester-sj/capture-overlay.json')
    args = parser.parse_args()
    verify(args.archive, json.loads(args.overlay.read_text()))
