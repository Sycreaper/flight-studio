// Phase-1 additions — DatarefValue decoding (official response shapes),
// typed array/string reads over the IPC, and the connector's aircraft
// identity read.

import 'dart:convert';
import 'dart:io';

import 'package:flight_studio/data/settings/simulator_install.dart';
import 'package:flight_studio/sim/bridge/bridge_ipc_server.dart';
import 'package:flight_studio/sim/bridge/telemetry_store.dart';
import 'package:flight_studio/sim/xplane/dataref_value.dart';
import 'package:flight_studio/sim/xplane/xplane_connector.dart';
import 'package:flight_studio/sim/xplane/xplane_web_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DatarefValue decoding (official Web API shapes)', () {
    test('scalar → number; array → full list; string → text', () {
      expect(decodeDatarefValue(100), isA<DatarefNumber>());
      expect((decodeDatarefValue(100) as DatarefNumber).value, 100);
      final arr = decodeDatarefValue([80.1, 78.2, 77.3, 76.4]);
      expect(arr, isA<DatarefArray>());
      expect((arr as DatarefArray).values, hasLength(4));
      expect(decodeDatarefValue('Boeing 737-800'), isA<DatarefText>());
      expect((decodeDatarefValue('Boeing 737-800') as DatarefText).text,
          'Boeing 737-800');
    });

    test('asNum compat shim: scalars pass, arrays coerce only when '
        'single-element', () {
      expect(decodeDatarefValue(42)!.asNum, 42);
      expect(decodeDatarefValue([5])!.asNum, 5);
      expect(decodeDatarefValue([1, 2, 3])!.asNum, isNull);
      expect(decodeDatarefValue('text')!.asNum, isNull);
      expect(decodeDatarefValue(null), isNull);
    });

    test('mixed/text arrays join as text', () {
      final v = decodeDatarefValue(['a', 'b']);
      expect(v, isA<DatarefText>());
      expect((v as DatarefText).text, 'ab');
    });

    test('base64 `data` refs decode to text; opaque bytes stay base64',
        () {
      // Official schema: string refs arrive base64-encoded, C-string
      // padded with NUL bytes — "decode it when receiving it".
      final padded =
          base64.encode(utf8.encode('A330-300') + List<int>.filled(9, 0));
      final v = decodeDatarefValue(padded);
      expect(v, isA<DatarefText>());
      expect((v as DatarefText).text, 'A330-300');

      // Binary payloads keep their base64 on the wire.
      final blob = base64.encode([0xFF, 0x00, 0xFE, 0x11]);
      final bytes = decodeDatarefValue(blob);
      expect(bytes, isA<DatarefBytes>());
      expect((bytes as DatarefBytes).base64, blob);

      // Not valid base64 → raw text (defensive fixtures / variants).
      expect(
        (decodeDatarefValue('not base64!') as DatarefText).text,
        'not base64!',
      );
    });
  });

  group('IPC /read with typed values (arrays + strings)', () {
    late TelemetryStore store;
    late FakeXPlaneTransport transport;
    late BridgeIpcServer ipc;

    setUp(() async {
      store = TelemetryStore();
      transport = FakeXPlaneTransport(
        known: {'sim/x/n1': 1, 'sim/x/name': 2},
      );
      transport.storeArray(1, [80.5, 79.1, 78.2, 77.0]);
      transport.storeString(2, 'ToLiss A320neo');
      ipc = BridgeIpcServer(store: store, controlTransport: () => transport);
      await ipc.start();
    });

    tearDown(() async {
      await ipc.stop();
    });

    test('engine array arrives WHOLE; name arrives as string', () async {
      final client = HttpClient();
      try {
        final req = await client.postUrl(
            Uri.parse('http://127.0.0.1:${ipc.port}/read'));
        req.headers.set('Authorization', 'Bearer ${ipc.token}');
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({
          'datarefs': ['sim/x/n1', 'sim/x/name'],
        }));
        final res = await req.close();
        final json = jsonDecode(await res.transform(utf8.decoder).join())
            as Map<String, dynamic>;
        final values = json['values'] as Map<String, dynamic>;
        // Full array on the wire — no more first-element truncation.
        expect(values['sim/x/n1'], [80.5, 79.1, 78.2, 77.0]);
        expect(values['sim/x/name'], 'ToLiss A320neo');
      } finally {
        client.close(force: true);
      }
    });
  });

  group('Aircraft identity', () {
    test('acfname alone is the fallback identity, replayed on the stream',
        () async {
      final transport = FakeXPlaneTransport(
        known: {
          'sim/flightmodel/position/latitude': 101,
          'sim/flightmodel/position/longitude': 102,
          'sim/flightmodel/position/elevation': 103,
          'sim/aircraft/viewer/acfname': 104,
        },
      );
      transport.storeString(104, 'Zibo 737-800X');
      final connector = XPlaneConnector(initialTransport: transport);
      final names = <String>[];
      final sub = connector.telemetry.listen((t) => names.add(
          t.aircraftName ?? '(none)'));
      await connector.connect(SimulatorInstall(
        id: 'x',
        type: SimulatorType.xplane12,
        path: 'D:/X-Plane 12',
      ));
      // First position push: identity read may not have landed yet.
      transport.emit({101: 39.5, 102: 116.4, 103: 8.0});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // Identity read completes asynchronously: a replay with the name.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(connector.aircraftName, 'Zibo 737-800X');
      expect(names, contains('Zibo 737-800X'));
      await sub.cancel();
      await connector.disconnect();
    });

    test('ICAO · tail number wins when all three identity refs answer',
        () async {
      final transport = FakeXPlaneTransport(
        known: {
          'sim/flightmodel/position/latitude': 101,
          'sim/aircraft/viewer/acfname': 104,
          'sim/aircraft/view/acf_ICAO': 105,
          'sim/aircraft/view/acf_tailnum': 106,
        },
      );
      transport.storeString(104, 'Airbus A330-300 Lufthansa');
      transport.storeString(105, 'A330-300');
      transport.storeString(106, 'D-AIKN');
      final connector = XPlaneConnector(initialTransport: transport);
      await connector.connect(SimulatorInstall(
        id: 'x',
        type: SimulatorType.xplane12,
        path: 'D:/X-Plane 12',
      ));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(connector.aircraftName, 'A330-300 · D-AIKN');
      await connector.disconnect();
    });

    test('empty identity parts drop out; the rest still compose', () async {
      final transport = FakeXPlaneTransport(
        known: {
          'sim/flightmodel/position/latitude': 101,
          'sim/aircraft/view/acf_ICAO': 105,
          'sim/aircraft/view/acf_tailnum': 106,
        },
      );
      transport.storeString(105, 'B738');
      transport.storeString(106, ''); // unregistered aircraft
      final connector = XPlaneConnector(initialTransport: transport);
      await connector.connect(SimulatorInstall(
        id: 'x',
        type: SimulatorType.xplane12,
        path: 'D:/X-Plane 12',
      ));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(connector.aircraftName, 'B738');
      await connector.disconnect();
    });

    test('identity strings never join the numeric WS manifest', () async {
      // Regression pin: acfname once sat in the manifest. The official
      // docs state one failed subscription fails the whole batch — a
      // string ref in the numeric set could kill the entire link.
      final transport = FakeXPlaneTransport(
        known: {
          'sim/flightmodel/position/latitude': 101,
          'sim/aircraft/viewer/acfname': 104,
        },
      );
      final connector = XPlaneConnector(initialTransport: transport);
      await connector.connect(SimulatorInstall(
        id: 'x',
        type: SimulatorType.xplane12,
        path: 'D:/X-Plane 12',
      ));
      expect(transport.subscribed, contains(101)); // manifest streams
      expect(transport.subscribed, isNot(contains(104))); // strings don't
      await connector.disconnect();
    });

    test('disconnect clears the identity', () async {
      final transport = FakeXPlaneTransport(
        known: {
          'sim/flightmodel/position/latitude': 101,
          'sim/flightmodel/position/longitude': 102,
          'sim/aircraft/viewer/acfname': 104,
        },
      );
      transport.storeString(104, 'Cessna');
      final connector = XPlaneConnector(initialTransport: transport);
      await connector.connect(SimulatorInstall(
        id: 'x',
        type: SimulatorType.xplane12,
        path: 'D:/X-Plane 12',
      ));
      transport.emit({101: 39.5, 102: 116.4});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await connector.disconnect();
      expect(connector.aircraftName, isNull);
    });
  });
}
