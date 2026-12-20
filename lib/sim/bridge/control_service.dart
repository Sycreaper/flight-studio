import 'dart:async';

import '../../core/logging/app_log.dart';
import '../xplane/xplane_web_client.dart';
import 'catalog/catalog_entry.dart';
import 'catalog/catalog_service.dart';

/// Machine-readable outcome of one Bridge control operation — never
/// prose-parsed. `verified` and `acceptedUnverified` are the only
/// success shapes; everything else is a failure the caller (MCP layer,
/// audit log) must not count as done.
enum ControlOutcome {
  /// Write + stable read-back match the target.
  verified,

  /// The sim accepted the act, but no read-back exists to confirm it
  /// (commands have none; a dataref whose value cannot be read back).
  acceptedUnverified,

  /// The read-back settles at a different value — the aircraft manages
  /// this dataref itself. NOT a success; report the observed value.
  valueMismatch,

  /// Refused before or by the sim (documented read-only, type check,
  /// write/command rejected). Not blindly retryable.
  rejected,

  /// The current simulator cannot do this at all (e.g. command
  /// activation on a v1 API). Not retryable.
  unsupported,

  /// The name does not resolve in the current flight/session.
  notAvailable;

  /// Stable wire name for the IPC/audit JSON.
  String get wireName {
    switch (this) {
      case ControlOutcome.verified:
        return 'verified';
      case ControlOutcome.acceptedUnverified:
        return 'accepted_unverified';
      case ControlOutcome.valueMismatch:
        return 'value_mismatch';
      case ControlOutcome.rejected:
        return 'rejected';
      case ControlOutcome.unsupported:
        return 'unsupported';
      case ControlOutcome.notAvailable:
        return 'not_available';
    }
  }

  bool get isSuccess =>
      this == ControlOutcome.verified || this == ControlOutcome.acceptedUnverified;
}

/// Result of one Bridge control operation.
sealed class ControlResult {
  const ControlResult(this.outcome, this.message);

  final ControlOutcome outcome;

  /// Human-facing detail (confirmation text or failure reason).
  final String message;

  bool get isSuccess => outcome.isSuccess;
}

class ControlOk extends ControlResult {
  const ControlOk(super.outcome, super.message);
}

class ControlFailure extends ControlResult {
  const ControlFailure(super.outcome, super.message, {this.code});

  /// Machine-readable error code (DATAREF_READ_ONLY, TYPE_MISMATCH, …).
  final String? code;

  /// Alias of [ControlResult.message], kept for existing call
  /// sites/tests.
  String get reason => message;
}

/// Bridge Control Service — the app's ONLY path for dataref writes and
/// command activation (reads flow through the TelemetryStore).
///
/// Policy v2 (user decision, 2026-11): the Bridge does NOT judge content.
/// There is no allowlist — the boundary is the gateway's L0–L3 ladder:
/// WRITE/COMMAND tools are denied outright at L0/L1 and surface the
/// manual approval card at L2/L3 (the user approves each exact write).
/// The Bridge's remaining duties are mechanical: validate against the
/// catalog's DECLARED metadata, apply the write, and confirm the result
/// against the sim rather than assume it.
///
/// Read-back is a bounded STABILITY WINDOW, not a single immediate
/// read: the value must hold across consecutive samples (delayed
/// effects land, slow reverts get caught). Only a stable match counts
/// as [ControlOutcome.verified] — an accepted-but-unconfirmable write
/// is reported as [ControlOutcome.acceptedUnverified], never as success.
class ControlService {
  ControlService({Future<void> Function(Duration delay)? sleeper})
      : _sleeper = sleeper ?? Future<void>.delayed;

  /// Injectable wait so tests exercise the stability window without
  /// real clock time.
  final Future<void> Function(Duration delay) _sleeper;

  /// Read-back samples per write (t0 + 2 spaced samples max) and the
  /// spacing. Verified requires 2 consecutive matching samples; the
  /// window catches both delayed effects (first read lags, then holds)
  /// and slow reverts (first read matches, then drifts away).
  static const int _samples = 3;
  static const Duration _sampleSpacing = Duration(milliseconds: 120);

  /// Writes one dataref and reads the value back through the stability
  /// window. No content gate — the gateway already ran the ladder — but
  /// the catalog's DECLARED type still validates (L3 full trust is not
  /// "no validation"): int datarefs reject non-integral values, and a
  /// documented non-writable dataref is refused up front (the sim
  /// would 403 anyway, this fails faster with a clearer reason).
  Future<ControlResult> writeDataref(
    XPlaneTransport transport,
    String datarefName,
    num value,
  ) async {
    // Non-finite numbers (JSON 1e999 decodes to infinity) must never
    // reach the transport — and num.toInt() on NaN/±Infinity would
    // throw an uncaught Error on the int gate below (audit P0-08).
    if (!value.isFinite) {
      return ControlFailure(
        ControlOutcome.rejected,
        'write value must be a finite number (got $value)',
        code: 'VALUE_NOT_FINITE',
      );
    }
    final meta = CatalogService.instance.describe(
      datarefName,
      kind: CatalogKind.dataref,
    );
    if (meta != null) {
      if (meta.writable == false) {
        return ControlFailure(
          ControlOutcome.rejected,
          '"$datarefName" is documented read-only in the official catalog',
          code: 'DATAREF_READ_ONLY',
        );
      }
      if (meta.dataType == 'int' && value != value.toInt()) {
        return ControlFailure(
          ControlOutcome.rejected,
          '"$datarefName" is an int dataref — $value is not integral',
          code: 'TYPE_MISMATCH',
        );
      }
    }
    final ids = await transport.resolve({datarefName});
    final id = ids[datarefName];
    if (id == null) {
      return ControlFailure(
        ControlOutcome.notAvailable,
        'dataref "$datarefName" is not available in the current flight',
        code: 'DATAREF_NOT_FOUND',
      );
    }
    try {
      await transport.writeValue(id, value);
    } on Exception catch (e) {
      return ControlFailure(
        ControlOutcome.rejected,
        'write rejected by the simulator: ${e.message}',
        code: 'WRITE_REJECTED',
      );
    }
    // Stability window: the value must HOLD, not merely land once.
    // Floating-point datarefs compare with a small tolerance, never
    // exact equality.
    var consecutive = 0;
    num? last;
    for (var i = 0; i < _samples; i++) {
      if (i > 0) await _sleeper(_sampleSpacing);
      final back = await transport.readValue(id);
      if (back == null) break; // unreadable — stop sampling
      last = back;
      consecutive = _numericEquals(back, value) ? consecutive + 1 : 0;
      if (consecutive >= 2) break; // stable — stop early
    }
    if (last == null) {
      // Accepted but unverifiable — report it as such, never as success.
      AppLog.w('bridge-control',
          'write accepted, read-back unavailable: $datarefName');
      return const ControlOk(
        ControlOutcome.acceptedUnverified,
        'write accepted (unverified — the value could not be read back)',
      );
    }
    if (consecutive >= 2) {
      AppLog.i('bridge-control', 'write ok: $datarefName = $value');
      return ControlOk(
        ControlOutcome.verified,
        '$datarefName set to $value (verified)',
      );
    }
    AppLog.w('bridge-control',
        'write mismatch: $datarefName target $value settled at $last');
    return ControlFailure(
      ControlOutcome.valueMismatch,
      'write was accepted but the value settled at $last — '
      'the aircraft may manage this dataref itself',
      code: 'VALUE_MISMATCH',
    );
  }

  /// Tolerance compare for float datarefs (relative epsilon 1e-6).
  /// Per-instrument tolerances/quantization arrive with the Action
  /// Engine profiles; this is the generic numeric gate.
  static bool _numericEquals(num a, num b) {
    if (a == b) return true;
    final aa = a.toDouble();
    final bb = b.toDouble();
    return (aa - bb).abs() <=
        1e-6 * (aa.abs() > bb.abs() ? aa.abs() : bb.abs());
  }

  /// Activates one command by name (press-and-release by default).
  /// Commands have NO read-back on the Web API — the outcome is
  /// [ControlOutcome.acceptedUnverified] by design; callers that care
  /// about the resulting mode read the state datarefs separately.
  Future<ControlResult> activateCommand(
    XPlaneTransport transport,
    String commandName, {
    double durationSeconds = 0,
  }) async {
    if (!transport.supportsCommands) {
      return const ControlFailure(
        ControlOutcome.unsupported,
        'command activation needs X-Plane 12.1.4+ (v2 API); the current '
        'simulator only supports v1 telemetry',
        code: 'API_VERSION_UNSUPPORTED',
      );
    }
    final ids = await transport.resolveCommands({commandName});
    final id = ids[commandName];
    if (id == null) {
      return ControlFailure(
        ControlOutcome.notAvailable,
        'command "$commandName" is not available in the current flight',
        code: 'COMMAND_NOT_FOUND',
      );
    }
    try {
      await transport.activateCommand(id, durationSeconds: durationSeconds);
    } on Exception catch (e) {
      return ControlFailure(
        ControlOutcome.rejected,
        'command failed: ${e.message}',
        code: 'COMMAND_REJECTED',
      );
    }
    AppLog.i('bridge-control', 'command ok: $commandName');
    return const ControlOk(
      ControlOutcome.acceptedUnverified,
      'command activated (accepted — commands have no read-back; read '
      'the state datarefs to confirm a mode change)',
    );
  }
}

extension on Exception {
  String get message => toString().replaceFirst(RegExp('^Exception: '), '');
}
