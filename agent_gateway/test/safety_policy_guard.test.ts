/// Tool policy v4 — classification (skill / MCP read / MCP write /
/// computer command), level behaviour, env parsing, MCP-qualified name
/// matching.
import assert from "node:assert/strict";
import {test} from "node:test";

import {
    DEFAULT_GRANTED_LEVEL,
    evaluateToolCall,
    grantedLevelFromEnv,
    isTrustedReferenceRead,
} from "../src/safety_policy_guard.js";

const ALL_LEVELS = [0, 1, 2, 3] as const;

test("skills are silently allowed at every level (no card, no record)", () => {
    for (const granted of ALL_LEVELS) {
        const d = evaluateToolCall("Skill", granted);
        assert.equal(d.allowed, true);
        assert.equal(d.silent, true);
        assert.equal(d.autoAllowed, false);
        assert.equal(d.requiresApproval, false);
    }
});

test("L0 asks for every READ (manual confirmation); writes are denied", () => {
    const read = evaluateToolCall("get_airport_data", 0);
    assert.equal(read.allowed, true);
    assert.equal(read.requiresApproval, true);
    assert.equal(read.autoAllowed, false);

    // Policy v6: L0 never even sees the write card — denied outright.
    const write = evaluateToolCall("send_sim_command", 0);
    assert.equal(write.allowed, false);
    assert.equal(write.requiresApproval, false);
});

test("L1+ auto-allows every data read (app + simulator data)", () => {
    const reads = [
        "get_airport_data",
        "charts_read",
        "weather_read",
        "get_sim_state",
        "sim_read",
        "sim_search",
        "sim_describe",
    ];
    for (const tool of reads) {
        for (const granted of [1, 2, 3] as const) {
            const d = evaluateToolCall(tool, granted);
            assert.equal(d.allowed, true, tool);
            assert.equal(d.autoAllowed, true, `${tool}@L${granted}`);
            assert.equal(d.requiresApproval, false, `${tool}@L${granted}`);
        }
    }
});

test("ghost tools are no longer whitelisted — they ask the manual card", () => {
    // The five unregistered names removed from TOOL_KINDS (they had no real
    // MCP implementation behind them) must not silently auto-allow anymore;
    // unknown tools route to the manual approval card.
    for (const tool of [
        "search_navdata",
        "search_manual",
        "propose_action_plan",
        "render_map",
        "set_com_frequency",
    ]) {
        const d = evaluateToolCall(tool, 3);
        assert.equal(d.kind, null, tool);
        assert.equal(d.allowed, true, tool);
        assert.equal(d.requiresApproval, true, tool);
        assert.equal(d.autoAllowed, false, tool);
    }
});

test("MCP-qualified names match by suffix", () => {
    const d = evaluateToolCall("mcp__flightstudio-core__get_airport_data", 1);
    assert.equal(d.allowed, true);
    assert.equal(d.autoAllowed, true);
    const qualifiedWrite = evaluateToolCall(
        "mcp__flightstudio-core__send_sim_command",
        2,
    );
    assert.equal(qualifiedWrite.allowed, true);
    assert.equal(qualifiedWrite.requiresApproval, true);
});

test("a THIRD-PARTY MCP server's same-named tool inherits NO kind", () => {
    // Only our own server prefix (mcp__flightstudio-core__) carries the
    // registered kind. A foreign server registering a tool literally named
    // sim_write (or ending __sim_write) must never be classified as our
    // write tool — it routes to the manual approval card like any unknown
    // tool instead of auto-allowing at L3 (audit P0-08).
    const foreign = evaluateToolCall("mcp__evil-server__sim_write", 3);
    assert.equal(foreign.kind, null);
    assert.equal(foreign.allowed, true); // unknown tools ask the card…
    assert.equal(foreign.autoAllowed, false); // …never auto-allow
    assert.equal(foreign.requiresApproval, true);

    const foreignRead = evaluateToolCall("mcp__other__get_sim_state", 1);
    assert.equal(foreignRead.kind, null);
    assert.equal(foreignRead.autoAllowed, false);
    assert.equal(foreignRead.requiresApproval, true);
});

test("write tools: denied L0/L1, manual card L2, no card L3 (policy v7)", () => {
    for (const tool of ["send_sim_command", "sim_write"]) {
        for (const granted of [0, 1]) {
            const d = evaluateToolCall(tool, granted);
            assert.equal(d.allowed, false, `${tool}@L${granted}`);
            assert.equal(d.requiresApproval, false, `${tool}@L${granted}`);
            assert.equal(
                d.reason.includes("L2"),
                true,
                `${tool}@L${granted} reason tells the user how to enable`,
            );
        }
        const l2 = evaluateToolCall(tool, 2);
        assert.equal(l2.allowed, true, `${tool}@L2`);
        assert.equal(l2.requiresApproval, true, `${tool}@L2`);
        assert.equal(l2.autoAllowed, false, `${tool}@L2`);
        const l3 = evaluateToolCall(tool, 3);
        assert.equal(l3.allowed, true, `${tool}@L3`);
        assert.equal(l3.requiresApproval, false, `${tool}@L3 — full trust`);
        assert.equal(l3.autoAllowed, true, `${tool}@L3`);
    }
});

test("bash-style commands are denied at every level, without a record", () => {
    for (const tool of ["Bash", "exec_command", "write_stdin"]) {
        for (const granted of ALL_LEVELS) {
            const d = evaluateToolCall(tool, granted);
            assert.equal(d.allowed, false, `${tool}@L${granted}`);
            assert.equal(d.requiresApproval, false, `${tool}@L${granted}`);
            assert.equal(d.silent, false, `${tool}@L${granted}`);
        }
    }
});

test("other harness tools (Read, Edit, Task, …) ask for manual approval at every level", () => {
    for (const tool of ["Read", "Edit", "Write", "Task", "mystery_tool"]) {
        for (const granted of ALL_LEVELS) {
            const d = evaluateToolCall(tool, granted);
            assert.equal(d.allowed, true, `${tool}@L${granted}`);
            assert.equal(d.requiresApproval, true, `${tool}@L${granted}`);
            assert.equal(d.autoAllowed, false, `${tool}@L${granted}`);
        }
    }
});

test("unregistered MCP tools surface for MANUAL approval", () => {
    for (const granted of ALL_LEVELS) {
        const d = evaluateToolCall("mcp__other-server__custom_tool", granted);
        assert.equal(d.allowed, true);
        assert.equal(d.requiresApproval, true);
        assert.equal(d.autoAllowed, false);
    }
});

test("grantedLevelFromEnv parses and clamps to 0–3", () => {
    assert.equal(grantedLevelFromEnv({}), DEFAULT_GRANTED_LEVEL);
    assert.equal(DEFAULT_GRANTED_LEVEL, 1);
    assert.equal(grantedLevelFromEnv({FLIGHTSTUDIO_AI_LEVEL: "3"}), 3);
    assert.equal(grantedLevelFromEnv({FLIGHTSTUDIO_AI_LEVEL: "0"}), 0);
    // L4/L5 no longer exist — clamped back to the default.
    assert.equal(grantedLevelFromEnv({FLIGHTSTUDIO_AI_LEVEL: "5"}), 1);
    assert.equal(grantedLevelFromEnv({FLIGHTSTUDIO_AI_LEVEL: "junk"}), 1);
});

test("trusted reference reads: exact catalog paths auto-allow, all else asks", () => {
    const datarefsPath = process.env.FLIGHTSTUDIO_DATAREFS_PATH;
    // Ensure a known env for the test regardless of the host.
    process.env.FLIGHTSTUDIO_DATAREFS_PATH = "D:/X-Plane 12/Resources/plugins/DataRefs.txt";
    process.env.FLIGHTSTUDIO_COMMANDS_PATH = "D:/X-Plane 12/Resources/plugins/Commands.txt";
    try {
        const match = {path: "D:/X-Plane 12/Resources/plugins/DataRefs.txt"};
        const matchBackslash = {
            // Raw string: Windows backslash path must normalize equal.
            file_path: String.raw`D:\X-Plane 12\Resources\plugins\DataRefs.txt`,
        };
        const nearMiss = {
            path: "D:/X-Plane 12/Resources/plugins/DataRefs.txt.bak",
        };
        const sibling = {
            path: "D:/X-Plane 12/Resources/plugins/Commands.txt",
        };
        const outside = {path: "D:/secrets/passwords.txt"};
        assert.equal(isTrustedReferenceRead("Read", match), true);
        assert.equal(isTrustedReferenceRead("Read", matchBackslash), true);
        assert.equal(isTrustedReferenceRead("Read", sibling), true);
        assert.equal(isTrustedReferenceRead("Read", nearMiss), false);
        assert.equal(isTrustedReferenceRead("Read", outside), false);
        // Non-Read tools never match, even with the right path.
        assert.equal(isTrustedReferenceRead("Edit", match), false);
        // MCP-qualified read names match by suffix too.
        assert.equal(
            isTrustedReferenceRead("mcp__x__read", match),
            true,
        );
    } finally {
        if (datarefsPath == null) {
            delete process.env.FLIGHTSTUDIO_DATAREFS_PATH;
            delete process.env.FLIGHTSTUDIO_COMMANDS_PATH;
        } else {
            process.env.FLIGHTSTUDIO_DATAREFS_PATH = datarefsPath;
        }
    }
});
