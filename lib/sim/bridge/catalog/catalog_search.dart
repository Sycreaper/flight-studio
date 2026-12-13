import 'catalog_entry.dart';

/// Deterministic keyword search over the Capability Catalog — the
/// program does the retrieval (MSFS-MCP-style plain string matching plus
/// a curated bilingual aviation lexicon), the AI only reads the short
/// result list. No vector store, no embeddings.
///
/// Ranking (initial weights, tunable):
///   100 exact full-name match
///    90 standard-lexicon semantic match (e.g. 高度 → altitude)
///    60 trailing-segment match (…/altitude_dial_ft)
///    30 description keyword match
///   +15 currently registered at runtime (available)
class CatalogSearch {
  const CatalogSearch();

  // ── Bilingual cockpit lexicon ────────────────────────────────────────
  // Curated, cockpit-domain only — the ~80 terms that cover the vast
  // majority of user phrasing. NOT a translation of all 5600 datarefs.
  static const Map<String, List<String>> _lexicon = {
    // Altitudes
    '高度': ['altitude', 'alt'],
    '高度表': ['altimeter'],
    '海拔': ['elevation', 'msl'],
    '预选': ['selected', 'dial', 'preset'],
    '设定': ['selected', 'dial', 'preset'],
    '气压高度': ['barometric', 'altitude'],
    '无线电高度': ['radio_altimeter'],
    // QNH / barometer
    'qnh': ['barometer', 'baro'],
    '海压': ['barometer', 'qnh'],
    // Speeds
    '速度': ['speed'],
    '空速': ['airspeed'],
    '表速': ['indicated_airspeed', 'ias'],
    '真空速': ['true_airspeed', 'tas'],
    '地速': ['groundspeed', 'gs'],
    '升降速度': ['vertical_speed', 'vvi', 'vh'],
    '垂直速度': ['vertical_speed', 'vvi', 'vh'],
    // Attitude / heading
    '航向': ['heading', 'hdg'],
    '磁航向': ['magnetic', 'heading'],
    '真航向': ['true', 'heading'],
    '姿态': ['attitude', 'pitch', 'roll'],
    '俯仰': ['pitch', 'theta'],
    '坡度': ['roll', 'phi', 'bank'],
    '倾斜': ['roll', 'phi', 'bank'],
    // Autopilot
    '自动驾驶': ['autopilot', 'ap'],
    '自动油门': ['autothrottle', 'ats'],
    '自动飞行': ['autopilot', 'ap'],
    // Radios
    '无线电': ['radio', 'com'],
    '频率': ['frequency', 'freq'],
    '备用频率': ['standby'],
    '应答机': ['transponder'],
    'squawk': ['transponder'],
    '导航台': ['nav'],
    // Engines / fuel
    '发动机': ['engine'],
    '引擎': ['engine'],
    '油门': ['throttle'],
    '燃油': ['fuel'],
    '油量': ['fuel', 'quantity'],
    '推力': ['thrust', 'n1'],
    // Position
    '位置': ['position', 'latitude', 'longitude'],
    '纬度': ['latitude'],
    '经度': ['longitude'],
    '坐标': ['latitude', 'longitude', 'position'],
    // Gear / flaps / brakes / lights
    '起落架': ['gear'],
    '襟翼': ['flap'],
    '刹车': ['brake'],
    '灯光': ['lights', 'light'],
    // Time / misc
    '时间': ['time'],
    '重量': ['weight'],
    '配平': ['trim'],
    '暂停': ['pause'],
    // English expansions (kept for exactness of the LLM's queries too)
    'ap': ['autopilot'],
    'vvi': ['vertical_speed', 'vh'],
    'fcu': ['autopilot', 'mcp'],
    'mcp': ['autopilot'],
    'tas': ['true_airspeed'],
    'ias': ['indicated_airspeed'],
    'gs': ['groundspeed'],
    'vs': ['vertical_speed', 'vh'],
  };

  /// Tokenizes a name/query into searchable words: split on `/`, `_`,
  /// SPACES (query words) and camelCase boundaries, plus CJK character
  /// runs (Chinese has no word separators — matching happens through
  /// [expand]'s lexicon, and [expand] additionally segments CJK
  /// compounds against lexicon keys, e.g. 预选高度 → 预选 + 高度).
  static List<String> tokenize(String s) {
    // CJK chars act as their own separators so 拆分 works without a
    // Chinese segmenter: 高度dial → [高度, dial].
    final normalized = s
        .replaceAll('/', '_')
        .replaceAll(' ', '_')
        .replaceAllMapped(
          RegExp(r'([a-z])([A-Z])'),
          (m) => '${m[1]}_${m[2]}',
        )
        .replaceAllMapped(
          RegExp(r'([一-鿿]+)'),
          (m) => '_${m[1]}_',
        );
    return normalized
        .split('_')
        .where((t) => t.isNotEmpty)
        .map((t) => t.toLowerCase())
        .toList();
  }

  /// Expands a query token through the lexicon (both directions: a
  /// Chinese term yields English tokens; an English abbreviation yields
  /// its expansion). A CJK token is ALSO segmented: any lexicon key it
  /// contains contributes its values (Chinese compounds compose —
  /// 预选高度 contains both 预选 and 高度).
  static Set<String> expand(String token) {
    final lower = token.toLowerCase();
    final out = {lower};
    out.addAll(_lexicon[lower] ?? const []);
    final isCjk = RegExp(r'[一-鿿]').hasMatch(token);
    for (final entry in _lexicon.entries) {
      if (entry.value.contains(lower)) {
        out.add(entry.key);
      }
      if (isCjk &&
          entry.key.length >= 2 &&
          token.length > entry.key.length &&
          token.contains(entry.key)) {
        out.addAll(entry.value);
      }
    }
    return out;
  }

  /// Searches [entries] for [query]. Returns up to [limit] entries with
  /// the best match first; [kind] filters; [availableOnly] keeps only
  /// entries the current session registered (requires the runtime
  /// merge to have run).
  List<CatalogEntry> search(
    List<CatalogEntry> entries, {
    required String query,
    CatalogKind? kind,
    bool availableOnly = false,
    int limit = 8,
  }) {
    final qTokens = tokenize(query).expand(expand).toSet();
    if (qTokens.isEmpty) return const [];
    final scored = <(int, CatalogEntry)>[];
    for (final entry in entries) {
      if (kind != null && entry.kind != kind) continue;
      if (availableOnly && !entry.available) continue;
      final score = _score(entry, query, qTokens);
      if (score > 0) scored.add((score, entry));
    }
    scored.sort((a, b) {
      final byScore = b.$1.compareTo(a.$1);
      if (byScore != 0) return byScore;
      return a.$2.name.compareTo(b.$2.name); // stable tie-break
    });
    return [for (final (_, e) in scored.take(limit)) e];
  }

  /// CONTROL-purpose search: the copilot is looking for something to
  /// ACT on. Write candidates are commands + datarefs that are not
  /// DOCUMENTED read-only (unknown writability stays in — it carries
  /// its `writable: null` flag for the caller to judge); known
  /// read-only matches are returned separately as `feedback` — they are
  /// legitimate state/feedback paths, never write targets.
  ({List<CatalogEntry> results, List<CatalogEntry> feedback}) searchControl(
    List<CatalogEntry> entries, {
    required String query,
    bool availableOnly = false,
    int limit = 8,
  }) {
    final qTokens = tokenize(query).expand(expand).toSet();
    if (qTokens.isEmpty) return (results: const [], feedback: const []);
    final control = <(int, CatalogEntry)>[];
    final feedback = <(int, CatalogEntry)>[];
    for (final entry in entries) {
      if (availableOnly && !entry.available) continue;
      final score = _score(entry, query, qTokens);
      if (score <= 0) continue;
      if (entry.kind == CatalogKind.command || entry.writable != false) {
        control.add((score, entry));
      } else {
        feedback.add((score, entry));
      }
    }
    int byScore((int, CatalogEntry) a, (int, CatalogEntry) b) {
      final s = b.$1.compareTo(a.$1);
      if (s != 0) return s;
      return a.$2.name.compareTo(b.$2.name);
    }

    control.sort(byScore);
    feedback.sort(byScore);
    return (
      results: [for (final (_, e) in control.take(limit)) e],
      feedback: [for (final (_, e) in feedback.take(limit)) e],
    );
  }

  int _score(CatalogEntry entry, String rawQuery, Set<String> qTokens) {
    var score = 0;
    final lowerName = entry.name.toLowerCase();
    // Exact full-name match.
    if (lowerName == rawQuery.trim().toLowerCase()) score = 100;
    final nameTokens = tokenize(entry.name).toSet();
    // Trailing-segment match: the last 1–2 path components contain all
    // query tokens.
    final trailing = entry.name.split('/').last.toLowerCase();
    if (score < 60 && qTokens.every(trailing.contains) && qTokens.isNotEmpty) {
      score = 60;
    } else {
      // Token overlap on the full name (plural-tolerant: "flaps" hits
      // flaprat, "lights" hits lights).
      var hits = 0;
      for (final t in qTokens) {
        final singular =
            t.endsWith('s') && t.length > 3 ? t.substring(0, t.length - 1) : t;
        if (nameTokens.any(
          (n) =>
              n.startsWith(t) || t.startsWith(n) || n.startsWith(singular),
        )) {
          hits++;
        }
      }
      if (hits > 0) {
        final s = (hits / qTokens.length * 55).round();
        if (s > score) score = s;
      }
    }
    // Description keyword match (low weight).
    final desc = entry.description?.toLowerCase() ?? '';
    if (desc.isNotEmpty) {
      var dHits = 0;
      for (final t in qTokens) {
        if (t.length >= 2 && desc.contains(t)) dHits++;
      }
      if (dHits > 0) {
        final s = (dHits / qTokens.length * 30).round();
        if (s > score) score = s;
      }
    }
    // Runtime availability boost.
    if (entry.available && score > 0) score += 15;
    return score;
  }

  /// Near-miss suggestions for an unknown name (sim_read's error path):
  /// same kind, best token-overlap candidates regardless of query form.
  List<CatalogEntry> suggest(
    List<CatalogEntry> entries,
    String name, {
    CatalogKind kind = CatalogKind.dataref,
    int limit = 3,
  }) {
    final qTokens = tokenize(name).toSet();
    if (qTokens.isEmpty) return const [];
    final scored = <(int, CatalogEntry)>[];
    for (final entry in entries) {
      if (entry.kind != kind) continue;
      final nameTokens = tokenize(entry.name).toSet();
      var hits = 0;
      for (final t in qTokens) {
        if (nameTokens.any((n) => n.startsWith(t) || t.startsWith(n))) {
          hits++;
        }
      }
      if (hits > 0) scored.add((hits, entry));
    }
    scored.sort((a, b) {
      final byHits = b.$1.compareTo(a.$1);
      if (byHits != 0) return byHits;
      return a.$2.name.compareTo(b.$2.name);
    });
    return [for (final (_, e) in scored.take(limit)) e];
  }
}
