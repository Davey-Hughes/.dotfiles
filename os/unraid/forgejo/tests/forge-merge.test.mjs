import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

import {
  parseTarget,
  readToken,
  sameWrapper,
} from '../forge-merge.mjs';

const redextape = {
  host: 'forge.daveynet.xyz',
  owner: 'davey',
  repo: 'redextape',
  number: 224,
};

test('a bare number takes owner and repo from the origin remote', () => {
  for (const origin of [
    'ssh://git@git.daveynet.xyz/davey/redextape.git',
    'git@git.daveynet.xyz:davey/redextape.git',
    'https://forge.daveynet.xyz/davey/redextape.git',
  ]) {
    assert.deepStrictEqual(parseTarget('224', origin), redextape);
  }
});

test('a PR URL carries its own host, owner, repo and number', () => {
  assert.deepStrictEqual(
    parseTarget('https://forge.daveynet.xyz/davey/portfolio/pulls/7', null),
    { host: 'forge.daveynet.xyz', owner: 'davey', repo: 'portfolio', number: 7 },
  );
});

test('a remote on another host is refused, naming the remote', () => {
  assert.throws(
    () => parseTarget('224', 'git@github.com:x/y.git'),
    /git@github\.com:x\/y\.git/,
  );
});

test('credentials in an https origin are ignored', () => {
  assert.deepStrictEqual(
    parseTarget('224', 'https://davey:SECRETTOKEN@forge.daveynet.xyz/davey/redextape.git'),
    redextape,
  );
});

test('a refusal never echoes credentials from the remote', () => {
  for (const origin of [
    'https://davey:SECRETTOKEN@github.com/x/y.git',
    'ssh://git:SECRETTOKEN@github.com/x/y.git',
    'https://davey:SECRETTOKEN@forge.daveynet.xyz/only-one-segment',
  ]) {
    assert.throws(
      () => parseTarget('224', origin),
      (err) => /github\.com|forge\.daveynet\.xyz/.test(err.message) && !/SECRET|davey:/.test(err.message),
    );
  }
});

test('a PR URL on another host is refused', () => {
  assert.throws(
    () => parseTarget('https://evil.example/o/r/pulls/1', null),
    /evil\.example/,
  );
});

test('a bare number without an origin is refused', () => {
  assert.throws(() => parseTarget('224', null), /origin/);
});

test('a target that is neither a number nor a PR URL is refused', () => {
  assert.throws(() => parseTarget('abc', 'git@git.daveynet.xyz:a/b.git'), /abc/);
  assert.throws(
    () => parseTarget('https://forge.daveynet.xyz/davey/portfolio/issues/7', null),
    /issues\/7/,
  );
});

const teaConfig = `logins:
    - name: other
      url: https://example.org
      token: other-token
      user: someone
    - name: daveynet
      url: https://forge.daveynet.xyz
      token: tea-token
      default: false
      user: davey
preferences:
    editor: false
`;

test('FORGEJO_TOKEN wins over the tea config', () => {
  assert.strictEqual(
    readToken({ FORGEJO_TOKEN: 't1' }, teaConfig, 'forge.daveynet.xyz'),
    't1',
  );
});

test('the tea login whose url matches the host supplies the token', () => {
  assert.strictEqual(readToken({}, teaConfig, 'forge.daveynet.xyz'), 'tea-token');
  assert.strictEqual(readToken({ FORGEJO_TOKEN: '' }, teaConfig, 'example.org'), 'other-token');
});

test('no token when nothing matches', () => {
  assert.strictEqual(readToken({}, teaConfig, 'git.example.com'), null);
  assert.strictEqual(readToken({}, null, 'forge.daveynet.xyz'), null);
  assert.strictEqual(readToken({}, '', 'forge.daveynet.xyz'), null);
});

test('sameWrapper compares bytes', () => {
  const a = new TextEncoder().encode('export const WIDTH = 72;\n');
  const b = a.slice();
  assert.strictEqual(sameWrapper(a, b), true);
  b[3] ^= 1;
  assert.strictEqual(sameWrapper(a, b), false);
});

test('the launcher works through a symlink', () => {
  const launcher = fileURLToPath(
    new URL('../../../../home/.local/bin/forge-merge', import.meta.url),
  );
  const link = join(mkdtempSync(join(tmpdir(), 'forge-merge-')), 'forge-merge');
  symlinkSync(launcher, link);
  const run = spawnSync(process.execPath, [link, '--dry-run'], { encoding: 'utf8' });
  assert.strictEqual(run.status, 2);
  assert.match(run.stderr, /usage: forge-merge/);
});
