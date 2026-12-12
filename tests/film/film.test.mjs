import assert from 'node:assert/strict';
import test from 'node:test';
import {decodeFilmSettings, filmMediaPosition, filmRate, formatFilmTime} from '../../web/film.js';

test('fractional cue times survive display rounding across a minute boundary', () => {
  assert.deepEqual([0, 1.2, 15.2, 40.2, 59.9996, 120.001].map(formatFilmTime), [
    '00:00.000', '00:01.200', '00:15.200', '00:40.200', '01:00.000', '02:00.001',
  ]);
});

test('offsets place the source on a half-open region of the song clock', () => {
  assert.deepEqual(filmMediaPosition(0.3, 0.5, 12), {seconds: 0, inRange: false});
  assert.deepEqual(filmMediaPosition(0.5, 0.5, 12), {seconds: 0, inRange: true});
  assert.deepEqual(filmMediaPosition(1.2, 0.2, 12), {seconds: 1, inRange: true});
  assert.deepEqual(filmMediaPosition(0, -0.125, 12), {seconds: 0.125, inRange: true});
  assert.deepEqual(filmMediaPosition(12.5, 0.5, 12), {seconds: 12, inRange: false});
});

test('rate correction has a dead zone and a bounded sign-directed range', () => {
  assert.equal(filmRate(0.013), 1);
  assert.equal(filmRate(-0.013), 1);
  assert.ok(filmRate(0.033) > 1);
  assert.ok(filmRate(-0.033) < 1);
  assert.equal(filmRate(5), 1.04);
  assert.equal(filmRate(-5), 0.96);
  assert.equal(filmRate(0.006, true), 1);
  assert.ok(filmRate(0.033, true) > filmRate(0.033));
  assert.equal(filmRate(5, true), 1.12);
  assert.equal(filmRate(-5, true), 0.88);
});

const settings = {
  version: 1,
  video: {offset: -0.042, volume: 0, muted: false},
  ambience: {offset: 1.2, volume: 0.35, muted: true},
};

test('settings retain only the synchronization values, omitting file and project metadata', () => {
  assert.deepEqual(decodeFilmSettings({
    ...settings,
    name: 'discarded.webm',
    location: 'discarded',
    video: {...settings.video, path: 'discarded'},
    markers: [{seconds: 1.2, label: 'cue stored in the project'}],
  }), settings);
});

test('settings reject malformed offsets, controls and incompatible versions', () => {
  for (const bad of [
    null, {}, {...settings, version: 2}, {...settings, ambience: null},
    {...settings, video: {...settings.video, muted: ''}},
    {...settings, video: {...settings.video, volume: -1}},
    {...settings, video: {...settings.video, offset: '1.2'}},
    {...settings, ambience: {...settings.ambience, offset: Infinity}},
  ]) {
    assert.throws(() => decodeFilmSettings(bad));
  }
});
