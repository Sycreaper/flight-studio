import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/logging/app_log.dart';
import 'gateway_process.dart';

/// Gateway/letta API call failed — [message] carries the server's raw error
/// text (already English; shown to the user verbatim for diagnostics).
class GatewayApiException implements Exception {
  GatewayApiException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Flutter-side client for the FlightStudio Agent Gateway
/// (`agent_gateway/` — HTTP + SSE bridge to the Letta Agent SDK).
///
/// The app only speaks this small HTTP + SSE API; Letta protocol details
/// (streaming, permissions, tools, memory) live entirely in the gateway.
class GatewayClient {
  GatewayClient._();

  static final GatewayClient instance = GatewayClient._();

  static const baseUrl = 'http://127.0.0.1:8787';

  final Dio _dio = Dio()
    ..options.connectTimeout = const Duration(seconds: 5)
    ..options.receiveTimeout = const Duration(minutes: 5)
    ..interceptors.add(
      InterceptorsWrapper(
        // Bearer auth for the gateway this app spawned (token is generated
        // per spawn and passed via FLIGHTSTUDIO_GATEWAY_TOKEN). Null before
        // the first spawn — the dev-run gateway then serves unauthenticated.
        onRequest: (options, handler) {
          final token = GatewayProcess.instance.currentToken;
          if (token != null) {
            options.headers['Authorization'] = 'Bearer $token';
          }
          handler.next(options);
        },
      ),
    );

  /// Extracts the gateway's `{error: …}` (or raw) body from a dio failure.
  String _serverMessage(Object error) {
    if (error is DioException) {
      final data = error.response?.data;
      if (data is Map && data['error'] != null) {
        return '${data['error']}';
      }
      if (data != null) return '$data';
      return error.message ?? error.type.name;
    }
    return error.toString();
  }

  /// Gateway + Letta health. Returns null when unreachable.
  Future<Map<String, dynamic>?> status() async {
    try {
      final res = await _dio.get<Map<String, dynamic>>('$baseUrl/agent/status');
      return res.data;
    } on Exception catch (_) {
      return null;
    }
  }

  /// Starts one user turn. Returns `null` when accepted, otherwise the
  /// gateway's rejection reason (e.g. "a turn is already running"). When
  /// [conversationId] is given the turn runs inside that conversation of
  /// the flight assistant; [aiLevel] (0–3) is this turn's granted access
  /// level — L0 waits for manual confirmation on every tool call, L1+
  /// auto-allows data reads, write tools and other harness tools always
  /// wait for the manual card, and bash commands are always denied.
  Future<String?> sendMessage(
    String text, {
    String? conversationId,
    int? aiLevel,
    String? context,
  }) async {
    Map<String, dynamic>? body;
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/agent/message',
        data: {
          'text': text,
          'conversationId': ?conversationId,
          'aiLevel': ?aiLevel,
          'context': ?context,
        },
      );
      if (res.statusCode == 200) return null;
      body = res.data;
    } on DioException catch (e) {
      final data = e.response?.data;
      if (data is Map) body = Map<String, dynamic>.from(data);
    }
    return body?['reason'] as String? ?? body?['error'] as String? ??
        'unknown error';
  }

  /// Subscribes to the SSE event stream for [sessionId]. Returns a stream of
  /// decoded events; cancelling the subscription disconnects.
  Stream<Map<String, dynamic>> events({String sessionId = 'default'}) {
    final cancelToken = CancelToken();
    final controller = StreamController<Map<String, dynamic>>(
      onCancel: () => cancelToken.cancel(),
    );

    connect() async {
      try {
        final res = await _dio.get<ResponseBody>(
          '$baseUrl/agent/events/$sessionId',
          options: Options(
            responseType: ResponseType.stream,
            headers: {'Accept': 'text/event-stream'},
          ),
          cancelToken: cancelToken,
        );
        var eventName = '';
        res.data!.stream
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(
              (line) {
                if (line.startsWith('event: ')) {
                  eventName = line.substring(7);
                } else if (line.startsWith('data: ')) {
                  try {
                    final data =
                        jsonDecode(line.substring(6)) as Map<String, dynamic>;
                    controller.add({'event': eventName, ...data});
                  } on FormatException catch (_) {}
                }
                // Heartbeat comments (`: ping`) and blank lines are ignored.
              },
              onDone: () => controller.close(),
              onError: (Object e) => controller.addError(e),
            );
      } on Exception catch (e) {
        controller.addError(e);
        controller.close();
      }
    }

    connect();
    return controller.stream;
  }

  /// Aborts the running turn.
  Future<void> stop({String sessionId = 'default'}) async {
    try {
      await _dio.post('$baseUrl/agent/stop/$sessionId');
    } on Exception catch (_) {
      // Best-effort.
    }
  }

  /// Answers a pending tool-approval request (the permission card).
  Future<void> resolveApproval(String id, {required bool approve}) async {
    try {
      await _dio.post(
        '$baseUrl/agent/approval/$id',
        data: {'approve': approve},
      );
    } on Exception catch (e) {
      _diag('resolveApproval($id, $approve) failed: $e');
    }
  }

  /// Pushes one OpenAI-compatible credential from the key vault to the
  /// Letta runtime (official `connect_provider` protocol under the hood) and
  /// switches the agent's model. Throws [GatewayApiException] carrying the
  /// gateway/Letta error text.
  ///
  /// NOTE: the [baseUrl] parameter is the LLM endpoint carried in the
  /// payload — the gateway itself is always [GatewayClient.baseUrl]
  /// (the parameter must never shadow it in request URLs).
  Future<void> setProvider({
    required String apiKey,
    required String baseUrl,
    required String model,
    String? reasoningEffort,
  }) async {
    try {
      final res = await _dio.post(
        '${GatewayClient.baseUrl}/agent/provider',
        data: {
          'apiKey': apiKey,
          'baseUrl': baseUrl,
          'model': model,
          'reasoningEffort': ?reasoningEffort,
        },
      );
      _diag('setProvider HTTP ${res.statusCode}');
    } on DioException catch (e) {
      _diag('setProvider dio error: type=${e.type} '
          'status=${e.response?.statusCode} '
          'url=${e.requestOptions.uri} '
          'body=${e.response?.data}');
      throw GatewayApiException(_serverMessage(e));
    } on Exception catch (e) {
      _diag('setProvider error: $e');
      throw GatewayApiException(e.toString());
    }
  }

  /// Structured log entry (app-*.log).
  void _diag(String message) => AppLog.i('gw-client', message);

  /// Conversations of the flight assistant (official Letta API). Returns
  /// `id` + LLM-generated `title` (null until summarized) + `lastMessageAt`;
  /// null when the gateway is unreachable.
  Future<List<GatewayConversation>?> fetchConversations() async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        '$baseUrl/agent/conversations',
      );
      final raw = res.data?['conversations'];
      if (raw is! List) return const [];
      return raw
          .whereType<Map<String, dynamic>>()
          .map(
            (m) => GatewayConversation(
              id: m['id'] as String? ?? '',
              title: (m['title'] as String?)?.trim().isNotEmpty == true
                  ? m['title'] as String?
                  : null,
              lastMessageAt: m['lastMessageAt'] as String?,
            ),
          )
          .where((c) => c.id.isNotEmpty)
          .toList();
    } on Exception catch (_) {
      return null;
    }
  }

  /// Creates a new conversation owned by the flight assistant. Returns its
  /// id, or null when the gateway/Letta runtime is unavailable.
  Future<String?> createConversation() async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/agent/conversations',
      );
      return res.data?['id'] as String?;
    } on Exception catch (_) {
      return null;
    }
  }

  /// Deletes (archives, official API) one conversation. Best-effort.
  Future<void> deleteConversation(String id) async {
    try {
      await _dio.delete('$baseUrl/agent/conversations/$id');
    } on Exception catch (_) {
      // Best-effort — the drawer refreshes from the server list anyway.
    }
  }

  /// Conversation history from the official Letta API (the app never
  /// records chat itself). Rows are user/assistant text turns or restored
  /// tool-call records (they render as permission cards); oldest first.
  /// Returns null when the gateway is unreachable. [conversationId] scopes
  /// the query (the agent's default conversation when null).
  Future<List<HistoryRow>?> fetchHistory({String? conversationId}) async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        '$baseUrl/agent/history',
        queryParameters: {
          if (conversationId != null && conversationId.isNotEmpty)
            'conversationId': conversationId,
        },
      );
      final raw = res.data?['messages'];
      if (raw is! List) return const [];
      final rows = <HistoryRow>[];
      for (final m in raw.whereType<Map<String, dynamic>>()) {
        final role = m['role'] as String? ?? 'assistant';
        if (role == 'tool_call') {
          final tool = m['tool'] as String?;
          if (tool == null || tool.isEmpty) continue;
          final rawInput = m['input'];
          rows.add((
            role: 'tool_call',
            content: '',
            tool: tool,
            input: rawInput is Map
                ? Map<String, dynamic>.from(rawInput)
                : const {},
          ));
        } else {
          final content = m['content'] as String? ?? '';
          if (content.trim().isEmpty) continue;
          rows.add((
            role: role,
            content: content,
            tool: null,
            input: null,
          ));
        }
      }
      return rows;
    } on Exception catch (_) {
      return null;
    }
  }
  /// The approval audit trail from the gateway, newest first — optionally
  /// scoped to one conversation. Returns null when the gateway is
  /// unreachable; an empty list when no decision has been settled yet.
  Future<List<Map<String, dynamic>>?> fetchApprovalAudit({
    String? conversationId,
  }) async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        '$baseUrl/agent/approvals/audit',
        queryParameters: {
          if (conversationId != null && conversationId.isNotEmpty)
            'conversationId': conversationId,
        },
      );
      final entries = res.data?['entries'];
      if (entries is! List) return const [];
      return entries
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } on Exception catch (_) {
      return null;
    }
  }
}

/// One row of the official conversation history: a user/assistant text
/// turn ([tool] null), or a restored tool-call record. The approval
/// outcome is deliberately not part of the wire format — restored cards
/// render as neutral ended markers.
typedef HistoryRow = ({
  String role,
  String content,
  String? tool,
  Map<String, dynamic>? input,
});

/// One conversation of the flight assistant, as the drawer lists it.
class GatewayConversation {
  const GatewayConversation({
    required this.id,
    required this.title,
    required this.lastMessageAt,
  });

  final String id;

  /// LLM-generated title; null until the first exchange has been
  /// summarized (UI shows the "new chat" placeholder instead).
  final String? title;

  /// ISO timestamp of the last message (server-side); may be null.
  final String? lastMessageAt;
}
