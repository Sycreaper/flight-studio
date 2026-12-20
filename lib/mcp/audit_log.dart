import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

/// Append-only audit trail for every FlightStudio Core tool invocation,
/// stored in a dedicated `mcp-audit.sqlite` next to the navdata database
/// (this process owns the file exclusively; the app reads it for the
/// future tool-audit UI). Failures never break a tool call — auditing is
/// best-effort — but `isAvailable` lets callers REFUSE high-risk tools
/// when the audit trail itself is down (fail-closed for L2+).
class McpAuditLog {
  McpAuditLog._(this._db);

  final Database? _db;

  /// Whether invocations are actually being persisted. When false, the
  /// audit trail is a no-op and L2+ tools must be denied.
  bool get isAvailable => _db != null;

  /// Opens (or creates) the audit database at [path]. Returns a no-op
  /// instance when [path] is empty or the file cannot be opened.
  static McpAuditLog open(String path) {
    if (path.isEmpty) return McpAuditLog._(null);
    try {
      final db = sqlite3.open(path);
      db.execute('''
        CREATE TABLE IF NOT EXISTS tool_invocations (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ts TEXT NOT NULL,
          tool TEXT NOT NULL,
          level INTEGER NOT NULL,
          args_json TEXT NOT NULL,
          ok INTEGER NOT NULL,
          result_summary TEXT,
          duration_ms INTEGER NOT NULL DEFAULT 0
        )
      ''');
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_tool_invocations_ts '
        'ON tool_invocations (ts)',
      );
      return McpAuditLog._(db);
    } on Object {
      // Unloadable native sqlite3 (missing/corrupt DLL) surfaces as
      // ArgumentError from dart:ffi — an Error that `on Exception` would
      // let crash the whole server. Degrade to the no-op instance instead:
      // isAvailable=false makes invoke() refuse L2+ tools (fail-closed)
      // while the read-only set keeps working.
      return McpAuditLog._(null);
    }
  }

  /// Audit file path derived from the navdata DB path (same directory).
  static String derivePath(String navdataDbPath) {
    if (navdataDbPath.isEmpty) return '';
    final file = File(navdataDbPath);
    return '${file.parent.path}${Platform.pathSeparator}mcp-audit.sqlite';
  }

  /// Records one invocation. [resultSummary] should stay short (≤ 500
  /// chars) — it is a preview for the audit UI, not the full payload.
  void record({
    required String tool,
    required int level,
    required Map<String, dynamic> args,
    required bool ok,
    String? resultSummary,
    required Duration duration,
  }) {
    final db = _db;
    if (db == null) return;
    try {
      db.execute(
        'INSERT INTO tool_invocations '
        '(ts, tool, level, args_json, ok, result_summary, duration_ms) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        [
          DateTime.now().toUtc().toIso8601String(),
          tool,
          level,
          jsonEncode(args),
          ok ? 1 : 0,
          resultSummary == null || resultSummary.isEmpty
              ? null
              : (resultSummary.length > 500
                    ? resultSummary.substring(0, 500)
                    : resultSummary),
          duration.inMilliseconds,
        ],
      );
    } on Exception {
      // Best-effort — auditing must never fail a tool call.
    }
  }

  /// The `ok` value of a row written BEFORE its tool ran: the attempt was
  /// recorded and then the process died (or the DB went read-only) before
  /// the outcome could land. Rows stuck at this sentinel are EVIDENCE of
  /// an interrupted control attempt — never readable as success, never
  /// silently rewritten (audit P0-06).
  static const int pendingOk = -1;

  /// Records the INTENT of a control-tool invocation BEFORE it runs and
  /// returns the row id — the capture of the attempt must survive a crash
  /// between act and outcome. Returns null when the row cannot be
  /// written (locked/read-only/full-disk DB): fail-closed callers must
  /// then REFUSE the tool — an unrecorded control act must never run.
  int? begin({
    required String tool,
    required int level,
    required Map<String, dynamic> args,
  }) {
    final db = _db;
    if (db == null) return null;
    try {
      db.execute(
        'INSERT INTO tool_invocations '
        '(ts, tool, level, args_json, ok, result_summary, duration_ms) '
        'VALUES (?, ?, ?, ?, ?, NULL, 0)',
        [
          DateTime.now().toUtc().toIso8601String(),
          tool,
          level,
          jsonEncode(args),
          pendingOk,
        ],
      );
      return db.lastInsertRowId;
    } on Object {
      // DB locked/read-only/full — the caller fails closed on null.
      return null;
    }
  }

  /// Completes a [begin] row with the actual outcome. A completion that
  /// cannot be written leaves the row at [pendingOk] — the attempt stays
  /// visible as evidence; the tool's own result already told the caller
  /// what happened.
  void complete(
    int rowId, {
    required bool ok,
    required String? resultSummary,
    required Duration duration,
  }) {
    final db = _db;
    if (db == null) return;
    try {
      db.execute(
        'UPDATE tool_invocations '
        'SET ok = ?, result_summary = ?, duration_ms = ? WHERE id = ?',
        [
          ok ? 1 : 0,
          resultSummary == null || resultSummary.isEmpty
              ? null
              : (resultSummary.length > 500
                    ? resultSummary.substring(0, 500)
                    : resultSummary),
          duration.inMilliseconds,
          rowId,
        ],
      );
    } on Object {
      // Row stays pending — the evidence of the attempt survives.
    }
  }

  /// Rows still at [pendingOk] — attempts whose outcome never landed
  /// (crash between act and record, or a DB that turned read-only).
  /// Surfaced for diagnostics; never rewritten.
  int get interruptedRows {
    final db = _db;
    if (db == null) return 0;
    try {
      final rows = db.select(
        'SELECT COUNT(*) AS n FROM tool_invocations WHERE ok = ?',
        [pendingOk],
      );
      return rows.first['n'] as int? ?? 0;
    } on Object {
      return 0;
    }
  }

  /// Test/read helper: the recorded rows, oldest first.
  List<Map<String, Object?>> readAll() {
    final db = _db;
    if (db == null) return const [];
    return db
        .select('SELECT * FROM tool_invocations ORDER BY id')
        .map((r) => {
              for (final e in r.entries) e.key: e.value,
            })
        .toList();
  }

  void dispose() => _db?.close();
}
