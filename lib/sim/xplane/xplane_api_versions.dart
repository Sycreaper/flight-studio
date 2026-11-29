/// X-Plane local Web API version negotiation — pure logic, shared by the
/// connector (UI telemetry) and the MCP get_sim_state tool so both paths
/// speak the same protocol.
///
/// Version capability (official doc):
/// - v1 (X-Plane 12.1.1+) — dataref read/write/subscribe (telemetry)
/// - v2 (12.1.4+)         — adds command list/activate
/// - v3 (12.4.0+)         — adds flight initialization
/// `/api/capabilities` only exists from v2-era servers; a 12.1.1 sim
/// answers 404 there and must be probed as v1.
library;

/// The API versions this client understands, highest first.
const kSupportedApiVersions = ['v3', 'v2', 'v1'];

/// Outcome of a negotiation attempt.
sealed class ApiNegotiation {
  const ApiNegotiation();

  /// The negotiated path prefix, e.g. `v1`.
  String get version;

  /// Whether the server can execute commands (v2+).
  bool get supportsCommands => version != 'v1';
}

class NegotiatedApi extends ApiNegotiation {
  const NegotiatedApi(this.version);

  @override
  final String version;
}

/// The server exists but is older than 12.1.1 (no usable Web API).
class ApiTooOld extends ApiNegotiation {
  const ApiTooOld();

  @override
  String get version => '';
}

/// Negotiates from a `/api/capabilities` response body (may be null when
/// the endpoint 404s — pre-12.1.4). Picks the highest version both sides
/// support; a server reporting no versions but reachable via the
/// capabilities 404 fallback is treated as v1 (12.1.1).
ApiNegotiation negotiateApiVersion(Map<String, dynamic>? capabilities) {
  if (capabilities == null) {
    // capabilities endpoint missing (404) — the sim predates 12.1.4; if it
    // answers anything at all it is at least a 12.1.1 v1 server.
    return const NegotiatedApi('v1');
  }
  final versions = capabilities['api']?['versions'];
  if (versions is List) {
    for (final supported in kSupportedApiVersions) {
      if (versions.contains(supported)) return NegotiatedApi(supported);
    }
  }
  // Malformed/empty version list — treat as the oldest usable server.
  return const ApiTooOld();
}
