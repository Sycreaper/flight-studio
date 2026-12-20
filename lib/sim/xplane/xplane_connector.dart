import 'dart:async';

import '../../core/units/conversions.dart';
import '../../data/settings/simulator_install.dart';
import '../simulator_connector.dart';
import 'dataref_value.dart';
import 'xplane_web_client.dart';

/// X-Plane 12 connector over the local Web API (v12.1.1+): REST probes
/// the built-in server (negotiating the API version) and resolves
/// dataref names to session ids, the WebSocket streams value updates
/// (~10 Hz) which are merged into [SimTelemetry] snapshots.
///
/// Dataref names follow X-Plane's public flightmodel/cockpit2 paths; any
/// name an aircraft does not expose simply stays unresolved and renders
/// as "—" downstream — resolution failures never fail the connection.
/// When the sim exits mid-session the update stream closes with an error
/// and the connector flips to [SimConnectionState.error].
class XPlaneConnector extends SimulatorConnector {
  XPlaneConnector({XPlaneTransport? initialTransport, this.webApiPort = 8086})
      : _transport = initialTransport;

  /// Web API port (X-Plane default 8086; settable from the settings).
  int webApiPort;

  XPlaneTransport? _transport;
  StreamSubscription<Map<int, dynamic>>? _sub;
  final _values = <int, num>{};

  String? _xplaneVersion;
  Timer? _discoveryTimer;

  final _telemetry =
      StreamController<SimTelemetry>.broadcast(sync: false);

  /// Last emitted snapshot (for re-emitting after an identity change).
  SimTelemetry? _lastSnapshot;

  /// Raw dataref name→value companions of each telemetry snapshot (same
  /// batch, unconverted) — the TelemetryStore publishes these for the
  /// IPC/read paths.
  final _rawUpdates =
      StreamController<Map<String, num>>.broadcast(sync: false);

  @override
  SimulatorType get simulatorType => SimulatorType.xplane12;

  @override
  String get displayName => 'X-Plane 12';

  SimConnectionState _state = SimConnectionState.disconnected;
  @override
  SimConnectionState get state => _state;

  @override
  Stream<SimTelemetry> get telemetry => _telemetry.stream;

  /// Raw name→value stream; one element per telemetry snapshot, carrying
  /// the unconverted accumulated values of the whole manifest.
  Stream<Map<String, num>> get rawUpdates => _rawUpdates.stream;

  /// The X-Plane version reported by the probe (after connect).
  String? get xplaneVersion => _xplaneVersion;

  /// The negotiated live transport — the Bridge Control Service reads and
  /// writes through this. Null while disconnected.
  XPlaneTransport? get transport => _transport;

  /// Whether a position fix has arrived yet (false while the sim shows
  /// the main menu / loads the first flight — datarefs don't exist
  /// until then).
  bool get hasPositionFix => _values[_ids[_dLat]] != null;

  // ── Dataref manifest ─────────────────────────────────────────────────────
  // Session ids are looked up by name after connect; names missing from
  // this aircraft's dataref set map to null telemetry fields.

  static const _dLat = 'sim/flightmodel/position/latitude';
  static const _dLon = 'sim/flightmodel/position/longitude';
  static const _dElevM = 'sim/flightmodel/position/elevation';
  static const _dAglFt =
      'sim/cockpit2/gauges/indicators/radio_altimeter_height_ft_pilot';
  static const _dGsMs = 'sim/flightmodel/position/groundspeed';
  static const _dIasKt = 'sim/flightmodel/position/indicated_airspeed';
  static const _dTasMs = 'sim/flightmodel/position/true_airspeed';
  // Native fpm variant — skips the m/s conversion entirely.
  static const _dVsFpm = 'sim/flightmodel/position/vh_ind_fpm';
  static const _dHeadingTrue = 'sim/flightmodel/position/psi';
  static const _dHeadingMag =
      'sim/cockpit2/gauges/indicators/heading_AHARS_deg_mag_pilot';
  static const _dRoll = 'sim/flightmodel/position/phi';
  static const _dPitch = 'sim/flightmodel/position/theta';
  static const _dApServos = 'sim/cockpit2/autopilot/servos_on';
  static const _dApAltFt = 'sim/cockpit2/autopilot/altitude_dial_ft';
  static const _dApHeading = 'sim/cockpit2/autopilot/heading_dial_deg';
  static const _dApSpeedKt = 'sim/cockpit2/autopilot/airspeed_dial_kias';
  static const _dApVsFpm = 'sim/cockpit2/autopilot/vvi_dial_fpm';

  // Aircraft identity datarefs — all STRING (`data`) refs, so they
  // never join the numeric WS [_manifest]: the Web API only streams
  // numbers/arrays, and per the official docs one failed subscription
  // fails the whole batch — mixing a string ref into it would kill the
  // entire link. They are REST-read by [_refreshAircraftIdentity].
  static const _dAircraftName = 'sim/aircraft/viewer/acfname';
  static const _dAircraftIcao = 'sim/aircraft/view/acf_ICAO';
  static const _dAircraftTailnum = 'sim/aircraft/view/acf_tailnum';

  static const _manifest = <String>{
    _dLat, _dLon, _dElevM, _dAglFt, _dGsMs, _dIasKt, _dTasMs, _dVsFpm,
    _dHeadingTrue, _dHeadingMag, _dRoll, _dPitch,
    _dApServos, _dApAltFt, _dApHeading, _dApSpeedKt, _dApVsFpm,
  };

  Map<String, int> _ids = const {};

  @override
  Future<void> connect(SimulatorInstall install) async {
    if (_state == SimConnectionState.connected ||
        _state == SimConnectionState.connecting) {
      return;
    }
    _state = SimConnectionState.connecting;
    // Use an injected transport (tests) or create the real Web API client.
    final transport = _transport ?? XPlaneWebClient(port: webApiPort);
    _transport = transport;
    try {
      _xplaneVersion = await transport.probe();
      _ids = await transport.resolve(_manifest);
      await transport.subscribe(_ids.values);
      _sub = transport.updates.listen(
        _apply,
        onError: (Object _) => _onConnectionLost(),
        onDone: _onConnectionLost,
      );
      _state = SimConnectionState.connected;
      // New session: ids, grants and caches keyed to the previous
      // session epoch are stale by definition.
      _sessionEpoch++;
      _rediscoveryDelay = const Duration(seconds: 4); // fresh backoff
      _scheduleRediscovery();
      // Aircraft identity: STRING refs are not streamable over the
      // numeric WS — REST-read on connect and on every rediscovery
      // merge. Dataref ids stay stable across mid-session aircraft
      // loads, so a light periodic refresh (one REST read per interval)
      // closes the swap window: a changed identity bumps the aircraft
      // epoch and kills every live grant minted for the old aircraft.
      unawaited(_refreshAircraftIdentity());
      _identityTimer?.cancel();
      _identityTimer = Timer.periodic(
        _identityRefreshInterval,
        (_) => unawaited(_refreshAircraftIdentity()),
      );
    } on Exception {
      await transport.dispose();
      _transport = null;
      _state = SimConnectionState.error;
      rethrow;
    }
  }

  String? _aircraftName;

  /// How often the light identity REST-read runs while connected — the
  /// mid-session aircraft-swap detection window.
  static const Duration _identityRefreshInterval = Duration(seconds: 30);

  Timer? _identityTimer;

  int _sessionEpoch = 0;
  int _aircraftEpoch = 0;

  @override
  int get sessionEpoch => _sessionEpoch;

  @override
  int get aircraftEpoch => _aircraftEpoch;

  /// The current aircraft's display identity: "type · tail number"
  /// (e.g. "A330-300 · D-AIKN") when both datarefs answer, either part
  /// alone, or the aircraft's descriptive name as the last fallback.
  /// Null before the first flight loads / unknown aircraft.
  String? get aircraftName => _aircraftName;

  Future<void> _refreshAircraftIdentity() async {
    if (_state != SimConnectionState.connected) return;
    final transport = _transport;
    if (transport == null) return;
    try {
      final ids = await transport.resolve(
        {_dAircraftName, _dAircraftIcao, _dAircraftTailnum},
      );
      Future<String?> readText(String dataref) async {
        final id = ids[dataref];
        if (id == null) return null;
        final value = await transport.readTyped(id);
        return value is DatarefText ? value.text.trim() : null;
      }

      final identity = _composeIdentity(
        name: await readText(_dAircraftName),
        icao: await readText(_dAircraftIcao),
        tailnum: await readText(_dAircraftTailnum),
      );
      if (identity != null && identity != _aircraftName) {
        _aircraftEpoch++;
        _aircraftName = identity;
        final replay = _latestSnapshot(identity);
        if (replay != null) _telemetry.add(replay);
      }
    } on Exception {
      // Identity is best-effort enrichment; never disturbs the link.
    }
  }

  /// "ICAO · tailnum" when both exist — the most useful form for users
  /// and the copilot (before this the AI had to read the two datarefs
  /// by hand to identify the aircraft) — then either part alone, then
  /// the descriptive name. Null when nothing answered.
  static String? _composeIdentity({
    required String? name,
    required String? icao,
    required String? tailnum,
  }) {
    final parts = [icao, tailnum]
        .map((p) => p ?? '')
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.isNotEmpty) return parts.join(' · ');
    return name == null || name.isEmpty ? null : name;
  }

  /// Re-resolves the manifest while the position datarefs are missing —
  /// the official docs note that no datarefs exist until the first
  /// flight is loaded, so a connect at the main menu resolves nothing
  /// and must keep retrying (TRUE exponential backoff, 4 s doubling to a
  /// 15 s cap, kept across retries) until a flight loads. Stops as
  /// soon as lat/lon resolve; resets when a fresh connect() runs.
  Duration _rediscoveryDelay = const Duration(seconds: 4);

  void _scheduleRediscovery() {
    if (hasPositionFix || _state != SimConnectionState.connected) return;
    _discoveryTimer?.cancel();
    _discoveryTimer = Timer(_rediscoveryDelay, () async {
      if (_state != SimConnectionState.connected) return;
      if (hasPositionFix) return;
      try {
        final merged = await _transport!.resolve(_manifest);
        if (merged.isNotEmpty) {
          // Merge: a flight load adds ids without dropping resolved ones.
          _ids = {..._ids, ...merged};
          await _transport!.subscribe(merged.values);
          // A flight load also means the identity may exist now (and a
          // LATER flight load may be a different aircraft).
          unawaited(_refreshAircraftIdentity());
        }
      } on Exception {
        // Transport died mid-rediscovery — the stream error handler takes
        // over the state.
      }
      if (!hasPositionFix && _state == SimConnectionState.connected) {
        _rediscoveryDelay *= 2;
        if (_rediscoveryDelay > const Duration(seconds: 15)) {
          _rediscoveryDelay = const Duration(seconds: 15);
        }
        _scheduleRediscovery();
      }
    });
  }

  void _onConnectionLost() {
    if (_state == SimConnectionState.disconnected) return;
    _discoveryTimer?.cancel();
    _discoveryTimer = null;
    _identityTimer?.cancel();
    _identityTimer = null;
    _state = SimConnectionState.error;
  }

  void _apply(Map<int, dynamic> batch) {
    // Merge this batch into the ACCUMULATED latest values first — the sim
    // only pushes datarefs that CHANGED, so any one batch misses most of
    // the manifest; reading from the accumulation (not the batch) keeps
    // every field stable across updates.
    for (final entry in _ids.entries) {
      final value = batch[entry.value];
      if (value == null) continue;
      if (value is num) {
        _values[entry.value] = value;
      } else if (value is List && value.isNotEmpty && value.first is num) {
        // Array dataref: use the first element (single-value use here).
        _values[entry.value] = value.first as num;
      }
    }

    final lat = _values[_ids[_dLat]];
    final lon = _values[_ids[_dLon]];
    if (lat == null || lon == null) return; // No position fix yet.

    double? opt(String key) => _values[_ids[key]]?.toDouble();

    // Raw companions: the accumulated manifest values, by NAME.
    final raw = <String, num>{
      for (final entry in _ids.entries)
        if (_values[entry.value] != null) entry.key: _values[entry.value]!,
    };

    _rawUpdates.add(raw);
    final snapshot = SimTelemetry(
        latitude: lat.toDouble(),
        longitude: lon.toDouble(),
        // elevation is metres MSL → feet (DataRefs.txt: double, meters).
        // Missing is NOT 0 ft — the snapshot carries null and panels
        // render "—".
        altitudeFt: opt(_dElevM) == null ? null : mToFt(opt(_dElevM)!),
        altitudeAglFt: opt(_dAglFt),
        // groundspeed is m/s → knots (DataRefs.txt: float, m/s).
        groundSpeedKt: opt(_dGsMs) == null ? null : msToKt(opt(_dGsMs)!),
        indicatedAirspeedKt: opt(_dIasKt), // kias already
        // true_airspeed is m/s → knots (DataRefs.txt: float, m/s).
        trueAirspeedKt: opt(_dTasMs) == null ? null : msToKt(opt(_dTasMs)!),
        // vh_ind_fpm is native fpm — no conversion.
        verticalSpeedFpm: opt(_dVsFpm),
        headingDeg: opt(_dHeadingTrue),
        headingMagDeg: opt(_dHeadingMag),
        pitchDeg: opt(_dPitch),
        rollDeg: opt(_dRoll),
        autopilotOn: opt(_dApServos) == null ? null : opt(_dApServos)! != 0,
        apAltitudeFt: opt(_dApAltFt),
        apHeadingDeg: opt(_dApHeading),
        apSpeedKt: opt(_dApSpeedKt),
        apVerticalSpeedFpm: opt(_dApVsFpm),
        aircraftName: _aircraftName,
        timestamp: DateTime.now(),
      );
    _lastSnapshot = snapshot;
    _telemetry.add(snapshot);
  }

  /// Re-emits the last snapshot (if any) with the new aircraft name —
  /// a flight/aircraft switch changes identity long before the next
  /// dataref push, and the UI must not show the old name meanwhile.
  SimTelemetry? _latestSnapshot(String name) =>
      _lastSnapshot == null
          ? null
          : SimTelemetry(
              latitude: _lastSnapshot!.latitude,
              longitude: _lastSnapshot!.longitude,
              altitudeFt: _lastSnapshot!.altitudeFt,
              altitudeAglFt: _lastSnapshot!.altitudeAglFt,
              groundSpeedKt: _lastSnapshot!.groundSpeedKt,
              indicatedAirspeedKt: _lastSnapshot!.indicatedAirspeedKt,
              trueAirspeedKt: _lastSnapshot!.trueAirspeedKt,
              verticalSpeedFpm: _lastSnapshot!.verticalSpeedFpm,
              headingDeg: _lastSnapshot!.headingDeg,
              headingMagDeg: _lastSnapshot!.headingMagDeg,
              pitchDeg: _lastSnapshot!.pitchDeg,
              rollDeg: _lastSnapshot!.rollDeg,
              autopilotOn: _lastSnapshot!.autopilotOn,
              apAltitudeFt: _lastSnapshot!.apAltitudeFt,
              apHeadingDeg: _lastSnapshot!.apHeadingDeg,
              apSpeedKt: _lastSnapshot!.apSpeedKt,
              apVerticalSpeedFpm: _lastSnapshot!.apVerticalSpeedFpm,
              aircraftName: name,
              timestamp: _lastSnapshot!.timestamp,
            );

  @override
  Future<void> disconnect() async {
    _discoveryTimer?.cancel();
    _discoveryTimer = null;
    _identityTimer?.cancel();
    _identityTimer = null;
    await _sub?.cancel();
    _sub = null;
    await _transport?.dispose();
    _transport = null;
    _ids = const {};
    _values.clear();
    _aircraftName = null;
    _lastSnapshot = null;
    _state = SimConnectionState.disconnected;
  }
}
