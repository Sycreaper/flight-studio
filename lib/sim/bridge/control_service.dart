import 'dart:async';

import '../../core/logging/app_log.dart';
import '../xplane/xplane_web_client.dart';

/// Result of one Bridge control operation.
sealed class ControlResult {
  const ControlResult();
}

class ControlOk extends ControlResult {
  const ControlOk(this.message);
  final String message;
}

class ControlFailure extends ControlResult {
  const ControlFailure(this.reason);
  final String reason;
}

/// Bridge Control Service — the app's ONLY path for dataref writes and
/// command activation (reads flow through the TelemetryStore).
///
/// Policy v2 (user decision, 2026-11): the Bridge does NOT judge content.
/// There is no allowlist — the boundary is the gateway's L0–L3 ladder:
/// WRITE/COMMAND tools are denied outright at L0/L1 and surface the
/// manual approval card at L2/L3 (the user approves each exact write).
/// The Bridge's remaining duties are mechanical: resolve names, apply the
/// write, and READ THE VALUE BACK so an accepted write is confirmed
/// against the sim rather than assumed.
class ControlService {
  ControlService();

  /// Writes one dataref and reads the value back. No content gate — the
  /// gateway already ran the ladder; the user already saw the card.
  Future<ControlResult> writeDataref(
    XPlaneTransport transport,
    String datarefName,
    num value,
  ) async {
    final ids = await transport.resolve({datarefName});
    final id = ids[datarefName];
    if (id == null) {
      return ControlFailure(
        'dataref "$datarefName" is not available in the current flight',
      );
    }
    try {
      await transport.writeValue(id, value);
    } on Exception catch (e) {
      return ControlFailure('write rejected by the simulator: ${e.message}');
    }
    // Read-back verification: catches read-only datarefs and
    // aircraft-managed values that silently revert.
    final back = await transport.readValue(id);
    if (back != null && back != value) {
      return ControlFailure(
        'write was accepted but the value read back as $back — '
        'the aircraft may manage this dataref itself',
      );
    }
    AppLog.i('bridge-control', 'write ok: $datarefName = $value');
    return ControlOk('$datarefName set to $value');
  }

  /// Activates one command by name (press-and-release by default).
  Future<ControlResult> activateCommand(
    XPlaneTransport transport,
    String commandName, {
    double durationSeconds = 0,
  }) async {
    if (!transport.supportsCommands) {
      return const ControlFailure(
        'command activation needs X-Plane 12.1.4+ (v2 API); the current '
        'simulator only supports v1 telemetry',
      );
    }
    final ids = await transport.resolveCommands({commandName});
    final id = ids[commandName];
    if (id == null) {
      return ControlFailure(
        'command "$commandName" is not available in the current flight',
      );
    }
    try {
      await transport.activateCommand(id, durationSeconds: durationSeconds);
    } on Exception catch (e) {
      return ControlFailure('command failed: ${e.message}');
    }
    AppLog.i('bridge-control', 'command ok: $commandName');
    return ControlOk('command "$commandName" activated');
  }
}

extension on Exception {
  String get message => toString().replaceFirst(RegExp('^Exception: '), '');
}
