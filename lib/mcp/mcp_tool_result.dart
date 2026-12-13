/// The result of one MCP tool execution: text content plus a REAL
/// error flag. Until now tools returned bare strings and the stdio
/// server marked everything `isError: false` unless an exception was
/// thrown — so the copilot parsed failure prose like normal output
/// (no machine-readable failure, no reliable auto-retry, success
/// telemetry counted failures as wins).
///
/// Text content stays first-class (the whole current tool surface);
/// richer content kinds (images, structured rows) extend this type
/// later without breaking callers — string tools migrate for free.
class McpToolResult {
  const McpToolResult.ok(this.text) : isError = false;
  const McpToolResult.error(this.text) : isError = true;

  /// Human/LLM-facing content. For errors this carries the reason the
  /// model should act on (suggesting the next step).
  final String text;

  /// Whether the call FAILED — surfaced as MCP `isError: true` so the
  /// harness can distinguish outcome from payload.
  final bool isError;
}
