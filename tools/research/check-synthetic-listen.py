from pathlib import Path
import hashlib, json, os, subprocess, sys, time
import openport_sim

if len(sys.argv) != 3:
    raise SystemExit("Usage: check-synthetic-listen.py OUTPUT_DIR LIBJ2534")
root = Path(__file__).resolve().parents[2]
output = Path(sys.argv[1]).expanduser().resolve()
lib = Path(sys.argv[2]).expanduser().resolve()
pty_path, stop, thread, sim = openport_sim.spawn()
assert pty_path.startswith('/dev/ttys')
with open(pty_path, 'rb', buffering=0) as tty:
    assert os.isatty(tty.fileno())
env = {**os.environ, 'OPENPORT_DEVICE':pty_path,'PYTHONDONTWRITEBYTECODE':'1'}
argv = [sys.executable, '-m','subarukit','listen','--confirm-500k','--duration','4','--output',str(output),'--library',str(lib),'--note','Synthetic upstream serial PTY, no hardware connected']
p = subprocess.Popen(argv,cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
try:
 lim=time.monotonic()+6
 while time.monotonic()<lim and p.poll() is None and not (5 in sim.channels and sim.channels[5].filters):time.sleep(.005)
 if 5 not in sim.channels or not sim.channels[5].filters: raise RuntimeError('Could not open simulated raw channel: '+str(p.communicate(timeout=8)))
 print('flags',sim.channels[5].flags,'filters',sim.channels[5].filters)
 start=time.monotonic();expected=[]
 for chunk in range(200):
  while (delay:=start+chunk*.01-time.monotonic())>0:time.sleep(delay)
  for i in range(20):
   idx=chunk*20+i; wide=bool(idx%2); arbitration=0x1aca123 if wide else 0x123; payload=idx.to_bytes(4,'big')+b'\x06\x08\x00\xff'
   sim.frame(5,2 if wide else 0,arbitration.to_bytes(4,'big')+payload)
   expected.append(f'{arbitration:0{8 if wide else 3}X}#{payload.hex().upper()}')
 print('injected',len(expected),'elapsed',time.monotonic()-start)
 out,err=p.communicate(timeout=8);print(out,err)
 observed=[r.split()[-1] for r in (output/'frames.log').read_text().splitlines()]
 print('exact count/order/ID/payload', observed==expected, 'captured',len(observed),'sim TX count',len(sim.tx_log),'dylib SHA',hashlib.sha256(lib.read_bytes()).hexdigest())
 print('summary',json.loads((output/'summary.json').read_text())['session']['bus'])
 assert p.returncode==0 and observed==expected and not sim.tx_log
finally:
 stop.set();thread.join(2)
 if p.poll() is None:p.kill();p.wait()
