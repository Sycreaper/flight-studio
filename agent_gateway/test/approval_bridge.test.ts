/// Approval bridge — the three outcomes over the tool policy:
/// computer commands denied, skills silent, L1+ data reads recorded via
/// `approval_auto`, everything else through the manual card flow.
import assert from "node:assert/strict";
import {test} from "node:test";

import {ApprovalBridge, type ApprovalBridgeDeps} from "../src/approval_bridge.js";
import type {ApprovalPort} from "../src/approval_bridge.js";

class FakeDeps implements ApprovalBridgeDeps {
    level: number | null = 1;
    conversationId: string | null = null;
    turn: string | null = null;
    port: ApprovalPort | null = null;
    readonly emitted: Array<Record<string, unknown>> = [];

    turnAiLevel(): number | null {
        return this.level;
    }

    activeConversationId(): string | null {
        return this.conversationId;
    }

    turnText(): string | null {
        return this.turn;
    }

    readonly grants: Array<{kind: string; target: string}> = [];

    grantControl(kind: "write" | "command", target: string): void {
        this.grants.push({kind, target});
    }

    approvals(): ApprovalPort | null {
        return this.port;
    }

    emit(event: Record<string, unknown>): void {
        this.emitted.push(event);
    }
}

/// Approval port whose waitForResolution settles immediately.
function instantPort(approved: boolean): ApprovalPort {
    return {
        createApproval: (tool: string, _input: unknown) =>
            ({id: `approval_${tool}`}),
        waitForResolution: async () => approved,
        isPending: () => false,
    };
}

test("computer command tools are denied before any prompt", async () => {
    const deps = new FakeDeps();
    deps.port = instantPort(true);
    const bridge = new ApprovalBridge(deps);
    const result = await bridge.handleToolApproval("Bash", {cmd: "ls"});
    assert.equal(result.behavior, "deny");
    assert.deepEqual(deps.emitted, []);
});

test("other harness tools (Read, Edit, …) go through the manual card", async () => {
    const deps = new FakeDeps();
    deps.level = 1;
    deps.port = instantPort(true);
    const bridge = new ApprovalBridge(deps);
    const result = await bridge.handleToolApproval("Read", {path: "x.txt"});
    assert.equal(result.behavior, "allow");
    const types = deps.emitted.map((e) => e.type);
    assert.deepEqual(types, [
        "approval_request",
        "phase",
        "approval_resolved",
    ]);
});

test("skills run silently — no events at all", async () => {
    const deps = new FakeDeps();
    const bridge = new ApprovalBridge(deps);
    const result = await bridge.handleToolApproval("Skill", {name: "s"});
    assert.equal(result.behavior, "allow");
    assert.deepEqual(deps.emitted, []);
});

test("L1+ data reads emit an approval_auto record and run", async () => {
    const deps = new FakeDeps();
    deps.level = 1;
    deps.conversationId = "conv-1";
    const bridge = new ApprovalBridge(deps);
    const result = await bridge.handleToolApproval(
        "mcp__flightstudio-core__weather_read",
        {icao: "ZBAA"},
    );
    assert.equal(result.behavior, "allow");
    assert.equal(deps.emitted.length, 1);
    const event = deps.emitted[0];
    assert.equal(event.type, "approval_auto");
    assert.equal(event.tool, "mcp__flightstudio-core__weather_read");
    assert.deepEqual(event.input, {icao: "ZBAA"});
    assert.equal(event.conversationId, "conv-1");
    assert.match(event.id as string, /^auto_/);
});

test("L0 data reads go through the manual card flow", async () => {
    const deps = new FakeDeps();
    deps.level = 0;
    deps.port = instantPort(true);
    const bridge = new ApprovalBridge(deps);
    const result = await bridge.handleToolApproval("weather_read", {});
    assert.equal(result.behavior, "allow");
    const types = deps.emitted.map((e) => e.type);
    assert.deepEqual(types, [
        "approval_request",
        "phase",
        "approval_resolved",
    ]);
});

test("write tools: L2 asks for the card, L3 runs without one (policy v7)",
    async () => {
        // L2 — the manual card, no content restriction.
        const l2 = new FakeDeps();
        l2.level = 2;
        l2.port = instantPort(false);
        const l2Result = await new ApprovalBridge(l2).handleToolApproval(
            "send_sim_command",
            {},
        );
        assert.equal(l2Result.behavior, "deny");
        assert.deepEqual(l2.emitted.map((e) => e.type), [
            "approval_request",
            "phase",
            "approval_resolved",
        ]);

        // L3 — full trust: no card, no request events, just an
        // approval_auto record.
        const l3 = new FakeDeps();
        l3.level = 3;
        const l3Result = await new ApprovalBridge(l3).handleToolApproval(
            "send_sim_command",
            {},
        );
        assert.equal(l3Result.behavior, "allow");
        assert.deepEqual(l3.emitted.map((e) => e.type), ["approval_auto"]);
    });

test("manual confirmation fails closed without an approval controller", async () => {
    const deps = new FakeDeps();
    deps.level = 0;
    deps.port = null;
    const bridge = new ApprovalBridge(deps);
    const result = await bridge.handleToolApproval("get_airport_data", {});
    assert.equal(result.behavior, "deny");
    assert.match(result.message, /fail-closed/);
});

test("trusted reference reads auto-allow with a record card (no prompt)", async () => {
    const savedDatarefs = process.env.FLIGHTSTUDIO_DATAREFS_PATH;
    process.env.FLIGHTSTUDIO_DATAREFS_PATH =
        "D:/X-Plane 12/Resources/plugins/DataRefs.txt";
    try {
        const deps = new FakeDeps();
        deps.level = 1;
        // No port wired — a manual card would fail closed; the trusted
        // read must NOT need it.
        deps.port = null;
        const bridge = new ApprovalBridge(deps);
        const result = await bridge.handleToolApproval("Read", {
            path: String.raw`D:\X-Plane 12\Resources\plugins\DataRefs.txt`,
        });
        assert.equal(result.behavior, "allow");
        // A record card, not an approval request.
        assert.deepEqual(deps.emitted.map((e) => e.type), ["approval_auto"]);

        // Any other file still asks the user (fail-closed without a port).
        const other = await bridge.handleToolApproval("Read", {
            path: "D:/secrets/passwords.txt",
        });
        assert.equal(other.behavior, "deny");
    } finally {
        if (savedDatarefs == null) {
            delete process.env.FLIGHTSTUDIO_DATAREFS_PATH;
        } else {
            process.env.FLIGHTSTUDIO_DATAREFS_PATH = savedDatarefs;
        }
    }
});
