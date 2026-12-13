# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project rules

- **Everything in the repo is English** — code, comments, docs, commit messages, issues. Conversations with the user may be Chinese, but nothing written into the project is.
  Deliberate exceptions (do NOT "fix" these): `app_zh.arb` and the zh localization files (the product's Chinese UI), `DEFAULT_AGENT_NAME = "飞行助理"` in `agent_gateway/src/agent_manager.ts` (the agent's stored identifier — renaming orphans existing Letta agents), the bilingual Chinese keywords inside the MCP tool descriptions in `lib/mcp/core_tools.dart` (LLM-facing routing hints), the cited `规定了…` GLM artifact in `conversations.ts` comments, and CJK test data (those tests exist to exercise Chinese text handling).
- **At the end of every round of work**: run the relevant tests (gateway and/or Flutter), then draft a commit message following the existing style — but **do not commit**. Review ALL uncommitted changes (`git status`, `git diff`), not just the current round's edits: earlier rounds may still be pending.
- Commit style (see `git log`): conventional prefix (`feat:`/`fix:`/`refactor:`), lowercase one-line subject with an em-dash detail, multi-paragraph body in English explaining the why, the behavior change, and closing with test counts ("38 gateway and 98 Flutter tests pass").

## Commands

Flutter app (repo root):

```bash
flutter pub get
dart run build_runner build --delete-conflicting-outputs  # regenerates *.g.dart (drift, gitignored)
flutter gen-l10n                # regenerates lib/l10n/app_localizations*.dart after ARB edits (checked in)
flutter analyze --no-pub
flutter test                    # full suite; real-data smoke tests self-skip without an X-Plane install
flutter test test/chat_flow_test.dart   # single file
```

Agent gateway (`cd agent_gateway`, Node ≥ 22.19):

```bash
npm ci
npm run build                   # tsc typecheck + emit — the type gate, run it after any TS edit
npm test                        # node --import tsx --test, no Letta backend or network needed
node --import tsx --test test/safety_policy_guard.test.ts   # single file
npm run start:dev               # tsx watch (dev gateway on 127.0.0.1:8787)
```

CI (`.github/workflows/ci.yml`) runs flutter analyze+test, gateway build+test, and Windows/Android debug builds.

## Reference library (docs/)

`docs/x-plane/` holds the official X-Plane file-format and API specifications, clipped verbatim from developer.x-plane.com — read (or Grep) these instead of guessing formats or re-deriving from memory:

| File | What to use it for |
| --- | --- |
| `X-Plane local Web API.md` | THE authority for the simulator link: REST/WS endpoints, error codes, dataref/command schemas, the v1/v2/v3 capability matrix, subscription semantics ("only changed values are pushed"). The connector (`lib/sim/xplane/`) and the `get_sim_state` MCP tool must match this doc. |
| `Airport Data (apt.dat) 12.00 File Format Specification.md` (+ the 11.00 edition) | Row codes for the navdata import (`lib/core/parsing/apt_dat_parser.dart`): headers 1/16/17, runway 100/101, frequencies 50–56, metadata 1302. Use 12.00 for new work; 11.00 documents legacy rows still present in real installs. |
| `Navdata in X-Plane 11 and 12.md` | How the navdata files fit together (single dataset, referential integrity, scenery_packs precedence semantics, the 11.50/12 spec split) — the design rationale behind `NavdataImporter`'s import order and the scenery-packs plan. |
| `Weather Datarefs in X-Plane 12.md` | The CURRENT weather dataref tree (`sim/weather/aircraft/` + `sim/weather/region/`), array-handling rules, and the deprecation of the old `sim/aircraft/` weather refs — consult before touching weather features. |
| `Weather Radar Data.md` | The UDP RADR protocol for weather radar rendering (roadmap material; not wired into the app). |
| `FlyWithLua_Manual_en.md` | The FlyWithLua NG reference manual — THE authority for the Bridge's Lua Adapter (`lib/sim/bridge/`): `create_command`/`add_macro` registrations, custom dataref creation, script lifecycle (Scripts folder, quarantine), and what the bundled `simulator_addons/xplane/flightstudio_bridge.lua` may safely do. Read before touching the Lua side. |
| `Flightplan files - v11 .fms file format.md` | The .fms flight-plan export format (Output/FMS Plans) — for the planned route export feature. |
| `Astronomical data (astro.dat) File Format Specification.md` | Star catalog format (roadmap; sun/moon rendering). |
| `lights.txt File Format.md` | Scenery light definitions — relevant to future airport-visualization work. |
| `Aircraft VR Configuration (_vrconfig.txt) File Format Specification.md` | Per-aircraft VR hotspot config — reference only, no feature planned. |
| `Joystick Configuration (.joy) File Specification.md` | Joystick image maps/defaults — reference only, no feature planned. |
| `Resources for Data Designers.md` | Data-authoring ecosystem pointers (WED, Aviation Formulary, real-world data sources) — background for navdata tooling decisions. |

`docs/maintainers/` holds the BYOK postmortem (`byok-debugging.md`) — the nine-bug debugging history behind `provider_push.ts`; read it before changing the provider-push path.

## Local reference data (developer machine)

External reference material lives OUTSIDE the repo — never copy these projects into it. The paths below are machine-local documentation only; the app never hardcodes them (catalog paths resolve through settings).

`D:\Resources\Repositories` — reference source trees (not git clones), all read for research; GPL/AGPL code is never copied into this MIT repo:

| Directory | What it is / what it's read for |
| --- | --- |
| `MobiFlight-Connector` | MobiFlight Connector — HubHop preset parsing, X-Plane input/output action types, preconditions, modifiers, profiles. THE reference for the Action Engine's candidate-importer (PR 3) and the `presets.xplane.json` schema. |
| `xplane-a333-panels` | Web-based MCDU/EFIS/FCU/RMP panels for the stock A330 — drives X-Plane's official Web API directly (`config/profiles/efis-a333.json`, `efis-toliss-airbus.json`). THE closest working example of FlightStudio's control design; BARO/FCU/radio mapping candidates. |
| `simconnect-mcp` | MSFS SimConnect MCP server (AGPL) — cross-simulator tool design and per-aircraft catalog ideas; reference only, never code. |
| `littlexpconnect` | Little Xpconnect — open-source X-Plane plugin receiving sim state for Little Navmap; UDP/data-source reference. |
| `littlenavconnect` | Little Navconnect — the agent relaying flight-sim data between sim and Little Navmap. |
| `littlenavmap` | Little Navmap — flight planning / navigation map (route rendering, airport model). |
| `navdatareader` | CLI that imports a full simulator scenery database into SQLite (uses atools' fs/bgl + fs/db). |
| `atools` | Qt static library behind the Little Navmap family — BGL reader, FS utilities. |
| `atoolstest` | Test program for atools. |
| `marble` | Stripped-down KDE Marble map library used by Little Navmap. |

`D:\Resources\Softwares\X-Plane12` — the live X-Plane 12 install; its `Resources/plugins/DataRefs.txt` + `Commands.txt` feed the Capability Catalog (discovered via settings, never hardcoded).

`assets/sim_catalogs/presets.xplane.json` — the HubHop community preset snapshot, **shipped with the repo** (version-controlled; provenance + license status in `assets/sim_catalogs/SOURCES.md`). Discovery data only, never a verified control target.

## Architecture

Two codebases in one repo:

**Flutter workbench (`lib/`)** — desktop app: map canvas, navdata import (X-Plane `apt.dat`/`earth_*` parsers), airport inspector, chat with the copilot. Data layer uses drift (`lib/data/db/database.g.dart` is generated); settings persist via SharedPreferences through `SettingsController` (setters update the in-memory snapshot synchronously, then persist async).

**Agent gateway (`agent_gateway/`)** — local TypeScript Fastify bridge between the Flutter app and the Letta Agent SDK. The app never links the SDK; it talks HTTP/SSE to the gateway, which owns a Letta Code app-server subprocess and the single flight-assistant agent.

The AI stack, end to end:

```
Flutter (GatewayProcess spawns/evicts the node subprocess, passes MCP env)
  → REST + SSE (127.0.0.1:8787)  → gateway (letta_runtime.ts facade)
  → Letta Agent SDK resumeSession (strict permission mode)
  → LLM via BYOK connect_provider (+ llm_proxy for non-/v1 base URLs, e.g. bigmodel /api/paas/v4)
  → FlightStudio Core MCP server (Dart stdio, bin/mcp_flightstudio_core.dart) — mounted per-session
```

Gateway invariants worth knowing before editing:

- `letta_runtime.ts` is the **only module the rest of the gateway imports** — implementation lives in the focused modules it wires (turn_runner, approval_bridge, conversations, provider_push, …). Keep the facade contract stable.
- `GatewayEvent` (in `event_types.ts`) is the stable wire protocol; **Flutter never sees raw Letta events**. Changes to event shapes must update both sides plus `chat_session.dart`'s SSE dispatcher.
- Tool calls run in `permissionMode: "strict"`: everything flows through `canUseTool` → `ApprovalBridge` → the L0–L3 ladder in `safety_policy_guard.ts`. Approvals **fail closed** (no controller wired ⇒ deny); a permission card nobody answers denies after 300 s.
- The tool registry has **three synchronized copies**: `TOOL_KINDS` in `agent_gateway/src/safety_policy_guard.ts` (read/write classification), `CoreToolServer.tools` in `lib/mcp/core_tools.dart` (the Dart implementations — currently 7 of the 13 registered), and the display-name/key-param maps in `lib/mcp/tool_display.dart` + ARB keys `mcpTool*`. Adding a tool means updating all of them. The `sim_search`/`sim_describe` tools serve from the Bridge's **Capability Catalog** (`lib/sim/bridge/catalog/`) — parsed DataRefs.txt/Commands.txt merged with the runtime session enumeration; the AI NEVER reads the raw catalog files.
- Conversation history comes from the raw `conversation_messages_list` protocol **with an explicit `agent_id`** (the bare-spawned app-server otherwise 404s on the default conversation). `parseHistoryMessages` restores tool-call cards; approval outcomes are deliberately not restored (the local backend's history carries no approval records — verified).
- Chat state lives in `lib/ui/chat/chat_session.dart`: `ChatSessionManager` owns the SSE subscription and fans events out to per-conversation `ChatSession`s by `conversationId` tag; `loadHistory()` hydrates on first open (skipped under `FLUTTER_TEST`).

## Status caveat

Pre-alpha: X-Plane **telemetry works** over the sim's local Web API (12.1.1+; map marker, Aircraft panel, `get_sim_state` MCP tool) — version-negotiated (v1 fallback for 12.1.1, no capabilities endpoint), with in-flight-load dataref rediscovery and stale-value protection on sim exit. Simulator **commands work** over the v2+ REST API through the Bridge's grant-gated `/command`; `sim_write` / `send_sim_command` run end-to-end with catalog validation (documented read-only refused, int-type check) and three-state read-back. The Action Engine (semantic `sim_execute_action`) is planned, not built. Keep README/docs honest — the project treats "honest docs" as a feature (see commit 6710873).
