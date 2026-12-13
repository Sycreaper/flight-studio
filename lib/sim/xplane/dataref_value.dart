import 'dart:convert';

/// A fully-typed dataref value — the Web API's six `value_type`s map
/// onto four Dart shapes. The numeric paths keep their `num` wrappers;
/// this type is what array/string/data reads return (engines ×4, fuel
/// tanks ×5, aircraft name, MCDU line buffers, base64 blobs).
sealed class DatarefValue {
  const DatarefValue();

  /// The value as a JSON-encodable object for the IPC wire.
  Object get raw;

  /// Short single-value coercion: null unless this is a scalar or a
  /// one-element array (compat shim for the old `num?` paths).
  num? get asNum => switch (this) {
        DatarefNumber n => n.value,
        DatarefArray a when a.values.length == 1 => a.values.first,
        _ => null,
      };
}

class DatarefNumber extends DatarefValue {
  const DatarefNumber(this.value);
  final num value;
  @override
  Object get raw => value;
}

class DatarefArray extends DatarefValue {
  const DatarefArray(this.values);
  final List<num> values;
  @override
  Object get raw => values;
}

class DatarefText extends DatarefValue {
  const DatarefText(this.text);
  final String text;
  @override
  Object get raw => text;
}

class DatarefBytes extends DatarefValue {
  const DatarefBytes(this.base64);
  final String base64;
  @override
  Object get raw => base64;
}

/// Decodes one Web API `GET /datarefs/{id}/value` `data` member into a
/// [DatarefValue]: scalars arrive as bare numbers; arrays as number
/// lists; `data` datarefs arrive base64-encoded as strings. Pure —
/// unit-tested against the official doc's response shapes.
DatarefValue? decodeDatarefValue(Object? data) {
  if (data is num) return DatarefNumber(data);
  if (data is String) return _decodeStringRef(data);
  if (data is List) {
    if (data.isEmpty) return const DatarefArray([]);
    if (data.every((e) => e is num)) {
      return DatarefArray([for (final e in data) e as num]);
    }
    // Mixed/text arrays (string-array datarefs): join as text.
    return DatarefText(data.map((e) => '$e').join());
  }
  return null;
}

/// String payloads follow the official schema: "`data` datarefs" (every
/// string dataref) arrive "a base64 encoded string … you must decode
/// it when receiving it". A valid base64 payload that is clean UTF-8
/// text — the normal case for string refs like the aircraft name —
/// becomes [DatarefText], with the C-string cut at the first NUL
/// padding byte; opaque binary stays [DatarefBytes] so the IPC wire
/// keeps the base64 untouched. Strings that are not valid base64 fall
/// back to raw text (defensive: test fixtures, future API variants).
DatarefValue _decodeStringRef(String raw) {
  List<int> bytes;
  try {
    bytes = base64.decode(raw);
  } on FormatException {
    return DatarefText(raw);
  }
  final nul = bytes.indexOf(0);
  final payload = nul >= 0 ? bytes.sublist(0, nul) : bytes;
  try {
    final text = utf8.decode(payload); // strict: throws on malformed
    final printable = text.runes.every(
      (r) => r >= 0x20 || r == 0x09 || r == 0x0A || r == 0x0D,
    );
    if (printable) return DatarefText(text);
  } on FormatException {
    // Malformed UTF-8 — opaque binary.
  }
  return DatarefBytes(raw);
}
