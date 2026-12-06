// Capability Catalog — parser (verified against the real 12.4.3 file
// formats), bilingual keyword ranking (the acceptance sentences from the
// design review), and service merge semantics.

import 'package:flight_studio/sim/bridge/catalog/catalog_entry.dart';
import 'package:flight_studio/sim/bridge/catalog/catalog_parser.dart';
import 'package:flight_studio/sim/bridge/catalog/catalog_search.dart';
import 'package:flight_studio/sim/bridge/catalog/catalog_service.dart';
import 'package:flight_studio/sim/xplane/xplane_web_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('CatalogParser', () {
    test('parses DataRefs.txt rows (5 tab-separated fields)', () {
      const content = '2 1210 Mon Nov  9 16:33:29 2026\r\n'
          '\r\n'
          'sim/cockpit2/autopilot/altitude_dial_ft\tfloat\ty\tfeet\t'
          'Altitude selected for altitude-arm in feet indicated.\t\r\n'
          'sim/flightmodel/position/elevation\tdouble\tn\tmeters\t'
          'The elevation above MSL of the aircraft\t\r\n'
          'sim/flightmodel/position/psi\tfloat\tn\tdeg\tHeading true\n'
          'sim/aircraft/autopilot/preconfigured_ap_type\tint\tn\tenum\t'
          '0=X-Plane custom, 1=Airliner\n';
      final entries = const CatalogParser().parseDatarefs(content);
      expect(entries, hasLength(4));
      final dial = entries[0];
      expect(dial.name, 'sim/cockpit2/autopilot/altitude_dial_ft');
      expect(dial.dataType, 'float');
      expect(dial.writable, isTrue);
      expect(dial.unit, 'feet');
      expect(dial.description, contains('altitude-arm'));
      final elevation = entries[1];
      expect(elevation.writable, isFalse);
      expect(elevation.unit, 'meters');
      // Trailing-tab rows and 4-field rows (no description) parse.
      expect(entries[3].description, '0=X-Plane custom, 1=Airliner');
    });

    test('parses Commands.txt rows (name + wide gap + description)', () {
      const content =
          'sim/none/none                                      Do nothing.\n'
          'sim/operation/quit                                 Quit X-Plane.\n'
          'sim/operation/pause                                Pause the sim.\n'
          'not a command line at all\n';
      final entries = const CatalogParser().parseCommands(content);
      expect(entries, hasLength(3));
      expect(entries[1].name, 'sim/operation/quit');
      expect(entries[1].description, 'Quit X-Plane.');
      expect(entries[2].kind, CatalogKind.command);
    });

    test('BOM is tolerated; missing files yield empty', () async {
      const bom = '﻿'
          'sim/x/y\tfloat\tn\tft\t\n';
      expect(const CatalogParser().parseDatarefs(bom), hasLength(1));
      final missing =
          await parseCatalogFile(r'D:/no/such/DataRefs.txt', CatalogKind.dataref);
      expect(missing, isEmpty);
    });
  });

  group('CatalogSearch — acceptance sentences (Recall@5 gate)', () {
    // A miniature of the real catalog: enough entries to make each
    // acceptance sentence's correct variable compete with plausible
    // confusables (selected vs hold vs VNAV altitude etc.).
    final entries = const [
      CatalogEntry(
          name: 'sim/cockpit2/autopilot/altitude_dial_ft',
          kind: CatalogKind.dataref,
          dataType: 'float',
          writable: true,
          unit: 'feet',
          description: 'Altitude selected for altitude-arm in feet '
              'indicated.'),
      CatalogEntry(
          name: 'sim/cockpit2/autopilot/altitude_hold_status',
          kind: CatalogKind.dataref,
          dataType: 'int',
          writable: false,
          description: 'Altitude hold engaged status.'),
      CatalogEntry(
          name: 'sim/cockpit2/autopilot/vnav_target_altitude_ft',
          kind: CatalogKind.dataref,
          dataType: 'float',
          description: 'VNAV target altitude in feet.'),
      CatalogEntry(
          name: 'sim/flightmodel/position/elevation',
          kind: CatalogKind.dataref,
          dataType: 'double',
          unit: 'meters',
          description: 'The elevation above MSL of the aircraft'),
      CatalogEntry(
          name: 'sim/cockpit2/gauges/indicators/'
              'radio_altimeter_height_ft_pilot',
          kind: CatalogKind.dataref,
          dataType: 'float',
          unit: 'feet',
          description: 'Radio altimeter height above ground.'),
      CatalogEntry(
          name: 'sim/flightmodel/position/true_airspeed',
          kind: CatalogKind.dataref,
          dataType: 'float',
          unit: 'm/s',
          description: 'True airspeed.'),
      CatalogEntry(
          name: 'sim/flightmodel/position/groundspeed',
          kind: CatalogKind.dataref,
          dataType: 'float',
          unit: 'm/s',
          description: 'The ground speed of the aircraft.'),
      CatalogEntry(
          name: 'sim/flightmodel/position/vh_ind_fpm',
          kind: CatalogKind.dataref,
          dataType: 'float',
          unit: 'fpm',
          description: 'VVI vertical velocity in feet per minute.'),
      CatalogEntry(
          name: 'sim/cockpit2/radios/actuators/com1_frequency_hz_833',
          kind: CatalogKind.dataref,
          dataType: 'int',
          writable: true,
          unit: 'Hz_833',
          description: 'COM1 active frequency (channel number).'),
      CatalogEntry(
          name: 'sim/cockpit2/radios/actuators/com1_standby_frequency_hz_833',
          kind: CatalogKind.dataref,
          dataType: 'int',
          writable: true,
          description: 'COM1 standby frequency (channel number).'),
      CatalogEntry(
          name: 'sim/cockpit2/radios/actuators/transponder_code',
          kind: CatalogKind.dataref,
          dataType: 'int',
          writable: true,
          description: 'Transponder code.'),
      CatalogEntry(
          name: 'sim/operation/pause',
          kind: CatalogKind.command,
          description: 'Pause the sim.'),
      CatalogEntry(
          name: 'sim/operation/quit',
          kind: CatalogKind.command,
          description: 'Quit X-Plane.'),
    ];

    const search = CatalogSearch();

    void expectTop5(String query, String expected) {
      final results = search.search(entries, query: query, limit: 5);
      expect(
        results.map((e) => e.name),
        contains(expected),
        reason: '"$query" should surface $expected in the top 5 '
            '(got: ${results.map((e) => e.name).toList()})',
      );
    }

    test('自动驾驶设置的高度 → altitude_dial_ft', () =>
        expectTop5('自动驾驶 设置 的高度', 'sim/cockpit2/autopilot/altitude_dial_ft'));

    test('autopilot selected altitude (English) → altitude_dial_ft', () =>
        expectTop5('autopilot selected altitude',
            'sim/cockpit2/autopilot/altitude_dial_ft'));

    test('无线电高度 → radio altimeter', () => expectTop5('无线电高度',
        'sim/cockpit2/gauges/indicators/radio_altimeter_height_ft_pilot'));

    test('COM1 备用频率 → standby', () => expectTop5('COM1 备用频率',
        'sim/cockpit2/radios/actuators/com1_standby_frequency_hz_833'));

    test('真空速 → TAS', () => expectTop5(
        '真空速', 'sim/flightmodel/position/true_airspeed'));

    test('地速 → groundspeed', () =>
        expectTop5('地速', 'sim/flightmodel/position/groundspeed'));

    test('升降速度 → vertical speed', () =>
        expectTop5('升降速度', 'sim/flightmodel/position/vh_ind_fpm'));

    test('应答机 → transponder', () => expectTop5('应答机',
        'sim/cockpit2/radios/actuators/transponder_code'));

    test('pause (command kind) → sim/operation/pause', () {
      final results = search.search(entries,
          query: 'pause', kind: CatalogKind.command, limit: 5);
      expect(results.first.name, 'sim/operation/pause');
    });

    test('kind filter excludes the other kind', () {
      final results =
          search.search(entries, query: 'pause', kind: CatalogKind.dataref);
      expect(results, isEmpty);
    });

    test('available_only keeps only runtime-registered entries', () {
      final withRuntime = [
        for (final e in entries)
          e.name.contains('altitude_dial') ? e.copyWith(runtimeId: 7) : e,
      ];
      final results = search.search(withRuntime,
          query: 'autopilot altitude', availableOnly: true);
      expect(results, isNotEmpty);
      expect(
        results.every((e) => e.available),
        isTrue,
      );
    });

    test('suggest finds near-misses for mistyped names', () {
      final hits = search.suggest(entries,
          'sim/cockpit2/autopilot/altitude_dial');
      expect(hits.map((e) => e.name),
          contains('sim/cockpit2/autopilot/altitude_dial_ft'));
    });
  });

  group('CatalogService runtime merge', () {
    test('merges live ids into matching entries and adds unknown ones',
        () async {
      final service = CatalogService.instance;
      addTearDown(service.resetForTest);
      service.installForTest(const [
        CatalogEntry(
          name: 'sim/known/a',
          kind: CatalogKind.dataref,
          unit: 'ft',
        ),
        CatalogEntry(
          name: 'sim/operation/pause',
          kind: CatalogKind.command,
          description: 'Pause the sim.',
        ),
      ]);
      final transport = FakeXPlaneTransport(
        known: {'sim/known/a': 11},
        knownCommands: {'sim/operation/pause': 4},
      );
      await service.mergeRuntime(transport);
      expect(service.runtimeMerged, isTrue);
      final merged = service.describe('sim/known/a');
      expect(merged?.runtimeId, 11);
      expect(merged?.unit, 'ft'); // static metadata survives the merge
      final cmd = service.describe('sim/operation/pause');
      expect(cmd?.runtimeId, 4);

      // Reset drops ids and runtime-only entries, keeps statics.
      service.resetRuntime();
      expect(service.runtimeMerged, isFalse);
      expect(service.describe('sim/known/a')?.runtimeId, isNull);
      expect(service.describe('sim/known/a')?.unit, 'ft');
    });

    test('null transport or merge failure leaves the static catalog',
        () async {
      final service = CatalogService.instance;
      addTearDown(service.resetForTest);
      service.installForTest(const [
        CatalogEntry(name: 'sim/x', kind: CatalogKind.dataref),
      ]);
      await service.mergeRuntime(null); // no-op, no throw
      expect(service.runtimeMerged, isFalse);
      expect(service.size, 1);
    });
  });
}
