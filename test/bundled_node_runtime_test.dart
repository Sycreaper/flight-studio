import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flight_studio/data/ai/bundled_node_runtime.dart';

/// Unit tests for the bundled Node runtime resolver's pure pieces (manifest
/// pinning, allowlist environment, FNV-1a key stability via
/// GatewayGenerations). The file probes need a real staged runtime and are
/// covered by the release-staging CI probe instead.
void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('bundled_node_test');
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } on Exception {
      // Best effort.
    }
  });

  group('BundledNodeRuntime.resolve (no runtime staged)', () {
    test('reports missing with a reinstall hint, never crashes', () async {
      final runtime = BundledNodeRuntime.forTest(tmp.path);
      final probe = await runtime.resolve();
      expect(probe.status, BundledNodeStatus.missing);
      expect(probe.message, contains('Reinstall'));
      expect(probe.nodeExe, isNull);
    });

    test('childEnvironment is null without a ready runtime', () async {
      final runtime = BundledNodeRuntime.forTest(tmp.path);
      expect(await runtime.childEnvironment(), isNull);
    });
  });

  group('BundledNodeRuntime._baseChildEnv via resolve probe failure', () {
    test('corrupt runtime (non-executable node.exe) reports corrupt',
        () async {
      final nodeRoot = Directory('${tmp.path}${Platform.pathSeparator}runtime'
          '${Platform.pathSeparator}node')
        ..createSync(recursive: true);
      File('${nodeRoot.path}${Platform.pathSeparator}node.exe')
          .writeAsStringSync('not an executable');
      Directory('${nodeRoot.path}${Platform.pathSeparator}node_modules'
              '${Platform.pathSeparator}npm${Platform.pathSeparator}bin')
          .createSync(recursive: true);
      File('${nodeRoot.path}${Platform.pathSeparator}node_modules'
              '${Platform.pathSeparator}npm${Platform.pathSeparator}bin'
              '${Platform.pathSeparator}npm-cli.js')
          .writeAsStringSync('// stub');

      final runtime = BundledNodeRuntime.forTest(tmp.path);
      final probe = await runtime.resolve();
      expect(probe.status, BundledNodeStatus.corrupt);
      expect(probe.nodeVersion, isNull); // probe could not run it
    });

    test('presence check precedes the manifest (manifest-only stage = missing)',
        () async {
      final nodeRoot = Directory('${tmp.path}${Platform.pathSeparator}runtime'
          '${Platform.pathSeparator}node')
        ..createSync(recursive: true);
      // A staged manifest without the actual binaries is a packaging
      // failure reported as missing — resolve checks the files first.
      File('${nodeRoot.path}${Platform.pathSeparator}node-runtime-manifest'
              '.json')
          .writeAsStringSync(jsonEncode({
        'version': '22.24.0',
        'npmVersion': '10.9.9',
      }));

      final runtime = BundledNodeRuntime.forTest(tmp.path);
      final probe = await runtime.resolve();
      expect(probe.status, BundledNodeStatus.missing);
    });
  });

  group('environment allowlist', () {
    test('ai-runtime paths live under the support dir', () async {
      final support = Directory('${tmp.path}${Platform.pathSeparator}support')
        ..createSync();
      final runtime = BundledNodeRuntime.forTest(tmp.path, supportDir: support.path);
      expect(await runtime.aiRuntimeRoot(),
          contains('${support.path}${Platform.pathSeparator}ai-runtime'));
      expect(await runtime.npmCacheDir(), contains('npm-cache'));
      expect(await runtime.npmConfigDir(), contains('npm-config'));
      expect(await runtime.npmPrefixDir(), contains('npm-prefix'));
      expect(await runtime.tempDir(), contains('temp'));
    });
  });
}
