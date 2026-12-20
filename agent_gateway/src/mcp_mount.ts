/// FlightStudio Core MCP server mounting — split from letta_runtime.ts.
/// Session-scoped MCP servers for resumeSession; pure environment
/// mapping, unit-tested in letta_runtime.test.ts.

export interface McpServerSpec {
    type: "stdio";
    command: string;
    args: string[];
    env: Record<string, string>;
    cwd: string;
}

/** Builds the FlightStudio Core MCP server config for resumeSession.
 *  Release layout: FLIGHTSTUDIO_MCP_EXE points at the compiled AOT server
 *  staged next to the app (`mcp/bin/mcp_flightstudio_core.exe` + its
 *  `mcp/lib/` native libraries) — started directly, no Dart SDK on the
 *  user's machine. Dev layout: FLIGHTSTUDIO_PROJECT_ROOT + `dart run`.
 *  Returns undefined when neither is set — the agent then runs tool-less. */
export function buildMcpServers():
    | Record<string, McpServerSpec>
    | undefined {
    const env: Record<string, string> = {};
    const db = process.env.FLIGHTSTUDIO_NAVDATA_DB?.trim();
    if (db) env.FLIGHTSTUDIO_NAVDATA_DB = db;
    // X-Plane Web API port for the get_sim_state tool (app-set).
    const xplanePort = process.env.FLIGHTSTUDIO_XPLANE_PORT?.trim();
    if (xplanePort) env.FLIGHTSTUDIO_XPLANE_PORT = xplanePort;
    // Bridge IPC coordinates (app's telemetry store) for get_sim_state.
    const bridgePort = process.env.FLIGHTSTUDIO_BRIDGE_PORT?.trim();
    if (bridgePort) env.FLIGHTSTUDIO_BRIDGE_PORT = bridgePort;
    const bridgeToken = process.env.FLIGHTSTUDIO_BRIDGE_TOKEN?.trim();
    if (bridgeToken) env.FLIGHTSTUDIO_BRIDGE_TOKEN = bridgeToken;

    const mcpExe = process.env.FLIGHTSTUDIO_MCP_EXE?.trim();
    if (mcpExe) {
        return {
            "flightstudio-core": {
                type: "stdio",
                command: mcpExe,
                args: [],
                env,
                // The compiled server resolves every path from its own
                // absolute location or env (never cwd).
                cwd: ".",
            },
        };
    }

    const cwd = process.env.FLIGHTSTUDIO_PROJECT_ROOT?.trim();
    if (!cwd) return undefined;
    const command =
        process.env.FLIGHTSTUDIO_DART_CMD?.trim() || "dart";
    return {
        "flightstudio-core": {
            type: "stdio",
            command,
            args: ["run", "bin/mcp_flightstudio_core.dart"],
            env,
            cwd,
        },
    };
}
