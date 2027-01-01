import 'dart:convert';

import 'mention.dart';
import 'message_payload.dart';
import 'message_summary.dart';

/// Wire format of the `content` field the server relays opaquely:
/// `{"type": <int>, "ciphertext": "<base64 or text>"}`.
///
/// `type == 0` carries plaintext (group messages from before group encryption).
/// `type == 4` is a group message encrypted with the sender's group key. Any
/// other type is a libsignal `CiphertextMessage` type for direct messages.
class MessageEnvelope {
  static const int plaintextType = 0;

  /// A group message end-to-end encrypted with the sender's group key (a
  /// libsignal `SenderKeyMessage`). See docs/GROUP_E2EE.md.
  static const int senderKeyType = 4;

  /// Prefix of local placeholders shown when content can't be decrypted.
  static const String lockedPrefix = '🔒 ';

  final int type;
  final String body;

  const MessageEnvelope(this.type, this.body);

  bool get isPlaintext => type == plaintextType;

  bool get isSenderKey => type == senderKeyType;

  /// A libsignal message for one device: `whisperType` (2) or `prekeyType` (3).
  /// Nothing else is accepted in a direct chat.
  bool get isSignal => type == 2 || type == 3;

  String encode() => jsonEncode({'type': type, 'ciphertext': body});

  static String plain(String text) =>
      MessageEnvelope(plaintextType, text).encode();

  static MessageEnvelope? tryParse(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (!trimmed.startsWith('{') || !trimmed.contains('ciphertext')) {
      return null;
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) return null;
      final type = decoded['type'];
      final body = decoded['ciphertext'];
      if (type is! int || body is! String) return null;
      return MessageEnvelope(type, body);
    } catch (_) {
      return null;
    }
  }

  /// True when [content] is still encrypted or is an undecryptable placeholder,
  /// i.e. it must not be cached or shown as readable text.
  static bool isUnreadable(String content) {
    if (content.startsWith(lockedPrefix)) return true;
    final envelope = tryParse(content);
    return envelope != null && !envelope.isPlaintext;
  }

  /// Best-effort readable text without touching Signal state: plaintext
  /// envelopes are unwrapped, encrypted ones become [fallback].
  static String preview(
    String content, {
    String fallback = '🔒 Encrypted message',
  }) {
    final envelope = tryParse(content);
    final body = envelope == null
        ? content
        : envelope.isPlaintext
        ? envelope.body
        : null;
    if (body == null) return fallback;
    final parts = MessagePayload.split(body);
    return plainMentions(summarizeMessage(parts.text, parts.payload));
  }

  /// The placeholder for a group message whose key hasn't reached us yet.
  static const String waitingForKey = 'Waiting for the encryption key';

  static String locked(String reason) => '$lockedPrefix$reason';

  /// Shown for a direct message that didn't arrive encrypted.
  static const String notEncrypted =
      "This message wasn't encrypted, so it isn't shown";

  /// Stands in for a quoted text that hasn't been decrypted on this phone.
  static const String hiddenQuote = '${lockedPrefix}Encrypted message';
}
