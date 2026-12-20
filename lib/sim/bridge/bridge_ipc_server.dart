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
  /// Bounded command hold: an approved activation may last at most this
  /// many seconds — a bounded, conservative ceiling for press-and-hold
  /// commands (audit P0-08).
  static const double _maxCommandSeconds = 30;

  /// Request body ceiling — oversized (or streaming-forever) bodies get a
  /// 413 instead of being buffered unboundedly.
  static const int _maxBodyBytes = 1 << 20; // 1 MiB

  final Map<String, _WriteGrant> _grants = {};
  int _grantSeq = 0;

  /// Issues a one-shot grant for an endorsed write/command and returns
  /// its id (null when the grant table is full — the caller refuses the
  /// act). The grant binds the exact parameters the approved tool call
  /// will re-send: [value] for writes, [durationSeconds] for commands
  /// (0 default). Both epochs at mint time are stamped, so a link or
  /// aircraft change between approval and act invalidates it.
  String? issueGrant({
    required String kind, // 'write' | 'command'
    String? dataref,
    String? command,
    num? value,
    num? durationSeconds,
  }) {
    // Bounded registry: sweep expired entries, then still refuse when
    // live grants pile up (a mint burst within the TTL window cannot
    // grow the table unboundedly — the approval flow mints at most one
    // grant per settled card).
    final now = DateTime.now();
    _grants.removeWhere((_, g) => !g.isValidAt(now));
    if (_grants.length >= 64) return null;
    final id = 'grant_${++_grantSeq}_${_randomToken().substring(0, 16)}';
    final epochs = epochSource?.call();
    _grants[id] = _WriteGrant(
      kind: kind,
      dataref: dataref,
      command: command,
      value: value,
      durationSeconds: durationSeconds ?? 0,
      sessionEpoch: epochs?.session,
      aircraftEpoch: epochs?.aircraft,
      expires: now.add(const Duration(seconds: 60)),
    );
    return id;
  }

  /// Drops every live grant (link loss, user disconnect, shutdown) —
  /// approvals belong to the link they were minted on.
  void clearGrants() => _grants.clear();

  /// Consumes the LIVE grant matching the exact requested operation, if
  /// any — the gateway mints it at approval time; the tool call that
  /// follows has 60 s to match it (kind + dataref/command + the exact
  /// value/duration + the SAME link and aircraft epochs). One-shot: a
  /// matching grant dies with this call; NON-matching live grants
  /// survive (one refused call must not wipe endorsements for other
  /// operations). Expired entries are swept opportunistically.
  /// False → refuse.
  bool consumeMatchingGrant({
    required String kind,
    String? dataref,
    String? command,
    num? value,
    num? durationSeconds,
  }) {
    final now = DateTime.now();
    final epochs = epochSource?.call();
    final entries = _grants.entries.toList();
    _WriteGrant? matched;
    String? matchedKey;
    for (final entry in entries) {
      final g = entry.value;
      if (!g.isValidAt(now)) {
        _grants.remove(entry.key); // expired — dead weight, remove
        continue;
      }
      if (g.kind == kind &&
          g.matches(
            dataref: dataref,
            command: command,
            value: value,
            durationSeconds: durationSeconds,
            currentSessionEpoch: epochs?.session,
            currentAircraftEpoch: epochs?.aircraft,
          )) {
        matched = g;
        matchedKey = entry.key;
        break;
      }
    }
    if (matched == null) return false;
    _grants.remove(matchedKey);
    return true;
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
    } on _BodyTooLarge {
      try {
        _respond(request, 413, {'error': 'request body too large'});
      } on Exception {
        // Response stream gone.
      }
    } on _MalformedBody {
      try {
        _respond(request, 400, {'error': 'request body is not valid JSON'});
      } on Exception {
        // Response stream gone.
      }
    } on TypeError {
      // Wrong-typed JSON fields (`{"datarefs": "x"}`) escape `on Exception`
      // in Dart — answer a stable 400, never a dropped connection.
      try {
        _respond(request, 400, {'error': 'invalid request body'});
      } on Exception {
        // Response stream gone.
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
    final kindRaw = body['kind'];
    if (kindRaw is! String ||
        (kindRaw != 'write' && kindRaw != 'command')) {
      _respond(request, 400, {'error': 'kind must be "write" or "command"'});
      return;
    }
    final kind = kindRaw;
    final dataref = body['dataref'] is String ? body['dataref'] as String : null;
    final command = body['command'] is String ? body['command'] as String : null;
    if (kind == 'write') {
      if (dataref == null || dataref.isEmpty) {
        _respond(request, 400, {
          'error': 'dataref (non-empty string) is required for a write grant'
        });
        return;
      }
      final value = body['value'];
      if (value is! num || !value.isFinite) {
        _respond(request, 400, {
          'error': 'a finite value is required for a write grant — the '
              'grant binds the exact approved value'
        });
        return;
      }
      final id = issueGrant(
        kind: kind,
        dataref: dataref,
        value: value,
      );
      if (id == null) {
        _respond(request, 429, {
          'error': 'too many pending grants — refuse and retry the approval'
        });
        return;
      }
      _respond(request, 200, {'grant': id, 'expiresInSeconds': 60});
      return;
    }
    // Command grant.
    if (command == null || command.isEmpty) {
      _respond(request, 400, {
        'error': 'command (non-empty string) is required for a command grant'
      });
      return;
    }
    final durationRaw = body['duration'];
    final duration = durationRaw is num ? durationRaw : 0;
    if (!duration.isFinite || duration < 0 || duration > _maxCommandSeconds) {
      _respond(request, 400, {
        'error': 'duration must be a finite number of seconds within '
            '[0, $_maxCommandSeconds]'
      });
      return;
    }
    final id = issueGrant(
      kind: kind,
      command: command,
      durationSeconds: duration,
    );
    if (id == null) {
      _respond(request, 429, {
        'error': 'too many pending grants — refuse and retry the approval'
      });
      return;
    }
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
    final dataref = body['dataref'] is String ? body['dataref'] as String : null;
    final value = body['value'];
    if (dataref == null || dataref.isEmpty || value is! num) {
      _respond(request, 400, {'error': 'dataref (non-empty String) and '
          'value (num) are required'});
      return;
    }
    // NaN/±Infinity (JSON 1e999 decodes to infinity) must never reach the
    // sim transport — the write would fail after the one-shot grant is
    // already consumed.
    if (!value.isFinite) {
      _respond(request, 400, {'error': 'value must be a finite number'});
      return;
    }
    if (!consumeMatchingGrant(kind: 'write', dataref: dataref, value: value)) {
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
    final command = body['command'] is String ? body['command'] as String : null;
    if (command == null || command.isEmpty) {
      _respond(request, 400, {'error': 'command (non-empty String) is '
          'required'});
      return;
    }
    final durationRaw = body['duration'];
    final duration = durationRaw is num ? durationRaw.toDouble() : 0.0;
    if (!duration.isFinite || duration < 0 || duration > _maxCommandSeconds) {
      _respond(request, 400, {
        'error': 'duration must be a finite number of seconds within '
            '[0, $_maxCommandSeconds]'
      });
      return;
    }
    if (!consumeMatchingGrant(
      kind: 'command',
      command: command,
      durationSeconds: duration,
    )) {
      AppLog.w('bridge-ipc',
          'command refused (no valid grant): $command');
      _respond(request, 403, {'error': 'no valid gateway grant for this '
          'command — the approval flow must run first'});
      return;
    }
    final transport = controlTransport?.call();
    if (transport == null) {
      _respond(request, 503, {'error': 'simulator not connected'});
      return;
    }
    final result = await ControlService().activateCommand(
      transport,
      command,
      durationSeconds: duration,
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
    // Byte-capped read: a huge or slow-drip body is cut off at 1 MiB with
    // a 413 instead of unbounded buffering.
    final chunks = <int>[];
    var total = 0;
    await for (final chunk in request) {
      total += chunk.length;
      if (total > _maxBodyBytes) {
        throw _BodyTooLarge();
      }
      chunks.addAll(chunk);
    }
    if (chunks.isEmpty) return const {};
    final text = utf8.decode(chunks, allowMalformed: false);
    final Object decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      throw _MalformedBody();
    }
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

/// Request body exceeded the bridge's 1 MiB cap (audit P0-08).
class _BodyTooLarge implements Exception {}

/// The request body was not valid JSON (audit P0-08: malformed input gets
/// a stable 400, never a raw 500 with exception text).
class _MalformedBody implements Exception {}

/// A gateway-issued, one-shot, 60 s endorsement of ONE exact control
/// operation. Writes without a live grant are refused at the Bridge
/// even with a valid Bearer token — the token authorizes the IPC
/// channel, the grant authorizes the ACT (fix.md P0). The grant is
/// stamped with the SESSION and AIRCRAFT epochs at mint time and bound
/// to the exact requested parameters (value for writes, duration for
/// commands): a link change, an aircraft change, or a different
/// parameter value all invalidate it — one approved call can never be
/// replayed or repurposed for another.
class _WriteGrant {
  _WriteGrant({
    required this.kind,
    required this.expires,
    required this.value,
    required this.durationSeconds,
    required this.sessionEpoch,
    this.dataref,
    this.command,
    this.aircraftEpoch,
  });

  final String kind; // 'write' | 'command'
  final String? dataref;
  final String? command;

  /// The exact value this write grant endorses (null on command grants).
  final num? value;

  /// The exact duration this command grant endorses.
  final num durationSeconds;

  /// Link/session epoch at mint time (null when no epoch source is
  /// wired — tests, early boot). Null always matches null.
  final int? sessionEpoch;

  /// Aircraft epoch at mint time (null when no epoch source is wired).
  final int? aircraftEpoch;

  final DateTime expires;

  bool isValidAt(DateTime now) => now.isBefore(expires);

  /// Whether this grant endorses the exact requested operation — same
  /// link, same aircraft, same target, same parameters.
  bool matches({
    String? dataref,
    String? command,
    num? value,
    num? durationSeconds,
    int? currentSessionEpoch,
    int? currentAircraftEpoch,
  }) =>
      sessionEpoch == currentSessionEpoch &&
      aircraftEpoch == currentAircraftEpoch &&
      (kind == 'write'
          ? (this.dataref == dataref && this.value == value)
          : (this.command == command &&
              this.durationSeconds == (durationSeconds ?? 0)));
}
