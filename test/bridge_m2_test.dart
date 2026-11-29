// Bridge M2 — Control Service (allowlist, read-back verification) and
// the IPC control endpoints it backs.

import 'dart:convert';
import 'dart:io';

import 'package:flight_studio/sim/bridge/bridge_ipc_server.dart';
import 'package:flight_studio/sim/bridge/control_service.dart';
import 'package:flight_studio/sim/bridge/telemetry_store.dart';
import 'package:flight_studio/sim/simulator_connector.dart';
import 'package:flight_studio/sim/xplane/xplane_web_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ControlService', () {
    test('write allowlist: radios/autopilot yes, arbitrary no', () {
      expect(
        ControlService.isWriteAllowed(
          'sim/cockpit2/radios/actuators/com1_frequency_hz_833',
        ),
        isTrue,
      );
      expect(
        ControlService.isWriteAllowed('sim/cockpit2/autopilot/heading_dial_deg'),
        isTrue,
      );
      // The exact attack the audit feared: a write tool aimed at sim
      // internals (position teleport) — refused at the Bridge layer.
      expect(
        ControlService.isWriteAllowed('sim/flightmodel/position/latitude'),
        isFalse,
      );
      expect(
        ControlService.isWriteAllowed('sim/operation/overwrite_me'),
        isFalse,
      );
    });

    test('command allowlist: sim/operation yes, arbitrary no', () {
      expect(ControlService.isCommandAllowed('sim/operation/pause'), isTrue);
      expect(
        ControlService.isCommandAllowed('sim/flightmodel/evil'),
        isFalse,
      );
    });

    test('writeDataref: allowlisted write succeeds and reads back', () async {
      final transport = FakeXPlaneTransport(
        known: {'sim/cockpit2/autopilot/heading_dial_deg': 55},
      );
      final result = await ControlService().writeDataref(
        transport,
        'sim/cockpit2/autopilot/heading_dial_deg',
        270,
      );
      expect(result, isA<ControlOk>());
      expect(transport.writes.single.value, 270);
    });

    test('writeDataref: non-allowlisted name refused without touching sim',
        () async {
      final transport = FakeXPlaneTransport(
        known: {'sim/flightmodel/position/latitude': 1},
      );
      final result = await ControlService().writeDataref(
        transport,
        'sim/flightmodel/position/latitude',
        31,
      );
      expect(result, isA<ControlFailure>());
      expect(transport.writes, isEmpty);
    });

    test('writeDataref: unknown dataref name fails gracefully', () async {
      final transport = FakeXPlaneTransport();
      final result = await ControlService().writeDataref(
        transport,
        'sim/cockpit2/autopilot/nonexistent',
        1,
      );
      expect(result, isA<ControlFailure>());
      expect((result as ControlFailure).reason, contains('not available'));
    });

    test('activateCommand: v1 server refused with clear reason', () async {
      final transport = FakeXPlaneTransport(
        apiVersion: 'v1',
        knownCommands: {'sim/operation/pause': 9},
      );
      final result = await ControlService().activateCommand(
        transport,
        'sim/operation/pause',
      );
      expect(result, isA<ControlFailure>());
      expect((result as ControlFailure).reason, contains('12.1.4'));
      expect(transport.commands, isEmpty);
    });

    test('activateCommand: allowlisted command activates', () async {
      final transport = FakeXPlaneTransport(
        knownCommands: {'sim/operation/pause': 9},
      );
      final result = await ControlService().activateCommand(
        transport,
        'sim/operation/pause',
      );
      expect(result, isA<ControlOk>());
      expect(transport.commands.single.id, 9);
    });
  });

  group('BridgeIpcServer control endpoints', () {
    late TelemetryStore store;
    late FakeXPlaneTransport transport;
    late BridgeIpcServer ipc;

    setUp(() async {
      store = TelemetryStore();
      transport = FakeXPlaneTransport(
        known: {
          'sim/flightmodel/position/psi': 106,
          'sim/cockpit2/autopilot/heading_dial_deg': 55,
        },
        storedValues: {106: 90, 55: 0},
      );
      ipc = BridgeIpcServer(
        store: store,
        controlTransport: () => transport,
      );
      await ipc.start();
    });

    tearDown(() async {
      await ipc.stop();
    });

    Future<Map<String, dynamic>> call(
      String path, {
      Object? body,
      String? token,
    }) async {
      final client = HttpClient();
      try {
        final uri = Uri.parse('http://127.0.0.1:${ipc.port}$path');
        final req = body == null
            ? await client.getUrl(uri)
            : await client.postUrl(uri);
        req.headers.set('Authorization', 'Bearer ${token ?? ipc.token}');
        if (body != null) {
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode(body));
        }
        final res = await req.close();
        final text = await res.transform(utf8.decoder).join();
        return {
          'status': res.statusCode,
          'json': text.isEmpty ? null : jsonDecode(text),
        };
      } finally {
        client.close(force: true);
      }
    }

    test('/read serves subscribed store values and on-demand REST reads',
        () async {
      // Subscribed value in the store.
      store.publish(_snap(), {'sim/flightmodel/position/psi': 95});
      final res = await call('/read', body: {
        'datarefs': [
          'sim/flightmodel/position/psi', // in the store
          'sim/cockpit2/autopilot/heading_dial_deg', // REST only
          'sim/no/such/dataref', // missing everywhere
        ],
      });
      expect(res['status'], 200);
      final json = res['json'] as Map<String, dynamic>;
      final values = json['values'] as Map<String, dynamic>;
      expect(values['sim/flightmodel/position/psi'], 95); // from store
      expect(values['sim/cockpit2/autopilot/heading_dial_deg'], 0); // REST
      expect((json['missing'] as List).single, 'sim/no/such/dataref');
    });

    test('/write allowlisted name writes; non-allowlisted answers 403',
        () async {
      final ok = await call('/write', body: {
        'dataref': 'sim/cockpit2/autopilot/heading_dial_deg',
        'value': 270,
      });
      expect(ok['status'], 200);
      expect(transport.writes.single.value, 270);

      final refused = await call('/write', body: {
        'dataref': 'sim/flightmodel/position/latitude',
        'value': 31,
      });
      expect(refused['status'], 403);
      expect(
        (refused['json'] as Map)['error'],
        contains('allowlist'),
      );
    });

    test('/command without a sim link answers 503', () async {
      final offline = BridgeIpcServer(store: store);
      await offline.start();
      addTearDown(offline.stop);
      final res = await _callRaw(
        offline,
        '/command',
        body: {'command': 'sim/operation/pause'},
      );
      expect(res['status'], 503);
    });

    test('/command allowlisted name activates', () async {
      final cmdTransport = FakeXPlaneTransport(
        knownCommands: {'sim/operation/pause': 9},
      );
      final cmdIpc = BridgeIpcServer(
        store: store,
        controlTransport: () => cmdTransport,
      );
      await cmdIpc.start();
      addTearDown(cmdIpc.stop);
      final res = await _callRaw(
        cmdIpc,
        '/command',
        body: {'command': 'sim/operation/pause'},
      );
      expect(res['status'], 200);
      expect(cmdTransport.commands.single.id, 9);
    });
  });
}

Future<Map<String, dynamic>> _callRaw(
  BridgeIpcServer server,
  String path, {
  Object? body,
}) async {
  final client = HttpClient();
  try {
    final uri = Uri.parse('http://127.0.0.1:${server.port}$path');
    final req = body == null ? await client.getUrl(uri) : await client.postUrl(uri);
    req.headers.set('Authorization', 'Bearer ${server.token}');
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    return {
      'status': res.statusCode,
      'json': text.isEmpty ? null : jsonDecode(text),
    };
  } finally {
    client.close(force: true);
  }
}

SimTelemetry _snap() => SimTelemetry(
      latitude: 31,
      longitude: 121,
      altitudeFt: 1000,
    );
