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
  ///
  /// Single-flight: concurrent callers share ONE enumeration. The merged
  /// list is built OUTSIDE the live one and swapped in only on success —
  /// a mid-merge failure (datarefs enumerated, commands throw) leaves
  /// the catalog pure static instead of a half-runtime state the reset
  /// guard would then skip (audit PERF-01/02).
  Future<void> mergeRuntime(XPlaneTransport? transport) async {
    if (transport == null) return;
    if (_runtimeMerged) return;
    final inflight = _mergeInFlight;
    if (inflight != null) return inflight;
    final merge = _doMergeRuntime(transport);
    _mergeInFlight = merge;
    try {
      await merge;
    } finally {
      _mergeInFlight = null;
    }
  }

  Future<void>? _mergeInFlight;

  Future<void> _doMergeRuntime(XPlaneTransport transport) async {
    try {
      final runtimeDatarefs = await transport.enumerateDatarefs();
      final runtimeCommands = await transport.enumerateCommands();
      // Build the merged list outside the live one; swap in atomically.
      // Name→position index: one O(N) pass, O(1) per runtime update —
      // the old per-entry indexOf made batch merges O(N×R).
      final merged = _entries.toList();
      final pos = <(CatalogKind, String), int>{};
      for (var i = 0; i < merged.length; i++) {
        pos[(merged[i].kind, merged[i].name)] = i;
      }
      void mergeBatch(
        List<(String, int)> batch,
        CatalogKind kind,
      ) {
        for (final (name, id) in batch) {
          final i = pos[(kind, name)];
          if (i != null) {
            merged[i] = merged[i].copyWith(runtimeId: id);
          } else {
            merged.add(CatalogEntry(
              name: name,
              kind: kind,
              runtimeId: id,
              source: CatalogSource.runtime,
            ));
            pos[(kind, name)] = merged.length - 1;
          }
        }
      }
      mergeBatch(runtimeDatarefs, CatalogKind.dataref);
      mergeBatch(runtimeCommands, CatalogKind.command);
      _entries
        ..clear()
        ..addAll(merged);
      _runtimeMerged = true;
      AppLog.i('bridge-catalog',
          'runtime merged: ${runtimeDatarefs.length} datarefs, '
          '${runtimeCommands.length} commands live');
      notifyListeners();
    } on Exception catch (e) {
      // Enumeration is an optimization for availability scoring — a
      // failure must never break search; the live list was never touched,
      // so static results still serve with zero stale runtime entries.
      AppLog.w('bridge-catalog', 'runtime merge failed: $e');
    }
  }

  /// Resets the runtime layer (sim exited / user disconnected). Static
  /// entries stay loaded; ids die with the session.
  ///
  /// Runtime-only entries are removed FIRST: clearing ids before the
  /// removal pass would relabel them as install entries and leave them
  /// lingering as ghosts (audit PERF-02).
  void resetRuntime() {
    _entries.removeWhere((e) => e.source == CatalogSource.runtime);
    for (var i = 0; i < _entries.length; i++) {
      if (_entries[i].runtimeId != null) {
        _entries[i] = _entries[i].copyWith(
          clearRuntimeId: true,
          source: CatalogSource.install,
        );
      }
    }
    _runtimeMerged = false;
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
