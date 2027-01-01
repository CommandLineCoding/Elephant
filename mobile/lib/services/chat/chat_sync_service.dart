import 'dart:convert';
import 'package:flutter/material.dart';
import '../../controllers/chat/active_chat_controller.dart';
import '../../services/ws_service.dart';
import '../db_services.dart';

/// Replays messages that were written while the socket was down.
class ChatSyncService {
  final WebSocketService _ws = WebSocketService();
  bool _isSyncing = false;

  static const int _maxRetries = 5;

  /// A queued message that is encrypted again when it is sent, because what
  /// was made for it before was refused.
  static const String resendAction = 'resend_chat';
  static const String resendGroupAction = 'resend_group_chat';

  Future<void> processOfflineQueue(
    String currentUserId, {
    ActiveChatController? activeChatController,
    Future<bool> Function(String messageId)? resend,
  }) async {
    if (_isSyncing || !_ws.isConnected) return;
    _isSyncing = true;

    try {
      final db = await DatabaseHelper.instance.database;
      final pendingActions = await db.query(
        'action_queue',
        where: 'retry_count < ?',
        whereArgs: [_maxRetries],
        orderBy: 'created_at ASC',
      );

      for (final action in pendingActions) {
        if (!_ws.isConnected) break;

        final actionId = action['id'] as String;
        final type = action['action_type'] as String;
        final payload = jsonDecode(action['payload'] as String);

        bool sent = false;
        if (type == resendAction || type == resendGroupAction) {
          try {
            sent = type == resendAction
                ? await resend?.call(actionId) ?? false
                : await activeChatController?.resendGroup(
                        actionId,
                        payload['groupId'],
                      ) ??
                      false;
          } catch (e) {
            debugPrint("Couldn't send $actionId again: $e");
          }
        } else if (type == 'send_chat') {
          sent = _ws.sendChat(
            messageId: payload['messageId'],
            receiverId: payload['receiverId'],
            content: payload['content'],
            copies: _copies(payload['copies']),
            replyToMessageId: payload['replyToMessageId'],
            silent: payload['silent'] == true,
            expiresIn: _life(payload['expiresIn']),
          );
        } else if (type == 'send_group_chat') {
          sent = _ws.sendGroupChat(
            messageId: payload['messageId'],
            groupId: payload['groupId'],
            content: payload['content'],
            replyToMessageId: payload['replyToMessageId'],
            silent: payload['silent'] == true,
            expiresIn: _life(payload['expiresIn']),
          );
        }

        if (sent && await _ws.confirmsSends()) {
          // Kept until the server's message_sent arrives; if it never does,
          // it is sent again after the next reconnect.
          await Future.delayed(const Duration(milliseconds: 50));
        } else if (sent) {
          await db.update(
            'messages',
            {'sync_status': 'synced'},
            where: 'id = ?',
            whereArgs: [actionId],
          );
          await db.delete(
            'action_queue',
            where: 'id = ?',
            whereArgs: [actionId],
          );
          activeChatController?.markMessageAsSynced(actionId);
          await Future.delayed(const Duration(milliseconds: 50));
        } else {
          await db.rawUpdate(
            'UPDATE action_queue SET retry_count = retry_count + 1 WHERE id = ?',
            [actionId],
          );
          debugPrint("Queued message $actionId could not be sent");
        }
      }
    } finally {
      _isSyncing = false;
    }
  }

  /// The copies saved with a message sent to several devices, as they were.
  static List<Map<String, Object>>? _copies(Object? saved) {
    if (saved is! List) return null;
    return [
      for (final c in saved)
        {
          'user_id': (c as Map)['user_id'] as String,
          'device': c['device'] as int,
          'content': c['content'] as String,
        },
    ];
  }

  /// How long a queued disappearing message lives, in seconds, as saved.
  static Duration? _life(Object? seconds) =>
      seconds is int && seconds > 0 ? Duration(seconds: seconds) : null;
}
