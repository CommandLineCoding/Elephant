import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/core/group_encryption_notice.dart';
import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/core/message_payload.dart';
import 'package:mobile/models/group.dart';
import 'package:mobile/services/group_crypto.dart';
import 'package:mobile/services/group_encryption.dart';
import 'package:mobile/services/group_keys.dart';

class _Crypto implements GroupKeyCrypto {
  _Crypto(this.me, this.crypto);
  final String me;
  final GroupCrypto crypto;
  @override
  Future<String> distribution(String g) => crypto.distribution(g, me);
  @override
  Future<void> accept(String g, String s, String k, {int senderDevice = 1}) =>
      crypto.accept(g, s, k, senderDevice: senderDevice);
  @override
  Future<bool> hasKeyFrom(String g, String s, {int senderDevice = 1}) =>
      crypto.hasKeyFrom(g, s, senderDevice: senderDevice);
  @override
  Future<bool> hasOwnKey(String g) => crypto.hasOwnKey(g, me);
  @override
  Future<void> rotate(String g) => crypto.rotate(g, me);
}

class _Ledger implements GroupKeyLedger {
  final Map<String, Set<String>> data = {};
  @override
  Future<Set<String>?> recipients(String g) async => data[g.toLowerCase()];
  @override
  Future<void> save(String g, Set<String> ids) async =>
      data[g.toLowerCase()] = {...ids};
  @override
  Future<List<String>> groups() async => data.keys.toList();
  @override
  Future<void> clear() async => data.clear();
}

/// A group of phones, with the server's idea of who is in it.
class _World {
  final Map<String, _Phone> phones = {};
  final Map<String, bool> members = {}; // id -> supports group encryption
  int memberFetches = 0;
  final Set<String> unreachable = {};
  bool membersFail = false;
  DateTime now = DateTime(2026, 11, 29, 12);

  _Phone phone(String id) => phones[id] ??= _Phone(this, id);

  void join(String id, {bool supports = true}) => members[id] = supports;
  void leave(String id) => members.remove(id);
}

class _Phone {
  _Phone(this.world, this.id) : crypto = GroupCrypto(InMemorySenderKeyStore()) {
    final keys = GroupKeys(
      crypto: _Crypto(id, crypto),
      myId: () => id,
      clock: () => world.now,
      membersOf: (_) async {
        world.memberFetches++;
        if (world.membersFail) throw StateError('offline');
        return [
          for (final e in world.members.entries)
            GroupMemberInfo(e.key, supportsGroupE2EE: e.value),
        ];
      },
      sendDirect: (to, text) async {
        if (world.unreachable.contains(to)) return false;
        final payload = MessagePayload.split(text).payload;
        if (payload != null) await world.phones[to]?.keys.handle(id, payload);
        return true;
      },
    );
    this.keys = keys;
    encryption = GroupEncryption(
      keys: keys,
      ledger: ledger,
      myId: () => id,
      clock: () => world.now,
    );
  }

  final _World world;
  final String id;
  final GroupCrypto crypto;
  final _Ledger ledger = _Ledger();
  late final GroupKeys keys;
  late final GroupEncryption encryption;

  /// Sends a message as the app does: encrypted if the group is ready.
  Future<String?> send(String group, String text) async {
    if (!await encryption.prepare(group)) return null;
    return crypto.encrypt(group, id, text);
  }

  /// Reads a message as this phone, or null if it can't.
  Future<String?> read(String group, String from, String? content) async {
    if (content == null) return null;
    try {
      return await crypto.decrypt(
        group,
        from,
        MessageEnvelope.tryParse(content)!,
      );
    } catch (_) {
      return null;
    }
  }
}

void main() {
  const g = 'group-1';
  late _World w;
  setUp(() {
    w = _World()
      ..join('alice')
      ..join('bob')
      ..join('carol');
  });

  group('whether a message is encrypted', () {
    test('it is, once every member supports it', () async {
      final alice = w.phone('alice'), bob = w.phone('bob');
      w.phone('carol');
      final sent = await alice.send(g, 'hello');
      expect(sent, isNotNull);
      expect(
        MessageEnvelope.tryParse(sent)!.type,
        MessageEnvelope.senderKeyType,
      );
      expect(await bob.read(g, 'alice', sent), 'hello');
    });

    test('it is not while a member still has an old app', () async {
      w.join('dave', supports: false);
      final alice = w.phone('alice');
      expect(await alice.send(g, 'hello'), isNull);
      expect(
        await alice.ledger.recipients(g),
        isNull,
        reason: 'no key is handed out for a group that is not encrypted',
      );
    });

    test('it starts as soon as the last member updates', () async {
      w.join('dave', supports: false);
      final alice = w.phone('alice'), dave = w.phone('dave');
      w.phone('bob');
      w.phone('carol');
      expect(await alice.send(g, 'before'), isNull);
      w.join('dave'); // dave updated
      w.now = w.now.add(GroupEncryption.memberCacheLife * 2);
      final sent = await alice.send(g, 'after');
      expect(await dave.read(g, 'alice', sent), 'after');
    });

    test('the member list is not fetched again for every message', () async {
      final alice = w.phone('alice');
      w.phone('bob');
      w.phone('carol');
      await alice.send(g, 'one');
      final afterFirst = w.memberFetches;
      await alice.send(g, 'two');
      await alice.send(g, 'three');
      expect(w.memberFetches, afterFirst, reason: 'the list is reused');
      w.now = w.now.add(GroupEncryption.memberCacheLife * 2);
      await alice.send(g, 'four');
      expect(
        w.memberFetches,
        greaterThan(afterFirst),
        reason: 'then it is fetched again',
      );
    });

    test('when the members can not be loaded, nothing is sent', () async {
      final alice = w.phone('alice');
      final broken = GroupEncryption(
        keys: GroupKeys(
          crypto: _Crypto('alice', alice.crypto),
          myId: () => 'alice',
          sendDirect: (_, _) async => true,
          membersOf: (_) async => throw StateError('offline'),
        ),
        ledger: _Ledger(),
        myId: () => 'alice',
      );
      expect(broken.prepare(g), throwsStateError);
    });
  });

  group('who holds our key', () {
    test('everyone gets it before the first message', () async {
      final alice = w.phone('alice'),
          bob = w.phone('bob'),
          carol = w.phone('carol');
      await alice.send(g, 'hi');
      expect(await bob.crypto.hasKeyFrom(g, 'alice'), isTrue);
      expect(await carol.crypto.hasKeyFrom(g, 'alice'), isTrue);
      expect(await alice.ledger.recipients(g), {'bob', 'carol'});
    });

    test('someone who joins gets it, and reads from then on', () async {
      final alice = w.phone('alice');
      w.phone('bob');
      w.phone('carol');
      final earlier = await alice.send(g, 'before dave');
      final dave = w.phone('dave');
      w.join('dave');
      await alice.encryption.membersChanged(g);
      final later = await alice.send(g, 'after dave');
      expect(await dave.read(g, 'alice', later), 'after dave');
      expect(await dave.read(g, 'alice', earlier), isNull);
    });

    group('when one of our own devices is removed', () {
      /// A device of alice's that was given her key and then removed.
      Future<_Phone> removedDevice(_Phone alice) async {
        final ghost = w.phone('ghost');
        await ghost.crypto.accept(
          g,
          'alice',
          await alice.crypto.distribution(g, 'alice'),
        );
        return ghost;
      }

      test(
        'the key is changed, so the removed device can not read on',
        () async {
          final alice = w.phone('alice'), bob = w.phone('bob');
          w.phone('carol');
          final first = await alice.send(g, 'before');
          final ghost = await removedDevice(alice);
          // It can read what is sent with the key it was given.
          final between = await alice.send(g, 'between');
          expect(await ghost.read(g, 'alice', between), 'between');

          await alice.encryption.ownDeviceRemoved();

          final next = await alice.send(g, 'after');
          expect(await bob.read(g, 'alice', next), 'after');
          expect(await w.phones['carol']!.read(g, 'alice', next), 'after');
          expect(await ghost.read(g, 'alice', next), isNull);
          // Earlier messages stay readable to those who have them.
          expect(await bob.read(g, 'alice', first), 'before');
          expect(await alice.ledger.recipients(g), {'bob', 'carol'});
        },
      );

      test('every group we have a key in gets a new one', () async {
        final alice = w.phone('alice'), bob = w.phone('bob');
        w.phone('carol');
        await alice.send(g, 'one');
        await alice.send('group-2', 'two');
        final ghost = await removedDevice(alice);

        await alice.encryption.ownDeviceRemoved();

        for (final group in [g, 'group-2']) {
          final next = await alice.send(group, 'after');
          expect(await bob.read(group, 'alice', next), 'after', reason: group);
        }
        final late = await alice.send(g, 'late');
        expect(await ghost.read(g, 'alice', late), isNull);
      });

      test('a group we never sent in is left alone', () async {
        final alice = w.phone('alice');
        w.phone('bob');
        w.phone('carol');
        await alice.encryption.ownDeviceRemoved();
        expect(await alice.ledger.recipients(g), isNull);
        expect(await alice.crypto.hasOwnKey(g, 'alice'), isFalse);
      });

      test('a group whose key is gone is not given one here', () async {
        final alice = w.phone('alice');
        w.phone('bob');
        w.phone('carol');
        await alice.ledger.save(g, {'bob'});
        await alice.encryption.ownDeviceRemoved();
        expect(await alice.crypto.hasOwnKey(g, 'alice'), isFalse);
        expect(await alice.ledger.recipients(g), {'bob'});
      });

      test('a group that is not encrypted yet is left alone', () async {
        final alice = w.phone('alice');
        w.phone('bob');
        w.phone('carol');
        await alice.send(g, 'one');
        w.join('old-app', supports: false);
        final before = await alice.crypto.distribution(g, 'alice');
        await alice.encryption.ownDeviceRemoved();
        expect(await alice.crypto.distribution(g, 'alice'), before);
      });

      test('if it could not be done, the next message does it', () async {
        final alice = w.phone('alice'), bob = w.phone('bob');
        w.phone('carol');
        await alice.send(g, 'one');
        final ghost = await removedDevice(alice);

        w.membersFail = true;
        await alice.encryption.ownDeviceRemoved();
        w.membersFail = false;
        expect(await alice.ledger.recipients(g), {
          GroupEncryption.rotatePending,
        });

        final next = await alice.send(g, 'two');
        expect(await bob.read(g, 'alice', next), 'two');
        expect(await ghost.read(g, 'alice', next), isNull);
        expect(await alice.ledger.recipients(g), {'bob', 'carol'});
      });
    });

    test('someone who leaves can not read what comes next', () async {
      final alice = w.phone('alice'),
          bob = w.phone('bob'),
          carol = w.phone('carol');
      final first = await alice.send(g, 'while carol is in');
      expect(await carol.read(g, 'alice', first), 'while carol is in');

      w.leave('carol');
      await alice.encryption.membersChanged(g);
      final next = await alice.send(g, 'carol is gone');
      expect(await bob.read(g, 'alice', next), 'carol is gone');
      expect(await carol.read(g, 'alice', next), isNull);
      // What was sent while she was a member stays readable to those who have it.
      expect(await bob.read(g, 'alice', first), 'while carol is in');
      expect(await alice.ledger.recipients(g), {'bob'});
    });

    test(
      'a removal while the app was closed is noticed at the next message',
      () async {
        final alice = w.phone('alice'),
            bob = w.phone('bob'),
            carol = w.phone('carol');
        await alice.send(g, 'one');
        w.leave('carol'); // nobody told alice
        w.now = w.now.add(GroupEncryption.memberCacheLife * 2);
        final next = await alice.send(g, 'two');
        expect(await bob.read(g, 'alice', next), 'two');
        expect(await carol.read(g, 'alice', next), isNull);
      },
    );

    test(
      'a membership change in a group we never sent in does nothing',
      () async {
        final alice = w.phone('alice');
        w.phone('bob');
        w.phone('carol');
        w.join('dave');
        w.phone('dave');
        await alice.encryption.membersChanged(g);
        expect(await alice.ledger.recipients(g), isNull);
        expect(await alice.crypto.hasOwnKey(g, 'alice'), isFalse);
      },
    );

    test(
      'someone who could not be reached is tried again at the next message',
      () async {
        final alice = w.phone('alice'), bob = w.phone('bob');
        w.phone('carol');
        w.unreachable.add('bob');
        await alice.send(g, 'one');
        expect(await alice.ledger.recipients(g), {'carol'});
        expect(await bob.crypto.hasKeyFrom(g, 'alice'), isFalse);

        w.unreachable.clear();
        await alice.send(g, 'two');
        expect(await alice.ledger.recipients(g), {'bob', 'carol'});
        expect(await bob.crypto.hasKeyFrom(g, 'alice'), isTrue);
      },
    );

    test(
      'a new member who can not be reached is not counted as holding it',
      () async {
        final alice = w.phone('alice');
        w.phone('bob');
        w.phone('carol');
        await alice.send(g, 'one');
        final dave = w.phone('dave');
        w.join('dave');
        w.unreachable.add('dave');
        await alice.encryption.membersChanged(g);
        expect(await alice.ledger.recipients(g), {'bob', 'carol'});

        w.unreachable.clear();
        final next = await alice.send(g, 'two');
        expect(await dave.read(g, 'alice', next), 'two');
      },
    );

    test('a lost key is replaced and handed out again', () async {
      final alice = w.phone('alice'), bob = w.phone('bob');
      w.phone('carol');
      await alice.send(g, 'one');
      // The keys were wiped (a reset), but the ledger still remembers.
      await alice.crypto.rotate(g, 'alice');
      final next = await alice.send(g, 'two');
      expect(await bob.read(g, 'alice', next), 'two');
    });

    test('forgetting everything at sign-out', () async {
      final alice = w.phone('alice');
      w.phone('bob');
      w.phone('carol');
      await alice.send(g, 'one');
      await alice.encryption.reset();
      expect(await alice.ledger.recipients(g), isNull);
    });
  });

  group('the privacy note', () {
    GroupMember member(String id, {bool supports = true}) => GroupMember(
      userId: id,
      username: id,
      displayName: id,
      role: 'member',
      supportsGroupE2EE: supports,
    );

    test('says the group is encrypted when everyone supports it', () {
      final text = groupEncryptionNotice([member('a'), member('b')], 'a');
      expect(text, contains('end-to-end encrypted'));
      expect(text, isNot(contains('update')));
    });

    test('counts the members who need to update, never counting ourselves', () {
      expect(
        groupEncryptionNotice([
          member('a', supports: false),
          member('b', supports: false),
        ], 'a'),
        startsWith('1 member needs to update'),
      );
      expect(
        groupEncryptionNotice([
          member('a'),
          member('b', supports: false),
          member('c', supports: false),
        ], 'a'),
        startsWith('2 members need to update'),
      );
    });

    test('before the members are known it makes no claim either way', () {
      expect(groupEncryptionNotice([], 'a'), contains('latest version'));
    });
  });
}
