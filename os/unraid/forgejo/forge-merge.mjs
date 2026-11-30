import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { openSync, readFileSync, realpathSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { ReadStream, WriteStream } from 'node:tty';
import { fileURLToPath } from 'node:url';

import { WIDTH, buildMessage, columns } from './custom/public/assets/js/wrap-commit.js';

const WRAPPER_PATH = fileURLToPath(
  new URL('./custom/public/assets/js/wrap-commit.js', import.meta.url),
);
const USAGE =
  'usage: forge-merge [--dry-run] [--yes] [--delete-branch | --keep-branch] <N | PR URL>';
const FORGE_HOST = 'forge.daveynet.xyz';
const GIT_HOST = 'git.daveynet.xyz';

class UserError extends Error {
  constructor(message, code = 1) {
    super(message);
    this.code = code;
  }
}

const withoutUserinfo = (url) => url.replace(/^([a-z+.-]+:\/\/)[^/@]*@/i, '$1');

function parseOrigin(originUrl) {
  const m =
    /^ssh:\/\/(?:[^@/]+@)?([^/:]+)(?::\d+)?\/([^/]+)\/([^/]+?)(?:\.git)?\/?$/.exec(originUrl) ||
    /^(?:[^@/]+@)?([^:/]+):([^/]+)\/([^/]+?)(?:\.git)?$/.exec(originUrl) ||
    /^https:\/\/(?:[^/@]+@)?([^/]+)\/([^/]+)\/([^/]+?)(?:\.git)?\/?$/.exec(originUrl);
  if (!m || (m[1] !== GIT_HOST && m[1] !== FORGE_HOST)) {
    throw new UserError(
      `origin remote ${withoutUserinfo(originUrl)} is not a ${FORGE_HOST} repository`,
    );
  }
  return { host: FORGE_HOST, owner: m[2], repo: m[3] };
}

export function parseTarget(arg, originUrl) {
  if (/^\d+$/.test(arg)) {
    if (!originUrl) {
      throw new UserError(
        `cannot read the origin remote to resolve PR ${arg}; pass the PR URL instead`,
      );
    }
    return { ...parseOrigin(originUrl), number: Number(arg) };
  }
  const m = /^https:\/\/([^/]+)\/([^/]+)\/([^/]+)\/pulls\/(\d+)\/?$/.exec(arg);
  if (!m) {
    throw new UserError(`${withoutUserinfo(arg)} is neither a PR number nor a PR URL (https://host/owner/repo/pulls/N)`);
  }
  if (m[1] !== FORGE_HOST) {
    throw new UserError(
      `${withoutUserinfo(arg)} is not on ${FORGE_HOST}; forge-merge only merges there`,
    );
  }
  return { host: m[1], owner: m[2], repo: m[3], number: Number(m[4]) };
}

const unquote = (v) => v.trim().replace(/^(["'])(.*)\1$/, '$2');

export function readToken(env, teaConfigText, host) {
  if (env.FORGEJO_TOKEN) return env.FORGEJO_TOKEN;
  if (!teaConfigText) return null;
  let login = null;
  const logins = [];
  for (const line of teaConfigText.split(/\r?\n/)) {
    if (/^\S/.test(line)) login = null;
    if (/^\s+-\s/.test(line)) {
      login = {};
      logins.push(login);
    }
    const m = /^\s+(?:-\s+)?(url|token):\s*(.*)$/.exec(line);
    if (m && login) login[m[1]] = unquote(m[2]);
  }
  for (const l of logins) {
    if (!l.token || !l.url) continue;
    try {
      if (new URL(l.url).host === host) return l.token;
    } catch {
      // a malformed url never matches
    }
  }
  return null;
}

const sha256 = (bytes) => createHash('sha256').update(bytes).digest();

export function sameWrapper(localBytes, servedBytes) {
  return sha256(localBytes).equals(sha256(servedBytes));
}

function parseArgs(argv) {
  const opts = { dryRun: false, yes: false, deleteBranch: undefined, target: null };
  for (const a of argv) {
    if (a === '--dry-run') opts.dryRun = true;
    else if (a === '--yes') opts.yes = true;
    else if (a === '--delete-branch') opts.deleteBranch = true;
    else if (a === '--keep-branch') opts.deleteBranch = false;
    else if (a.startsWith('--') || opts.target !== null) throw new UserError(USAGE, 2);
    else opts.target = a;
  }
  if (opts.target === null) throw new UserError(USAGE, 2);
  return opts;
}

function originUrl() {
  try {
    return execFileSync('git', ['remote', 'get-url', 'origin'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();
  } catch {
    return null;
  }
}

function teaConfig() {
  try {
    return readFileSync(join(homedir(), '.config', 'tea', 'config.yml'), 'utf8');
  } catch {
    return null;
  }
}

async function apiError(res) {
  const text = await res.text();
  let message = text;
  try {
    message = JSON.parse(text).message ?? text;
  } catch {
    // not JSON; show the raw body
  }
  return `HTTP ${res.status}: ${message}`;
}

async function confirm(question) {
  let inFd;
  let outFd;
  try {
    inFd = openSync('/dev/tty', 'r');
    outFd = openSync('/dev/tty', 'w');
  } catch {
    throw new UserError('no terminal to confirm on; pass --yes to merge without asking');
  }
  // terminal: false leaves line editing to the tty's cooked mode, where both
  // Enter (\r) and \n end the line.
  // Separate fds: each stream closes its own on destroy. tty streams, unlike
  // fs streams, stop holding the event loop open once destroyed.
  const input = new ReadStream(inFd);
  const output = new WriteStream(outFd);
  const rl = createInterface({ input, output, terminal: false });
  const answer = await new Promise((resolve) => rl.question(question + ' ', resolve));
  rl.close();
  input.destroy();
  output.destroy();
  return /^y(es)?$/i.test(answer.trim());
}

async function run(argv, env) {
  const opts = parseArgs(argv);
  const target = parseTarget(opts.target, /^\d+$/.test(opts.target) ? originUrl() : null);
  const { host, owner, repo, number } = target;

  const token = readToken(env, teaConfig(), host);
  if (!token) {
    throw new UserError(
      `no token for ${host}: set FORGEJO_TOKEN or log in with tea (~/.config/tea/config.yml)`,
    );
  }

  const api = async (path, init = {}) =>
    fetch(`https://${host}/api/v1/repos/${owner}/${repo}${path}`, {
      ...init,
      headers: {
        Authorization: `token ${token}`,
        Accept: 'application/json',
        ...(init.body ? { 'Content-Type': 'application/json' } : {}),
      },
    });
  const getJson = async (path) => {
    const res = await api(path);
    if (!res.ok) throw new UserError(`GET ${path}: ${await apiError(res)}`);
    return res.json();
  };

  const pr = await getJson(`/pulls/${number}`);
  if (pr.state !== 'open' || pr.merged) {
    const state = pr.merged ? 'merged' : pr.state;
    throw new UserError(`PR #${number} is not open (state: ${state})`);
  }

  const served = await fetch(`https://${host}/assets/js/wrap-commit.js`, { cache: 'no-store' });
  const differs = (why) =>
    new UserError(
      `served wrapper differs from this checkout's copy (${why}); pull ~/.dotfiles first, ` +
        'and run os/unraid/forgejo/deploy.sh only if this checkout is the newer one',
    );
  if (!served.ok) throw differs(`HTTP ${served.status}`);
  const servedBytes = new Uint8Array(await served.arrayBuffer());
  if (!sameWrapper(readFileSync(WRAPPER_PATH), servedBytes)) throw differs('contents differ');

  const { subject, body, message, subjectTooLong } = buildMessage({
    number,
    title: pr.title,
    description: pr.body ?? '',
  });
  const rule = '-'.repeat(WIDTH);
  console.log(`${rule}\n${message}\n${rule}`);
  if (subjectTooLong) {
    throw new UserError(
      `subject is ${columns(subject)} columns, over the ${WIDTH} limit; shorten the PR title`,
    );
  }
  if (opts.dryRun) return 0;

  let deleteBranch = opts.deleteBranch;
  if (deleteBranch === undefined) {
    const info = await getJson('');
    deleteBranch = info.default_delete_branch_after_merge === true;
  }

  if (!opts.yes && !(await confirm(`Merge #${number} with this message? [y/N]`))) {
    console.log('not merged');
    return 1;
  }

  let failure;
  try {
    const res = await api(`/pulls/${number}/merge`, {
      method: 'POST',
      body: JSON.stringify({
        Do: 'squash',
        MergeTitleField: subject,
        MergeMessageField: body,
        head_commit_id: pr.head.sha,
        delete_branch_after_merge: deleteBranch,
      }),
    });
    failure = res.ok ? null : await apiError(res);
  } catch (err) {
    failure = err.message;
  }
  if (failure === null) {
    try {
      const merged = await getJson(`/pulls/${number}`);
      console.log(`merged as ${merged.merge_commit_sha}`);
      return 0;
    } catch (err) {
      console.log(`merged, but: could not read the merge commit (${err.message})`);
      return 0;
    }
  }
  // Forgejo merges first and deletes the head branch afterwards, so an error
  // here can still mean the merge happened.
  try {
    const after = await getJson(`/pulls/${number}`);
    if (after.merged) {
      console.log(`merged as ${after.merge_commit_sha}, but: ${failure}`);
      return 0;
    }
  } catch {
    // unknown state: report the merge error
  }
  throw new UserError(failure);
}

export async function main(argv, env = process.env) {
  try {
    return await run(argv, env);
  } catch (err) {
    if (!(err instanceof UserError)) throw err;
    console.error(err.message);
    return err.code;
  }
}

const self = process.argv[1] && realpathSync(process.argv[1]);
if (self === fileURLToPath(import.meta.url)) {
  process.exitCode = await main(process.argv.slice(2));
}
