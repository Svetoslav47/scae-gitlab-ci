import { test } from 'node:test';
import assert from 'node:assert/strict';
import { orbitalSpeed } from '../src/orbit.js';

test('ISS altitude (~420 km) gives about 7.66 km/s', () => {
  assert.ok(Math.abs(orbitalSpeed(420_000) - 7660) < 10);
});

test('rejects negative altitude', () => {
  assert.throws(() => orbitalSpeed(-1), RangeError);
});
