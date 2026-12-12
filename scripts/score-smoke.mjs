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

async function checkClocks(scratch) {
  const source = path.resolve(import.meta.dirname, '../examples/orbit.score.json');
  const clocks = path.resolve(import.meta.dirname, '../examples/orbit.weave.json');
  const read = async name => JSON.parse(await fs.readFile(path.join(scratch, name), 'utf8'));
  const apply = (input, request, output, status) => run(['weave', input, request, output], scratch, status);
  const save = request => fs.writeFile(path.join(scratch, 'clock.json'), JSON.stringify(request));
  run(['build', source, 'straight.aya'], scratch);
  const {report} = apply('straight.aya', clocks, 'orbit.aya');
  assert.deepEqual(report, {clips: 4, changedNotes: 270});
  const original = await read('straight.aya');
  const played = await read('orbit.aya');
  assert.deepEqual(played.project.patterns, original.project.patterns);
  assert.notDeepEqual(played.project.clips, original.project.clips);

  // Touch changes velocity irreversibly. With timing alone the inverse restores the score.
  const {parts} = JSON.parse(await fs.readFile(clocks, 'utf8'));
  const timing = parts.map(({touch, ...part}) => part);
  await save({parts: timing});
  apply('straight.aya', 'clock.json', 'timed.aya');
  await save({parts: timing.map(part => ({...part, inverse: !part.inverse}))});
  apply('timed.aya', 'clock.json', 'returned.aya');
  assert.deepEqual(await read('returned.aya'), original);

  await save({parts: [parts[0], parts[0]]});
  assert.equal(apply('straight.aya', 'clock.json', 'orbit.aya', 1)[0].code, 'duplicate-clip');
  assert.deepEqual(await read('orbit.aya'), played);
  return report;
}

async function checkMotifs(schema, scratch) {
  assert.deepEqual(schema.required.motif, ['unit', 'cells', 'pitches']);
  assert.ok(schema.optional.pattern.includes('motif'));
  assert.ok(schema.optional.patch.includes('wobbleRate'));
  assert.equal(schema.patchDefaults.wobbleRate, 2);
  assert.ok(schema.instruments.includes('wobble'));

  const score = structuredClone(schema.example);
  const opening = schema.motifExample;
  const turned = {...opening, id: 'turned', motif: {...opening.motif, rotateCells: 2},
    transforms: [{kind: 'invert', amount: 74}, {kind: 'transpose', amount: 2}]};
  const seven = {id: 'seven', length: 3.5, motif: {
    unit: 0.5, cells: [3, 2, 2], pitches: [36, null, 36], velocities: [0.91, 0, 0.55], swing: [2, 1]
  }};
  const held = {id: 'held', length: 1, motif: {unit: [1, 3], cells: [1, 1, 1], pitches: [62, null, 65]}};
  const breath = {id: 'breath', length: 1, motif: {unit: [1, 8], cells: [7], pitches: [null]}};

  score.id = 'turn-and-answer';
  score.title = 'Turn and answer';
  score.bars = 3;
  score.tracks[0].patch = {delaySend: 0, release: 0.02};
  score.tracks.push({id: 'pulse', name: 'Pulse', instrument: 'wobble', gain: 0.3, pan: 0,
    patch: {wobbleRate: 3, delaySend: 0, release: 0.03}});
  score.patterns = [opening, turned, seven, held, breath];
  score.clips = [
    {track: 'lead', pattern: opening.id, at: 0},
    {track: 'lead', pattern: turned.id, at: 4, transpose: -1, gain: 0.8},
    {track: 'pulse', pattern: seven.id, at: 0, length: 7.25},
    {track: 'lead', pattern: held.id, at: 8},
    {track: 'lead', pattern: breath.id, at: 9, length: 3}
  ];

  const input = 'turn-and-answer.score.json';
  const output = 'turn-and-answer.aya';
  const writeJSON = (name, value) => fs.writeFile(path.join(scratch, name), JSON.stringify(value), 'utf8');
  const read = (name) => fs.readFile(path.join(scratch, name));
  await writeJSON(input, score);
  const summary = run(['build', input, output], scratch);
  assert.deepEqual([summary.authoredNotes, summary.resolvedNotes, summary.beatsPerBar], [12, 15, 4]);
  const saved = await read(output);
  const envelope = JSON.parse(saved);
  const {project} = envelope;
  assert.equal(project.tracks[1].patch.wobbleRate, 3);
  assert.equal(project.tracks[0].patch.wobbleRate, undefined);
  assert.deepEqual(project.patterns[1].transforms, turned.transforms);

  // Independent hand-written beat intervals and the same melodic/dynamic order on both cell grids.
  const expected = [
    [[0, 1.25, 74, 0.94], ['5/3', 1, 77.25, 0.78], [3, 0.5, 72, 0.87], ['11/3', 0.25, 69, 0.7]],
    [[0, 0.5, 74, 0.94], ['2/3', 0.25, 77.25, 0.78], [1, 1.25, 72, 0.87], ['8/3', 1, 69, 0.7]],
    [[0, '5/3', 36, 0.91], ['8/3', '5/6', 36, 0.55]],
    [[0, '1/3', 62, 0.8], ['2/3', '1/3', 65, 0.8]],
    []
  ];
  for (const [index, pattern] of project.patterns.entries()) {
    assert.equal(pattern.generator, null);
    assert.ok(!Object.hasOwn(pattern, 'motif'));
    assert.equal(pattern.notes.length, expected[index].length);
    for (const [noteIndex, note] of pattern.notes.entries()) {
      assert.deepEqual([note.start, note.duration, note.pitch, note.velocity], expected[index][noteIndex],
        `${pattern.id} note ${noteIndex}`);
    }
  }
  assert.deepEqual(project.patterns[2].notes.map(note => note.id), ['score.note.3.1', 'score.note.3.3']);
  assert.deepEqual(run(['inspect', output], scratch), summary);
  run(['build', input, output], scratch);
  assert.deepEqual(await read(output), saved);
  const signedTurn = structuredClone(score);
  signedTurn.patterns[1].motif.rotateCells = -6;
  await writeJSON('signed-turn.score.json', signedTurn);
  run(['build', 'signed-turn.score.json', output], scratch);
  assert.deepEqual(await read(output), saved);

  const decimalBoundary = structuredClone(schema.example);
  decimalBoundary.patterns[0] = {id: 'motif', length: 0.3333333333333333,
    motif: {unit: 0.3333333333333333, cells: [1], pitches: [60]}};
  // Write equal source decimals with more precision than JavaScript's Number.
  const decimalSource = JSON.stringify(decimalBoundary).replaceAll('0.3333333333333333', '0.33333333333333333');
  await fs.writeFile(path.join(scratch, 'decimal-boundary.score.json'), decimalSource, 'utf8');
  const decimalBuilt = run(['build', 'decimal-boundary.score.json', 'decimal-boundary.aya'], scratch);
  assert.deepEqual(run(['inspect', 'decimal-boundary.aya'], scratch), decimalBuilt);
  const savedBoundary = JSON.parse(await read('decimal-boundary.aya')).project.patterns[0];
  assert.equal(savedBoundary.length, '33333333333333333/100000000000000000');
  assert.equal(savedBoundary.notes[0].duration, savedBoundary.length);

  const report = run(['render', output, 'turn-and-answer.wav'], scratch);
  const wave = await read('turn-and-answer.wav');
  assert.ok(report.peak > 0.001 && report.clippedSamples === 0);
  const reference = structuredClone(envelope);
  // Render the same beat math written by hand as ordinary project notes.
  for (const [index, pattern] of reference.project.patterns.entries()) {
    pattern.notes = pattern.notes.map((note, n) => {
      const [start, duration, pitch, velocity] = expected[index][n];
      return {id: note.id, start, duration, pitch, velocity};
    });
  }
  await writeJSON('motif-reference.aya', reference);
  run(['render', 'motif-reference.aya', 'motif-reference.wav'], scratch);
  assert.deepEqual(await read('motif-reference.wav'), wave);

  for (const [alter, errorCode, errorText] of [
    [value => {value.patterns[0].notes = [];}, 'parse', /motif.*Choose one/],
    [value => {value.patterns[0].generator = {};}, 'parse', /motif.*Choose one/],
    [value => {value.patterns[0].motif.unit = [1, 0];}, 'parse', /unit\[1\]/],
    [value => {value.patterns[0].motif.cells = [];}, 'parse', /cells.*at least one/],
    [value => {value.patterns[0].motif.cells = [3, 3, 0, 1];}, 'parse', /cells\[2\]/],
    [value => {value.patterns[0].motif.cells = [3, 3, 1, 2];}, 'parse', /cells.*past the pattern length/],
    [value => {value.patterns[0].motif.pitches = [74];}, 'parse', /pitches.*per cell/],
    [value => {value.patterns[0].motif.pitches[0] = 140;}, 'parse', /pitches\[0\]/],
    [value => {value.patterns[0].motif.velocities = [1];}, 'parse', /velocities.*per cell/],
    [value => {value.patterns[2].motif.velocities[1] = -0.1;}, 'parse', /velocities\[1\]/],
    [value => {value.patterns[0].motif.gate = [4, 3];}, 'parse', /gate.*at most 1/],
    [value => {value.patterns[0].motif.gate = 0.0000001;}, 'subsample-note', /同じサンプル位置/],
    [value => {value.patterns[0].motif.swing = [1, 0];}, 'parse', /swing\[1\]/],
    [value => {value.patterns[0].motif.rotateCells = 0.5;}, 'parse', /rotateCells/],
    [value => {value.patterns[0].motif.pulses = [2];}, 'parse', /motif\.pulses.*Unknown/],
    [value => {value.tracks[1].patch.wobbleRate = 4.01;}, 'range', /4/]
  ]) {
    const invalid = structuredClone(score);
    alter(invalid);
    await writeJSON('bad-motif.score.json', invalid);
    const errors = run(['build', 'bad-motif.score.json', output], scratch, 1);
    assert.ok(errors.some(error => error.code === errorCode && errorText.test(error.message)), JSON.stringify(errors));
    assert.deepEqual(await read(output), saved);
  }
  return {authored: summary.authoredNotes, resolved: summary.resolvedNotes, matchesHandwrittenWave: true};
}

async function checkExactBeats(schema, scratch) {
  const score = structuredClone(schema.example);
  score.tempo = 128;
  score.bars = 1;
  score.tracks[0].automation = [{parameter: 'gain', points: [['1/3', 0.5]]}];
  score.patterns[0] = {id: 'motif', length: '2/3', notes: [['7/24', 0.125, 60, 0.8]]};
  score.clips = [{track: 'lead', pattern: 'motif', at: 0, length: '2/3'}];
  const write = (name, value) => fs.writeFile(path.join(scratch, name), JSON.stringify(value));
  const read = (name) => fs.readFile(path.join(scratch, name));
  await write('exact-beat.score.json', score);
  run(['build', 'exact-beat.score.json', 'exact-beat.aya'], scratch);
  const original = await read('exact-beat.aya');
  const {project} = JSON.parse(original);
  assert.equal(project.patterns[0].notes[0].start, '7/24');
  assert.equal(project.patterns[0].notes[0].duration, 0.125);
  assert.equal(project.patterns[0].length, '2/3');
  assert.equal(project.clips[0].length, '2/3');
  assert.equal(project.tracks[0].automation[0].points[0].beat, '1/3');

  // 48,000 * 60 / 128 = 22,500 frames per beat. 7/24 is the half-even tie
  // between 6562 and 6563. The historical decimal is just above the tie.
  await write('beat-scope.json', {trackId: 'lead',start: '7/24',end: 1});
  const exact = run(['query', 'exact-beat.aya', 'beat-scope.json'], scratch);
  assert.equal(exact.notes[0].start, '7/24');
  assert.equal(exact.startFrame, 6562);
  const legacy = original.toString('utf8').replace('"7/24"', '0.2916666666666667');
  await fs.writeFile(path.join(scratch, 'legacy-beat.aya'), legacy);
  await write('beat-scope.json', {trackId: 'lead',start: 0.2916666666666667,end: 1});
  const legacyQuery = run(['query', 'legacy-beat.aya', 'beat-scope.json'], scratch);
  assert.equal(legacyQuery.notes[0].start, '2916666666666667/10000000000000000');
  assert.equal(legacyQuery.startFrame, 6563);

  const mixer = run(['mixer', 'exact-beat.aya'], scratch);
  await write('beat-mixer.json', mixer);
  run(['mixer', 'exact-beat.aya', 'beat-mixer.json', 'exact-resaved.aya'], scratch);
  run(['mixer', 'legacy-beat.aya', 'beat-mixer.json', 'legacy-resaved.aya'], scratch);
  assert.deepEqual(await read('exact-resaved.aya'), original);
  for (const kind of ['exact','legacy']) {
    run(['render', `${kind}-beat.aya`, `${kind}-beat.wav`], scratch);
    run(['render', `${kind}-resaved.aya`, `${kind}-resaved.wav`], scratch);
    assert.deepEqual(await read(`${kind}-beat.wav`), await read(`${kind}-resaved.wav`));
  }
  assert.notDeepEqual(await read('exact-beat.wav'), await read('legacy-beat.wav'));
  return {exactFrame: exact.startFrame, legacyFrame: legacyQuery.startFrame};
}

async function checkContour(schema, scratch) {
  assert.ok(schema.commands.includes('contour INPUT.json'));
  const recovery = schema.contourExample.phrases[0];
  const fractional = [
    {suggested: 60.25, allowed: [60.5, 60.25]},
    {suggested: 66.25, allowed: [65, 66.25]},
    {suggested: 64, allowed: [64, 64.5]},
    {suggested: 62, allowed: [62]}
  ];
  const tie = [{suggested: 60.5, allowed: [61, 60, 61]}];
  const phrases = [recovery, fractional, tie];
  const input = 'contour.json';
  const write = (value) => fs.writeFile(path.join(scratch, input), JSON.stringify(value), 'utf8');
  await write({phrases});
  const result = run(['contour', input], scratch);
  assert.deepEqual(result.phrases, [[60, 64, 68, 67], [60.25, 66.25, 64, 62], [60]]);

  // Cost each complete tune independently of the solver's prefix pruning.
  const tuneCost = (stresses, tune) => tune.reduce((sum, pitch, index) => {
    const deviation = Math.abs(pitch - stresses[index].suggested);
    if (index === 0) return 2 * deviation;
    const interval = pitch - tune[index - 1];
    const desired = stresses[index].suggested - stresses[index - 1].suggested;
    const prior = index > 1 ? tune[index - 1] - tune[index - 2] : 0;
    const failedRecovery = Math.abs(prior) >= 5 && interval !== 0 && (prior * interval > 0 || Math.abs(interval) > 3);
    return sum + 3 * deviation + 2 * Math.abs(interval - desired) + Math.max(0, Math.abs(interval) - 7) ** 2
      + (failedRecovery ? 11 : 0);
  }, 0);
  for (const [index, phrase] of phrases.entries()) {
    const tunes = phrase.reduce((prefixes, stress) => prefixes.flatMap(prefix =>
      stress.allowed.map(pitch => [...prefix, pitch])), [[]]);
    const picked = result.phrases[index];
    assert.ok(tunes.some(tune => tune.every((pitch, n) => pitch === picked[n])));
    assert.equal(tuneCost(phrase, picked), Math.min(...tunes.map(tune => tuneCost(phrase, tune))));
  }
  assert.ok(tuneCost(recovery, result.phrases[0]) < tuneCost(recovery, recovery.map(stress => stress.suggested)));
  const reordered = phrases.map(phrase => phrase.map(stress => ({...stress, allowed: [...stress.allowed].reverse()})));
  await write({phrases: reordered});
  assert.deepEqual(run(['contour', input], scratch), result);

  for (const [stress, message] of [
    [{suggested: 60, allowed: []}, /allowed.*at least one/],
    [{suggested: 60, allowed: [128]}, /allowed\[0\]/],
    [{suggested: null, allowed: [60]}, /suggested/]
  ]) {
    await write({phrases: [[stress]]});
    const errors = run(['contour', input], scratch, 1);
    assert.ok(errors.some(error => error.path === 'contour' && error.code === 'parse' && message.test(error.message)),
      JSON.stringify(errors));
  }
  return result.phrases.length;
}

const parent = path.resolve('.work');
await fs.mkdir(parent, {recursive: true});
const scratch = await fs.mkdtemp(path.join(parent, '譜面 検査-'));
try {
  const schema = run(['schema'], scratch);
  assert.equal(schema.version, 1);
  assert.ok(schema.instruments.includes('sample'));
  const score = structuredClone(schema.example);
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

  // Realistic settings-only round trip. The agent never has to reproduce
  // project notes, generator IDs or the bytes of an embedded sample.
  const mixerGuide = run(['schema','mixer'], scratch);
  assert.equal(new Set(mixerGuide.processorDefaults.map(p => p.type)).size,11);
  assert.ok(mixerGuide.processorDefaults.every(p => !p.error && p.bypass === false));
  const untouched = run(['mixer',output], scratch);
  assert.deepEqual(untouched,{tracks:[],buses:[],master:[]});
  const mix = {...mixerGuide.example,tracks:[{id:'sample-track',sends:[{to:'room'}]}],
    buses:[{id:'room',inserts:[{type:'reverb',mix:1,decay:.9}]}]};
  await writeScore('mix.json',mix);
  const mixed = run(['mixer',output,'mix.json','mix.aya'],scratch);
  assert.deepEqual(mixed.buses,['room']);
  assert.equal(run(['mixer','mix.aya'],scratch).buses[0].inserts[0].decay,.9);
  const cue = run(['schema','conductor'],scratch).example;
  await writeScore('clock.json',cue);
  const retimed = run(['conductor','mix.aya','clock.json','timed.aya'],scratch);
  assert.equal(retimed.markers.find(m=>m.name==='Cut').frame,57600);
  const timed = JSON.parse(await fs.readFile(path.join(scratch,'timed.aya'))).project;
  assert.deepEqual(run(['conductor','timed.aya'],scratch),timed.conductor);
  assert.deepEqual(run(['mixer','timed.aya'],scratch),timed.mixer);
  assert.deepEqual({...project,conductor:timed.conductor,mixer:timed.mixer},timed);
  const knownGood = await fs.readFile(path.join(scratch,'timed.aya'));
  await writeScore('cycle.json',{buses:[{id:'room',output:'room'}]});
  run(['mixer',output,'cycle.json','timed.aya'],scratch,1);
  await writeScore('clock.json',{anchors:[{beat:1,seconds:0}]});
  run(['conductor',output,'clock.json','timed.aya'],scratch,1);
  run(['mixer',output,'mix.json',output],scratch,1);
  assert.deepEqual(await fs.readFile(path.join(scratch,'timed.aya')),knownGood);
  assert.deepEqual(await fs.readFile(path.join(scratch,output)),saved);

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
    }, 'subsample-automation', /同じサンプル位置/],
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
  const motif = await checkMotifs(schema, scratch);
  const beatRoundTrip = await checkExactBeats(schema, scratch);
  const contours = await checkContour(schema, scratch);
  const clocks = await checkClocks(scratch);
  console.log(JSON.stringify({project: built.title, notes: built.resolvedNotes, wave, motif, beatRoundTrip, contours, clocks, restrictedPath: true}));
} finally {
  await fs.rm(scratch, {recursive: true, force: true});
}
