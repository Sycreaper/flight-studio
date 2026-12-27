import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flight_studio/data/ai/bundled_node_runtime.dart';
import 'package:path/path.dart' as p;

/// Pins the helper-routing gate: packaged trees route npm invocations (and
/// the generation smoke verify) through the staged `letta-msix.cjs` helper
/// because npm's cmd.exe grandchildren cannot re-execute a WindowsApps
/// node.exe; the gate must key on the helper BEING PRESENT next to
/// node.exe — not on a path-segment name (a dev folder named
/// "WindowsApps" must not route to a missing helper; a helper-less unpacked
/// layout must stay on the direct path).
void main() {
  test('routes when the helper is staged next to node.exe', () async {
    final dir = await Directory.systemTemp.createTemp('letta_msix_gate');
    addTearDown(() => dir.delete(recursive: true));
    final nodeExe = File(p.join(dir.path, 'node.exe'))..createSync();
    await File(p.join(dir.path, 'letta-msix.cjs')).writeAsString('// helper');
    if (Platform.isWindows) {
      expect(lettaMsixHelperAvailable(nodeExe.path), isTrue);
    }
  });

  test('a WindowsApps-named folder without the helper stays on the direct path',
      () async {
    final dir = await Directory.systemTemp.createTemp('WindowsApps');
    addTearDown(() => dir.delete(recursive: true));
    final nodeExe = File(p.join(dir.path, 'node.exe'))..createSync();
    if (Platform.isWindows) {
      expect(lettaMsixHelperAvailable(nodeExe.path), isFalse);
    }
  });

  test('missing node.exe directory never routes', () {
    final missing = p.join(Directory.systemTemp.path, 'no-such-root', 'node.exe');
    if (Platform.isWindows) {
      expect(lettaMsixHelperAvailable(missing), isFalse);
    }
  });
}
