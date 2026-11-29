import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/services/group_crypto.dart';

/// One member's phone: their own group keys, nobody else's.
GroupCrypto phone() => GroupCrypto(InMemorySenderKeyStore());

MessageEnvelope open(String content) => MessageEnvelope.tryParse(content)!;

/// Hands [from]'s current key to each of [to], as the direct messages would.
Future<void> share(
  GroupCrypto from,
  String fromId,
  String group,
  List<GroupCrypto> to,
) async {
  final key = await from.distribution(group, fromId);
  for (final phone in to) {
    await phone.accept(group, fromId, key);
  }
}

void main() {
  const gid = 'g1';

  test('a message round-trips once the sender has shared their key', () async {
    final alice = phone(), bob = phone();
    await share(alice, 'alice', gid, [bob]);

    final first = await alice.encrypt(gid, 'alice', 'hello gid');
    final second = await alice.encrypt(gid, 'alice', 'héllo 👋 again');
    expect(open(first).type, MessageEnvelope.senderKeyType);
    expect(open(first).body, isNot(contains('hello')));
    expect(await bob.decrypt(gid, 'alice', open(first)), 'hello gid');
    expect(await bob.decrypt(gid, 'alice', open(second)), 'héllo 👋 again');
  });

  test(
    'everyone in the gid reads one message, each with their own copy of the key',
    () async {
      final alice = phone(), bob = phone(), carol = phone();
      await share(alice, 'alice', gid, [bob, carol]);
      final sealed = open(await alice.encrypt(gid, 'alice', 'to all'));
      expect(await bob.decrypt(gid, 'alice', sealed), 'to all');
      expect(await carol.decrypt(gid, 'alice', sealed), 'to all');
    },
  );

  test('messages that arrive out of order are still read', () async {
    final alice = phone(), bob = phone();
    await share(alice, 'alice', gid, [bob]);
    final m1 = open(await alice.encrypt(gid, 'alice', 'one'));
    final m2 = open(await alice.encrypt(gid, 'alice', 'two'));
    final m3 = open(await alice.encrypt(gid, 'alice', 'three'));
    expect(await bob.decrypt(gid, 'alice', m3), 'three');
    expect(await bob.decrypt(gid, 'alice', m1), 'one');
    expect(await bob.decrypt(gid, 'alice', m2), 'two');
  });

  test('both members can send, each with their own key', () async {
    final alice = phone(), bob = phone();
    await share(alice, 'alice', gid, [bob]);
    await share(bob, 'bob', gid, [alice]);
    final fromBob = open(await bob.encrypt(gid, 'bob', 'hi alice'));
    expect(await alice.decrypt(gid, 'bob', fromBob), 'hi alice');
  });

  group('without the key', () {
    test('a member who never got it can not read, and it says why', () async {
      final alice = phone(), carol = phone();
      await alice.distribution(gid, 'alice');
      final sealed = open(await alice.encrypt(gid, 'alice', 'secret'));
      expect(
        carol.decrypt(gid, 'alice', sealed),
        throwsA(isA<GroupKeyMissing>()),
      );
    });

    test('a key for one gid does not open another gid', () async {
      final alice = phone(), bob = phone();
      await share(alice, 'alice', 'g1', [bob]);
      await alice.distribution('g2', 'alice');
      final inOther = open(await alice.encrypt('g2', 'alice', 'other gid'));
      expect(
        bob.decrypt('g2', 'alice', inOther),
        throwsA(isA<GroupKeyMissing>()),
      );
    });

    test(
      'a message from a key we were never given is missing a key, not a failure',
      () async {
        final alice = phone(), bob = phone();
        await share(alice, 'alice', gid, [bob]);
        await alice.rotate(gid, 'alice');
        // Alice sends with a new key that Bob has not been given.
        final sealed = open(await alice.encrypt(gid, 'alice', 'new key'));
        expect(
          bob.decrypt(gid, 'alice', sealed),
          throwsA(isA<GroupKeyMissing>()),
        );
      },
    );

    test('someone who joins later can read from then on, not before', () async {
      final alice = phone(), newcomer = phone();
      await alice.distribution(gid, 'alice');
      final before = open(await alice.encrypt(gid, 'alice', 'before'));
      await share(alice, 'alice', gid, [newcomer]);
      final after = open(await alice.encrypt(gid, 'alice', 'after'));
      expect(await newcomer.decrypt(gid, 'alice', after), 'after');
      expect(
        newcomer.decrypt(gid, 'alice', before),
        throwsA(anything),
        reason: 'what was sent before they joined stays unreadable',
      );
    });
  });

  group('rotating the key', () {
    test(
      'what was sent before can still be read by those who hold the old key',
      () async {
        final alice = phone(), bob = phone();
        await share(alice, 'alice', gid, [bob]);
        final old = open(await alice.encrypt(gid, 'alice', 'old message'));
        await alice.rotate(gid, 'alice');
        await share(alice, 'alice', gid, [bob]);
        final fresh = open(await alice.encrypt(gid, 'alice', 'new message'));
        expect(await bob.decrypt(gid, 'alice', fresh), 'new message');
        expect(await bob.decrypt(gid, 'alice', old), 'old message');
      },
    );

    test('someone removed from the gid can not read what follows', () async {
      final alice = phone(), bob = phone(), removed = phone();
      await share(alice, 'alice', gid, [bob, removed]);
      await alice.rotate(gid, 'alice');
      await share(alice, 'alice', gid, [bob]); // not the removed member
      final after = open(await alice.encrypt(gid, 'alice', 'private again'));
      expect(await bob.decrypt(gid, 'alice', after), 'private again');
      expect(
        removed.decrypt(gid, 'alice', after),
        throwsA(isA<GroupKeyMissing>()),
      );
    });

    test('rotating makes a different key', () async {
      final alice = phone();
      final first = await alice.distribution(gid, 'alice');
      expect(
        await alice.distribution(gid, 'alice'),
        first,
        reason: 'asking again without rotating gives the same key',
      );
      await alice.rotate(gid, 'alice');
      expect(await alice.hasOwnKey(gid, 'alice'), isFalse);
      expect(await alice.distribution(gid, 'alice'), isNot(first));
    });
  });

  group('accepting a key', () {
    test(
      'a key we already hold is not taken again, so nothing is lost',
      () async {
        final alice = phone(), bob = phone();
        await share(alice, 'alice', gid, [bob]);
        final m1 = open(await alice.encrypt(gid, 'alice', 'one'));
        final m2 = open(await alice.encrypt(gid, 'alice', 'two'));
        expect(await bob.decrypt(gid, 'alice', m1), 'one');
        // Alice shares again (someone asked for it), now further along.
        await share(alice, 'alice', gid, [bob]);
        expect(await bob.decrypt(gid, 'alice', m2), 'two');
      },
    );

    test('something that is not a key is refused', () async {
      final bob = phone();
      expect(bob.accept(gid, 'alice', '%%%'), throwsFormatException);
      expect(
        bob.accept(gid, 'alice', base64Encode([1, 2, 3])),
        throwsFormatException,
      );
      expect(await bob.hasKeyFrom(gid, 'alice'), isFalse);
    });

    test('ids are the same whatever their case', () async {
      final alice = phone(), bob = phone();
      final key = await alice.distribution(gid, 'Alice');
      await bob.accept('G1', 'ALICE', key);
      expect(await bob.hasKeyFrom(gid, 'alice'), isTrue);
      final sealed = open(await alice.encrypt('g1', 'alice', 'case'));
      expect(await bob.decrypt('G1', 'Alice', sealed), 'case');
    });
  });

  group('damaged or wrong messages', () {
    test('a message that was changed does not decrypt', () async {
      final alice = phone(), bob = phone();
      await share(alice, 'alice', gid, [bob]);
      final sealed = open(await alice.encrypt(gid, 'alice', 'intact'));
      final bytes = base64Decode(sealed.body);
      bytes[bytes.length ~/ 2] ^= 0xff;
      final tampered = MessageEnvelope(
        MessageEnvelope.senderKeyType,
        base64Encode(bytes),
      );
      await expectLater(
        bob.decrypt(gid, 'alice', tampered),
        throwsA(predicate((e) => e is! GroupKeyMissing)),
      );
    });

    test('a message cannot be passed off as another member\'s', () async {
      final alice = phone(), bob = phone(), carol = phone();
      await share(alice, 'alice', gid, [carol]);
      await share(bob, 'bob', gid, [carol]);
      final fromAlice = open(await alice.encrypt(gid, 'alice', 'mine'));
      await expectLater(
        carol.decrypt(gid, 'bob', fromAlice),
        throwsA(anything),
      );
    });

    test('only a gid message is read as one', () async {
      final bob = phone();
      expect(
        bob.decrypt(gid, 'alice', const MessageEnvelope(0, 'text')),
        throwsArgumentError,
      );
    });
  });
}
