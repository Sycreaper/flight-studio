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
  // No real clock time: the stability window's sample spacing is
  // injected as a no-op so tests run instantly.
  ControlService controls() => ControlService(sleeper: (_) async {});

  group('ControlService (policy v6 — no content allowlist)', () {
    test('writeDataref: any name goes through when the transport accepts',
        () async {
      final transport = FakeXPlaneTransport(
        known: {'sim/cockpit2/radios/actuators/transponder_code': 77},
      );
      final result = await controls().writeDataref(
        transport,
        'sim/cockpit2/radios/actuators/transponder_code',
        1227,
      );
      // No allowlist refusal — the write lands and HOLDS: verified.
      expect(result, isA<ControlOk>());
      expect(result.outcome, ControlOutcome.verified);
      expect(transport.writes.single.value, 1227);
    });

    test('writeDataref: read-back settling elsewhere surfaces '
        'value_mismatch (never success)', () async {
      // The sim accepts but the aircraft manages the value itself.
      final transport = _RevertingTransport();
      final result = await controls().writeDataref(
        transport,
        'sim/cockpit2/radios/actuators/com1_frequency_hz_833',
        // Write 118000; the aircraft reverts it to 121625.
        118000,
      );
      expect(result, isA<ControlFailure>());
      expect(result.outcome, ControlOutcome.valueMismatch);
      expect((result as ControlFailure).reason, contains('settled at 121625'));
      expect(result.code, 'VALUE_MISMATCH');
    });

    test('writeDataref: a DELAYED write still verifies (stable window '
        'beats one-shot reads)', () async {
      // First read lags (the sim applies the value late), then holds —
      // the single-immediate-read design would have called this a
      // mismatch.
      final transport = _SlowLandingTransport();
      final result = await controls().writeDataref(
        transport,
        'sim/cockpit2/radios/actuators/transponder_code',
        1227,
      );
      expect(result, isA<ControlOk>());
      expect(result.outcome, ControlOutcome.verified);
    });

    test('writeDataref: unreadable read-back is accepted_unverified',
        () async {
      final transport = _BlindReadbackTransport();
      final result = await controls().writeDataref(
        transport,
        'sim/cockpit2/radios/actuators/transponder_code',
        1227,
      );
      expect(result, isA<ControlOk>());
      expect(result.outcome, ControlOutcome.acceptedUnverified);
    });

    test('writeDataref: unknown dataref name fails gracefully', () async {
      final transport = FakeXPlaneTransport();
      final result = await controls().writeDataref(
        transport,
        'sim/cockpit2/no/such/dataref',
        1,
      );
      expect(result, isA<ControlFailure>());
      expect(result.outcome, ControlOutcome.notAvailable);
      expect((result as ControlFailure).reason, contains('not available'));
    });

    test('activateCommand: v1 server refused with clear reason', () async {
      final transport = FakeXPlaneTransport(
        apiVersion: 'v1',
        knownCommands: {'sim/operation/pause': 9},
      );
      final result = await controls().activateCommand(
        transport,
        'sim/operation/pause',
      );
      expect(result, isA<ControlFailure>());
      expect(result.outcome, ControlOutcome.unsupported);
      expect((result as ControlFailure).reason, contains('12.1.4'));
      expect(transport.commands, isEmpty);
    });

    test('activateCommand: any allowlisted-by-user command activates',
        () async {
      final transport = FakeXPlaneTransport(
        knownCommands: {'sim/operation/pause': 9},
      );
      final result = await controls().activateCommand(
        transport,
        'sim/operation/pause',
      );
      // Commands have no read-back — accepted_unverified by design.
      expect(result, isA<ControlOk>());
      expect(result.outcome, ControlOutcome.acceptedUnverified);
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
      num? value,
      num? duration,
    }) async =>
        await _callRaw(server, '/grant', body: {
          'kind': kind,
          'dataref': ?dataref,
          'command': ?command,
          'value': ?value,
          'duration': ?duration,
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
      // 1. Gateway mints the grant at approval time — bound to the exact
      // approved value (the model re-sends the same one).
      final minted = await grant(
        ipc,
        kind: 'write',
        dataref: 'sim/cockpit2/radios/actuators/transponder_code',
        value: 1227,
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
      await grant(ipc, kind: 'write', dataref: 'sim/a/ref', value: 5);
      final res = await call('/write', body: {
        'dataref': 'sim/other/ref', // different target — refused
        'value': 5,
      });
      expect(res['status'], 403);
      expect(transport.writes, isEmpty);
    });

    test('a grant does not authorize a DIFFERENT value (parameter binding)',
        () async {
      transport.known['sim/qnh/ref'] = 30;
      await grant(ipc, kind: 'write', dataref: 'sim/qnh/ref', value: 30.06);
      final res = await call('/write', body: {
        'dataref': 'sim/qnh/ref', // same target, WRONG value — refused
        'value': 31.11,
      });
      expect(res['status'], 403);
      expect(transport.writes, isEmpty);
      // The original grant is still live for the exact approved value —
      // a refused call must NOT have wiped it.
      final ok = await call('/write', body: {
        'dataref': 'sim/qnh/ref',
        'value': 30.06,
      });
      expect(ok['status'], 200);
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
      await grant(roIpc, kind: 'write', dataref: 'sim/x/readonly', value: 1);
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

    test('/write responses carry the structured outcome', () async {
      transport.known['sim/x/ref'] = 1;
      await grant(ipc, kind: 'write', dataref: 'sim/x/ref', value: 5);
      final res = await call('/write', body: {'dataref': 'sim/x/ref', 'value': 5});
      expect(res['status'], 200);
      final json = res['json'] as Map<String, dynamic>;
      expect(json['outcome'], 'verified');
      // A mismatch surfaces outcome + code, not a bare error string.
      final roTransport = _RevertingTransport();
      final roIpc = BridgeIpcServer(
        store: store,
        controlTransport: () => roTransport,
      );
      await roIpc.start();
      addTearDown(roIpc.stop);
      await grant(
        roIpc,
        kind: 'write',
        dataref: 'sim/cockpit2/radios/actuators/com1_frequency_hz_833',
        value: 118000,
      );
      final bad = await _callRaw(
        roIpc,
        '/write',
        body: {
          'dataref': 'sim/cockpit2/radios/actuators/com1_frequency_hz_833',
          'value': 118000,
        },
      );
      expect(bad['status'], 403);
      final badJson = bad['json'] as Map<String, dynamic>;
      expect(badJson['outcome'], 'value_mismatch');
      expect(badJson['code'], 'VALUE_MISMATCH');
    });

    test('a grant minted for one aircraft dies when another loads '
        '(epoch binding)', () async {
      var aircraftEpoch = 3;
      final epochTransport = FakeXPlaneTransport(known: {'sim/x/ref': 1});
      final epochIpc = BridgeIpcServer(
        store: store,
        controlTransport: () => epochTransport,
        epochSource: () => (session: 1, aircraft: aircraftEpoch),
      );
      await epochIpc.start();
      addTearDown(epochIpc.stop);
      // Mint under aircraft epoch 3, consume — fine.
      await grant(epochIpc, kind: 'write', dataref: 'sim/x/ref', value: 5);
      final ok = await _callRaw(
        epochIpc,
        '/write',
        body: {'dataref': 'sim/x/ref', 'value': 5},
      );
      expect(ok['status'], 200);
      // A new flight loads ANOTHER aircraft mid-window — the pending
      // grant must not authorize a write into the new aircraft.
      await grant(epochIpc, kind: 'write', dataref: 'sim/x/ref', value: 6);
      aircraftEpoch = 4;
      final dead = await _callRaw(
        epochIpc,
        '/write',
        body: {'dataref': 'sim/x/ref', 'value': 6},
      );
      expect(dead['status'], 403);
      expect(epochTransport.writes, hasLength(1)); // second never landed
    });

    test('a grant minted on one link dies when the link changes '
        '(session binding)', () async {
      var sessionEpoch = 1;
      final sessionTransport = FakeXPlaneTransport(known: {'sim/x/ref': 1});
      final sessionIpc = BridgeIpcServer(
        store: store,
        controlTransport: () => sessionTransport,
        epochSource: () => (session: sessionEpoch, aircraft: 1),
      );
      await sessionIpc.start();
      addTearDown(sessionIpc.stop);
      await grant(sessionIpc, kind: 'write', dataref: 'sim/x/ref', value: 5);
      // The sim drops and reconnects INSIDE the 60 s TTL — the reconnect
      // presents a NEW link generation; the pre-loss grant must die even
      // though the aircraft epoch is unchanged.
      sessionEpoch = 2;
      final dead = await _callRaw(
        sessionIpc,
        '/write',
        body: {'dataref': 'sim/x/ref', 'value': 5},
      );
      expect(dead['status'], 403);
      expect(sessionTransport.writes, isEmpty);
    });

    test('/state reports the link epochs when a source is wired',
        () async {
      final epochIpc = BridgeIpcServer(
        store: store,
        epochSource: () => (session: 7, aircraft: 2),
      );
      await epochIpc.start();
      addTearDown(epochIpc.stop);
      final res = await _callRaw(epochIpc, '/state');
      expect(res['status'], 200);
      final json = res['json'] as Map<String, dynamic>;
      expect(json['sessionEpoch'], 7);
      expect(json['aircraftEpoch'], 2);
    });

    test('a command grant binds its duration — a different one is refused',
        () async {
      final cmdTransport = FakeXPlaneTransport(
        knownCommands: {'sim/operation/hold_brakes': 9},
      );
      final cmdIpc = BridgeIpcServer(
        store: store,
        controlTransport: () => cmdTransport,
      );
      await cmdIpc.start();
      addTearDown(cmdIpc.stop);
      await grant(
        cmdIpc,
        kind: 'command',
        command: 'sim/operation/hold_brakes',
        duration: 3,
      );
      final wrongDuration = await _callRaw(
        cmdIpc,
        '/command',
        body: {
          'command': 'sim/operation/hold_brakes',
          'duration': 10, // NOT the approved duration — refused
        },
      );
      expect(wrongDuration['status'], 403);
      expect(cmdTransport.commands, isEmpty);
      // The right duration still consumes the live grant.
      final ok = await _callRaw(
        cmdIpc,
        '/command',
        body: {'command': 'sim/operation/hold_brakes', 'duration': 3},
      );
      expect(ok['status'], 200);
      expect(cmdTransport.commands.single.duration, 3);
    });

    test('grant validation: write without value, command without target, '
        'non-finite value, unbounded duration', () async {
      final noValue = await grant(ipc, kind: 'write', dataref: 'sim/x/ref');
      expect(noValue['status'], 400);
      final noTarget = await grant(ipc, kind: 'command');
      expect(noTarget['status'], 400);
      final empty = await _callRaw(ipc, '/grant', body: {
        'kind': 'write',
        'dataref': '',
        'value': 1,
      });
      expect(empty['status'], 400);
      final tooLong = await _callRaw(ipc, '/grant', body: {
        'kind': 'command',
        'command': 'sim/operation/pause',
        'duration': 999,
      });
      expect(tooLong['status'], 400);
    });

    test('/write rejects non-finite values before consuming any grant',
        () async {
      final infTransport = FakeXPlaneTransport(known: {'sim/inf/ref': 1});
      final infIpc = BridgeIpcServer(
        store: store,
        controlTransport: () => infTransport,
      );
      await infIpc.start();
      addTearDown(infIpc.stop);
      await grant(infIpc, kind: 'write', dataref: 'sim/inf/ref', value: 1);
      // jsonEncode refuses Infinity client-side, so the raw wire form of
      // an upstream 1e999 is written by hand — the server must reject it.
      final client = HttpClient();
      try {
        final uri = Uri.parse('http://127.0.0.1:${infIpc.port}/write');
        final req = await client.postUrl(uri);
        req.headers.set('Authorization', 'Bearer ${infIpc.token}');
        req.headers.contentType = ContentType.json;
        req.write('{"dataref": "sim/inf/ref", "value": 1e999}');
        final res = await req.close();
        expect(res.statusCode, 400);
      } finally {
        client.close(force: true);
      }
      // The live grant was NOT consumed — a valid request still works.
      final ok = await _callRaw(
        infIpc,
        '/write',
        body: {'dataref': 'sim/inf/ref', 'value': 1},
      );
      expect(ok['status'], 200);
    });

    test('malformed JSON answers 400; oversized bodies answer 413', () async {
      final client = HttpClient();
      try {
        final uri = Uri.parse('http://127.0.0.1:${ipc.port}/write');
        final req = await client.postUrl(uri);
        req.headers.set('Authorization', 'Bearer ${ipc.token}');
        req.headers.contentType = ContentType.json;
        req.write('{"dataref": "sim/x/ref", '); // truncated JSON
        final res = await req.close();
        expect(res.statusCode, 400);
      } finally {
        client.close(force: true);
      }
      // Oversized body: the server cuts the connection at the 1 MiB cap,
      // so the client either reads the 413 or sees the early close —
      // both prove the server refused to buffer unboundedly.
      Object? cut;
      Map<String, dynamic>? served;
      try {
        served = await _callRaw(ipc, '/write', body: {
          'dataref': 'sim/x/ref',
          'value': 1,
          'filler': 'x' * (1024 * 1024 + 100), // > 1 MiB cap
        });
      } on Object catch (e) {
        cut = e;
      }
      if (cut != null) {
        expect(cut, isA<HttpException>(),
            reason: 'oversized upload must be refused (413 or early cut)');
      } else {
        expect(served?['status'], 413);
      }
    });

    test('clearGrants kills every live grant (link loss)', () async {
      transport.known['sim/x/ref'] = 1;
      await grant(ipc, kind: 'write', dataref: 'sim/x/ref', value: 5);
      ipc.clearGrants();
      final res = await call('/write', body: {'dataref': 'sim/x/ref', 'value': 5});
      expect(res['status'], 403);
      expect(transport.writes, isEmpty);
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

/// Transport whose value lands DELAYED: the first read-back still shows
/// the old value, later reads show the written one — the stability
/// window must still call it verified.
class _SlowLandingTransport extends FakeXPlaneTransport {
  _SlowLandingTransport()
      : super(known: {'sim/cockpit2/radios/actuators/transponder_code': 77});

  var _reads = 0;

  @override
  Future<num?> readValue(int id) async =>
      _reads++ == 0 ? 121625 : super.readValue(id);
}

/// Transport that accepts writes but can never read values back.
class _BlindReadbackTransport extends FakeXPlaneTransport {
  _BlindReadbackTransport()
      : super(known: {'sim/cockpit2/radios/actuators/transponder_code': 77});

  @override
  Future<num?> readValue(int id) async => null;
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
