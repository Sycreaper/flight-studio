import 'dart:convert';
import 'dart:io';

import 'catalog_entry.dart';

/// Parsers for the official install catalogs (format verified against
/// the local X-Plane 12.4.3 files):
///
/// - DataRefs.txt: Tab-separated, up to 5 fields per line —
///   `name <TAB> type <TAB> writable(y/n) <TAB> units <TAB> description`.
///   A two-line header (`2 1210 <date>`) precedes the rows; trailing
///   empty fields are legal; blank lines pad the file.
/// - Commands.txt: one command per line — `name` then 2+ spaces then the
///   description (name column is padded to a fixed width, and the
///   description itself may contain single spaces).
///
/// Pure functions over file CONTENT (not paths) so tests feed synthetic
/// strings; CRLF / BOM tolerant.
class CatalogParser {
  const CatalogParser();

  /// Parses DataRefs.txt content into dataref entries.
  List<CatalogEntry> parseDatarefs(String content) {
    final out = <CatalogEntry>[];
    final lines = _lines(content);
    for (final line in lines) {
      if (line.isEmpty) continue;
      // Header rows start with the format version ("2 1210 …") — a bare
      // digit, never a dataref path.
      if (RegExp(r'^\d+\s').hasMatch(line)) continue;
      final fields = line.split('\t');
      final name = fields.isNotEmpty ? fields[0].trim() : '';
      if (!name.startsWith('sim/')) continue;
      out.add(CatalogEntry(
        name: name,
        kind: CatalogKind.dataref,
        dataType: fields.length > 1 ? _nullIfEmpty(fields[1]) : null,
        writable: fields.length > 2 ? _writable(fields[2]) : null,
        unit: fields.length > 3 ? _nullIfEmpty(fields[3]) : null,
        description: fields.length > 4 ? _nullIfEmpty(fields[4]) : null,
        source: CatalogSource.install,
      ));
    }
    return out;
  }

  /// Parses Commands.txt content into command entries.
  List<CatalogEntry> parseCommands(String content) {
    final out = <CatalogEntry>[];
    final lines = _lines(content);
    for (final line in lines) {
      if (line.isEmpty) continue;
      // name + at least two spaces + description; the id `0` placeholder
      // row (`sim/none/none`) is skipped by name relevance, not here.
      final match =
          RegExp(r'^(sim/\S+?)\s{2,}(.*)$').firstMatch(line);
      if (match == null) continue;
      out.add(CatalogEntry(
        name: match.group(1)!,
        kind: CatalogKind.command,
        description: _nullIfEmpty(match.group(2) ?? ''),
        source: CatalogSource.install,
      ));
    }
    return out;
  }

  // ── helpers ──────────────────────────────────────────────────────────

  static List<String> _lines(String content) {
    var text = content;
    if (text.startsWith('﻿')) text = text.substring(1);
    return text.split(RegExp(r'\r?\n'));
  }

  static String? _nullIfEmpty(String s) {
    final t = s.trim();
    return t.isEmpty ? null : t;
  }

  static bool? _writable(String s) {
    switch (s.trim().toLowerCase()) {
      case 'y':
        return true;
      case 'n':
        return false;
      default:
        return null;
    }
  }
}

/// Convenience: parse from a file on disk (best-effort; missing file
/// yields an empty list).
Future<List<CatalogEntry>> parseCatalogFile(
  String path,
  CatalogKind kind,
) async {
  try {
    final file = File(path);
    if (!await file.exists()) return const [];
    final content = await file.readAsString(encoding: utf8);
    return const CatalogParser().parse(
      content: content,
      kind: kind,
    );
  } on Exception {
    return const [];
  }
}

extension CatalogParserKind on CatalogParser {
  List<CatalogEntry> parse({
    required String content,
    required CatalogKind kind,
  }) =>
      kind == CatalogKind.dataref
          ? parseDatarefs(content)
          : parseCommands(content);
}
