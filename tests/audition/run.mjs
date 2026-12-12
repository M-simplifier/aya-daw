import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {promises as fs} from 'node:fs';
import path from 'node:path';
import {inspectWave} from '../../scripts/wave-check.mjs';

const binary = path.resolve(process.argv[2] ?? '.work/bin/aya-score.exe');
const parent = path.resolve(process.argv[3] ?? '.work');
const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => key.toLowerCase() !== 'path'));
env.PATH = path.join(process.env.SystemRoot ?? 'C:\\Windows', 'System32');

const place = (unit, value) => ({unit, value});
const cue = (name, offset) => ({unit: 'cue', name, ...(offset && {offset})});
const frame = value => place('frames', value);
const seconds = value => place('seconds', value);
const beats = value => place('beats', value);
const span = (start, end, label) => ({start, end, label});
const frameSpan = (start, end) => span(frame(start), frame(end));
const readSource = name => fs.readFile(new URL(`../../examples/${name}`, import.meta.url), 'utf8').then(JSON.parse);

await fs.mkdir(parent, {recursive: true});
const scratch = await fs.mkdtemp(path.join(parent, '試聴 検査-'));
const file = name => path.join(scratch, name);
const json = (name, value) => fs.writeFile(file(name), JSON.stringify(value), 'utf8');
const readJSON = name => fs.readFile(file(name), 'utf8').then(JSON.parse);

function run(args, status = 0) {
  const result = spawnSync(binary, args, {cwd: scratch, env, windowsHide: true, encoding: 'utf8', timeout: 30000});
  if (result.error) throw result.error;
  assert.equal(result.status, status, result.stderr || result.stdout);
  if (status === 0) return JSON.parse(result.stdout);
  assert.equal(result.stdout, '');
  const report = JSON.parse(result.stderr);
  assert.ok(report.errors.length > 0);
  return report.errors[0];
}

function pcm24(bytes) {
  const wave = inspectWave(bytes);
  assert.deepEqual([wave.format, wave.channels, wave.rate, wave.bits], [1, 2, 48000, 24]);
  // Both render and audition use the ordinary PCM header.
  assert.equal(bytes.subarray(36, 40).toString(), 'data');
  assert.equal(bytes.readUInt32LE(40), 6 * wave.frames);
  return bytes.subarray(44);
}

async function checkBundle(report, directory, reference, expected) {
  assert.equal(report.windows.length, expected.length);
  assert.equal(report.availableFrames, reference.length / 6);
  assert.ok(report.stats.replayedFrames >= 0);
  assert.deepEqual(await readJSON(path.join(directory, 'manifest.json')), report);
  assert.deepEqual((await fs.readdir(file(directory))).sort(),
    ['manifest.json', ...report.windows.map(w => w.file)].sort());
  let emitted = 0;
  for (const [index, window] of report.windows.entries()) {
    const [start, end, label = null] = expected[index];
    assert.equal(window.index, index);
    assert.equal(window.label, label);
    assert.equal(window.file, `window-${String(index + 1).padStart(3, '0')}.wav`);
    assert.deepEqual([window.startFrame, window.endFrame, window.frames], [start, end, end - start]);
    assert.deepEqual([window.startSeconds, window.endSeconds, window.duration],
      [start / 48000, end / 48000, (end - start) / 48000]);
    const bytes = pcm24(await fs.readFile(file(path.join(directory, window.file))));
    assert.ok(bytes.equals(reference.subarray(6 * start, 6 * end)), `PCM differs at window ${index}`);
    assert.ok(window.peak >= 0 && Number.isInteger(window.clippedSamples));
    emitted += end - start;
  }
  assert.equal(report.stats.emittedFrames, emitted);
}

async function rejects(request, code, field, project = '光.aya') {
  await json('bad.json', request);
  const failure = run(['audition', project, 'bad.json', 'invalid-out'], 1);
  assert.equal(failure.code, code, failure.message);
  assert.equal(failure.path, field, failure.message);
  await assert.rejects(fs.stat(file('invalid-out')), {code: 'ENOENT'});
  return failure;
}

try {
  const schema = run(['schema', 'audition']);
  assert.deepEqual(schema.required, ['windows']);
  assert.equal(schema.properties.windows.minItems, 1);
  assert.ok(run(['capabilities']).schemas.includes('audition'));

  const score = await readSource('conductor-picture.score.json');
  score.conductor.markers.push({name: '微小な合図', seconds: 1.2000125});
  score.mixer = {
    tracks: [{id: 'light', sends: [{to: 'hall', gain: .75}]}],
    buses: [{id: 'hall', inserts: [{type: 'reverb', mix: 1, decay: 2.3, preDelayMs: 25}]}],
    master: [{type: 'compressor', thresholdDb: -24, ratio: 2.7, attackMs: 13, releaseMs: 110}]
  };
  await json('光.score.json', score);
  run(['build', '光.score.json', '光.aya']);
  const full = run(['render', '光.aya', '全曲.wav']);
  const reference = pcm24(await fs.readFile(file('全曲.wav')));

  const sample = await readSource('audition.json');
  await json('example.json', sample);
  const sampleReport = run(['audition', '光.aya', 'example.json', '聴き比べ']);
  await checkBundle(sampleReport, '聴き比べ', reference, [
    [86400, 115200, 'Before and after Reflection'], [48000, 69600, 'Iris opens'], [0, 28800, 'Opening beat']
  ]);

  const windows = [
    frameSpan(full.frames - 8193, full.frames),
    span(seconds('1/96000'), seconds('3/96000'), 'Frame ties'),
    span(cue('Iris opens', seconds(-.2)), cue('Iris opens', frame(6)), 'Reverb'),
    span(cue('微小な合図', seconds(-.00000625)), cue('微小な合図'), 'Offset before rounding'),
    span(cue('Reflection', frame(-1)), cue('Reflection', seconds('1/96000')), 'Frame offset after rounding'),
    span(beats('7/3'), frame(64001), 'Tempo map'),
    span(cue('Iris opens', seconds(-.2)), cue('Iris opens', frame(6)), 'Repeated range')
  ];
  const expected = [
    [full.frames - 8193, full.frames], [0, 2, 'Frame ties'], [48000, 57606, 'Reverb'],
    [57600, 57601, 'Offset before rounding'], [95999, 96000, 'Frame offset after rounding'],
    [64000, 64001, 'Tempo map'], [48000, 57606, 'Repeated range']
  ];
  for (let i = 0; i < 112; i++) {
    const start = 190000 - (i * 3229 % 190000);
    windows.push(frameSpan(start, start + 37));
    expected.push([start, start + 37]);
  }
  // Match the CLI's normal BOM and Unicode path handling.
  await fs.writeFile(file('小さな範囲.json'), '\uFEFF' + JSON.stringify({windows}), 'utf8');
  const report = run(['audition', '光.aya', '小さな範囲.json', '小さな断片']);
  await checkBundle(report, '小さな断片', reference, expected);
  assert.ok(report.stats.checkpointRestores > 0 && report.stats.checkpointBytes > 0);
  assert.ok(report.stats.replayedFrames < expected.reduce((sum, [start]) => sum + start, 0));
  assert.deepEqual(run(['audition', '光.aya', '小さな範囲.json', '同じ結果']), report);
  await checkBundle(report, '同じ結果', reference, expected);

  await json('sorted.json', {windows: [frameSpan(0, 33), frameSpan(200, 211), frameSpan(1200, 1221)]});
  const sorted = run(['audition', '光.aya', 'sorted.json', 'forward']);
  await checkBundle(sorted, 'forward', reference, [[0, 33], [200, 211], [1200, 1221]]);
  assert.deepEqual(sorted.stats, {emittedFrames: 65, replayedFrames: 1156, checkpointRestores: 0, checkpointBytes: 0});

  // Verify the selected music really contains earlier reverb, beyond the WAV-slice oracle.
  const dry = structuredClone(score);
  dry.mixer.buses[0].inserts[0].bypass = true;
  dry.mixer.tracks = [];
  await json('dry.score.json', dry);
  run(['build', 'dry.score.json', 'dry.aya']);
  run(['render', 'dry.aya', 'dry.wav']);
  const dryPCM = pcm24(await fs.readFile(file('dry.wav')));
  assert.ok(!dryPCM.subarray(48000 * 6, 57606 * 6).equals(reference.subarray(48000 * 6, 57606 * 6)));

  const absent = await rejects({windows: [frameSpan(0, 5), span(cue('missing'), frame(6))]}, 'unknown-cue', 'windows[1].start.name');
  assert.match(absent.message, /missing.*conductor/);
  await rejects({windows: []}, 'empty', 'windows');
  await rejects({windows: [frameSpan(9, 9)]}, 'empty-range', 'windows[0]');
  await rejects({windows: [frameSpan(9, 8)]}, 'empty-range', 'windows[0]');
  await rejects({windows: [span(seconds(0), seconds(.000001))]}, 'empty-range', 'windows[0]');
  await rejects({windows: [span(cue('Iris opens', seconds(-2)), frame(3))]}, 'bounds', 'windows[0].start');
  await rejects({windows: [span(seconds(-.000001), frame(3))]}, 'bounds', 'windows[0].start');
  await rejects({windows: [frameSpan(full.frames - 1, full.frames + 1)]}, 'bounds', 'windows[0].end');
  const fractionalFrame = await rejects({windows: [frameSpan(0, 1.5)]}, 'parse', 'audition');
  assert.match(fractionalFrame.message, /windows\[0\]\.end\.value/);
  await rejects({windows: [span(frame(0), beats('1/0'))]}, 'parse', 'audition');
  await rejects({windows: [span(frame(0), {...frame(2), typo: true})]}, 'parse', 'audition');
  await rejects({windows: Array.from({length: 513}, () => frameSpan(0, 1))}, 'capacity', 'windows');
  await fs.writeFile(file('large.json'), ' '.repeat(1024 * 1024 + 1));
  assert.equal(run(['audition', '光.aya', 'large.json', 'invalid-out'], 1).code, 'file-capacity');

  const long = {...score, id: 'long', bars: 1000, tempo: 30, conductor: {}};
  await json('long.score.json', long);
  run(['build', 'long.score.json', 'long.aya']);
  const longWindow = frameSpan(0, 384_000_000);
  await rejects({windows: [longWindow, longWindow]}, 'bundle-size', 'windows', 'long.aya');

  await fs.mkdir(file('existing'));
  await fs.writeFile(file('existing/keep.txt'), 'keep');
  assert.equal(run(['audition', '光.aya', 'sorted.json', 'existing'], 1).code, 'exists');
  assert.equal(await fs.readFile(file('existing/keep.txt'), 'utf8'), 'keep');
  assert.equal(run(['audition', '光.aya', 'sorted.json', '光.aya'], 1).code, 'exists');
  assert.ok(!(await fs.readdir(scratch)).some(name => name.startsWith('.aya-audition-')));
  assert.equal(run(['audition', '光.aya'], 2).code, 'usage');

  console.log(JSON.stringify({windows: windows.length, fullFrames: full.frames, pcm24Matches: true, ...report.stats}));
} finally {
  assert.equal(path.dirname(scratch), parent);
  assert.ok(path.basename(scratch).startsWith('試聴 検査-'));
  await fs.rm(scratch, {recursive: true, force: true});
}
