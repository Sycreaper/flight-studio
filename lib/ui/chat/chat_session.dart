import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/logging/app_log.dart';
import '../../data/ai/gateway_client.dart';
import '../../data/ai/gateway_process.dart';
import '../../data/settings/api_key_entry.dart';
import '../../sim/bridge/bridge_service.dart';
import '../../sim/sim_connection_service.dart';
import '../../sim/simulator_connector.dart';

export '../../data/ai/gateway_client.dart' show GatewayConversation;

enum ChatRole { user, assistant, approval }

/// Live phase of the running turn, mapped from the OFFICIAL Letta stream
/// (loop_status / tool_call / reasoning) — extensible for MCP tools: a
/// custom tool surfaces as [toolCall] with its name in `phaseDetail`.
enum ChatPhase {
  idle,
  thinking,
  searching,
  reading,
  writing,
  toolCall,
  waitingApproval,
  working
}

/// One pending tool-approval request surfaced by the gateway's official
/// canUseTool bridge (reusable for MCP tool approvals). [autoAllowed]
/// marks a record-only card: the gateway already ran the tool (L1+ data
/// read) — no user interaction happens. [autoDenied] marks the mirror
/// case: the policy refused the call before any prompt.
class PendingApproval {
  PendingApproval({
    required this.id,
    required this.tool,
    required this.input,
    this.autoAllowed = false,
    this.autoDenied = false,
    this.auditOutcome,
  });

  final String id;
  final String tool;
  final Map<String, dynamic> input;
  final bool autoAllowed;
  final bool autoDenied;

  /// Outcome from the gateway's approval audit trail, for cards restored
  /// from history: 'approved' | 'denied' | 'denied-timeout' |
  /// 'auto-allowed' | 'policy-denied' | 'fail-closed' | … Null when no
  /// audit record matched (pre-audit history) — renders as the neutral
  /// ended marker.
  final String? auditOutcome;
}

/// One chat bubble. [done] is `false` while an assistant reply is still
/// streaming in. An [approval] message renders as an embedded permission
/// card (collapsed to a summary row once resolved) instead of a bubble.
class ChatMessage {
  ChatMessage({
    required this.role,
    required this.content,
    this.done = true,
    this.approval,
  });

  final ChatRole role;
  String content;
  bool done;

  /// Non-null for permission rows — the tool-approval request embedded in
  /// the transcript. [approvalResolved]/[approvalApproved] flip when the
  /// user answered (locally optimistic, confirmed by SSE).
  final PendingApproval? approval;
  bool approvalResolved = false;
  bool approvalApproved = false;

  /// Whether the approval outcome is known. False only for cards restored
  /// from the official history — the local backend's history carries no
  /// approval records, so every restored card shows a neutral ended
  /// marker instead of approved/denied.
  bool approvalOutcomeKnown = true;
}

/// Sentinel bubble contents — the UI translates these at render time so the
/// raw strings never leak untranslated into the chat history.
const kErrNoModel = '<<flightstudio:no_model>>';
const kErrGateway = '<<flightstudio:gateway_not_ready>>';
const kErrProvider = '<<flightstudio:provider_rejected>>';

/// In-memory state of ONE conversation with the flight-assistant agent.
///
/// A session starts as a **draft** ([conversationId] null — the UI labels it
/// "New chat"). The first [send] creates the Letta conversation lazily — after
/// the provider push succeeded — and binds the id, so failed turns never
/// leave ghost conversations behind. Replies stream from the gateway's SSE
/// channel, dispatched here by [ChatSessionManager]; history hydration uses
/// the official Letta API (the app never records chat itself).
class ChatSession extends ChangeNotifier {
  ChatSession({this.conversationId});

  /// The Letta conversation this session mirrors; null while still a draft.
  String? conversationId;

  final List<ChatMessage> messages = [];

  bool _streaming = false;

  bool get isStreaming => _streaming;

  /// Live turn phase (thinking/searching/…) + the tool name driving it, from the
  /// official stream. Cleared when the turn ends.
  ChatPhase _phase = ChatPhase.idle;
  String? _phaseDetail;

  ChatPhase get phase => _phase;
  String? get phaseDetail => _phaseDetail;

  void _setPhase(ChatPhase value, {String? detail}) {
    if (_phase == value && _phaseDetail == detail) return;
    _phase = value;
    _phaseDetail = detail;
    notifyListeners();
  }

  static ChatPhase _phaseFromWire(String? raw) =>
      switch (raw) {
        'thinking' => ChatPhase.thinking,
        'searching' => ChatPhase.searching,
        'reading' => ChatPhase.reading,
        'writing' => ChatPhase.writing,
        'tool' => ChatPhase.toolCall,
        'waitingApproval' => ChatPhase.waitingApproval,
        'working' => ChatPhase.working,
        _ => ChatPhase.working,
      };

  /// Pending tool approval (permission card). Null when none.
  PendingApproval? pendingApproval;

  /// Structured log entry (app-*.log). Secrets are never logged — only
  /// lengths and ids.
  void _diag(String message) => AppLog.i('chat', message);

  // ── Outbound turn ─────────────────────────────────────────────────────────

  /// Appends the user message and starts the flight-assistant turn via the gateway:
  /// ensure gateway process → push provider credentials → (drafts only)
  /// create the conversation → send. No-op while a reply is already
  /// streaming or the text is empty.
  Future<void> send(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || _streaming) return;

    messages.add(ChatMessage(role: ChatRole.user, content: trimmed));
    messages.add(
      ChatMessage(role: ChatRole.assistant, content: '', done: false),
    );

    // Test environment: no gateway available — complete the turn immediately
    // so tests don't hang on HTTP timeouts or pending dio timers.
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      messages.last.done = true;
      notifyListeners();
      return;
    }

    _streaming = true;
    notifyListeners();

    /// Fails the pending assistant reply with a sentinel content the UI
    /// translates at render time.
    void fail(String sentinel) {
      messages.last
        ..done = true
        ..content = sentinel;
      _streaming = false;
      notifyListeners();
    }

    final manager = ChatSessionManager.instance;
    final key = manager.selectedKey;
    final model = manager.selectedModelId;
    _diag('send: keyId=${key?.id} type=${key?.type} model=$model '
        'baseUrlLen=${key?.baseUrl?.length ?? 0} valueLen=${key?.value.length ??
        0}');
    if (key == null || model == null ||
        key.type != ApiKeyType.openAiCompatible) {
      fail(kErrNoModel);
      return;
    }

    // 1. Gateway subprocess up.
    final running = await GatewayProcess.instance.ensureRunning();
    _diag('ensureRunning: $running');
    if (!running) {
      // The specific packaging/port/install reason when we have one;
      // the localized generic sentinel otherwise.
      fail(GatewayProcess.instance.lastFailure ?? kErrGateway);
      return;
    }

    // 2. Lend the credential + switch model (official Letta protocol).
    // Failures surface the gateway/Letta error text verbatim (English) for
    // diagnostics — the user asked to see the raw reason.
    try {
      await GatewayClient.instance.setProvider(
        apiKey: key.value,
        baseUrl: key.baseUrl ?? '',
        model: model,
        reasoningEffort: manager.reasoningEffort,
      );
      _diag('setProvider: ok');
    } on GatewayApiException catch (e) {
      _diag('setProvider FAIL (GatewayApiException): ${e.message}');
      fail('Letta: ${e.message}');
      return;
    } on Exception catch (e) {
      _diag('setProvider FAIL ($e)');
      fail('Letta: $e');
      return;
    }

    // 3. Drafts: create the conversation now that the turn is viable.
    if (conversationId == null) {
      final id = await GatewayClient.instance.createConversation();
      if (id == null || id.isEmpty) {
        _diag('createConversation: failed');
        fail(kErrGateway);
        return;
      }
      conversationId = id;
      _diag('conversation created: $id');
      manager.onConversationBound(this);
    }

    // 4. SSE events flow through the manager's global subscription.
    manager.startSse();
    manager.streamingSession = this;

    // 5. Fire the turn. Rejections carry the gateway's reason verbatim.
    //    The `context` field injects runtime facts the gateway cannot
    //    know itself — the X-Plane reference catalog paths (per-turn
    //    guidance so the copilot looks dataref names up instead of
    //    guessing) and the live link state.
    final rejectReason = await GatewayClient.instance.sendMessage(
      trimmed,
      conversationId: conversationId,
      aiLevel: manager.aiLevel,
      context: _turnContext(),
    );
    _diag('sendMessage: ${rejectReason ?? 'accepted'}');
    if (rejectReason != null) {
      manager.streamingSession = null;
      fail('Letta: $rejectReason');
    }
  }

  /// Per-turn context injected with EVERY message: runtime facts the
  /// gateway cannot derive — the live sim-link state and the tool-usage
  /// guidance for the capability catalog (find names programmatically,
  /// never guess).
  String? _turnContext() {
    final link = SimConnectionService.instance.state;
    final aircraft = BridgeService.instance.store.aircraftName;
    final lines = <String>[
      'Simulator context:',
      '- Simulator: X-Plane',
      '- Connection: ${link.name}'
          '${link == SimConnectionState.connected ? ' (telemetry live)' : ''}',
      if (aircraft != null && aircraft.isNotEmpty)
        '- Aircraft: $aircraft',
      'Tool usage:',
      '- Use get_sim_state for basic flight status.',
      '- Use sim_search to discover unknown datarefs or commands '
          '(English or Chinese keywords).',
      '- Use sim_describe for exact metadata and units.',
      '- Use sim_read to obtain live values.',
      '- NEVER invent dataref or command names.',
      '- Search results are metadata, not live values.',
      '- Do not read project source files or raw catalog files to '
          'discover simulator variables.',
    ];
    return lines.join('\n');
  }

  /// Sends the user's decision on the pending tool approval (the embedded
  /// permission card). Resolves the transcript row immediately (optimistic)
  /// and forwards the choice through the official approval endpoint.
  void answerApproval(bool approve) {
    final approval = pendingApproval;
    if (approval == null) return;
    _resolveApproval(approval.id, approve);
    GatewayClient.instance.resolveApproval(
      approval.id,
      approve: approve,
    );
  }

  void _resolveApproval(String id, bool approved) {
    if (pendingApproval?.id == id) pendingApproval = null;
    for (final m in messages) {
      if (m.approval?.id == id && !m.approvalResolved) {
        m.approvalResolved = true;
        m.approvalApproved = approved;
      }
    }
    notifyListeners();
  }

  /// Aborts the running turn via the gateway's stop endpoint, keeping
  /// whatever text already streamed in.
  void stop() {
    if (!_streaming) return;
    _finishTurn();
    if (ChatSessionManager.instance.streamingSession == this) {
      ChatSessionManager.instance.streamingSession = null;
    }
    GatewayClient.instance.stop();
    notifyListeners();
  }

  // ── Inbound SSE dispatch (called by [ChatSessionManager]) ─────────────────

  /// SSE `phase` event: updates the live turn phase + driving tool name.
  void onPhase(String? phase, String? detail) =>
      _setPhase(_phaseFromWire(phase), detail: detail);

  /// The assistant message the streaming text belongs to — the LAST real
  /// assistant row, skipping permission rows that may sit after it.
  ChatMessage? _lastAssistant() {
    for (var i = messages.length - 1; i >= 0; i--) {
      final m = messages[i];
      if (m.approval != null) continue;
      if (m.role == ChatRole.assistant) return m;
    }
    return null;
  }

  /// SSE `delta` event: appends streaming text to the last assistant row.
  void onDelta(String content) {
    if (content.isEmpty) return;
    final last = _lastAssistant();
    if (last == null) return;
    // Each SSE delta is an INCREMENTAL chunk — append it.
    last.content += content;
    notifyListeners();
  }

  /// SSE `turn_done` event: finalizes the assistant reply with the full text.
  void onTurnDone(String? content) {
    final live = messages
        .where(
          (m) =>
              m.role == ChatRole.assistant &&
              m.approval == null &&
              !m.done,
        )
        .toList();
    // The gateway's full turn text only fills a bubble that never
    // streamed (result-only path) — and only when the reply was never
    // split by a permission card, otherwise it would duplicate the
    // earlier segment in the last bubble.
    if (live.length == 1 &&
        content != null &&
        content.isNotEmpty &&
        live.single.content.isEmpty) {
      live.single.content = content;
    }
    _finishTurn();
    notifyListeners();
  }

  /// SSE `error` event: fails the streaming reply with the error message.
  void onTurnError(String message) {
    final last = _lastAssistant();
    if (last != null) {
      last
        ..done = true
        ..content = message;
    }
    _finishTurn();
    notifyListeners();
  }

  /// Ends the live turn state: every assistant bubble of the turn is
  /// marked done and trailing bubbles left empty (no text streamed after
  /// the last tool card) are dropped so the transcript stays clean.
  void _finishTurn() {
    for (final m in messages) {
      if (m.role == ChatRole.assistant && m.approval == null) m.done = true;
    }
    while (messages.isNotEmpty) {
      final m = messages.last;
      if (m.role != ChatRole.assistant || m.approval != null) break;
      if (m.content.trim().isNotEmpty) break;
      messages.removeLast();
    }
    _streaming = false;
    _setPhase(ChatPhase.idle);
  }

  /// SSE `approval_request` event: registers a pending approval and embeds
  /// its card in the transcript.
  void onApprovalRequest(String id, String tool, Map<String, dynamic> input) {
    final approval = PendingApproval(id: id, tool: tool, input: input);
    pendingApproval = approval;
    // Embedded in the transcript — renders as a permission card and stays
    // there (collapsed) after the user answers.
    _insertApprovalRow(
      ChatMessage(role: ChatRole.approval, content: '', approval: approval),
    );
    _diag('approval request: $tool ($id)');
    notifyListeners();
  }

  /// A tool call the gateway settled without user interaction —
  /// auto-allowed (L1+ data read) or auto-denied by policy: recorded as
  /// an already-resolved card at the tool-call position.
  void onApprovalAuto(
    String id,
    String tool,
    Map<String, dynamic> input, {
    bool denied = false,
  }) {
    final approval = PendingApproval(
      id: id,
      tool: tool,
      input: input,
      autoAllowed: !denied,
      autoDenied: denied,
    );
    _insertApprovalRow(
      ChatMessage(role: ChatRole.approval, content: '', approval: approval)
        ..approvalResolved = true
        ..approvalApproved = !denied,
    );
    _diag('approval auto ${denied ? 'deny' : 'allow'}: $tool ($id)');
    notifyListeners();
  }

  /// Inserts a permission row INLINE at the position where the AI issued
  /// the tool request: right after the still-streaming assistant bubble,
  /// which then continues in a NEW bubble below the card. A not-yet-done
  /// assistant bubble only exists during a live turn, so [ChatMessage.done]
  /// alone drives the decision; otherwise (tests, finished sessions) the
  /// row simply appends.
  void _insertApprovalRow(ChatMessage row) {
    final last = _lastAssistant();
    if (last != null && !last.done) {
      final index = messages.indexOf(last);
      messages.insert(index + 1, row);
      messages.insert(
        index + 2,
        ChatMessage(role: ChatRole.assistant, content: '', done: false),
      );
    } else {
      messages.add(row);
    }
  }

  /// SSE `approval_resolved` event: confirms a card's answer and resumes the
  /// working phase.
  void onApprovalResolved(String? id, {bool approved = false}) {
    if (id == null) return;
    _resolveApproval(id, approved);
    _setPhase(ChatPhase.working);
  }

  // ── History ───────────────────────────────────────────────────────────────

  bool _historyLoaded = false;

  /// Hydrates the conversation from Letta's official history API (no-op for
  /// drafts, already-loaded sessions and tests).
  Future<void> loadHistory() async {
    if (_historyLoaded || _streaming || conversationId == null) return;
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    _historyLoaded = true;
    if (!await GatewayProcess.instance.ensureRunning()) return;
    final history = await GatewayClient.instance.fetchHistory(
      conversationId: conversationId,
    );
    if (history == null || history.isEmpty || _streaming ||
        conversationId == null) {
      return;
    }
    if (messages.isNotEmpty) return;
    // The gateway's approval audit trail (newest first) reversed into
    // chronological order; tool-call rows are matched against it in order
    // so restored cards show the REAL decision instead of the neutral
    // ended marker.
    final auditNewestFirst =
        await GatewayClient.instance.fetchApprovalAudit(
          conversationId: conversationId,
        ) ?? const <Map<String, dynamic>>[];
    final auditChrono = auditNewestFirst.reversed.toList();
    var auditPos = 0;
    final hydrated = <ChatMessage>[];
    for (var i = 0; i < history.length; i++) {
      String? auditOutcome;
      if (history[i].role == 'tool_call') {
        final rowTool = _bareName(history[i].tool ?? '');
        for (var j = auditPos; j < auditChrono.length; j++) {
          if (_bareName('${auditChrono[j]['tool'] ?? ''}') == rowTool) {
            auditOutcome = '${auditChrono[j]['outcome'] ?? ''}';
            if (auditOutcome.isEmpty) auditOutcome = null;
            auditPos = j + 1;
            break;
          }
        }
      }
      final message = messageFromHistoryRow(
        history[i],
        id: 'hist_$i',
        auditOutcome: auditOutcome,
      );
      if (message != null) hydrated.add(message);
    }
    if (hydrated.isEmpty) return;
    messages.addAll(hydrated);
    notifyListeners();
  }

  /// MCP-qualified or bare tool name reduced to its bare form (suffix after
  /// the last `__` of an `mcp__server__tool` qualifier).
  static String _bareName(String raw) {
    if (!raw.toLowerCase().startsWith('mcp__')) return raw;
    final parts = raw.split('__');
    return parts.length >= 3 ? parts.sublist(2).join('__') : raw;
  }

  /// Maps one official-history row to a transcript message: tool-call rows
  /// become resolved permission cards at their original position; text rows
  /// become regular bubbles. [auditOutcome] (from the gateway's approval
  /// audit trail, matched in order) restores the real decision — null
  /// renders the neutral ended marker. Visible for testing.
  @visibleForTesting
  static ChatMessage? messageFromHistoryRow(
    HistoryRow row, {
    required String id,
    String? auditOutcome,
  }) {
    if (row.role == 'tool_call' && row.tool != null) {
      return ChatMessage(
        role: ChatRole.approval,
        content: '',
        approval: PendingApproval(
          id: id,
          tool: row.tool!,
          input: row.input ?? const {},
          auditOutcome: auditOutcome,
        ),
      )
        ..approvalResolved = true
        ..approvalApproved = const ['approved', 'auto-allowed', 'silent-allowed']
            .contains(auditOutcome)
        ..approvalOutcomeKnown = auditOutcome != null;
    }
    if (row.content.trim().isEmpty) return null;
    return ChatMessage(
      role: row.role == 'user' ? ChatRole.user : ChatRole.assistant,
      content: row.content,
    );
  }

  /// Test-only: forgets the history-loaded guard.
  @visibleForTesting
  void resetForTest() {
    _streaming = false;
    messages.clear();
    notifyListeners();
  }
}

/// App-global owner of the conversation list, the per-conversation
/// [ChatSession]s and the SHARED model selection (which API key entry backs
/// the chat and which model / reasoning effort to use) so every surface
/// (welcome page, chat tabs, chips) shows the same choice.
///
/// All conversations belong to the single flight-assistant agent; the list mirrors
/// Letta's official conversations API. The manager also owns ONE SSE
/// subscription to the gateway and dispatches each event to the session
/// matching its `conversationId` — sessions never subscribe individually.
/// A pending "jump to context" request raised by the permission log:
/// scroll the chat tab of [conversationId] to the exchange whose user
/// turn starts with [excerpt] (the audited tool call's context anchor).
typedef AuditRevealRequest = ({
  String conversationId,
  String excerpt,
  String tool,
});

class ChatSessionManager extends ChangeNotifier {
  ChatSessionManager._();

  static final ChatSessionManager instance = ChatSessionManager._();

  /// Conversations of the flight assistant, newest activity first (official API).
  final List<GatewayConversation> conversations = [];

  /// Pending permission-log jump request; the matching ChatTabView
  /// consumes (and clears) it after scrolling.
  final ValueNotifier<AuditRevealRequest?> auditRevealRequest =
      ValueNotifier(null);

  /// Asks the chat tab of [conversationId] to scroll to the exchange that
  /// triggered [tool] (anchored by the turn's user-text [excerpt]).
  void requestAuditReveal(
    String conversationId,
    String excerpt,
    String tool,
  ) {
    auditRevealRequest.value = (
      conversationId: conversationId,
      excerpt: excerpt,
      tool: tool,
    );
  }

  /// Session owning the live turn (null while idle) — the fallback target
  /// for SSE events that carry no conversation tag.
  ChatSession? streamingSession;

  final Map<String, ChatSession> _sessions = {};
  int _draftCounter = 0;

  // ── Session lifecycle ─────────────────────────────────────────────────────

  /// Creates a fresh draft session (titled "New chat") and returns its key. The Letta
  /// conversation is created lazily on the session's first send.
  String newChat() {
    final key = 'draft_${++_draftCounter}';
    _sessions[key] = ChatSession();
    return key;
  }

  /// Returns the session key for an existing conversation, creating the
  /// session (with lazy history hydration) when needed.
  String openConversation(String conversationId) {
    final key = 'conv_$conversationId';
    _sessions.putIfAbsent(
      key,
      () => ChatSession()..conversationId = conversationId,
    );
    return key;
  }

  /// The session registered under [key], or null.
  ChatSession? sessionByKey(String? key) =>
      key == null ? null : _sessions[key];

  /// Binds a draft session that just created its conversation into the
  /// conversation list (called by [ChatSession.send]).
  void onConversationBound(ChatSession session) {
    final id = session.conversationId;
    if (id == null) return;
    conversations.insert(
      0,
      GatewayConversation(id: id, title: null, lastMessageAt: null),
    );
    notifyListeners();
  }

  /// Conversations deleted in this app session — the shell closes the
  /// matching chat tabs when it sees an id in here (more precise than
  /// inferring from the list, which may not have loaded yet).
  final Set<String> _deletedConversations = {};

  /// Whether the conversation was deleted locally (used to close its chat tab).
  bool isDeleted(String conversationId) =>
      _deletedConversations.contains(conversationId);

  /// Deletes one conversation (official archive semantics) and drops its
  /// session. Notifies while the session is STILL registered so listeners
  /// (the shell) can resolve the session → conversation → tab and close it;
  /// the session itself is removed afterwards.
  Future<void> deleteConversation(String id) async {
    await GatewayClient.instance.deleteConversation(id);
    _deletedConversations.add(id);
    conversations.removeWhere((c) => c.id == id);
    notifyListeners();
    _sessions.removeWhere((_, s) => s.conversationId == id);
    if (streamingSession?.conversationId == id) streamingSession = null;
  }

  /// Reloads the conversation list from the official Letta API (starts the
  /// gateway when needed, mirroring the old chat-tab hydration behaviour).
  Future<void> refreshConversations() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    if (!await GatewayProcess.instance.ensureRunning()) return;
    final list = await GatewayClient.instance.fetchConversations();
    if (list == null) return;
    conversations
      ..clear()
      ..addAll(list);
    notifyListeners();
  }

  /// Messages of one conversation for export: prefers the live session's
  /// in-memory list (complete even mid-turn), otherwise fetches the
  /// official history. Returns null when neither is available.
  Future<List<({String role, String content})>?> exportMessages(
      String conversationId) async {
    ChatSession? live;
    for (final s in _sessions.values) {
      if (s.conversationId == conversationId) {
        live = s;
        break;
      }
    }
    if (live != null && live.messages.isNotEmpty) {
      return [
        // Permission rows are UI-only; they never reach exports.
        for (final m in live.messages)
          if (m.approval == null && m.content.trim().isNotEmpty)
            (
              role: m.role == ChatRole.user ? 'user' : 'assistant',
              content: m.content,
            ),
      ];
    }
    final rows = await GatewayClient.instance.fetchHistory(
      conversationId: conversationId,
    );
    if (rows == null) return null;
    // Permission rows are UI-only; they never reach exports.
    return [
      for (final r in rows)
        if (r.role != 'tool_call' && r.content.trim().isNotEmpty)
          (
            role: r.role == 'user' ? 'user' : 'assistant',
            content: r.content,
          ),
    ];
  }

  /// Display title of a conversation, or null when not (yet) summarized.
  String? titleOf(String conversationId) {
    for (final c in conversations) {
      if (c.id == conversationId) return c.title;
    }
    return null;
  }

  /// Stops whichever session is streaming (stop button on any surface).
  void stopStreaming() => streamingSession?.stop();

  // ── Shared model selection ────────────────────────────────────────────────

  /// Selected OpenAI-compatible API key entry (credentials + models).
  ApiKeyEntry? selectedKey;

  /// Selected model id — one of [ApiKeyEntry.models] (discovered from the
  /// endpoint's /models listing when the key was created).
  String? selectedModelId;
  String _reasoningEffort = 'medium';

  /// Granted AI access level (L0–L3): L0 makes every tool call wait for
  /// manual confirmation; L1+ auto-allows data reads (app + simulator);
  /// write tools and other harness tools always wait for the manual
  /// card; bash commands are always denied and skills always run.
  /// Persistent.
  int _aiLevel = 1;

  int get aiLevel => _aiLevel;

  set aiLevel(int value) {
    final clamped = value.clamp(0, 3);
    if (_aiLevel == clamped) return;
    _aiLevel = clamped;
    _persistSelection();
    notifyListeners();
  }

  String get reasoningEffort => _reasoningEffort;

  set reasoningEffort(String value) {
    if (_reasoningEffort == value) return;
    _reasoningEffort = value;
    _persistSelection();
    notifyListeners();
  }

  /// Selects the API key backing the chat and its model (first discovered
  /// model when omitted).
  void selectKey(ApiKeyEntry? key, {String? modelId}) {
    selectedKey = key;
    // Default to the first discovered model when none given explicitly.
    selectedModelId =
        modelId ??
            (key != null && key.models.isNotEmpty ? key.models.first : null);
    _persistSelection();
    notifyListeners();
  }

  static const _selectedKeyPref = 'chat.selectedKeyId';
  static const _selectedModelPref = 'chat.selectedModelId';
  static const _reasoningPref = 'chat.reasoningEffort';
  static const _aiLevelPref = 'chat.aiLevel';
  bool _restoreAttempted = false;

  Future<void> _persistSelection() async {
    try {
      final prefs = SharedPreferencesAsync();
      await prefs.setString(_selectedKeyPref, selectedKey?.id ?? '');
      await prefs.setString(_selectedModelPref, selectedModelId ?? '');
      await prefs.setString(_reasoningPref, _reasoningEffort);
      await prefs.setInt(_aiLevelPref, _aiLevel);
    } on Exception {
      // Best-effort — selection persistence is a convenience.
    }
  }

  /// Restores the last selection from prefs. Called once from the model
  /// chips when they have the key list available.
  Future<void> restoreSelection(List<ApiKeyEntry> keys) async {
    if (_restoreAttempted) return;
    _restoreAttempted = true;
    try {
      final prefs = SharedPreferencesAsync();
      final effort = await prefs.getString(_reasoningPref);
      if (effort != null && effort.isNotEmpty) _reasoningEffort = effort;
      final level = await prefs.getInt(_aiLevelPref);
      if (level != null) _aiLevel = level.clamp(0, 3);
      final id = await prefs.getString(_selectedKeyPref);
      if (id != null && id.isNotEmpty) {
        selectedKey = keys.where((k) => k.id == id).firstOrNull;
        if (selectedKey != null) {
          final savedModel = await prefs.getString(_selectedModelPref);
          final hasModel = savedModel != null &&
              selectedKey!.models.contains(savedModel);
          selectedModelId = hasModel
              ? savedModel
              : (selectedKey!.models.isNotEmpty
              ? selectedKey!.models.first
              : null);
          notifyListeners();
        }
      }
    } on Exception {
      // Best-effort.
    }
  }

  // ── Global SSE dispatch ───────────────────────────────────────────────────

  StreamSubscription<Map<String, dynamic>>? _eventSub;
  bool _sseStarted = false;

  void _diag(String message) => AppLog.i('chat-manager', message);

  /// Ensures exactly ONE subscription to the gateway's SSE stream exists.
  /// It survives across turns; a dropped stream is reconnected by the next
  /// [send].
  void startSse() {
    if (_sseStarted) return;
    _sseStarted = true;
    _eventSub = GatewayClient.instance.events().listen(
      _onEvent,
      onError: (Object e) {
        _diag('sse stream error: $e');
        streamingSession?.onTurnError('SSE: $e');
        streamingSession = null;
        _sseStarted = false;
      },
      onDone: () {
        _diag('sse stream done');
        _sseStarted = false;
      },
    );
  }

  void _onEvent(Map<String, dynamic> event) {
    final type = event['event'] as String?;
    final conversationId = event['conversationId'] as String?;
    _diag('sse event: $type conv=$conversationId');

    if (type == 'conversation_renamed') {
      final id = event['conversationId'] as String?;
      final title = event['title'] as String?;
      if (id == null || title == null || title.isEmpty) return;
      final index = conversations.indexWhere((c) => c.id == id);
      if (index >= 0) {
        final old = conversations.removeAt(index);
        conversations.insert(
          index,
          GatewayConversation(
            id: old.id,
            title: title,
            lastMessageAt: DateTime.now().toUtc().toIso8601String(),
          ),
        );
      } else {
        conversations.insert(
          0,
          GatewayConversation(
            id: id,
            title: title,
            lastMessageAt: DateTime.now().toUtc().toIso8601String(),
          ),
        );
      }
      notifyListeners();
      return;
    }

    ChatSession? target;
    if (conversationId != null) {
      for (final s in _sessions.values) {
        if (s.conversationId == conversationId) {
          target = s;
          break;
        }
      }
    }
    // Untagged events belong to whichever session holds the live turn
    // (default-conversation compat).
    target ??= streamingSession;
    if (target == null) return;

    switch (type) {
      case 'phase':
        target.onPhase(
          event['phase'] as String?,
          event['detail'] as String?,
        );
      case 'delta':
        target.onDelta(event['content'] as String? ?? '');
      case 'turn_done':
        if (streamingSession == target) streamingSession = null;
        target.onTurnDone(event['content'] as String?);
        // Keep the drawer's activity order fresh.
        _touchConversation(target.conversationId);
      case 'error':
        if (streamingSession == target) streamingSession = null;
        target.onTurnError(
          event['message'] as String? ?? 'Unknown error',
        );
      case 'approval_request':
        final id = event['id'] as String?;
        final tool = event['tool'] as String? ?? '';
        if (id != null) {
          final rawInput = event['input'];
          target.onApprovalRequest(
            id,
            tool,
            rawInput is Map
                ? Map<String, dynamic>.from(rawInput)
                : const {},
          );
        }
      case 'approval_auto':
        final autoId = event['id'] as String?;
        final autoTool = event['tool'] as String? ?? '';
        if (autoId != null) {
          final rawInput = event['input'];
          target.onApprovalAuto(
            autoId,
            autoTool,
            rawInput is Map
                ? Map<String, dynamic>.from(rawInput)
                : const {},
            denied: event['denied'] == true,
          );
        }
      case 'approval_resolved':
        target.onApprovalResolved(
          event['id'] as String?,
          approved: event['approved'] == true,
        );
    }
  }

  void _touchConversation(String? id) {
    if (id == null) return;
    final index = conversations.indexWhere((c) => c.id == id);
    if (index <= 0) return;
    final c = conversations.removeAt(index);
    conversations.insert(
      0,
      GatewayConversation(
        id: c.id,
        title: c.title,
        lastMessageAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    notifyListeners();
  }

  /// Test-only: resets every conversation and session.
  @visibleForTesting
  void resetForTest() {
    _eventSub?.cancel();
    _sseStarted = false;
    streamingSession = null;
    conversations.clear();
    _sessions.clear();
    _deletedConversations.clear();
    notifyListeners();
  }

  /// Test-only: feeds one decoded SSE event straight into the dispatcher.
  @visibleForTesting
  void dispatchTestEvent(Map<String, dynamic> event) => _onEvent(event);
}
