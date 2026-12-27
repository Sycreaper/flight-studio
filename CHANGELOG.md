# Changelog

All notable changes to Flight Studio are documented here. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/);
versions follow [SemVer](https://semver.org/) starting from the first
tagged release (until then, `master` is the rolling development
snapshot).

## [Unreleased]

### Fixed
- **Letta install fails on packaged (MSIX) builds** — npm's lifecycle
  scripts re-execute `node` through `cmd.exe`, and WindowsApps denies
  identity-less grandchild processes (the documented package-identity
  ACL), so every install died at node-pty's script with "access denied".
  Installs now route through a staged install helper that probes whether
  cmd can launch the bundled Node, and on denial runs npm from a
  SHA256-verified private copy of the same `node.exe` in the app's
  writable temp (no download, no admin, cleaned up after); activation
  additionally loads the real `conpty.node` native module before a
  generation is marked installed.
- **MSIX version derivation** — the fourth segment now uses the pubspec
  build number (`0.1.0+2` → `0.1.0.2`), so in-place upgrades to a same-
  app-version preview actually increase the package version.

### Added
- **Bundled Node.js runtime + self-contained AI stack** (Windows x64):
  the app-private Node 22.24.0 runtime (SHA256-pinned, staged by CI),
  a resolver with an allowlisted isolated child environment, one-click
  Letta runtime install into user-writable generations (lockfile
  baseline, `^0.34` float, smoke-verified before activation), the
  compiled stdio MCP server (`mcp/bin` + `mcp/lib`), and the
  `release-staging` CI workflow that assembles and asserts the full
  staging tree on a Windows runner.
- **Parameter-bound, one-shot Bridge grants.** Write/command grants bind
  the exact approved value/duration and both link epochs; mints are
  awaited before the tool call is allowed (a failed mint denies).
- **Fail-closed audit intent rows.** Control tools record a pending
  intent row before acting; a locked/read-only audit database refuses
  the tool, and a crash between act and outcome leaves evidence.
- ChartFox chart browsing end-to-end: browser sign-in (clipboard-captured
  Sanctum PAT) under Settings → API keys, a charts tab in the
  airport inspector, and an authenticated `charts_read` FlightStudio
  Core MCP tool (token lent to the gateway per turn).
- In-chat approval cards for every AI tool call (strict permission mode)
  with an L0–L3 safety-level selector next to the reasoning-effort chip;
  answered cards collapse into re-expandable summary rows.
- `LICENSE-THIRD-PARTY`, `SECURITY.md`, `CONTRIBUTING.md`,
  `CODE_OF_CONDUCT.md`, issue/PR templates, and this changelog.
- User-facing FAQ in the README; maintainer BYOK postmortem moved to
  `docs/maintainers/byok-debugging.md`.

### Changed
- **Gateway serves authenticated or not at all.** Without
  `FLIGHTSTUDIO_GATEWAY_TOKEN` the gateway refuses to start unless the
  operator explicitly opts into unauthenticated developer mode
  (`FLIGHTSTUDIO_ALLOW_UNAUTH=1`).
- **Tool-kind matching is prefix-scoped.** MCP-qualified names carry the
  registered read/write kind only behind the app's own
  `mcp__flightstudio-core__` prefix; a foreign server registering a
  same-named tool routes to the manual card.
- **Process ownership before eviction.** A listener on the gateway port
  is killed only when it can be VERIFIED as the app's own gateway (node
  image + owned entry or bundled runtime); anything else surfaces a
  clear error. The window close now tree-kills the gateway (no
  orphans), and gateway start failures carry a specific reason into the
  chat instead of a generic sentinel.
- **Honest tool outcomes.** Bridge rejections, transport failures after
  writes (marked "outcome unknown"), invalid arguments and catalog
  misses return `isError` results — no failure reads as success;
  verified/accepted_unverified ride in the text as `[outcome: …]`.
- **HubHop preset snapshot removed** from the distribution (license
  status was never confirmed; no loader consumed it). The two empty
  scaffold directories and the dead `lib/ai` Phase-1 scaffold files are
  gone; five never-implemented ghost tools left the policy whitelist
  (they now ask the manual card).
- **Docs aligned with reality.** README feature matrix/compatibility
  table (Flutter 3.50.3, bundled Node 22.24.0, Letta Code 0.34.62+),
  FlyWithLua install steps replaced by the real Web API setup, UDP-bridge
  design notes replaced by the shipped Web API control path;
  `LICENSE-THIRD-PARTY` regenerated against the actual dependency list
  (letta-code verified Apache-2.0 from the locked tarball).
- **Tool approvals fail closed.** When the approval controller is not
  wired, tool calls are denied instead of auto-allowed.
- **Safety ladder is L0–L3 everywhere.** The Dart `SafetyLevel` class
  dropped its unused L4/L5 constants; docs and comments now describe
  four rungs (all writes require explicit approval).
- **Memory updates are guarded.** `POST /agent/memory/update` accepts
  only the four flight-assistant block labels, caps values at 4,000
  characters, and rejects credential-shaped values.
- **High-level tools require the audit trail.** FlightStudio Core tools
  at L2+ refuse to run when `mcp-audit.sqlite` cannot be opened.

### Fixed
- `send_sim_command` approvals minted kind "write" grants the Bridge
  could never match — approved commands answered 403. Commands now mint
  command-kind grants bound to the approved duration.
- A refused write/command call wiped every OTHER live grant
  (consume-on-inspection) — only the matching grant dies now.
- NaN/Infinity write values (JSON `1e999`) reached the transport and
  crashed the int-path check; non-finite values are refused before any
  grant is consumed. Command durations are bounded (0–30 s).
- Bridge IPC bodies are byte-capped (413) and malformed JSON answers a
  stable 400; wrong-typed fields no longer drop the connection.
- A missing native sqlite3 DLL crashed the whole MCP server at startup
  (`on Exception` does not catch `ArgumentError`) — it now degrades
  fail-closed (L2+ tools refused, reads keep serving).
- Runtime catalog merges build outside the live list (no half-merged
  state), index by name (O(N) instead of O(N×R)), single-flight
  concurrent searches, and reset no longer relabels runtime-only
  entries as install entries.
- Mid-session aircraft swaps are detected (30 s identity poll) and kill
  live grants via the aircraft epoch; reconnects kill grants via a
  bridge-scoped monotonic link generation.
- The LLM proxy's per-target URL token no longer lands in logs, and
  invalid upstream URLs are redacted in errors (no embedded
  credentials).
- ChartFox v2 API parsing: responses are JSON (Map) or an HTML shell —
  both clients now detect the shell and report "not available" instead
  of crashing (anonymous access returns the website's HTML, so a Bearer
  PAT is required).
- Inspector tests follow the tab-count change (5 → 6 tabs with Charts).
- Orphaned MCP server processes could lock `.dart_tool` sqlite3.dll
  after a hard gateway kill.
