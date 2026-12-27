import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Resolves and probes the app-private Node.js + npm runtime that ships
/// inside the installation (`<exe-dir>/runtime/node/`, staged by
/// `scripts/stage-node-runtime.ps1` from the SHA256-verified official ZIP),
/// and builds the isolated child environment for every node/npm subprocess
/// the app spawns.
///
/// Two layouts:
/// - Release: the runtime sits next to `flight_studio.exe`. A missing or
///   corrupt bundled runtime is a PACKAGING failure — the app reports it and
///   asks the user to reinstall; it NEVER silently falls back to a system
///   Node (an unverified, possibly incompatible version would defeat the
///   whole point of shipping one).
/// - Dev (running from the repo): the bundled runtime does not exist next to
///   the built exe, so callers may fall back to a PATH lookup — the classic
///   developer workflow.
///
/// The probe result is cached for the process lifetime (the install dir is
/// immutable while the app runs).
class BundledNodeRuntime {
  BundledNodeRuntime._({String? exeDir})
      : _exeDirOverride = exeDir;

  /// Test seam: an explicit executable directory replaces
  /// [Platform.resolvedExecutable] and disables the dev PATH fallback.
  static BundledNodeRuntime forTest(String exeDir, {String? supportDir})
      => BundledNodeRuntime._(exeDir: exeDir).._supportDirOverride = supportDir;

  static final BundledNodeRuntime instance = BundledNodeRuntime._();

  final String? _exeDirOverride;
  String? _supportDirOverride;

  BundledNodeProbe? _probeCache;

  /// Root of the app-owned writable runtime tree (generations, npm
  /// cache/config/prefix, temp).
  ///
  /// NOT the AppData app-support directory — two measured reasons:
  /// - Packaged (MSIX) installs virtualize AppData writes into
  ///   `%LOCALAPPDATA%\Packages\<pfn>\LocalCache\...`, which adds ~60
  ///   characters to every path. The npm dependency tree's deepest relative
  ///   path is 159 characters, so the virtualized base pushes files past the
  ///   MAX_PATH limit on machines without long-path support (the default)
  ///   and `npm ci` fails mid-extraction.
  /// - Even unvirtualized AppData paths leave almost no margin.
  /// `%USERPROFILE%` is never virtualized and stays short; the dir is
  /// app-owned (created on demand, removed by the in-app uninstall entry).
  Future<String> aiRuntimeRoot() async =>
      p.join(await _runtimeBaseDir(), 'ai-runtime');

  Future<String> npmCacheDir() async => p.join(await aiRuntimeRoot(), 'npm-cache');
  Future<String> npmConfigDir() async => p.join(await aiRuntimeRoot(), 'npm-config');
  Future<String> npmPrefixDir() async => p.join(await aiRuntimeRoot(), 'npm-prefix');
  Future<String> tempDir() async => p.join(await aiRuntimeRoot(), 'temp');

  /// The base for the runtime tree: tests override it via [forTest];
  /// production uses `%USERPROFILE%\FlightStudio` (falling back to the
  /// app-support directory when USERPROFILE is unavailable).
  Future<String> _runtimeBaseDir() async {
    final override = _supportDirOverride;
    if (override != null) return override;
    final home = Platform.environment['USERPROFILE'];
    if (home == null || home.isEmpty) return _supportDir();
    return p.join(home, 'FlightStudio');
  }

  /// Resolves and probes the bundled runtime. Never throws: every failure
  /// becomes a structured [BundledNodeProbe] the UI can render.
  Future<BundledNodeProbe> resolve() async {
    final cached = _probeCache;
    if (cached != null) return cached;

    final exeDir = _exeDirOverride ?? p.dirname(Platform.resolvedExecutable);
    final nodeRoot = p.join(exeDir, 'runtime', 'node');
    final nodeExe = File(p.join(nodeRoot, 'node.exe'));
    final npmCli =
        File(p.join(nodeRoot, 'node_modules', 'npm', 'bin', 'npm-cli.js'));

    if (!nodeExe.existsSync() || !npmCli.existsSync()) {
      return _finish(BundledNodeProbe(
        status: BundledNodeStatus.missing,
        nodeRoot: nodeRoot,
        message: 'The bundled Node.js runtime is missing from the '
            'installation (expected at "$nodeRoot"). Reinstall Flight '
            'Studio — the app never substitutes a system Node.js.',
      ));
    }

    // Manifest written by the staging script (version pins to compare the
    // live binary against — catches tampered/staged-wrong trees).
    final manifestFile =
        File(p.join(nodeRoot, 'node-runtime-manifest.json'));
    String? manifestVersion;
    String? manifestNpmVersion;
    if (manifestFile.existsSync()) {
      try {
        final manifest =
            jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
        manifestVersion = manifest['version'] as String?;
        manifestNpmVersion = manifest['npmVersion'] as String?;
      } on Object {
        // Unreadable manifest — handled by the version probes below.
      }
    }

    final baseEnv = _baseChildEnv(nodeRoot);
    final nodeVersion = await _runProbe(nodeExe.path, ['--version'], baseEnv);
    final npmVersion = await _runProbe(
        nodeExe.path, [npmCli.path, '--version'], baseEnv);
    final platArch = await _runProbe(
        nodeExe.path, const ['-p', "process.platform + '-' + process.arch"],
        baseEnv);

    if (nodeVersion == null || npmVersion == null || platArch == null) {
      return _finish(BundledNodeProbe(
        status: BundledNodeStatus.corrupt,
        nodeRoot: nodeRoot,
        nodeVersion: nodeVersion,
        message: 'The bundled Node.js runtime at "$nodeRoot" does not run '
            '(probe failed). Reinstall Flight Studio.',
      ));
    }
    if (platArch != 'win32-x64') {
      return _finish(BundledNodeProbe(
        status: BundledNodeStatus.corrupt,
        nodeRoot: nodeRoot,
        nodeVersion: nodeVersion,
        message: 'The bundled Node.js runtime is "$platArch" — this build '
            'requires win32-x64. Reinstall Flight Studio.',
      ));
    }
    if (manifestVersion != null && nodeVersion != 'v$manifestVersion') {
      return _finish(BundledNodeProbe(
        status: BundledNodeStatus.corrupt,
        nodeRoot: nodeRoot,
        nodeVersion: nodeVersion,
        message: 'The bundled Node.js runtime reports $nodeVersion but the '
            'staged manifest pins v$manifestVersion — mixed-version install '
            'tree. Reinstall Flight Studio.',
      ));
    }
    if (manifestNpmVersion != null && npmVersion != manifestNpmVersion) {
      return _finish(BundledNodeProbe(
        status: BundledNodeStatus.corrupt,
        nodeRoot: nodeRoot,
        nodeVersion: nodeVersion,
        message: 'The bundled npm reports $npmVersion but the staged '
            'manifest pins $manifestNpmVersion — mixed-version install '
            'tree. Reinstall Flight Studio.',
      ));
    }

    final probe = BundledNodeProbe(
      status: BundledNodeStatus.ready,
      nodeRoot: nodeRoot,
      nodeExe: nodeExe.path,
      npmCli: npmCli.path,
      nodeVersion: nodeVersion,
      npmVersion: npmVersion,
    );
    return _finish(probe);
  }

  BundledNodeProbe _finish(BundledNodeProbe probe) {
    if (_exeDirOverride == null) _probeCache = probe;
    return probe;
  }

  /// Whether callers may fall back to a system PATH Node — true only for
  /// non-release builds (repo workflow); a release artifact must ship its
  /// own runtime.
  bool get allowDevFallback => !kReleaseMode && _exeDirOverride == null;

  /// Builds the isolated child environment for a node/npm subprocess:
  /// - PATH starts at the bundled runtime, plus the trusted system
  ///   directories — never the user's PATH (nvm/Volta shims and unrelated
  ///   entries must not leak in).
  /// - NODE_OPTIONS / NODE_PATH are never inherited (no user preloads).
  /// - No NPM_CONFIG_* is inherited; npm's userconfig/globalconfig/cache/
  ///   prefix all point at app-private paths, so the user's ~/.npmrc,
  ///   global registry settings and cache are untouched.
  /// - SCARF_ANALYTICS=false opts the Letta dependency tree's install
  ///   scripts out of @scarf/scarf telemetry.
  ///
  /// Returns null when the bundled runtime is unavailable.
  Future<Map<String, String>?> childEnvironment() async {
    final probe = await resolve();
    if (probe.status != BundledNodeStatus.ready) return null;
    final env = _baseChildEnv(probe.nodeRoot);

    // App-private npm locations (created on demand).
    await _ensureDir(npmCacheDir());
    await _ensureDir(npmConfigDir());
    await _ensureDir(npmPrefixDir());
    await _ensureDir(tempDir());
    final userNpmrc = p.join(await npmConfigDir(), 'user.npmrc');
    final globalNpmrc = p.join(await npmConfigDir(), 'global.npmrc');
    final f1 = File(userNpmrc);
    if (!f1.existsSync()) {
      await f1.writeAsString('registry=https://registry.npmjs.org/\n'
          'fund=false\n'
          'audit=false\n'
          'update-notifier=false\n');
    }
    final f2 = File(globalNpmrc);
    if (!f2.existsSync()) {
      await f2.writeAsString('registry=https://registry.npmjs.org/\n');
    }

    env['NPM_CONFIG_USERCONFIG'] = userNpmrc;
    env['NPM_CONFIG_GLOBALCONFIG'] = globalNpmrc;
    env['NPM_CONFIG_CACHE'] = await npmCacheDir();
    env['NPM_CONFIG_PREFIX'] = await npmPrefixDir();
    env['NPM_CONFIG_UPDATE_NOTIFIER'] = 'false';
    env['NPM_CONFIG_FUND'] = 'false';
    env['NPM_CONFIG_AUDIT'] = 'false';
    env['SCARF_ANALYTICS'] = 'false';
    // TEMP/TMP -> app-private so npm's transient files never litter or
    // depend on the user's temp configuration.
    env['TEMP'] = await tempDir();
    env['TMP'] = await tempDir();
    return env;
  }

  /// The minimal trusted environment shared by every child: the OS basics
  /// Windows processes require, with the bundled runtime first on PATH.
  /// Windows env keys are case-insensitive — this map is authoritative
  /// (nothing is inherited except the explicit entries below), so there is
  /// no Path/PATH duplication.
  Map<String, String> _baseChildEnv(String nodeRoot) {
    const inheritKeys = [
      'SystemRoot',
      'windir',
      'ComSpec',
      'PATHEXT',
      'USERPROFILE',
      'NUMBER_OF_PROCESSORS',
    ];
    final env = <String, String>{};
    for (final key in inheritKeys) {
      final value = Platform.environment[key];
      if (value != null && value.isNotEmpty) env[key] = value;
    }
    final sysRoot = env['SystemRoot'] ??
        Platform.environment['SystemRoot'] ??
        r'C:\Windows';
    env['PATH'] =
        '$nodeRoot;$sysRoot\\System32;$sysRoot;${env['ComSpec'] ?? ''}';
    return env;
  }

  Future<String?> _runProbe(
      String nodeExe, List<String> args, Map<String, String> env) async {
    try {
      final result = await Process.run(nodeExe, args,
          environment: env,
          includeParentEnvironment: false,
          stdoutEncoding: const Utf8Codec(allowMalformed: true),
          stderrEncoding: const Utf8Codec(allowMalformed: true));
      if (result.exitCode != 0) return null;
      final out = (result.stdout as String).trim();
      return out.isEmpty ? null : out;
    } on Object {
      return null;
    }
  }

  Future<String> _supportDir() async {
    final override = _supportDirOverride;
    if (override != null) return override;
    return (await getApplicationSupportDirectory()).path;
  }

  Future<void> _ensureDir(Future<String> future) async {
    final dir = Directory(await future);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
  }
}

enum BundledNodeStatus { ready, missing, corrupt }

/// One probe pass over the bundled runtime.
class BundledNodeProbe {
  BundledNodeProbe({
    required this.status,
    required this.nodeRoot,
    this.nodeExe,
    this.npmCli,
    this.nodeVersion,
    this.npmVersion,
    this.message,
  });

  final BundledNodeStatus status;
  final String nodeRoot;
  final String? nodeExe;
  final String? npmCli;
  final String? nodeVersion;
  final String? npmVersion;
  final String? message;

  bool get isReady => status == BundledNodeStatus.ready;
}

/// Whether this Node invocation should route through the staged `letta-msix`
/// install helper (npm lifecycle scripts re-execute `node` via cmd.exe, and
/// in packaged installs the WindowsApps ACL denies identity-less
/// grandchildren — the helper probes that and falls back to a verified
/// private node copy).
///
/// Gated on the helper file being STAGED NEXT TO node.exe — the property
/// that actually defines a packaged, helper-equipped tree — rather than on
/// a path-segment name: a dev folder that happens to contain a `WindowsApps`
/// segment must not route to a missing helper, and an unpackaged
/// `-Register` layout without the helper must not route to a missing file
/// either. Release staging always stages the helper (it is in the stage
/// script's required-artifact list), so every release tree routes in.
bool lettaMsixHelperAvailable(String nodeExe) =>
    Platform.isWindows &&
    File(p.join(p.dirname(nodeExe), 'letta-msix.cjs')).existsSync();

/// Runs [nodeExe] with [npmCli] and the given npm arguments — the single
/// spawn shape every npm invocation goes through (no `npm.cmd` shim, no
/// shell, independent args).
Future<Process> startNpm({
  required String nodeExe,
  required String npmCli,
  required String workingDirectory,
  required Map<String, String> environment,
  required List<String> npmArgs,
}) {
  return Process.start(
    nodeExe,
    [
      if (lettaMsixHelperAvailable(nodeExe)) ...[
        p.join(p.dirname(nodeExe), 'letta-msix.cjs'),
        'npm',
      ] else
        npmCli,
      ...npmArgs,
    ],
    workingDirectory: workingDirectory,
    environment: environment,
    includeParentEnvironment: false,
    runInShell: false,
  );
}
