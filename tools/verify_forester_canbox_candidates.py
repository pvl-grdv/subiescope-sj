#!/usr/bin/env python3
"""Compare independent SJ CANBOX field hypotheses with original benign MY2017 logs; read-only."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
from zipfile import ZipFile

if __package__:
    from .forester_reference_zip import verified_members
else:
    from forester_reference_zip import verified_members
FIELDS = {'152': [('ACC',5,1),('IGN',6,1),('parking_brake',51,1),('runlights',58,1),('headlights',59,1)],
          '156': [('fuel_b7',56,8)], '281': [('fan',5,3),('vent',2,2),('left_temp',16,8),('right_temp',24,8),('ac',12,1),('defog',13,1),('recirc',14,1),('dual',9,1)],
          '282': [('fuel_raw',0,12),('belt',40,1)], '376': [('illum',0,8)], '6D0': [('washer',50,1)], '6D1': [('odo',0,32)]}


def analyze(archive):
    with archive.open('rb') as f:
        h = hashlib.sha256()
        for part in iter(lambda: f.read(1024*1024), b''):
            h.update(part)
    counters = {f'{ident}.{name}': Counter() for ident, fields in FIELDS.items() for name, _, _ in fields}
    long_rows = []
    speed_above_12bit = 0
    with ZipFile(archive) as z:
        for p, member in sorted(verified_members(z).items()):
            speed, odo = [], []
            with z.open(member) as stream:
                for line in stream:
                    stamp, iface, frame = line.split()
                    ident, payload = frame.split(b'#')
                    if ident not in {b'0D1',b'152',b'156',b'281',b'282',b'376',b'6D0',b'6D1'}:
                        continue
                    key = ident.decode('ascii')
                    v = int.from_bytes(bytes.fromhex(payload.decode('ascii')), 'little')
                    for label,start,width in FIELDS.get(key, []):
                        counters[f'{key}.{label}'][(v >> start) & ((1 << width)-1)] += 1
                    if key in ('0D1','6D1'):
                        sec, us = stamp[1:-1].split(b'.')
                        t = int(sec)*1000000+int(us)
                        if key == '0D1':
                            raw = v & 65535
                            speed_above_12bit += raw > 4095
                            speed.append((t,raw*.05625))
                        else:
                            odo.append((t,v & 0xffffffff))
            name = Path(p).stem
            if name.startswith(('attack-free-','extra-attack-free-')):
                start,end = odo[0][0],odo[-1][0]
                samples = [(t,v) for t,v in speed if start<=t<=end]
                distance = sum((b[0]-a[0])*(a[1]+b[1])*.5/3600000000 for a,b in zip(samples,samples[1:]))
                long_rows.append({'file':name,'odometer_steps':odo[-1][1]-odo[0][1], 'distance_km':round(distance,6),'negative_steps':sum(b[1]<a[1] for a,b in zip(odo,odo[1:]))})
    total_steps = sum(x['odometer_steps'] for x in long_rows)
    total_dist = sum(x['distance_km'] for x in long_rows)
    return {'archive_sha256':h.hexdigest(),'fields':{k:{'count':sum(v.values()),'min':min(v),'max':max(v),'distinct':len(v),'values':dict(sorted(v.items())) if len(v)<=16 else None} for k,v in counters.items()},'fuel_282_raw_above_767':sum(n for x,n in counters['282.fuel_raw'].items() if x>767),'speed_raw_above_4095':speed_above_12bit,'long_logs':long_rows,'total_steps':total_steps,'integrated_speed_km':round(total_dist,6),'km_per_odometer_step':round(total_dist/total_steps,9),'distance_if_tenths_mile_km':round(total_steps*.1609344,6)}

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive',type=Path)
    args = parser.parse_args()
    print(json.dumps(analyze(args.archive),indent=2,sort_keys=True))
