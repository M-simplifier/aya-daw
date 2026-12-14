import { strict as assert } from 'node:assert';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync, mkdirSync, mkdtempSync, rmSync, copyFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { choices, study } from './music.mjs';

const here = fileURLToPath(import.meta.url);
export const site = path.dirname(path.dirname(here));
export const repo = path.dirname(site);
export const assets = path.join(site, 'assets');
export const version = readFileSync(path.join(repo, 'aya.cabal'), 'utf8').match(/^version:\s*([\d.]+)/m)[1];
export const hash = bytes => createHash('sha256').update(bytes).digest('hex');
export const json = value => JSON.stringify(value, null, 2) + '\n';
export const read = name => readFileSync(path.join(assets, name));
export const assetHash = name => hash(read(name));
export const sample = name => readFileSync(path.join(repo, 'examples', name),'utf8').replaceAll('\r\n','\n');

function inspectWave(wav) {
  // Only accept the format written by Aya's 24-bit stereo offline renderer.
  assert.equal(wav.toString('ascii', 0, 4), 'RIFF');
  assert.equal(wav.toString('ascii', 8, 16), 'WAVEfmt ');
  assert.equal(wav.readUInt32LE(4), wav.length - 8);
  assert.equal(wav.readUInt16LE(20), 1);
  assert.equal(wav.readUInt16LE(22), 2);
  assert.equal(wav.readUInt32LE(24), 48000);
  assert.equal(wav.readUInt16LE(34), 24);
  const data = wav.indexOf('data', 36);
  assert.ok(data !== -1 && wav.readUInt32LE(data + 4) === wav.length - data - 8);
  const frames = (wav.length - data - 8) / 6;
  assert.ok(Number.isInteger(frames) && frames > 48000);
  let peak = 0;
  for (let i = data + 8; i < wav.length; i += 3) peak = Math.max(peak, Math.abs(wav.readIntLE(i, 3)));
  assert.ok(peak > 83886 && peak < 8388607, 'Expected an audible, unclipped render');
  return { frames, sampleRate:48000, channels:2, bits:24, sha256:hash(wav) };
}

export function checkMp3(mp3, frames) {
  // MPEG-1 Layer III, 256 kb/s CBR, 48 kHz stereo. One frame lasts 24 ms.
  const bytes = 768;
  assert.equal(mp3.length % bytes, 0);
  for (let i = 0; i < mp3.length; i += bytes) {
    assert.ok(mp3[i] === 255 && (mp3[i + 1] & 254) === 250 &&
      (mp3[i + 2] & 254) === 212 && (mp3[i + 3] & 192) !== 192, 'Unexpected MP3 frame near byte ' + i);
  }
  assert.ok(Math.abs(mp3.length / bytes * 1152 - frames) < 4 * 1152, 'MP3 length differs from the export');
}

const run = (program, args) => execFileSync(program, args, { windowsHide:true, maxBuffer:16*1024*1024 });

function render(exe, ffmpeg, name, scratch, inputs) {
  const project = path.join(scratch, name + '.aya');
  const wave = path.join(scratch, name + '.wav');
  if (!inputs) {
    const score = name + '.score.json';
    run(exe, ['build', path.join(scratch, score), project]);
    inputs = {score, scoreSHA256:hash(readFileSync(path.join(scratch, score)))};
  }
  run(exe, ['render', project, wave]);
  return encode(ffmpeg, name, wave, scratch, inputs);
}

function encode(ffmpeg, name, wave, scratch, inputs) {
  const mp3 = name + '.mp3';
  const bytes = readFileSync(wave);
  const pcm = inspectWave(bytes);
  // The release WAV keeps the full tail. The web preview ends after the
  // final sung D, fading the quiet decay before several seconds of silence.
  const trim = name==='aurora' ? ['-t','171','-af','afade=t=out:st=170.6:d=0.4'] : [];
  const previewFrames = trim.length ? 171 * pcm.sampleRate : pcm.frames;
  assert.ok(previewFrames<=pcm.frames);
  run(ffmpeg, ['-nostdin', '-y', '-v', 'error', '-i', wave, ...trim, '-map_metadata', '-1', '-codec:a', 'libmp3lame',
    '-b:a', '256k', '-id3v2_version', '0', '-write_id3v1', '0', '-write_xing', '1',
    '-fflags', '+bitexact', path.join(scratch, mp3)]);
  const encoded = readFileSync(path.join(scratch, mp3));
  checkMp3(encoded, previewFrames);
  console.log(name, pcm.frames, pcm.sha256);
  return { ...inputs, pcm, file:mp3, previewFrames, sha256:hash(encoded) };
}

// The public examples are an explicit allowlist. Never scan the session's
// output folder for possible submissions.
export const downloadable = {
  'orbit.score.json':'orbit.score.json', 'orbit.weave.json':'orbit.weave.json',
  'second-swell.json':'field/second-swell.json'
};

function peaks(wav) {
  const start = wav.indexOf('data',36)+8;
  const values = Array.from({length:120}, (_,i) => {
    let peak = 0;
    for (let p=start+i*4800*6; p<start+(i+1)*4800*6; p+=3)
      peak = Math.max(peak,Math.abs(wav.readIntLE(p,3)));
    return peak;
  });
  const maximum = Math.max(...values);
  return values.map(p=>Math.round(100*p/maximum));
}

function features(ffmpeg, scratch, {orbit,straight,swell}) {
  const take = (name,wav,...sources) => encode(ffmpeg,name,wav,scratch,{
    examples:Object.fromEntries(sources.map(s=>[s,hash(sample(s))]))
  });
  const music = {
    orbit:take('orbit',orbit,'orbit.score.json','orbit.weave.json'),
    straight:take('straight',straight,'orbit.score.json'),
    'second-swell':take('second-swell',swell,'field/second-swell.json')
  };
  assert.equal(music['second-swell'].pcm.frames,12*48000);
  music['second-swell'].peaks = peaks(readFileSync(swell));
  for (const [file,input] of Object.entries(downloadable)) writeFileSync(path.join(assets,file),sample(input));
  for (const {file} of Object.values(music)) copyFileSync(path.join(scratch,file),path.join(assets,file));
  return music;
}

export function refreshFeatures(ffmpeg,scratch,wavs) {
  const media = JSON.parse(read('media-sources.json'));
  Object.assign(media.music,features(ffmpeg,scratch,wavs));
  writeFileSync(path.join(assets,'media-sources.json'),json({...media,version}));
}

function renderPairs(exe, ffmpeg, scratch) {
  const example = name => path.join(repo, 'examples', name);
  const project = name => path.join(scratch, name + '.aya');
  const make = (name, ...sources) => {
    const examples = Object.fromEntries(sources.map(s => [s, hash(sample(s))]));
    return render(exe, ffmpeg, name, scratch, {examples});
  };
  const pairs = {};
  const score = 'edit-repeat.score.json', request = 'edit-repeat.json';
  run(exe,['build',example(score),project('original')]);
  const proposal = path.join(scratch, 'proposal.json');
  writeFileSync(proposal, run(exe,['propose',project('original'),example(request)]));
  run(exe,['apply',project('original'),proposal,project('revised')]);
  pairs.original = make('original',score);
  pairs.revised = make('revised',score,request);

  const base = 'perform.score.json', rules = 'perform.rules.json';
  run(exe,['build',example(base),project('stairs')]);
  for (const name of ['east','west']) {
    const events = 'perform-' + name + '.events.json';
    run(exe,['perform',project('stairs'),example(rules),example(events),project(name)]);
    pairs[name] = make(name,base,rules,events);
  }
  return pairs;
}

// Keep the shipped 16-bit preview byte-for-byte, including its loop boundary.
// The diagram consumes the same offsets that a player reads from the manifest.
function renderPrism(exe, scratch) {
  const input = file => path.join(repo,'examples',file);
  const project = path.join(scratch,'prism.aya');
  const bundle = path.join(scratch,'prism');
  run(exe,['build', input('prism.score.json'),project]);
  const manifest = JSON.parse(run(exe,['loop',project,input('prism.loop.json'),bundle]));
  assert.equal(manifest.projectId,'prism');
  assert.equal(manifest.lengthFrames,16*48000);
  const wav = readFileSync(path.join(bundle,'preview.wav'));
  assert.equal(wav.length,44+4*manifest.lengthFrames);
  writeFileSync(path.join(assets,'prism.wav'),wav);
  return {
    sha256:hash(wav), score:hash(sample('prism.score.json')), request:hash(sample('prism.loop.json')),
    sampleRate:manifest.sampleRate, points:manifest.preview.points
  };
}

function update(exe, ffmpeg) {
  const scratch = mkdtempSync(path.join(tmpdir(), 'aya-site-'));
  try {
    assert.equal(run(exe,['--version']).toString().trim(),version,'Use the matching aya-score binary');
    mkdirSync(assets, {recursive:true});
    const prism = renderPrism(exe,scratch);
    if (ffmpeg === '--prism') {
      const media = JSON.parse(read('media-sources.json'));
      writeFileSync(path.join(assets,'media-sources.json'), json({...media,version,prism}));
      return;
    }
    const music = {};
    writeFileSync(path.join(scratch, 'aurora.score.json'), sample('aurora.score.json'));
    music.aurora = render(exe, ffmpeg, 'aurora', scratch);
    for (const n of choices) {
      const name = 'chime-' + n;
      writeFileSync(path.join(scratch, name + '.score.json'), json(study(n)));
      music[name] = render(exe, ffmpeg, name, scratch);
    }
    Object.assign(music, renderPairs(exe,ffmpeg,scratch));
    for (const {file,score} of Object.values(music)) {
      for (const item of [file,score].filter(Boolean)) copyFileSync(path.join(scratch, item), path.join(assets, item));
    }
    const tmp = name=>path.join(scratch,name);
    const input = name=>path.join(repo,'examples',name);
    run(exe,['build',input('orbit.score.json'),tmp('straight.aya')]);
    run(exe,['weave',tmp('straight.aya'),input('orbit.weave.json'),tmp('orbit.aya')]);
    for(const name of ['orbit','straight']) run(exe,['render',tmp(name+'.aya'),tmp(name+'.wav')]);
    run(exe,['field','render',input('field/second-swell.json'),tmp('second-swell.wav')]);
    Object.assign(music,features(ffmpeg,scratch,{
      orbit:tmp('orbit.wav'),straight:tmp('straight.wav'),swell:tmp('second-swell.wav')
    }));
    const screenshots = ['aya-studio.jpg','aya-ai.jpg','aya-mixer.jpg'].map(file=>({file,sha256:assetHash(file)}));
    writeFileSync(path.join(assets, 'media-sources.json'), json({version, screenshots, music, prism}));
  } finally {
    rmSync(scratch, {recursive:true,force:true});
  }
}

if (path.resolve(process.argv[1]) === here) {
  const [, , exe, ffmpeg = 'ffmpeg'] = process.argv;
  if (!exe) throw Error('Usage: node site/scripts/media.mjs AYA-SCORE [FFMPEG | --prism]');
  update(exe, ffmpeg);
}
