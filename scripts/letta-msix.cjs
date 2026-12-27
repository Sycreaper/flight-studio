'use strict';

// Invoked by the bundled node.exe, with the app's isolated environment.
// This helper is staged NEXT TO node.exe, never loaded from node_modules.
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { createHash } = require('node:crypto');
const { spawnSync } = require('node:child_process');
const { createRequire } = require('node:module');

function digest(file) {
  const h = createHash('sha256');
  const buf = Buffer.allocUnsafe(1024 * 1024);
  const fd = fs.openSync(file, 'r');
  try {
    let n;
    while ((n = fs.readSync(fd, buf, 0, buf.length, null)) > 0) {
      h.update(buf.subarray(0, n));
    }
    return h.digest('hex');
  } finally {
    fs.closeSync(fd);
  }
}

function samePath(a, b) {
  return path.resolve(a).toLowerCase() === path.resolve(b).toLowerCase();
}

// The env keys the helper reads may arrive with any casing from the parent
// block (Windows env is case-insensitive, but this module spreads it into a
// plain, case-SENSITIVE object). Resolve with a case-insensitive lookup.
function envValue(env, name) {
  const hit = Object.keys(env).find(k => k.toLowerCase() === name.toLowerCase());
  if (hit !== undefined) return env[hit];
  return process.env[name]; // process.env is case-insensitive on Windows
}

function probeCmd(exe, env, label, spawn = spawnSync) {
  // Fixed command. Never interpolate a user path or npm arguments in cmd.
  const sysRoot = envValue(env, 'SystemRoot') || 'C:\\Windows';
  const shell = path.join(sysRoot, 'System32', 'cmd.exe');
  const res = spawn(shell, ['/d', '/s', '/c', 'node -p process.execPath'],
    { env, windowsHide: true, windowsVerbatimArguments: true, timeout: 15000 });
  const actual = res.stdout?.toString('utf8').trim() || '';
  const report = { label, expected: exe, actual, status: res.status,
    error: res.error?.code, stderrHex: res.stderr?.subarray(0, 128).toString('hex') };
  console.error('[letta] cmd probe ' + JSON.stringify(report));
  // A probe failure is ANY inability to prove cmd launches the expected
  // Node quickly and unambiguously: a hard spawn error, a NON-ZERO exit
  // (access denied), or a TIMEOUT (the same interference class can hang
  // instead of deny — verified: spawnSync timeout yields status:null,
  // signal:'SIGTERM', error ETIMEDOUT). All of these must fall back to the
  // private copy, never abort the install. Only an unambiguous WRONG
  // executable is a hard stop (that indicates PATH poisoning).
  if (res.error) {
    if (res.status === null || res.error.code === 'ETIMEDOUT') return false;
    throw res.error;
  }
  if (res.status !== 0) return false;
  if (!actual) return false;
  if (!samePath(exe, actual)) {
    throw new Error('cmd resolved an unexpected Node executable');
  }
  return true;
}

function withPrivateNode(source, tempRoot, run) {
  const dir = fs.mkdtempSync(path.join(tempRoot, 'fs-node-'));
  try {
    const dest = path.join(dir, 'node.exe');
    fs.copyFileSync(source, dest, fs.constants.COPYFILE_EXCL);
    if (digest(dest) !== digest(source)) throw new Error('Node copy did not match MSIX');
    return run(dest);
  } finally {
    try {
      fs.rmSync(dir, { recursive: true, force: true, maxRetries: 3, retryDelay: 150 });
    } catch (err) {
      console.warn('[letta] Temporary host cleanup failed: ' + err.message);
    }
  }
}

function localEnv(exe, env) {
  // Preserve private npmrc, prefix, cache, etc. Avoid duplicate Path/PATH keys.
  const child = { ...env };
  for (const key of Object.keys(child)) {
    if (/^path$/i.test(key)) delete child[key];
  }
  const sysRoot = envValue(env, 'SystemRoot') || 'C:\\Windows';
  child.PATH = [path.dirname(exe), path.join(sysRoot, 'System32'),
    sysRoot].join(';');
  return child;
}

// A hard crash (or exhausted cleanup retries) can leave fs-node-* dirs with
// a full node.exe (~80 MB) in the app temp tree. Nothing else ever creates
// that prefix; sweep leftovers before creating a fresh one.
function sweepStaleHosts(tempRoot) {
  try {
    for (const entry of fs.readdirSync(tempRoot)) {
      if (entry.startsWith('fs-node-')) {
        fs.rmSync(path.join(tempRoot, entry),
          { recursive: true, force: true, maxRetries: 3, retryDelay: 150 });
      }
    }
  } catch (err) {
    console.warn('[letta] Stale host sweep failed: ' + err.message);
  }
}

function runNpm(exe, cli, args, env) {
  const r = spawnSync(exe, [cli, ...args], { env, shell: false,
    windowsHide: true, stdio: 'inherit' });
  if (r.error) throw r.error;
  if (r.signal) throw new Error('npm terminated: ' + r.signal);
  return r.status ?? 1;
}

function install(args) {
  const exe = process.execPath;
  const cli = path.join(path.dirname(exe), 'node_modules', 'npm', 'bin', 'npm-cli.js');
  if (!['ci', 'install'].includes(args[0])) throw new Error('Unexpected npm operation');
  if (probeCmd(exe, process.env, 'package')) {
    // Retain the original node -> npm -> cmd depth on the working path.
    process.argv = [exe, cli, ...args];
    require(cli);
    return;
  }
  // Only on a failed preflight. Never re-run a failed install in a dirty tree.
  sweepStaleHosts(os.tmpdir());
  process.exitCode = withPrivateNode(exe, os.tmpdir(), host => {
    const env = localEnv(host, process.env);
    if (!probeCmd(host, env, 'private')) {
      throw new Error('cmd could not launch the verified private Node either');
    }
    return runNpm(host, cli, args, env);
  });
}

// The gateway starts the Letta server via process.execPath, without cmd.
// Check that direct child path and load the *actual* Windows native module.
function verifyTree(root) {
  const local = createRequire(path.join(root, 'package.json'));
  const entry = local.resolve('@letta-ai/letta-code');
  const fromLetta = createRequire(entry);
  const pty = fromLetta.resolve('node-pty');
  for (const file of [entry, pty]) {
    const rel = path.relative(path.join(root, 'node_modules'), fs.realpathSync(file));
    if (path.isAbsolute(rel) || rel === '..' || rel.startsWith('..' + path.sep)) {
      throw new Error('Dependency resolved outside generation: ' + file);
    }
  }
  const dir = path.dirname(fromLetta.resolve('node-pty/package.json'));
  const native = ['build/Release', 'build/Debug', 'prebuilds/win32-x64']
    .map(d => path.join(dir, d, 'conpty.node')).find(f => fs.existsSync(f));
  if (!native) throw new Error('Missing win32-x64 conpty.node in ' + dir);
  require(native);
  if (typeof fromLetta('node-pty').spawn !== 'function') throw new Error('Invalid node-pty');
  console.log('[letta] Loaded ' + native);
}

function verifyChild() {
  const res = spawnSync(process.execPath, [__filename, 'load-native'],
    { timeout: 30000, windowsHide: true, stdio: 'inherit', shell: false });
  if (res.error) throw res.error;
  if (res.status !== 0) throw new Error('Direct Node child or native probe failed');
}

module.exports = { digest, probeCmd, withPrivateNode, localEnv, runNpm, verifyTree, verifyChild };
if (require.main === module) {
  if (process.platform !== 'win32' || process.arch !== 'x64') throw new Error('Windows x64 required');
  switch (process.argv[2]) {
    case 'npm': install(process.argv.slice(3)); break;
    case 'verify': verifyChild(); break;
    case 'load-native': verifyTree(process.cwd()); break;
    default: throw new Error('Unknown mode');
  }
}
