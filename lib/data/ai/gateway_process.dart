import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/logging/app_log.dart';
import '../../data/settings/settings_keys.dart';
import '../../data/settings/simulator_install.dart';
import '../../sim/bridge/bridge_service.dart';
import 'bundled_node_runtime.dart';
import 'gateway_client.dart';
import 'gateway_generation.dart';

/// Owns the Agent Gateway subprocess lifecycle.
///
/// Dev layout: the gateway lives at `<repo>/agent_gateway/` (TypeScript,
/// built to `dist/`), Node comes from the developer's PATH, and the MCP
/// server runs via `dart run` — the classic repo workflow, unchanged.
///
/// Release layout: the installation ships a bundled Node.js runtime
/// (`runtime/node/`), an immutable gateway template (`agent_gateway/`) and
/// the compiled MCP executable (`mcp/bin/`). The gateway runs from the
/// ACTIVE generation under the user-writable ai-runtime tree (installed via
/// Settings → AI with the bundled npm), on the bundled Node, with an
/// isolated child environment — never a system Node, never the repo walk-up.
class GatewayProcess {
  GatewayProcess._();

  static final GatewayProcess instance = GatewayProcess._();

  Process? _process;
  Future<bool>? _starting;

  /// Catalog paths resolved at the last spawn (null before the first
  /// spawn / when the install has no catalogs) — the per-turn chat
  /// context and the Bridge read these to point the copilot at the
  /// official files.
  ({String datarefsPath, String? commandsPath})? catalogPaths;

  /// Resolves the official catalog files of the FIRST configured
  /// X-Plane install: DataRefs.txt (required) + Commands.txt (optional)
  /// under `<install>/Resources/plugins/`. Null when no install is
  /// configured or DataRefs.txt is missing. Shared by the gateway env
  /// (per-spawn) and the Bridge boot — the Bridge CANNOT rely on
  /// [catalogPaths] alone: that field is only populated during a
  /// gateway spawn, which happens on the first chat message, long
  /// after `BridgeService.start()` needed the paths at boot.
  static Future<({String datarefsPath, String? commandsPath})?>
      findCatalogPaths() async {
    try {
      final sims = await SharedPreferencesAsync().getString(
            SettingsKeys.simulators,
          ) ??
          '';
      final first = SimulatorInstall.decodeList(sims)
          .where((s) => s.type == SimulatorType.xplane12)
          .firstOrNull;
      if (first == null) return null;
      final plugins = p.join(first.path, 'Resources', 'plugins');
      final datarefs = File(p.join(plugins, 'DataRefs.txt'));
      if (!await datarefs.exists()) return null;
      final commands = File(p.join(plugins, 'Commands.txt'));
      return (
        datarefsPath: datarefs.path,
        commandsPath: await commands.exists() ? commands.path : null,
      );
    } on Exception {
      // Settings unreadable (fresh install / tests) — callers degrade.
      return null;
    }
  }

  /// Bearer token for THIS app's gateway session. Generated before each
  /// spawn and handed to the gateway via `FLIGHTSTUDIO_GATEWAY_TOKEN`; the
  /// gateway then refuses every unauthenticated caller. Null before the
  /// first spawn (dev-run gateways without the env var serve unauthenticated
  /// with a loud warning on their side).
  String? currentToken;

  bool get isRunning => _process != null;

  /// Ensures the gateway answers on [GatewayClient.baseUrl]. Spawns it when
  /// missing. A healthy gateway that this process did NOT spawn is a stale
  /// instance from an earlier app run (possibly older code) — it is evicted
  /// so the current build always serves.
  Future<bool> ensureRunning() async {
    if (await _isHealthy()) {
      if (_process != null) return true;
      await _evictStaleGateway();
    }
    if (_starting != null) return _starting!;
    _starting = _spawn();
    try {
      return await _starting!;
    } finally {
      _starting = null;
    }
  }

  /// Kills whatever process listens on the gateway port (netstat lookup),
  /// so the next spawn binds cleanly. Only called when the listener is not
  /// our own child.
  Future<void> _evictStaleGateway() async {
    try {
      final port = GatewayClient.baseUrl.split(':').last;
      final result = await Process.run('netstat', ['-ano', '-p', 'tcp']);
      final text = result.stdout as String? ?? '';
      final ownPid = _process?.pid ?? -1;
      for (final line in text.split('\n')) {
        if (!line.contains('LISTENING')) continue;
        if (!line.contains(':$port')) continue;
        final parts = line.trim().split(RegExp(r'\s+'));
        final pid = int.tryParse(parts.last);
        if (pid == null || pid <= 0 || pid == ownPid) continue;
        await Process.run('taskkill', ['/PID', '$pid', '/T', '/F']);
      }
      // Give the OS a moment to release the port.
      await Future<void>.delayed(const Duration(milliseconds: 600));
    } on Exception {
      // Best-effort eviction.
    }
  }

  /// Environment handed to the gateway so it can mount FlightStudio Core
  /// (the Dart stdio MCP server) for the agent:
  /// - `FLIGHTSTUDIO_NAVDATA_DB` — the app's navdata database (read-only
  ///   for the MCP server; audited tool calls land next to it).
  /// - `FLIGHTSTUDIO_PROJECT_ROOT` — project root containing
  ///   `bin/mcp_flightstudio_core.dart`; only set in dev-style layouts, so
  ///   release builds simply run the agent without MCP tools.
  /// - `FLIGHTSTUDIO_XPLANE_PORT` — the X-Plane Web API port for the
  ///   `get_sim_state` tool (read from settings; default 8086).
  Future<Map<String, String>> _flightStudioEnv() async {
    final env = <String, String>{};
    try {
      final dir = await getApplicationSupportDirectory();
      env['FLIGHTSTUDIO_NAVDATA_DB'] =
          p.join(dir.path, 'navdata.sqlite');
    } on Exception {
      // No support directory (tests) — skip.
    }
    try {
      env['FLIGHTSTUDIO_XPLANE_PORT'] =
          '${await SharedPreferencesAsync().getInt(
                SettingsKeys.xplaneWebApiPort,
              ) ?? 8086}';
    } on Exception {
      // Settings unavailable (tests) — the tool falls back to 8086.
    }
    // Bridge IPC coordinates — how the MCP server's get_sim_state (and
    // later read/control tools) reaches the app's telemetry store.
    final bridgePort = BridgeService.instance.ipcPort;
    if (bridgePort != null) {
      env['FLIGHTSTUDIO_BRIDGE_PORT'] = '$bridgePort';
      final bridgeToken = BridgeService.instance.ipcToken;
      if (bridgeToken != null) {
        env['FLIGHTSTUDIO_BRIDGE_TOKEN'] = bridgeToken;
      }
    }
    // Reference-file paths for the MCP tools' guidance: the official
    // dataref/command catalogs of the configured X-Plane install. The
    // tools' descriptions point the AI at these (env-resolved at
    // runtime) so it never guesses dataref names. Also cached in
    // [catalogPaths] for anyone reading them later.
    final catalogs = await findCatalogPaths();
    if (catalogs != null) {
      catalogPaths = catalogs;
      env['FLIGHTSTUDIO_DATAREFS_PATH'] = catalogs.datarefsPath;
      final commands = catalogs.commandsPath;
      if (commands != null) {
        env['FLIGHTSTUDIO_COMMANDS_PATH'] = commands;
      }
    }
    final cwd = Directory.current.path;
    if (await File(p.join(cwd, 'bin', 'mcp_flightstudio_core.dart'))
        .exists()) {
      env['FLIGHTSTUDIO_PROJECT_ROOT'] = cwd;
    }
    return env;
  }

  Future<bool> _isHealthy() async {
    try {
      final res = await GatewayClient.instance.status();
      return res != null;
    } on Exception {
      return false;
    }
  }

  Future<bool> _spawn() async {
    // Another gateway may have come up while we were starting.
    if (await _isHealthy()) return true;

    // Evict WHATEVER holds the port that is not our own child — including
    // a stale gateway from an earlier app run that answers 401 to our
    // fresh token (an authenticated stale gateway reads as "unhealthy"
    // but still holds 8787, and would crash our spawn with EADDRINUSE).
    await _evictStaleGateway();

    return kReleaseMode
        ? await _spawnFromGeneration()
        : await _spawnDev();
  }

  /// Release: bundled Node + the active generation + the isolated child
  /// environment. Every missing piece is a structured failure with a log
  /// reason — never a silent fallback to a system Node or repo layout.
  Future<bool> _spawnFromGeneration() async {
    final runtime = BundledNodeRuntime.instance;
    final probe = await runtime.resolve();
    if (!probe.isReady) {
      AppLog.e(
          'gateway-process', 'bundled Node unavailable: ${probe.message}');
      return false;
    }
    final generations = GatewayGenerations(runtime);
    final gen = await generations.activeGeneration();
    if (gen == null) {
      AppLog.e('gateway-process',
          'Letta runtime not installed (no active generation) — install '
          'it via Settings → AI');
      return false;
    }
    final env = await runtime.childEnvironment();
    if (env == null) {
      AppLog.e('gateway-process',
          'bundled Node environment unavailable: ${probe.message}');
      return false;
    }
    // The compiled stdio MCP server staged next to the exe — the gateway
    // mounts it directly (no Dart SDK involved on the user's machine).
    final mcpExe = File(p.join(
        p.dirname(Platform.resolvedExecutable), 'mcp', 'bin',
        'mcp_flightstudio_core.exe'));
    if (mcpExe.existsSync()) {
      env['FLIGHTSTUDIO_MCP_EXE'] = mcpExe.path;
    } else {
      AppLog.w('gateway-process',
          'compiled MCP executable missing from the installation — the '
          'agent will run without FlightStudio tools');
    }
    return await _launch(probe.nodeExe!, gen.entry, gen.dir, env);
  }

  /// Dev: the repo's agent_gateway on the system Node (developer machine).
  Future<bool> _spawnDev() async {
    final gatewayDir = _locateGatewayDir();
    if (gatewayDir == null) return false;
    final entry = File(
      '${gatewayDir.path}${Platform.pathSeparator}dist${Platform.pathSeparator}index.js',
    );
    if (!await entry.exists()) return false;

    final node = await _findNode();
    if (node == null) return false;
    return await _launch(node, entry.path, gatewayDir.path, {
      ...Platform.environment,
      'FS_LOG_DIR': AppLog.dirPath ?? Directory.systemTemp.path,
    });
  }

  /// Common launch: fresh token, gateway env wiring, stdout/stderr capture
  /// into the crash log, and the /health poll.
  Future<bool> _launch(
    String node,
    String entry,
    String workingDirectory,
    Map<String, String> baseEnv,
  ) async {
    try {
      // The gateway logger writes gateway-<date>.log into the shared log
      // directory (FS_LOG_DIR); stdout/stderr land in gateway-stdout-<date>
      // .log as a crash capture for anything the logger misses (native
      // stacks, library errors).
      final logDir = AppLog.dirPath ?? Directory.systemTemp.path;
      final day = DateTime.now();
      final dayStr =
          '${day.year.toString().padLeft(4, '0')}-'
          '${day.month.toString().padLeft(2, '0')}-'
          '${day.day.toString().padLeft(2, '0')}';
      // Fresh high-entropy token per spawn: the gateway enforces it as a
      // Bearer secret on every route, so other local processes cannot drive
      // the copilot even though the port is loopback-only.
      final token = _generateToken();
      final process = await Process.start(
        node,
        [entry],
        workingDirectory: workingDirectory,
        environment: {
          ...baseEnv,
          'FS_LOG_DIR': logDir,
          'FLIGHTSTUDIO_GATEWAY_TOKEN': token,
          ...await _flightStudioEnv(),
        },
      );
      currentToken = token;
      _process = process;
      final logSink = File(
        '$logDir${Platform.pathSeparator}gateway-stdout-$dayStr.log',
      ).openWrite(mode: FileMode.append);
      logSink.writeln(
        '${DateTime.now().toIso8601String()} [INFO ] [gateway-process]'
            ' spawn pid=${process.pid} entry=$entry',
      );
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(logSink.writeln, onError: (Object _) {});
      process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(logSink.writeln, onError: (Object _) {});
      unawaited(
        process.exitCode.then((code) {
          if (_process == process) _process = null;
          logSink.writeln(
            '${DateTime.now().toIso8601String()} [INFO ] [gateway-process]'
                ' exit code=$code',
          );
          logSink.close();
          AppLog.i('gateway-process', 'gateway exited code=$code');
        }),
      );

      // Wait for /health — the Letta runtime warms up in the background, so
      // this is just the HTTP listener.
      const poll = Duration(milliseconds: 300);
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(poll);
        if (await _isHealthy()) return true;
        if (_process == null) return false; // died
      }
      return false;
    } on Exception {
      _process = null;
      return false;
    }
  }

  /// Stops the subprocess tree (gateway + its app-server child) and waits
  /// for the port to be released. Tree-kill matters: killing only the
  /// gateway orphans the spawned Letta app-server.
  Future<void> stop() async {
    final p = _process;
    _process = null;
    if (p != null) {
      if (Platform.isWindows) {
        await Process.run('taskkill', ['/PID', '${p.pid}', '/T', '/F']);
      } else {
        p.kill();
      }
    }
    // Give the OS a moment to release the port.
    await Future<void>.delayed(const Duration(milliseconds: 600));
  }

  /// One-click Letta wipe: stops the gateway tree (including the Letta
  /// app-server that holds `~/.letta` open) and deletes every Letta-owned
  /// file (`~/.letta` — agents, conversations, memory, provider
  /// credentials, logs). The next message re-initializes everything.
  /// Returns true when the directory is gone (or never existed).
  static Future<bool> deleteLettaData() async {
    await GatewayProcess.instance.stop();
    final home = Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        '';
    if (home.isEmpty) return false;
    final dir = Directory(
      '$home${Platform.pathSeparator}.letta',
    );
    for (var attempt = 0; attempt < 6; attempt++) {
      try {
        if (!await dir.exists()) return true;
        await dir.delete(recursive: true);
        return true;
      } on FileSystemException {
        // Files still held by a dying process — retry briefly.
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    return !await dir.exists();
  }

  /// Cryptographically random 256-bit hex token for gateway auth.
  static String _generateToken() {
    final bytes = List<int>.generate(32, (_) => _random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static final math.Random _random = math.Random.secure();

  /// Finds the agent_gateway directory: from the current working directory
  /// (dev: repo root) walking up, then from the executable location
  /// (release build folders live inside the repo too).
  Directory? _locateGatewayDir() {
    final candidates = <Directory>[
      Directory.current,
      Directory(Platform.resolvedExecutable).parent,
    ];
    for (final start in candidates) {
      Directory? dir = start;
      for (var depth = 0; depth < 6 && dir != null; depth++) {
        final probe = Directory(
          '${dir.path}${Platform.pathSeparator}agent_gateway',
        );
        final marker = File(
          '${probe.path}${Platform.pathSeparator}package.json',
        );
        if (marker.existsSync()) return probe;
        dir = dir.parent;
      }
    }
    return null;
  }

  Future<String?> _findNode() async {
    const names = ['node.exe', 'node'];
    // PATH lookup first — the standard install case.
    final pathEnv = Platform.environment['PATH'] ?? '';
    for (final dir in pathEnv.split(';')) {
      if (dir.isEmpty) continue;
      for (final name in names) {
        final candidate = File(
          dir.endsWith('\\') ? '$dir$name' : '$dir\\$name',
        );
        if (candidate.existsSync()) return candidate.path;
      }
    }
    // Fallbacks for nvm4w-style layouts without PATH entries.
    final userProfile = Platform.environment['USERPROFILE'];
    if (userProfile != null) {
      final version = Platform.environment['NVM_HOME'];
      if (version != null) {
        final node = File('$version\\node.exe');
        if (node.existsSync()) return node.path;
      }
    }
    return null;
  }
}
