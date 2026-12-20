# Release checklist (Windows x64 Early Access)

Short, actionable checklist for cutting a candidate. The full context
lives in the pre-release audit and the maintainers' Go/No-Go list.

## Build

- [ ] `master` green: analyze + Flutter tests + gateway build/test +
      Windows/Android debug builds (ci.yml).
- [ ] `release-staging` workflow dispatched on the candidate commit and
      green (Windows runner: gateway tested natively, MCP stdio probe,
      11/11 staging assertions, SHA256SUMS manifest).
- [ ] Staging artifact downloaded; `SHA256SUMS.txt` spot-verified.
- [ ] No HubHop preset data, dev SDKs, dev dependencies, user data or
      credentials inside the staged tree.
- [ ] `buildinfo.json` commit matches the candidate; gateway lockfile
      hash matches `agent_gateway/package-lock.json`.

## Install verification (clean Windows 11 x64 VM, standard user)

- [ ] No Node/Flutter/Dart/VS on PATH; paths with spaces and non-ASCII
      characters covered.
- [ ] App boots; Settings → AI shows the bundled runtime ready.
- [ ] One-click Letta install completes over the network (bundled npm,
      official registry) and the gateway starts.
- [ ] MCP tool list reachable from the copilot; `get_sim_state` answers.
- [ ] Terminal `node --version` unchanged from before the install (the
      bundled runtime never touches system state).
- [ ] Restart, second app launch, close → no orphan processes/ports.

## Simulator verification (real X-Plane)

- [ ] 12.1.1: telemetry works; commands correctly refused (v1 has no
      command API).
- [ ] 12.1.4+: telemetry, one verified dataref write (QNH), one command;
      approval card shows the exact target/value/duration.
- [ ] Mid-session aircraft swap kills pending grants (write refused).
- [ ] Sim exit / cable pull: state clears, no stale writes.

## Publish (human gate)

- [ ] Candidate commit tagged; release notes list known limitations.
- [ ] GitHub release marked **pre-release**; artifacts hash-published.
- [ ] Rollback path stated (previous artifact stays downloadable).
- [ ] Store (MSIX) NOT before: Partner Center identity, signing,
      WACK, privacy URL — separate gate, do not batch with GitHub.
