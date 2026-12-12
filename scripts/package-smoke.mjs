import assert from 'node:assert/strict';
import {spawn, execFileSync} from 'node:child_process';
import {promises as fs} from 'node:fs';
import path from 'node:path';
import {inspectWave} from './wave-check.mjs';

const packageRoot=path.resolve(process.argv[2]);
const binary=path.join(packageRoot,'aya.exe');
const scoreBinary=path.join(packageRoot,'aya-score.exe');
const env=Object.fromEntries(Object.entries(process.env).filter(([key])=>key.toLowerCase()!=='path'));
env.PATH=path.join(process.env.SystemRoot??'C:\\Windows','System32');
const scoreCommand=(args,cwd)=>JSON.parse(execFileSync(scoreBinary,args,{cwd,env,windowsHide:true,encoding:'utf8',timeout:30000}));
const versionOf=exe=>execFileSync(exe,['--version'],{env,windowsHide:true,encoding:'utf8',timeout:4000}).trim();
const manifest=JSON.parse(await fs.readFile(path.join(packageRoot,'BUILD-INFO.json'),'utf8'));
assert.equal(versionOf(binary),manifest.version);
assert.equal(versionOf(scoreBinary),manifest.version);
assert.equal(manifest.packageVersion,manifest.version);
const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms));
await fs.rm(path.join(packageRoot,'.work','endpoint.json'),{force:true});
const child=spawn(binary,['--root',packageRoot,'--port','0'],{cwd:packageRoot,windowsHide:true,
  stdio:['ignore','pipe','pipe'],env});
let url,log='';child.stdout.on('data',b=>{log+=b;});child.stderr.on('data',b=>{log+=b;});
for(let i=0;i<100;i++){await sleep(100);try{url=JSON.parse(await fs.readFile(path.join(packageRoot,'.work','endpoint.json'),'utf8')).url;break;}catch{}}
assert.ok(url,log);
const api=async(route,body)=>{
  const response=await fetch(url+'/api/'+route,{method:body===undefined?'GET':'POST',headers:body===undefined?{}:{'Content-Type':'application/json'},body:body===undefined?undefined:JSON.stringify(body)});
  const result=await response.json();assert.equal(response.status,200,JSON.stringify(result));return result;
};
try {
  for(const [file,type] of [['/','text/html'],['/main.js','text/javascript'],['/model.js','text/javascript'],['/api.js','text/javascript'],['/style.css','text/css']]) {
    const response=await fetch(url+file,{headers:{'Sec-Fetch-Site':'cross-site'}});assert.equal(response.status,200,file);
    assert.ok(response.headers.get('Content-Type').startsWith(type));assert.ok((await response.text()).length>100);
  }
  const bootstrap=await api('bootstrap');assert.equal(bootstrap.project.lengthBeats,160);assert.equal(bootstrap.project.tracks.length,7);
  assert.equal(bootstrap.version,manifest.version);
  assert.equal(bootstrap.engine.available,true);assert.equal(bootstrap.engine.sampleRate,48000);
  assert.ok(bootstrap.instruments.some(instrument=>instrument.id==='wobble'));
  assert.ok(bootstrap.instruments.some(instrument=>instrument.id==='synth'));
  for (const sound of ['choir','glass','bowed']) assert.ok(bootstrap.instruments.some(item=>item.id===sound));
  const aurora=await api('aurora');
  const scorePath=path.join(packageRoot,'examples','aurora.aya');
  assert.deepEqual(aurora,JSON.parse(await fs.readFile(scorePath,'utf8')).project);
  assert.ok(scoreCommand(['inspect',scorePath],packageRoot).resolvedNotes>4000);
  const capabilities=scoreCommand(['capabilities'],packageRoot);
  assert.equal(capabilities.version,manifest.version);
  for (const schema of capabilities.schemas) assert.ok(scoreCommand(['schema',schema],packageRoot));
  const fixture=await fs.mkdtemp(path.join(packageRoot,'.work','score-'));
  let wave,synthDemo;
  try {
    const {example}=scoreCommand(['schema'],fixture);
    const [track]=example.tracks;
    track.instrument='wobble';track.patch={tone:.69,resonance:.76,cutoff:4400,wobbleRate:3,delaySend:0};
    for(const note of example.patterns[0].notes) note[2]-=24;
    await fs.writeFile(path.join(fixture,'score.json'),JSON.stringify(example));
    const built=scoreCommand(['build','score.json','project.aya'],fixture);
    const {project}=JSON.parse(await fs.readFile(path.join(fixture,'project.aya'),'utf8'));
    assert.equal(project.clips[0].patternId,project.clips[1].patternId);
    assert.equal(project.tracks[0].patch.wobbleRate,3);
    const compilation=await api('compile',project);
    assert.equal(compilation.resolved.notes.length,built.resolvedNotes);
    const pitch=example.patterns[0].notes[1][2];
    assert.ok(Math.abs(compilation.resolved.notes[1].frequency - 440 * 2 ** ((pitch - 69) / 12)) < 1e-10);
    const exported=await api('export',{project,stems:false});
    const bytes=Buffer.from(await (await fetch(url+exported.files[0].url)).arrayBuffer());
    scoreCommand(['render','project.aya','offline.wav'],fixture);
    assert.deepEqual(bytes,await fs.readFile(path.join(fixture,'offline.wav')));
    wave=inspectWave(bytes);
    assert.ok(wave.peak>0&&wave.peak<1);assert.equal(wave.rate,48000);

    const examples=path.join(packageRoot,'examples');
    const demoProject=await fs.readFile(path.join(examples,'fold-and-bronze.aya'));
    const demoWave=await fs.readFile(path.join(examples,'Fold-and-Bronze.wav'));
    const demoBuilt=scoreCommand(['build',path.join(examples,'synth-patches.score.json'),'demo.aya'],fixture);
    assert.deepEqual([demoBuilt.bars,demoBuilt.tracks,demoBuilt.resolvedNotes], [4,2,17]);
    assert.deepEqual(await fs.readFile(path.join(fixture,'demo.aya')),demoProject);
    const demoReport=scoreCommand(['render','demo.aya','demo.wav'],fixture);
    assert.equal(demoReport.clippedSamples,0);
    assert.deepEqual(await fs.readFile(path.join(fixture,'demo.wav')),demoWave);

    const {project:demo}=JSON.parse(demoProject);
    const edited=await api('compile',demo);
    assert.deepEqual(edited.project,demo);
    assert.equal((await api('recovery',edited.project)).saved,true);
    const reopened=await api('recovery');
    assert.deepEqual(reopened,demo);
    const uiExport=await api('export',{project:reopened,stems:false});
    const response=await fetch(url+uiExport.files[0].url);
    assert.equal(response.status,200);
    assert.deepEqual(Buffer.from(await response.arrayBuffer()),demoWave);
    synthDemo={title:demo.name,bars:demoBuilt.bars,notes:demoBuilt.resolvedNotes,wav:inspectWave(demoWave),appExportMatches:true};
  } finally {
    await fs.rm(fixture,{recursive:true,force:true});
  }
  const status=await api('status');await api('panic',{});await api('shutdown',{});
  for(let i=0;i<50&&child.exitCode===null;i++)await sleep(100);
  assert.equal(child.exitCode,0,`App failed to close cleanly: ${log}`);
  console.log(JSON.stringify({packageRoot,version:manifest.version,sourceCommit:manifest.commit,
    restrictedPath:true,staticFiles:5,fullExampleBars:40,native:status.engine,wav:wave,
    offlineMatchesEditorExport:true,synthDemo,cleanExit:true},null,2));
} finally {
  if(child.exitCode===null){try{await api('panic',{});await api('shutdown',{});}catch{}await sleep(1500);if(child.exitCode===null)child.kill();}
}
