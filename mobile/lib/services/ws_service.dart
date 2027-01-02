import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../core/constants.dart';
import 'proxy_settings.dart';

/// WebSocket link to `/api/ws`.
///
/// Liveness relies on protocol-level pings: the server pings every 54s and
/// this client pings every 25s. A missed pong closes the stream, and
/// [ChatConnectionController] reconnects. The server has no application-level
/// ping/pong event.
class WebSocketService {
  static final WebSocketService _instance = WebSocketService._internal();
  factory WebSocketService() => _instance;
  WebSocketService._internal();

  WebSocketChannel? _channel;
  bool _isConnected = false;

  ProxySettings? _watched;

  Stream<dynamic>? _broadcastStream;
  Stream<dynamic>? get stream => _broadcastStream;
  bool get isConnected => _isConnected;

  /// Whether the server on this connection confirms each message it stores
  /// ("message_sent"). Unknown until its hello frame arrives.
  bool? _confirmsSends;
  Completer<bool>? _hello;

  /// Whether a message sent on this connection counts as sent only once the
  /// server confirms it. Right after connecting this waits a moment for the
  /// server's hello; an older server sends none and doesn't confirm, so its
  /// messages count as sent when they are handed to the socket, as before.
  Future<bool> confirmsSends() async {
    final known = _confirmsSends;
    if (known != null) return known;
    final hello = _hello;
    if (hello == null) return false;
    return hello.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () => _confirmsSends ??= false,
    );
  }

  /// Reads the server's hello frame: what it does that older servers don't.
  void noteHello(Map<String, dynamic> data) {
    final features = data['features'];
    final confirms = features is List && features.contains('message_sent');
    _confirmsSends = confirms;
    final hello = _hello;
    if (hello != null && !hello.isCompleted) hello.complete(confirms);
  }

  void _forgetHello() {
    _confirmsSends = null;
    final hello = _hello;
    if (hello != null && !hello.isCompleted) hello.complete(false);
    _hello = null;
  }

  Future<bool> connect(String token) async {
    if (_isConnected) return true;
    final proxy = ProxySettings.instance;
    if (!identical(proxy, _watched)) {
      _watched?.generation.removeListener(_onProxyChanged);
      proxy.generation.addListener(_onProxyChanged);
      _watched = proxy;
    }
    final generation = proxy.generation.value;
    _forgetHello();
    _hello = Completer<bool>();
    try {
      final wsUrl = Uri.parse(
        "${Env.wsBaseUrl}?token=${Uri.encodeQueryComponent(token)}",
      );
      _channel = IOWebSocketChannel.connect(
        wsUrl,
        pingInterval: const Duration(seconds: 25),
        connectTimeout: const Duration(seconds: 10),
        customClient: proxy.httpClient(),
      );
      await _channel!.ready;
      // The proxy setting changed while connecting: this one went the old way.
      if (proxy.generation.value != generation) {
        unawaited(_channel!.sink.close());
        _channel = null;
        return false;
      }

      _broadcastStream = _channel!.stream.asBroadcastStream();
      _isConnected = true;
      debugPrint("WebSocket connected to ${Env.wsBaseUrl}");
      return true;
    } catch (e) {
      _isConnected = false;
      _channel = null;
      debugPrint("WebSocket connection failure: $e");
      return false;
    }
  }

  /// A live connection keeps the route it was opened with, so it is closed.
  /// Its listener then connects again, the new way.
  void _onProxyChanged() {
    if (_isConnected) disconnect();
  }

  /// Sends a frame. Returns false when disconnected or when the frame would
  /// exceed the server's limit (which would close the socket): 4096 bytes, or
  /// 64 KB for call setup.
  bool emit(Map<String, dynamic> payload) {
    if (!_isConnected || _channel == null) return false;

    payload.removeWhere((_, value) => value == null);
    final encoded = jsonEncode(payload);
    final limit = frameLimit(
      payload['type'],
      withCopies: payload['copies'] != null,
    );
    if (utf8.encode(encoded).length > limit) {
      debugPrint(
        "WS: frame of type ${payload['type']} exceeds the server limit",
      );
      return false;
    }

    try {
      _channel!.sink.add(encoded);
      return true;
    } catch (e) {
      debugPrint("WS: write error: $e");
      disconnect();
      return false;
    }
  }

  /// The most bytes the server takes in one frame of this [type]: 64 KB for
  /// call setup, which carries an SDP, and for a chat message sent with a copy
  /// for each device ([withCopies]), and 4096 for everything else. These match
  /// the server's `isCallSignal` and its limit for a chat frame with copies.
  static int frameLimit(Object? type, {bool withCopies = false}) =>
      _isCallSignal(type) || (type == 'chat' && withCopies)
      ? ServerLimits.maxCallFrameBytes
      : ServerLimits.maxWsFrameBytes;

  static bool _isCallSignal(Object? type) => const {
    'call_offer',
    'call_answer',
    'call_ice',
    'call_update',
    'group_call_signal',
  }.contains(type);

  static int frameSize(Map<String, dynamic> payload) {
    payload.removeWhere((_, value) => value == null);
    return utf8.encode(jsonEncode(payload)).length;
  }

  static Map<String, dynamic> chatFrame({
    required String messageId,
    String? receiverId,
    String? groupId,
    String? content,
    List<Map<String, Object>>? copies,
    String? replyToMessageId,
    bool silent = false,
    Duration? expiresIn,
  }) {
    assert(
      (content == null) != (copies == null),
      'a chat frame has content or copies, not both',
    );
    return {
      "type": "chat",
      "message_id": messageId,
      "receiver_id": receiverId,
      "group_id": groupId,
      "content": content,
      // One ciphertext for each device, when there is more than one.
      "copies": copies,
      "reply_to_message_id": replyToMessageId,
      // Only sent when set: servers before this flag ignore it.
      "silent": silent ? true : null,
      // How long a disappearing message lives; the server works out the time.
      "expires_in": expiresIn?.inSeconds,
    };
  }

  bool sendChat({
    required String messageId,
    required String receiverId,
    String? content,
    List<Map<String, Object>>? copies,
    String? replyToMessageId,
    bool silent = false,
    Duration? expiresIn,
  }) {
    return emit(
      chatFrame(
        messageId: messageId,
        receiverId: receiverId,
        content: content,
        copies: copies,
        replyToMessageId: replyToMessageId,
        silent: silent,
        expiresIn: expiresIn,
      ),
    );
  }

  bool sendGroupChat({
    required String messageId,
    required String groupId,
    required String content,
    String? replyToMessageId,
    bool silent = false,
    Duration? expiresIn,
  }) {
    return emit(
      chatFrame(
        messageId: messageId,
        groupId: groupId,
        content: content,
        replyToMessageId: replyToMessageId,
        silent: silent,
        expiresIn: expiresIn,
      ),
    );
  }

  void sendTyping({
    String? receiverId,
    String? groupId,
    required bool isTyping,
  }) {
    emit({
      "type": "typing",
      "receiver_id": receiverId,
      "group_id": groupId,
      "content": isTyping.toString(),
    });
  }

  /// Always sent, even with read receipts off: it is what marks the chat read
  /// on the server, which decides from the general and per-person settings
  /// whether the sender is told.
  void sendReadReceipt({String? receiverId, String? groupId}) {
    emit(readReceiptFrame(receiverId: receiverId, groupId: groupId));
  }

  static Map<String, dynamic> readReceiptFrame({
    String? receiverId,
    String? groupId,
  }) => {
    "type": "read_receipt",
    "receiver_id": receiverId,
    "group_id": groupId,
  };

  /// Tells the server these direct messages reached this phone, so their
  /// senders can show a second tick.
  void sendDelivered(List<String> messageIds) {
    for (final frame in deliveredFrames(messageIds)) {
      emit(frame);
    }
  }

  /// `delivered` frames for [messageIds]: the server takes at most 100 IDs in
  /// one.
  static List<Map<String, dynamic>> deliveredFrames(List<String> messageIds) {
    return [
      for (var i = 0; i < messageIds.length; i += 100)
        {
          "type": "delivered",
          "message_ids": messageIds.sublist(
            i,
            i + 100 > messageIds.length ? messageIds.length : i + 100,
          ),
        },
    ];
  }

  void sendRequestStatus({required String targetId}) {
    emit({"type": "request_status", "receiver_id": targetId});
  }

  void disconnect() {
    try {
      _channel?.sink.close();
    } catch (_) {}
    _isConnected = false;
    _channel = null;
    _broadcastStream = null;
    _forgetHello();
  }
}
