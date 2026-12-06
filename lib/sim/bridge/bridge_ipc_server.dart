import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../core/logging/app_log.dart';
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
///   GET /state    → the converted snapshot + raw values + link state
///   GET /version  → {xplane: "12.4.3", api: "v3"}
///   POST /read    {datarefs: [names]} → resolved values (store first,
///                  REST for the rest via the [ControlTransportFactory])
///   POST /write   {dataref, value} → allowlist-checked write + read-back
///   POST /command {command, duration?} → allowlist-checked activation
///
/// WRITE/COMMAND endpoints consult the Bridge allowlist (ControlService)
/// and are additionally nothing without the gateway's approval card —
/// the two layers are complementary: the card asks the USER, the
/// allowlist bounds what the user is ever asked for.
class BridgeIpcServer {
  BridgeIpcServer({
    required this.store,
    this.controlTransport,
  });

  final TelemetryStore store;

  /// Factory for a live XPlaneTransport used by read/write/command. The
  /// connector owns the real transport; the server receives a closure
  /// so it never touches connector internals. Null → control endpoints
  /// answer "simulator not connected".
  final XPlaneTransport? Function()? controlTransport;

  HttpServer? _server;
  String? _token;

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
          _respond(request, 200, {
            'state': store.state.name,
            if (store.xplaneVersion != null)
              'xplaneVersion': store.xplaneVersion,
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
    final values = <String, num>{};
    final missing = <String>[];
    final cached = store.rawValues;
    final toResolve = <String>[];
    for (final name in names) {
      final hit = cached[name];
      if (hit != null) {
        values[name] = hit;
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
        final v = await transport.readValue(id);
        if (v == null) {
          missing.add(name);
        } else {
          values[name] = v;
        }
      }
    } else {
      missing.addAll(toResolve);
    }
    _respond(request, 200, {
      'values': values,
      if (missing.isNotEmpty) 'missing': missing,
    });
  }

  /// POST /write {dataref, value} → allowlist-checked write + read-back.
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
    _respond(request, result is ControlOk ? 200 : 403, {
      if (result is ControlOk) 'ok': result.message,
      if (result is ControlFailure) 'error': result.reason,
    });
  }

  /// POST /command {command, duration?} → allowlist-checked activation.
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
    _respond(request, result is ControlOk ? 200 : 403, {
      if (result is ControlOk) 'ok': result.message,
      if (result is ControlFailure) 'error': result.reason,
    });
  }

  Future<Map<String, dynamic>> _jsonBody(HttpRequest request) async {
    final text = await utf8.decoder.bind(request).join();
    if (text.isEmpty) return const {};
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : const {};
  }

  // ── Capability Catalog endpoints ────────────────────────────────────

  /// POST /catalog/search {query, kind?, available_only?, limit?} —
  /// ranked keyword results (the deterministic retrieval the copilot
  /// uses instead of reading the 5600-line file).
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
