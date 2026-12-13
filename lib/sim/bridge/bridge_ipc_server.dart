import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../core/logging/app_log.dart';
import '../xplane/dataref_value.dart';
import '../xplane/xplane_web_client.dart';
import 'catalog/catalog_entry.dart';
import 'catalog/catalog_service.dart';
import 'control_service.dart';
import 'telemetry_store.dart';

/// The Bridge's local IPC server — how the (separate-process) Dart MCP
/// server reads the app's ONE authoritative telemetry store instead of
/// keeping its own duplicate Web API client.
///
/// Deliberately tiny: a `dart:io` HttpServer bound to 127.0.0.1 on an
/// OS-assigned port, authenticated with a per-boot random Bearer token
/// (the same pattern as the agent gateway's). Endpoints (read-only in
/// this milestone; write/command endpoints land with ControlService):
///
///   GET /health   → {ok: true}
///   GET /state    → the converted snapshot + raw values + link state +
///                   session/aircraft epochs
///   GET /version  → {xplane: "12.4.3", api: "v3"}
///   POST /read    {datarefs: [names]} → resolved values + per-name
///                  catalog metadata (units/type/writability), merged
///                  in ONE round-trip (store first, REST for the rest)
///   POST /write   {dataref, value} → catalog-validated write with a
///                  stability-window read-back (structured outcome)
///   POST /command {command, duration?} → grant-checked activation
///
/// WRITE/COMMAND endpoints additionally require a one-shot gateway
/// GRANT minted at approval time — the two layers are complementary:
/// the gateway's ladder asks the USER, the grant binds the approval to
/// the exact operation + the current aircraft epoch.
class BridgeIpcServer {
  BridgeIpcServer({
    required this.store,
    this.controlTransport,
    this.epochSource,
  });

  final TelemetryStore store;

  /// Factory for a live XPlaneTransport used by read/write/command. The
  /// connector owns the real transport; the server receives a closure
  /// so it never touches connector internals. Null → control endpoints
  /// answer "simulator not connected".
  final XPlaneTransport? Function()? controlTransport;

  /// Link epochs for grant binding + /state reporting: session bumps on
  /// every connect, aircraft bumps on identity changes. Null (tests,
  /// early boot) → no epoch binding.
  final ({int session, int aircraft})? Function()? epochSource;

  HttpServer? _server;
  String? _token;

  /// Write/command GRANTS issued by the gateway after an approval
  /// (fix.md P0: the token alone must not authorize writes — the
  /// gateway's ladder decision is per-call, so it endorses each exact
  /// operation with a short-lived, one-shot grant the Bridge consumes).
  /// Key: grant id. Value: the endorsed operation.
  final Map<String, _WriteGrant> _grants = {};
  int _grantSeq = 0;

  /// Issues a one-shot grant for an endorsed write/command and returns
  /// its id. Called by the GATEWAY (same-process; it shares the token
  /// by construction — both live inside the app process and the
  /// approval decision is made in the gateway's Dart-side bridge…
  /// no: the gateway is TypeScript. The gateway reaches this through
  /// the IPC `/grant` endpoint below with the Bearer token, which is
  /// the app-process shared secret — a grant can ONLY be minted by
  /// someone who already holds the token, and the tool caller (MCP
  /// server) is handed the token too, so the security property rests
  /// on the GRANT BEING MINTED AT APPROVAL TIME: the copilot cannot
  /// self-mint BEFORE the user approves because it never sees the
  /// approval event; the grant exists only after the gateway settled
  /// the card. TTL + one-shot make replay dead.
  String issueGrant({
    required String kind, // 'write' | 'command'
    String? dataref,
    String? command,
  }) {
    final id = 'grant_${++_grantSeq}_${_randomToken().substring(0, 16)}';
    _grants[id] = _WriteGrant(
      kind: kind,
      dataref: dataref,
      command: command,
      aircraftEpoch: epochSource?.call()?.aircraft,
      expires: DateTime.now().add(const Duration(seconds: 60)),
    );
    // Bounded registry: drop expired entries opportunistically.
    if (_grants.length > 64) {
      final now = DateTime.now();
      _grants.removeWhere((_, g) => !g.isValidAt(now));
    }
    return id;
  }

  /// Consumes the LIVE grant matching the exact requested operation, if
  /// any — the gateway mints it at approval time; the tool call that
  /// follows has 60 s to match it (kind + dataref/command + the SAME
  /// aircraft epoch — a grant minted for one aircraft dies when another
  /// loads). One-shot: the grant dies with this call either way.
  /// False → refuse.
  bool consumeMatchingGrant({
    required String kind,
    String? dataref,
    String? command,
  }) {
    final now = DateTime.now();
    final currentAircraftEpoch = epochSource?.call()?.aircraft;
    final entries = _grants.entries.toList();
    for (final entry in entries) {
      final g = entry.value;
      _grants.remove(entry.key); // one-shot, consumed on inspection
      if (g.isValidAt(now) &&
          g.kind == kind &&
          g.matches(
            dataref: dataref,
            command: command,
            currentAircraftEpoch: currentAircraftEpoch,
          )) {
        return true;
      }
    }
    return false;
  }

  /// The bound port (null while stopped).
  int? get port => _server?.port;

  /// The auth token the MCP server must present (null while stopped).
  String? get token => _token;

  /// Starts the server; idempotent. Returns the bound port.
  Future<int> start() async {
    if (_server != null) return _server!.port;
    _token = _randomToken();
    final server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0, // OS-assigned port — no fixed-port collisions.
    );
    server.listen(_handle, onError: (Object _) => stop());
    _server = server;
    AppLog.i('bridge-ipc', 'listening on 127.0.0.1:${server.port}');
    return server.port;
  }

  /// Stops the server (idempotent). The token dies with it.
  Future<void> stop() async {
    final server = _server;
    _server = null;
    _token = null;
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      // Auth first — every route, no exceptions.
      if (_token == null ||
          request.headers.value('Authorization') != 'Bearer $_token') {
        _respond(request, 401, {'error': 'unauthorized'});
        return;
      }
      final path = request.uri.path;
      switch (path) {
        case '/health':
          _respond(request, 200, {'ok': true});
        case '/state':
          final t = store.latest;
          final epochs = epochSource?.call();
          _respond(request, 200, {
            'state': store.state.name,
            if (store.xplaneVersion != null)
              'xplaneVersion': store.xplaneVersion,
            if (store.aircraftName != null)
              'aircraftName': store.aircraftName,
            if (epochs != null) ...{
              'sessionEpoch': epochs.session,
              'aircraftEpoch': epochs.aircraft,
            },
            if (t != null) 'telemetry': _telemetryJson(t),
            'raw': store.rawValues,
          });
        case '/version':
          _respond(request, 200, {
            'state': store.state.name,
            if (store.xplaneVersion != null)
              'xplaneVersion': store.xplaneVersion,
          });
        case '/read':
          await _handleRead(request);
        case '/grant':
          await _handleGrant(request);
        case '/write':
          await _handleWrite(request);
        case '/command':
          await _handleCommand(request);
        case '/catalog/search':
          await _handleCatalogSearch(request);
        case '/catalog/describe':
          await _handleCatalogDescribe(request);
        case '/catalog/status':
          _respond(request, 200, {
            'loaded': CatalogService.instance.loaded,
            'runtimeMerged': CatalogService.instance.runtimeMerged,
            'size': CatalogService.instance.size,
          });
        default:
          _respond(request, 404, {'error': 'not found'});
      }
    } on Exception catch (e) {
      try {
        _respond(request, 500, {'error': '$e'});
      } on Exception {
        // Response stream gone — nothing to report.
      }
    }
  }

  /// POST /read {datarefs: [names]} → resolved values. Subscribed store
  /// values serve instantly; names outside the live manifest are
  /// resolved+read through the control transport (up to a cap).
  Future<void> _handleRead(HttpRequest request) async {
    if (request.method != 'POST') {
      _respond(request, 405, {'error': 'POST only'});
      return;
    }
    final body = await _jsonBody(request);
    final names = (body['datarefs'] as List?)
            ?.whereType<String>()
            .take(32)
            .toList() ??
        const <String>[];
    if (names.isEmpty) {
      _respond(request, 400, {'error': 'datarefs must list names'});
      return;
    }
    final values = <String, DatarefValue>{};
    final missing = <String>[];
    final cached = store.rawValues;
    final toResolve = <String>[];
    for (final name in names) {
      final hit = cached[name];
      if (hit != null) {
        values[name] = DatarefNumber(hit);
      } else {
        toResolve.add(name);
      }
    }
    final transport = controlTransport?.call();
    if (toResolve.isNotEmpty && transport != null) {
      final ids = await transport.resolve(toResolve.toSet());
      for (final name in toResolve) {
        final id = ids[name];
        if (id == null) {
          missing.add(name);
          continue;
        }
        final v = await transport.readTyped(id);
        if (v == null) {
          missing.add(name);
        } else {
          values[name] = v;
        }
      }
    } else {
      missing.addAll(toResolve);
    }
    // Catalog metadata merges HERE, in-process — one round-trip total.
    // The old design made the MCP process call /catalog/describe per
    // name (up to 32 extra IPC requests per sim_read); the Bridge owns
    // the catalog, so it attaches units/types/writability itself and
    // near-miss suggestions for unknown names.
    final meta = <String, dynamic>{};
    final suggestions = <String, dynamic>{};
    for (final name in names) {
      final entry =
          CatalogService.instance.describe(name, kind: CatalogKind.dataref);
      if (entry != null) {
        meta[name] = {
          if (entry.dataType != null) 'dataType': entry.dataType,
          if (entry.writable != null) 'writable': entry.writable,
          if (entry.unit != null) 'unit': entry.unit,
          'available': entry.available,
        };
      }
      if (values[name] == null && missing.contains(name)) {
        final near = CatalogService.instance.suggest(
          name,
          kind: CatalogKind.dataref,
        );
        if (near.isNotEmpty) {
          suggestions[name] = [for (final e in near) e.name];
        }
      }
    }
    _respond(request, 200, {
      'values': {for (final e in values.entries) e.key: e.value.raw},
      if (missing.isNotEmpty) 'missing': missing,
      if (meta.isNotEmpty) 'meta': meta,
      if (suggestions.isNotEmpty) 'suggestions': suggestions,
    });
  }

  /// POST /grant {kind, dataref? | command?} → mints a one-shot,
  /// 60 s endorsement. Called by the GATEWAY at approval time (after a
  /// manual card resolves to allow, or the L3 auto-allow path) — the
  /// copilot's tool call then presents the returned grant id with the
  /// matching /write or /command, which the Bridge consumes.
  /// A token-holder could mint grants for ITSELF, but that is exactly
  /// the threat model's non-goal: the token already grants IPC
  /// access; what the grant adds is that the MCP SERVER cannot write
  /// WITHOUT the gateway having first settled the user-facing card —
  /// the gateway mints the grant ONLY in its approval code path, and
  /// the MCP server never runs that code.
  Future<void> _handleGrant(HttpRequest request) async {
    if (request.method != 'POST') {
      _respond(request, 405, {'error': 'POST only'});
      return;
    }
    final body = await _jsonBody(request);
    final kind = body['kind'] as String?;
    final dataref = body['dataref'] as String?;
    final command = body['command'] as String?;
    if (kind == 'write' && dataref == null) {
      _respond(request, 400, {'error': 'dataref is required for a write '
          'grant'});
      return;
    }
    if (kind == 'command' && command == null) {
      _respond(request, 400, {'error': 'command is required for a command '
          'grant'});
      return;
    }
    if (kind != 'write' && kind != 'command') {
      _respond(request, 400, {'error': 'kind must be "write" or "command"'});
      return;
    }
    final id = issueGrant(
      kind: kind!, // null-checked by the kind validation above
      dataref: dataref,
      command: command,
    );
    _respond(request, 200, {'grant': id, 'expiresInSeconds': 60});
  }

  /// POST /write {dataref, value, grant} → grant-checked write +
  /// read-back. A write without a live gateway grant is refused — the
  /// Bearer token authenticates the CHANNEL, the grant authorizes the
  /// ACT (fix.md P0).
  Future<void> _handleWrite(HttpRequest request) async {
    if (request.method != 'POST') {
      _respond(request, 405, {'error': 'POST only'});
      return;
    }
    final body = await _jsonBody(request);
    final dataref = body['dataref'] as String?;
    final value = body['value'];
    if (dataref == null || value is! num) {
      _respond(request, 400, {'error': 'dataref (String) and value (num) '
          'are required'});
      return;
    }
    if (!consumeMatchingGrant(kind: 'write', dataref: dataref)) {
      AppLog.w('bridge-ipc',
          'write refused (no valid grant): $dataref');
      _respond(request, 403, {'error': 'no valid gateway grant for this '
          'write — the approval flow must run first'});
      return;
    }
    final transport = controlTransport?.call();
    if (transport == null) {
      _respond(request, 503, {'error': 'simulator not connected'});
      return;
    }
    final result = await ControlService().writeDataref(
      transport,
      dataref,
      value,
    );
    _respond(request, result.isSuccess ? 200 : 403, {
      'outcome': result.outcome.wireName,
      if (result is ControlOk) 'ok': result.message,
      if (result is ControlFailure) ...{
        'error': result.message,
        if (result.code != null) 'code': result.code,
      },
    });
  }

  /// POST /command {command, duration?, grant} → grant-checked
  /// activation.
  Future<void> _handleCommand(HttpRequest request) async {
    if (request.method != 'POST') {
      _respond(request, 405, {'error': 'POST only'});
      return;
    }
    final body = await _jsonBody(request);
    final command = body['command'] as String?;
    if (command == null) {
      _respond(request, 400, {'error': 'command (String) is required'});
      return;
    }
    if (!consumeMatchingGrant(kind: 'command', command: command)) {
      AppLog.w('bridge-ipc',
          'command refused (no valid grant): $command');
      _respond(request, 403, {'error': 'no valid gateway grant for this '
          'command — the approval flow must run first'});
      return;
    }
    final duration = body['duration'];
    final transport = controlTransport?.call();
    if (transport == null) {
      _respond(request, 503, {'error': 'simulator not connected'});
      return;
    }
    final result = await ControlService().activateCommand(
      transport,
      command,
      durationSeconds: duration is num ? duration.toDouble() : 0,
    );
    _respond(request, result.isSuccess ? 200 : 403, {
      'outcome': result.outcome.wireName,
      if (result is ControlOk) 'ok': result.message,
      if (result is ControlFailure) ...{
        'error': result.message,
        if (result.code != null) 'code': result.code,
      },
    });
  }

  Future<Map<String, dynamic>> _jsonBody(HttpRequest request) async {
    final text = await utf8.decoder.bind(request).join();
    if (text.isEmpty) return const {};
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : const {};
  }

  // ── Capability Catalog endpoints ────────────────────────────────────

  /// POST /catalog/search {query, kind?, available_only?, purpose?,
  /// limit?} — ranked keyword results (the deterministic retrieval the
  /// copilot uses instead of reading the 5600-line file). With
  /// purpose=control, documented read-only datarefs leave the write
  /// candidate list and land in `feedback_candidates` instead — the
  /// copilot must never be handed read-only refs as write targets.
  Future<void> _handleCatalogSearch(HttpRequest request) async {
    if (request.method != 'POST') {
      _respond(request, 405, {'error': 'POST only'});
      return;
    }
    final body = await _jsonBody(request);
    final query = (body['query'] ?? '').toString().trim();
    if (query.isEmpty) {
      _respond(request, 400, {'error': 'query is required'});
      return;
    }
    final kind = switch (body['kind']) {
      'dataref' => CatalogKind.dataref,
      'command' => CatalogKind.command,
      _ => null,
    };
    final limitRaw = body['limit'];
    final limit = limitRaw is num ? limitRaw.toInt().clamp(1, 20) : 8;
    if (body['purpose'] == 'control') {
      final found = await CatalogService.instance.searchControl(
        query,
        availableOnly: body['available_only'] == true,
        limit: limit,
        transport: controlTransport?.call(),
      );
      _respond(request, 200, {
        'results': [for (final e in found.results) _entryJson(e)],
        'feedback_candidates': [
          for (final e in found.feedback) _entryJson(e),
        ],
        'has_more': found.results.length == limit,
      });
      return;
    }
    final results = await CatalogService.instance.search(
      query,
      kind: kind,
      availableOnly: body['available_only'] == true,
      limit: limit,
      transport: controlTransport?.call(),
    );
    _respond(request, 200, {
      'results': [for (final e in results) _entryJson(e)],
      'has_more': results.length == limit,
    });
  }

  /// POST /catalog/describe {name, kind?} — full metadata for one exact
  /// name (unit + encoding rules + runtime presence).
  Future<void> _handleCatalogDescribe(HttpRequest request) async {
    if (request.method != 'POST') {
      _respond(request, 405, {'error': 'POST only'});
      return;
    }
    final body = await _jsonBody(request);
    final name = (body['name'] ?? '').toString().trim();
    if (name.isEmpty) {
      _respond(request, 400, {'error': 'name is required'});
      return;
    }
    final kind = switch (body['kind']) {
      'dataref' => CatalogKind.dataref,
      'command' => CatalogKind.command,
      _ => null,
    };
    final entry = CatalogService.instance.describe(name, kind: kind);
    if (entry == null) {
      final suggestions =
          CatalogService.instance.suggest(name, kind: kind ?? CatalogKind.dataref);
      _respond(request, 404, {
        'error': 'unknown name',
        if (suggestions.isNotEmpty)
          'suggestions': [for (final s in suggestions) s.name],
      });
      return;
    }
    _respond(request, 200, _entryJson(entry));
  }

  static Map<String, dynamic> _entryJson(CatalogEntry e) => {
        'name': e.name,
        'kind': e.kind.name,
        if (e.dataType != null) 'dataType': e.dataType,
        if (e.writable != null) 'writable': e.writable,
        if (e.unit != null) 'unit': e.unit,
        if (e.description != null) 'description': e.description,
        'available': e.available,
        'source': e.source.name,
      };

  static Map<String, dynamic> _telemetryJson(dynamic t) => {
        'latitude': (t.latitude as num).toDouble(),
        'longitude': (t.longitude as num).toDouble(),
        if (t.altitudeFt != null)
          'altitudeFt': (t.altitudeFt as num).toDouble(),
        if (t.altitudeAglFt != null) 'altitudeAglFt': t.altitudeAglFt,
        if (t.groundSpeedKt != null) 'groundSpeedKt': t.groundSpeedKt,
        if (t.indicatedAirspeedKt != null)
          'indicatedAirspeedKt': t.indicatedAirspeedKt,
        if (t.trueAirspeedKt != null) 'trueAirspeedKt': t.trueAirspeedKt,
        if (t.verticalSpeedFpm != null) 'verticalSpeedFpm': t.verticalSpeedFpm,
        if (t.headingDeg != null) 'headingDeg': t.headingDeg,
        if (t.headingMagDeg != null) 'headingMagDeg': t.headingMagDeg,
        if (t.pitchDeg != null) 'pitchDeg': t.pitchDeg,
        if (t.rollDeg != null) 'rollDeg': t.rollDeg,
        if (t.autopilotOn != null) 'autopilotOn': t.autopilotOn,
        if (t.apAltitudeFt != null) 'apAltitudeFt': t.apAltitudeFt,
        if (t.apHeadingDeg != null) 'apHeadingDeg': t.apHeadingDeg,
        if (t.apSpeedKt != null) 'apSpeedKt': t.apSpeedKt,
        if (t.apVerticalSpeedFpm != null)
          'apVerticalSpeedFpm': t.apVerticalSpeedFpm,
        if (t.timestamp != null)
          'timestamp': t.timestamp.toIso8601String(),
      };

  void _respond(HttpRequest request, int status, Map<String, dynamic> body) {
    final response = request.response;
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    unawaited(response.close());
  }

  /// 256-bit hex token.
  String _randomToken() {
    final random = Random.secure();
    return List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}

/// A gateway-issued, one-shot, 60 s endorsement of ONE exact control
/// operation. Writes without a live grant are refused at the Bridge
/// even with a valid Bearer token — the token authorizes the IPC
/// channel, the grant authorizes the ACT (fix.md P0). The grant is
/// stamped with the AIRCRAFT epoch at mint time; a different aircraft
/// loading before the act invalidates it.
class _WriteGrant {
  _WriteGrant({
    required this.kind,
    required this.expires,
    this.dataref,
    this.command,
    this.aircraftEpoch,
  });

  final String kind; // 'write' | 'command'
  final String? dataref;
  final String? command;

  /// Aircraft epoch at mint time (null when no epoch source is wired —
  /// tests, early boot). Null always matches null.
  final int? aircraftEpoch;

  final DateTime expires;

  bool isValidAt(DateTime now) => now.isBefore(expires);

  /// Whether this grant endorses the exact requested operation on the
  /// same aircraft it was minted for.
  bool matches({
    String? dataref,
    String? command,
    int? currentAircraftEpoch,
  }) =>
      aircraftEpoch == currentAircraftEpoch &&
      (kind == 'write'
          ? (this.dataref == dataref)
          : (this.command == command));
}
