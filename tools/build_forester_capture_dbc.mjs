#!/usr/bin/env node
// Optional reproducible builder (Node >=18; no npm dependencies). Does not access CAN.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {fileURLToPath} from 'node:url';
function check(ok,msg){if(!ok)throw new Error(msg)}
function geom(line){const m=line.match(/^\s*SG_ (\w+) : (\d+)\|(\d+)@([01])([+-]) \(([^)]+)\) \[([^\]]+)\] "([^"]*)" (\w+)$/);check(m,"Unsupported signal: "+line);const [,name,start,width,order]=m;let p=+start;const bits=[];for(let i=0;i<+width;i++){bits.push(p);p=order==="1"?p+1:p%8===0?p+15:p-1}return {name,bits}}
function parse(s){const map=new Map();let current;for(const l of s.split(/\r?\n/)){if(l.startsWith("BO_ ")){const m=l.match(/^BO_ (\d+) (\w+): (\d+) (\w+)$/);check(m,"Bad BO "+l);const id=+m[1];check(!map.has(id),"Duplicate ID "+id);current={id,name:m[2],dlc:+m[3],node:m[4],signals:[]};map.set(id,current)}else if(l.trimStart().startsWith("SG_ ")){check(current,"Orphan signal");current.signals.push(l.trimEnd())}}return map}
function occupied(msg){const bits=new Set(),names=new Set();for(const l of msg.signals){const g=geom(l);check(!names.has(g.name),"Duplicate name "+msg.name+"."+g.name);names.add(g.name);for(const b of g.bits){check(b>=0&&b<8*msg.dlc,"Out of bounds "+msg.name+"."+g.name);check(!bits.has(b),"Overlap "+msg.name+"."+g.name+" bit "+b);bits.add(b)}}return bits}
function build(source,spec){const orig=parse(source),msgs=parse(source),comments=[], additions=[];const idNum=x=>parseInt(x,16),hex=id=>id.toString(16).toUpperCase().padStart(3,"0");const counts=new Map(spec.frames.map(x=>[idNum(x.id),x]));check(counts.size===54&&spec.frames.reduce((a,x)=>a+x.count,0)===11180587,"Capture inventory changed");check(orig.size===28&&[...orig.values()].reduce((n,m)=>n+m.signals.length,0)===145,"Unexpected upstream source shape");for(const [id,m] of msgs){const f=counts.get(id);if(f){const corrected=spec.length_corrections[hex(id)];check(f.dlc===m.dlc||corrected===f.dlc,"Unapproved DLC conflict "+hex(id));m.dlc=f.dlc}else check(spec.not_observed.includes(hex(id)),"Unexpected missing ID "+hex(id))}
for(const [id,f] of counts){if(!msgs.has(id))msgs.set(id,{id,name:"Observed_"+hex(id),dlc:f.dlc,node:"XXX",signals:[]})}
function add(id,name,start,width,comment){const m=msgs.get(idNum(id));check(m,"Unknown ID "+id);m.signals.push(` SG_ ${name} : ${start}|${width}@1+ (1,0) [0|${2**width-1}] "" XXX`);occupied(m);if(comment)comments.push(`CM_ SG_ ${m.id} ${name} "${comment}";`);additions.push({id,name,start,width})}
for(const c of spec.counters)add(c.id,"Observed_Counter4",c.start_bit,4,`Observed modulo-16 progression: ${c.plus_one}/${c.eligible_pairs} eligible same-file pairs. See capture-overlay.json; not a universal validity rule.`);
for(const c of spec.sums)add(c.id,"Observed_Sum8",8*c.byte,8,`Observed sum of all other payload bytes modulo 256: ${c.matches}/${c.total} frames. Passive inspection only.`);
add("149","Candidate_CVT_Ratio_Raw",0,8,"Raw byte; strong correlation to source transmission RPM divided by speed in 12 long logs. Absolute ratio scale and semantics not validated. Do not display as calibrated ratio.");
for(const c of spec.doors.fields)add("375","Candidate_Door_Open_"+c.label,c.start_bit,1,`Candidate mirror of upstream 0x374 door label ${c.label}; ${(c.n00+c.n11)}/${c.n00+c.n01+c.n10+c.n11} paired values agree. Physical side and polarity not independently validated.`);
for(const c of spec.acceleration.fields)add(c.id,c.name,c.start_bit,c.width,c.comment);
for(const c of (spec.external_candidates?.fields ?? []))add(c.id,c.name,c.start_bit,c.width,c.comment);
let rawCount=0;for(const [id,m] of [...msgs].sort((a,b)=>a[0]-b[0])){let used=occupied(m);if(!counts.has(id))continue;for(let b=0;b<m.dlc;b++){for(let bit=0;bit<8;){if(used.has(8*b+bit)){bit++;continue}let end=bit+1;while(end<8&&!used.has(8*b+end))end++;let w=end-bit;let name=w===8?`Raw_B${b}`:`Raw_B${b}_bit${bit}_len${w}`;add(hex(id),name,8*b+bit,w,null);rawCount++;bit=end}}check(occupied(m).size===m.dlc*8,"Incomplete raw coverage "+hex(id))}
for(const [id,m] of msgs){let f=counts.get(id),o=orig.get(id);let s=f?`Observed ${f.count} frames; DLC ${f.dlc}. `:"Not observed in the 20-file corpus; retained upstream only. ";if(o){s+=`Upstream definitions retained. `;if(o.dlc!==m.dlc)s+=`Capture-specific DLC correction from ${o.dlc} to ${m.dlc}. `}else s+="New observed identifier; transmitter and physical meaning unqualified. ";if(["767","76F","7C2","7CA"].includes(hex(id)))s+="Diagnostic-like traffic retained as raw frames only; no ISO-TP or service interpretation. ";if(hex(id)==="371")s+="Original angle scale and bounds are unresolved; do not treat 0x8000 as a proven sentinel. ";comments.push(`CM_ BO_ ${id} "${s.trim()}";`)}
const head=source.slice(source.indexOf("VERSION "),source.indexOf("BO_ ")).trimEnd().replace(/^VERSION "[^"]*"/,"VERSION \"SubieScope Forester MY2017 capture v2\"");
const body=[...msgs.values()].sort((a,b)=>a.id-b.id).map(m=>`BO_ ${m.id} ${m.name}: ${m.dlc} ${m.node}\n${m.signals.join("\n")}`.trimEnd()).join("\n\n");
const sourceComments=source.split(/\r?\n/).filter(l=>/^(CM_ SG_|VAL_ )/.test(l)&&!l.startsWith("CM_ SG_ 354 RPM "));
const docComments=['CM_ "SubieScope passive reference DBC. Upstream definitions: commaai/opendbc (MIT). Observations derived from can-log by Brooke Elizabeth Kidmose (DTU, 2023, CC BY 4.0). See capture-overlay.json for the source URLs and changes. Raw_* fields are unknown unsigned bit spans; Candidate_* meanings are hypotheses; Observed_* pattern fields are not transmit specifications. No live profile activation.";'];
const result=[head,body,[...docComments,...sourceComments,...comments].join("\n")].join("\n\n")+"\n";
const final=parse(result);check(final.size===55,"Wrong final ID count");for(const [id,m] of final){const bits=occupied(m);if(counts.has(id)){check(m.dlc===counts.get(id).dlc,"DLC mismatch");check(bits.size===m.dlc*8,"Missing bits")};if(orig.has(id))for(const l of orig.get(id).signals)check(m.signals.includes(l),"Lost upstream field "+l)}
return {dbc:result,stats:{messages:final.size,observed_messages:counts.size,unknown_added:final.size-orig.size,upstream_fields:[...orig.values()].reduce((n,m)=>n+m.signals.length,0),signals:[...final.values()].reduce((n,m)=>n+m.signals.length,0),raw_added:rawCount,candidates:spec.doors.fields.length+1+spec.acceleration.fields.length+(spec.external_candidates?.fields.length ?? 0),counters:spec.counters.length,sums:spec.sums.length}}
}
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const dir=path.join(root,'data/protocols/forester-sj');
const spec=JSON.parse(fs.readFileSync(path.join(dir,'capture-overlay.json'),'utf8'));
const source=fs.readFileSync(path.join(root,spec.source.path));
check(crypto.createHash('sha256').update(source).digest('hex')===spec.source.sha256,'Pinned source SHA256 mismatch');
const result=build(source.toString('utf8'),spec);
const destination=path.join(dir,'forester_sj_2017_capture.dbc');
const mode=process.argv.slice(2);
if(mode.length===1 && mode[0]==='--check'){check(fs.readFileSync(destination,'utf8')===result.dbc,'Derived DBC differs; rebuild explicitly with --write');}
else if(mode.length===1 && mode[0]==='--write'){fs.writeFileSync(destination,result.dbc);}
else{throw new Error('Use --check (read-only) or --write (derived artifact only)');}
console.log(JSON.stringify(result.stats,null,2));
