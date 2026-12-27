'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { spawnSync } = require('node:child_process');
const { probeCmd, localEnv, withPrivateNode, runNpm, verifyTree } = require('./letta-msix.cjs');

function temp(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'Flight Studio '));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true, maxRetries: 3 }));
  return dir;
}

test('cmd probe separates denial, wrong path and a successful lookup', () => {
  const env = { SystemRoot: 'C:\\Windows' };
  const file = 'C:\\Program Files\\WindowsApps\\Example\\node.exe';
  const spawn = (status, actual) => (shell, args, options) => {
    assert.match(shell, /cmd\.exe$/);
    assert.deepEqual(args, ['/d', '/s', '/c', 'node -p process.execPath']);
    assert.equal(options.env, env);
    return { status, stdout: Buffer.from(actual), stderr: Buffer.alloc(0) };
  };
  assert.equal(probeCmd(file, env, 'test', spawn(1, '')), false);
  assert.throws(() => probeCmd(file, env, 'test', spawn(0, 'other.exe')), /unexpected/);
  assert.equal(probeCmd(file, env, 'test', spawn(0, file + '\r\n')), true);
  assert.throws(() => probeCmd(file, env, 'test', () => ({ error: new Error('blocked') })), /blocked/);
});

test('probe timeout and empty output fall back instead of aborting the install', () => {
  const env = { SystemRoot: 'C:\\Windows' };
  const file = 'C:\\Program Files\\WindowsApps\\Example\\node.exe';
  // Verified shape of a spawnSync timeout: status null, signal SIGTERM,
  // error ETIMEDOUT. Must return false (-> private-copy fallback), not throw.
  assert.equal(probeCmd(file, env, 'test', () => ({
    status: null, signal: 'SIGTERM',
    error: Object.assign(new Error('spawn ETIMEDOUT'), { code: 'ETIMEDOUT' }),
    stdout: Buffer.alloc(0), stderr: Buffer.alloc(0),
  })), false);
  // Empty output with a zero exit is also inconclusive, not proof.
  assert.equal(probeCmd(file, env, 'test', () => ({
    status: 0, stdout: Buffer.alloc(0), stderr: Buffer.alloc(0),
  })), false);
});

test('case-mangled env keys resolve through the case-insensitive lookup', () => {
  const env = { SYSTEMROOT: 'C:\\Windows', PATH: 'BAD' };
  const child = localEnv(path.join('private Node', 'node.exe'), env);
  // localEnv must find SYSTEMROOT when spelling its child PATH.
  assert.equal(child.PATH.split(';')[1], 'C:\\Windows\\System32');
  assert.equal(child.PATH.split(';')[2], 'C:\\Windows');
  assert.ok(!child.PATH.includes('BAD'));
});

test('child environment retains isolated npm config and only one PATH', () => {
  const env = { SystemRoot: 'Windows', Path: 'BAD', PATH: 'BAD', NPM_CONFIG_CACHE: 'private' };
  const child = localEnv(path.join('private Node', 'node.exe'), env);
  assert.equal(child.Path, undefined);
  assert.equal(child.PATH.split(';')[0], 'private Node');
  assert.ok(!child.PATH.includes('BAD'));
  assert.equal(child.NPM_CONFIG_CACHE, 'private');
  assert.equal(env.Path, 'BAD');
});

test('fresh host is byte-identical and removed on success or failure', t => {
  const dir = temp(t);
  const source = path.join(dir, 'example');
  fs.writeFileSync(source, Buffer.alloc(1100000, 12));
  let dest;
  assert.equal(withPrivateNode(source, dir, file => {
    dest = file;
    assert.deepEqual(fs.readFileSync(file), fs.readFileSync(source));
    return 17;
  }), 17);
  assert.ok(!fs.existsSync(dest));
  assert.throws(() => withPrivateNode(source, dir, () => { throw new Error('failed'); }), /failed/);
  assert.deepEqual(fs.readdirSync(dir), ['example']);
});

test('copied Node preserves argv and npm exit status without a shell', t => {
  const dir = temp(t);
  const cli = path.join(dir, 'mock npm.cjs');
  fs.writeFileSync(cli, "process.exit(process.argv[2] === 'text & spaces' ? 19 : 77)");
  // Synthetic env with canonical casing — immune to this shell's env block
  // (Git Bash spells SYSTEMROOT uppercase here, a plain spread is
  // case-sensitive and the helper reads 'SystemRoot').
  const synthetic = {
    SystemRoot: process.env.SystemRoot || process.env.SYSTEMROOT,
    ComSpec: process.env.ComSpec || process.env.COMSPEC,
    PATHEXT: process.env.PATHEXT,
    USERPROFILE: process.env.USERPROFILE,
    NUMBER_OF_PROCESSORS: process.env.NUMBER_OF_PROCESSORS,
  };
  withPrivateNode(process.execPath, dir, exe => {
    assert.equal(runNpm(exe, cli, ['text & spaces'], synthetic), 19);
    if (process.platform === 'win32') {
      const env = localEnv(exe, synthetic);
      assert.equal(probeCmd(exe, env, 'Windows-private'), true);
    }
  });
});

test('resolving Letta alone cannot pass the native probe', t => {
  const dir = temp(t);
  const code = path.join(dir, 'node_modules', '@letta-ai', 'letta-code');
  const pty = path.join(code, 'node_modules', 'node-pty');
  fs.mkdirSync(pty, { recursive: true });
  for (const folder of [code, pty]) {
    fs.writeFileSync(path.join(folder, 'package.json'), '{"main":"index.js"}');
    fs.writeFileSync(path.join(folder, 'index.js'), 'exports.spawn = () => {}');
  }
  assert.throws(() => verifyTree(dir), /Missing win32-x64/);
  const native = path.join(pty, 'prebuilds', 'win32-x64', 'conpty.node');
  fs.mkdirSync(path.dirname(native), { recursive: true });
  fs.writeFileSync(native, 'invalid');
  const child = spawnSync(process.execPath, ['-e',
    'require(process.argv[1]).verifyTree(process.argv[2])',
    require.resolve('./letta-msix.cjs'), dir], { encoding: 'utf8' });
  assert.notEqual(child.status, 0);
  assert.match(child.stderr, /ERR_DLOPEN_FAILED|conpty\.node/);
});
