import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:path/path.dart' as p;

import 'bundled_node_runtime.dart';

/// Gateway generations — the user-writable install of the Agent Gateway and
/// its locked production dependencies.
///
/// The installation ships an immutable template (`agent_gateway/` next to the
/// exe: `package.json` + `package-lock.json` + built `dist/`). The first
/// "Install Letta" copies that template into a fresh generation under
/// `%USERPROFILE%\FlightStudio\ai-runtime\generations\<key>/` and runs
/// `npm ci --omit=dev` with the bundled Node/npm; only a generation that
/// passed the smoke probe gets an `installed.json`, and only then does
/// `active.json` point at it.
/// The gateway always runs from the ACTIVE generation — never from the
/// read-only install dir, never from a global npm prefix.
///
/// The generation key pins the pair (bundled Node version, gateway
/// template content): app updates with a changed template or Node bump land
/// in a NEW generation, so a previously verified tree is never mutated
/// in place.
class GatewayGenerations {
  GatewayGenerations(this._runtime, {this._templateBaseDir});

  /// Test seam with explicit roots.
  factory GatewayGenerations.forTest(String supportDir,
          {String? templateBaseDir}) =>
      GatewayGenerations(
        BundledNodeRuntime.forTest('', supportDir: supportDir),
        templateBaseDir: templateBaseDir,
      );

  final BundledNodeRuntime _runtime;

  /// Overrides the base directory walked up from when locating the gateway
  /// template (tests). Null = production candidates.
  final String? _templateBaseDir;

  static const _generationsDirName = 'generations';

  // ── Template (immutable, from the installation / repo) ────────────────────

  /// The gateway template directory. Release: `<exe>/agent_gateway` staged
  /// by the release workflow. Dev: the repo's `agent_gateway` (walked up
  /// from the working directory) so the classic repo workflow is unchanged.
  Future<Directory?> resolveTemplate() async {
    final candidates = _templateBaseDir != null
        ? <String>[_templateBaseDir]
        : kReleaseMode
            ? <String>[p.dirname(Platform.resolvedExecutable)]
            : <String>[Directory.current.path, p.dirname(Platform.resolvedExecutable)];
    for (final start in candidates) {
      Directory? dir = Directory(start);
      for (var depth = 0; depth < 6 && dir != null; depth++) {
        final probe = Directory(p.join(dir.path, 'agent_gateway'));
        if (_isTemplate(probe)) return probe;
        dir = dir.parent;
      }
    }
    return null;
  }

  bool _isTemplate(Directory probe) {
    final pkg = File(p.join(probe.path, 'package.json'));
    final lock = File(p.join(probe.path, 'package-lock.json'));
    final dist = File(p.join(probe.path, 'dist', 'index.js'));
    // In dev the repo's agent_gateway has package.json + lock; dist exists
    // once the developer ran npm run build. Requiring all three keeps the
    // message honest ("gateway not built yet") instead of spawning garbage.
    return pkg.existsSync() && lock.existsSync() && dist.existsSync();
  }

  // ── Generation lifecycle ──────────────────────────────────────────────────

  Future<String> _generationsRoot() async =>
      p.join(await _runtime.aiRuntimeRoot(), _generationsDirName);

  /// Stable key for the current (template, runtime) pair. Re-installing the
  /// same build reuses the same generation; any content change gets a new
  /// one.
  Future<String> computeKey(Directory template, BundledNodeProbe probe) async {
    final lock = File(p.join(template.path, 'package-lock.json'));
    final pkg = File(p.join(template.path, 'package.json'));
    final lockBytes = lock.readAsBytesSync();
    final pkgBytes = pkg.readAsBytesSync();
    final distMarker = File(p.join(template.path, 'dist', 'index.js'));
    final distBytes = distMarker.lengthSync();
    final material = utf8.encode(
        '${probe.nodeVersion}|${probe.npmVersion}|'
        '${lockBytes.length}|${_fnv1a(lockBytes)}|'
        '${pkgBytes.length}|${_fnv1a(pkgBytes)}|'
        '$distBytes');
    return _fnv1a(material).toRadixString(16).padLeft(16, '0');
  }

  /// Copies the template files into a fresh generation dir. Returns its
  /// path. An existing BROKEN generation with the same key (interrupted
  /// install, no installed.json) is wiped first; a VERIFIED one is reused
  /// as-is (callers skip the npm step).
  Future<String> stageFresh(String key) async {
    final template = await resolveTemplate();
    if (template == null) {
      throw GatewayGenerationException(
          'gateway template not found in the installation');
    }
    final root = await _generationsRoot();
    final genDir = Directory(p.join(root, key));
    if (genDir.existsSync()) {
      if (File(p.join(genDir.path, 'installed.json')).existsSync()) {
        return genDir.path; // verified earlier — reuse
      }
      genDir.deleteSync(recursive: true); // interrupted install — restart
    }
    genDir.createSync(recursive: true);
    _copyFile(File(p.join(template.path, 'package.json')),
        p.join(genDir.path, 'package.json'));
    _copyFile(File(p.join(template.path, 'package-lock.json')),
        p.join(genDir.path, 'package-lock.json'));
    _copyTree(Directory(p.join(template.path, 'dist')),
        Directory(p.join(genDir.path, 'dist')));
    return genDir.path;
  }

  /// Smoke-probe a freshly installed generation: the gateway entry must
  /// exist and letta-code must RESOLVE from the generation's own
  /// node_modules (require.resolve of the package main — its exports map
  /// does not expose './package.json', so that path must never be used as
  /// the probe). Returns the installed letta-code version (read straight
  /// from its package.json file).
  Future<String> smokeVerify({
    required String genDir,
    required Map<String, String> env,
  }) async {
    final entry = File(p.join(genDir, 'dist', 'index.js'));
    if (!entry.existsSync()) {
      throw GatewayGenerationException('gateway entry missing: ${entry.path}');
    }
    final nodeExe = (await _runtime.resolve()).nodeExe;
    if (nodeExe == null) {
      throw GatewayGenerationException('bundled Node runtime unavailable');
    }
    final result = await Process.run(
      nodeExe,
      lettaMsixHelperAvailable(nodeExe)
          ? [p.join(p.dirname(nodeExe), 'letta-msix.cjs'), 'verify']
          : const ['-p', "require.resolve('@letta-ai/letta-code')"],
      workingDirectory: genDir,
      environment: env,
      includeParentEnvironment: false,
      stdoutEncoding: const Utf8Codec(allowMalformed: true),
      stderrEncoding: const Utf8Codec(allowMalformed: true),
    );
    if (result.exitCode != 0) {
      final err = ((result.stderr as String).trim());
      throw GatewayGenerationException(
          'Letta runtime probe failed in the generation '
          '(exit ${result.exitCode}): ${err.isEmpty ? 'no output' : err}');
    }
    final pkgFile =
        File(p.join(genDir, 'node_modules', '@letta-ai', 'letta-code',
            'package.json'));
    String version;
    try {
      version = (jsonDecode(pkgFile.readAsStringSync())
              as Map<String, dynamic>)['version'] as String;
    } on Object {
      throw GatewayGenerationException(
          'letta-code package.json unreadable: ${pkgFile.path}');
    }
    if (version.isEmpty) {
      throw GatewayGenerationException('letta-code version probe empty');
    }
    return version;
  }

  /// Marks a generation verified. `installed.json` only exists on complete,
  /// smoke-passed installs — it is the single truth for "installed".
  Future<void> markInstalled({
    required String key,
    required String genDir,
    required String lettaVersion,
  }) async {
    final probe = await _runtime.resolve();
    final payload = jsonEncode({
      'key': key,
      'lettaCode': lettaVersion,
      'node': probe.nodeVersion,
      'installedAt': DateTime.now().toIso8601String(),
    });
    await File(p.join(genDir, 'installed.json')).writeAsString(payload);
  }

  /// Points the app at a verified generation (atomic tmp+rename).
  Future<void> activate(String key) async {
    final root = await _generationsRoot();
    final active = File(p.join(root, 'active.json'));
    final tmp = File(p.join(root, 'active.json.tmp'));
    await tmp.writeAsString(jsonEncode({'key': key}));
    tmp.renameSync(active.path);
  }

  /// The verified, active generation — or null when Letta is not installed.
  Future<GatewayGeneration?> activeGeneration() async {
    try {
      final root = await _generationsRoot();
      final active = File(p.join(root, 'active.json'));
      if (!active.existsSync()) return null;
      final key =
          (jsonDecode(active.readAsStringSync()) as Map<String, dynamic>)['key']
              as String?;
      if (key == null || key.isEmpty) return null;
      final genDir = Directory(p.join(root, key));
      if (!genDir.existsSync()) return null;
      final installed = File(p.join(genDir.path, 'installed.json'));
      if (!installed.existsSync()) return null;
      final entry = File(p.join(genDir.path, 'dist', 'index.js'));
      if (!entry.existsSync()) return null;
      final info =
          jsonDecode(installed.readAsStringSync()) as Map<String, dynamic>;
      return GatewayGeneration(
        key: key,
        dir: genDir.path,
        entry: entry.path,
        lettaCodeVersion: info['lettaCode'] as String?,
      );
    } on Object {
      return null;
    }
  }

  /// Lists every generation dir (verified or not) — for cleanup.
  Future<List<Directory>> listAll() async {
    try {
      final root = await _generationsRoot();
      final dir = Directory(root);
      if (!dir.existsSync()) return const [];
      return dir.listSync().whereType<Directory>().toList();
    } on Object {
      return const [];
    }
  }

  /// Removes one generation dir (best-effort). Never touches the active
  /// pointer — callers decide.
  Future<void> remove(String key) async {
    try {
      final root = await _generationsRoot();
      Directory(p.join(root, key)).deleteSync(recursive: true);
    } on Object {
      // Best-effort cleanup.
    }
  }

  /// Uninstall: every generation + the active pointer. Touches NOTHING
  /// outside `%USERPROFILE%\FlightStudio\ai-runtime` (no global npm, no
  /// ~/.letta).
  Future<void> removeAll() async {
    try {
      final root = await _generationsRoot();
      Directory(root).deleteSync(recursive: true);
    } on Object {
      // Best-effort cleanup.
    }
  }

  // ── Internals ─────────────────────────────────────────────────────────────

  static void _copyFile(File src, String destPath) {
    src.copySync(destPath);
  }

  static void _copyTree(Directory src, Directory dest) {
    dest.createSync(recursive: true);
    for (final entity in src.listSync(recursive: false)) {
      final destPath = p.join(dest.path, p.basename(entity.path));
      if (entity is File) {
        entity.copySync(destPath);
      } else if (entity is Directory) {
        _copyTree(entity, Directory(destPath));
      }
    }
  }

  /// FNV-1a 64-bit over the bytes — a stable, dependency-free cache key.
  /// Not a security artifact: it only distinguishes template/runtime pairs.
  static int _fnv1a(List<int> bytes) {
    var hash = 0xcbf29ce484222325;
    for (final b in bytes) {
      hash ^= b;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash;
  }
}

class GatewayGeneration {
  GatewayGeneration({
    required this.key,
    required this.dir,
    required this.entry,
    this.lettaCodeVersion,
  });

  final String key;
  final String dir;
  final String entry;
  final String? lettaCodeVersion;
}

class GatewayGenerationException implements Exception {
  GatewayGenerationException(this.message);

  final String message;

  @override
  String toString() => message;
}
