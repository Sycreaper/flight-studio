import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/logging/app_log.dart';
import '../../xplane/xplane_web_client.dart';
import 'catalog_entry.dart';
import 'catalog_parser.dart';
import 'catalog_search.dart';

/// The Bridge's Capability Catalog — the ONE searchable inventory of
/// datarefs and commands, merged from:
/// 1. the install's official DataRefs.txt / Commands.txt (static
///    metadata: type, writability, unit, description) — loaded once per
///    app start from [GatewayProcess.catalogPaths];
/// 2. the sim's runtime Web API enumeration (what THIS session actually
///    registered, incl. third-party aircraft datarefs) — fetched
///    lazily on the first available-scoped search and merged by name.
///
/// Lives in the app process (Bridge side); the MCP tools reach it via
/// the IPC endpoints, so the catalog is never re-parsed per tool call.
class CatalogService extends ChangeNotifier {
  CatalogService._();

  static final CatalogService instance = CatalogService._();

  final List<CatalogEntry> _entries = [];
  final CatalogSearch _search = const CatalogSearch();
  bool _loaded = false;
  bool _runtimeMerged = false;

  /// Static catalogs loaded (DataRefs.txt + Commands.txt parsed).
  bool get loaded => _loaded;

  /// Runtime enumeration merged (session-scoped; reset on reconnect).
  bool get runtimeMerged => _runtimeMerged;

  /// Total catalog size (static + runtime-only entries).
  int get size => _entries.length;

  /// Loads the install catalogs from [datarefsPath]/[commandsPath]
  /// (official tab/spacing formats — see CatalogParser). Idempotent;
  /// a missing file contributes nothing.
  Future<void> load({
    required String datarefsPath,
    String? commandsPath,
  }) async {
    if (_loaded) return;
    final datarefs =
        await parseCatalogFile(datarefsPath, CatalogKind.dataref);
    final commands = commandsPath == null
        ? const <CatalogEntry>[]
        : await parseCatalogFile(commandsPath, CatalogKind.command);
    _entries
      ..clear()
      ..addAll(datarefs)
      ..addAll(commands);
    _loaded = _entries.isNotEmpty;
    _runtimeMerged = false;
    AppLog.i('bridge-catalog',
        'loaded ${datarefs.length} datarefs, ${commands.length} commands');
    notifyListeners();
  }

  /// Merges the session's runtime enumeration (via the live transport):
  /// every registered dataref/command id joins the catalog by name —
  /// third-party aircraft entries that exist only at runtime get added
  /// with the information the API provides (name + id, no unit/desc).
  /// No-op when no transport (sim not connected) — callers treat the
  /// static catalog as the whole world then.
  Future<void> mergeRuntime(XPlaneTransport? transport) async {
    if (transport == null) return;
    if (_runtimeMerged) return;
    try {
      final runtimeDatarefs = await transport.enumerateDatarefs();
      final byName = {
        for (final e in _entries)
          if (e.kind == CatalogKind.dataref) e.name: e,
      };
      for (final (name, id) in runtimeDatarefs) {
        final existing = byName[name];
        if (existing != null) {
          final i = _entries.indexOf(existing);
          _entries[i] = existing.copyWith(runtimeId: id);
        } else {
          _entries.add(CatalogEntry(
            name: name,
            kind: CatalogKind.dataref,
            runtimeId: id,
            source: CatalogSource.runtime,
          ));
        }
      }
      // Commands (v2+ only).
      final runtimeCommands = await transport.enumerateCommands();
      final cmdByName = {
        for (final e in _entries)
          if (e.kind == CatalogKind.command) e.name: e,
      };
      for (final (name, id) in runtimeCommands) {
        final existing = cmdByName[name];
        if (existing != null) {
          final i = _entries.indexOf(existing);
          _entries[i] = existing.copyWith(runtimeId: id);
        } else {
          _entries.add(CatalogEntry(
            name: name,
            kind: CatalogKind.command,
            runtimeId: id,
            source: CatalogSource.runtime,
          ));
        }
      }
      _runtimeMerged = true;
      AppLog.i('bridge-catalog',
          'runtime merged: ${runtimeDatarefs.length} datarefs, '
          '${runtimeCommands.length} commands live');
      notifyListeners();
    } on Exception catch (e) {
      // Enumeration is an optimization for availability scoring — a
      // failure must never break search; static results still serve.
      AppLog.w('bridge-catalog', 'runtime merge failed: $e');
    }
  }

  /// Resets the runtime layer (sim exited / user disconnected). Static
  /// entries stay loaded; ids die with the session.
  void resetRuntime() {
    if (!_runtimeMerged) return;
    _runtimeMerged = false;
    for (var i = 0; i < _entries.length; i++) {
      if (_entries[i].runtimeId != null) {
        _entries[i] = _entries[i].copyWith(
          clearRuntimeId: true,
          source: CatalogSource.install,
        );
      }
    }
    _entries.removeWhere((e) => e.source == CatalogSource.runtime);
    notifyListeners();
  }

  /// Keyword search (see [CatalogSearch]). [availableOnly] triggers the
  /// runtime merge first when the transport is live.
  Future<List<CatalogEntry>> search(
    String query, {
    CatalogKind? kind,
    bool availableOnly = false,
    int limit = 8,
    XPlaneTransport? transport,
  }) async {
    if (!_loaded) return const [];
    if (availableOnly && !_runtimeMerged) {
      await mergeRuntime(transport);
    }
    return _search.search(
      _entries,
      query: query,
      kind: kind,
      availableOnly: availableOnly,
      limit: limit,
    );
  }

  /// CONTROL-purpose search (see [CatalogSearch.searchControl]):
  /// commands + not-documented-read-only datarefs as write candidates;
  /// documented read-only matches split into the feedback list.
  Future<({List<CatalogEntry> results, List<CatalogEntry> feedback})>
      searchControl(
    String query, {
    bool availableOnly = false,
    int limit = 8,
    XPlaneTransport? transport,
  }) async {
    if (!_loaded) {
      return (
        results: const <CatalogEntry>[],
        feedback: const <CatalogEntry>[],
      );
    }
    if (availableOnly && !_runtimeMerged) {
      await mergeRuntime(transport);
    }
    return _search.searchControl(
      _entries,
      query: query,
      availableOnly: availableOnly,
      limit: limit,
    );
  }

  /// Full metadata for one exact name (null when unknown).
  CatalogEntry? describe(String name, {CatalogKind? kind}) {
    for (final e in _entries) {
      if (e.name == name && (kind == null || e.kind == kind)) return e;
    }
    return null;
  }

  /// Near-miss suggestions for an unknown name (sim_read errors).
  List<CatalogEntry> suggest(String name, {CatalogKind? kind, int limit = 3}) =>
      _loaded
          ? _search.suggest(
              _entries,
              name,
              kind: kind ?? CatalogKind.dataref,
              limit: limit,
            )
          : const [];

  /// Test-only: resets everything (tests construct fresh state).
  @visibleForTesting
  void resetForTest() {
    _entries.clear();
    _loaded = false;
    _runtimeMerged = false;
  }

  /// Test-only: injects prebuilt entries directly.
  @visibleForTesting
  void installForTest(Iterable<CatalogEntry> entries) {
    _entries
      ..clear()
      ..addAll(entries);
    _loaded = true;
    _runtimeMerged = false;
  }
}
