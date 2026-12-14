/** Reconstruct every PCM16 code from ordinary PCM24 renders.
 *  No game files, audio device, or external DSP library needed. */
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';

const exe = resolve(process.argv[2] ?? '.work/bin/aya-score.exe');
mkdirSync('.work', {recursive:true});
const cwd = mkdtempSync(resolve('.work','loop-'));
const load = name => readFileSync(join(cwd,name));
const json = name => JSON.parse(load(name));
const save = (name, obj) => writeFileSync(join(cwd,name),JSON.stringify(obj));
function call(args, success=true) {
  const p = spawnSync(exe,args,{cwd,encoding:'utf8',windowsHide:true,timeout:30000});
  if (p.error) throw p.error;
  assert.equal(p.status,success ? 0 : 1,p.stderr || p.stdout);
  if (success) return JSON.parse(p.stdout);
  assert.equal(p.stdout,'');
  return JSON.parse(p.stderr).errors[0].code;
}
const run = (...args) => call(args);
assert.ok(run('capabilities').schemas.includes('loop'));
assert.equal(run('schema','loop').additionalProperties,false);
const project = {
  version:1, id:'round', title:'Round', tempo:137, beatsPerBar:4, bars:1, masterGain:0.5,
  tracks:[
    {id:'left',name:'Left',instrument:'piano',gain:0.48,pan:-0.8,patch:{release:2.4}},
    {id:'right',name:'Right',instrument:'pluck',gain:0.6,pan:0.9}
  ],
  patterns:[
    {id:'bell',length:4,notes:[[0,0.25,55,0.7],[3.8,0.2,67,0.8]]},
    {id:'echo',length:4,notes:[[1.3,0.6,76,0.9],[2.1,0.4,72,0.7]]}
  ],
  clips:[{track:'left',pattern:'bell',at:0},{track:'right',pattern:'echo',at:0}],
  conductor:{tempos:[{beat:2,bpm:111}],markers:[{name:'Change',beat:2}]}
};
save('音.json',project);
run('build','音.json','音.aya');
const beat = x => Math.round(2880000*(Math.min(2,x)/137+Math.max(0,x-2)/111));
const n = beat(4);
const states = [{id:'solo',mute:['right']},{id:'copy',mute:[]},{id:'empty',mute:['left','right']}];
const path = {unit:'beats',points:[[0,'solo'],['1/3','solo'],[2,'master'],[3,'empty']]};
const request = {rmsDbfs:-9,states,path};
function issue(req, output, source='音.aya', ok=true) {
  save('loop.json',req);
  return call(['loop',source,'loop.json',output],ok);
}
save('loop.json',request);
const before = readdirSync(cwd);
const plan = run('loop','音.aya','loop.json');
assert.deepEqual(readdirSync(cwd),before);
assert.equal(plan.wavBytes,5*(44+4*n));
assert.equal(plan.scratchBytes,4*16*n);
const manifest = issue(request,'一周');
for(const [key,value] of Object.entries(plan)) {
  if(key !== 'scratchBytes' && key !== 'files') assert.deepEqual(manifest[key],value,key);
}
assert.deepEqual(plan.files,manifest.files.map(({id,name,mute,frames})=>({id,name,mute,frames})));
assert.equal(manifest.wavBytes,readdirSync(join(cwd,'一周')).filter(f=>f.endsWith('.wav'))
  .reduce((size,name)=>size+load('一周/'+name).length,0));
assert.deepEqual(manifest,json('一周/manifest.json'));
assert.equal(manifest.lengthFrames,n);
assert.ok(n % 240 !== 0 && manifest.tailFrames > n);
assert.deepEqual(manifest.beats,[0,1,2,3].map(i=>({beat:i,offsetFrame:beat(i)})));
assert.deepEqual(manifest.markers,[{name:'Change',offsetFrame:beat(2)}]);
assert.equal(manifest.fadeFrames,0);

function readMix(name, count=n) {
  const wav = load(name);
  assert.equal(wav.toString('ascii',0,4),'RIFF');
  assert.equal(wav.toString('ascii',8,16),'WAVEfmt ');
  assert.equal(wav.toString('ascii',36,40),'data');
  assert.equal(wav.readUInt32LE(4),36+4*count);
  assert.equal(wav.readUInt32LE(40),4*count);
  assert.equal(wav.length,44+4*count);
  assert.deepEqual([16,20,22,24,28,32,34].map(p=>[20,22,32,34].includes(p)
    ? wav.readUInt16LE(p) : wav.readUInt32LE(p)),[16,1,2,48000,192000,4,16]);
  return wav.subarray(44);
}
const mixes = Object.fromEntries(manifest.files.map(f=>[f.id,readMix('一周/'+f.name)]));
assert.ok(mixes.master.equals(mixes.copy));
assert.ok(!mixes.master.equals(mixes.solo));
assert.ok(mixes.empty.every(x=>x===0));
const peaks = new Float64Array(Math.ceil(n/240));
function fold(id,muted) {
  const take = json('音.aya');
  for (const track of take.project.tracks) track.mute = muted.includes(track.id);
  save(id+'.aya',take);
  run('render',id+'.aya',id+'.wav');
  const wave = load(id+'.wav');
  assert.equal(wave.readUInt16LE(34),24);
  assert.equal(wave.length,44+6*(n+manifest.tailFrames));
  const pcm = new Float64Array(2*n);
  for (let i=44,k=0;i<wave.length;i+=3,k++) pcm[k%pcm.length] += wave.readIntLE(i,3)/8388608;
  pcm.forEach((x,i)=>{const j=Math.floor(i/480); peaks[j]=Math.max(peaks[j],Math.abs(x));});
  return pcm;
}
const full = fold('full',[]), solo = fold('one',['right']);
const gain = 10**(request.rmsDbfs/20) / Math.sqrt(full.reduce((s,x)=>s+x*x,0)/full.length);
// Spread a bound from each peak outwards to both endpoints and their neighbours.
const gains = new Float64Array(peaks.length).fill(gain);
peaks.forEach((p,j)=>{
  if (p*gain <= 0.79) return;
  const limit = 0.79 / p;
  for (let i=-3;i<=32;i++) {
    const k=(j+i+peaks.length)%peaks.length;
    const t=i<0 ? -i/3 : Math.max(0,i-1)/32;
    gains[k]=Math.min(gains[k],limit+(gain-limit)*t);
  }
});
assert.ok(gains.some(x=>x<gain));
function compare(pcm,actual) {
  let seed=77;
  const noise=()=>((seed=(Math.imul(1664525,seed)+1013904223)>>>0)/4294967296);
  pcm.forEach((x,i)=>{
    const frame=i>>1, k=Math.floor(frame/240), u=(frame%240)/240;
    const g=gains[k]+u*(gains[(k+1)%gains.length]-gains[k]);
    const q=Math.round(x*g*32766+noise()-noise());
    if (q !== actual.readInt16LE(2*i)) assert.fail('different PCM16 code at sample '+i);
  });
}
compare(full,mixes.master);
compare(solo,mixes.solo);

const audition = readMix('一周/preview.wav');
const points = [[0,'solo'],[beat(1/3),'solo'],[beat(2),'master'],[beat(3),'empty'],[n,'solo']];
assert.deepEqual(manifest.preview.points,points.map(([offsetFrame,state])=>({offsetFrame,state})));
for (let k=1;k<points.length;k++) {
  const [a,from]=points[k-1], [b,to]=points[k];
  for(let f=a;f<b;f++) for(const p of [4*f,4*f+2]) {
    const x=mixes[from].readInt16LE(p),y=mixes[to].readInt16LE(p);
    const expected=Math.round(((b-f)*x+(f-a)*y)/(b-a));
    if (audition.readInt16LE(p)!==expected) assert.fail('preview mismatch at frame '+f);
  }
}

// Dot the signed samples with each endpoint first. Interpolate these exact
// sums last, independently of the renderer's per-input weight ramps.
const first = {master:23,solo:51,empty:26};
const second = {solo:39,copy:61};
const route = [[0,first],[4097,first],[16382,second],[n-2,'empty'],[n-1,'solo']];
const blend = issue({...request,path:{unit:'frames',points:route}},'blend');
const weighted = readMix('blend/preview.wav');
const closed = [...route,[n,first]];
assert.deepEqual(blend.preview.points,closed.map(([offsetFrame,state])=>({offsetFrame,state})));
function dot(position, mix) {
  const shares = typeof mix==='string' ? {[mix]:100} : mix;
  return Object.entries(shares).reduce((sum,[key,weight])=>sum+weight*mixes[key].readInt16LE(position),0);
}
for(let k=1;k<closed.length;k++) {
  const [a,from]=closed[k-1], [b,to]=closed[k];
  for(let f=a;f<b;f++) for(const p of [4*f,4*f+2]) {
    const expected=Math.round(((b-f)*dot(p,from)+(f-a)*dot(p,to))/(100*(b-a)));
    if(weighted.readInt16LE(p)!==expected) assert.fail('multi-way preview mismatch at '+p);
  }
}
const again = issue({...request,states:states.toReversed(),path:undefined},'again');
assert.equal(again.preview,null);
assert.ok(!existsSync(join(cwd,'again/preview.wav')));
for (const f of again.files) assert.ok(readMix('again/'+f.name).equals(mixes[f.id]));
const cut = issue({rmsDbfs:-18,range:{unit:'beats',start:'1/3',end:3},
  path:{unit:'frames',points:[[beat(1/3),'master']]}},'cut');
assert.equal(cut.lengthFrames,beat(3)-beat(1/3));
assert.equal(cut.beats[1].offsetFrame,beat(2)-beat(1/3));
assert.ok(load('cut/preview.wav').equals(load('cut/master.wav')));
// New attacks at the exclusive boundary cannot leak back onto the first beat.
const atEnd = structuredClone(project);
atEnd.patterns[0].notes[1] = [3,0.2,91,1];
save('at-end.json',atEnd);
run('build','at-end.json','at-end.aya');
const gated = {rmsDbfs:-18,range:{unit:'beats',start:'1/3',end:3},loopTail:{frames:96000,fadeFrames:120}};
issue(gated,'gated');
issue(gated,'gated-again','at-end.aya');
assert.ok(load('gated/master.wav').equals(load('gated-again/master.wav')));
// Take 37 frames mid-note. A whole detector block will not fit. Fold the next
// 2,500 frames into the same interval with a linear fade on the last 31.
const tiny = issue({rmsDbfs:-15,range:{unit:'frames',start:700,end:737},
  loopTail:{frames:2500,fadeFrames:31}},'tiny');
const straight = load('full.wav');
const micro = new Float64Array(74);
for (let j=0;j<2537;j++) for(let ch=0;ch<2;ch++) {
  const code=straight.readIntLE(44+6*(700+j)+3*ch,3);
  micro[(j%37)*2+ch] += (code/8388608)*Math.min(1,(2536-j)/31);
}
const microRms = Math.sqrt(micro.reduce((s,x)=>s+x*x,0)/74);
assert.ok(microRms>0 && Math.abs(tiny.files[0].foldedRms-microRms)<1e-12);
assert.equal(readMix('tiny/master.wav',37).length,148);
assert.ok(tiny.files[0].samplePeak<0.791);
assert.equal(issue(request,'一周','音.aya',false),'exists');
assert.deepEqual(json('一周/manifest.json'),manifest);
function reject(overrides,code,source='音.aya') {
  const error = issue({rmsDbfs:-19,...overrides},'invalid',source,false);
  if (code) assert.equal(error,code);
  assert.ok(!existsSync(join(cwd,'invalid')));
}
reject({states:[states[0],states[0]]},'duplicate-state');
reject({states:[{id:'../x',mute:[]}]},'state-id');
reject({states:[{id:'master',mute:[]}]},'state-id');
reject({states:[{id:'x',mute:['missing']}]},'unknown-track');
reject({states:[{id:'x',mute:['left','left']}]},'duplicate-track');
reject({rmsDbfs:1},'bounds');
reject({rmsDB:-16});
reject({loopTail:{frames:0,fadeFrames:1}},'bounds');
reject({states:Array.from({length:9},(_,i)=>({id:'s'+i,mute:[]}))},'capacity');
reject({path:{unit:'beats',points:[]}});
reject({path:{unit:'beats',points:[[0,'solo']]}},'unknown-state');
reject({path:{unit:'beats',points:[[1,'master']]}},'start');
reject({path:{unit:'seconds',points:[[0,'master'],[0.000001,'master']]}},'order');
reject({path:{unit:'beats',points:[[0,'master'],[4,'master']]}},'order');
for(const bad of [{},{solo:99},{solo:100,empty:0},{solo:-1,master:101},{solo:33,master:68}])
  reject({states,path:{unit:'beats',points:[[0,bad]]}},'weights');
reject({states,path:{unit:'beats',points:[[0,{solo:99.5,empty:0.5}]]}});
reject({states,path:{unit:'beats',points:[[0,{solo:30,missing:70}]]}},'unknown-state');
assert.equal(call(['loop','音.aya','loop.json'],false),'unknown-state');
const quiet = json('音.aya');
quiet.project.tracks.forEach(t=>{t.mute=true;});
save('quiet.aya',quiet);
reject({},'level','quiet.aya');
const loud=structuredClone(project);
loud.masterGain=2;
loud.tracks[0].gain=2;
loud.patterns[0].notes=Array.from({length:16},(_,i)=>[0,1,43+i,1]);
save('loud.json',loud);
run('build','loud.json','loud.aya');
reject({},'clipping','loud.aya');
assert.ok(!readdirSync(cwd).some(f=>f.startsWith('.aya-export-')));
console.log({frames:n,folded:manifest.tailFrames,pcmCodesCompared:8*n,aligned:true});
