/** Compare a game's running sum against independently authored mute states. */
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {mkdir, mkdtemp, readFile, writeFile} from 'node:fs/promises';
import {resolve, join} from 'node:path';
import {fileURLToPath} from 'node:url';

const root = fileURLToPath(new URL('../../', import.meta.url));
const exe = resolve(process.argv[2] || join(root, '.work/bin/aya-score.exe'));
await mkdir(join(root,'.work'), {recursive:true});
const folder = await mkdtemp(join(root,'.work/levels-'));
const example = name => join(root, 'examples', name);
const run = (...args) => JSON.parse(execFileSync(exe, args, {cwd:folder,encoding:'utf8',windowsHide:true}));
const load = async path => JSON.parse(await readFile(path,'utf8'));
run('build',example('aurora.score.json'),'full.aya');
const spec = await load(example('aurora-layers.json'));
const report = run('export','full.aya',example('aurora-layers.json'),'game');
const source = await load(join(folder,'full.aya'));
assert.deepEqual(report.layers.order, spec.layers);
assert.equal(report.markers.find(m=>m.beat===52).offsetFrame,76800);
assert.equal(report.range.frames,691200);
assert.deepEqual(report.files.map(item=>item.name),['master.wav','base.wav','layer-001.wav','layer-002.wav']);
const sampleCount = 2 * report.range.frames;

async function decoded(file) {
  const wave = await readFile(join(folder,file));
  assert.equal(wave.toString('ascii',0,4),'RIFF');
  let sawFormat=false, sawCue=false;
  for(let p=12; p+8<=wave.length;) {
    const id=wave.toString('ascii',p,p+4), size=wave.readUInt32LE(p+4);
    if(id==='fmt ') {
      assert.equal(wave.readUInt16LE(p+8),3);
      assert.equal(wave.readUInt32LE(p+12),48000);
      assert.equal(wave.readUInt16LE(p+22),32);
      sawFormat=true;
    }
    if(id==='cue ') {
      assert.equal(wave.readUInt32LE(p+32),76800);
      sawCue=true;
    }
    if(id==='data') {
      assert.ok(sawFormat && sawCue);
      assert.equal(size,sampleCount*4);
      return Float32Array.from({length:sampleCount},(_,i)=>wave.readFloatLE(p+8+4*i));
    }
    p+=8+size+(size&1);
  }
  assert.fail(file+' has no PCM data');
}

const {layers,...simple}=spec;
await writeFile(join(folder,'ordinary.json'),JSON.stringify(simple));
const sum = new Float32Array(sampleCount);
for (const [level,item] of report.files.slice(1).entries()) {
  const take = structuredClone(source);
  const silent = new Set(layers.slice(level).flatMap(group=>group.tracks));
  for(const track of take.project.tracks) if(silent.has(track.id)) track.mute=true;
  await writeFile(join(folder,'take.aya'),JSON.stringify(take));
  const label = 'state-'+level;
  run('export','take.aya','ordinary.json',label);
  const [reference,part] = await Promise.all([decoded(label+'/master.wav'),decoded('game/'+item.name)]);
  let maxError=0, signal=0;
  for(let i=0;i<sum.length;i++) {
    sum[i]+=part[i];
    maxError=Math.max(maxError,Math.abs(sum[i]-reference[i]));
    signal=Math.max(signal,Math.abs(part[i]));
  }
  assert.ok(signal>0.01 && maxError<2e-7,JSON.stringify({level,signal,maxError}));
  console.log(JSON.stringify({level,signal,maxError,frames:sum.length/2}));
}
console.log(folder);
