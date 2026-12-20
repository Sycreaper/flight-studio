/// FlightStudio AI tool policy (v7) — how every copilot tool call is
/// classified and gated. The user picks the granted level (L0–L3) next to
/// the reasoning chip; the session runs in `strict` permission mode and
/// the canUseTool bridge routes ALL tool calls through here.
///
/// Classification:
/// - **Skills** (the harness `Skill` tool): silently allowed at every
///   level — no card, no record.
/// - **Bash-style command tools** (`Bash`, `exec_command`, `write_stdin`):
///   DENIED at every level, without any record — the copilot never
///   drives the host shell.
/// - **Read tools** (registered read-kind tools): L0 → manual approval
///   card; L1+ → auto-allowed with a record card in the transcript.
/// - **Write tools** (sim_write, send_sim_command, …):
///   L0/L1 → DENIED outright (the card never appears); L2 → manual
///   approval card with NO content restriction (the user approves each
///   exact write); L3 → RUNS WITHOUT A CARD — full trust, every call
///   still audited. The Bridge enforces read-back, not allowlists
///   (policy v7).
/// - **Everything else** (unregistered MCP tools, other harness tools
///   like `Read`/`Edit`/`Task`, unknown names): manual approval card at
///   every level — the user decides. Nothing is blanket-denied except
///   bash-style commands.

export type SafetyLevel = 0 | 1 | 2 | 3;

export const DEFAULT_GRANTED_LEVEL: SafetyLevel = 1;

/// Read tools touch data only; write tools act on the simulator.
export type ToolKind = "read" | "write";

/** Registered FlightStudio Core tools. Names may arrive MCP-qualified
 * (`mcp__flightstudio-core__get_airport_data`) — matched by suffix. */
const TOOL_KINDS: Array<{tool: string; kind: ToolKind}> = [
    {tool: "get_airport_data", kind: "read"},
    {tool: "charts_read", kind: "read"},
    {tool: "weather_read", kind: "read"},
    {tool: "get_sim_state", kind: "read"},
    {tool: "sim_read", kind: "read"},
    {tool: "sim_search", kind: "read"},
    {tool: "sim_describe", kind: "read"},
    {tool: "send_sim_command", kind: "write"},
    {tool: "sim_write", kind: "write"},
];

export interface GuardDecision {
    allowed: boolean;
    /** Registered tool kind; null for unclassified names. */
    kind: ToolKind | null;
    /// Manual approval card in the chat transcript.
    requiresApproval: boolean;
    /// Auto-allowed — still recorded as a (resolved) card.
    autoAllowed: boolean;
    /// Auto-allowed WITHOUT any card or record (skills only).
    silent: boolean;
    reason: string;
}

/// Parses the granted level from the environment (default L1, clamp 0–3).
export function grantedLevelFromEnv(
    env: NodeJS.ProcessEnv = process.env,
): SafetyLevel {
    const raw = Number.parseInt(env.FLIGHTSTUDIO_AI_LEVEL ?? "", 10);
    if (Number.isInteger(raw) && raw >= 0 && raw <= 3) return raw as SafetyLevel;
    return DEFAULT_GRANTED_LEVEL;
}

/// The MCP server prefix this gateway mounts (the app's own flightstudio
/// core). Suffix matching below accepts MCP-qualified names ONLY behind
/// this prefix — a third-party MCP server registering a tool literally
/// named `sim_write` or ending `__sim_write` must never be classified as
/// our registered write tool (audit P0-08).
const OWN_MCP_PREFIX = "mcp__flightstudio-core__";

function kindOf(tool: string): ToolKind | null {
    const name = tool.trim().toLowerCase();
    for (const entry of TOOL_KINDS) {
        if (name === entry.tool) return entry.kind;
        // Qualified form: only OUR server's tools carry the kind.
        if (name === `${OWN_MCP_PREFIX}${entry.tool}`) return entry.kind;
    }
    return null;
}

function isSkill(tool: string): boolean {
    const name = tool.trim().toLowerCase();
    return name === "skill" || name.endsWith("__skill");
}

/// Bash-style shell-execution tools of the Letta harness.
export function isBashCommand(tool: string): boolean {
    const name = tool.trim().toLowerCase();
    return (
        name === "bash" ||
        name.endsWith("__bash") ||
        name === "exec_command" ||
        name.endsWith("__exec_command") ||
        name === "write_stdin" ||
        name.endsWith("__write_stdin")
    );
}

export function isMcpQualified(tool: string): boolean {
    return tool.trim().toLowerCase().startsWith("mcp__");
}

/// The app-injected official catalog paths (see gateway_process.dart —
/// resolved from the configured X-Plane install). Reads of EXACTLY these
/// files are auto-allowed: the copilot must look dataref/command names up
/// instead of guessing, and a manual card per lookup would defeat that.
export function trustedReferencePaths(): string[] {
    const paths = [
        process.env.FLIGHTSTUDIO_DATAREFS_PATH,
        process.env.FLIGHTSTUDIO_COMMANDS_PATH,
    ];
    return paths.filter((p): p is string => p != null && p.trim().length > 0);
}

/// Whether a harness `Read`-style call targets one of the trusted
/// reference files (exact path match — the allowlist is the two catalog
/// files, NOT a directory prefix; anything else still asks the card).
export function isTrustedReferenceRead(
    toolName: string,
    input: Record<string, unknown>,
): boolean {
    const tool = toolName.trim().toLowerCase();
    if (tool !== "read" && !tool.endsWith("__read")) return false;
    const rawPath = input["file_path"] ?? input["path"] ?? input["filePath"];
    if (typeof rawPath !== "string") return false;
    // Normalize separators before comparing.
    const normalized = rawPath.trim().replaceAll("\\", "/").toLowerCase();
    return trustedReferencePaths().some((p) =>
        p.trim().replaceAll("\\", "/").toLowerCase() === normalized,
    );
}

/// [granted] may come per-turn from the Flutter message send.
export function evaluateToolCall(
    tool: string,
    granted: SafetyLevel = grantedLevelFromEnv(),
): GuardDecision {
    // Skills always run — no card, no record.
    if (isSkill(tool)) {
        return {
            allowed: true,
            kind: null,
            requiresApproval: false,
            autoAllowed: false,
            silent: true,
            reason: "skill usage — always allowed, never recorded",
        };
    }
    // Bash-style commands are denied outright, without any record.
    if (isBashCommand(tool)) {
        return {
            allowed: false,
            kind: null,
            requiresApproval: false,
            autoAllowed: false,
            silent: false,
            reason: `bash commands ("${tool}") are denied at every level`,
        };
    }
    const kind = kindOf(tool);
    if (kind != null) {
        // L0 asks for EVERY tool call; L1+ auto-allows data reads
        // (Flight Studio app data + simulator data).
        if (kind === "read") {
            if (granted >= 1) {
                return {
                    allowed: true,
                    kind,
                    requiresApproval: false,
                    autoAllowed: true,
                    silent: false,
                    reason: "data read auto-allowed (L1+)",
                };
            }
            return {
                allowed: true,
                kind,
                requiresApproval: true,
                autoAllowed: false,
                silent: false,
                reason: "L0 — every tool call needs manual confirmation",
            };
        }
        // Write tools (sim_write, send_sim_command, …):
        // policy v7 — L0/L1 deny outright (a copilot not granted write
        // access must never see the card); L2 surfaces the manual card
        // with NO content restriction; L3 RUNS without a card — full
        // trust, audited only.
        if (granted <= 1) {
            return {
                allowed: false,
                kind,
                requiresApproval: false,
                autoAllowed: false,
                silent: false,
                reason: `write tool ("${tool}") denied — switch the AI `
                    + "access level to L2 or L3 to allow writes",
            };
        }
        if (granted >= 3) {
            return {
                allowed: true,
                kind,
                requiresApproval: false,
                autoAllowed: true,
                silent: false,
                reason: "write tool — L3 full trust (audited, no card)",
            };
        }
        return {
            allowed: true,
            kind,
            requiresApproval: true,
            autoAllowed: false,
            silent: false,
            reason: "write tool — manual confirmation (no content limit)",
        };
    }
    // Unregistered MCP tools and other harness tools (Read, Edit, Task,
    // …) — the user decides. Nothing is blanket-denied except bash.
    return {
        allowed: true,
        kind: null,
        requiresApproval: true,
        autoAllowed: false,
        silent: false,
        reason: isMcpQualified(tool)
            ? "unregistered MCP tool — requires manual approval"
            : "harness tool — requires manual approval",
    };
}
