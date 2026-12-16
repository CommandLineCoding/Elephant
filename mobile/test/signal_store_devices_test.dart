import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/services/db_services.dart';
import 'package:mobile/services/sqlite_signal_store.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';

/// The few table operations the Signal store uses, over lists of rows.
class FakeSignalDb implements Database {
  final tables = <String, List<Map<String, Object?>>>{};

  List<Map<String, Object?>> _rows(String table) =>
      tables.putIfAbsent(table, () => []);

  bool _matches(Map<String, Object?> row, String? where, List<Object?>? args) {
    if (where == null) return true;
    if (where == 'sender_key_name = ?') {
      return row['sender_key_name'] == args![0];
    }
    final address = row['address'] as String;
    switch (where) {
      case 'address = ?':
        return address == args![0];
      case 'address = ? OR address LIKE ?':
        final like = args![1] as String; // only ever 'name/%'
        return address == args[0] ||
            address.startsWith(like.substring(0, like.length - 1));
    }
    throw UnimplementedError(where);
  }

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async => [
    for (final r in _rows(table))
      if (_matches(r, where, whereArgs)) Map.of(r),
  ];

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    final rows = _rows(table);
    rows.removeWhere(
      (r) =>
          r['address'] == values['address'] &&
          r['sender_key_name'] == values['sender_key_name'],
    );
    rows.add(Map.of(values));
    return rows.length;
  }

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    var n = 0;
    for (final r in _rows(table)) {
      if (_matches(r, where, whereArgs)) {
        r.addAll(values);
        n++;
      }
    }
    return n;
  }

  @override
  Future<int> delete(
    String table, {
    String? where,
    List<Object?>? whereArgs,
  }) async {
    final rows = _rows(table);
    final before = rows.length;
    rows.removeWhere((r) => _matches(r, where, whereArgs));
    return before - rows.length;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

IdentityKey newIdentity() => generateIdentityKeyPair().getPublicKey();

void main() {
  late FakeSignalDb db;
  late SQLiteSignalStore store;
  setUp(() {
    db = FakeSignalDb();
    DatabaseHelper.useForTests(db);
    store = SQLiteSignalStore();
  });
  tearDown(() => DatabaseHelper.useForTests(null));

  SignalProtocolAddress at(String name, int device) =>
      SignalProtocolAddress(name, device);

  List<String> sessionKeys() => [
    for (final r in db.tables['signal_sessions'] ?? []) r['address'] as String,
  ];

  group('sessions', () {
    test(
      'of the first device are saved under the name alone, as before',
      () async {
        await store.storeSession(at('alice', 1), SessionRecord());
        expect(sessionKeys(), ['alice']);
      },
    );

    test('of other devices are saved with the device', () async {
      await store.storeSession(at('alice', 2), SessionRecord());
      expect(sessionKeys(), ['alice/2']);
    });

    test('an old row, saved before devices existed, is device 1', () async {
      db.tables['signal_sessions'] = [
        {'address': 'alice', 'record': SessionRecord().serialize().toString()},
      ];
      expect(await store.containsSession(at('alice', 1)), isTrue);
      expect(await store.containsSession(at('alice', 2)), isFalse);
    });

    test('of one person\'s devices are separate', () async {
      await store.storeSession(at('alice', 1), SessionRecord());
      expect(await store.containsSession(at('alice', 1)), isTrue);
      expect(await store.containsSession(at('alice', 2)), isFalse);
      await store.storeSession(at('alice', 2), SessionRecord());
      await store.deleteSession(at('alice', 1));
      expect(await store.containsSession(at('alice', 1)), isFalse);
      expect(await store.containsSession(at('alice', 2)), isTrue);
    });

    test('of different people never clash', () async {
      await store.storeSession(at('alice', 2), SessionRecord());
      expect(await store.containsSession(at('bob', 2)), isFalse);
    });

    test('are listed by device, lowest first, for that person only', () async {
      for (final a in [
        at('u', 3),
        at('u', 1),
        at('u', 2),
        at('uu', 1),
        at('v', 2),
        at('v', 3),
      ]) {
        await store.storeSession(a, SessionRecord());
      }
      expect(await store.getSubDeviceSessions('u'), [1, 2, 3]);
      expect(await store.getSubDeviceSessions('v'), [2, 3]);
      expect(await store.getSubDeviceSessions('nobody'), isEmpty);
    });

    test(
      'all of one person\'s are deleted together and no one else\'s',
      () async {
        for (final a in [
          at('u', 1),
          at('u', 2),
          at('u', 3),
          at('uu', 1),
          at('v', 2),
        ]) {
          await store.storeSession(a, SessionRecord());
        }
        await store.deleteAllSessions('u');
        expect(sessionKeys()..sort(), ['uu', 'v/2']);
      },
    );
  });

  group('group keys', () {
    SenderKeyName named(String group, String user, int device) =>
        SenderKeyName(group, SignalProtocolAddress(user, device));

    List<String> keyNames() => [
      for (final r in db.tables['signal_sender_keys'] ?? [])
        r['sender_key_name'] as String,
    ];

    test(
      'of the first device are saved under the group and name, as before',
      () async {
        await GroupSessionBuilder(store).create(named('g1', 'alice', 1));
        expect(keyNames(), ['g1::alice']);
      },
    );

    test('of other devices are saved with the device', () async {
      await GroupSessionBuilder(store).create(named('g1', 'alice', 2));
      expect(keyNames(), ['g1::alice/2']);
    });

    test('of a person\'s devices are separate', () async {
      await GroupSessionBuilder(store).create(named('g1', 'alice', 1));
      expect(
        (await store.loadSenderKey(named('g1', 'alice', 1))).isEmpty,
        isFalse,
      );
      expect(
        (await store.loadSenderKey(named('g1', 'alice', 2))).isEmpty,
        isTrue,
      );

      await GroupSessionBuilder(store).create(named('g1', 'alice', 2));
      expect(keyNames()..sort(), ['g1::alice', 'g1::alice/2']);
      expect(
        (await store.loadSenderKey(named('g1', 'alice', 2))).isEmpty,
        isFalse,
      );
    });

    test('of different groups and people never clash', () async {
      await GroupSessionBuilder(store).create(named('g1', 'alice', 2));
      expect(
        (await store.loadSenderKey(named('g2', 'alice', 2))).isEmpty,
        isTrue,
      );
      expect(
        (await store.loadSenderKey(named('g1', 'bob', 2))).isEmpty,
        isTrue,
      );
    });
  });

  group('identities', () {
    test('are kept for each device on its own', () async {
      final first = newIdentity(), second = newIdentity();
      await store.saveIdentity(at('alice', 1), first);
      await store.saveIdentity(at('alice', 2), second);

      expect(await store.getIdentity(at('alice', 1)), first);
      expect(await store.getIdentity(at('alice', 2)), second);
    });

    test('a new device is not a changed identity', () async {
      await store.saveIdentity(at('alice', 1), newIdentity());
      // Another device of the same person has its own key, which is expected.
      expect(
        await store.isTrustedIdentity(
          at('alice', 2),
          newIdentity(),
          Direction.sending,
        ),
        isTrue,
      );
      expect(await store.saveIdentity(at('alice', 2), newIdentity()), isFalse);
    });

    test(
      'a changed key for one device is caught for that device only',
      () async {
        final first = newIdentity(), second = newIdentity();
        await store.saveIdentity(at('alice', 1), first);
        await store.saveIdentity(at('alice', 2), second);

        expect(
          await store.isTrustedIdentity(
            at('alice', 2),
            newIdentity(),
            Direction.sending,
          ),
          isFalse,
        );
        expect(
          await store.isTrustedIdentity(
            at('alice', 1),
            first,
            Direction.sending,
          ),
          isTrue,
        );
        expect(await store.saveIdentity(at('alice', 2), newIdentity()), isTrue);
        expect(await store.getIdentity(at('alice', 1)), first);
      },
    );
  });
}
