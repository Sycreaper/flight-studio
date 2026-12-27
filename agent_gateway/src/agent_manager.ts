/// The single flight-assistant agent — split from letta_runtime.ts. Ensures the
/// agent exists (list-then-create through the official management API)
/// and wraps actions with "not found" recovery.

import {type LettaAgentClient} from "@letta-ai/letta-agent-sdk";

export const DEFAULT_AGENT_NAME = "飞行助理";

/// Local-backend agent tag vocabulary (letta-code's GIT_MEMORY_ENABLED_TAG /
/// MEMFS_DISABLED_TAG — stable strings also used by its own CLI flags).
/// An agent carrying git-memory-enabled gets its memory filesystem, whose
/// conversation-path runs `git init/commit` — a binary clean machines do
/// not have and this app never bundles. Agents must opt OUT at creation.
const GIT_MEMORY_ENABLED_TAG = "git-memory-enabled";
const MEMFS_DISABLED_TAG = "memfs:disabled";

const AGENT_PERSONA =
    "You are FlightStudio's flight copilot. Explain-first: ground every " +
    "answer in provided navdata, weather or manual excerpts; never invent " +
    "data; simulator write actions always require explicit human approval. " +
    "Answer in the user's language.";

/// Agents created before the memfs opt-out (or by a letta-code default)
/// carry git-memory-enabled; every conversation on such an agent spawns
/// git and dies with ENOENT on machines without a system git. Flips the
/// tags in place — the conversation path consults the AGENT TAGS, and the
/// local store persists tags through agents.update. Best-effort: a
/// failure logs and leaves the agent untouched (the conversation error
/// then carries the reason).
export async function migrateLegacyMemfsAgent(
    client: Pick<LettaAgentClient, "agents">,
    agentId: string,
    log?: (message: string) => void,
): Promise<void> {
    let tags: string[] | undefined;
    try {
        const agent = await client.agents.retrieve(agentId);
        tags = Array.isArray(agent.tags) ? agent.tags : undefined;
    } catch {
        return; // agent gone or listing shape changed — nothing to migrate
    }
    if (tags == null) return;
    if (!tags.includes(GIT_MEMORY_ENABLED_TAG) || tags.includes(MEMFS_DISABLED_TAG)) {
        return; // already opted out (or never opted in) — nothing to do
    }
    const migrated = [
        ...tags.filter((t) => t !== GIT_MEMORY_ENABLED_TAG),
        MEMFS_DISABLED_TAG,
    ];
    try {
        await client.agents.update(agentId, {tags: migrated});
        log?.(
            `migrated agent ${agentId} to the no-memfs mode ` +
            "(git-backed memory requires a system git this app does not ship)",
        );
    } catch (err) {
        log?.(
            `agent ${agentId} still carries ${GIT_MEMORY_ENABLED_TAG}; ` +
            `migration failed: ${err instanceof Error ? err.message : String(err)}`,
        );
    }
}

/// Ensures the single flight-assistant agent exists; returns its id.
/// The agent is managed internally — no external switching exists.
export async function ensureAgent(
    client: LettaAgentClient,
    log?: (message: string) => void,
): Promise<string | null> {
    let agents: Array<{ id?: string; name?: string }> = [];
    try {
        // Official management API (client.agents.list). A plain
        // `client.listAgents` does not exist — calling it silently
        // created a fresh agent on every gateway start.
        const listed = await client.agents.list();
        agents = listed.map((a) => ({id: a.id, name: a.name}));
    } catch {
        // Listing failed — fall through to create.
    }
    const found = agents.find(
        (a) => a.name === DEFAULT_AGENT_NAME && a.id != null,
    );
    if (found?.id) {
        await migrateLegacyMemfsAgent(client, found.id, log);
        return found.id;
    }
    // memfs: false — the git-backed memory filesystem spawns git on the
    // conversation path (init/commit per turn bookkeeping), and a clean
    // machine has no git binary. The no-memfs mode keeps memory in the
    // local Letta store; the app-server stamps the opt-out tags itself.
    const created = await client.createAgent({
        name: DEFAULT_AGENT_NAME,
        persona: AGENT_PERSONA,
        memfs: false,
    });
    return typeof created === "string" ? created : String(created ?? "");
}

/// Runs [action] with the agent id; on a "not found" failure (stale
/// agent id from a previous app-server lifetime) re-resolves the agent
/// once and retries.
export async function withAgentRecovery<T>(
    deps: {
        client(): LettaAgentClient | null;
        agentId(): string | null;
        setAgentId(id: string | null): void;
        ensureAgent(): Promise<string | null>;
    },
    action: (agentId: string) => Promise<T>,
): Promise<T> {
    try {
        return await action(deps.agentId()!);
    } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        if (!message.includes("not found")) throw err;
        deps.setAgentId(null);
        const id = await deps.ensureAgent();
        deps.setAgentId(id);
        if (id == null) throw err;
        return await action(id);
    }
}
