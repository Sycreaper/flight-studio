import 'dart:io';

import 'package:path/path.dart' as p;

import '../../core/logging/app_log.dart';

/// Persists Letta install/uninstall output to
/// `<app-support>/logs/letta-install.log` — the same directory as the app
/// and gateway logs.
///
/// The streamed output lines are ephemeral (they live in the settings UI
/// until the user navigates away); when an install fails on a machine we
/// cannot reach, this file is the evidence: every attempt appends a
/// timestamped header, the full streamed output, the npm exit code and the
/// final outcome. Logging must NEVER break the operation it observes —
/// every write is wrapped and failures are swallowed.
class InstallLog {
  InstallLog(this._operation);

  final String _operation;
  IOSink? _sink;

  /// Starts one attempt. Appends; never truncates history.
  Future<void> begin() async {
    try {
      final dirPath = AppLog.dirPath;
      if (dirPath == null) return; // app log not initialised — skip
      final file = File(p.join(dirPath, 'letta-install.log'));
      final sink = file.openWrite(mode: FileMode.append);
      sink.writeln('');
      sink.writeln('=== $_operation — ${DateTime.now().toIso8601String()} ===');
      _sink = sink;
    } on Object {
      _sink = null;
    }
  }

  /// One context/fact line (versions, paths, npm args).
  void line(String text) {
    final sink = _sink;
    if (sink == null) return;
    try {
      sink.writeln(text);
    } on Object {
      // Logging must never break the install.
    }
  }

  /// Closes the attempt with its outcome.
  Future<void> end(String outcome) async {
    final sink = _sink;
    _sink = null;
    if (sink == null) return;
    try {
      sink.writeln('=== $outcome ===');
      await sink.flush();
      await sink.close();
    } on Object {
      // Best effort.
    }
  }

  /// A callback that persists each line and forwards it to [forward] (the
  /// settings UI stream). Null-safe: null when the file sink is absent.
  void Function(String) tee([void Function(String)? forward]) {
    return (String line) {
      this.line(line);
      forward?.call(line);
    };
  }
}
