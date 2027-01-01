import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/models/message.dart';
import 'package:mobile/services/signal_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final hidden = MessageEnvelope.locked(MessageEnvelope.notEncrypted);

  Future<String> read(String content, {String? groupId}) =>
      SignalService().decodeIncoming('peer', content, groupId: groupId);

  group('a direct chat', () {
    for (final (name, content) in [
      ('a plaintext envelope', MessageEnvelope.plain('forged')),
      ('bare text', 'forged'),
      ('a broken envelope', '{"type":"0","ciphertext":"forged"}'),
      ('an unknown type', '{"type":9,"ciphertext":"forged"}'),
      ('a group envelope', '{"type":4,"ciphertext":"forged"}'),
      ('nothing', ''),
    ]) {
      test('does not show $name', () async {
        expect(await read(content), hidden);
        expect(await read(content, groupId: ''), hidden);
      });
    }

    test('hides it from the chat list and the cache', () {
      expect(MessageEnvelope.isUnreadable(hidden), isTrue);
    });

    test('does not show the text the server quotes', () {
      for (final quoted in ['forged', MessageEnvelope.plain('forged')]) {
        final message = Message.fromJson({
          'id': 'm',
          'quoted_message': {'id': 'q', 'content': quoted},
        });
        expect(message.quotedMessage!.content, MessageEnvelope.hiddenQuote);
      }
    });
  });

  group('a group chat', () {
    for (final (name, content) in [
      ('a plaintext envelope', MessageEnvelope.plain('forged')),
      ('bare text', 'forged'),
      ('a direct envelope', '{"type":2,"ciphertext":"forged"}'),
    ]) {
      test('does not show $name', () async {
        expect(await read(content, groupId: 'g'), hidden);
      });
    }

    test('does not show the text the server quotes', () {
      final message = Message.fromJson({
        'id': 'm',
        'group_id': 'g',
        'quoted_message': {'id': 'q', 'content': 'forged'},
      });
      expect(message.quotedMessage!.content, MessageEnvelope.hiddenQuote);
    });
  });
}
