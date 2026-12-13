import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import '../../core/logging/app_log.dart';
import '../../data/ai/gateway_process.dart';
import '../sim_connection_service.dart';
import '../xplane/xplane_connector.dart';
import 'bridge_ipc_server.dart';
import 'catalog/catalog_service.dart';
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

  /// Boots the store + IPC server + capability catalog. Skipped under
  /// `flutter test` — no MCP server exists there to serve and the
  /// socket must not linger.
  Future<void> start() async {
    if (_ipc != null) return;
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      AppLog.i('bridge', 'start skipped (flutter test)');
      return;
    }
    try {
      // The capability catalog (DataRefs.txt/Commands.txt of the
      // configured install) loads before the IPC server so the
      // catalog endpoints serve from the first request. The instance
      // cache is only filled during gateway spawn (first chat); at
      // boot it is still null, so resolve the paths directly.
      final catalogs = GatewayProcess.instance.catalogPaths ??
          await GatewayProcess.findCatalogPaths();
      if (catalogs != null) {
        await CatalogService.instance.load(
          datarefsPath: catalogs.datarefsPath,
          commandsPath: catalogs.commandsPath,
        );
      }
      final ipc = BridgeIpcServer(
        store: store,
        // The live connector's transport powers the control endpoints;
        // null while no sim link is up (endpoints answer 503 then).
        controlTransport: () {
          final connector = SimConnectionService.instance.activeConnector;
          return connector is XPlaneConnector ? connector.transport : null;
        },
        // Link epochs for /state reporting and grant binding: a grant
        // minted for one aircraft dies when another loads.
        epochSource: () {
          final connector = SimConnectionService.instance.activeConnector;
          return connector == null
              ? null
              : (
                  session: connector.sessionEpoch,
                  aircraft: connector.aircraftEpoch,
                );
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
