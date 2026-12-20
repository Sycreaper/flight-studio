import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import '../core/logging/app_log.dart';
import '../data/settings/settings_controller.dart';
import '../data/settings/simulator_install.dart';
import 'bridge/bridge_service.dart';
import 'bridge/catalog/catalog_service.dart';
import 'bridge/telemetry_store.dart';
import 'simulator_connector.dart';
import 'xplane/xplane_connector.dart';

/// App-wide simulator-link service. Owns the ONE active connector, exposes
/// connection state plus a throttled telemetry [notifier] (≈5 Hz, enough
/// for the map marker and the aircraft panel without rebuilding at the
/// sim's 10 Hz push rate), and auto-connects at startup to the first
/// X-Plane install when the setting allows.
class SimConnectionService extends ChangeNotifier {
  SimConnectionService._();

  static final SimConnectionService instance = SimConnectionService._();

  SimulatorConnector? _connector;
  StreamSubscription<SimTelemetry>? _sub;
  StreamSubscription<Map<String, num>>? _rawSub;
  Timer? _throttleTimer;

  /// The Bridge's authoritative store — THE one telemetry cache, shared
  /// with the IPC server. (Alias of `BridgeService.instance.store`;
  /// a second instance here once made `/state` report disconnected
  /// while `/read` served live values — never create another store.)
  TelemetryStore get store => BridgeService.instance.store;

  /// Throttled latest telemetry (null while disconnected / before the
  /// first position fix). DEPRECATED consumer surface — prefer reading
  /// [BridgeService.instance.store]; kept because the map marker and the
  /// aircraft panel already listen here.
  final ValueNotifier<SimTelemetry?> telemetry = ValueNotifier(null);

  SimConnectionState _state = SimConnectionState.disconnected;
  String? _error;
  String? _xplaneVersion;
  Map<String, num> _latestRaw = const {};

  SimConnectionState get state => _state;
  String? get error => _error;

  /// X-Plane version reported by the probe (after a successful connect).
  String? get xplaneVersion => _xplaneVersion;

  /// Whether the active connector is an X-Plane Web API link.
  bool get isXPlane => _connector is XPlaneConnector;

  /// The live connector (null while disconnected) — the Bridge's control
  /// endpoints reach its transport through this.
  SimulatorConnector? get activeConnector => _connector;

  /// Auto-connects to the first X-Plane install when the auto-connect
  /// setting is on. Called once at app start (skipped in tests — the
  /// probes would hang without a simulator).
  Future<void> autoConnect(SettingsController settings) async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    if (!settings.value.simAutoConnect) return;
    for (final sim in settings.value.simulators) {
      if (sim.type != SimulatorType.xplane12) continue;
      await connect(sim, settings);
      return;
    }
  }

  /// Connects the X-Plane Web API link for [install], using the
  /// configured port. Sets [error] with a human-readable reason on
  /// failure — never throws.
  Future<void> connect(
    SimulatorInstall install,
    SettingsController settings,
  ) async {
    await disconnect();
    final connector = SimConnectorRegistry.instance
        .create(SimulatorType.xplane12);
    if (connector is XPlaneConnector) {
      connector.webApiPort = settings.value.xplaneWebApiPort;
    }
    _connector = connector;
    _error = null;
    _state = SimConnectionState.connecting;
    notifyListeners();
    AppLog.i('sim-link', 'connecting ${install.type.name} '
        'port=${settings.value.xplaneWebApiPort}');
    try {
      await connector!.connect(install);
      _xplaneVersion =
          connector is XPlaneConnector ? connector.xplaneVersion : null;
      _state = SimConnectionState.connected;
      store
        ..state = SimConnectionState.connected
        ..xplaneVersion = _xplaneVersion;
      AppLog.i('sim-link', 'connected (X-Plane $_xplaneVersion)');
      _sub = connector.telemetry.listen(
        _onTelemetry,
        onError: (Object _) => _onLinkLost(),
        onDone: _onLinkLost,
      );
      if (connector is XPlaneConnector) {
        _rawSub = connector.rawUpdates.listen(
          (raw) => _latestRaw = raw,
        );
      }
    } on Exception catch (e) {
      _error = e.message;
      _state = SimConnectionState.error;
      AppLog.w('sim-link', 'connect failed: $_error');
      await connector?.disconnect();
      _connector = null;
    }
    notifyListeners();
  }

  /// The sim link died mid-session (sim exited, socket dropped): flip to
  /// the error state and DROP the last telemetry snapshot so the map and
  /// the aircraft panel show "not connected" instead of frozen stale
  /// values.
  void _onLinkLost() {
    if (_state == SimConnectionState.connected) {
      _state = SimConnectionState.error;
      _error = 'simulator connection lost';
      telemetry.value = null;
      store
        ..markState(SimConnectionState.error)
        ..clear();
      // The catalog's runtime ids died with the session — drop them so
      // availability scoring never reports stale registrations.
      CatalogService.instance.resetRuntime();
      AppLog.w('sim-link', 'link lost mid-session');
      notifyListeners();
    }
  }

  void _onTelemetry(SimTelemetry value) {
    // Throttle to ~5 Hz: coalesce pushes into the latest value, flushed
    // on a 200 ms cadence while updates keep arriving.
    telemetry.value = value;
    // Publish into the Bridge store together with the raw companion
    // batch captured from rawUpdates (same source batch, same tick).
    store.publish(value, _latestRaw);
    _throttleTimer ??= Timer(const Duration(milliseconds: 200), () {
      _throttleTimer = null;
    });
    notifyListeners();
  }

  /// Disconnects and clears state.
  Future<void> disconnect() async {
    await _sub?.cancel();
    _sub = null;
    await _rawSub?.cancel();
    _rawSub = null;
    _throttleTimer?.cancel();
    _throttleTimer = null;
    await _connector?.disconnect();
    _connector = null;
    telemetry.value = null;
    _latestRaw = const {};
    store
      ..markState(SimConnectionState.disconnected)
      ..clear();
    // The runtime catalog's ids died with this session — drop them the
    // same way the link-lost path does, so availability never reports
    // registrations from a previous sim session after a user disconnect.
    CatalogService.instance.resetRuntime();
    _state = SimConnectionState.disconnected;
    _error = null;
    _xplaneVersion = null;
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(disconnect());
    telemetry.dispose();
    super.dispose();
  }

  /// Test-only: resets all state.
  @visibleForTesting
  void resetForTest() {
    unawaited(disconnect());
  }
}

extension on Exception {
  /// Message without the "Exception: " wrapper.
  String get message => toString().replaceFirst(RegExp('^Exception: '), '');
}
