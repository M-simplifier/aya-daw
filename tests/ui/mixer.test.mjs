import test from 'node:test';
import assert from 'node:assert/strict';
import {applyMixerEdit, removeMixerTrack} from '../../web/mixer.js';
import {blankProject, History, makeTrack, removeTrack} from '../../web/model.js';

function song(trackIds = ['lead', 'river', 'pulse']) {
  const project = blankProject();
  project.tracks = trackIds.map((id, index) => ({...makeTrack(index), id, name: id}));
  return project;
}

function bus(project, name) {
  applyMixerEdit(project, {action: 'add-bus', value: name});
}

function edit(project, kind, id, action, fields = {}) {
  applyMixerEdit(project, {kind, id, action, ...fields});
}

test('v1 stems keep their original source controls and mix edits have ordinary undo', () => {
  const original = song();
  const history = new History(original);
  const draft = structuredClone(original);
  edit(draft, 'track', 'lead', 'gain', {value: 1});
  assert.equal(draft.mixer, undefined);
  edit(draft, 'track', 'lead', 'gain', {value: 1.375});
  edit(draft, 'track', 'lead', 'strip', {field: 'pan', value: -0.237});
  edit(draft, 'track', 'lead', 'strip', {field: 'width', value: 0});
  edit(draft, 'master', 'master', 'gain', {value: 2});
  assert.deepEqual(draft.mixer.tracks, [{id: 'lead', gain: 1.375, pan: -0.237, width: 0}]);
  assert.deepEqual(draft.tracks, original.tracks);
  assert.equal(draft.masterGain, 2);
  history.commit(draft, 'mix');
  history.undo();
  assert.deepEqual(history.present, original);
  assert.equal(history.present.mixer, undefined);
  history.redo();
  assert.deepEqual(history.present, draft);
});

test('mute toggles on existing mixer strips and clears legacy source mute explicitly', () => {
  const project = song();
  project.tracks[0].mute = true;
  edit(project, 'track', 'lead', 'gain', {value: 0.5});
  edit(project, 'track', 'lead', 'mute');
  assert.equal(project.tracks[0].mute, false);
  assert.equal(project.mixer.tracks[0].mute, undefined);
  edit(project, 'track', 'lead', 'mute');
  assert.equal(project.mixer.tracks[0].mute, true);
  assert.equal(project.tracks[0].mute, false);
  edit(project, 'track', 'lead', 'mute');
  assert.equal(project.mixer.tracks[0].mute, false);
  edit(project, 'track', 'pulse', 'solo');
  assert.equal(project.tracks[2].solo, true);
});

test('routing admits serial buses and excludes duplicate or cyclic signal edges', () => {
  const project = song();
  bus(project, '残響');
  bus(project, 'group');
  bus(project, '');
  assert.deepEqual(project.mixer.buses.map(channel => channel.id), ['残響', 'group', 'バス1']);
  const rejects = name => assert.throws(() => bus(project, name));
  rejects('残響');
  rejects('lead');
  rejects('master');
  rejects('spaces rejected');
  edit(project, 'track', 'lead', 'output', {value: 'group'});
  edit(project, 'track', 'lead', 'add-send', {value: '残響'});
  edit(project, 'track', 'lead', 'send-gain', {index: 0, value: 0.3125});
  edit(project, 'track', 'lead', 'send-pre', {index: 0, value: 'pre'});
  edit(project, 'bus', '残響', 'output', {value: 'group'});
  const accepted = structuredClone(project);
  assert.throws(() => edit(project, 'track', 'lead', 'add-send', {value: '残響'}), /送信/);
  assert.throws(() => edit(project, 'track', 'lead', 'send-target', {index: 0, value: 'group'}), /送信/);
  assert.throws(() => edit(project, 'track', 'lead', 'output', {value: '残響'}), /出力/);
  assert.throws(() => edit(project, 'bus', 'group', 'add-send', {value: '残響'}), /送信/);
  assert.deepEqual(project, accepted);
  edit(project, 'track', 'lead', 'send-target', {index: 0, value: 'バス1'});
  assert.deepEqual(project.mixer.tracks[0].sends, [{to: 'バス1', gain: 0.3125, pre: true}]);
});

test('active sidechains participate in routing cycles and bypass allows safe rewiring', () => {
  const project = song();
  bus(project, 'room');
  bus(project, 'bed');
  edit(project, 'track', 'lead', 'output', {value: 'room'});
  edit(project, 'track', 'river', 'output', {value: 'bed'});
  edit(project, 'track', 'river', 'add-insert', {value: 'dynamicEq', insertId: 'duck'});
  edit(project, 'track', 'river', 'insert-key', {index: 0, value: 'room'});
  assert.throws(() => edit(project, 'bus', 'bed', 'output', {value: 'room'}), /出力/);
  assert.throws(() => edit(project, 'track', 'river', 'insert-key', {index: 0, value: 'river'}), /サイドチェイン/);
  edit(project, 'track', 'river', 'insert-bypass', {index: 0});
  edit(project, 'bus', 'bed', 'output', {value: 'room'});
  assert.throws(() => edit(project, 'track', 'river', 'insert-bypass', {index: 0}), /循環/);
  assert.equal(project.mixer.tracks[1].inserts[0].bypass, true);
  edit(project, 'track', 'river', 'insert-key', {index: 0, value: 'pulse'});
  edit(project, 'track', 'river', 'insert-bypass', {index: 0});
  edit(project, 'master', 'master', 'add-insert', {value: 'compressor', insertId: 'glue'});
  edit(project, 'master', 'master', 'insert-key', {index: 0, value: 'bed'});
  assert.equal(project.mixer.master[0].key, 'bed');
});

test('bus and track removal clean the affected routes and detector keys', () => {
  const project = song();
  bus(project, 'room');
  bus(project, 'group');
  edit(project, 'track', 'lead', 'output', {value: 'group'});
  edit(project, 'track', 'river', 'add-send', {value: 'group'});
  edit(project, 'bus', 'room', 'output', {value: 'group'});
  edit(project, 'bus', 'group', 'add-insert', {value: 'compressor', insertId: 'compress'});
  edit(project, 'bus', 'group', 'insert-key', {index: 0, value: 'lead'});
  edit(project, 'master', 'master', 'add-insert', {value: 'compressor', insertId: 'master-glue'});
  edit(project, 'master', 'master', 'insert-key', {index: 0, value: 'group'});

  const afterTrack = removeMixerTrack(removeTrack(project, 'lead'), 'lead');
  assert.ok(project.mixer.tracks.some(channel => channel.id === 'lead'));
  assert.equal(project.mixer.buses[1].inserts[0].key, 'lead');
  assert.ok(afterTrack.mixer.tracks.every(channel => channel.id !== 'lead'));
  assert.equal(afterTrack.mixer.buses[1].inserts[0].key, undefined);

  edit(project, 'bus', 'group', 'remove-bus');
  assert.equal(project.mixer.tracks[0].output, undefined);
  assert.deepEqual(project.mixer.tracks[1].sends, []);
  assert.deepEqual(project.mixer.buses, [{id: 'room'}]);
  assert.deepEqual(project.mixer.master, [{type: 'compressor', id: 'master-glue'}]);
});

test('insert moves preserve stable IDs and precise values, including previously omitted defaults', () => {
  const project = song();
  edit(project, 'master', 'master', 'add-insert', {value: 'highShelf', insertId: 'shelf'});
  edit(project, 'master', 'master', 'add-insert', {value: 'limiter', insertId: 'limit'});
  edit(project, 'master', 'master', 'insert-parameter', {index: 0, field: 'gainDb', value: -0.731});
  edit(project, 'master', 'master', 'insert-bypass', {index: 0});
  edit(project, 'master', 'master', 'move-insert', {index: 0, direction: 1});
  assert.deepEqual(project.mixer.master, [{type: 'limiter', id: 'limit'},
    {type: 'highShelf', id: 'shelf', bypass: true, gainDb: -0.731}]);
  const accepted = structuredClone(project);
  for (const value of [1, NaN, -25]) {
    assert.throws(() => edit(project, 'master', 'master', 'insert-parameter', {index: 0, field: 'ceilingDb', value}));
  }
  assert.throws(() => edit(project, 'master', 'master', 'insert-parameter', {index: 0, field: 'mix', value: 1}));
  assert.deepEqual(project, accepted);
});

test('route and processor limits include bypassed processors and all signal paths', () => {
  const trackIds = Array.from({length: 9}, (_, i) => `track${i}`);
  const project = song(trackIds);
  for (let i = 0; i < 16; i++) bus(project, `bus${i}`);
  assert.throws(() => bus(project, 'bus16'), /16/);
  for (const id of trackIds.slice(0, 8)) {
    for (let send = 0; send < 8; send++) edit(project, 'track', id, 'add-send', {value: `bus${send}`});
  }
  assert.throws(() => edit(project, 'track', trackIds[0], 'add-send', {value: 'bus8'}), /送信/);
  assert.throws(() => edit(project, 'track', trackIds[8], 'add-send', {value: 'bus8'}), /送信/);

  for (let i = 0; i < 8; i++) {
    edit(project, 'master', 'master', 'add-insert', {value: i % 2 ? 'delay' : 'reverb'});
    edit(project, 'master', 'master', 'insert-bypass', {index: i});
  }
  assert.throws(() => edit(project, 'bus', 'bus0', 'add-insert', {value: 'delay'}), /合計8/);
  for (let i = 0; i < 4; i++) edit(project, 'master', 'master', 'add-insert', {value: 'saturator'});
  assert.throws(() => edit(project, 'master', 'master', 'add-insert', {value: 'highpass'}), /12/);
  for (let i = 0; i < 52; i++) edit(project, 'track', trackIds[i % trackIds.length], 'add-insert', {value: 'highpass'});
  assert.throws(() => edit(project, 'bus', 'bus0', 'add-insert', {value: 'lowpass'}), /64/);
});
