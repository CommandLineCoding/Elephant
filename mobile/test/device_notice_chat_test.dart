import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/chat/active_chat_controller.dart';
import 'package:mobile/core/device_notice.dart';
import 'package:mobile/core/message_payload.dart';
import 'package:mobile/services/db_services.dart';
import 'package:mobile/widgets/device_note_row.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';

import 'chat_harness.dart';

/// A database that remembers the rows inserted into it.
class RecordingDb implements Database {
  final List<(String, Map<String, Object?>)> inserted = [];
  bool failInsert = false;

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    if (failInsert) throw StateError('disk full');
    inserted.add((table, Map.of(values)));
    return inserted.length;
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
  }) async => [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  group('a chat with a device notice in it', () {
    testWidgets('shows a line, not a bubble', (tester) async {
      await showTestChat(
        tester,
        messages: [
          testMessage('a', 'hello'),
          testMessage('n', deviceAddedContent([2]), sender: 'system'),
        ],
      );
      expect(find.byType(DeviceNoteRow), findsOneWidget);
      expect(
        find.text('Bob added a device. Check their safety number.'),
        findsOneWidget,
      );
      // The payload's own text is not shown as a message.
      expect(find.textContaining('A device was added'), findsNothing);
      expect(find.text('hello'), findsOneWidget);
    });

    testWidgets('says how many devices were added', (tester) async {
      await showTestChat(
        tester,
        messages: [
          testMessage('n', deviceAddedContent([2, 3]), sender: 'system'),
        ],
      );
      expect(
        find.text('Bob added 2 devices. Check their safety number.'),
        findsOneWidget,
      );
    });

    testWidgets('an ordinary message is still a bubble', (tester) async {
      await showTestChat(tester, messages: [testMessage('a', 'plain')]);
      expect(find.byType(DeviceNoteRow), findsNothing);
      expect(find.text('plain'), findsOneWidget);
    });
  });

  group('adding a notice to a chat', () {
    late RecordingDb db;
    late ActiveChatController chat;

    setUp(() {
      db = RecordingDb();
      DatabaseHelper.useForTests(db);
      chat = ActiveChatController()..currentUserIdProvider = (() => 'me');
    });
    tearDown(() => DatabaseHelper.useForTests(null));

    test('puts it in the open chat and keeps it', () async {
      chat.currentChatUserId = 'u2';
      var notified = 0;
      chat.addListener(() => notified++);

      await chat.addNotice('u2', deviceAddedContent([2]));

      expect(chat.activeChat, hasLength(1));
      final notice = chat.activeChat.single;
      expect(notice.senderId, 'system');
      expect(deviceAddedOf(notice.payload), [2]);
      expect(notice.id, startsWith('notice-'));
      expect(notified, 1);
      expect(db.inserted, hasLength(1));
      expect(db.inserted.single.$1, 'messages');
      expect(db.inserted.single.$2['chat_id'], 'u2');
      expect(db.inserted.single.$2['id'], notice.id);
    });

    test('keeps it for a chat that is not open without showing it', () async {
      chat.currentChatUserId = 'u3';
      await chat.addNotice('u2', deviceAddedContent([2]));

      expect(chat.activeChat, isEmpty);
      expect(db.inserted.single.$2['chat_id'], 'u2');
    });

    test('shows it even if it could not be saved', () async {
      db.failInsert = true;
      chat.currentChatUserId = 'u2';
      await chat.addNotice('u2', deviceAddedContent([2]));
      expect(chat.activeChat, hasLength(1));
    });

    test('each notice is its own message', () async {
      chat.currentChatUserId = 'u2';
      await chat.addNotice('u2', deviceAddedContent([2]));
      await chat.addNotice('u2', deviceAddedContent([3]));
      expect(chat.activeChat.map((m) => m.id).toSet(), hasLength(2));
      expect(chat.activeChat.every((m) => m.payload != null), isTrue);
    });
  });

  test('the payload text is what a message without the app would show', () {
    final text = MessagePayload.split(deviceAddedContent([2])).text;
    expect(text, contains('safety number'));
  });
}
