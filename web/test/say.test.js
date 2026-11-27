import test from 'node:test';
import assert from 'node:assert/strict';
import { Depth, Say } from '../src/say.js';
import { fmt } from '../src/util.js';

test('fmt matches printf', () => {
  assert.equal(fmt(4.49, 1), '4.5');
  assert.equal(fmt(0.25, 1), '0.2'); // exact tie -> even
  assert.equal(fmt(0.35, 1), '0.3'); // 0.35 is below .35 in binary
  assert.equal(fmt(9.5, 0), '10');
  assert.equal(fmt(-1.25, 1), '-1.2');
  assert.equal(fmt(41.52, 0), '42');
});
test('bands (same cases as ios/tests)', () => {
  assert.equal(Depth.band(4.49), 'Chest to shoulder-deep');
  assert.equal(Depth.band(4.7), 'Chest to shoulder-deep');
  assert.equal(Depth.band(0.3), 'Ankle-deep');
  assert.equal(Depth.band(5.5), 'Neck-deep, over the mouth');
  assert.equal(Depth.band(6), "Over an adult's head");
  assert.equal(Depth.feet(0.5), '6 in');
});
test('water sentence', () => {
  assert.equal(Say.water([{ label: '100-year flood', depth: 9 - 4.51 }, { label: 'water now', depth: -2 }, { label: 'record crest', depth: null }]),
    '100-year flood: about 4.5 ft at this spot (chest to shoulder-deep on an adult); water now: dry here (water stays 2.0 ft below ground); record crest: no estimate here.');
});
