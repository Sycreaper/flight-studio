import 'package:flutter/foundation.dart';

import '../simulator_connector.dart';

/// The single authoritative telemetry cache for the whole app — the Bridge
/// module's TelemetryStore. The connector pushes raw dataref batches here;
/// the UI (map marker, aircraft panel, status chip) and the MCP IPC server
/// both read from this ONE place, so there is exactly one conversion and
/// one staleness policy instead of per-consumer REST reads.
///
/// Holds BOTH representations:
/// - [latest] — the converted [SimTelemetry] snapshot (units already
///   aviation-canonical: ft/kt/fpm);
/// - [rawValues] — the raw dataref name→num map for the last batch, what
///   the IPC `/state` endpoint and the upcoming sim_read tool serve when
///   a caller wants fields the snapshot doesn't carry.
class TelemetryStore extends ChangeNotifier {
  /// Latest converted snapshot; null while disconnected or before the
  /// first position fix.
  SimTelemetry? _latest;

  /// Raw dataref values (name → last value) from the live stream.
  final Map<String, num> _raw = {};

  /// The link state mirrored from the connection manager (the store does
  /// not own the connection; it only caches what it was fed).
  SimConnectionState state = SimConnectionState.disconnected;

  /// X-Plane version reported by the probe (informational).
  String? xplaneVersion;

  /// Latest converted telemetry snapshot (null while disconnected).
  SimTelemetry? get latest => _latest;

  /// The current aircraft's display name (from the connector's identity
  /// read; null before the first flight loads).
  String? get aircraftName => _latest?.aircraftName;

  /// Raw dataref name→value map of the accumulated stream.
  Map<String, num> get rawValues => Map.unmodifiable(_raw);

  /// Whether the store holds a position fix yet.
  bool get hasFix => _latest != null;

  /// Feeds one converted snapshot + its raw batch (connector callback).
  /// Both arrive together: same source batch, one conversion.
  void publish(SimTelemetry snapshot, Map<String, num> rawBatch) {
    _latest = snapshot;
    _raw
      ..clear()
      ..addAll(rawBatch);
    notifyListeners();
  }

  /// Marks the link state without touching cached values (connecting,
  /// error transitions).
  void markState(SimConnectionState value) {
    state = value;
    notifyListeners();
  }

  /// Drops everything — sim exited or the user disconnected. Stale values
  /// must never outlive the link that produced them.
  void clear() {
    _latest = null;
    _raw.clear();
    notifyListeners();
  }
}
