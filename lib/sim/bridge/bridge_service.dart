import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import '../../core/logging/app_log.dart';
import '../../data/ai/gateway_process.dart';
import '../sim_connection_service.dart';
import '../simulator_connector.dart';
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

  /// Monotonic per-boot link generation — bumped every time the ACTIVE
  /// connector instance changes (reconnects, user disconnects, sim exits).
  /// Grant binding uses this instead of the connector's own session
  /// counter, which restarts with every fresh connector instance: without
  /// a bridge-scoped generation, a reconnect inside the 60 s grant TTL
  /// could present identical epoch numbers to a pre-loss grant
  /// (audit P0-04).
  int _linkGeneration = 0;
  Object? _lastConnector;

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
        // Link epochs for /state reporting and grant binding. The session
        // half is the BRIDGE-scoped link generation (monotonic per boot —
        // see [_linkGeneration]); the aircraft half dies on aircraft swap.
        epochSource: _currentEpochs,
      );
      await ipc.start();
      _ipc = ipc;
      // Any link transition away from connected (user disconnect, sim
      // exit, cable pull) kills every live grant immediately — approvals
      // belong to the link they were minted on (audit P0-04).
      SimConnectionService.instance.addListener(_onLinkChanged);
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
    SimConnectionService.instance.removeListener(_onLinkChanged);
    await _ipc?.stop();
    _ipc = null;
    store.clear();
  }

  /// Current link epochs for grant binding: the bridge-scoped monotonic
  /// link generation (bumped on every connector instance change — old
  /// grants die on reconnect even when connector counters restart) plus
  /// the connector's aircraft epoch. Null while no connector is active.
  ({int session, int aircraft})? _currentEpochs() {
    final connector = SimConnectionService.instance.activeConnector;
    if (connector == null) {
      _lastConnector = null;
      return null;
    }
    if (!identical(_lastConnector, connector)) {
      _lastConnector = connector;
      _linkGeneration++;
      _ipc?.clearGrants();
    }
    return (session: _linkGeneration, aircraft: connector.aircraftEpoch);
  }

  /// Link-transition listener: any move away from connected invalidates
  /// every live grant (user disconnect, sim exit, transport loss).
  void _onLinkChanged() {
    final svc = SimConnectionService.instance;
    if (svc.state != SimConnectionState.connected) {
      _ipc?.clearGrants();
    }
  }
}
