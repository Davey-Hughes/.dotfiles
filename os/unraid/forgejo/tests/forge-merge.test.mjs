import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { mock, test } from 'node:test';
import { fileURLToPath } from 'node:url';

import {
  main,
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
    'ssh://git.daveynet.xyz/davey/redextape.git',
    'git.daveynet.xyz:davey/redextape.git',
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

// A stand-in for gt on PATH. Like `gt auth token` for an instance it is logged in to, it prints
// the token, newline and all, but only for forge.daveynet.xyz asked for the way forge-merge asks.
const gtDir = mkdtempSync(join(tmpdir(), 'forge-merge-gt-'));
writeFileSync(
  join(gtDir, 'gt'),
  '#!/bin/sh\n' +
    '[ "$*" = "auth token --host https://forge.daveynet.xyz --no-input" ] || exit 1\n' +
    'echo gt-token\n',
);
chmodSync(join(gtDir, 'gt'), 0o755);
const noGtDir = mkdtempSync(join(tmpdir(), 'forge-merge-nogt-'));

test('FORGEJO_TOKEN wins over gt', () => {
  assert.strictEqual(readToken({ FORGEJO_TOKEN: 't1', PATH: gtDir }, 'forge.daveynet.xyz'), 't1');
});

test('gt supplies the token for the host', () => {
  assert.strictEqual(readToken({ PATH: gtDir }, 'forge.daveynet.xyz'), 'gt-token');
  assert.strictEqual(readToken({ FORGEJO_TOKEN: '', PATH: gtDir }, 'forge.daveynet.xyz'), 'gt-token');
});

test('no token when gt has none for the host', () => {
  assert.strictEqual(readToken({ PATH: gtDir }, 'git.example.com'), null);
});

test('no token when gt is not installed', () => {
  assert.strictEqual(readToken({ PATH: noGtDir }, 'forge.daveynet.xyz'), null);
});

test('without a token, forge-merge says how to get one and asks the forge nothing', async () => {
  const fetchStub = mock.method(globalThis, 'fetch', async () => new Response('{}', { status: 401 }));
  const error = mock.method(console, 'error', () => {});
  try {
    const code = await main(['--dry-run', 'https://forge.daveynet.xyz/davey/redextape/pulls/9'], {
      PATH: noGtDir,
    });
    assert.strictEqual(code, 1);
    assert.strictEqual(
      error.mock.calls.map((c) => c.arguments.join(' ')).join('\n'),
      'no token for forge.daveynet.xyz: set FORGEJO_TOKEN or run gt auth login',
    );
    assert.strictEqual(fetchStub.mock.callCount(), 0);
  } finally {
    fetchStub.mock.restore();
    error.mock.restore();
  }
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

const wrapperBytes = readFileSync(
  fileURLToPath(new URL('../custom/public/assets/js/wrap-commit.js', import.meta.url)),
);

// Runs main() against a stubbed fetch. `merge` answers the POST, `after`
// answers the GET that follows it.
async function mergeFlow({ merge, after }) {
  const posts = [];
  let pulls = 0;
  const fetchStub = mock.method(globalThis, 'fetch', async (url, init = {}) => {
    const { pathname } = new URL(url);
    if (pathname === '/assets/js/wrap-commit.js') return new Response(wrapperBytes);
    if (pathname.endsWith('/merge')) {
      posts.push(JSON.parse(init.body));
      return merge();
    }
    pulls++;
    if (pulls === 1) {
      return new Response(
        JSON.stringify({
          state: 'open',
          merged: false,
          title: ' Wrap it ',
          body: 'a description',
          head: { sha: 'abc123' },
        }),
        { status: 200 },
      );
    }
    return after();
  });
  const log = mock.method(console, 'log', () => {});
  const error = mock.method(console, 'error', () => {});
  try {
    const code = await main(
      ['--yes', '--keep-branch', 'https://forge.daveynet.xyz/davey/redextape/pulls/9'],
      { FORGEJO_TOKEN: 'secret-token' },
    );
    return {
      code,
      posts,
      out: log.mock.calls.map((c) => c.arguments.join(' ')).join('\n'),
      err: error.mock.calls.map((c) => c.arguments.join(' ')).join('\n'),
    };
  } finally {
    fetchStub.mock.restore();
    log.mock.restore();
    error.mock.restore();
  }
}

const mergedPull = () =>
  new Response(JSON.stringify({ merged: true, merge_commit_sha: 'deadbeef' }), { status: 200 });

test('the merge POST squashes with the built message and the head commit', async () => {
  const r = await mergeFlow({
    merge: () => new Response(null, { status: 200 }),
    after: () => mergedPull(),
  });
  assert.strictEqual(r.code, 0);
  assert.match(r.out, /merged as deadbeef/);
  assert.strictEqual(r.posts.length, 1);
  assert.deepStrictEqual(r.posts[0], {
    Do: 'squash',
    MergeTitleField: 'Wrap it (#9)',
    MergeMessageField: 'a description',
    head_commit_id: 'abc123',
    delete_branch_after_merge: false,
  });
  assert.ok(!('force_merge' in r.posts[0]));
});

test('an error after the merge went through is reported as merged, exit 0', async () => {
  const r = await mergeFlow({
    merge: () => new Response(JSON.stringify({ message: 'failed to delete branch' }), { status: 500 }),
    after: () => mergedPull(),
  });
  assert.strictEqual(r.code, 0);
  assert.match(r.out, /merged as deadbeef, but: HTTP 500: failed to delete branch/);
  assert.strictEqual(r.err, '');
});

test('a successful merge whose re-read fails still exits 0', async () => {
  const r = await mergeFlow({
    merge: () => new Response(null, { status: 200 }),
    after: () => new Response('down', { status: 502 }),
  });
  assert.strictEqual(r.code, 0);
  assert.match(r.out, /merged, but: .*HTTP 502/);
});

test('a refused merge exits 1 with Forgejo\'s message and leaves the PR open', async () => {
  const r = await mergeFlow({
    merge: () => new Response(JSON.stringify({ message: 'required status check missing' }), { status: 405 }),
    after: () =>
      new Response(JSON.stringify({ state: 'open', merged: false }), { status: 200 }),
  });
  assert.strictEqual(r.code, 1);
  assert.strictEqual(r.err, 'HTTP 405: required status check missing');
  assert.doesNotMatch(r.out, /merged as/);
});

test('a refused merge whose re-read fails exits 1 with the merge error', async () => {
  const r = await mergeFlow({
    merge: () => new Response(JSON.stringify({ message: 'nope' }), { status: 405 }),
    after: () => new Response('down', { status: 502 }),
  });
  assert.strictEqual(r.code, 1);
  assert.strictEqual(r.err, 'HTTP 405: nope');
});
