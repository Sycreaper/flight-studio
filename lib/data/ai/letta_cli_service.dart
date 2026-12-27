import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'bundled_node_runtime.dart';
import 'gateway_generation.dart';
import 'gateway_process.dart';
import 'install_log.dart';

/// Result of one Letta runtime detection pass.
class LettaCliStatus {
  const LettaCliStatus({
    required this.nodeInstalled,
    this.nodeVersion,
    required this.nodeMeetsMinimum,
    required this.lettaInstalled,
    this.lettaVersion,
    this.error,
  });

  final bool nodeInstalled;

  /// e.g. `v22.24.0` (the bundled runtime; dev fallback: system node).
  final String? nodeVersion;

  /// Whether the available Node satisfies Letta Code's engines floor.
  final bool nodeMeetsMinimum;

  final bool lettaInstalled;

  /// e.g. `0.34.62`; `null` when no verified generation is active.
  final String? lettaVersion;

  /// Detection error (rare — e.g. storage unavailable).
  final String? error;

  bool get readyToInstall => nodeInstalled && nodeMeetsMinimum;

  bool get ready => nodeInstalled && nodeMeetsMinimum && lettaInstalled;
}

/// Thrown when an install/uninstall npm command exits non-zero. Carries the
/// tail of the combined output for display.
class LettaCliException implements Exception {
  LettaCliException(this.message, this.outputTail);

  final String message;
  final List<String> outputTail;

  /// Last output lines, most useful for the error UI.
  String get tailText => outputTail.join('\n');

  @override
  String toString() => message;
}

/// Detects, installs and uninstalls the app's Letta runtime
/// (`@letta-ai/letta-code` + the locked gateway dependency tree) — the
/// local backend behind Flight Studio's AI copilot.
///
/// How the runtime ships (Windows x64 release): the installation bundles a
/// private Node.js + npm (`runtime/node/`, SHA256-verified official ZIP) and
/// an immutable gateway template (`agent_gateway/` with `package.json`,
/// `package-lock.json`, built `dist/`). "Install" copies the template into a
/// user-writable generation under `%USERPROFILE%\FlightStudio\ai-runtime\generations/`
/// and installs the production dependencies with the BUNDLED npm — the user
/// never installs Node, runs a terminal, or touches global npm. Installs
/// float within the `^0.34` line (the user stays on Letta Code updates) with
/// the lockfile baseline as the reproducible floor; a smoke probe must pass
/// before the generation is activated. Uninstall removes ONLY the app's own
/// generations — never global npm state, never `~/.letta`.
///
/// Dev builds (running from the repo) fall back to the classic system-Node
/// PATH lookup for detection only.
class LettaCliService {
  LettaCliService._();

  static final LettaCliService instance = LettaCliService._();

  /// Node floor Letta Code 0.34.x actually requires (its engines field:
  /// `^22.23.4 || ^24.22.1 || ^26.12.1` — the old "22.19+" doc claim
  /// understates it). Only consulted by the dev system-Node fallback.
  static const int minNodeMajor = 22;
  static const int minNodeMinor = 23;
  static const nodeDownloadUrl = 'https://nodejs.org/en/download';
  static const packageName = '@letta-ai/letta-code';

  /// The in-range upgrade spec for installs (decision: do not pin users to
  /// one Letta Code build; the lockfile baseline installs first, then this
  /// floats to the newest 0.34.x).
  static const floatSpec = '^0.34.62';

  BundledNodeRuntime get _runtime => BundledNodeRuntime.instance;
  GatewayGenerations get _generations =>
      GatewayGenerations(_runtime);

  /// UTF-8 decoding that never throws on stray bytes (npm progress bars).
  final _utf8Lossy = const Utf8Codec(allowMalformed: true);

  /// Runs one full detection pass. Never throws.
  Future<LettaCliStatus> checkStatus() async {
    // Node half: the bundled runtime is authoritative.
    final probe = await _runtime.resolve();
    if (probe.isReady) {
      final gen = await _generations.activeGeneration();
      return LettaCliStatus(
        nodeInstalled: true,
        nodeVersion: probe.nodeVersion,
        nodeMeetsMinimum: true,
        lettaInstalled: gen != null,
        lettaVersion: gen?.lettaCodeVersion,
      );
    }
    // Missing/corrupt bundle: release reports the packaging failure (the
    // settings page tells the user to reinstall); dev falls back to the
    // repo layout — the gateway there runs straight from
    // agent_gateway/node_modules, so "installed" means the repo has its
    // dependencies built.
    if (_runtime.allowDevFallback) {
      final nodeVersion = await _probeSystemNode();
      if (nodeVersion != null) {
        final dev = await _devRuntimeStatus();
        return LettaCliStatus(
          nodeInstalled: true,
          nodeVersion: nodeVersion,
          nodeMeetsMinimum: _meetsMinimum(nodeVersion),
          lettaInstalled: dev != null,
          lettaVersion: dev,
        );
      }
    }
    return LettaCliStatus(
      nodeInstalled: false,
      nodeMeetsMinimum: false,
      lettaInstalled: false,
      error: probe.message,
    );
  }

  /// Installs (or reinstalls) the Letta runtime. Release: fresh generation →
  /// `npm ci` baseline → float to the newest in-range Letta Code →
  /// smoke probe → activate. Dev (repo checkout, no bundled runtime):
  /// `npm ci` + build in agent_gateway with the system toolchain.
  /// Streams npm output line by line. Throws [LettaCliException] on failure;
  /// a failed generation is removed so a retry starts clean.
  Future<void> install({void Function(String line)? onOutput}) async {
    // Every attempt persists its full output to letta-install.log next to
    // the app logs — the streamed UI lines are ephemeral, the file is the
    // evidence when a machine we cannot reach fails to install.
    final log = InstallLog('letta install');
    final emit = log.tee(onOutput);
    await log.begin();
    var detailed = false;
    try {
      final probe = await _runtime.resolve();
      final template = await _generations.resolveTemplate();
      if (template == null) {
        throw LettaCliException(
          'gateway template missing from the installation '
          '(agent_gateway/package.json, package-lock.json or dist/index.js)',
          const [],
        );
      }

      // Dev layout (no bundled runtime, repo checkout): install means the
      // repo workflow. Explicit dev branch, never reachable from a release
      // build (kReleaseMode pins allowDevFallback false). npm ci rips
      // node_modules out from under a LIVE gateway (the running process
      // crashes mid-require) — stop it first, exactly like the release
      // branch stops the active generation.
      if (!probe.isReady && _runtime.allowDevFallback) {
        await GatewayProcess.instance.stop();
        log.line('mode=dev layout — npm ci + build in the repo');
        await _devInstall(template, emit);
        await log.end('success (dev layout)');
        return;
      }

      if (!probe.isReady) {
        throw LettaCliException(
          probe.message ?? 'Bundled Node.js runtime unavailable',
          const [],
        );
      }
      final env = await _runtime.childEnvironment();
      if (env == null) {
        throw LettaCliException(
          probe.message ?? 'Bundled Node.js runtime environment unavailable',
          const [],
        );
      }
      final key = await _generations.computeKey(template, probe);
      final genDir = await _generations.stageFresh(key);
      log.line('mode=release generation — node ${probe.nodeVersion} / '
          'npm ${probe.npmVersion}');
      log.line('key=$key');
      log.line('genDir=$genDir');

      // npm ci replaces node_modules wholesale — never under a live gateway.
      // Stop it first when the new generation is the active one.
      final active = await _generations.activeGeneration();
      if (active != null && active.key == key) {
        await GatewayProcess.instance.stop();
        log.line('stopped the live gateway (its generation is being replaced)');
      }

      try {
        await _runNpm(
          probe,
          env,
          genDir,
          ['ci', '--omit=dev', '--engine-strict', '--no-fund'],
          failureMessage: 'Letta dependency install failed',
          onOutput: emit,
        );

        // Float to the newest in-range Letta Code (user upgrade path). A
        // float failure keeps the lockfile baseline — the smoke probe decides
        // what actually landed.
        try {
          await _runNpm(
            probe,
            env,
            genDir,
            ['install', '$packageName@$floatSpec', '--engine-strict',
             '--omit=dev', '--no-fund'],
            failureMessage: 'Letta Code float failed',
            onOutput: emit,
          );
        } on LettaCliException catch (e) {
          emit(
              '[flight-studio] staying on the lockfile baseline (${e.message})');
        }

        final lettaVersion = await _generations.smokeVerify(
          genDir: genDir,
          env: env,
        );
        await _generations.markInstalled(
          key: key,
          genDir: genDir,
          lettaVersion: lettaVersion,
        );
        await _generations.activate(key);
        emit(
            '[flight-studio] Letta Code $lettaVersion installed and activated');
        await log.end('success: letta-code $lettaVersion (key $key)');
      } on LettaCliException catch (e) {
        detailed = true;
        log.line('FAILED: ${e.message}');
        for (final tailLine in e.outputTail) {
          log.line('  $tailLine');
        }
        await _generations.remove(key);
        await log.end('failure (generation $key removed)');
        rethrow;
      } on GatewayGenerationException catch (e) {
        detailed = true;
        log.line('FAILED: ${e.message}');
        await _generations.remove(key);
        await log.end('failure (generation $key removed)');
        throw LettaCliException(e.message, const []);
      }
    } on Object catch (e) {
      if (!detailed) log.line('FAILED: $e');
      await log.end('failure');
      rethrow;
    }
  }

  /// Uninstalls the Letta runtime. Release: stops the gateway tree and
  /// removes every app-owned generation under
  /// `%USERPROFILE%\FlightStudio\ai-runtime\generations/` plus the active pointer —
  /// the bundled Node runtime, the app-private npm cache, global npm
  /// state and `~/.letta` are NOT touched (the separate "delete agent
  /// data" action owns the latter). Dev (repo checkout): the runtime
  /// lives in `agent_gateway/node_modules` — stop the gateway tree (its
  /// processes hold the native modules open on Windows) and remove that
  /// tree; "install" rebuilds it with npm ci.
  Future<void> uninstall({void Function(String line)? onOutput}) async {
    final log = InstallLog('letta uninstall');
    final emit = log.tee(onOutput);
    await log.begin();
    try {
      // A live gateway (and its Letta app-server child) holds node_modules'
      // native binaries open — stop the tree before deleting anything.
      await GatewayProcess.instance.stop();
      final probe = await _runtime.resolve();
      if (!probe.isReady && _runtime.allowDevFallback) {
        final template = await _generations.resolveTemplate();
        if (template != null) {
          final nodeModules = Directory(p.join(template.path, 'node_modules'));
          if (nodeModules.existsSync()) {
            var removed = false;
            for (var attempt = 0; attempt < 6 && !removed; attempt++) {
              try {
                await nodeModules.delete(recursive: true);
                removed = true;
              } on FileSystemException {
                // A dying child still holds a handle — brief retry.
                await Future<void>.delayed(const Duration(milliseconds: 500));
              }
            }
            if (!removed) {
              log.line('FAILED: node_modules still locked after retries');
              await log.end('failure (dev layout, files locked)');
              throw LettaCliException(
                'node_modules could not be fully removed — a process may '
                'still hold files open. Close Flight Studio and retry.',
                const [],
              );
            }
          }
        }
        emit('[flight-studio] dev runtime removed (node_modules)');
        await log.end('success (dev layout)');
        return;
      }
      await _generations.removeAll();
      emit('[flight-studio] Letta runtime removed');
      await log.end('success (generations removed)');
    } on Object catch (e) {
      log.line('FAILED: $e');
      await log.end('failure');
      rethrow;
    }
  }

  /// Opens the Node.js download page in the user's default browser (dev
  /// fallback helper — the bundled runtime makes this unreachable in a
  /// healthy release install).
  Future<void> openNodeDownloadPage() async {
    if (Platform.isWindows) {
      await Process.run('cmd', [
        '/c',
        'start',
        '',
        nodeDownloadUrl,
      ], runInShell: true);
    } else if (Platform.isMacOS) {
      await Process.run('open', [nodeDownloadUrl]);
    } else {
      await Process.run('xdg-open', [nodeDownloadUrl]);
    }
  }

  // ── Internals ─────────────────────────────────────────────────────────────

  // ── Dev layout (repo checkout; gateway runs from agent_gateway directly) ──

  /// Dev "installed" truth: the repo's agent_gateway has its locked
  /// letta-code in node_modules (dist built counts via resolveTemplate).
  /// Returns the installed letta-code version, or null.
  Future<String?> _devRuntimeStatus() async {
    try {
      final template = await _generations.resolveTemplate();
      if (template == null) return null;
      final pkg = File(p.join(template.path, 'node_modules',
          '@letta-ai', 'letta-code', 'package.json'));
      if (!pkg.existsSync()) return null;
      final json =
          jsonDecode(pkg.readAsStringSync()) as Map<String, dynamic>;
      return json['version'] as String?;
    } on Object {
      return null;
    }
  }

  /// Dev install: the repo workflow — `npm ci` + `npm run build` in
  /// agent_gateway with the developer's system toolchain. This mutates the
  /// dev's own node_modules, exactly as if they had run the commands.
  Future<void> _devInstall(
      Directory template, void Function(String line)? onOutput) async {
    await _runShellStreaming(
      'npm',
      ['ci'],
      workingDirectory: template.path,
      failureMessage: 'Letta dependency install failed (dev: npm ci)',
      onOutput: onOutput,
    );
    await _runShellStreaming(
      'npm',
      ['run', 'build'],
      workingDirectory: template.path,
      failureMessage: 'Gateway build failed (dev: npm run build)',
      onOutput: onOutput,
    );
  }

  /// Shell-spawned streaming runner (dev only — npm.cmd shims need the
  /// shell on Windows).
  Future<void> _runShellStreaming(
    String executable,
    List<String> args, {
    required String workingDirectory,
    required String failureMessage,
    void Function(String line)? onOutput,
  }) async {
    final process = await Process.start(executable, args,
        workingDirectory: workingDirectory, runInShell: true);
    final sink = _OutputSink(onOutput);
    final stdoutDone = process.stdout
        .transform(_utf8Lossy.decoder)
        .transform(const LineSplitter())
        .forEach(sink.add);
    final stderrDone = process.stderr
        .transform(_utf8Lossy.decoder)
        .transform(const LineSplitter())
        .forEach(sink.addError);
    await Future.wait([stdoutDone, stderrDone]);
    final exitCode = await process.exitCode;
    if (exitCode != 0) {
      throw LettaCliException(
        '$failureMessage (exit code $exitCode)',
        sink.lastLines,
      );
    }
  }

  // ── Release internals ─────────────────────────────────────────────────────

  /// Runs one npm command with the bundled Node, streaming output lines.
  /// Runs one npm command via [startNpm]. NOTE: packaged installs route
  /// through the staged letta-msix helper, which only accepts `ci` and
  /// `install` as the first npm argument — adding any OTHER npm subcommand
  /// here (cache, prune, …) must extend the helper's allowlist in
  /// scripts/letta-msix.cjs in the same change.
  Future<void> _runNpm(
    BundledNodeProbe probe,
    Map<String, String> env,
    String workingDirectory,
    List<String> npmArgs, {
    required String failureMessage,
    void Function(String line)? onOutput,
  }) async {
    final process = await startNpm(
      nodeExe: probe.nodeExe!,
      npmCli: probe.npmCli!,
      workingDirectory: workingDirectory,
      environment: env,
      npmArgs: npmArgs,
    );
    final sink = _OutputSink(onOutput);
    final stdoutDone = process.stdout
        .transform(_utf8Lossy.decoder)
        .transform(const LineSplitter())
        .forEach(sink.add);
    final stderrDone = process.stderr
        .transform(_utf8Lossy.decoder)
        .transform(const LineSplitter())
        .forEach(sink.addError);
    await Future.wait([stdoutDone, stderrDone]);
    final exitCode = await process.exitCode;
    if (exitCode != 0) {
      throw LettaCliException(
        '$failureMessage (exit code $exitCode)',
        sink.lastLines,
      );
    }
  }

  /// Dev fallback: system Node version probe.
  Future<String?> _probeSystemNode() async {
    try {
      final result = await Process.run(
        Platform.isWindows ? 'node.exe' : 'node',
        ['--version'],
        stdoutEncoding: _utf8Lossy,
        stderrEncoding: _utf8Lossy,
      );
      if (result.exitCode != 0) return null;
      final out = (result.stdout as String).trim();
      return out.isEmpty ? null : out;
    } on Object {
      return null;
    }
  }

  bool _meetsMinimum(String versionOutput) {
    final match = RegExp(
      r'v?(\d+)\.(\d+)(?:\.(\d+))?',
    ).firstMatch(versionOutput);
    if (match == null) return false;
    final major = int.parse(match.group(1)!);
    final minor = int.parse(match.group(2) ?? '0');
    if (major > minNodeMajor) return true;
    if (major < minNodeMajor) return false;
    return minor >= minNodeMinor;
  }
}

/// Collects streamed process output; keeps a bounded tail for error display.
class _OutputSink {
  _OutputSink(void Function(String line)? onOutput) : _onOutput = onOutput;

  static const int _maxTailLines = 30;

  final void Function(String line)? _onOutput;
  final List<String> _tail = [];
  final List<String> _errors = [];

  /// Appends one stdout line to the rolling tail and forwards it.
  void add(String line) {
    if (line.trim().isEmpty) return;
    _tail.add(line);
    if (_tail.length > _maxTailLines) _tail.removeAt(0);
    _onOutput?.call(line);
  }

  /// Records one stderr line as an error (also tailed).
  void addError(String line) {
    if (line.trim().isEmpty) return;
    _errors.add(line);
    add(line);
  }

  List<String> get lastLines => _errors.isNotEmpty ? _errors : _tail;
}
