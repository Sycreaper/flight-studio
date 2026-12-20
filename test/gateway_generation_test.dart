import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flight_studio/data/ai/bundled_node_runtime.dart';
import 'package:flight_studio/data/ai/gateway_generation.dart';

/// Unit tests for the generation lifecycle's filesystem semantics: template
/// detection, key stability, stage/reuse/wipe, installed/active pointers and
/// uninstall containment. The npm-dependent paths are covered by the
/// release-staging CI job.
void main() {
  late Directory tmp;
  late Directory support;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('gateway_gen_test');
    support = Directory('${tmp.path}${Platform.pathSeparator}support')
      ..createSync();
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } on Exception {
      // Best effort.
    }
  });

  GatewayGenerations make() =>
      GatewayGenerations.forTest(support.path, templateBaseDir: tmp.path);

  Directory makeTemplate() {
    final t = Directory('${tmp.path}${Platform.pathSeparator}agent_gateway')
      ..createSync(recursive: true);
    File('${t.path}${Platform.pathSeparator}package.json')
        .writeAsStringSync('{"name":"gateway"}');
    File('${t.path}${Platform.pathSeparator}package-lock.json')
        .writeAsStringSync('{"lockfileVersion":3}');
    Directory('${t.path}${Platform.pathSeparator}dist').createSync();
    File('${t.path}${Platform.pathSeparator}dist'
            '${Platform.pathSeparator}index.js')
        .writeAsStringSync('// entry');
    return t;
  }

  test('resolveTemplate finds a full template from a nested repo layout',
      () async {
    makeTemplate();
    final gens = make();
    final found = await gens.resolveTemplate();
    expect(found, isNotNull);
    expect(found!.path, endsWith('agent_gateway'));
  });

  test('resolveTemplate rejects a template without dist', () async {
    final t = Directory('${tmp.path}${Platform.pathSeparator}agent_gateway')
      ..createSync(recursive: true);
    File('${t.path}${Platform.pathSeparator}package.json')
        .writeAsStringSync('{}');
    File('${t.path}${Platform.pathSeparator}package-lock.json')
        .writeAsStringSync('{}');
    final gens = make();
    expect(await gens.resolveTemplate(), isNull);
  });

  test('computeKey is stable for identical content and changes with content',
      () async {
    final t = makeTemplate();
    final gens = make();
    final key1 = await gens.computeKey(t, _fakeProbe());
    final key2 = await gens.computeKey(t, _fakeProbe());
    expect(key1, key2);

    File('${t.path}${Platform.pathSeparator}package-lock.json')
        .writeAsStringSync('{"lockfileVersion":3,"changed":true}');
    final key3 = await gens.computeKey(t, _fakeProbe());
    expect(key3, isNot(key1));
  });

  test('stageFresh copies template files; reuse keeps verified, wipes broken',
      () async {
    final t = makeTemplate();
    final gens = make();
    final key = await gens.computeKey(t, _fakeProbe());

    final dir = await gens.stageFresh(key);
    expect(File('$dir${Platform.pathSeparator}package.json').existsSync(),
        isTrue);
    expect(
        File('$dir${Platform.pathSeparator}dist'
                '${Platform.pathSeparator}index.js')
            .existsSync(),
        isTrue);

    // Verified (installed.json) generation is reused as-is.
    File('$dir${Platform.pathSeparator}installed.json')
        .writeAsStringSync('{"lettaCode":"0.34.62"}');
    expect(await gens.stageFresh(key), dir);

    // Broken (no installed.json) but present generation is wiped and
    // re-staged — a marker file planted inside must vanish.
    File('$dir${Platform.pathSeparator}installed.json').deleteSync();
    File('$dir${Platform.pathSeparator}interrupted.marker')
        .writeAsStringSync('x');
    final dir2 = await gens.stageFresh(key);
    expect(dir2, dir);
    expect(
        File('$dir${Platform.pathSeparator}interrupted.marker').existsSync(),
        isFalse);
  });

  test('activeGeneration requires installed.json + entry, not just a pointer',
      () async {
    final t = makeTemplate();
    final gens = make();
    final key = await gens.computeKey(t, _fakeProbe());
    final dir = await gens.stageFresh(key);
    expect(await gens.activeGeneration(), isNull); // nothing active yet

    await gens.activate(key);
    // active.json exists but the generation is NOT verified -> still null.
    expect(await gens.activeGeneration(), isNull);

    await gens.markInstalled(
        key: key, genDir: dir, lettaVersion: '0.34.62');
    final active = await gens.activeGeneration();
    expect(active, isNotNull);
    expect(active!.key, key);
    expect(active.lettaCodeVersion, '0.34.62');
    expect(active.entry, endsWith('index.js'));

    // installed.json records the metadata.
    final info = jsonDecode(
        File('$dir${Platform.pathSeparator}installed.json')
            .readAsStringSync()) as Map<String, dynamic>;
    expect(info['lettaCode'], '0.34.62');
    expect(info['key'], key);
  });

  test('removeAll deletes only generations and never anything above it',
      () async {
    final t = makeTemplate();
    final gens = make();
    final key = await gens.computeKey(t, _fakeProbe());
    await gens.stageFresh(key);
    await gens.activate(key);

    await gens.removeAll();
    expect(
        Directory('${support.path}${Platform.pathSeparator}ai-runtime'
                '${Platform.pathSeparator}generations')
            .existsSync(),
        isFalse);
    // The support dir itself survives.
    expect(support.existsSync(), isTrue);
    expect(await gens.activeGeneration(), isNull);
  });
}

BundledNodeProbe _fakeProbe() => BundledNodeProbe(
      status: BundledNodeStatus.ready,
      nodeRoot: 'test-node-root',
      nodeExe: 'test-node-root/node.exe',
      npmCli: 'test-node-root/npm-cli.js',
      nodeVersion: 'v22.24.0',
      npmVersion: '10.9.9',
    );
