import { strict as assert } from 'node:assert';
import { readFileSync, readdirSync, statSync } from 'node:fs';
import path from 'node:path';
import { pages } from './scripts/build-pages.mjs';
import { site, repo, assets, version, sample, read, hash, assetHash, checkMp3, json, downloadable } from './scripts/media.mjs';
import { readHeads } from './scripts/clocks.mjs';
import { choices, circuit, study, firstVoice } from './scripts/music.mjs';

const base = new URL('https://m-simplifier.github.io/aya-daw/');
const repository = 'https://github.com/M-simplifier/aya-daw/';
const release = repository+'releases/download/v'+version+'/';
const text = file => readFileSync(path.join(site,file),'utf8').replaceAll('\r\n','\n');
const files = pages();
assert.deepEqual(files.map(f=>f.route).sort(), ['', 'developers/', 'en/', 'en/developers/']);
const generated = new Map(files.map(f=>[f.name,f.html]));
const releaseNames = new Set(['Aya-Windows-x64.zip','aurora.aya','aurora.wav']);
const media = JSON.parse(read('media-sources.json'));
const features = ['orbit','straight','second-swell'];
const songs = [...features,'aurora', ...choices.map(n=>'chime-'+n), 'original','revised','east','west'];
assert.equal(media.version,version);
const {prism} = media;
const loop = read('prism.wav');
assert.equal(prism.sha256,hash(loop));
assert.equal(prism.score,hash(sample('prism.score.json')));
assert.equal(prism.request,hash(sample('prism.loop.json')));
assert.equal(prism.sampleRate,48000);
assert.equal(loop.length,44+4*768000);
assert.equal(loop.readUInt16LE(20),1);
assert.equal(loop.readUInt16LE(22),2);
assert.equal(loop.readUInt32LE(24),48000);
assert.equal(loop.readUInt16LE(34),16);
const waypoints = JSON.parse(sample('prism.loop.json')).path.points;
assert.deepEqual(prism.points,[...waypoints,[32,'felt']].map(([beat,state])=>({offsetFrame:beat*24000,state})));
const previewIndex = process.argv.indexOf('--prism');
if (previewIndex>=0) assert.equal(hash(readFileSync(process.argv[previewIndex+1])),prism.sha256);
assert.deepEqual(Object.keys(media.music).sort(),[...songs].sort());
const linked = new Set();
let references=0, sources=0;

for (const {route,name,html} of files) {
  assert.ok(text(name) === html, name+': regenerate the pages with node site/scripts/build-pages.mjs');
  const url = new URL(route,base);
  const lang = route.startsWith('en/')?'en':'ja';
  const developer = route.endsWith('developers/');
  const topic = developer?'developers/':'';
  assert.ok(html.includes(`<html lang="${lang}">`));
  assert.equal((html.match(/<h1\b/g)??[]).length,1);
  assert.match(html,/<title>[^<]+<\/title>/);
  assert.match(html,/<meta name="description" content="[^"]{60,}"/);
  assert.ok(html.includes(`<link rel="canonical" href="${url}">`));
  for (const language of ['ja','en','x-default']) {
    const expected = new URL((language==='en'?'en/':'')+topic,base);
    assert.ok(html.includes(`<link rel="alternate" hreflang="${language}" href="${expected}">`));
  }
  assert.ok(html.includes(`"softwareVersion":"${version}"`));
  assert.ok(html.includes(`<meta property="og:image" content="${base}assets/aya-studio.jpg">`));
  assert.ok(text('sitemap.xml').includes(`<loc>${url}</loc>`));
  assert.match(html,/<a class="skip-link" href="#main">/);
  assert.match(html,/<meta name="viewport" content="width=device-width,initial-scale=1"/);
  assert.doesNotMatch(html,/C:\\Users|\.codex|codex:\/\/|localhost|127\.0\.0\.1|SessionStart|\.work\/|agent task/i);
  const ids = [...html.matchAll(/\bid="([^"]+)"/g)].map(match=>match[1]);
  assert.equal(ids.length,new Set(ids).size,name+': duplicate ids');
  for (const match of html.matchAll(/url\(#([^)]+)\)/g)) assert.ok(ids.includes(match[1]));
  for (const match of html.matchAll(/aria-labelledby="([^"]+)"/g)) assert.ok(ids.includes(match[1]));
  for (const [tag,type,attribute,reference] of html.matchAll(/<(a|link|img|script|audio|use)\b[^>]*?\s(href|src)="([^"]+)"[^>]*>/g)) {
    const target = new URL(reference,url);
    if (attribute==='src') assert.equal(target.origin,base.origin,'No external runtime or media');
    if (target.origin===base.origin) {
      assert.ok(target.pathname.startsWith(base.pathname),'Reference escapes Pages subpath');
      let file = decodeURIComponent(target.pathname.slice(base.pathname.length));
      if (!file || file.endsWith('/')) file += 'index.html';
      assert.ok(statSync(path.join(site,file)).isFile(),name+' links to '+file);
      if (target.hash) assert.ok(generated.get(file)?.includes(`id="${target.hash.slice(1)}"`),name+': missing '+reference);
      if (file.startsWith('assets/')) linked.add(file.slice(7));
      references++;
    } else if (reference.startsWith(repository+'blob/main/')) {
      const file = reference.slice((repository+'blob/main/').length);
      assert.ok(statSync(path.join(repo,file)).isFile(),name+': missing linked source '+file);
      sources++;
    } else {
      assert.ok(reference === 'https://conal.net/papers/icfp97/' || reference === repository.slice(0,-1) || reference === repository+'releases/tag/v'+version ||
        (reference.startsWith(release) && releaseNames.has(reference.slice(release.length))), 'Unexpected link '+reference);
    }
    if (type==='img') {
      assert.match(tag,/\balt="[^"]+"/);
      assert.match(tag,/width="1600" height="1000"/);
    }
    if (type==='audio') {
      assert.match(tag,/preload="none"/);
      assert.match(tag,/\bcontrols\b/);
      assert.doesNotMatch(tag,/\bautoplay\b/);
    }
  }
  const recordings = [...html.matchAll(/<audio\b[^>]*src="[^"]*\/([^"/]+)\.mp3"/g)].map(match=>match[1]);
  const expected = songs.filter(song=>developer ? song==='orbit' || (song!=='aurora' && !features.includes(song))
    : features.includes(song) || song==='aurora' || song.startsWith('chime-'));
  assert.deepEqual(recordings.sort(),expected.sort());
  assert.deepEqual([...html.matchAll(/data-period="(\d+)"/g)].map(m=>+m[1]),choices);
  if (developer) {
    for (const word of ['124,800','beatToFrame','toAudioPlan','compileProject','preparePlan','WASAPI','propose','apply','perform','merge','bend','Fracture','Piano.hs','14.50 s','17.33 s']) assert.ok(html.includes(word),word);
    for (const [,example] of html.matchAll(/\bexamples\/((?:field\/)?[a-z.\-]+\.json)/g)) JSON.parse(sample(example));
    assert.match(html,/apply original\.aya proposal\.json revised\.aya/);
    assert.ok(html.includes('data-take="1"'));
    assert.ok(html.includes('weave straight.aya examples/orbit.weave.json orbit.aya'));
    assert.match(html,/field render examples\/field\/second-swell\.json air\.wav breath/);
    assert.match(html,/loop prism\.aya examples\/prism\.loop\.json my-prism/);
    assert.match(html,/audition iris\.aya examples\/audition\.json iris-listening/);
    assert.deepEqual([...html.matchAll(/data-jump="([\d.]+)"/g)].map(m=>+m[1]),[13.8,22]);
  } else {
    assert.deepEqual([...html.matchAll(/data-dial="([LR])"/g)].map(m=>m[1]),['L','R']);
    assert.deepEqual([...html.matchAll(/data-mode="([^"]+)"/g)].map(m=>m[1]),['orbit','straight']);
    assert.deepEqual([...html.matchAll(/data-seek="(\d+)"/g)].map(m=>+m[1]),[8,22,38]);
    assert.match(html,/assets\/prism\.wav/);
    const route = JSON.parse(html.match(/data-blend="([^"]+)"/)[1]);
    assert.deepEqual(route.map(([at,,, ...mix])=>[at,...mix]),prism.points.map(({offsetFrame,state})=>
      [offsetFrame/48000,...['felt','pulse','master'].map(key=>state===key ? 100 : state[key] ?? 0)]));
    for(const file of releaseNames) assert.ok(html.includes(`href="${release+file}"`));
    assert.equal((html.match(/data-slot=/g)??[]).length,8);
    assert.deepEqual([...html.matchAll(/data-jump="([\d.]+)"/g)].map(m=>+m[1]),[0,18.2,154.6]);
    assert.match(html,lang==='ja'?/操作画面は日本語/:/editor is in Japanese/);
  }
}
assert.doesNotMatch(text('main.js'),/AudioContext|OscillatorNode|fetch\(/);
assert.match(text('style.css'),/prefers-reduced-motion/);
assert.deepEqual([...linked].sort(),readdirSync(assets).filter(x=>x!=='media-sources.json').sort(),'Unreferenced website media');
assert.deepEqual(media.screenshots.map(({file})=>file),['aya-studio.jpg','aya-ai.jpg','aya-mixer.jpg']);
for (const {file,sha256} of media.screenshots) {
  assert.equal(assetHash(file),sha256);
  const image = read(file);
  const sof = image.indexOf(Buffer.from([255,192]));
  assert.ok(sof>0 && image.readUInt16BE(sof+5)===1000 && image.readUInt16BE(sof+7)===1600,'Expected a 1600×1000 baseline JPEG');
}
for (const [name,entry] of Object.entries(media.music)) {
  const {score,scoreSHA256,pcm,file,sha256,examples} = entry;
  assert.equal(file,name+'.mp3');
  assert.equal(assetHash(file),sha256,file+' differs from the verified preview');
  assert.equal(pcm.channels,2);
  assert.equal(pcm.sampleRate,48000);
  assert.equal(pcm.bits,24);
  assert.match(pcm.sha256,/^[a-f0-9]{64}$/);
  assert.equal(entry.previewFrames,name==='aurora'?171*48000:pcm.frames);
  assert.ok(entry.previewFrames<=pcm.frames);
  checkMp3(read(file),entry.previewFrames);
  if (name==='aurora' || name.startsWith('chime-')) {
    assert.equal(score,name+'.score.json');
    assert.equal(assetHash(score),scoreSHA256);
    const source = name==='aurora'?sample(score):json(study(Number(name.slice(6))));
    assert.ok(read(score).toString()===source,'Update site media after changing '+score);
  } else {
    assert.ok(Object.keys(examples).length);
    for (const [file,digest] of Object.entries(examples)) assert.equal(hash(sample(file)),digest,file+' changed');
  }
}
for (const [file,input] of Object.entries(downloadable)) assert.equal(hash(sample(input)),assetHash(file),file+' is stale');
assert.equal(media.music['second-swell'].pcm.frames,12*48000);
assert.equal(media.music['second-swell'].peaks.length,120);
assert.equal(Math.max(...media.music['second-swell'].peaks),100);
const {gestures} = JSON.parse(sample('field/second-swell.json'));
assert.ok(gestures.some(g=>g.id==='air'&&g.group==='breath'&&g.at===5.42));
const reed = gestures.find(g=>g.id==='reed');
assert.equal(reed.at,6.18);
assert.equal(reed.hz.at(-1)[1],293.6648);
assert.equal(media.music.orbit.pcm.frames,media.music.straight.pcm.frames);
assert.equal(media.music.orbit.pcm.frames,48*48000);
const heads = readHeads();
assert.deepEqual(heads[1].heads[0][0],[[0,0],[6,8],[13,16],[22,24],[32,32]]);
assert.deepEqual(heads[1].heads[1][0],[[0,0],[8,6],[16,13],[24,22],[32,32]]);
assert.equal(heads[2].heads[0].length,2);
assert.ok(JSON.parse(sample('orbit.score.json')).patterns.find(p=>p.id==='flight').notes.some(n=>n[0]===16&&n[2]===65));
for (const [a,b] of [['orbit','straight'],['original','revised'],['east','west'],['chime-13','chime-12'],['chime-13','chime-16']]) {
  assert.notEqual(media.music[a].pcm.sha256,media.music[b].pcm.sha256,'Identical comparison exports');
  assert.notEqual(media.music[a].sha256,media.music[b].sha256,'Identical comparison previews');
}
assert.deepEqual(circuit(12),[0,4]);
assert.deepEqual(circuit(13),[0,5,2,7,4,1,6,3]);
assert.deepEqual(circuit(16),[0]);
const song = JSON.parse(read('aurora.score.json'));
assert.equal(song.tempo,150);
assert.equal(song.beatsPerBar,4);
const opening = song.clips.filter(c=>c.track==='chime' && c.at<52).map(c=>c.at);
assert.deepEqual(opening,[0,6.5,13,19.5,26,32.5,39,45.5]);
const strike = song.patterns.find(p=>p.id==='strike');
assert.equal(strike.length,6.5);
assert.deepEqual(strike.notes.map(([at,,pitch])=>[at,pitch]),[[0,66],[0.75,73],[1.5,74]]);
assert.ok(song.clips.some(c=>c.track==='cantus' && c.at===52));
assert.equal(52*60/song.tempo,firstVoice);
assert.equal(opening[1]*60/song.tempo*48000,124800);
let seconds=0, start=0, bpm=song.tempo;
for (const next of [...song.conductor.tempos,{beat:384}]) {
  if(next.beat>384) break;
  seconds+=(next.beat-start)*60/bpm;
  start=next.beat; bpm=next.bpm;
}
assert.equal(Math.round(seconds*48000),154.6*48000,'Return cue moved');
assert.ok(song.clips.some(c=>c.track==='chime'&&c.at===384));
assert.ok(media.music.aurora.pcm.frames>seconds*48000);
console.log(`Site OK: ${files.length} pages, ${references} internal links, ${sources} source links, ${songs.length+1} audio files.`);

for (const [flag,name] of [['--wav','aurora'],['--orbit','orbit'],['--straight','straight'],['--swell','second-swell']]) {
  const waveIndex = process.argv.indexOf(flag);
  if (waveIndex===-1) continue;
  const wav = readFileSync(process.argv[waveIndex+1]);
  assert.equal(hash(wav),media.music[name].pcm.sha256,name+' WAV differs from the preview source');
  console.log(name+' source matches the complete WAV.');
}

const index = process.argv.indexOf('--url');
if (index!==-1) {
  const served = new URL(process.argv[index+1]);
  if (!served.pathname.endsWith('/')) served.pathname += '/';
  for (const {route,html} of files) {
    const response=await fetch(new URL(route,served));
    assert.equal(response.status,200);
    assert.equal(hash((await response.text()).replaceAll('\r\n','\n')),hash(html),'Unexpected served HTML '+route);
  }
  for (const name of songs) {
    const file = name+'.mp3';
    const response = await fetch(new URL('assets/'+file,served),{headers:{Range:'bytes=0-767'}});
    assert.equal(response.status,206);
    assert.match(response.headers.get('content-type'),/^audio\/(mpeg|mp3)/);
    assert.deepEqual(Buffer.from(await response.arrayBuffer()),read(file).subarray(0,768));
  }
  for (const file of ['prism.wav',...Object.keys(downloadable),'aurora.score.json', ...choices.map(n=>'chime-'+n+'.score.json')]) {
    const response = await fetch(new URL('assets/'+file,served));
    assert.equal(response.status,200);
    assert.equal(hash(Buffer.from(await response.arrayBuffer())),assetHash(file));
  }
  console.log('HTTP OK: published page contents, byte ranges and score downloads.');
}
