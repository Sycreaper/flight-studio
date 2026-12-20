import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:sqlite3/sqlite3.dart';

import '../data/navdata/airport_details.dart';
import '../data/weather/weather_service.dart';
import 'audit_log.dart';
import 'mcp_tool_result.dart';

/// FlightStudio safety ladder — how much of the app an AI tool may touch.
///
/// The ladder has exactly four rungs (there are deliberately no L4/L5
/// "auto-execute" rungs — every write requires explicit user approval):
/// - L0 — every tool call waits for the manual approval card (the most
///   conservative interactive level; nothing runs unattended)
/// - L1 — public read-only aeronautical data (airports, runways,
///   frequencies, weather, charts) auto-runs, everything else waits
/// - L2 — app-state reads (flight plans, settings overview, telemetry)
/// - L3 — writes behind explicit user confirmation
///
/// This mirrors the gateway's authoritative ladder in
/// agent_gateway/src/safety_policy_guard.ts (policy v5).
class SafetyLevel {
  static const int nothing = 0;
  static const int publicData = 1;
  static const int appStateRead = 2;
  static const int confirmedWrite = 3;

  /// Upper bound of the ladder; levels above this are invalid.
  static const int max = confirmedWrite;

  /// Human-readable label for a level ([0, max]).
  static String label(int level) => switch (level) {
        0 => 'L0 (manual approval for every call)',
        1 => 'L1 (public aeronautical data)',
        2 => 'L2 (app-state reads)',
        3 => 'L3 (confirmed writes)',
        _ => 'invalid level $level',
      };

  /// Whether [level] is a valid ladder rung.
  static bool isValid(int level) => level >= nothing && level <= max;
}

/// One FlightStudio Core tool exposed over MCP.
class CoreTool {
  const CoreTool({
    required this.name,
    required this.description,
    required this.schema,
    required this.level,
    required this.execute,
  });

  final String name;
  final String description;

  /// JSON Schema (object) describing the tool's arguments.
  final Map<String, dynamic> schema;

  /// Safety ladder level ([SafetyLevel]); the gateway refuses calls above
  /// the user's granted level.
  final int level;

  final Future<McpToolResult> Function(Map<String, dynamic> args) execute;
}

/// Owns the read-only navdata connection and builds the FlightStudio Core
/// tool registry: everything the flight-assistant agent may call to inspect
/// FlightStudio's aeronautical data. L1 only in this first milestone.
class CoreToolServer {
  CoreToolServer({required this.navdataDbPath, McpAuditLog? auditLog})
      : _audit = auditLog ?? McpAuditLog.open(
          McpAuditLog.derivePath(navdataDbPath),
        );

  /// Path of the app's navdata SQLite database (read-only here).
  final String navdataDbPath;
  final McpAuditLog _audit;

  Database? _db;

  Database? _open() {
    if (navdataDbPath.isEmpty) return null;
    if (!File(navdataDbPath).existsSync()) return null;
    _db ??= sqlite3.open(navdataDbPath, mode: OpenMode.readOnly);
    return _db;
  }

  /// The FlightStudio Core tool registry.
  /// Guidance suffix shared by the sim tools: program-first discovery,
  /// but WITHOUT the forced search→describe chain — a known-accurate
  /// name goes straight to the call (the audit's C01: every extra round
  /// is another LLM turn). The catalog files are NEVER surfaced to the
  /// AI — sim_search does the retrieval deterministically.
  static String get _catalogGuidance =>
      ' Call sim_read/sim_write directly when the exact name is known. '
      'Use sim_search only to DISCOVER unknown names (English or '
      'Chinese keywords, purpose="control" when hunting a control '
      'target); sim_describe only when a result lacks the metadata you '
      'need. Never guess names; radio datarefs ending _hz_833 hold kHz '
      'channel numbers (121625 = 121.625 MHz).';

  List<CoreTool> get tools => [
        CoreTool(
          name: 'get_airport_data',
          description: 'Full airport dossier for one ICAO (the inspector '
              'view): identity, coordinates, elevation, magnetic variation, '
              'all runway strips (paired ends, dimensions, surface), all ATC '
              'frequencies and the live METAR + TAF. Use for any airport '
              'question (机场/跑道/频率/天气).',
          schema: const {
            'type': 'object',
            'properties': {
              'icao': {
                'type': 'string',
                'description': 'ICAO identifier, e.g. ZBAA',
              },
            },
            'required': ['icao'],
          },
          level: SafetyLevel.publicData,
          execute: _getAirportData,
        ),
        CoreTool(
          name: 'charts_read',
          description: 'List available airport charts (ground/taxi/departure/'
              'arrival/approach) for one ICAO via ChartFox. Use when the '
              'pilot asks for 航图/charts.',
          schema: const {
            'type': 'object',
            'properties': {
              'icao': {'type': 'string', 'description': 'ICAO identifier'},
            },
            'required': ['icao'],
          },
          level: SafetyLevel.publicData,
          execute: _chartsRead,
        ),
        CoreTool(
          name: 'weather_read',
          description: 'Fetch the current METAR and TAF raw reports for one '
              'ICAO. Use for 天气/weather questions about a specific airport.',
          schema: const {
            'type': 'object',
            'properties': {
              'icao': {'type': 'string', 'description': 'ICAO identifier'},
            },
            'required': ['icao'],
          },
          level: SafetyLevel.publicData,
          execute: _weatherRead,
        ),
        CoreTool(
          name: 'get_sim_state',
          description: 'Live aircraft state from X-Plane\'s local Web API: '
              'position, altitude (MSL/AGL), speeds (IAS/TAS/GS/VS), '
              'headings, attitude and the autopilot windows. Use for any '
              'question about where the aircraft is or how it is flying '
              '(飞机状态/高度/速度/航向/自动驾驶). Returns a hint when no '
              'simulator is reachable.',
          schema: const {
            'type': 'object',
            'properties': <String, dynamic>{},
          },
          level: SafetyLevel.publicData,
          execute: _getSimState,
        ),
        CoreTool(
          name: 'sim_read',
          description: 'Read one or more X-Plane datarefs by name (up to 32 '
              'per call), e.g. sim/flightmodel/position/psi. Values come '
              'from the app\'s live telemetry Bridge; names not in the '
              'live manifest are resolved and read on demand. Use for '
              'anything beyond get_sim_state\'s fixed summary '
              '(读取数据/参数).$_catalogGuidance',
          schema: const {
            'type': 'object',
            'properties': {
              'datarefs': {
                'type': 'array',
                'items': {'type': 'string'},
                'description': 'Fully qualified dataref names',
              },
            },
            'required': ['datarefs'],
          },
          level: SafetyLevel.publicData,
          execute: _simRead,
        ),
        CoreTool(
          name: 'sim_write',
          description: 'Write one numeric X-Plane dataref. Writes are '
              'validated against the official catalog first: documented '
              'read-only datarefs are refused without touching the sim, '
              'and int datarefs reject fractional values (writability of '
              'an unknown name is still the user\'s approval to give). '
              'The value is read back through a stability window — '
              '"verified" means it held; "accepted (unverified)" and '
              '"settled at X" mean the aircraft may manage the value '
              'itself. Radio frequencies are kHz channel numbers '
              '(e.g. com1_frequency_hz_833 = 121625 for 121.625 MHz). '
              'Needs the AI level at L2 or L3. '
              '(写入数据/设置频率/自动驾驶).$_catalogGuidance',
          schema: const {
            'type': 'object',
            'properties': {
              'dataref': {
                'type': 'string',
                'description': 'Fully qualified dataref name',
              },
              'value': {'type': 'number'},
            },
            'required': ['dataref', 'value'],
          },
          level: SafetyLevel.confirmedWrite,
          execute: _simWrite,
        ),
        CoreTool(
          name: 'sim_search',
          description: 'Search X-Plane datarefs and commands by keyword '
              '(English or Chinese) — THE way to find the exact name, unit, '
              'type and writability before using sim_read/sim_write/'
              'send_sim_command. Returns a short ranked list. With '
              'purpose="control", documented read-only datarefs are listed '
              'separately as feedback candidates instead of write targets. '
              'NEVER guess names and never read raw catalog files '
              '(搜索数据/查指令/变量名).',
          schema: const {
            'type': 'object',
            'properties': {
              'query': {
                'type': 'string',
                'description': 'Keywords, e.g. "autopilot selected '
                    'altitude" or "自动挡预选高度"',
              },
              'kind': {
                'type': 'string',
                'enum': ['dataref', 'command'],
                'description': 'Filter to datarefs or commands',
              },
              'available_only': {
                'type': 'boolean',
                'description': 'Only entries the current flight actually '
                    'registered',
              },
              'purpose': {
                'type': 'string',
                'enum': ['control', 'observe', 'any'],
                'description': '"control" ranks writable targets and moves '
                    'known read-only matches to feedback_candidates; '
                    'default "any" keeps the plain search',
              },
              'limit': {'type': 'number', 'description': 'Max results (1-20)'},
            },
            'required': ['query'],
          },
          level: SafetyLevel.publicData,
          execute: _simSearch,
        ),
        CoreTool(
          name: 'sim_describe',
          description: 'Full metadata for ONE exact dataref/command name: '
              'type, RAW unit (with encoding rules — e.g. _833 radio '
              'datarefs are kHz channel numbers), writability, runtime '
              'presence. Use after sim_search (查询详情/单位).',
          schema: const {
            'type': 'object',
            'properties': {
              'name': {'type': 'string'},
              'kind': {
                'type': 'string',
                'enum': ['dataref', 'command'],
              },
            },
            'required': ['name'],
          },
          level: SafetyLevel.publicData,
          execute: _simDescribe,
        ),
        CoreTool(
          name: 'send_sim_command',
          description: 'Trigger an X-Plane command (a momentary action: '
              'pause, toggle ATC menu, gear-anim commands…) by exact name '
              'from sim_search. Optional press duration. L2 asks the user '
              'for approval; L3 runs directly (发送指令).',
          schema: const {
            'type': 'object',
            'properties': {
              'command': {
                'type': 'string',
                'description': 'Exact command name, e.g. '
                    'sim/operation/pause',
              },
              'duration': {
                'type': 'number',
                'description': 'Press duration in seconds (0 = tap)',
              },
            },
            'required': ['command'],
          },
          level: SafetyLevel.confirmedWrite,
          execute: _sendSimCommand,
        ),
      ];

  /// Finds a registered tool by name (or by an MCP-qualified suffix like
  /// `mcp__flightstudio-core__get_airport_data`).
  CoreTool? toolByName(String raw) {
    final name = raw.trim().toLowerCase();
    for (final t in tools) {
      if (name == t.name || name.endsWith('__${t.name}')) return t;
    }
    return null;
  }

  /// Wraps an execution with the audit trail. Fails closed for tools at
  /// L2 or above when the audit trail itself is unavailable — an
  /// unaudited write (or app-state read) must never silently run.
  ///
  /// For those control tools the attempt is recorded BEFORE execution
  /// ([McpAuditLog.begin]): a locked/read-only/full-disk DB refuses the
  /// tool up front, and a crash between act and outcome leaves the row
  /// as pending evidence (ok = -1), never as a silent success.
  /// Failures come back as `McpToolResult.error` (machine-distinguishable)
  /// instead of throwing through the stdio layer.
  Future<McpToolResult> invoke(CoreTool tool, Map<String, dynamic> args) async {
    final isControl = tool.level >= SafetyLevel.appStateRead;
    if (isControl && !_audit.isAvailable) {
      return McpToolResult.error(
        'Tool "${tool.name}" (L${tool.level}) requires the audit '
        'trail, which is unavailable — refusing to run. '
        'Restart the app or check mcp-audit.sqlite.',
      );
    }
    // Pre-execution intent row (audit P0-06): the attempt is captured
    // before the act; a DB that cannot take the row refuses the tool.
    final intentRow = isControl
        ? _audit.begin(tool: tool.name, level: tool.level, args: args)
        : null;
    if (isControl && intentRow == null) {
      return McpToolResult.error(
        'The audit trail could not record this attempt (locked or '
        'read-only database) — refusing to run '
        '"${tool.name}" (fail-closed).',
      );
    }
    final sw = Stopwatch()..start();
    try {
      final result = await tool.execute(args);
      sw.stop();
      if (intentRow != null) {
        _audit.complete(
          intentRow,
          ok: !result.isError,
          resultSummary: result.text,
          duration: sw.elapsed,
        );
      } else {
        _audit.record(
          tool: tool.name,
          level: tool.level,
          args: args,
          ok: !result.isError,
          resultSummary: result.text,
          duration: sw.elapsed,
        );
      }
      return result;
    } on Exception catch (e) {
      sw.stop();
      if (intentRow != null) {
        _audit.complete(
          intentRow,
          ok: false,
          resultSummary: 'error: $e',
          duration: sw.elapsed,
        );
      } else {
        _audit.record(
          tool: tool.name,
          level: tool.level,
          args: args,
          ok: false,
          resultSummary: 'error: $e',
          duration: sw.elapsed,
        );
      }
      return McpToolResult.error('error: $e');
    }
  }

  // ── get_airport_data ──────────────────────────────────────────────────────

  Future<McpToolResult> _getAirportData(Map<String, dynamic> args) async {
    final icao = (args['icao'] as String? ?? '').trim().toUpperCase();
    if (!RegExp(r'^[A-Z0-9]{2,6}$').hasMatch(icao)) {
      return McpToolResult.error('Invalid ICAO: "$icao"');
    }
    final db = _open();
    if (db == null) {
      return McpToolResult.error('Navdata database unavailable '
          '${navdataDbPath.isEmpty ? '(no path configured)' : '($navdataDbPath)'}. '
          'Import navigation data first.');
    }

    final row = _single(
      db,
      'SELECT icao, iata, name, city, country, latitude, longitude, '
      'elevation_ft, magvar_deg, type, source FROM airports WHERE icao = ?',
      [icao],
    );
    if (row == null) {
      return McpToolResult.ok('No airport found for ICAO $icao in the navdata database.');
    }

    final runways = db.select(
      'SELECT ident, heading_deg, length_ft, width_ft, surface, strip_index '
      'FROM runways WHERE airport_icao = ? ORDER BY ident',
      [icao],
    );
    final freqs = db.select(
      'SELECT type, frequency_khz, description FROM frequencies '
      'WHERE airport_icao = ? ORDER BY type, frequency_khz',
      [icao],
    );

    final strips = groupRunwayStrips([
      for (final r in runways)
        RunwayDetails(
          ident: r['ident'] as String,
          headingDeg: r['heading_deg'] as double,
          lengthFt: r['length_ft'] as double,
          widthFt: r['width_ft'] as double?,
          surface: r['surface'] as String?,
          stripIndex: r['strip_index'] as int?,
        ),
    ]);

    final b = StringBuffer();
    String? s(String key) => row[key] == null ? null : '${row[key]}';
    b.writeln('## $icao — ${row['name']}');
    final place = [s('city'), s('country')].whereType<String>().join(', ');
    b.writeln(place.isEmpty ? '' : '$place  ');
    b.writeln('- IATA: ${s('iata') ?? '—'}');
    b.writeln('- Type: ${s('type')}  ·  Data source: ${s('source')}');
    b.writeln('- Position: ${(row['latitude'] as double).toStringAsFixed(5)}, '
        '${(row['longitude'] as double).toStringAsFixed(5)}');
    b.writeln('- Elevation: ${s('elevation_ft') ?? '—'} ft'
        '${row['magvar_deg'] == null ? '' : '  ·  Magvar: ${s('magvar_deg')}°'}');
    b.writeln();
    b.writeln('### Frequencies');
    if (freqs.isEmpty) {
      b.writeln('(none)');
    } else {
      for (final f in freqs) {
        final khz = f['frequency_khz'] as int;
        final mhz = (khz / 1000).toStringAsFixed(2);
        final desc = f['description'] as String?;
        b.writeln('- ${f['type']}: $mhz MHz'
            '${desc == null || desc.isEmpty ? '' : ' · $desc'}');
      }
    }
    b.writeln();
    b.writeln('### Runways (${strips.length} strip(s))');
    if (strips.isEmpty) {
      b.writeln('(none)');
    } else {
      String m(double ft) =>
          (ft * 0.3048).round().toString().replaceAllMapped(
                RegExp(r'(\d)(?=(\d{3})+(?!\d))'),
                (m) => '${m[1]},',
              );
      for (final strip in strips) {
        final idents = strip.map((r) => r.ident).join('/');
        final first = strip.first;
        final dims = first.widthFt != null
            ? '${m(first.lengthFt)} m × $m(first.widthFt!) m'
            : '${m(first.lengthFt)} m';
        final surface =
            first.surface == null || first.surface!.isEmpty
            ? ''
            : ' · ${first.surface}';
        b.writeln('- $idents: $dims$surface');
      }
    }

    // Live weather — best-effort; omit section when unavailable.
    final weather = await WeatherService.instance.fetch(icao);
    if (weather != null) {
      b.writeln();
      b.writeln('### Weather');
      if (weather.metar != null) b.writeln('METAR: ${weather.metar}');
      if (weather.taf != null) b.writeln('TAF: ${weather.taf}');
    }
    return McpToolResult.ok(b.toString().trim());
  }

  Row? _single(
    Database db,
    String sql,
    List<Object?> params,
  ) {
    final rows = db.select(sql, params);
    return rows.isEmpty ? null : rows.first;
  }

  // ── get_sim_state ─────────────────────────────────────────────────────────
  // Served by the app's FlightStudio Bridge over authenticated local IPC
  // (FLIGHTSTUDIO_BRIDGE_PORT/TOKEN env, threaded through the gateway).
  // The Bridge owns the ONE telemetry store — this tool no longer keeps
  // its own Web API client, version negotiation or dataref-id cache.

  static Dio? _bridgeDio;

  static Dio get _bridgeRest => _bridgeDio ??= Dio()
    ..options.connectTimeout = const Duration(seconds: 3)
    ..options.receiveTimeout = const Duration(seconds: 4);

  /// Shared Bridge-IPC plumbing: base URL + token or a user-facing
  /// reason string when the app-side Bridge is not reachable.
  (String?, String, String) _bridgeEndpoint() {
    final port = Platform.environment['FLIGHTSTUDIO_BRIDGE_PORT']?.trim();
    final token = Platform.environment['FLIGHTSTUDIO_BRIDGE_TOKEN']?.trim();
    if (port == null || port.isEmpty || token == null || token.isEmpty) {
      return (
        null,
        'Simulator access is unavailable: the FlightStudio app is not '
        'running (it hosts the telemetry Bridge). Start the Flight Studio '
        'desktop app and connect the simulator there.',
        '',
      );
    }
    return ('http://127.0.0.1:$port', '', token);
  }

  Future<McpToolResult> _simRead(Map<String, dynamic> args) async {
    final (base, missing, token) = _bridgeEndpoint();
    if (base == null) return McpToolResult.error(missing);
    final names = (args['datarefs'] as List?)
            ?.whereType<String>()
            .take(32)
            .toList() ??
        const <String>[];
    if (names.isEmpty) {
      return McpToolResult.error(
          'datarefs: list at least one name.');
    }
    try {
      final res = await _bridgeRest.post<Map<String, dynamic>>(
        '$base/read',
        data: {'datarefs': names},
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      final data = res.data ?? const <String, dynamic>{};
      final values = data['values'] as Map? ?? const {};
      final notFound = data['missing'] as List? ?? const [];
      // Units/writability arrive IN the /read response — the Bridge
      // owns the catalog and merges it in-process (one round-trip
      // total; the old per-name /catalog/describe loop was the N+1
      // the audit flagged).
      final meta = data['meta'] as Map? ?? const {};
      final suggestions = data['suggestions'] as Map? ?? const {};
      final b = StringBuffer('## Dataref values');
      b.writeln();
      for (final name in names) {
        final v = values[name];
        final m = meta[name];
        final unit = m is Map ? m['unit'] : null;
        b.writeln('- $name = '
            '${v ?? '(unavailable in this flight)'}'
            '${unit == null ? '' : ' [$unit]'}');
      }
      if (notFound.isNotEmpty) {
        b.writeln();
        b.writeln('Unknown name(s): ${notFound.join(', ')}.');
        for (final name in notFound.take(3)) {
          final s = suggestions[name];
          if (s is List && s.isNotEmpty) {
            b.writeln('Did you mean `$s.first`?');
          }
        }
        b.writeln('(Use sim_search to find the correct name.)');
      }
      return McpToolResult.ok(b.toString().trim());
    } on DioException catch (e) {
      // A transport failure is a FAILED read — never a success-shaped
      // text the model could read as "value retrieved" (audit P0-05).
      return McpToolResult.error(
          'Bridge read failed: ${e.response?.statusCode ?? e.message}');
    }
  }

  Future<McpToolResult> _simWrite(Map<String, dynamic> args) async {
    final (base, missing, token) = _bridgeEndpoint();
    if (base == null) return McpToolResult.error(missing);
    final dataref = args['dataref'] as String?;
    final value = args['value'];
    if (dataref == null || dataref.isEmpty || value is! num) {
      return McpToolResult.error(
          'dataref (non-empty String) and value (number) are required.');
    }
    try {
      final res = await _bridgeRest.post<Map<String, dynamic>>(
        '$base/write',
        data: {'dataref': dataref, 'value': value},
        options: Options(
          headers: {'Authorization': 'Bearer $token'},
          validateStatus: (status) => status != null && status < 500,
        ),
      );
      final data = res.data ?? const <String, dynamic>{};
      final outcome = data['outcome'] as String? ?? '';
      // Only verified / accepted_unverified are success shapes — a
      // value_mismatch must never read as "done" (audit C05). The machine
      // outcome rides in the text so the model cannot mistake an
      // unconfirmed write for a verified one.
      if (outcome == 'verified' || outcome == 'accepted_unverified') {
        return McpToolResult.ok(
            '${data['ok'] ?? outcome} [outcome: $outcome]');
      }
      return McpToolResult.error(
        '${data['error'] ?? outcome}'
        '${data['code'] == null ? '' : ' [${data['code']}]'}',
      );
    } on DioException catch (e) {
      // The request may or may not have reached the simulator (timeout,
      // 503 not-connected, a bridge crash) — the effect is UNKNOWN, and
      // an unknown effect must never read as success (audit P0-05).
      return McpToolResult.error(
          'Bridge write failed: ${e.response?.statusCode ?? e.message} — '
          'the outcome is unknown; do NOT assume the value landed');
    }
  }

  Future<McpToolResult> _simSearch(Map<String, dynamic> args) async {
    final (base, missing, token) = _bridgeEndpoint();
    if (base == null) return McpToolResult.error(missing);
    final query = (args['query'] ?? '').toString().trim();
    if (query.isEmpty) {
      return McpToolResult.error('query: give keywords to search for.');
    }
    try {
      final res = await _bridgeRest.post<Map<String, dynamic>>(
        '$base/catalog/search',
        data: {
          'query': query,
          if (args['kind'] != null) 'kind': args['kind'],
          if (args['available_only'] == true) 'available_only': true,
          if (args['purpose'] is String &&
              args['purpose'] != 'any') 'purpose': args['purpose'],
          if (args['limit'] is num) 'limit': args['limit'],
        },
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      final results = (res.data?['results'] as List?) ?? const [];
      final feedback = (res.data?['feedback_candidates'] as List?) ?? const [];
      if (results.isEmpty && feedback.isEmpty) {
        return McpToolResult.ok(
            'No catalog match for "$query". Try different keywords or '
            'the feature may use an aircraft-specific dataref '
            '(search with available_only=true while the sim runs).');
      }
      final hasMore = res.data?['has_more'] == true;
      final b = StringBuffer('## Catalog results for "$query"');
      b.writeln();
      for (final r in results.whereType<Map>()) {
        final unit = r['unit'];
        b.writeln('- ${r['kind']} `'
            '${r['name']}`'
            '${unit != null ? ' [$unit]' : ''}'
            '${r['writable'] == true ? ' (writable)' : ''}'
            '${r['writable'] == null ? ' (writability unknown)' : ''}'
            '${r['available'] == true ? ' · live' : ''}'
            '${r['description'] != null ? ' — ${r['description']}' : ''}');
      }
      if (feedback.isNotEmpty) {
        b.writeln();
        b.writeln('## Read-only feedback candidates (NOT write targets)');
        b.writeln();
        for (final r in feedback.whereType<Map>()) {
          b.writeln('- ${r['kind']} `${r['name']}`'
              '${r['available'] == true ? ' · live' : ''}'
              '${r['description'] != null ? ' — ${r['description']}' : ''}');
        }
      }
      if (hasMore) {
        b.writeln();
        b.writeln('(more results exist — refine the query)');
      }
      return McpToolResult.ok(b.toString().trim());
    } on DioException catch (e) {
      return McpToolResult.error(
          'Catalog search failed: ${e.response?.statusCode ?? e.message}');
    }
  }

  Future<McpToolResult> _simDescribe(Map<String, dynamic> args) async {
    final (base, missing, token) = _bridgeEndpoint();
    if (base == null) return McpToolResult.error(missing);
    final name = (args['name'] ?? '').toString().trim();
    if (name.isEmpty) return McpToolResult.error('name is required.');
    try {
      final res = await _bridgeRest.post<Map<String, dynamic>>(
        '$base/catalog/describe',
        data: {
          'name': name,
          if (args['kind'] != null) 'kind': args['kind'],
        },
        options: Options(
          headers: {'Authorization': 'Bearer $token'},
          validateStatus: (status) => status != null && status < 500,
        ),
      );
      final data = res.data ?? const <String, dynamic>{};
      if (res.statusCode == 404) {
        final suggestions = (data['suggestions'] as List?) ?? const [];
        return McpToolResult.error('Unknown name "$name".'
            '${suggestions.isEmpty ? '' : ' Did you mean: '
                '${suggestions.join(', ')}?'}');
      }
      final b = StringBuffer('## ${data['kind']} `'
          '${data['name']}`');
      b.writeln();
      if (data['dataType'] != null) {
        b.writeln('- Type: ${data['dataType']}');
      }
      final unit = data['unit'];
      b.writeln('- Unit: ${unit ?? 'unknown (verify before converting)'}');
      if (unit != null && '$unit'.contains('hz_833')) {
        b.writeln('  NOTE: `_833` datarefs are kHz CHANNEL numbers '
            '(121625 = 121.625 MHz), not Hz.');
      }
      b.writeln('- Writable: ${data['writable'] ?? 'unknown'}');
      b.writeln('- Registered in current flight: '
          '${data['available'] == true ? 'yes' : 'no/unknown'}');
      if (data['description'] != null) {
        b.writeln('- Description: ${data['description']}');
      }
      return McpToolResult.ok(b.toString().trim());
    } on DioException catch (e) {
      return McpToolResult.error(
          'Catalog describe failed: ${e.response?.statusCode ?? e.message}');
    }
  }

  Future<McpToolResult> _sendSimCommand(Map<String, dynamic> args) async {
    final (base, missing, token) = _bridgeEndpoint();
    if (base == null) return McpToolResult.error(missing);
    final command = (args['command'] ?? '').toString().trim();
    if (command.isEmpty) {
      return McpToolResult.error(
          'command is required — find exact names with sim_search '
          '(kind: command).');
    }
    try {
      final res = await _bridgeRest.post<Map<String, dynamic>>(
        '$base/command',
        data: {
          'command': command,
          if (args['duration'] is num) 'duration': args['duration'],
        },
        options: Options(
          headers: {'Authorization': 'Bearer $token'},
          validateStatus: (status) => status != null && status < 500,
        ),
      );
      final data = res.data ?? const <String, dynamic>{};
      final outcome = data['outcome'] as String? ?? '';
      // Mirror the sim_write contract: only a confirmed activation is a
      // success; a refused/unsupported/mismatched command surfaces as a
      // machine-distinguishable error with the outcome + code, never as
      // an ok-shaped text the model could read as "activated" (P0-05 —
      // this used to collapse bridge rejections into ok).
      if (outcome == 'verified' || outcome == 'accepted_unverified') {
        return McpToolResult.ok(
            '${data['ok'] ?? outcome} [outcome: $outcome]');
      }
      final message = '${data['error'] ?? data['ok'] ?? outcome}'.trim();
      return McpToolResult.error(
        '${message.isEmpty ? 'command not activated' : message}'
        '${data['code'] == null ? '' : ' [${data['code']}]'}',
      );
    } on DioException catch (e) {
      // Unknown effect — a timed-out activation may still be running.
      return McpToolResult.error(
          'Command failed: ${e.response?.statusCode ?? e.message} — '
          'the outcome is unknown; do NOT assume it ran');
    }
  }

  Future<McpToolResult> _getSimState(Map<String, dynamic> args) async {
    final port = Platform.environment['FLIGHTSTUDIO_BRIDGE_PORT']?.trim();
    final token = Platform.environment['FLIGHTSTUDIO_BRIDGE_TOKEN']?.trim();
    if (port == null || port.isEmpty || token == null || token.isEmpty) {
      return McpToolResult.error(
          'Simulator state is unavailable: the FlightStudio app is not '
          'running (it hosts the telemetry Bridge). Start the Flight Studio '
          'desktop app and connect the simulator there.');
    }
    try {
      final res = await _bridgeRest.get<Map<String, dynamic>>(
        'http://127.0.0.1:$port/state',
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      final data = res.data;
      if (data == null) {
        return McpToolResult.error('Simulator state unavailable: the '
            'Bridge answered without a body.');
      }
      final linkState = '${data['state'] ?? ''}';
      if (linkState != 'connected') {
        return McpToolResult.ok(
            'Simulator is not connected (state: $linkState). Connect '
            'it in the Flight Studio app (Settings → Simulator).');
      }
      final t = data['telemetry'];
      if (t is! Map) {
        return McpToolResult.ok(
            'Simulator is connected but no flight is loaded yet — '
            'datarefs appear once a flight starts.');
      }
      final raw = data['raw'];
      final b = StringBuffer('## Aircraft state');
      b.writeln();
      final aircraft = data['aircraftName'];
      if (aircraft != null && '$aircraft'.isNotEmpty) {
        b.writeln('- Aircraft: $aircraft');
      }
      b.writeln('- Position: ${t['latitude']}, ${t['longitude']}');
      b.writeln('- Altitude: ${t['altitudeFt'] ?? '—'} ft MSL'
          ' · AGL ${t['altitudeAglFt'] ?? '—'} ft');
      b.writeln('- Speeds: IAS ${t['indicatedAirspeedKt'] ?? '—'} kt'
          ' · TAS ${t['trueAirspeedKt'] ?? '—'} kt'
          ' · GS ${t['groundSpeedKt'] ?? '—'} kt'
          ' · VS ${t['verticalSpeedFpm'] ?? '—'} fpm');
      b.writeln('- Heading: true ${t['headingDeg'] ?? '—'}°'
          ' · magnetic ${t['headingMagDeg'] ?? '—'}°');
      b.writeln('- Attitude: pitch ${t['pitchDeg'] ?? '—'}°'
          ' · roll ${t['rollDeg'] ?? '—'}°');
      final apOn = t['autopilotOn'];
      b.writeln('- Autopilot: ${apOn == null ? 'unknown' : (apOn == true ? 'ENGAGED' : 'OFF')}'
          ' · alt ${t['apAltitudeFt'] ?? '—'} ft'
          ' · hdg ${t['apHeadingDeg'] ?? '—'}°'
          ' · spd ${t['apSpeedKt'] ?? '—'} kt');
      if (raw is Map && raw.isNotEmpty) {
        b.writeln('- Raw datarefs: ${raw.length} values available '
            '(the sim_read tool lands next for arbitrary access)');
      }
      return McpToolResult.ok(b.toString().trim());
    } on DioException catch (e) {
      return McpToolResult.error('Simulator state read failed: '
          '${e.response?.statusCode ?? e.message}');
    }
  }

  // ── charts_read ───────────────────────────────────────────────────────────

  Future<McpToolResult> _chartsRead(Map<String, dynamic> args) async {
    final icao = (args['icao'] as String? ?? '').trim().toUpperCase();
    if (!RegExp(r'^[A-Z0-9]{2,6}$').hasMatch(icao)) {
      return McpToolResult.error('Invalid ICAO: "$icao"');
    }
    try {
      final dio = Dio()
        ..options.connectTimeout = const Duration(seconds: 8)
        ..options.receiveTimeout = const Duration(seconds: 10);
      final token = Platform.environment['CHARTFOX_TOKEN'] ?? '';
      final res = await dio.get<String>(
        'https://api.chartfox.org/v2/airport/$icao',
        options: Options(
          headers: token.isEmpty ? null : {'Authorization': 'Bearer $token'},
        ),
      );
      final data = jsonDecode(res.data ?? '{}') as Map<String, dynamic>;
      final groups = (data['groups'] as List?) ?? const [];
      final lines = <String>[];
      for (final g in groups) {
        final gm = g as Map<String, dynamic>;
        for (final c in (gm['charts'] as List?) ?? const []) {
          final cm = c as Map<String, dynamic>;
          lines.add('[${gm['group'] ?? '?'}] '
              '${cm['name'] ?? 'chart'} — ${cm['url'] ?? ''}');
        }
      }
      return McpToolResult.ok(lines.isEmpty
          ? 'No charts found for $icao'
          : 'Charts for $icao:\n${lines.join('\n')}');
    } on Exception catch (e) {
      return McpToolResult.error('ChartFox request failed: $e');
    }
  }

  // ── weather_read ──────────────────────────────────────────────────────────

  Future<McpToolResult> _weatherRead(Map<String, dynamic> args) async {
    final icao = (args['icao'] as String? ?? '').trim().toUpperCase();
    if (!RegExp(r'^[A-Z0-9]{4}$').hasMatch(icao)) {
      return McpToolResult.error('Invalid ICAO: "$icao"');
    }
    try {
      final dio = Dio()
        ..options.connectTimeout = const Duration(seconds: 8)
        ..options.receiveTimeout = const Duration(seconds: 10);
      final metar = (await dio.get<String>(
        'https://aviationweather.gov/api/data/metar',
        queryParameters: {'ids': icao, 'format': 'raw'},
      )).data?.trim();
      String taf = '(TAF unavailable)';
      try {
        taf = (await dio.get<String>(
          'https://aviationweather.gov/api/data/taf',
          queryParameters: {'ids': icao, 'format': 'raw'},
        )).data?.trim() ?? taf;
      } on Exception {
        // Keep the placeholder.
      }
      return McpToolResult.ok(
          'METAR $icao:\n${metar ?? '(none)'}\n\nTAF $icao:\n$taf');
    } on Exception catch (e) {
      return McpToolResult.error('Weather request failed: $e');
    }
  }

  void dispose() {
    _db?.close();
    _audit.dispose();
  }
}
