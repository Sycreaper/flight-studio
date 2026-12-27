/// Agent lifecycle tests: the memfs opt-out at creation and the in-place
/// migration for agents created before the opt-out (their git-backed
/// memory spawns git on every conversation — a binary clean machines do
/// not have).
import assert from "node:assert/strict";
import {test} from "node:test";

import {
    DEFAULT_AGENT_NAME,
    ensureAgent,
    migrateLegacyMemfsAgent,
} from "../src/agent_manager.js";

type AgentRecord = {
    id: string;
    name: string;
    tags?: string[];
};

function fakeClient(agents: AgentRecord[], log: string[] = []) {
    const calls: Array<{op: string; tags?: string[]}> = [];
    const store = new Map(agents.map((a) => [a.id, {...a}]));
    return {
        calls,
        log,
        agents: {
            list: async () =>
                [...store.values()].map((a) => ({...a})),
            retrieve: async (id: string) => {
                const a = store.get(id);
                if (!a) throw new Error(`Agent ${id} not found`);
                return {...a};
            },
            update: async (id: string, body: {tags?: string[]}) => {
                const a = store.get(id);
                if (!a) throw new Error(`Agent ${id} not found`);
                calls.push({op: "update", tags: body.tags});
                if (body.tags !== undefined) a.tags = [...body.tags];
                return {...a};
            },
        },
        createAgent: async (options: Record<string, unknown>) => {
            calls.push({op: "createAgent"});
            // Record what the gateway actually asked for — memfs MUST be
            // explicitly false (the letta-code default is a git-backed
            // memory filesystem that spawns git).
            assert.equal(
                options.memfs,
                false,
                "createAgent must opt out of memfs explicitly",
            );
            assert.equal(options.name, DEFAULT_AGENT_NAME);
            const id = `agent-new-${store.size + 1}`;
            store.set(id, {
                id,
                name: String(options.name),
                tags: ["memfs:disabled"],
            });
            return id;
        },
    };
}

test("ensureAgent creates the agent with memfs explicitly off", async () => {
    const client = fakeClient([]);
    const id = await ensureAgent(client as never);
    assert.equal(id, "agent-new-1");
    assert.deepEqual(
        client.calls.filter((c) => c.op === "createAgent").length,
        1,
    );
});

test("ensureAgent reuses the existing agent by name", async () => {
    const client = fakeClient([
        {id: "a-1", name: "someone else"},
        {id: "a-2", name: DEFAULT_AGENT_NAME, tags: ["memfs:disabled"]},
    ]);
    const id = await ensureAgent(client as never);
    assert.equal(id, "a-2");
    assert.equal(
        client.calls.filter((c) => c.op === "createAgent").length,
        0,
    );
});

test("migrateLegacyMemfsAgent flips git-memory-enabled to memfs:disabled",
    async () => {
        const log: string[] = [];
        const client = fakeClient([
            {
                id: "a-legacy",
                name: DEFAULT_AGENT_NAME,
                tags: ["origin:letta-code", "git-memory-enabled"],
            },
        ], log);
        await migrateLegacyMemfsAgent(client as never, "a-legacy", (m) => log.push(m));
        const updated = client.calls.find((c) => c.op === "update");
        assert.deepEqual(updated?.tags, ["origin:letta-code", "memfs:disabled"]);
        assert.ok(log.length >= 1 && /no-memfs/.test(log[0]));
    });

test("migrateLegacyMemfsAgent is a no-op for opted-out or tagless agents",
    async () => {
        const client = fakeClient([
            {id: "a-ok", name: "x", tags: ["origin:letta-code", "memfs:disabled"]},
            {id: "a-plain", name: "y"},
        ]);
        await migrateLegacyMemfsAgent(client as never, "a-ok");
        await migrateLegacyMemfsAgent(client as never, "a-plain");
        assert.equal(
            client.calls.filter((c) => c.op === "update").length,
            0,
        );
    });

test("migrateLegacyMemfsAgent survives retrieve/update failures", async () => {
    const log: string[] = [];
    const failing = {
        agents: {
            retrieve: async () => {
                throw new Error("backend down");
            },
            update: async () => {
                throw new Error("should not be reached");
            },
        },
    };
    await migrateLegacyMemfsAgent(
        failing as never,
        "a-any",
        (m) => log.push(m),
    );
    assert.equal(log.length, 0); // retrieve failure is silent (agent gone)

    const failingUpdate = {
        agents: {
            retrieve: async () => ({
                id: "a-1",
                name: "x",
                tags: ["git-memory-enabled"],
            }),
            update: async () => {
                throw new Error("read-only store");
            },
        },
    };
    await migrateLegacyMemfsAgent(
        failingUpdate as never,
        "a-1",
        (m) => log.push(m),
    );
    assert.ok(log.some((m) => m.includes("migration failed")));
});

test("ensureAgent migrates a legacy found agent before returning it",
    async () => {
        const log: string[] = [];
        const client = fakeClient([
            {
                id: "a-legacy",
                name: DEFAULT_AGENT_NAME,
                tags: ["git-memory-enabled"],
            },
        ], log);
        const id = await ensureAgent(client as never, (m) => log.push(m));
        assert.equal(id, "a-legacy");
        const updated = client.calls.find((c) => c.op === "update");
        assert.deepEqual(updated?.tags, ["memfs:disabled"]);
    });
