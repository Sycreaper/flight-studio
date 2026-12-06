/// One entry of the Bridge's Capability Catalog — a dataref or command the
/// copilot can discover through sim_search / sim_describe.
///
/// Sources (merged by full name): the install's official DataRefs.txt /
/// Commands.txt (static metadata: type, writability, unit, description)
/// and the runtime Web API enumeration (what THIS session actually has
/// registered, incl. third-party aircraft datarefs — carries the session
/// id used by reads/writes).
class CatalogEntry {
  const CatalogEntry({
    required this.name,
    required this.kind,
    this.dataType,
    this.writable,
    this.unit,
    this.description,
    this.runtimeId,
    this.source = CatalogSource.install,
  });

  /// Fully qualified name, e.g. sim/cockpit2/autopilot/altitude_dial_ft.
  final String name;

  /// dataref | command.
  final CatalogKind kind;

  /// X-Plane value type for datarefs (float/int/double/…); null for
  /// commands.
  final String? dataType;

  /// Documented writability of the dataref (y/n); null when unknown.
  final bool? writable;

  /// RAW unit as documented in DataRefs.txt (e.g. `feet`, `m/s`,
  /// `kias`). Never normalized away — the `_833` channel-number trap is
  /// exactly why callers must see the official unit.
  final String? unit;

  /// One-line human description (official, English).
  final String? description;

  /// Session-scoped runtime id (from the Web API enumeration). NOT
  /// stable across sim restarts — never persist.
  final int? runtimeId;

  /// Where this entry came from.
  final CatalogSource source;

  CatalogEntry copyWith({
    int? runtimeId,
    bool clearRuntimeId = false,
    CatalogSource? source,
  }) =>
      CatalogEntry(
        name: name,
        kind: kind,
        dataType: dataType,
        writable: writable,
        unit: unit,
        description: description,
        runtimeId: clearRuntimeId ? null : (runtimeId ?? this.runtimeId),
        source: source ?? this.source,
      );

  /// Whether the current sim session actually exposes this entry.
  bool get available => runtimeId != null;
}

enum CatalogKind { dataref, command }

enum CatalogSource { install, runtime }
