// Unit tests of src/utils/fork-version.ts, run by Node's own test runner (pnpm run test in
// gui/app; Node runs the TypeScript itself, from 22.6 with --experimental-strip-types, which the
// script passes for CI's Node 22.17). Outside src so that the GUI's tsc and ESLint,
// which do not allow ".ts" import paths, leave it alone.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  compareForkVersions,
  isNewerForkVersion,
  newestForkVersion,
  parseForkVersion,
} from '../src/utils/fork-version.ts';

test('parses fork tags, firmware versions and upstream versions', () => {
  assert.deepEqual(parseForkVersion('v22.0.0-rc.6-mag.1'), {
    upstream: '22.0.0-rc.6',
    fork: 1,
  });
  assert.deepEqual(parseForkVersion('22.0.0-mag.12'), { upstream: '22.0.0', fork: 12 });
  assert.deepEqual(parseForkVersion('0.7.4-mag.2'), { upstream: '0.7.4', fork: 2 });
  assert.deepEqual(parseForkVersion('v22.0.0-rc.6'), {
    upstream: '22.0.0-rc.6',
    fork: 0,
  });
  assert.deepEqual(parseForkVersion('0.6.9'), { upstream: '0.6.9', fork: 0 });
  assert.deepEqual(parseForkVersion(' v22.1.0-mag.3 '), {
    upstream: '22.1.0',
    fork: 3,
  });
  assert.deepEqual(parseForkVersion('0.7.4-mag.2+abc'), { upstream: '0.7.4', fork: 2 });
});

test('refuses what is not a version', () => {
  for (const bad of [
    '',
    'v',
    'raw-magnetometer',
    'git-62321e5',
    'UNKNOWN',
    '22.0',
    'vv22.0.0',
    '=22.0.0',
    '22.0.0-mag.',
    '22.0.0-mag.01',
    'mag.1',
    '-mag.1',
    'e44f998f',
  ]) {
    assert.equal(parseForkVersion(bad), null, bad);
  }
});

test('orders by the upstream version first, prereleases included', () => {
  const ascending = [
    'v21.9.9-mag.7',
    'v22.0.0-rc.5-mag.3',
    'v22.0.0-rc.6',
    'v22.0.0-rc.6-mag.1',
    'v22.0.0-rc.6-mag.2',
    'v22.0.0-rc.6-mag.10',
    'v22.0.0-rc.9-mag.1',
    'v22.0.0-rc.10-mag.1',
    'v22.0.0',
    'v22.0.0-mag.1',
    'v22.0.1-mag.1',
    'v22.1.0',
  ];
  for (let i = 0; i < ascending.length; i++) {
    for (let j = 0; j < ascending.length; j++) {
      const expected = Math.sign(i - j);
      assert.equal(
        compareForkVersions(ascending[i], ascending[j]),
        expected,
        `${ascending[i]} vs ${ascending[j]}`
      );
    }
  }
  // semver.coerce would have dropped all of it
  assert.equal(isNewerForkVersion('v22.0.0-rc.6-mag.2', 'v22.0.0-rc.6-mag.1'), true);
  assert.equal(isNewerForkVersion('v22.0.0-mag.1', 'v22.0.0-rc.9-mag.4'), true);
  assert.equal(isNewerForkVersion('v22.0.0-rc.10-mag.1', 'v22.0.0-rc.9-mag.5'), true);
});

test('the leading v and build metadata do not matter', () => {
  assert.equal(compareForkVersions('v0.7.4-mag.1', '0.7.4-mag.1'), 0);
  assert.equal(compareForkVersions('0.7.4-mag.1+build.5', '0.7.4-mag.1'), 0);
});

test('a tracker on official or older firmware gets the fork firmware, a newer one does not', () => {
  // Firmware release v0.7.4-mag.2 against what trackers report
  assert.equal(isNewerForkVersion('0.7.4-mag.2', '0.7.4'), true);
  assert.equal(isNewerForkVersion('0.7.4-mag.2', '0.7.3'), true);
  assert.equal(isNewerForkVersion('0.7.4-mag.2', '0.7.4-mag.1'), true);
  assert.equal(isNewerForkVersion('0.7.4-mag.2', '0.7.4-mag.2'), false);
  assert.equal(isNewerForkVersion('0.7.4-mag.2', '0.7.5'), false);
  assert.equal(isNewerForkVersion('0.7.4-mag.2', '0.7.4-mag.3'), false);
});

test('anything that is not a version is never newer nor older', () => {
  assert.equal(compareForkVersions('raw-magnetometer', '0.7.4'), null);
  assert.equal(compareForkVersions('0.7.4', ''), null);
  assert.equal(isNewerForkVersion('0.7.4-mag.1', 'raw-magnetometer'), false);
  assert.equal(isNewerForkVersion('', 'v22.0.0-rc.6-mag.1'), false);
  // A development build has no tag: nothing is newer than it
  assert.equal(isNewerForkVersion('v22.0.0-rc.6-mag.2', ''), false);
});

test('picks the newest release whatever the order of the list', () => {
  assert.equal(
    newestForkVersion([
      'v22.0.0-rc.6-mag.2',
      'nightly',
      'v22.0.0-rc.6-mag.10',
      'v22.0.0-rc.6-mag.9',
      'v22.0.0-rc.5-mag.30',
    ]),
    'v22.0.0-rc.6-mag.10'
  );
  assert.equal(newestForkVersion(['nightly', '']), null);
  assert.equal(newestForkVersion([]), null);
});
