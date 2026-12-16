import '../../models/message.dart';
import '../signal_service.dart';
import '../ws_service.dart';

/// Sends a direct message again when the server says the devices it was
/// encrypted for are out of date (`devices_changed`): someone linked or removed
/// a device since this phone last asked. The message is encrypted again for the
/// devices there are now, from the text this phone kept, and sent with the same
/// ID, so the server stores it once.
class DirectResender {
  /// How many times one message is sent again before it is left. The server's
  /// answer is current, so one is enough, and this only stops a loop.
  static const int maxAttempts = 3;

  /// An old count is forgotten after this long, so a later change to the
  /// devices doesn't find it used up.
  static const Duration forgetAfter = Duration(minutes: 1);

  final String Function() myId;
  final Future<Message?> Function(String messageId) loadMessage;
  final Future<void> Function(Map<String, List<int>> devices, String myId)
  syncDevices;
  final Future<DirectPayload?> Function(
    String myId,
    String receiverId,
    String text,
  )
  prepare;
  final bool Function(Map<String, dynamic> frame) emit;

  /// Saves what couldn't be sent now, so it is sent when the socket is back.
  final Future<void> Function(String messageId, Map<String, dynamic> payload)
  requeue;
  final DateTime Function() now;

  final Map<String, (int, DateTime)> _attempts = {};

  DirectResender({
    required this.myId,
    required this.loadMessage,
    required this.syncDevices,
    required this.prepare,
    required this.emit,
    required this.requeue,
    this.now = DateTime.now,
  });

  /// Sends [messageId] again for the devices in [devices] (user ID to device
  /// numbers, as the server sent them). False if it was left alone: it is
  /// gone, deleted, ran out, can't be encrypted, or was tried too often.
  Future<bool> resend(String messageId, Map<String, List<int>> devices) async {
    final seen = _attempts[messageId];
    final at = now();
    final count = seen != null && at.difference(seen.$2) < forgetAfter
        ? seen.$1 + 1
        : 1;
    if (count > maxAttempts) return false;
    _attempts[messageId] = (count, at);

    final message = await loadMessage(messageId);
    if (message == null || message.isDeleted || message.receiverId.isEmpty) {
      return false;
    }
    final life = message.expiresAt?.difference(at);
    if (life != null && life <= Duration.zero) return false;

    final me = myId();
    await syncDevices(devices, me);
    final payload = await prepare(me, message.receiverId, message.content);
    if (payload == null) return false;

    final frame = WebSocketService.chatFrame(
      messageId: messageId,
      receiverId: message.receiverId,
      content: payload.content,
      copies: payload.copies,
      replyToMessageId: message.replyToMessageId,
      silent: message.isAction,
      expiresIn: life,
    );
    if (!emit(Map.of(frame))) {
      await requeue(messageId, {
        'messageId': messageId,
        'receiverId': message.receiverId,
        'groupId': null,
        'content': payload.content,
        'copies': payload.copies,
        'replyToMessageId': message.replyToMessageId,
        'silent': message.isAction,
        'expiresIn': life?.inSeconds,
      });
    }
    return true;
  }
}
