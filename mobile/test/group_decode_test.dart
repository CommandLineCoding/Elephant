import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/services/group_crypto.dart';
import 'package:mobile/services/signal_service.dart';

void main() {
  const g = 'group-1';
  late GroupCrypto alice, me;
  final asked = <String>[];

  setUp(() {
    alice = GroupCrypto(InMemorySenderKeyStore());
    me = GroupCrypto(InMemorySenderKeyStore());
    asked.clear();
    SignalService().useGroupCrypto(me);
    SignalService().onGroupKeyMissing = (group, sender) =>
        asked.add('$group/$sender');
  });
  tearDown(() => SignalService().onGroupKeyMissing = null);

  Future<String> fromAlice(String text) => alice.encrypt(g, 'alice', text);

  test('an encrypted group message is read once the key is held', () async {
    await me.accept(g, 'alice', await alice.distribution(g, 'alice'));
    final text = await SignalService().decodeIncoming(
      'alice',
      await fromAlice('hello'),
      groupId: g,
    );
    expect(text, 'hello');
    expect(asked, isEmpty);
  });

  test(
    'without the key it shows a placeholder and asks the sender for it',
    () async {
      final content = await fromAlice('hello');
      final text = await SignalService().decodeIncoming(
        'alice',
        content,
        groupId: g,
      );
      expect(text, MessageEnvelope.locked(MessageEnvelope.waitingForKey));
      expect(MessageEnvelope.isUnreadable(text), isTrue);
      expect(asked, ['$g/alice']);
    },
  );

  test('once the key arrives the same message reads', () async {
    // Alice's key as she shares it, before she sends anything.
    final key = await alice.distribution(g, 'alice');
    final content = await fromAlice('hello');
    final before = await SignalService().decodeIncoming(
      'alice',
      content,
      groupId: g,
    );
    expect(MessageEnvelope.isUnreadable(before), isTrue);

    await me.accept(g, 'alice', key);
    expect(
      await SignalService().decodeIncoming('alice', content, groupId: g),
      'hello',
    );
  });

  test('a group message without a group to read it in is not read', () async {
    final text = await SignalService().decodeIncoming(
      'alice',
      await fromAlice('hello'),
    );
    expect(MessageEnvelope.isUnreadable(text), isTrue);
    expect(text, isNot(MessageEnvelope.locked(MessageEnvelope.waitingForKey)));
    expect(asked, isEmpty, reason: 'nobody to ask without a group');
  });

  test('a damaged message is unreadable but not waiting for a key', () async {
    await me.accept(g, 'alice', await alice.distribution(g, 'alice'));
    final text = await SignalService().decodeIncoming(
      'alice',
      MessageEnvelope(MessageEnvelope.senderKeyType, 'AAAA').encode(),
      groupId: g,
    );
    expect(MessageEnvelope.isUnreadable(text), isTrue);
    expect(text, isNot(MessageEnvelope.locked(MessageEnvelope.waitingForKey)));
    expect(asked, isEmpty);
  });

  test('a plaintext group message is not shown', () async {
    expect(
      await SignalService().decodeIncoming(
        'alice',
        MessageEnvelope.plain('an old message'),
        groupId: g,
      ),
      MessageEnvelope.locked(MessageEnvelope.notEncrypted),
    );
  });
}
