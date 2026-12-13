// GatewayProcess.findCatalogPaths — the seam behind the boot-order bug:
// the Bridge's catalog load at app start MUST NOT depend on the
// per-spawn `catalogPaths` cache (only filled when the first chat
// message spawns the gateway). These tests pin the standalone resolver.

import 'dart:io';

import 'package:flight_studio/data/ai/gateway_process.dart';
import 'package:flight_studio/data/settings/simulator_install.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

void main() {
  Directory? tmp;

  setUp(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    tmp = Directory.systemTemp.createTempSync('catalog_paths_test');
  });

  tearDown(() {
    tmp?.deleteSync(recursive: true);
  });

  /// Persists one X-Plane install rooted at [root] with optional fake
  /// catalog files.
  Future<void> setInstall(
    Directory root, {
    bool withDatarefs = true,
    bool withCommands = true,
  }) async {
    // p.join everywhere, mirroring the resolver: backslash literals in
    // the old version created directory names containing '\' on Linux
    // and the resolver's own join never found the files (CI-only
    // failure — Windows accepts '\' as a separator, so it passed there).
    final plugins = Directory(p.join(root.path, 'Resources', 'plugins'))
      ..createSync(recursive: true);
    if (withDatarefs) {
      File(p.join(plugins.path, 'DataRefs.txt')).writeAsStringSync(
        'sim/cockpit/misc/barometer_setting\tfloat\ty\t???\tsetting\n',
      );
    }
    if (withCommands) {
      File(p.join(plugins.path, 'Commands.txt'))
          .writeAsStringSync('sim/operation/pause  Pause.\n');
    }
    final install = SimulatorInstall(
      id: 'sim-1',
      type: SimulatorType.xplane12,
      path: root.path,
    );
    await SharedPreferencesAsync()
        .setString('simulators.list', SimulatorInstall.encodeList([install]));
  }

  test('resolves both catalog paths for a configured install', () async {
    final root = tmp!;
    await setInstall(root);
    final paths = await GatewayProcess.findCatalogPaths();
    expect(paths, isNotNull);
    expect(paths!.datarefsPath, endsWith('DataRefs.txt'));
    expect(paths.commandsPath, endsWith('Commands.txt'));
  });

  test('returns null when DataRefs.txt is missing (Commands alone)',
      () async {
    final root = tmp!;
    await setInstall(root, withDatarefs: false, withCommands: true);
    expect(await GatewayProcess.findCatalogPaths(), isNull);
  });

  test('Commands.txt optional — datarefs alone still resolve', () async {
    final root = tmp!;
    await setInstall(root, withCommands: false);
    final paths = await GatewayProcess.findCatalogPaths();
    expect(paths, isNotNull);
    expect(paths!.commandsPath, isNull);
  });

  test('returns null with no simulator configured', () async {
    expect(await GatewayProcess.findCatalogPaths(), isNull);
  });

  test('instance cache stays null before any spawn — the documented gap',
      () async {
    // The regression this pins: BridgeService.start() at boot cannot
    // rely on the cache; it must call findCatalogPaths() itself.
    final root = tmp!;
    await setInstall(root);
    expect(GatewayProcess.instance.catalogPaths, isNull);
    expect(await GatewayProcess.findCatalogPaths(), isNotNull);
  });
}
