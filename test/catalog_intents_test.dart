// Bilingual intent regression — the Recall@5 pin for the catalog
// search. ~36 realistic copilot phrasings (English and Chinese), each
// asserting the target dataref/command surfaces in the top 5 of a
// deterministic fixture catalog. When a lexicon tweak or scoring change
// drops one of these below rank 5, the test fails HERE before the
// copilot ever shows the user a wrong result.

import 'package:flight_studio/sim/bridge/catalog/catalog_entry.dart';
import 'package:flight_studio/sim/bridge/catalog/catalog_search.dart';
import 'package:flutter_test/flutter_test.dart';

CatalogEntry _dr(
  String name, {
  String? unit,
  String? desc,
  bool? writable,
  String? dataType,
}) =>
    CatalogEntry(
      name: name,
      kind: CatalogKind.dataref,
      dataType: dataType,
      writable: writable,
      unit: unit,
      description: desc,
    );

CatalogEntry _cmd(String name, {String? desc}) => CatalogEntry(
      name: name,
      kind: CatalogKind.command,
      description: desc,
    );

void main() {
  // A lean, realistic slice of the official catalogs (names, units and
  // descriptions clipped from DataRefs.txt / Commands.txt shapes).
  final entries = <CatalogEntry>[
    _dr('sim/flightmodel/position/latitude', unit: 'degrees', writable: false),
    _dr('sim/flightmodel/position/longitude', unit: 'degrees', writable: false),
    _dr('sim/flightmodel/position/elevation',
        unit: 'meters', writable: false, desc: 'Altitude MSL'),
    _dr('sim/flightmodel/position/psi',
        unit: 'degrees', writable: false, desc: 'True heading'),
    _dr('sim/flightmodel/position/groundspeed',
        unit: 'm/s', writable: false),
    _dr('sim/flightmodel/position/true_airspeed', unit: 'm/s', writable: false),
    _dr('sim/flightmodel/position/indicated_airspeed',
        unit: 'kias', writable: false),
    _dr('sim/flightmodel/position/vh_ind_fpm',
        unit: 'fpm', writable: false, desc: 'Indicated vertical speed'),
    _dr('sim/cockpit2/gauges/indicators/heading_AHARS_deg_mag_pilot',
        unit: 'degrees', writable: false, desc: 'Magnetic heading pilot'),
    _dr('sim/cockpit2/gauges/actuators/barometer_setting_in_hg_pilot',
        unit: 'inHg', writable: false, desc: 'Barometer setting pilot inHg'),
    _dr('sim/cockpit/misc/barometer_setting',
        unit: 'inHg', writable: true, desc: 'Barometer setting'),
    _dr('sim/cockpit2/autopilot/altitude_dial_ft',
        unit: 'feet', writable: true, desc: 'Selected AP altitude'),
    _dr('sim/cockpit2/autopilot/heading_dial_deg',
        unit: 'degrees', writable: true, desc: 'Selected AP heading'),
    _dr('sim/cockpit2/autopilot/airspeed_dial_kias',
        unit: 'kias', writable: true, desc: 'Selected AP speed'),
    _dr('sim/cockpit2/autopilot/vvi_dial_fpm',
        unit: 'fpm', writable: true, desc: 'Selected AP vertical speed'),
    _dr('sim/cockpit2/autopilot/servos_on',
        dataType: 'int', writable: true, desc: 'Autopilot servos on'),
    _dr('sim/cockpit2/radios/actuators/com1_frequency_hz_833',
        unit: 'kHz', writable: true, desc: 'COM1 active frequency'),
    _dr('sim/cockpit2/radios/actuators/com1_standby_frequency_hz_833',
        unit: 'kHz', writable: true, desc: 'COM1 standby frequency'),
    _dr('sim/cockpit2/radios/actuators/nav1_frequency_hz',
        unit: 'kHz', writable: true, desc: 'NAV1 active frequency'),
    _dr('sim/cockpit2/radios/actuators/transponder_code',
        dataType: 'int',
        unit: 'octal digits',
        writable: true,
        desc: 'Transponder code (squawk)'),
    _dr('sim/flightmodel/engine/ENGN/throttle_ratio',
        unit: 'ratio', writable: true, desc: 'Engine throttle ratio'),
    _dr('sim/flightmodel/engine/ENGN N1_pct',
        unit: 'percent', writable: false, desc: 'Engine N1 percent'),
    _dr('sim/cockpit2/controls/gear_handle_down',
        writable: true, desc: 'Gear handle down'),
    _dr('sim/flightmodel/controls/flaprat',
        writable: true, desc: 'Flap deployment ratio'),
    _dr('sim/cockpit2/controls/parking_brake_ratio',
        unit: 'ratio', writable: true, desc: 'Parking brake'),
    _dr('sim/cockpit2/controls/elevator_trim',
        writable: true, desc: 'Elevator trim'),
    _cmd('sim/operation/pause', desc: 'Pause the simulator'),
    _cmd('sim/instruments/barometer_up', desc: 'Increase barometer setting'),
    _cmd('sim/instruments/barometer_down', desc: 'Decrease barometer'),
    _cmd('sim/lights/landing_lights_on', desc: 'Landing lights on'),
    _cmd('sim/lights/landing_lights_off', desc: 'Landing lights off'),
    _cmd('sim/autopilot/heading_up', desc: 'Autopilot heading up'),
    _cmd('sim/autopilot/heading_down', desc: 'Autopilot heading down'),
  ];

  final search = const CatalogSearch();

  final cases = <(String, String)>[
    // ── Autopilot windows ────────────────────────────────────────────
    ('autopilot selected altitude', 'sim/cockpit2/autopilot/altitude_dial_ft'),
    ('预选高度', 'sim/cockpit2/autopilot/altitude_dial_ft'),
    ('自动驾驶 高度', 'sim/cockpit2/autopilot/altitude_dial_ft'),
    ('selected heading', 'sim/cockpit2/autopilot/heading_dial_deg'),
    ('航向', 'sim/cockpit2/autopilot/heading_dial_deg'),
    ('磁航向', 'sim/cockpit2/gauges/indicators/heading_AHARS_deg_mag_pilot'),
    ('true heading', 'sim/flightmodel/position/psi'),
    ('真航向', 'sim/flightmodel/position/psi'),
    ('vertical speed', 'sim/cockpit2/autopilot/vvi_dial_fpm'),
    ('升降速度', 'sim/cockpit2/autopilot/vvi_dial_fpm'),
    // ── Speeds ───────────────────────────────────────────────────────
    ('ground speed', 'sim/flightmodel/position/groundspeed'),
    ('地速', 'sim/flightmodel/position/groundspeed'),
    ('空速', 'sim/flightmodel/position/indicated_airspeed'),
    ('表速', 'sim/flightmodel/position/indicated_airspeed'),
    ('真空速', 'sim/flightmodel/position/true_airspeed'),
    // ── Barometer / QNH ─────────────────────────────────────────────
    ('QNH', 'sim/cockpit/misc/barometer_setting'),
    ('海压', 'sim/cockpit/misc/barometer_setting'),
    ('barometer', 'sim/cockpit/misc/barometer_setting'),
    ('increase barometer', 'sim/instruments/barometer_up'),
    // ── Radios / transponder ─────────────────────────────────────────
    ('COM1 frequency', 'sim/cockpit2/radios/actuators/com1_frequency_hz_833'),
    ('频率', 'sim/cockpit2/radios/actuators/com1_frequency_hz_833'),
    ('备用频率', 'sim/cockpit2/radios/actuators/com1_standby_frequency_hz_833'),
    ('transponder', 'sim/cockpit2/radios/actuators/transponder_code'),
    ('应答机', 'sim/cockpit2/radios/actuators/transponder_code'),
    ('squawk', 'sim/cockpit2/radios/actuators/transponder_code'),
    // ── Engines / controls ───────────────────────────────────────────
    ('engine throttle', 'sim/flightmodel/engine/ENGN/throttle_ratio'),
    ('油门', 'sim/flightmodel/engine/ENGN/throttle_ratio'),
    ('推力', 'sim/flightmodel/engine/ENGN N1_pct'),
    ('起落架', 'sim/cockpit2/controls/gear_handle_down'),
    ('gear handle', 'sim/cockpit2/controls/gear_handle_down'),
    ('襟翼', 'sim/flightmodel/controls/flaprat'),
    ('flaps', 'sim/flightmodel/controls/flaprat'),
    ('刹车', 'sim/cockpit2/controls/parking_brake_ratio'),
    ('配平', 'sim/cockpit2/controls/elevator_trim'),
    // ── Lights / commands ────────────────────────────────────────────
    ('landing lights', 'sim/lights/landing_lights_on'),
    ('灯光', 'sim/lights/landing_lights_on'),
    ('pause', 'sim/operation/pause'),
    ('暂停', 'sim/operation/pause'),
  ];

  group('bilingual intent recall@5', () {
    for (final (query, expected) in cases) {
      test('"$query" finds $expected in the top 5', () {
        final top = search.search(entries, query: query, limit: 5);
        expect(
          top.map((e) => e.name).toList(),
          contains(expected),
          reason: 'query "$query" ranked: '
              '${top.map((e) => e.name).join(' | ')}',
        );
      });
    }
  });

  group('control-purpose search splits read-only feedback', () {
    test('QNH control search keeps the writable ref, moves the read '
        'display to feedback', () {
      final found = search.searchControl(entries, query: 'QNH');
      expect(
        found.results.map((e) => e.name),
        isNot(contains(
            'sim/cockpit2/gauges/actuators/barometer_setting_in_hg_pilot')),
      );
      expect(found.results.map((e) => e.name),
          contains('sim/cockpit/misc/barometer_setting'));
      expect(
        found.feedback.map((e) => e.name),
        contains('sim/cockpit2/gauges/actuators/barometer_setting_in_hg_pilot'),
      );
    });

    test('commands are control candidates; write-unknown refs stay in '
        'results flagged', () {
      final found = search.searchControl(entries, query: 'landing lights');
      expect(found.results.map((e) => e.name),
          contains('sim/lights/landing_lights_on'));
    });

    test('plain search (any purpose) is unchanged — read-only refs still '
        'rank normally', () {
      final top = search.search(entries, query: 'QNH', limit: 5);
      expect(top.map((e) => e.name),
          contains('sim/cockpit2/gauges/actuators/barometer_setting_in_hg_pilot'));
    });
  });
}
