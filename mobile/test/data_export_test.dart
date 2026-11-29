import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/auth_state.dart';
import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/core/message_payload.dart';
import 'package:mobile/pages/settings/backup_page.dart';
import 'package:mobile/services/backup.dart';
import 'package:mobile/services/data_export.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:provider/provider.dart';

import 'chat_harness.dart';

const me = 'aaaaaaaa-0000-0000-0000-000000000001';
const bob = 'bbbbbbbb-0000-0000-0000-000000000002';
const maya = 'cccccccc-0000-0000-0000-000000000003';
const trek = 'dddddddd-0000-0000-0000-000000000004';

final day = DateTime.utc(2026, 11, 20, 9).millisecondsSinceEpoch;
int at(int minutes) => day + minutes * 60000;

class MemoryExportStore implements ExportStore {
  final BackupTables tables;
  MemoryExportStore(this.tables);

  @override
  Future<BackupTables> dump() async => tables;
}

Map<String, Object?> message(
  String id,
  String chat,
  String sender,
  String content,
  int createdAt, {
  int? deletedAt,
  String sync = 'synced',
}) => {
  'id': id,
  'chat_id': chat,
  'sender_id': sender,
  'content': content,
  'created_at': createdAt,
  'is_read': 1,
  'sync_status': sync,
  'deleted_at': deletedAt,
};

BackupTables sample() => {
  'inbox': [
    {
      'id': bob,
      'title': 'Bob',
      'username': 'bob.0001',
      'is_group': 0,
      'timestamp': at(3),
    },
    {'id': trek, 'title': 'Trek', 'is_group': 1, 'timestamp': at(10)},
  ],
  'messages': [
    message('m2', bob, me, 'see you <b>there</b>', at(2)),
    message('m1', bob, bob, 'lunch?', at(1)),
    message('m3', bob, bob, '', at(3), deletedAt: at(4)),
    message(
      'm4',
      bob,
      bob,
      MessagePayload.encode('reaction', {
        'target': 'm2',
        'emoji': '👍',
      }, text: '👍 Reacted to a message'),
      at(5),
    ),
    message('m5', trek, maya, 'hi @[You](${me.toUpperCase()})', at(9)),
    message('m6', trek, me, 'hello all', at(10), sync: 'pending'),
    message('m7', bob, bob, MessageEnvelope(3, 'c2lnbmFs').encode(), at(6)),
  ],
  'group_members': [
    {'group_id': trek, 'user_id': maya, 'display_name': 'Maya Rao'},
  ],
  'contact_nicknames': [],
  'call_log': [
    {
      'id': 'c1',
      'chat_id': bob,
      'outgoing': 1,
      'outcome': 'answered',
      'started_at': at(7),
      'duration_seconds': 75,
    },
  ],
};

ChatExport exportOf([BackupTables? tables]) => buildChatExport(
  tables ?? sample(),
  userId: me,
  userName: 'Me',
  now: DateTime(2026, 11, 25),
);

Map<String, dynamic> chatsJson(ChatExport e) =>
    jsonDecode(e.json.text) as Map<String, dynamic>;

DioException dioError(DioExceptionType type, [int? status]) {
  final options = RequestOptions(path: '/users/me/export');
  return DioException(
    requestOptions: options,
    type: type,
    response: status == null
        ? null
        : Response(
            requestOptions: options,
            statusCode: status,
            data: {'success': false, 'error': 'Too many exports.'},
          ),
  );
}

class FakeAccountApi implements AccountExportApi {
  Object? failure;

  @override
  Future<Map<String, dynamic>> load() async {
    if (failure case final e?) throw e;
    return {
      'app': 'elephant',
      'account': {'id': me, 'username': 'me.0000'},
    };
  }
}

class FakeSharer implements ExportSharer {
  final List<List<ExportFile>> shared = [];

  @override
  Future<void> share(List<ExportFile> files) async => shared.add(files);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  group('the JSON file', () {
    test('says what it is, and is named for the day', () {
      final e = exportOf();
      final doc = chatsJson(e);
      expect(doc['app'], 'elephant');
      expect(doc['format'], 1);
      expect(doc['user_id'], me);
      expect(e.json.name, 'elephant-chats-2026-11-25.json');
      expect(e.html.name, 'elephant-chats-2026-11-25.html');
      expect(e.json.mimeType, 'application/json');
      expect(e.html.mimeType, 'text/html');
    });

    test('lists the chats newest first, each in the order it was said', () {
      final chats = chatsJson(exportOf())['chats'] as List;
      expect([for (final c in chats) c['title']], ['Trek', 'Bob']);
      expect(chats[0]['is_group'], isTrue);
      expect(chats[1]['username'], 'bob.0001');
      expect(
        [for (final m in chats[1]['messages']) m['id']],
        ['m1', 'm2', 'm3', 'm4', 'm7'],
      );
    });

    test('has the readable text, who said it and the payload', () {
      final chats = chatsJson(exportOf())['chats'] as List;
      final group = chats[0]['messages'] as List;
      expect(group[0]['sender_name'], 'Maya Rao');
      expect(group[0]['text'], 'hi @You');
      expect(group[1]['sender_name'], 'You');
      expect(group[1]['sent'], isFalse);

      final direct = chats[1]['messages'] as List;
      expect(direct[0]['sender_name'], 'Bob');
      expect(direct[0]['created_at'], '2026-11-20T09:01:00.000Z');
      expect(direct[2]['deleted_at'], isNotNull);
      expect(direct[3]['kind'], 'reaction');
      expect(direct[3]['data'], {'target': 'm2', 'emoji': '👍'});
      expect(direct[4]['text'], '🔒 Encrypted message');
    });

    test('has the calls', () {
      final bobChat = (chatsJson(exportOf())['chats'] as List)[1];
      expect(bobChat['calls'], [
        {
          'id': 'c1',
          'outgoing': true,
          'outcome': 'answered',
          'started_at': '2026-11-20T09:07:00.000Z',
          'duration_seconds': 75,
        },
      ]);
    });

    test('names people by the nickname given on this phone', () {
      final tables = sample()
        ..['contact_nicknames'] = [
          {'user_id': bob, 'nickname': 'Bobby'},
        ];
      final chats = chatsJson(exportOf(tables))['chats'] as List;
      expect(chats[1]['title'], 'Bobby');
      expect(chats[1]['messages'][0]['sender_name'], 'Bobby');
    });
  });

  group('the page to read', () {
    test('is escaped, and shows messages but not reactions', () {
      final html = exportOf().html.text;
      expect(html, startsWith('<!DOCTYPE html>'));
      expect(html, contains('see you &lt;b&gt;there&lt;/b&gt;'));
      expect(html, isNot(contains('<b>there')));
      expect(html, contains('lunch?'));
      expect(html, contains('This message was deleted'));
      expect(html, contains('hi @You'));
      expect(html, contains('Outgoing call, 1:15'));
      expect(html, isNot(contains('Reacted to a message')));
      expect(html, isNot(contains('elephant:v1')));
    });

    test('escapes chat titles and names too', () {
      final tables = sample()
        ..['inbox'] = [
          {'id': bob, 'title': '<i>Bob</i>', 'is_group': 0, 'timestamp': at(3)},
          {
            'id': trek,
            'title': 'Trek & co',
            'is_group': 1,
            'timestamp': at(10),
          },
        ]
        ..['group_members'] = [
          {'group_id': trek, 'user_id': maya, 'display_name': '<img src=x>'},
        ];
      final html = exportOf(tables).html.text;
      expect(html, contains('<h2>&lt;i&gt;Bob&lt;/i&gt;</h2>'));
      expect(html, contains('&lt;i&gt;Bob&lt;/i&gt;</a>'));
      expect(html, contains('<h2>Trek &amp; co</h2>'));
      expect(html, contains('<div class="who">&lt;img src=x&gt;</div>'));
      expect(html, isNot(contains('<i>Bob')));
      expect(html, isNot(contains('<img')));
    });

    test('loads nothing from elsewhere', () {
      final html = exportOf().html.text;
      expect(html, isNot(contains('http')));
      expect(html, isNot(contains('<script')));
    });

    test('counts messages, not reactions', () {
      final e = exportOf();
      expect(e.messages, 6);
      expect(e.chats, 2);
    });

    test('says so when there are no chats', () {
      final e = exportOf({});
      expect(e.chats, 0);
      expect(e.html.text, contains('No chats on this phone.'));
    });
  });

  group('the page', () {
    late FakeSharer sharer;
    late FakeAccountApi api;

    Future<void> show(WidgetTester tester) async {
      sharer = FakeSharer();
      api = FakeAccountApi();
      await tester.pumpWidget(
        ChangeNotifierProvider<AuthState>(
          create: (_) => TestAuth(me),
          child: MaterialApp(
            theme: AppThemes.getTheme(ThemeType.frost),
            home: BackupPage(
              exporter: DataExporter(store: MemoryExportStore(sample())),
              accountApi: api,
              sharer: sharer,
            ),
          ),
        ),
      );
    }

    Future<void> tapExport(WidgetTester tester, {bool confirm = true}) async {
      await tester.scrollUntilVisible(find.text('Export my data'), 100);
      await tester.tap(find.text('Export my data'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(confirm ? 'Export' : 'Cancel'));
      await tester.pumpAndSettle();
    }

    testWidgets('says the files are not encrypted', (tester) async {
      await show(tester);
      expect(find.textContaining('They are not encrypted'), findsOne);
    });

    testWidgets('asks before making files anyone can read', (tester) async {
      await show(tester);
      await tester.scrollUntilVisible(find.text('Export my data'), 100);
      await tester.tap(find.text('Export my data'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsOne);
      expect(find.textContaining('Anyone who gets them'), findsOne);
      expect(sharer.shared, isEmpty);
    });

    testWidgets('exports nothing when cancelled', (tester) async {
      await show(tester);
      await tapExport(tester, confirm: false);

      expect(find.byType(AlertDialog), findsNothing);
      expect(sharer.shared, isEmpty);
    });

    testWidgets('shares the chats and the account data', (tester) async {
      await show(tester);
      await tapExport(tester);

      expect(sharer.shared, hasLength(1));
      final files = sharer.shared.single;
      expect(
        [for (final f in files) f.name],
        [
          startsWith('elephant-chats-'),
          startsWith('elephant-chats-'),
          startsWith('elephant-account-'),
        ],
      );
      expect(files[0].name, endsWith('.html'));
      expect(files[1].name, endsWith('.json'));
      final account = jsonDecode(files[2].text) as Map<String, dynamic>;
      expect(account['account']['username'], 'me.0000');
    });

    testWidgets('still shares the chats when the server can\'t be reached', (
      tester,
    ) async {
      await show(tester);
      api.failure = dioError(DioExceptionType.connectionError);
      await tapExport(tester);

      expect(sharer.shared.single, hasLength(2));
      expect(find.textContaining('not your account data'), findsOne);
      expect(find.textContaining('when you\'re online'), findsOne);
    });

    testWidgets('says to wait a minute when the server limits exports', (
      tester,
    ) async {
      await show(tester);
      api.failure = dioError(DioExceptionType.badResponse, 429);
      await tapExport(tester);

      expect(sharer.shared.single, hasLength(2));
      expect(find.textContaining('Try again in a minute'), findsOne);
      expect(find.textContaining('online'), findsNothing);
    });
  });

  group('when the account data can\'t be fetched', () {
    test('a limit, a slow server and no connection each say so', () {
      expect(
        accountExportProblem(dioError(DioExceptionType.badResponse, 429)),
        contains('Try again in a minute'),
      );
      for (final type in [
        DioExceptionType.connectionTimeout,
        DioExceptionType.receiveTimeout,
      ]) {
        expect(accountExportProblem(dioError(type)), contains('took too long'));
      }
      expect(
        accountExportProblem(dioError(DioExceptionType.connectionError)),
        contains('Can\'t reach the server'),
      );
    });

    test('an older server without the export says so', () {
      final options = RequestOptions(path: '/users/me/export');
      final error = DioException(
        requestOptions: options,
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: options,
          statusCode: 404,
          data: '404 page not found',
        ),
      );
      expect(accountExportProblem(error), contains('can\'t export'));
    });

    test('anything else still says the chats were exported', () {
      final text = accountExportProblem(StateError('boom'));
      expect(
        text,
        startsWith('Exported your chats, but not your account data.'),
      );
      expect(text, isNot(contains('online')));
    });
  });

  group('the account file', () {
    Map<String, dynamic> msg(String id) => {'id': id, 'content': id};

    DioException tooMany([String? retryAfter]) {
      final options = RequestOptions(path: '/users/me/export/messages');
      return DioException(
        requestOptions: options,
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: options,
          statusCode: 429,
          headers: Headers.fromMap({
            if (retryAfter != null) 'retry-after': [retryAfter],
          }),
        ),
      );
    }

    test('follows messages_next until the last page', () async {
      final asked = <String>[];
      final export = await loadAccountExport(
        first: () async => {
          'profile': {'id': 'me'},
          'messages': [msg('1'), msg('2')],
          'messages_next': 'a',
          'messages_truncated': true,
        },
        page: (after) async {
          asked.add(after);
          return after == 'a'
              ? {
                  'messages': [msg('3')],
                  'messages_next': 'b',
                }
              : {
                  'messages': [msg('4')],
                  'messages_next': null,
                };
        },
      );
      expect(asked, ['a', 'b']);
      expect(
        [for (final m in export['messages'] as List) m['id']],
        ['1', '2', '3', '4'],
      );
      expect(export['messages_next'], isNull);
      expect(export['messages_truncated'], isFalse);
      expect(export['profile'], {'id': 'me'});
    });

    test('asks for no page when the first one has them all', () async {
      final export = await loadAccountExport(
        first: () async => {
          'messages': [msg('1')],
          'messages_next': null,
          'messages_truncated': false,
        },
        page: (_) async => fail('asked for a page'),
      );
      expect((export['messages'] as List).length, 1);
    });

    test('waits for Retry-After on a 429 and asks again', () async {
      final waits = <Duration>[];
      var calls = 0;
      final export = await loadAccountExport(
        first: () async => {'messages': <dynamic>[], 'messages_next': 'a'},
        page: (after) async {
          calls++;
          if (calls == 1) throw tooMany('3');
          if (calls == 2) throw tooMany();
          return {
            'messages': [msg('1')],
            'messages_next': null,
          };
        },
        wait: (d) async => waits.add(d),
      );
      expect(waits, [const Duration(seconds: 3), const Duration(seconds: 2)]);
      expect((export['messages'] as List).length, 1);
    });

    test('gives up after too many 429s in a row', () async {
      var calls = 0;
      await expectLater(
        loadAccountExport(
          first: () async => {'messages': <dynamic>[], 'messages_next': 'a'},
          page: (_) async {
            calls++;
            throw tooMany('1');
          },
          wait: (_) async {},
          retries: 2,
        ),
        throwsA(isA<DioException>()),
      );
      expect(calls, 3);
    });

    test('stops when the server sends the same cursor again', () async {
      await expectLater(
        loadAccountExport(
          first: () async => {'messages': <dynamic>[], 'messages_next': 'a'},
          page: (_) async => {
            'messages': [msg('1')],
            'messages_next': 'a',
          },
        ),
        throwsStateError,
      );
    });

    test('Retry-After is read as seconds, with a cap', () {
      expect(retryAfter('5'), const Duration(seconds: 5));
      expect(retryAfter(null), const Duration(seconds: 2));
      expect(
        retryAfter('Wed, 21 Oct 2026 07:28:00 GMT'),
        const Duration(seconds: 2),
      );
      expect(retryAfter('3600'), const Duration(seconds: 60));
    });
  });
}
