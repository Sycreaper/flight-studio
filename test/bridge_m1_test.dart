// Bridge M1 — the authoritative TelemetryStore and the authenticated IPC
// server that exposes it to the separate-process MCP server.

import 'dart:convert';
import 'dart:io';

import 'package:flight_studio/sim/bridge/bridge_ipc_server.dart';
import 'package:flight_studio/sim/bridge/bridge_service.dart';
import 'package:flight_studio/sim/bridge/telemetry_store.dart';
import 'package:flight_studio/sim/sim_connection_service.dart';
import 'package:flight_studio/sim/simulator_connector.dart';
import 'package:flutter_test/flutter_test.dart';

SimTelemetry _snap({double lat = 31.1, double lon = 121.8}) => SimTelemetry(
      latitude: lat,
      longitude: lon,
      altitudeFt: 3280.8,
      groundSpeedKt: 194.4,
      headingDeg: 90,
      timestamp: DateTime.utc(2026, 11, 29, 8),
    );

void main() {
  test('SimConnectionService.store IS the Bridge store (one cache, ever)',
      () {
    // Regression: the service once held a SECOND TelemetryStore — the
    // connection published into the private copy while the IPC server
    // read the Bridge's, so /state said "disconnected" while /read
    // served live values through the transport fallback.
    expect(
      SimConnectionService.instance.store,
      same(BridgeService.instance.store),
    );
  });

  group('TelemetryStore', () {
    test('publish carries snapshot + raw batch; clear drops both', () {
      final store = TelemetryStore();
      expect(store.latest, isNull);
      expect(store.hasFix, isFalse);

      store.publish(_snap(), {'sim/flightmodel/position/psi': 90});
      expect(store.hasFix, isTrue);
      expect(store.latest!.altitudeFt, 3280.8);
      expect(store.rawValues['sim/flightmodel/position/psi'], 90);

      // A second publish REPLACES the raw batch (not merges).
      store.publish(_snap(lat: 31.2), {'sim/flightmodel/position/psi': 91});
      expect(store.rawValues.length, 1);
      expect(store.latest!.latitude, 31.2);

      store.clear();
      expect(store.latest, isNull);
      expect(store.rawValues, isEmpty);
      expect(store.hasFix, isFalse);
    });

    test('rawValues map is unmodifiable', () {
      final store = TelemetryStore();
      store.publish(_snap(), {'a': 1});
      expect(() => store.rawValues['b'] = 2, throwsUnsupportedError);
    });

    test('markState notifies without clearing telemetry', () {
      final store = TelemetryStore();
      store.publish(_snap(), {});
      store.markState(SimConnectionState.error);
      expect(store.state, SimConnectionState.error);
      // markState alone must not drop values — clear() is explicit.
      expect(store.latest, isNotNull);
    });
  });

  group('BridgeIpcServer', () {
    late TelemetryStore store;
    late BridgeIpcServer ipc;

    setUp(() async {
      store = TelemetryStore();
      ipc = BridgeIpcServer(store: store);
      await ipc.start();
    });

    tearDown(() async {
      await ipc.stop();
    });

    Future<Map<String, dynamic>> get(
      String path, {
      String? token,
    }) async {
      final client = HttpClient();
      try {
        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:${ipc.port}$path'),
        );
        if (token != null) {
          req.headers.set('Authorization', 'Bearer $token');
        }
        final res = await req.close();
        final body = await res.transform(utf8.decoder).join();
        return {
          'status': res.statusCode,
          'json': body.isEmpty ? null : jsonDecode(body),
        };
      } finally {
        client.close(force: true);
      }
    }

    test('without a token every route answers 401', () async {
      expect((await get('/state'))['status'], 401);
      expect((await get('/health'))['status'], 401);
      expect((await get('/version'))['status'], 401);
    });

    test('with a wrong token answers 401, unknown route 404', () async {
      expect((await get('/state', token: 'nope'))['status'], 401);
      expect((await get('/nope', token: ipc.token))['status'], 404);
    });

    test('/health answers ok', () async {
      final res = await get('/health', token: ipc.token);
      expect(res['status'], 200);
      expect((res['json'] as Map)['ok'], true);
    });

    test('/state serves the store contents', () async {
      store
        ..xplaneVersion = '12.4.3'
        ..markState(SimConnectionState.connected)
        ..publish(_snap(), {'sim/flightmodel/position/psi': 90});
      final res = await get('/state', token: ipc.token);
      expect(res['status'], 200);
      final json = res['json'] as Map<String, dynamic>;
      expect(json['state'], 'connected');
      expect(json['xplaneVersion'], '12.4.3');
      final t = json['telemetry'] as Map<String, dynamic>;
      expect(t['latitude'], 31.1);
      expect(t['altitudeFt'], 3280.8);
      final raw = json['raw'] as Map<String, dynamic>;
      expect(raw['sim/flightmodel/position/psi'], 90);
    });

    test('/state with an empty store reports disconnected and no telemetry',
        () async {
      final res = await get('/state', token: ipc.token);
      final json = res['json'] as Map<String, dynamic>;
      expect(json['state'], 'disconnected');
      expect(json.containsKey('telemetry'), isFalse);
      expect(json['raw'], isEmpty);
    });

    test('stop kills the port; token dies with it', () async {
      final port = ipc.port;
      final token = ipc.token;
      await ipc.stop();
      expect(ipc.port, isNull);
      expect(ipc.token, isNull);
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port/health'))
          ..headers.set('Authorization', 'Bearer $token');
        final res = await req.close();
        fail('socket should be closed, got status ${res.statusCode}');
      } on SocketException {
        // Expected — the server is gone.
      } finally {
        client.close(force: true);
      }
    });
  });
}
