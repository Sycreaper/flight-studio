import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'dataref_value.dart';
import 'xplane_api_versions.dart';

/// Transport seam over X-Plane 12's local Web API (v12.1.1+):
/// REST for capabilities/dataref-name resolution, WebSocket for streaming
/// dataref values at ~10 Hz. An abstract [XPlaneTransport] keeps the
/// connector testable against fakes; [XPlaneWebClient] is the real one.
///
/// Dataref ids are session-scoped (they change across X-Plane restarts),
/// so names are resolved per connection and cached on the connector.
///
/// Disconnection semantics: when the sim exits (or the socket drops), the
/// [updates] stream is closed with an error — the connector turns that
/// into an error state instead of silently showing stale values.
abstract class XPlaneTransport {
  /// Probes the server and negotiates the API version (see
  /// [negotiateApiVersion]); returns the X-Plane version string (e.g.
  /// "12.4.0") or throws when the server is unreachable / the API is
  /// disabled (HTTP 403) / too old (pre-12.1.1).
  Future<String> probe();

  /// The version prefix negotiated by [probe] (e.g. 'v1', 'v3'); 'v1'
  /// before probe has run. REST paths and the WebSocket URL derive from it.
  String get negotiatedVersion;

  /// Whether the negotiated version supports command execution (v2+).
  bool get supportsCommands;

  /// Resolves dataref NAMES to session ids; unknown names are omitted
  /// from the result.
  Future<Map<String, int>> resolve(Set<String> names);

  /// Subscribes to value updates for the given ids (idempotent).
  Future<void> subscribe(Iterable<int> ids);

  /// Broadcast stream of update batches: dataref id → current value
  /// (only changed values are pushed by the sim). Closes with an error
  /// when the connection drops.
  Stream<Map<int, dynamic>> get updates;

  /// Reads one dataref value by session id (REST). Null on 404 — the id
  /// died (sim restart); other errors throw.
  Future<num?> readValue(int id);

  /// Reads one dataref as its FULL typed value — arrays arrive whole,
  /// strings/text and base64 `data` refs decode (see [DatarefValue]).
  /// Null on 404.
  Future<DatarefValue?> readTyped(int id);

  /// Writes one dataref value (REST PATCH). Throws on refusal:
  /// read-only dataref, unknown id, type mismatch.
  Future<void> writeValue(int id, num value);

  /// Activates a command by session id for [durationSeconds] (0 =
  /// press+release). Only valid on v2+ servers — throws
  /// UnsupportedError-style message otherwise.
  Future<void> activateCommand(int id, {double durationSeconds = 0});

  /// Resolves command NAMES to session ids; unknown names omitted.
  Future<Map<String, int>> resolveCommands(Set<String> names);

  /// Enumerates EVERY dataref registered this session (official
  /// pagination, `fields=id,name`): name + session id pairs. Includes
  /// third-party aircraft datarefs the install catalogs don't know.
  /// Empty before the first flight loads.
  Future<List<(String, int)>> enumerateDatarefs();

  /// Enumerates every command registered this session (v2+; v1 servers
  /// return an empty list — they have no command API).
  Future<List<(String, int)>> enumerateCommands();

  /// Closes the transport (socket + pending state).
  Future<void> dispose();
}

/// Real transport: REST via dio, streaming via a WebSocket to
/// `ws://127.0.0.1:{port}/api/{version}`.
class XPlaneWebClient implements XPlaneTransport {
  XPlaneWebClient({required this.port});

  final int port;
  final Dio _dio = Dio()
    ..options.connectTimeout = const Duration(seconds: 3)
    ..options.receiveTimeout = const Duration(seconds: 5);

  WebSocketChannel? _socket;
  WebSocketSink? _sink;
  int _reqId = 0;
  final _pending = <int, Completer<void>>{};
  final _updates = StreamController<Map<int, dynamic>>.broadcast();

  @override
  String negotiatedVersion = 'v1';

  @override
  bool get supportsCommands => negotiatedVersion != 'v1';

  @override
  Stream<Map<int, dynamic>> get updates => _updates.stream;

  bool get isOpen => _socket != null;

  String get _base => 'http://127.0.0.1:$port/api/$negotiatedVersion';

  @override
  Future<String> probe() async {
    Map<String, dynamic>? capabilities;
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        'http://127.0.0.1:$port/api/capabilities',
      );
      capabilities = res.data;
    } on DioException catch (e) {
      if (e.response?.statusCode == 403) {
        throw Exception(
          'X-Plane refuses incoming API traffic '
          '(Settings → Network → allow incoming traffic)',
        );
      }
      if (e.response?.statusCode == 404) {
        // No capabilities endpoint — pre-12.1.4 server. Confirm it is at
        // least a 12.1.1 (v1) server via the v1 dataref count.
        final v1Alive = await _probeV1();
        if (!v1Alive) {
          throw Exception('X-Plane not connected');
        }
        capabilities = null;
      } else {
        // Connection refused / timeout — the sim simply is not there
        // (not started, or the port differs). Plain "not connected";
        // port details live in the settings UI, not in the error.
        throw Exception('X-Plane not connected');
      }
    }
    final negotiation = negotiateApiVersion(capabilities);
    if (negotiation is ApiTooOld) {
      throw Exception(
        'X-Plane is older than 12.1.1 — the local Web API is not available',
      );
    }
    negotiatedVersion = negotiation.version;
    final version = capabilities?['x-plane']?['version'];
    return version is String && version.isNotEmpty
        ? version
        : 'X-Plane 12.1.1+';
  }

  /// v1 fallback probe: the pre-12.1.4 servers still answer
  /// `GET /api/v1/datarefs/count` (0 before the first flight loads).
  Future<bool> _probeV1() async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        'http://127.0.0.1:$port/api/v1/datarefs/count',
      );
      return res.statusCode == 200;
    } on Exception {
      return false;
    }
  }

  /// Opens the WebSocket and keeps it draining. Idempotent.
  Future<void> _ensureSocket() async {
    if (_socket != null) return;
    final channel = WebSocketChannel.connect(
      Uri.parse('ws://127.0.0.1:$port/api/$negotiatedVersion'),
    );
    await channel.ready.timeout(const Duration(seconds: 4));
    _socket = channel;
    _sink = channel.sink;
    channel.stream
        .cast<String>()
        .listen(_onMessage, onDone: _onClosed, onError: (_) => _onClosed());
  }

  void _onMessage(String raw) {
    final Map<String, dynamic> message;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      message = decoded;
    } on FormatException {
      return;
    }
    switch (message['type']) {
      case 'result':
        final id = message['req_id'];
        final completer = _pending.remove(id);
        if (completer == null) return;
        if (message['success'] == true) {
          completer.complete();
        } else {
          completer.completeError(
            Exception('${message['error_code']}: ${message['error_message']}'),
          );
        }
      case 'dataref_update_values':
        final data = message['data'];
        if (data is! Map) return;
        final batch = <int, dynamic>{};
        for (final entry in data.entries) {
          final id = int.tryParse('${entry.key}'.trim());
          if (id != null) batch[id] = entry.value;
        }
        if (batch.isNotEmpty) _updates.add(batch);
    }
  }

  void _onClosed() {
    final pending = List.of(_pending.values);
    _pending.clear();
    for (final c in pending) {
      c.completeError(Exception('websocket closed'));
    }
    _socket = null;
    _sink = null;
    // Surface the drop to listeners: the sim exited (or the socket died).
    if (!_updates.isClosed) {
      _updates.addError(Exception('simulator connection lost'));
    }
  }

  Future<void> _send(
    String type,
    Map<String, dynamic> params,
  ) async {
    await _ensureSocket();
    final id = ++_reqId;
    final completer = Completer<void>();
    _pending[id] = completer;
    _sink!.add(jsonEncode({'req_id': id, 'type': type, 'params': params}));
    return completer.future.timeout(const Duration(seconds: 4));
  }

  @override
  Future<Map<String, int>> resolve(Set<String> names) async {
    final out = <String, int>{};
    // One filter query per name (the API ors same-field filters, but a
    // single batched query then needs mapping back — per-name queries are
    // simpler and the set is small and asked once per connection).
    for (final name in names) {
      try {
        final res = await _dio.get<Map<String, dynamic>>(
          '$_base/datarefs',
          queryParameters: {'filter[name]': name, 'fields': 'id,name'},
        );
        final list = res.data?['data'];
        if (list is! List || list.isEmpty) continue;
        for (final row in list) {
          if (row is Map<String, dynamic> && row['name'] == name) {
            final id = row['id'];
            if (id is int) out[name] = id;
            break;
          }
        }
      } on DioException catch (e) {
        // 404 = the name doesn't exist for this aircraft/session — the
        // normal "unsupported on this aircraft" path, skip silently.
        // Anything else (connection refused, timeout — the sim went away
        // mid-resolve) propagates so the caller's error handling runs.
        if (e.response?.statusCode != 404) {
          rethrow;
        }
      }
    }
    return out;
  }

  @override
  Future<void> subscribe(Iterable<int> ids) async {
    final list = [for (final id in ids) {'id': id}];
    if (list.isEmpty) return;
    await _send('dataref_subscribe_values', {'datarefs': list});
  }

  @override
  Future<DatarefValue?> readTyped(int id) async {
    try {
      final res = await _dio.get<dynamic>('$_base/datarefs/$id/value');
      final data = res.data is Map ? (res.data as Map)['data'] : res.data;
      return decodeDatarefValue(data);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  @override
  Future<num?> readValue(int id) async {
    // Numeric compat shim: scalar or single-element arrays only.
    final typed = await readTyped(id);
    return typed?.asNum;
  }

  @override
  Future<void> writeValue(int id, num value) async {
    try {
      await _dio.patch(
        '$_base/datarefs/$id/value',
        data: {'data': value},
      );
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 403) {
        throw Exception('dataref is read-only');
      }
      if (code == 404) {
        throw Exception('dataref id no longer exists (sim restarted?)');
      }
      rethrow;
    }
  }

  @override
  Future<void> activateCommand(int id, {double durationSeconds = 0}) async {
    if (negotiatedVersion == 'v1') {
      throw Exception(
        'command activation needs the v2+ API (X-Plane 12.1.4+)',
      );
    }
    try {
      await _dio.post(
        'http://127.0.0.1:$port/api/$negotiatedVersion/command/$id/activate',
        data: {'duration': durationSeconds},
      );
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 404) {
        throw Exception('command id no longer exists (sim restarted?)');
      }
      rethrow;
    }
  }

  @override
  Future<Map<String, int>> resolveCommands(Set<String> names) async {
    final out = <String, int>{};
    for (final name in names) {
      try {
        final res = await _dio.get<Map<String, dynamic>>(
          'http://127.0.0.1:$port/api/$negotiatedVersion/commands',
          queryParameters: {'filter[name]': name, 'fields': 'id,name'},
        );
        final list = res.data?['data'];
        if (list is! List || list.isEmpty) continue;
        for (final row in list) {
          if (row is Map<String, dynamic> && row['name'] == name) {
            final id = row['id'];
            if (id is int) out[name] = id;
            break;
          }
        }
      } on DioException catch (e) {
        if (e.response?.statusCode != 404) rethrow;
      }
    }
    return out;
  }

  @override
  Future<List<(String, int)>> enumerateDatarefs() async {
    return _enumerateAll('datarefs');
  }

  @override
  Future<List<(String, int)>> enumerateCommands() async {
    if (negotiatedVersion == 'v1') return const [];
    return _enumerateAll('commands');
  }

  /// Paginates `GET {base}/{kind}?start=…&limit=…` until exhausted
  /// (the official API caps page size; `has_more` pagination is
  /// signalled via a growing `start` cursor).
  Future<List<(String, int)>> _enumerateAll(String kind) async {
    final out = <(String, int)>[];
    const pageSize = 1000;
    var start = 0;
    while (true) {
      final res = await _dio.get<Map<String, dynamic>>(
        '$_base/$kind',
        queryParameters: {
          'start': start,
          'limit': pageSize,
          'fields': 'id,name',
        },
      );
      final list = res.data?['data'];
      if (list is! List || list.isEmpty) break;
      for (final row in list) {
        if (row is Map) {
          final id = row['id'];
          final name = row['name'];
          if (id is int && name is String) out.add((name, id));
        }
      }
      if (list.length < pageSize) break;
      start += list.length;
    }
    return out;
  }

  @override
  Future<void> dispose() async {
    _socket = null;
    _sink = null;
    try {
      await _sink?.close();
    } on Exception {
      // Already gone.
    }
    await _updates.close();
  }
}

/// Fake transport for tests — scripted probe/resolve results plus a
/// sink to push update batches from the test body.
@visibleForTesting
class FakeXPlaneTransport implements XPlaneTransport {
  FakeXPlaneTransport({
    this.version = '12.4.0',
    this.known = const {},
    this.apiVersion = 'v3',
    this.knownCommands = const {},
    Map<int, num>? storedValues,
    this.readOnlyIds = const {},
    this.commandActivationShouldFail = false,
  }) : _stored = storedValues ?? {};

  String version;
  Map<String, int> known;
  Map<String, int> knownCommands;
  final String apiVersion;
  final Map<int, num> _stored;
  final Set<int> readOnlyIds;
  final bool commandActivationShouldFail;
  final List<int> subscribed = [];
  final List<({int id, num value})> writes = [];
  final List<({int id, double duration})> commands = [];
  final _updates = StreamController<Map<int, dynamic>>.broadcast();

  void emit(Map<int, dynamic> batch) => _updates.add(batch);

  /// Simulates the sim exiting: closes the update stream with an error,
  /// exactly like the real client's socket onDone path.
  void dropConnection() =>
      _updates.addError(Exception('simulator connection lost'));

  @override
  Future<String> probe() async => version;

  @override
  String get negotiatedVersion => apiVersion;

  @override
  bool get supportsCommands => apiVersion != 'v1';

  @override
  Future<Map<String, int>> resolve(Set<String> names) async => {
        for (final e in known.entries)
          if (names.contains(e.key)) e.key: e.value,
      };

  @override
  Future<void> subscribe(Iterable<int> ids) async {
    subscribed.addAll(ids);
  }

  @override
  Future<num?> readValue(int id) async => _stored[id];

  @override
  Future<DatarefValue?> readTyped(int id) async {
    final v = _stored[id];
    if (v != null) return DatarefNumber(v);
    final a = _storedArrays[id];
    if (a != null) return DatarefArray(a);
    final s = _storedStrings[id];
    if (s != null) return DatarefText(s);
    return null;
  }

  // Typed-value fixtures for tests (arrays / strings).
  final Map<int, List<num>> _storedArrays = {};
  final Map<int, String> _storedStrings = {};

  /// Test fixture injection: pretend a session id holds an array value.
  @visibleForTesting
  void storeArray(int id, List<num> values) => _storedArrays[id] = values;

  /// Test fixture injection: pretend a session id holds a string value
  /// (e.g. the aircraft-name dataref).
  @visibleForTesting
  void storeString(int id, String text) => _storedStrings[id] = text;

  @override
  Future<void> writeValue(int id, num value) async {
    if (readOnlyIds.contains(id)) {
      throw Exception('dataref is read-only');
    }
    if (!known.containsValue(id)) {
      throw Exception('dataref id no longer exists (sim restarted?)');
    }
    _stored[id] = value;
    writes.add((id: id, value: value));
    // The sim would push the change back — mirror it so subscribers see it.
    emit({id: value});
  }

  @override
  Future<void> activateCommand(int id, {double durationSeconds = 0}) async {
    if (apiVersion == 'v1') {
      throw Exception(
          'command activation needs the v2+ API (X-Plane 12.1.4+)');
    }
    if (commandActivationShouldFail) {
      throw Exception('command id no longer exists (sim restarted?)');
    }
    commands.add((id: id, duration: durationSeconds));
  }

  @override
  Future<Map<String, int>> resolveCommands(Set<String> names) async => {
        for (final e in knownCommands.entries)
          if (names.contains(e.key)) e.key: e.value,
      };

  @override
  Future<List<(String, int)>> enumerateDatarefs() async => [
        for (final e in known.entries) (e.key, e.value),
      ];

  @override
  Future<List<(String, int)>> enumerateCommands() async => apiVersion == 'v1'
      ? const []
      : [for (final e in knownCommands.entries) (e.key, e.value)];

  @override
  Stream<Map<int, dynamic>> get updates => _updates.stream;

  @override
  Future<void> dispose() async {
    await _updates.close();
  }
}
