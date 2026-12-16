import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/core/message_payload.dart';
import 'package:mobile/services/group_crypto.dart';
import 'package:mobile/services/group_keys.dart';

MessageEnvelope open(String content) => MessageEnvelope.tryParse(content)!;

GroupCrypto phone() => GroupCrypto(InMemorySenderKeyStore());

void main() {
  const gid = 'g1';

  group('two devices of one person in a group', () {
    test('each has a key of its own, and both are read', () async {
      final alice1 = phone(), alice2 = phone(), bob = phone();
      await bob.accept(
        gid,
        'alice',
        await alice1.distribution(gid, 'alice', device: 1),
        senderDevice: 1,
      );
      await bob.accept(
        gid,
        'alice',
        await alice2.distribution(gid, 'alice', device: 2),
        senderDevice: 2,
      );

      final m1 = open(
        await alice1.encrypt(gid, 'alice', 'from one', device: 1),
      );
      final m2 = open(
        await alice2.encrypt(gid, 'alice', 'from two', device: 2),
      );

      expect(await bob.decrypt(gid, 'alice', m1, senderDevice: 1), 'from one');
      expect(await bob.decrypt(gid, 'alice', m2, senderDevice: 2), 'from two');
    });

    test(
      'a message is read only with the key of the device that sent it',
      () async {
        final alice1 = phone(), alice2 = phone(), bob = phone();
        await bob.accept(
          gid,
          'alice',
          await alice1.distribution(gid, 'alice', device: 1),
          senderDevice: 1,
        );
        final m2 = open(
          await alice2.encrypt(gid, 'alice', 'from two', device: 2),
        );

        // Bob has device 1's key, not device 2's: he can't read this.
        expect(
          () => bob.decrypt(gid, 'alice', m2, senderDevice: 2),
          throwsA(isA<GroupKeyMissing>()),
        );
        // And device 1's key is not a way in to device 2's message.
        expect(
          () => bob.decrypt(gid, 'alice', m2, senderDevice: 1),
          throwsA(isA<Object>()),
        );
      },
    );

    test('are told apart when asking whether a key is held', () async {
      final alice1 = phone(), alice2 = phone(), bob = phone();
      expect(await bob.hasKeyFrom(gid, 'alice', senderDevice: 1), isFalse);

      await bob.accept(
        gid,
        'alice',
        await alice1.distribution(gid, 'alice', device: 1),
        senderDevice: 1,
      );

      expect(await bob.hasKeyFrom(gid, 'alice', senderDevice: 1), isTrue);
      expect(await bob.hasKeyFrom(gid, 'alice', senderDevice: 2), isFalse);
      expect(await alice2.hasOwnKey(gid, 'alice', device: 2), isFalse);
      await alice2.distribution(gid, 'alice', device: 2);
      expect(await alice2.hasOwnKey(gid, 'alice', device: 2), isTrue);
      expect(await alice2.hasOwnKey(gid, 'alice', device: 1), isFalse);
    });

    test('rotating one device\'s key leaves the other\'s alone', () async {
      final alice =
          phone(); // one store holding both devices' keys, for the test
      await alice.distribution(gid, 'alice', device: 1);
      await alice.distribution(gid, 'alice', device: 2);

      await alice.rotate(gid, 'alice', device: 2);

      expect(await alice.hasOwnKey(gid, 'alice', device: 1), isTrue);
      expect(await alice.hasOwnKey(gid, 'alice', device: 2), isFalse);
    });

    test('the first device behaves as it always did', () async {
      final alice = phone(), bob = phone();
      await bob.accept(gid, 'alice', await alice.distribution(gid, 'alice'));
      final m = open(await alice.encrypt(gid, 'alice', 'hello'));
      expect(await bob.decrypt(gid, 'alice', m), 'hello');
      expect(await bob.hasKeyFrom(gid, 'alice'), isTrue);
      expect(await alice.hasOwnKey(gid, 'alice'), isTrue);
    });
  });

  group('sharing group keys between devices', () {
    late _World world;
    setUp(() {
      world = _World()
        ..groups[gid] = [
          for (final id in ['alice', 'bob'])
            GroupMemberInfo(id, supportsGroupE2EE: true),
        ];
    });

    test(
      'a key reaches every device of a member, and our own other devices',
      () async {
        final a1 = world.phone('alice', 1), a2 = world.phone('alice', 2);
        final b1 = world.phone('bob', 1), b2 = world.phone('bob', 2);

        await a1.keys.shareWith(gid, ['bob']);
        await world.deliver();

        expect(
          await b1.crypto.hasKeyFrom(gid, 'alice', senderDevice: 1),
          isTrue,
        );
        expect(
          await b2.crypto.hasKeyFrom(gid, 'alice', senderDevice: 1),
          isTrue,
        );
        expect(
          await a2.crypto.hasKeyFrom(gid, 'alice', senderDevice: 1),
          isTrue,
          reason: 'our other device can read what this one sends',
        );
      },
    );

    test('a key from this very device is not kept', () async {
      final a1 = world.phone('alice', 1);
      world.phone('alice', 2);
      world.phone('bob', 1);
      await a1.keys.shareWith(gid, ['bob']);
      await world.deliver();
      // The sync copy only goes to the other devices.
      expect(world.deliveredTo('alice', 1), isEmpty);
      final key = await a1.crypto.distribution(gid, 'alice', device: 1);
      final payload = MessagePayload.split(
        MessagePayload.encode(MessagePayload.groupKeyKind, {
          'group': gid,
          'skdm': key,
        }, text: ''),
      ).payload!;
      await a1.keys.handle('alice', payload, senderDevice: 1);
      expect(a1.accepted, isEmpty);
    });

    test(
      'a device linked later asks for the keys it lacks and gets them',
      () async {
        final a1 = world.phone('alice', 1);
        final b1 = world.phone('bob', 1);
        await a1.keys.shareWith(gid, ['bob']);
        await b1.keys.shareWith(gid, ['alice']);
        await world.deliver();
        // Alice links a second device afterwards: no one has sent it anything.
        final a2 = world.phone('alice', 2);
        expect(
          await a2.crypto.hasKeyFrom(gid, 'bob', senderDevice: 1),
          isFalse,
        );

        await a2.keys.requestFrom(gid, 'bob');
        await world.deliver();

        expect(await a2.crypto.hasKeyFrom(gid, 'bob', senderDevice: 1), isTrue);
      },
    );

    test(
      'a device asks its own account\'s other device for the key it lacks',
      () async {
        final a1 = world.phone('alice', 1), a2 = world.phone('alice', 2);
        world.phone('bob', 1);
        // a2 can't read a message that device 1 of its own account sent.
        expect(
          await a2.crypto.hasKeyFrom(gid, 'alice', senderDevice: 1),
          isFalse,
        );

        await a2.keys.requestFrom(gid, 'alice');
        await world.deliver();

        expect(a2.caughtUp, ['alice']);
        expect(
          await a2.crypto.hasKeyFrom(gid, 'alice', senderDevice: 1),
          isTrue,
        );
        expect(
          a1.accepted,
          isEmpty,
          reason: 'the device that answered kept nothing',
        );
      },
    );

    test(
      'every device of the sender answers a request with its own key',
      () async {
        final a1 = world.phone('alice', 1), a2 = world.phone('alice', 2);
        final b1 = world.phone('bob', 1);
        await a1.crypto.distribution(gid, 'alice', device: 1);
        await a2.crypto.distribution(gid, 'alice', device: 2);

        await b1.keys.requestFrom(gid, 'alice');
        await world.deliver();

        expect(
          await b1.crypto.hasKeyFrom(gid, 'alice', senderDevice: 1),
          isTrue,
        );
        expect(
          await b1.crypto.hasKeyFrom(gid, 'alice', senderDevice: 2),
          isTrue,
        );
      },
    );

    test(
      'a key from someone not in the group is ignored whatever the device',
      () async {
        final b1 = world.phone('bob', 1);
        final mallory = world.phone('mallory', 3);
        final key = await mallory.crypto.distribution(
          gid,
          'mallory',
          device: 3,
        );
        final payload = MessagePayload.split(
          MessagePayload.encode(MessagePayload.groupKeyKind, {
            'group': gid,
            'skdm': key,
          }, text: ''),
        ).payload!;

        await b1.keys.handle('mallory', payload, senderDevice: 3);

        expect(
          await b1.crypto.hasKeyFrom(gid, 'mallory', senderDevice: 3),
          isFalse,
        );
      },
    );
  });
}

class _Sent {
  final String fromId, toId, text;
  final int fromDevice;
  _Sent(this.fromId, this.fromDevice, this.toId, this.text);
}

/// Phones, several to a person, that send each other direct messages the way
/// the server fans them out: to every device of the receiver, and to the
/// sender's other devices.
class _World {
  final Map<String, _Phone> phones = {};
  final List<_Sent> sent = [];
  final Map<String, List<GroupMemberInfo>> groups = {};
  final Map<String, List<String>> _log = {};
  int _delivered = 0;

  _Phone phone(String id, int device) =>
      phones['$id/$device'] ??= _Phone(this, id, device);

  List<String> deliveredTo(String id, int device) =>
      _log['$id/$device'] ?? const [];

  Future<void> deliver() async {
    while (_delivered < sent.length) {
      final m = sent[_delivered++];
      final payload = MessagePayload.split(m.text).payload;
      if (payload == null) continue;
      for (final p in phones.values.toList()) {
        final isSender = p.id == m.fromId && p.device == m.fromDevice;
        final toThem = p.id == m.toId;
        final syncCopy = p.id == m.fromId && m.fromId != m.toId;
        if (isSender || !(toThem || syncCopy)) continue;
        (_log['${p.id}/${p.device}'] ??= []).add(m.text);
        await p.keys.handle(m.fromId, payload, senderDevice: m.fromDevice);
      }
    }
  }
}

class _Phone {
  _Phone(this.world, this.id, this.device)
    : crypto = GroupCrypto(InMemorySenderKeyStore()) {
    keys = GroupKeys(
      crypto: _Crypto(id, device, crypto),
      myId: () => id,
      myDevice: () async => device,
      membersOf: (group) async => world.groups[group]!,
      sendDirect: (to, text) async {
        world.sent.add(_Sent(id, device, to, text));
        return true;
      },
      onKeyAccepted: (group, sender) => accepted.add('$group/$sender'),
      catchUp: (user) async => caughtUp.add(user),
    );
  }

  final _World world;
  final String id;
  final int device;
  final GroupCrypto crypto;
  late final GroupKeys keys;
  final List<String> accepted = [];
  final List<String> caughtUp = [];
}

class _Crypto implements GroupKeyCrypto {
  _Crypto(this.me, this.device, this.crypto);
  final String me;
  final int device;
  final GroupCrypto crypto;

  @override
  Future<String> distribution(String g) =>
      crypto.distribution(g, me, device: device);
  @override
  Future<void> accept(String g, String s, String k, {int senderDevice = 1}) =>
      crypto.accept(g, s, k, senderDevice: senderDevice);
  @override
  Future<bool> hasKeyFrom(String g, String s, {int senderDevice = 1}) =>
      crypto.hasKeyFrom(g, s, senderDevice: senderDevice);
  @override
  Future<bool> hasOwnKey(String g) => crypto.hasOwnKey(g, me, device: device);
  @override
  Future<void> rotate(String g) => crypto.rotate(g, me, device: device);
}
