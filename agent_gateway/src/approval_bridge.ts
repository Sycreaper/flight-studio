/// Tool-approval bridge — split from letta_runtime.ts. Implements the
/// official canUseTool callback semantics on top of the tool policy
/// (safety_policy_guard.ts) and the approval controller:
///
/// - bash-style command tools (Bash, exec_command, write_stdin) are
///   denied outright at every level, without any record;
/// - skills run silently — no card, no record;
/// - auto-allowed MCP data reads (L1+) run immediately but emit an
///   `approval_auto` record card inline in the transcript;
/// - every other call — L0 turns, MCP write tools, unregistered MCP
///   tools, other harness tools (Read, Edit, Task, …) — requires the
///   manual in-chat approval card;
/// - MCP calls denied by policy still emit an `approval_auto` record
///   card marked denied: EVERY MCP call leaves a card in the transcript;
/// - when no approval controller is wired, manual confirmation is
///   DENIED (fail-closed) — an unwired approval path must never fall
///   back to auto-allowing tools.
///
/// A permission card that nobody answers blocks the turn for
/// [ApprovalTimeoutMs] (timeout → deny).

import {
    evaluateToolCall,
    grantedLevelFromEnv,
    isMcpQualified,
    isTrustedReferenceRead,
    type SafetyLevel,
} from "./safety_policy_guard.js";
import {
    appendApprovalAudit,
    type ApprovalOutcome,
} from "./approval_audit.js";
import {type GrantParams} from "./letta_runtime.js";
import {log} from "./logger.js";

/// A permission card that nobody answers blocks the turn this long.
export const ApprovalTimeoutMs = 300_000;

export interface ApprovalPort {
    createApproval: (tool: string, input: unknown) => { id: string };
    waitForResolution: (id: string, timeoutMs: number) => Promise<boolean>;
    /// Whether [id] is still unresolved (distinguishes a timeout from an
    /// explicit user denial after waitForResolution settles false).
    isPending: (id: string) => boolean;
}

export interface ApprovalBridgeDeps {
    /// AI access level (L0–L3) requested for the live turn; null = the
    /// FLIGHTSTUDIO_AI_LEVEL environment default.
    turnAiLevel(): number | null;
    /// Conversation the live turn runs in (null = agent default);
    /// approval events are tagged with it so Flutter routes the card.
    activeConversationId(): string | null;
    /// The user text that started the live turn (context anchor for the
    /// approval audit; null between turns).
    turnText(): string | null;
    /// Mints the Bridge-side control grant for a settled WRITE/COMMAND
    /// tool call, bound to the exact requested parameters. Awaited before
    /// "allow": a mint that did not land (Bridge down, refused, error)
    /// DENIES the tool call — the grant gate must never race execution.
    /// Returns whether the Bridge accepted the grant.
    grantControl(
        kind: "write" | "command",
        target: string,
        params: GrantParams,
    ): Promise<boolean>;
    approvals(): ApprovalPort | null;
    emit(event: Record<string, unknown>): void;
}

export class ApprovalBridge {
    private autoSeq = 0;

    constructor(private readonly deps: ApprovalBridgeDeps) {}

    /// Appends one settled decision to the approval audit trail
    /// (best-effort; see approval_audit.ts).
    private audit(
        tool: string,
        input: Record<string, unknown>,
        outcome: ApprovalOutcome,
        granted: SafetyLevel,
        reason: string,
    ): void {
        void appendApprovalAudit({
            conversationId: this.deps.activeConversationId(),
            tool,
            input,
            outcome,
            grantedLevel: granted,
            reason,
            turnExcerpt: this.deps.turnText(),
        });
    }

    /// Official canUseTool bridge: emit `approval_request` on SSE, wait
    /// for the Flutter card (or timeout → deny). Unknown/hanging
    /// requests never auto-allow.
    async handleToolApproval(
        toolName: string,
        toolInput: Record<string, unknown>,
    ): Promise<{ behavior: "allow" | "deny"; message: string }> {
        const granted = (this.deps.turnAiLevel() != null
            ? (this.deps.turnAiLevel() as SafetyLevel)
            : grantedLevelFromEnv());
        const guard = evaluateToolCall(toolName, granted);
        if (!guard.allowed) {
            log.warn(
                "approval", "denied by safety policy:", guard.reason,
            );
            this.audit(
                toolName, toolInput, "policy-denied", granted, guard.reason,
            );
            // EVERY MCP call is recorded — even a policy denial surfaces
            // as an already-resolved (denied) card in the transcript.
            // Bash-style command denials stay unrecorded.
            if (isMcpQualified(toolName)) {
                const conversationId = this.deps.activeConversationId();
                this.deps.emit({
                    type: "approval_auto",
                    id: `auto_${Date.now()}_${++this.autoSeq}`,
                    tool: toolName,
                    input: toolInput,
                    denied: true,
                    ...(conversationId != null ? {conversationId} : {}),
                });
            }
            return {behavior: "deny", message: guard.reason};
        }
        // Skills run silently — no card, no record.
        if (guard.silent) {
            log.info("approval", "skill allowed:", toolName);
            this.audit(
                toolName,
                toolInput,
                "silent-allowed",
                granted,
                "skill usage — always allowed",
            );
            return {
                behavior: "allow",
                message: "skill usage — always allowed",
            };
        }
        // Trusted reference reads (the official DataRefs.txt/Commands.txt
        // the app injects): auto-allowed with a record card at EVERY
        // level — the copilot must look names up instead of guessing, and
        // a manual card per lookup would defeat that. EXACT path match
        // only; every other file still asks the card.
        if (isTrustedReferenceRead(toolName, toolInput)) {
            log.info("approval", "trusted reference read:", toolName);
            const conversationId = this.deps.activeConversationId();
            this.audit(
                toolName,
                toolInput,
                "auto-allowed",
                granted,
                "trusted reference catalog read",
            );
            this.deps.emit({
                type: "approval_auto",
                id: `auto_${Date.now()}_${++this.autoSeq}`,
                tool: toolName,
                input: toolInput,
                ...(conversationId != null ? {conversationId} : {}),
            });
            return {
                behavior: "allow",
                message: "trusted reference catalog read — auto-allowed",
            };
        }
        // Auto-allowed data reads (L1+) still RECORD the call: an
        // `approval_auto` event renders an inline, already-resolved card
        // in the transcript at the tool-call position.
        if (guard.autoAllowed) {
            const conversationId = this.deps.activeConversationId();
            this.audit(
                toolName, toolInput, "auto-allowed", granted, guard.reason,
            );
            this.deps.emit({
                type: "approval_auto",
                id: `auto_${Date.now()}_${++this.autoSeq}`,
                tool: toolName,
                input: toolInput,
                ...(conversationId != null ? {conversationId} : {}),
            });
            log.info("approval", "auto-allowed tool:", toolName);
            // L3 write auto-allow: mint the Bridge grant bound to the exact
            // requested parameters, then (and only then) allow. A mint that
            // did not land DENIES the call — the Bridge gate must never
            // race the tool execution.
            if (guard.kind === "write") {
                const minted = await this.mintGrantFor(toolInput);
                if (!minted) {
                    this.audit(
                        toolName, toolInput, "fail-closed", granted,
                        "bridge grant mint failed — control refused",
                    );
                    return {
                        behavior: "deny",
                        message: "control refused: the FlightStudio bridge "
                            + "did not accept this action (grant mint failed)",
                    };
                }
            }
            return {
                behavior: "allow",
                message: "auto-allowed (L1+ data read)",
            };
        }
        const approvals = this.deps.approvals();
        if (approvals == null) {
            log.warn(
                "approval",
                "no approval controller wired — failing closed for tool:",
                toolName,
            );
            this.audit(
                toolName,
                toolInput,
                "fail-closed",
                granted,
                "no approval UI available",
            );
            return {
                behavior: "deny",
                message: "no approval UI available — tool call denied " +
                    "(fail-closed)",
            };
        }
        const req = approvals.createApproval(toolName, toolInput);
        log.info("approval", "request", req.id, "tool:", toolName);
        const conversationId = this.deps.activeConversationId();
        this.deps.emit({
            type: "approval_request",
            id: req.id,
            tool: toolName,
            input: toolInput,
            ...(conversationId != null ? {conversationId} : {}),
        });
        this.deps.emit({
            type: "phase",
            phase: "waitingApproval",
            detail: toolName,
        });
        const approved = await approvals.waitForResolution(
            req.id,
            ApprovalTimeoutMs,
        );
        log.info("approval", "resolved", req.id, "→", approved ? "allow" : "deny");
        // A false resolution is either an explicit user Deny or the 300 s
        // timeout — the request still sitting in the pending list (nothing
        // resolved it) distinguishes the timeout.
        const timedOut = !approved && approvals.isPending(req.id);
        this.audit(
            toolName,
            toolInput,
            timedOut ? "denied-timeout" : approved ? "approved" : "denied",
            granted,
            timedOut
                ? "no answer within the approval timeout"
                : approved
                    ? "approved by user"
                    : "denied by user",
        );
        this.deps.emit({
            type: "approval_resolved",
            id: req.id,
            approved,
            ...(conversationId != null ? {conversationId} : {}),
        });
        if (approved) {
            // Manual card allowed a WRITE/COMMAND: mint the matching
            // Bridge grant bound to the exact requested parameters (the
            // tool call's IPC write consumes it). A mint that did not
            // land DENIES the call — the user approved an action, not a
            // bypass of the Bridge gate.
            if (this.toolKindOf(toolName) === "write") {
                const minted = await this.mintGrantFor(toolInput);
                if (!minted) {
                    this.audit(
                        toolName, toolInput, "fail-closed", granted,
                        "bridge grant mint failed — control refused",
                    );
                    return {
                        behavior: "deny",
                        message: "control refused: the FlightStudio bridge "
                            + "did not accept this action (grant mint "
                            + "failed — nothing was sent to the simulator)",
                    };
                }
            }
            return {behavior: "allow", message: "approved by user"};
        }
        return {behavior: "deny", message: "denied by user"};
    }

    /// Mints the grant for one write/command tool input with the exact
    /// kind + target + parameters the tool call will re-send to the Bridge:
    /// a `command` field means a command tool (kind "command", duration
    /// bound), anything else with a `dataref` means a dataref write (kind
    /// "write", value bound). Empty/absent targets fail the mint.
    private async mintGrantFor(
        toolInput: Record<string, unknown>,
    ): Promise<boolean> {
        const command = toolInput["command"];
        if (typeof command === "string" && command.length > 0) {
            const duration = toolInput["duration"];
            return this.deps.grantControl(
                "command",
                command,
                {duration: typeof duration === "number" ? duration : 0},
            );
        }
        const dataref = toolInput["dataref"];
        if (typeof dataref !== "string" || dataref.length === 0) {
            // No control target at all — nothing to authorize.
            log.warn("approval", "grant mint refused: no command/dataref target");
            return Promise.resolve(false);
        }
        const value = toolInput["value"];
        return this.deps.grantControl(
            "write",
            dataref,
            {value: typeof value === "number" ? value : undefined},
        );
    }

    /// Re-evaluates the tool against the ladder to get its REGISTERED
    /// kind ("write" | "read" | null) — the guard already ran, this is
    /// a second cheap lookup for the grant decision.
    private toolKindOf(toolName: string): "write" | "read" | null {
        return evaluateToolCall(toolName, grantedLevelFromEnv()).kind;
    }
}
