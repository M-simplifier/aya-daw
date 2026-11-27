import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {promises as fs} from 'node:fs';
import path from 'node:path';
import {inspectWave} from './wave-check.mjs';

const binary = path.resolve(process.argv[2] ?? '.work/bin/aya-score.exe');
const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => key.toLowerCase() !== 'path'));
env.PATH = path.join(process.env.SystemRoot ?? 'C:\\Windows', 'System32');

function run(args, cwd, status = 0) {
  const result = spawnSync(binary, args, {cwd, env, windowsHide: true, encoding: 'utf8', timeout: 30000});
  if (result.error) throw result.error;
  assert.equal(result.status, status, result.stderr || result.stdout);
  if (status === 0) return JSON.parse(result.stdout);
  assert.equal(result.stdout, '');
  const failure = JSON.parse(result.stderr);
  assert.ok(failure.errors.length > 0 && failure.errors.length <= 16);
  return failure.errors;
}

function waveAsset() {
  const frames = 480;
  const wave = Buffer.alloc(44 + frames * 2);
  wave.write('RIFF', 0); wave.writeUInt32LE(wave.length - 8, 4); wave.write('WAVEfmt ', 8);
  wave.writeUInt32LE(16, 16); wave.writeUInt16LE(1, 20); wave.writeUInt16LE(1, 22);
  wave.writeUInt32LE(48000, 24); wave.writeUInt32LE(96000, 28);
  wave.writeUInt16LE(2, 32); wave.writeUInt16LE(16, 34);
  wave.write('data', 36); wave.writeUInt32LE(frames * 2, 40);
  for (let frame = 0; frame < frames; frame++) {
    wave.writeInt16LE(Math.round(3200 * Math.sin(2 * Math.PI * frame / 48)), 44 + frame * 2);
  }
  return wave;
}

const parent = path.resolve('.work');
await fs.mkdir(parent, {recursive: true});
const scratch = await fs.mkdtemp(path.join(parent, '譜面 検査-'));
try {
  const schema = run(['schema'], scratch);
  assert.equal(schema.version, 1);
  assert.ok(schema.instruments.includes('sample'));
  const score = schema.example;
  score.title = '音型の検査';
  score.tracks[0].patch = {cutoff: 3600, release: 0.08, delaySend: 0};
  score.tracks[0].automation = [{parameter: 'pan', points: [[0, -0.35], [4.125, 0.4]]}];
  score.tracks.push({
    id: 'sample-track', name: '短い素材', instrument: 'sample', gain: 0.3, pan: 0.2,
    asset: 'sine-wav', color: '#4455aa', patch: {release: 0.05, delaySend: 0}
  });
  score.assets = [{id: 'sine-wav', file: '素材/短い音.wav'}];
  score.patterns.push({
    id: 'sample-pattern', length: 4,
    generator: {kind: 'euclid', steps: 7, pulses: 3, rotation: -1, root: 60, octaves: 1,
      gate: 0.5, seed: 17, degrees: [0], velocity: 0.4},
    transforms: [{kind: 'transpose', amount: 0.25}]
  });
  score.clips.push({track: 'sample-track', pattern: 'sample-pattern', at: 4});
  const sourceWave = waveAsset();
  await fs.mkdir(path.join(scratch, '素材'));
  await fs.writeFile(path.join(scratch, score.assets[0].file), sourceWave);
  const input = '試作 歌.score.json';
  const output = '出力/本編.aya';
  const writeScore = (name, value) => fs.writeFile(path.join(scratch, name), JSON.stringify(value), 'utf8');
  await fs.writeFile(path.join(scratch, input), '\uFEFF' + JSON.stringify(score), 'utf8');

  const built = run(['build', input, output], scratch);
  assert.deepEqual([built.title, built.bars, built.tracks, built.patterns, built.clips, built.assets, built.resolvedNotes],
    [score.title, 2, 2, 2, 3, 1, 7]);
  const saved = await fs.readFile(path.join(scratch, output));
  const {format, project} = JSON.parse(saved);
  assert.equal(format, 'Aya');
  assert.equal(project.clips[0].patternId, project.clips[1].patternId);
  assert.equal(project.clips[1].length, 4);
  assert.equal(project.patterns[0].notes[1].pitch, 67.25);
  assert.deepEqual(project.patterns[1].generator, score.patterns[1].generator);
  assert.deepEqual(project.patterns[1].transforms, score.patterns[1].transforms);
  assert.equal(project.tracks[0].patch.attack, schema.patchDefaults.attack);
  assert.equal(project.tracks[0].patch.cutoff, 3600);
  assert.deepEqual(project.tracks[0].automation[0].points[1], {beat: 4.125, value: 0.4});
  assert.equal(project.assets[0].name, '短い音.wav');
  assert.deepEqual(Buffer.from(project.assets[0].data, 'base64'), sourceWave);
  assert.deepEqual(run(['inspect', output], scratch), built);

  run(['build', input, output], scratch);
  assert.deepEqual(await fs.readFile(path.join(scratch, output)), saved);
  await fs.writeFile(path.join(scratch, 'bare.aya.json'), JSON.stringify(project));
  assert.equal(run(['inspect', 'bare.aya.json'], scratch).resolvedNotes, 7);
  await fs.rename(path.join(scratch, score.assets[0].file), path.join(scratch, 'detached.wav'));

  const rendered = run(['render', output, '出力/全体.wav'], scratch);
  const wav = await fs.readFile(path.join(scratch, '出力/全体.wav'));
  const wave = inspectWave(wav);
  assert.deepEqual([wave.rate, wave.bits, wave.channels, wave.frames], [48000, 24, 2, rendered.frames]);
  assert.ok(wave.peak > 0.001 && wave.peak < 1 && wave.duration > built.duration);
  assert.equal(rendered.clippedSamples, 0);
  run(['render', output, '出力/全体.wav'], scratch);
  assert.deepEqual(await fs.readFile(path.join(scratch, '出力/全体.wav')), wav);

  for (const [alter, code, message] of [
    [value => {value.tracks[0].patch.cutof = 1200;}, 'parse', /tracks\[0\]\.patch\.cutof/],
    [value => {value.clips[0].pattern = 'unknown';}, 'parse', /clips\[0\]\.pattern/],
    [value => {value.assets[0].id = 'sample-track';}, 'parse', /sample-track.*tracks\[1\].*assets\[0\]/],
    [value => {
      value.assets = [];
      value.tracks.pop();
      value.clips.pop();
      value.tracks[0].automation[0].points = [[0, 0], [0.00000001, 0.4]];
    }, 'audio-capacity', /strictly increasing/],
    [() => {}, 'io', /短い音\.wav/],
  ]) {
    const invalid = structuredClone(score);
    alter(invalid);
    await writeScore('bad.score.json', invalid);
    const errors = run(['build', 'bad.score.json', output], scratch, 1);
    assert.ok(errors.some(error => error.code === code && message.test(error.message)), JSON.stringify(errors));
    assert.deepEqual(await fs.readFile(path.join(scratch, output)), saved);
  }
  assert.equal(run(['render', output, output], scratch, 1)[0].code, 'same-file');
  assert.equal(run(['render', output, '出力'], scratch, 1)[0].code, 'io');
  assert.equal(run(['unknown'], scratch, 2)[0].code, 'usage');
  assert.deepEqual((await fs.readdir(path.join(scratch, '出力'))).sort(), ['全体.wav', '本編.aya']);
  console.log(JSON.stringify({project: built.title, notes: built.resolvedNotes, wave, restrictedPath: true}));
} finally {
  await fs.rm(scratch, {recursive: true, force: true});
}
