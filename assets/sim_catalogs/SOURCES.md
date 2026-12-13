# `assets/sim_catalogs/presets.xplane.json` — provenance

This is the MobiFlight **HubHop** community preset catalog for X-Plane,
redistributed with this project by the project owner's decision
(2026-12-13).

| Field | Value |
| --- | --- |
| Source | HubHop X-Plane preset export — `https://hubhop-api-mgtm.azure-api.net/api/v1/xplane/presets?type=json` (the download URL embedded in the MobiFlight Connector's `WasmModuleUpdater.cs`) |
| Snapshot | 2026-12-13 |
| SHA-256 | `eae921447eadab10158c16e3dc9c8396f5af79d6d6f3aaf7ad7a9ad5aaa9ea8f` |
| Size / records | 4,937,956 bytes · 11,424 presets |
| Record schema | `vendor, aircraft, system, label, code, presetType (Input / Output / InputOutput / Input (Potentiometer)), codeType (DataRef / Command), status, createdDate, author, updatedBy, description, version, id`. X-Plane presets carry NO `value` field — inputs are pure path references; values come from action parameters. |

## Role in this project

DISCOVERY data only. HubHop presets describe community-observed input
paths (commands / datarefs) and output feedback paths. They are never
treated as verified control targets: every write mapping used by the
Action Engine must come from a profile in `assets/sim_profiles/` with
recorded in-flight evidence. See the importer (`PR 3` of the Action
Engine plan) for the candidate → verified pipeline.

## License status

HubHop's site terms (<https://hubhop.mobiflight.com/terms/>) describe
downloads and copies as for private, non-commercial use; no explicit
license for redistribution inside an MIT project was found. The file is
shipped here per the project owner's explicit decision, with this
attribution. If the HubHop/MobiFlight maintainers object, the plan is
to replace it with a reduced derived dataset (cleared with them) or
have users fetch the snapshot locally.

The MobiFlight Connector software itself is open source
(<https://github.com/MobiFlight/MobiFlight-Connector>) — that license
covers the code, not this community-contributed data file.
