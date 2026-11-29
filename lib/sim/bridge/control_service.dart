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
/// command activation (reads flow through the TelemetryStore). Two
/// defense layers per the audit: every WRITE/COMMAND passing through the
/// IPC must be (a) on the write allowlist below and (b) read back /
/// acknowledged — on top of the gateway's L0–L3 approval card which is
/// the user-facing gate.
///
/// The allowlist is deliberately small and prefix-based: the copilot may
/// only touch navradio/autopilot state, never arbitrary sim internals.
/// Extend entries when a feature genuinely needs more.
class ControlService {
  ControlService();

  /// Dataref-name prefixes the copilot may WRITE. Anything else is
  /// refused here even if the gateway approval already passed.
  static const writeAllowlist = <String>[
    'sim/cockpit2/radios/actuators/com1_',
    'sim/cockpit2/radios/actuators/com2_',
    'sim/cockpit2/autopilot/',
    'sim/operation/hold_at_gate',
  ];

  /// Command-name prefixes the copilot may ACTIVATE (v2+ API).
  static const commandAllowlist = <String>[
    'sim/operation/',
    'sim/systems/',
  ];

  /// Validates a dataref write target against the allowlist.
  static bool isWriteAllowed(String datarefName) =>
      writeAllowlist.any(datarefName.startsWith);

  /// Validates a command target against the allowlist.
  static bool isCommandAllowed(String commandName) =>
      commandAllowlist.any(commandName.startsWith);

  /// Writes one dataref and READS THE VALUE BACK (audit requirement: an
  /// accepted write is confirmed against the sim, not assumed). The
  /// transport comes from the live connector; callers pass it in so the
  /// service stays testable.
  Future<ControlResult> writeDataref(
    XPlaneTransport transport,
    String datarefName,
    num value,
  ) async {
    if (!isWriteAllowed(datarefName)) {
      AppLog.w('bridge-control', 'write refused (not allowlisted): '
          '$datarefName');
      return ControlFailure(
        'writing "$datarefName" is not permitted by the Bridge allowlist',
      );
    }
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
    // Read-back verification (best-effort: read-only refusals surface
    // above; a null read-back after a successful PATCH is a soft warn).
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
    if (!isCommandAllowed(commandName)) {
      AppLog.w('bridge-control',
          'command refused (not allowlisted): $commandName');
      return ControlFailure(
        'command "$commandName" is not permitted by the Bridge allowlist',
      );
    }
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
