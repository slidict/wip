// Workload runner for the backend matrix (benchmark/scripts/Invoke-BackendMatrix.ps1).
//
// Runs inside the toolbox container, with the benchmark source mounted at /work. Each workload
// times only its own core operation with performance.now() and prints
//
//   WIPBENCH_INNER_MS=<milliseconds>
//
// on stdout. The harness times the whole CLI call from the outside as well, so the difference
// between the two is the CLI and container lifecycle overhead (create, start, mount, exit,
// remove), separated from the work the container did. Setup and cleanup around the timed part
// are deliberately left outside it.
//
// Usage: node inner.mjs <workload> [runId] [cache]
//   prepare                       generate the git repository and test suite (no network)
//   seed-ruby | seed-node         populate the gem or npm cache the warm package installs use
//                                 (network); separate, so a registry outage affects only them
//   noop                          time nothing (container start + node start only)
//   git-grep | git-worktree       git operations against /work/repo
//   small-io | large-io           file I/O under /work/runs/<runId>
//   bundle-install <id> cold|warm Gemfile install; warm installs offline from vendor/cache
//   npm-install <id> cold|warm    package.json install; warm installs offline from a populated cache
//   test-run                      node --test over /work/tests
//   active <seconds> [signal]     CPU and I/O load for resource sampling; writes /work/<signal>
//                                 when the load starts, so the host samples only the load and not
//                                 the container's start-up
//   cleanup <runId>               remove a run's directory and worktree; the harness calls it as a
//                                 separate, untimed container, so deleting node_modules or a
//                                 worktree is not counted as CLI overhead

import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { performance } from 'node:perf_hooks';

const WORK = process.env.WIPBENCH_WORK ?? '/work';
const REPO = path.join(WORK, 'repo');
const TESTS = path.join(WORK, 'tests');
const RUNS = path.join(WORK, 'runs');
const SEED = path.join(WORK, 'seed');
// Sizes are fixed defaults so every backend does the same work; the environment can override
// them, and the harness records the values it used in environment.json.
const REPO_FILES = Number(process.env.WIPBENCH_REPO_FILES ?? 5000);
const SMALL_FILES = Number(process.env.WIPBENCH_SMALL_FILES ?? 2000);
const SMALL_FILE_BYTES = 4096;
const LARGE_FILE_MB = Number(process.env.WIPBENCH_LARGE_FILE_MB ?? 256);
const TEST_FILES = Number(process.env.WIPBENCH_TEST_FILES ?? 40);

const git = (args, cwd) => execFileSync('git', ['-c', 'safe.directory=*', ...args], { cwd, stdio: ['ignore', 'pipe', 'inherit'] });
const run = (cmd, args, options) => execFileSync(cmd, args, { stdio: ['ignore', 'inherit', 'inherit'], ...options });

function timed(fn) {
  const start = performance.now();
  fn();
  const ms = performance.now() - start;
  console.log(`WIPBENCH_INNER_MS=${ms.toFixed(3)}`);
}

// Deterministic content, so every location and backend gets byte-identical files.
function fileText(i) {
  const lines = [];
  for (let line = 0; line < 40; line++) {
    lines.push(`// file ${i} line ${line} ${createHash('sha1').update(`${i}:${line}`).digest('hex')}`);
  }
  if (i % 50 === 0) lines.push('// WIPBENCH_NEEDLE');
  return lines.join('\n') + '\n';
}

function runDir(runId) {
  if (!/^[A-Za-z0-9_.-]+$/.test(runId ?? '')) throw new Error(`invalid run id: ${runId}`);
  const dir = path.join(RUNS, runId);
  fs.rmSync(dir, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

function prepare() {
  fs.rmSync(REPO, { recursive: true, force: true });
  fs.mkdirSync(REPO, { recursive: true });
  for (let i = 0; i < REPO_FILES; i++) {
    const dir = path.join(REPO, `d${String(i % 100).padStart(2, '0')}`);
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, `f${i}.js`), fileText(i));
  }
  git(['init', '-q'], REPO);
  git(['add', '-A'], REPO);
  git(['-c', 'user.name=wip-bench', '-c', 'user.email=wip-bench@invalid', 'commit', '-q', '-m', 'fixture'], REPO);

  fs.rmSync(TESTS, { recursive: true, force: true });
  fs.mkdirSync(TESTS, { recursive: true });
  for (let f = 0; f < TEST_FILES; f++) {
    const cases = [];
    for (let t = 0; t < 25; t++) {
      cases.push(`test('case ${t}', () => { const h = createHash('sha256'); for (let k = 0; k < 200; k++) h.update('${f}:${t}:' + k); assert.equal(h.digest('hex').length, 64); });`);
    }
    fs.writeFileSync(path.join(TESTS, `t${f}.test.mjs`),
      `import { test } from 'node:test';\nimport assert from 'node:assert/strict';\nimport { createHash } from 'node:crypto';\n${cases.join('\n')}\n`);
  }

}

// Warm caches for the `warm` package installs. Network is used here, untimed.
function seedRuby() {
  const dir = path.join(SEED, 'ruby');
  fs.rmSync(dir, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  fs.copyFileSync(path.join(WORK, 'fixture', 'Gemfile'), path.join(dir, 'Gemfile'));
  const env = { ...process.env, BUNDLE_PATH: path.join(dir, 'bundle'), BUNDLE_USER_HOME: path.join(dir, 'home') };
  run('bundle', ['install', '--quiet'], { cwd: dir, env });
  run('bundle', ['cache', '--quiet'], { cwd: dir, env });
}

function seedNode() {
  const dir = path.join(SEED, 'node');
  fs.rmSync(dir, { recursive: true, force: true });
  fs.rmSync(path.join(SEED, 'npm-cache'), { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  fs.copyFileSync(path.join(WORK, 'fixture', 'package.json'), path.join(dir, 'package.json'));
  run('npm', ['install', '--no-audit', '--no-fund', '--silent', '--cache', path.join(SEED, 'npm-cache')], { cwd: dir });
}

function smallIo(dir) {
  const data = Buffer.alloc(SMALL_FILE_BYTES, 7);
  timed(() => {
    for (let i = 0; i < SMALL_FILES; i++) fs.writeFileSync(path.join(dir, `s${i}`), data);
    let total = 0;
    for (let i = 0; i < SMALL_FILES; i++) total += fs.readFileSync(path.join(dir, `s${i}`)).length;
    if (total !== SMALL_FILES * SMALL_FILE_BYTES) throw new Error('small-io read back a different size');
    for (let i = 0; i < SMALL_FILES; i++) fs.unlinkSync(path.join(dir, `s${i}`));
  });
}

function largeIo(dir) {
  const chunk = Buffer.alloc(1024 * 1024, 3);
  const file = path.join(dir, 'large.bin');
  timed(() => {
    const fd = fs.openSync(file, 'w');
    for (let i = 0; i < LARGE_FILE_MB; i++) fs.writeSync(fd, chunk);
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    const read = fs.openSync(file, 'r');
    const buffer = Buffer.alloc(chunk.length);
    let total = 0;
    for (let n; (n = fs.readSync(read, buffer, 0, buffer.length, null)) > 0;) total += n;
    fs.closeSync(read);
    if (total !== LARGE_FILE_MB * chunk.length) throw new Error('large-io read back a different size');
    fs.unlinkSync(file);
  });
}

function bundleInstall(dir, cache) {
  fs.copyFileSync(path.join(WORK, 'fixture', 'Gemfile'), path.join(dir, 'Gemfile'));
  const args = ['install', '--quiet'];
  if (cache === 'warm') {
    fs.cpSync(path.join(SEED, 'ruby', 'vendor', 'cache'), path.join(dir, 'vendor', 'cache'), { recursive: true });
    fs.copyFileSync(path.join(SEED, 'ruby', 'Gemfile.lock'), path.join(dir, 'Gemfile.lock'));
    args.push('--local');
  }
  // A per-run BUNDLE_USER_HOME keeps bundler's own download cache empty for the cold case.
  const env = { ...process.env, BUNDLE_PATH: path.join(dir, 'bundle'), BUNDLE_USER_HOME: path.join(dir, 'home') };
  timed(() => run('bundle', args, { cwd: dir, env }));
}

function npmInstall(dir, cache) {
  fs.copyFileSync(path.join(WORK, 'fixture', 'package.json'), path.join(dir, 'package.json'));
  const args = ['install', '--no-audit', '--no-fund', '--silent'];
  if (cache === 'warm') {
    fs.copyFileSync(path.join(SEED, 'node', 'package-lock.json'), path.join(dir, 'package-lock.json'));
    args.push('--offline', '--cache', path.join(SEED, 'npm-cache'));
  } else {
    args.push('--cache', path.join(dir, 'npm-cache'));
  }
  timed(() => run('npm', args, { cwd: dir }));
}

function active(seconds, signal) {
  const dir = runDir(`active-${process.pid}`);
  const end = Date.now() + seconds * 1000;
  const data = Buffer.alloc(SMALL_FILE_BYTES, 5);
  let i = 0;
  if (signal) {
    if (!/^[A-Za-z0-9._-]+$/.test(signal)) throw new Error(`invalid signal file name: ${signal}`);
    fs.writeFileSync(path.join(WORK, signal), `${Date.now()}`);
  }
  while (Date.now() < end) {
    const h = createHash('sha256');
    for (let k = 0; k < 2000; k++) h.update(data);
    fs.writeFileSync(path.join(dir, `a${i % 500}`), h.digest());
    i++;
  }
  fs.rmSync(dir, { recursive: true, force: true });
  console.log(`WIPBENCH_ACTIVE_ITERATIONS=${i}`);
}

const [workload, runId, cache] = process.argv.slice(2);
switch (workload) {
  case 'prepare': prepare(); break;
  case 'seed-ruby': seedRuby(); break;
  case 'seed-node': seedNode(); break;
  case 'noop': timed(() => {}); break;
  case 'git-grep': timed(() => git(['grep', '-c', 'WIPBENCH_NEEDLE'], REPO)); break;
  case 'git-worktree': {
    const dir = runDir(runId);
    const tree = path.join(dir, 'wt');
    timed(() => git(['worktree', 'add', '-q', '--detach', tree, 'HEAD'], REPO));
    break;
  }
  case 'small-io': smallIo(runDir(runId)); break;
  case 'large-io': largeIo(runDir(runId)); break;
  case 'bundle-install': bundleInstall(runDir(runId), cache); break;
  case 'npm-install': npmInstall(runDir(runId), cache); break;
  // A glob, not the directory: node --test reads its operands as glob patterns.
  case 'test-run': timed(() => run('node', ['--test', '--test-reporter=dot', `${TESTS}/*.test.mjs`], { stdio: ['ignore', 'ignore', 'inherit'] })); break;
  case 'active': active(Number(runId ?? 30), cache); break;
  case 'cleanup': {
    const dir = runDir(runId);
    fs.rmSync(dir, { recursive: true, force: true });
    git(['worktree', 'prune'], REPO);
    break;
  }
  default:
    console.error(`unknown workload: ${workload}`);
    process.exit(2);
}
