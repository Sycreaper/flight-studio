import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import '../../core/logging/app_log.dart';
import '../sim_connection_service.dart';
import '../xplane/xplane_connector.dart';
import 'bridge_ipc_server.dart';
import 'telemetry_store.dart';

/// Root of the FlightStudio Bridge (in-process milestone): owns the ONE
/// [TelemetryStore] every consumer reads (UI and the MCP IPC server) and
/// the [BridgeIpcServer] through which the separate-process Dart MCP
/// server reaches it. Started by `main()` right after settings load;
/// stopped when the app dies (the OS reaps the socket with the process).
///
/// The connection manager (SimConnectionService) stays the component
/// that owns the actual sim link; it PUBLISHES into the store:
///   connector stream → store.publish(snapshot, rawBatch).
class BridgeService extends ChangeNotifier {
  BridgeService._();

  static final BridgeService instance = BridgeService._();

  /// The single authoritative telemetry cache. Read this — never keep a
  /// private copy of sim state.
  final TelemetryStore store = TelemetryStore();

  BridgeIpcServer? _ipc;

  /// The IPC server's bound port (null before [start]).
  int? get ipcPort => _ipc?.port;

  /// The token the MCP server must present (null before [start]).
  String? get ipcToken => _ipc?.token;

  /// Boots the store + IPC server. Skipped under `flutter test` — no
  /// MCP server exists there to serve and the socket must not linger.
  Future<void> start() async {
    if (_ipc != null) return;
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      AppLog.i('bridge', 'start skipped (flutter test)');
      return;
    }
    try {
      final ipc = BridgeIpcServer(
        store: store,
        // The live connector's transport powers the control endpoints;
        // null while no sim link is up (endpoints answer 503 then).
        controlTransport: () {
          final connector = SimConnectionService.instance.activeConnector;
          return connector is XPlaneConnector ? connector.transport : null;
        },
      );
      await ipc.start();
      _ipc = ipc;
      AppLog.i('bridge', 'started — ipc port=${ipc.port}');
      notifyListeners();
    } on Exception catch (e) {
      // A crash here must NEVER take the app down — the MCP tools
      // degrade to their "app Bridge unavailable" texts.
      AppLog.e('bridge', 'start failed: $e');
    }
  }

  /// Stops the IPC server (tests).
  @visibleForTesting
  Future<void> stopForTest() async {
    await _ipc?.stop();
    _ipc = null;
    store.clear();
  }
}
