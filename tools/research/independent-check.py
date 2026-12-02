#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Independent raw candump observations; no semantic validation or DBC changes."""
from pathlib import Path
from collections import Counter, defaultdict
import re, json, sys, hashlib, bisect, statistics, argparse
from decimal import Decimal

parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--root',type=Path,required=True,help='Directory containing original candump files; relative names are preserved.')
parser.add_argument('--dbc',type=Path,required=True,help='Pinned Forester 2017 generated DBC.')
parser.add_argument('--output',type=Path,required=True,help='Output directory for independent-checks.json and observed-frames.json.')
args=parser.parse_args()
ROOT=args.root.absolute()
FRAME=re.compile(r'^\((\d+\.\d{1,6})\) (\S+) ([0-9A-Fa-f]+)#([0-9A-Fa-f]*)$')
DBC=args.dbc
dbc={int(a):(n,int(d)) for a,n,d in re.findall(r'^BO_ (\d+) (\w+): (\d+)',DBC.read_text(),re.M)}
def signed(x,n): return x-(1<<n) if x&(1<<(n-1)) else x
def timestamp_us(timestamp):
    seconds,fraction=timestamp.split('.')
    return int(seconds)*1000000+int(fraction.ljust(6,'0'))
def nearest_index(times_us,target_us):
    """Select within 30,000 us; equidistant references choose the earlier time."""
    at=bisect.bisect_left(times_us,target_us)
    candidates=[k for k in (at-1,at) if 0<=k<len(times_us)]
    if not candidates:return None
    selected=min(candidates,key=lambda k:(abs(times_us[k]-target_us),times_us[k],k))
    return selected if abs(times_us[selected]-target_us)<=30000 else None
def reject_symlink_path(path):
    for candidate in (path,*path.parents):
        if candidate.is_symlink():
            raise ValueError(f'symlink source not permitted: {candidate}')
def benign_sources(root):
    reject_symlink_path(root)
    if not root.is_dir():raise ValueError(f'input root is not a directory: {root}')
    paths=[]
    for name in ('attack-free','extra-attack-free'):
        folder=root/name
        reject_symlink_path(folder)
        if not folder.exists():continue
        if not folder.is_dir():raise ValueError(f'input folder is not a directory: {folder}')
        for path in folder.rglob('*'):
            reject_symlink_path(path)
            if path.suffix=='.log':
                if not path.is_file():raise ValueError(f'input is not a regular file: {path}')
                paths.append(path)
    if not paths:raise ValueError('no .log inputs found under attack-free/ or extra-attack-free/')
    return sorted(paths)
def record(e):
    t,ts,ln,h,b=e
    return {'line':ln,'timestamp':ts,'timestamp_us':t,'payload':h}
def stats(vals):
    vals=sorted(vals)
    if not vals:return {}
    return {'n':len(vals),'min':vals[0],'max':vals[-1],'median':statistics.median(vals),'mean':statistics.mean(vals)}
def pearson(xs,ys):
    n=len(xs)
    if not n or min(xs)==max(xs) or min(ys)==max(ys):return None
    mx=statistics.mean(xs); my=statistics.mean(ys)
    dx=[x-mx for x in xs];dy=[y-my for y in ys]
    return sum(x*y for x,y in zip(dx,dy))/(sum(x*x for x in dx)*sum(y*y for y in dy))**.5
def fit(xs,ys):
    if not xs or min(xs)==max(xs):return None
    mx=statistics.mean(xs);my=statistics.mean(ys)
    v=sum((x-mx)**2 for x in xs)
    slope=sum((x-mx)*(y-my) for x,y in zip(xs,ys))/v
    intercept=my-slope*mx
    residual=[y-intercept-slope*x for x,y in zip(xs,ys)]
    return {'slope':slope,'intercept':intercept,'residual_rms':(sum(x*x for x in residual)/len(residual))**.5}
def process(path):
    selected=defaultdict(list); ids=Counter();dlc=defaultdict(Counter);interfaces=Counter()
    first_frames={}; variety=defaultdict(set); varied_examples=defaultdict(list)
    gears=Counter();transition=[];bad=[];rows=0;prior_t=None;backwards=0;first=None;last=None;first_us=None;sha=hashlib.sha256()
    with path.open('rb') as src:
      for ln,line in enumerate(src,1):
        sha.update(line);s=line.decode().rstrip('\r\n');m=FRAME.fullmatch(s)
        if not m or len(m[4])%2:bad.append({'line':ln,'raw':s});continue
        ts,iface,hs,h=m.groups();t=timestamp_us(ts);i=int(hs,16);b=bytes.fromhex(h);rows+=1
        if first is None:first=ts;first_us=t
        if prior_t is not None and t<prior_t:backwards+=1
        prior_t=t;last=ts;ids[i]+=1;dlc[i][len(b)]+=1;interfaces[iface]+=1
        first_frames.setdefault(i,{'line':ln,'timestamp':ts,'timestamp_us':t,'interface':iface,'id':hs,'payload':h})
        if i in (329,866) and path.name=='drive.log':
            if h not in variety[i] and len(varied_examples[i])<2:
                varied_examples[i].append({'line':ln,'timestamp':ts,'timestamp_us':t,'interface':iface,'id':hs,'payload':h})
            variety[i].add(h)
        if i in (2,208,328,881):selected[i].append((t,ts,ln,h,b))
        if i==328 and len(b)>=7:
            gear=(b[6]&15,b[6]>>4);gears[gear]+=1
            if not transition or transition[-1]['Gear']!=gear[0] or transition[-1]['Gear_2']!=gear[1]:
                transition.append({'line':ln,'timestamp':ts,'payload':h,'Gear':gear[0],'Gear_2':gear[1]})
    if bad:raise ValueError(f'{path}: invalid record at line {bad[0]["line"]}; timestamps require 1-6 fractional digits')
    if not rows:raise ValueError(f'{path}: no valid frames')
    duration_us=prior_t-first_us
    out={'file':str(path.relative_to(ROOT)),'bytes':path.stat().st_size,'sha256':sha.hexdigest(),
      'frames':rows,'invalid_lines':bad,'interfaces':dict(interfaces),'first':first,'last':last,
      'duration_seconds':f'{Decimal(duration_us)/1000000:.6f}','duration_us':duration_us,'backwards':backwards,
      'ids':{f'{i:03X}':{'n':n,'dlc':dict(dlc[i])} for i,n in sorted(ids.items())},
      'dbc_missing':[f'{i:03X}' for i in sorted(set(dbc)-ids.keys())],
      'unknown_ids':[f'{i:03X}' for i in sorted(ids.keys()-set(dbc))],
      'dbc_matching':sum(n for i in ids if i in dbc for d,n in dlc[i].items() if d==dbc[i][1]),
      'dbc_mismatching':sum(n for i in ids if i in dbc for d,n in dlc[i].items() if d!=dbc[i][1]),
      'gear_counts':{f'{a},{b}':n for (a,b),n in sorted(gears.items())},'gear_transitions':transition}
    angles={2:[(e,int.from_bytes(e[4][:2],'big',signed=True)*.1) for e in selected[2]],
      208:[(e,int.from_bytes(e[4][:2],'little',signed=True)*-.1) for e in selected[208]],
      881:[(e,int.from_bytes(e[4][5:7],'little',signed=True)*-.033) for e in selected[881]]}
    out['angles']={f'{i:03X}':stats([v for e,v in es]) for i,es in angles.items()}
    es=angles[881]
    out['angles']['371'].update({'outside_600':sum(abs(v)>600 for e,v in es),
      'raw_8000_count':sum(e[4][5:7]==b'\x00\x80' for e,v in es),
      'without_raw_8000':stats([v for e,v in es if e[4][5:7]!=b'\x00\x80']),
      'extreme_examples':[dict(record(e),decoded=v) for e,v in sorted(es,key=lambda z:z[1])[:3]+sorted(es,key=lambda z:-z[1])[:3]],
      'first_outside':[dict(record(e),decoded=v) for e,v in es if abs(v)>600][:8],
      'byte6_counts':dict(sorted(Counter(e[4][6] for e,v in es).items())),
      'byte6_upper_nibble':dict(sorted(Counter(e[4][6]>>4 for e,v in es).items())),
      'byte7_counts':dict(sorted(Counter(e[4][7] for e,v in es).items()))})
    align={}
    for i,j in [(2,208),(2,881),(208,881)]:
      ref=angles[i];targets=angles[j];ts=[e[0] for e,v in ref];pairs=[];diff=[];lags=[];sx=[];sy=[];clean_sx=[];clean_sy=[];residual=[]
      for e,v in targets:
        n=nearest_index(ts,e[0])
        if n is None:continue
        a,va=ref[n];lag=e[0]-a[0]
        sx.append(va);sy.append(v);lags.append(abs(lag));diff.append(v-va)
        if j!=881 or e[4][5:7]!=b'\x00\x80':clean_sx.append(va);clean_sy.append(v)
        if len(pairs)<3 or (abs(v)>600 and len(pairs)<10):pairs.append({'ref':dict(record(a),decoded=va),'target':dict(record(e),decoded=v),'lag_us':lag,'lag_s':lag/1000000})
      align[f'{i:03X}_{j:03X}']={'n':len(sx),'correlation':pearson(sx,sy),'least_squares':fit(sx,sy),'absolute_lag':stats([lag/1000000 for lag in lags]),'absolute_lag_us':stats(lags),'difference':stats(diff),'examples':pairs,
        'without_target_371_raw_8000':{'n':len(clean_sx),'correlation':pearson(clean_sx,clean_sy),'least_squares':fit(clean_sx,clean_sy)}}
    out['angle_nearest_30ms']=align
    # Nonsemantic raw-byte cadence checks: not a counter definition.
    e371=selected[881]
    for byte in (5,6,7):
      for name,fn in [('whole',lambda x:x),('hi',lambda x:x>>4),('lo',lambda x:x&15)]:
        seq=[fn(e[4][byte]) for e in e371];mod=256 if name=='whole' else 16
        out.setdefault('371_byte_step_distributions',{})[f'b{byte}_{name}']=dict(sorted(Counter((b-a)%mod for a,b in zip(seq,seq[1:])).items()))
    out['payload_variety_selected']={f'{i:03X}':len(v) for i,v in variety.items()}
    fixtures=[]
    def add_fixture(label,r):
        fixtures.append(dict(r,label=label,file=out['file'],file_sha256=out['sha256']))
    if 'drive modes' in path.parts and 328 in first_frames:
        add_fixture('first labeled-mode 0x148',first_frames[328])
    if path.name=='drive.log':
        for i in (209,211,336):
            if i in first_frames:add_fixture('observed payload length',first_frames[i])
        for i,rs in varied_examples.items():
            for r in rs:add_fixture('opaque source-named message varies',r)
    chosen=[]
    indices=[k for k,(e,v) in enumerate(es) if e[4][5:7]==b'\x00\x80']
    if indices:
        chosen=[('first raw 0x8000',indices[0]),('last raw 0x8000',indices[-1])]
        if indices[-1]+1<len(es):chosen.append(('following raw value',indices[-1]+1))
    elif path.name in ('attack-free-3.log','extra-attack-free-8.log') and es:
        violations=[k for k,(e,v) in enumerate(es) if abs(v)>600]
        if violations:
            k=violations[0]
            if k>0:chosen.append(('before first range violation',k-1))
            chosen.append(('first range violation',k))
            if k+1<len(es):chosen.append(('after first range violation',k+1))
        chosen.extend([('minimum scaled',min(range(len(es)),key=lambda k:es[k][1])),('maximum scaled',max(range(len(es)),key=lambda k:es[k][1]))])
    times={i:[e[0] for e,v in rs] for i,rs in angles.items()}
    for label,k in chosen:
        e,v=es[k]
        add_fixture(label,dict(record(e),interface=next(iter(interfaces)),id='371',source_scaled=v))
        for i in (2,208):
            j=nearest_index(times[i],e[0])
            if j is None:continue
            near,nv=angles[i][j];delta_us=near[0]-e[0]
            add_fixture('nearest to '+label,dict(record(near),interface=next(iter(interfaces)),id=f'{i:03X}',source_scaled=nv,reference_371_line=e[2],dt_from_371_us=delta_us,dt_from_371_s=delta_us/1000000))
    out['_fixtures']=fixtures
    return out

try:paths=benign_sources(ROOT)
except (OSError,ValueError) as error:parser.error(str(error))
out=[];fixtures=[]
for p in paths:
    try:d=process(p)
    except (OSError,ValueError) as error:parser.error(str(error))
    fixtures.extend(d.pop('_fixtures'));out.append(d)
    print(d['file'],d['frames'],d['angles']['371'].get('outside_600'),file=sys.stderr,flush=True)
    d['gear_transition_count']=len(d.pop('gear_transitions'))
    for a in d['angle_nearest_30ms'].values():a.pop('examples',None)
    for k in ('extreme_examples','first_outside','byte6_counts','byte6_upper_nibble'):d['angles']['371'].pop(k,None)
    d['371_byte6_upper_nibble_steps']=d.pop('371_byte_step_distributions')['b6_hi']
duration_us=sum(d['duration_us'] for d in out)
aggregate={'files':len(out),'frames':sum(d['frames'] for d in out),'bytes':sum(d['bytes'] for d in out),'invalid':sum(len(d['invalid_lines']) for d in out),'sum_within_file_duration_seconds':f'{Decimal(duration_us)/1000000:.6f}','sum_within_file_duration_us':duration_us}
result={'scope':'offline capture observations and source-defined arithmetic only; no physical validation','dbc_sha256':hashlib.sha256(DBC.read_bytes()).hexdigest(),'method':'Only exact attack-free/ and extra-attack-free/ folders are scanned; symlink sources, malformed rows and precision beyond microseconds are rejected. For each target angle, nearest source angle within the same file and at most 30000 integer microseconds; earlier time wins an equal-distance tie; no interpolation. Signed16 0x002 bytes0-1 big-endian ×0.1; 0x0D0 bytes0-1 little-endian ×-0.1; 0x371 bytes5-6 little-endian ×-0.033. OLS uses source-scaled values. Raw0x8000 separation is an observed-pattern sensitivity check, not a sentinel definition. Byte steps are modulo16, within-file, consecutive 0x371 messages.','aggregate':aggregate,'files':out}
args.output.mkdir(parents=True,exist_ok=True)
(args.output/'independent-checks.json').write_text(json.dumps(result,indent=2)+'\n')
(args.output/'observed-frames.json').write_text(json.dumps(fixtures,indent=2)+'\n')
print(json.dumps(aggregate,indent=2))
