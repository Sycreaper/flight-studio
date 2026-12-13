// Bridge M2 — Control Service (read-back verification, no content gate)
// and the IPC control endpoints it backs. Policy v6: the Bridge does
// not judge content; the gateway ladder (L0/L1 deny writes, L2+ manual
// card) is the boundary.

import 'dart:convert';
import 'dart:io';

import 'package:flight_studio/sim/bridge/bridge_ipc_server.dart';
import 'package:flight_studio/sim/bridge/control_service.dart';
import 'package:flight_studio/sim/bridge/telemetry_store.dart';
import 'package:flight_studio/sim/simulator_connector.dart';
import 'package:flight_studio/sim/xplane/xplane_web_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ControlService (policy v6 — no content allowlist)', () {
    test('writeDataref: any name goes through when the transport accepts',
        () async {
      final transport = FakeXPlaneTransport(
        known: {'sim/cockpit2/radios/actuators/transponder_code': 77},
      );
      final result = await ControlService().writeDataref(
        transport,
        'sim/cockpit2/radios/actuators/transponder_code',
        1227,
      );
      // No allowlist refusal — the write lands (the USER'S approval on
      // the gateway card is the gate now).
      expect(result, isA<ControlOk>());
      expect(transport.writes.single.value, 1227);
    });

    test('writeDataref: read-back mismatch surfaces a failure', () async {
      // The sim accepts but the aircraft manages the value itself.
      final transport = _RevertingTransport();
      final result = await ControlService().writeDataref(
        transport,
        'sim/cockpit2/radios/actuators/com1_frequency_hz_833',
        // Write 118000; the aircraft reverts it to 121625.
        118000,
      );
      expect(result, isA<ControlFailure>());
      expect((result as ControlFailure).reason, contains('read back'));
    });

    test('writeDataref: unknown dataref name fails gracefully', () async {
      final transport = FakeXPlaneTransport();
      final result = await ControlService().writeDataref(
        transport,
        'sim/cockpit2/no/such/dataref',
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

    test('activateCommand: any allowlisted-by-user command activates',
        () async {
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


    Future<Map<String, dynamic>> grant(
      BridgeIpcServer server, {
      required String kind,
      String? dataref,
      String? command,
    }) async =>
        await _callRaw(server, '/grant', body: {
          'kind': kind,
          'dataref': ?dataref,
          'command': ?command,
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

    test('/write without a gateway grant is refused (token is not '
        'authorization)', () async {
      transport.known['sim/cockpit2/radios/actuators/transponder_code'] = 77;
      final res = await call('/write', body: {
        'dataref': 'sim/cockpit2/radios/actuators/transponder_code',
        'value': 1227,
      });
      expect(res['status'], 403);
      expect((res['json'] as Map)['error'], contains('grant'));
      expect(transport.writes, isEmpty); // never touched the sim
    });

    test('/write with a minted grant lands, and the grant is one-shot',
        () async {
      transport.known['sim/cockpit2/radios/actuators/transponder_code'] = 77;
      // 1. Gateway mints the grant at approval time.
      final minted = await grant(
        ipc,
        kind: 'write',
        dataref: 'sim/cockpit2/radios/actuators/transponder_code',
      );
      expect(minted['status'], 200);
      // 2. The tool call consumes it.
      final res = await call('/write', body: {
        'dataref': 'sim/cockpit2/radios/actuators/transponder_code',
        'value': 1227,
      });
      expect(res['status'], 200);
      expect(transport.writes.single.value, 1227);
      // 3. A second write of the SAME target needs a NEW grant.
      final again = await call('/write', body: {
        'dataref': 'sim/cockpit2/radios/actuators/transponder_code',
        'value': 1227,
      });
      expect(again['status'], 403);
    });

    test('a grant does not authorize a DIFFERENT dataref (exact match)',
        () async {
      transport.known['sim/a/ref'] = 1;
      transport.known['sim/other/ref'] = 2;
      await grant(ipc, kind: 'write', dataref: 'sim/a/ref');
      final res = await call('/write', body: {
        'dataref': 'sim/other/ref', // different target — refused
        'value': 5,
      });
      expect(res['status'], 403);
      expect(transport.writes, isEmpty);
    });

    test('/write of a read-only dataref surfaces the sim refusal', () async {
      final roTransport = FakeXPlaneTransport(
        known: {'sim/x/readonly': 99},
        readOnlyIds: {99},
      );
      final roIpc = BridgeIpcServer(
        store: store,
        controlTransport: () => roTransport,
      );
      await roIpc.start();
      addTearDown(roIpc.stop);
      await grant(roIpc, kind: 'write', dataref: 'sim/x/readonly');
      final res = await _callRaw(
        roIpc,
        '/write',
        body: {'dataref': 'sim/x/readonly', 'value': 1},
      );
      expect(res['status'], 403);
      expect((res['json'] as Map)['error'], contains('read-only'));
    });

    test('/command without a grant answers 403; without a sim link '
        'but WITH a grant answers 503', () async {
      final offline = BridgeIpcServer(store: store);
      await offline.start();
      addTearDown(offline.stop);
      // Bare: grant gate fires BEFORE the transport check.
      final bare = await _callRaw(
        offline,
        '/command',
        body: {'command': 'sim/operation/pause'},
      );
      expect(bare['status'], 403);
      // Minted but no sim: the transport check (503) is the answer.
      await grant(offline, kind: 'command', command: 'sim/operation/pause');
      final res = await _callRaw(
        offline,
        '/command',
        body: {'command': 'sim/operation/pause'},
      );
      expect(res['status'], 503);
    });

    test('/command without a grant refused; with one it activates',
        () async {
      final cmdTransport = FakeXPlaneTransport(
        knownCommands: {'sim/operation/pause': 9},
      );
      final cmdIpc = BridgeIpcServer(
        store: store,
        controlTransport: () => cmdTransport,
      );
      await cmdIpc.start();
      addTearDown(cmdIpc.stop);
      // No grant → refused.
      final bare = await _callRaw(
        cmdIpc,
        '/command',
        body: {'command': 'sim/operation/pause'},
      );
      expect(bare['status'], 403);
      expect(cmdTransport.commands, isEmpty);
      // Mint → consumes.
      await grant(cmdIpc, kind: 'command', command: 'sim/operation/pause');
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

/// Transport whose writeValue succeeds but whose read-back returns a
/// different value (aircraft-managed dataref).
class _RevertingTransport extends FakeXPlaneTransport {
  _RevertingTransport()
      : super(known: {'sim/cockpit2/radios/actuators/com1_frequency_hz_833': 5});

  @override
  Future<void> writeValue(int id, num value) async {
    writes.add((id: id, value: value));
  }

  @override
  Future<num?> readValue(int id) async => 121625; // stays at the old value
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
