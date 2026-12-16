import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/core/message_payload.dart';
import 'package:mobile/services/group_crypto.dart';
import 'package:mobile/services/group_keys.dart';

/// [GroupKeyCrypto] over one phone's in-memory keys.
class _Crypto implements GroupKeyCrypto {
  _Crypto(this.me, this.crypto);
  final String me;
  final GroupCrypto crypto;

  @override
  Future<String> distribution(String groupId) =>
      crypto.distribution(groupId, me);
  @override
  Future<void> accept(
    String groupId,
    String senderId,
    String key, {
    int senderDevice = 1,
  }) => crypto.accept(groupId, senderId, key, senderDevice: senderDevice);
  @override
  Future<bool> hasKeyFrom(
    String groupId,
    String senderId, {
    int senderDevice = 1,
  }) => crypto.hasKeyFrom(groupId, senderId, senderDevice: senderDevice);
  @override
  Future<bool> hasOwnKey(String groupId) => crypto.hasOwnKey(groupId, me);
  @override
  Future<void> rotate(String groupId) => crypto.rotate(groupId, me);
}

class _Sent {
  final String from, to, text;
  _Sent(this.from, this.to, this.text);
}

/// A few phones that can send each other direct messages.
class _World {
  final Map<String, _Phone> phones = {};
  final List<_Sent> sent = [];
  final Map<String, List<GroupMemberInfo>> groups = {};
  DateTime now = DateTime(2026, 11, 29, 12);
  bool failSending = false;

  _Phone phone(String id) => phones[id] ??= _Phone(this, id);

  int _delivered = 0;

  /// Delivers every message not yet delivered to its recipient, as the server
  /// would.
  Future<void> deliver() async {
    while (_delivered < sent.length) {
      final m = sent[_delivered++];
      final payload = MessagePayload.split(m.text).payload;
      if (payload != null) await phones[m.to]?.keys.handle(m.from, payload);
    }
  }
}

class _Phone {
  _Phone(this.world, this.id) : crypto = GroupCrypto(InMemorySenderKeyStore()) {
    keys = GroupKeys(
      crypto: _Crypto(id, crypto),
      myId: () => id,
      clock: () => world.now,
      membersOf: (group) async {
        final members = world.groups[group];
        if (members == null) throw StateError('server down');
        return members;
      },
      sendDirect: (to, text) async {
        if (world.failSending) return false;
        world.sent.add(_Sent(id, to, text));
        return true;
      },
      onKeyAccepted: (group, sender) => accepted.add('$group/$sender'),
      catchUp: (user) async {
        caughtUp.add(user);
        await waiting?.call();
      },
    );
  }

  final _World world;
  final String id;
  final GroupCrypto crypto;
  late final GroupKeys keys;
  final List<String> accepted = [];
  final List<String> caughtUp = [];

  /// What reading the direct chat would find: key messages that came while
  /// the app was closed.
  Future<void> Function()? waiting;
}

List<GroupMemberInfo> members(List<String> ids) => [
  for (final id in ids) GroupMemberInfo(id, supportsGroupE2EE: true),
];

void main() {
  const g = 'group-1';
  late _World world;
  setUp(() {
    world = _World()..groups[g] = members(['alice', 'bob', 'carol']);
  });

  test('a key message is a silent action with nothing to read', () {
    final text = MessagePayload.encode(MessagePayload.groupKeyKind, {
      'group': g,
      'skdm': 'abc',
    }, text: '');
    final parts = MessagePayload.split(text);
    expect(parts.payload!.isAction, isTrue);
    expect(parts.text, isEmpty);
    expect(GroupKeys.isKeyPayload(parts.payload), isTrue);
    expect(GroupKeys.isKeyPayload(null), isFalse);
    expect(
      GroupKeys.isKeyPayload(const MessagePayload('reaction', {})),
      isFalse,
    );
  });

  group('sharing a key', () {
    test(
      'goes to each other member, and what they get lets them read',
      () async {
        final alice = world.phone('alice'), bob = world.phone('bob');
        world.phone('carol');
        await alice.keys.shareWithAll(g);

        expect(world.sent.map((m) => m.to).toSet(), {'bob', 'carol'});
        expect(world.sent.every((m) => m.from == 'alice'), isTrue);
        await world.deliver();

        final sealed = MessageEnvelope.tryParse(
          await alice.crypto.encrypt(g, 'alice', 'hello'),
        )!;
        expect(await bob.crypto.decrypt(g, 'alice', sealed), 'hello');
        expect(bob.accepted, ['$g/alice']);
      },
    );

    test('never to ourselves', () async {
      final alice = world.phone('alice');
      await alice.keys.shareWith(g, ['alice', 'Alice']);
      expect(world.sent, isEmpty);
    });

    test('someone who can not be reached does not stop the others', () async {
      final alice = world.phone('alice');
      final bob = world.phone('bob');
      world.phone('carol');
      world.failSending = true;
      await alice.keys.shareWith(g, ['bob', 'carol']); // must not throw
      expect(world.sent, isEmpty);
      world.failSending = false;
      await alice.keys.shareWith(g, ['bob']);
      await world.deliver();
      expect(await bob.crypto.hasKeyFrom(g, 'alice'), isTrue);
    });
  });

  group('who is believed', () {
    test('a key from someone outside the group is ignored', () async {
      final bob = world.phone('bob');
      final mallory = world.phone('mallory');
      final key = await mallory.crypto.distribution(g, 'mallory');
      await bob.keys.handle(
        'mallory',
        MessagePayload(MessagePayload.groupKeyKind, {'group': g, 'skdm': key}),
      );
      expect(await bob.crypto.hasKeyFrom(g, 'mallory'), isFalse);
      expect(bob.accepted, isEmpty);
    });

    test('nothing is accepted for a group we are not in', () async {
      world.groups['other'] = members(['alice', 'carol']);
      final bob = world.phone('bob');
      final alice = world.phone('alice');
      final key = await alice.crypto.distribution('other', 'alice');
      await bob.keys.handle(
        'alice',
        MessagePayload(MessagePayload.groupKeyKind, {
          'group': 'other',
          'skdm': key,
        }),
      );
      expect(await bob.crypto.hasKeyFrom('other', 'alice'), isFalse);
    });

    test('when the members can not be checked, nothing is accepted', () async {
      final bob = world.phone('bob');
      final alice = world.phone('alice');
      final key = await alice.crypto.distribution('unknown', 'alice');
      await bob.keys.handle(
        'alice',
        MessagePayload(MessagePayload.groupKeyKind, {
          'group': 'unknown',
          'skdm': key,
        }),
      );
      expect(await bob.crypto.hasKeyFrom('unknown', 'alice'), isFalse);
    });

    test('a key that is not a key is ignored without a fuss', () async {
      final bob = world.phone('bob');
      for (final data in [
        <String, dynamic>{'group': g, 'skdm': '%%%'},
        <String, dynamic>{'group': g},
        <String, dynamic>{'skdm': 'abc'},
        <String, dynamic>{'group': g, 'skdm': 5},
        <String, dynamic>{'group': g, 'skdm': 'A' * 5000},
      ]) {
        await bob.keys.handle(
          'alice',
          MessagePayload(MessagePayload.groupKeyKind, data),
        );
      }
      expect(await bob.crypto.hasKeyFrom(g, 'alice'), isFalse);
      expect(bob.accepted, isEmpty);
    });

    test('a key we sent ourselves is not taken from the server', () async {
      final alice = world.phone('alice');
      await alice.keys.handle(
        'alice',
        MessagePayload(MessagePayload.groupKeyKind, {
          'group': g,
          'skdm': await alice.crypto.distribution(g, 'alice'),
        }),
      );
      expect(alice.accepted, isEmpty);
    });
  });

  group('asking for a key', () {
    test('the sender answers, and the key arrives', () async {
      final alice = world.phone('alice'), bob = world.phone('bob');
      await alice.crypto.distribution(g, 'alice');
      final sealed = MessageEnvelope.tryParse(
        await alice.crypto.encrypt(g, 'alice', 'you missed this'),
      )!;
      await expectLater(
        bob.crypto.decrypt(g, 'alice', sealed),
        throwsA(isA<GroupKeyMissing>()),
      );

      await bob.keys.requestFrom(g, 'alice');
      expect(world.sent.single.to, 'alice');
      await world.deliver(); // alice answers
      await world.deliver(); // bob gets the answer
      expect(bob.accepted, ['$g/alice']);

      // The key starts from where Alice is now, so it reads what comes next.
      final next = MessageEnvelope.tryParse(
        await alice.crypto.encrypt(g, 'alice', 'and this'),
      )!;
      expect(await bob.crypto.decrypt(g, 'alice', next), 'and this');
    });

    test(
      'a key already waiting in the direct chat is used instead of asking',
      () async {
        final alice = world.phone('alice'), bob = world.phone('bob');
        final key = await alice.crypto.distribution(g, 'alice');
        bob.waiting = () => bob.keys.handle(
          'alice',
          MessagePayload(MessagePayload.groupKeyKind, {
            'group': g,
            'skdm': key,
          }),
        );
        await bob.keys.requestFrom(g, 'alice');
        expect(bob.caughtUp, ['alice']);
        expect(bob.accepted, ['$g/alice']);
        expect(world.sent, isEmpty, reason: 'no need to ask Alice again');
      },
    );

    test('with nothing waiting, it looks first and then asks', () async {
      final bob = world.phone('bob');
      world.phone('alice');
      await bob.keys.requestFrom(g, 'alice');
      expect(bob.caughtUp, ['alice']);
      expect(world.sent.single.to, 'alice');
    });

    test('a failed look does not stop the request', () async {
      final bob = world.phone('bob');
      world.phone('alice');
      bob.waiting = () async => throw StateError('offline');
      await bob.keys.requestFrom(g, 'alice');
      expect(world.sent.single.to, 'alice');
    });

    test('is not repeated until a while has passed', () async {
      final bob = world.phone('bob');
      world.phone('alice');
      await bob.keys.requestFrom(g, 'alice');
      await bob.keys.requestFrom(g, 'Alice');
      expect(world.sent.length, 1);
      world.now = world.now.add(
        GroupKeys.cooldown + const Duration(seconds: 1),
      );
      await bob.keys.requestFrom(g, 'alice');
      expect(world.sent.length, 2);
    });

    test('a member can not make us send keys in a loop', () async {
      final alice = world.phone('alice');
      final request = MessagePayload(MessagePayload.groupKeyRequestKind, {
        'group': g,
      });
      await alice.keys.handle('bob', request);
      await alice.keys.handle('bob', request);
      await alice.keys.handle('bob', request);
      expect(world.sent.where((m) => m.to == 'bob').length, 1);
      world.now = world.now.add(
        GroupKeys.cooldown + const Duration(seconds: 1),
      );
      await alice.keys.handle('bob', request);
      expect(world.sent.where((m) => m.to == 'bob').length, 2);
    });

    test('someone outside the group gets no key', () async {
      final alice = world.phone('alice');
      await alice.keys.handle(
        'mallory',
        MessagePayload(MessagePayload.groupKeyRequestKind, {'group': g}),
      );
      expect(world.sent, isEmpty);
    });
  });
}
