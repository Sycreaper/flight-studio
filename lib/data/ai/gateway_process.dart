import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kReleaseMode, visibleForTesting;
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

  /// Human-readable reason for the last failed [ensureRunning] (null when
  /// the last attempt succeeded or none ran yet). Chat surfaces this
  /// verbatim as the assistant's failure message so a packaging/port
  /// problem names its cause instead of a generic "gateway not ready".
  String? lastFailure;

  bool get isRunning => _process != null;

  /// Ensures the gateway answers on [GatewayClient.baseUrl]. Spawns it when
  /// missing. A healthy gateway that this process did NOT spawn is a stale
  /// instance from an earlier app run (possibly older code) — it is evicted
  /// (identity-verified first: only a provable FlightStudio gateway is ever
  /// killed, never an arbitrary port squatter) so the current build always
  /// serves. A port held by a NON-gateway process is left alone and
  /// reported through [lastFailure].
  Future<bool> ensureRunning() async {
    if (await _isHealthy()) {
      if (_process != null) {
        lastFailure = null;
        return true;
      }
      await _evictStaleGateway();
    }
    if (_starting != null) return _starting!;
    _starting = _spawn();
    try {
      final ok = await _starting!;
      if (ok) lastFailure = null;
      return ok;
    } finally {
      _starting = null;
    }
  }

  /// Kills the processes listening on the gateway port that can be VERIFIED
  /// as this app's own gateway (a stale instance from an earlier run), so
  /// the next spawn binds cleanly. Identity is proven before any kill:
  /// the image must be node.exe AND its command line must point at a
  /// gateway entry this app owns (the repo's agent_gateway, a
  /// user-writable generation, or the bundled runtime's node). Anything
  /// else — another program squatting on the port — is NEVER killed
  /// (audit P0-07) and makes this return false.
  Future<bool> _evictStaleGateway() async {
    try {
      final port = GatewayClient.baseUrl.split(':').last;
      final result = await Process.run('netstat', ['-ano', '-p', 'tcp']);
      final text = result.stdout as String? ?? '';
      final ownPid = _process?.pid ?? -1;
      final pids = listeningPidsOnPort(text, port);
      final victims = <int>[];
      String? foreign;
      for (final pid in pids) {
        if (pid == ownPid) continue;
        final identity = await _processIdentity(pid);
        final bundledNodeRoot = await _bundledNodeRoot();
        if (isOwnGatewayImage(identity, bundledNodeRoot)) {
          victims.add(pid);
        } else {
          foreign = 'PID $pid'
              '${identity.executablePath == null ? '' : ' (${identity.executablePath})'}';
        }
      }
      for (final pid in victims) {
        AppLog.w('gateway-process', 'evicting stale gateway pid=$pid');
        await Process.run('taskkill', ['/PID', '$pid', '/T', '/F']);
      }
      if (victims.isNotEmpty) {
        // Give the OS a moment to release the port.
        await Future<void>.delayed(const Duration(milliseconds: 600));
      }
      if (foreign != null) {
        lastFailure =
            'The AI gateway port ($port) is occupied by another program '
            '($foreign). Close that program — or stop the service using the '
            'port — and try again. Flight Studio does not kill processes '
            'it cannot verify as its own.';
        return false;
      }
      return true;
    } on Exception {
      // netstat/PowerShell unavailable — nothing was killed (safe), and
      // the spawn attempt itself decides whether the port is usable.
      return true;
    }
  }

  /// Extracts the PIDs of TCP LISTENING sockets whose LOCAL address ends
  /// in exactly [port]. Column-exact: `:8787` must not match `:87871`,
  /// and the foreign-address column is never considered.
  @visibleForTesting
  static List<int> listeningPidsOnPort(String netstatOutput, String port) {
    final pids = <int>[];
    for (final raw in netstatOutput.split('\n')) {
      final parts = raw.trim().split(RegExp(r'\s+'));
      if (parts.length < 5) continue;
      if (parts[0].toUpperCase() != 'TCP') continue;
      if (parts[3].toUpperCase() != 'LISTENING') continue;
      // Exact local-port match: the digits after the last colon of the
      // local address must equal the port (no substring hits).
      if (parts[1].split(':').last != port) continue;
      final pid = int.tryParse(parts[4]);
      if (pid != null && pid > 0) pids.add(pid);
    }
    return pids;
  }

  /// Whether a process identity is THIS app's own gateway: the image must
  /// be node AND the command line must run a gateway entry we own — the
  /// repo's `agent_gateway/dist/index.js` (dev), a generation under the
  /// user-writable `ai-runtime` tree (release), or the bundled runtime's
  /// own node (release; then the command line may be anything we launched).
  /// A node.exe running someone else's app is NOT ours and must never be
  /// killed (audit P0-07).
  @visibleForTesting
  static bool isOwnGatewayImage(
    ({String? executablePath, String? commandLine}) identity,
    String? bundledNodeRoot,
  ) {
    final exe = identity.executablePath;
    if (exe == null) return false;
    // basename on the forward-slashed form: p.basename is context-sensitive,
    // so a Windows-style path fed on a POSIX host would never split into the
    // image name and every identity would read as foreign.
    final exeName = p.basename(exe.replaceAll('\\', '/')).toLowerCase();
    if (exeName != 'node.exe' && exeName != 'node') return false;
    if (bundledNodeRoot != null && _isPathWithin(exe, bundledNodeRoot)) {
      return true; // our runtime's node — everything it runs is ours
    }
    final cmd = (identity.commandLine ?? '').replaceAll('\\', '/');
    final runsOwnEntry =
        cmd.contains('agent_gateway/') && cmd.contains('dist/index.js');
    final runsGeneration = cmd.contains('ai-runtime/generations/') &&
        cmd.contains('dist/index.js');
    return runsOwnEntry || runsGeneration;
  }

  /// Whether [candidate] equals [root] or lies inside it (normalized and
  /// case-insensitive, compared on forward slashes so the result does not
  /// depend on the host path context).
  static bool _isPathWithin(String candidate, String root) {
    // Normalize FIRST (the context may rewrite separators), then unify to
    // forward slashes — normalizing after the rewrite would convert them
    // straight back on Windows.
    final c = p.normalize(candidate).replaceAll('\\', '/').toLowerCase();
    final r = p.normalize(root).replaceAll('\\', '/').toLowerCase();
    return c == r || c.startsWith('$r/');
  }

  /// One-shot PowerShell CIM probe for a process's image path and command
  /// line (both may be null when the process is gone, elevated beyond our
  /// reach, or CIM is unavailable — then the caller treats it as
  /// unidentifiable and never kills it).
  Future<({String? executablePath, String? commandLine})> _processIdentity(
    int pid,
  ) async {
    try {
      final psCommand =
          'Get-CimInstance Win32_Process -Filter "ProcessId=$pid" '
          r'| ForEach-Object { $_.ExecutablePath; $_.CommandLine }';
      final result = await Process.run(
        'powershell',
        ['-NoProfile', '-Command', psCommand],
        stdoutEncoding: const Utf8Codec(allowMalformed: true),
        stderrEncoding: const Utf8Codec(allowMalformed: true),
      );
      if (result.exitCode != 0) {
        return (executablePath: null, commandLine: null);
      }
      final lines = (result.stdout as String)
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      return (
        executablePath: lines.isNotEmpty ? lines[0] : null,
        commandLine: lines.length > 1 ? lines.sublist(1).join(' ') : null,
      );
    } on Exception {
      return (executablePath: null, commandLine: null);
    }
  }

  /// The bundled runtime's node root (release), for ownership matching;
  /// null in dev (system node) — the command-line marker decides there.
  Future<String?> _bundledNodeRoot() async {
    try {
      final probe = await BundledNodeRuntime.instance.resolve();
      return probe.isReady ? probe.nodeRoot : null;
    } on Exception {
      return null;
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

    // Evict stale own-instance gateways that hold the port — including one
    // from an earlier app run that answers 401 to our fresh token (an
    // authenticated stale gateway reads as "unhealthy" but still holds
    // 8787, and would crash our spawn with EADDRINUSE). A listener we
    // cannot verify as ours stops everything here with a clear reason.
    if (!await _evictStaleGateway()) return false;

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
      lastFailure = probe.message;
      return false;
    }
    final generations = GatewayGenerations(runtime);
    final gen = await generations.activeGeneration();
    if (gen == null) {
      AppLog.e('gateway-process',
          'Letta runtime not installed (no active generation) — install '
          'it via Settings → AI');
      lastFailure = 'The Letta runtime is not installed yet — open '
          'Settings → AI and click Install, then try again.';
      return false;
    }
    final env = await runtime.childEnvironment();
    if (env == null) {
      AppLog.e('gateway-process',
          'bundled Node environment unavailable: ${probe.message}');
      lastFailure = probe.message;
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
    if (gatewayDir == null) {
      lastFailure = 'agent_gateway not found in the repo (dev layout) — '
          'check out the repository or run the release staging instead.';
      return false;
    }
    final entry = File(
      '${gatewayDir.path}${Platform.pathSeparator}dist${Platform.pathSeparator}index.js',
    );
    if (!await entry.exists()) {
      lastFailure = 'The gateway is not built yet (agent_gateway/dist is '
          'missing) — run "npm ci && npm run build" in agent_gateway, or '
          'use Settings → AI → Install to do it for you.';
      return false;
    }

    final node = await _findNode();
    if (node == null) {
      lastFailure = 'Node.js was not found on PATH (dev layout) — install '
          'Node.js 22.23+ or run a release build, which ships its own.';
      return false;
    }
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
        if (_process == null) {
          // Gateway died during startup — its crash output is in
          // gateway-stdout-<date>.log (native stacks, library errors).
          lastFailure = 'The AI gateway exited during startup — the crash '
              'output is in gateway-stdout-<date>.log inside the app\'s log '
              'directory (see the latest entry for the reason).';
          return false; // died
        }
      }
      lastFailure = 'The AI gateway did not become healthy within 30 s — '
          'its output is in gateway-stdout-<date>.log inside the app\'s log '
          'directory; restarting the app may clear it.';
      return false;
    } on Exception catch (e) {
      _process = null;
      lastFailure = 'The AI gateway could not be started: $e';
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
  ///
  /// Defensive path guard: this may only ever delete the literal
  /// `<user-profile>/.letta` directory — a weird USERPROFILE value can
  /// never redirect the wipe at an arbitrary tree (audit P0-07).
  static Future<bool> deleteLettaData() async {
    await GatewayProcess.instance.stop();
    final home = p.normalize(Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        '');
    if (home.isEmpty) return false;
    final dir = Directory(p.join(home, '.letta'));
    // Only ever the literal <home>/.letta — nothing else is touched.
    if (p.basename(dir.path) != '.letta' || p.dirname(dir.path) != home) {
      return false;
    }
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
