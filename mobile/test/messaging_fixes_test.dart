import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/controllers/chat/active_chat_controller.dart';
import 'package:mobile/controllers/chat/group_details_controller.dart';
import 'package:mobile/controllers/chat/inbox_controller.dart';
import 'package:mobile/core/constants.dart';
import 'package:mobile/core/device_notice.dart';
import 'package:mobile/core/disappearing.dart';
import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/core/message_payload.dart';
import 'package:mobile/models/group.dart';
import 'package:mobile/models/inbox_item.dart';
import 'package:mobile/models/message.dart';
import 'package:mobile/services/api_services.dart';
import 'package:mobile/services/chat/chat_event_handler.dart';
import 'package:mobile/services/chat/chat_sync_service.dart';
import 'package:mobile/services/chat/direct_resender.dart';
import 'package:mobile/services/db_services.dart';
import 'package:mobile/services/group_crypto.dart';
import 'package:mobile/services/group_posting.dart';
import 'package:mobile/services/signal_service.dart';
import 'package:mobile/services/starred_messages.dart';

import 'chat_harness.dart';
import 'fake_db.dart';

import 'support/direct_message.dart';

/// Answers every request with [body].
class _Server implements HttpClientAdapter {
  Object body = const {'success': true, 'data': []};
  int status = 200;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

Message _message(
  String id,
  String content, {
  String sender = 'u2',
  bool silent = false,
  int minute = 0,
  DateTime? deletedAt,
}) => Message(
  id: id,
  senderId: sender,
  receiverId: 'u2',
  content: content,
  createdAt: DateTime(2026, 5, 1, 10, minute),
  isRead: true,
  silent: silent,
  deletedAt: deletedAt,
);

String _timer(DisappearAfter after) {
  final (data, text) = timerPayload(after);
  return MessagePayload.encode('timer', data, text: text);
}

class _Stars implements StarredStore {
  List<Message> messages = [];

  @override
  Future<Set<String>> ids() async => {};

  @override
  Future<void> set(String chatId, String messageId, bool starred) async {}

  @override
  Future<List<StarredEntry>> entries({String? chatId}) async => [
    for (final m in messages)
      StarredEntry(message: m, chatId: 'u2', starredAt: m.createdAt),
  ];
}

void main() {
  readDirectMessages();

  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeDb db;
  late _Server server;

  setUpAll(() async {
    mockPlatformChannels();
    await Env.init();
  });

  setUp(() {
    db = FakeDb();
    DatabaseHelper.useForTests(db);
    server = _Server();
    ApiService().adapterForTests = server;
  });

  tearDown(() => DatabaseHelper.useForTests(null));

  void store(String chatId, Message m) =>
      db.rows('messages').add(m.toRow(chatId));

  group('a direct message refused for not covering every device', () {
    Message? stored;
    late List<String> order;
    late List<Map<String, dynamic>> sent;
    late List<String> held;
    DirectPayload? payload;

    DirectResender make() => DirectResender(
      myId: () => 'me',
      loadMessage: (id) async => id == stored?.id ? stored : null,
      syncDevices: (_, _) async {},
      refreshDevices: (to, me) async => order.add('refresh $to'),
      prepare: (_, _, _) async {
        order.add('prepare');
        return payload;
      },
      emit: (frame) {
        sent.add(frame);
        return true;
      },
      requeue: (_, _) async {},
      hold: (m) async => held.add(m.id),
      now: () => DateTime(2026, 5, 1, 10),
    );

    setUp(() {
      stored = _message('m1', 'hello', sender: 'me');
      order = [];
      sent = [];
      held = [];
      payload = const DirectPayload.fanOut([
        {'user_id': 'u2', 'device': 1, 'content': 'a'},
        {'user_id': 'u2', 'device': 2, 'content': 'b'},
      ]);
    });

    test('is sent again once the devices are learned', () async {
      expect(await make().resendRefused('m1', 'u2'), isTrue);
      expect(order, ['refresh u2', 'prepare']);
      expect(sent.single['message_id'], 'm1');
      expect(sent.single['copies'], hasLength(2));
    });

    test('is held, not dropped, when it keeps being refused', () async {
      final resender = make();
      for (var i = 0; i <= DirectResender.maxAttempts; i++) {
        await resender.resendRefused('m1', 'u2');
      }
      expect(sent, hasLength(DirectResender.maxAttempts));
      expect(held, ['m1']);
    });

    test('is held when it cannot be encrypted', () async {
      payload = null;
      expect(await make().resendRefused('m1', 'u2'), isFalse);
      expect(held, ['m1']);
      expect(await make().retry('m1'), isFalse);
    });

    test('a message not kept here still refreshes the list', () async {
      stored = null;
      await make().resendRefused('key', 'u2');
      expect(order, ['refresh u2']);
    });

    test('is not reported as a group that needs an update', () async {
      final direct = <(String, String)>[];
      final failed = <String>[];
      var dropped = false;
      final handler = ChatEventHandler(
        inboxController: InboxController(),
        activeChatController: TestChat(),
        currentUserIdProvider: () => 'me',
        acknowledge: (_) {},
        onUpdateRequired: (_, _) => dropped = true,
        onDirectRefused: (id, to) async => direct.add((id, to)),
        onSendFailed: (id) async => failed.add(id),
      );
      await handler.handleIncomingEvent({
        'type': 'error',
        'error_code': 'update_required',
        'message_id': 'm1',
        'receiver_id': 'u2',
      });
      await handler.handleIncomingEvent({
        'type': 'error',
        'error_code': 'send_failed',
        'message_id': 'm2',
        'receiver_id': 'u2',
      });
      expect(direct, [('m1', 'u2')]);
      expect(failed, ['m2']);
      expect(dropped, isFalse);
    });

    test('a held message shows as not sent and is queued', () async {
      store('u2', _message('m1', 'hello', sender: 'me'));
      final chat = ActiveChatController()
        ..currentChatUserId = 'u2'
        ..activeChat = [_message('m1', 'hello', sender: 'me')];
      await chat.holdUnsent('m1');
      expect(chat.activeChat.single.isPending, isTrue);
      expect(db.rows('messages').single['sync_status'], 'pending');
      expect(
        db.rows('action_queue').single['action_type'],
        ChatSyncService.resendAction,
      );
    });
  });

  group('a group we were removed from', () {
    test('forgets its members when they are refused', () async {
      server
        ..status = 403
        ..body = {'success': false, 'error': 'Not a member'};
      final controller = GroupDetailsController()
        ..debugSetInfo(Group.fromJson({'id': 'g', 'admins_only': true}));
      await controller.refreshInfo('g');
      expect(controller.adminsOnlyIn('g'), isFalse);
    });

    test('a refused post shows as not sent and stops being tried', () async {
      store('g', _message('m1', 'hello', sender: 'me'));
      final chat = ActiveChatController();
      final handler = ChatEventHandler(
        inboxController: InboxController(),
        activeChatController: chat,
        currentUserIdProvider: () => 'me',
        acknowledge: (_) {},
        onSendFailed: (_) async => fail('not a direct message'),
      );
      Future<void> refuse() async {
        await handler.handleIncomingEvent({
          'type': 'error',
          'error_code': 'send_failed',
          'message_id': 'm1',
          'group_id': 'g',
        });
        await Future<void>.delayed(Duration.zero);
      }

      await refuse();
      expect(db.rows('messages').single['sync_status'], 'pending');
      expect(
        db.rows('action_queue').single['action_type'],
        ChatSyncService.resendGroupAction,
      );
      for (var i = 0; i < 3; i++) {
        await refuse();
      }
      expect(db.rows('action_queue'), isEmpty);
      expect(db.rows('messages'), hasLength(1));
    });
  });

  test('history decrypted as the chat is left is still kept', () async {
    server.body = {
      'success': true,
      'data': [
        {
          'id': 'm1',
          'sender_id': 'u2',
          'receiver_id': 'me',
          'content': directMessage('hello'),
          'created_at': '2026-05-01T10:00:00Z',
          'delivered_at': '2026-05-01T10:00:01Z',
        },
      ],
    };
    final chat = ActiveChatController()..currentUserIdProvider = (() => 'me');
    // The cache is read on opening, for the timer, and then before decrypting:
    // leave the chat at that last one.
    var reads = 0;
    db.onQuery = (table, where) {
      if (table == 'messages' && ++reads == 3) chat.currentChatUserId = 'other';
    };
    await chat.openChat('u2');
    expect(chat.currentChatUserId, 'other');
    expect(db.rows('messages').single['content'], 'hello');
  });

  group('the disappearing timer', () {
    ActiveChatController chat() =>
        ActiveChatController()..currentUserIdProvider = (() => 'me');

    test('counts for a chat that is not open', () async {
      store('u2', _message('t', _timer(DisappearAfter.day)));
      expect(await chat().timerFor('u2', isGroup: false), DisappearAfter.day);
    });

    test('counts when it is older than the loaded messages', () async {
      store('u2', _message('t', _timer(DisappearAfter.week)));
      final open = chat()..currentChatUserId = 'u2';
      open.activeChat = [_message('later', 'hi', minute: 5)];
      expect(await open.timerFor('u2', isGroup: false), DisappearAfter.week);
    });

    test('asks who the admins are in a group', () async {
      store('g', _message('t', _timer(DisappearAfter.hour), sender: 'boss'));
      final c = chat()
        ..postingRule = AdminsOnlyRule(
          load: (_) async => (adminsOnly: false, admins: {'boss'}),
        );
      expect(await c.timerFor('g', isGroup: true), DisappearAfter.hour);

      c.postingRule = AdminsOnlyRule(load: (_) => throw StateError('offline'));
      expect(await c.timerFor('g', isGroup: true), isNull);
    });
  });

  group('an admins-only group', () {
    final rule = AdminsOnlyRule(
      load: (_) async => (adminsOnly: true, admins: {'boss'}),
    );
    final reaction = MessagePayload.encode('reaction', {
      'target': 'x',
      'emoji': '👍',
    }, text: 'r');

    test('drops a silent message of a member that is not an action', () async {
      expect(await rule.allows('g', _message('1', 'x', silent: true)), isFalse);
      expect(
        await rule.allows('g', _message('2', reaction, silent: true)),
        isTrue,
      );
      expect(
        await rule.allows(
          'g',
          _message('3', 'x', sender: 'boss', silent: true),
        ),
        isTrue,
      );
      expect(await rule.allows('g', _message('4', 'x')), isTrue);
    });

    test('leaves it out of history', () async {
      server.body = {
        'success': true,
        'data': [
          {
            'id': 'junk',
            'sender_id': 'u2',
            'group_id': 'g',
            'silent': true,
            'content': MessageEnvelope.plain('sneaky'),
            'created_at': '2026-05-01T10:00:00Z',
          },
        ],
      };
      final chat = ActiveChatController()
        ..currentUserIdProvider = (() => 'me')
        ..postingRule = rule;
      await chat.openChat('g', isGroup: true);
      expect(chat.activeChat, isEmpty);
      expect(db.rows('messages'), isEmpty);
    });
  });

  test('a group page cached in the background keeps expiry and deletion', () {
    final rows = InboxController.groupRowsToCache('g', [
      {
        'id': 'a',
        'sender_id': 'u2',
        'content': MessageEnvelope.plain('soon gone'),
        'created_at': '2026-05-01T10:00:00Z',
        'expires_at': '2026-05-02T10:00:00Z',
      },
      {
        'id': 'b',
        'sender_id': 'u2',
        'content': '',
        'created_at': '2026-05-01T10:00:00Z',
        'deleted_at': '2026-05-01T11:00:00Z',
      },
      {
        'id': 'old',
        'sender_id': 'u2',
        'content': MessageEnvelope.plain('gone'),
        'created_at': '2026-04-01T10:00:00Z',
        'expires_at': '2026-04-02T10:00:00Z',
      },
    ], DateTime.utc(2026, 5, 1, 12));
    expect([for (final r in rows) r['id']], ['a', 'b']);
    expect(rows.first['expires_at'], isNotNull);
    expect(rows.first['content'], 'soon gone');
    expect(rows.last['deleted_at'], isNotNull);
  });

  test('the same message read twice at once is decrypted once', () async {
    final theirs = GroupCrypto(InMemorySenderKeyStore());
    final mine = GroupCrypto(InMemorySenderKeyStore());
    await mine.accept('g', 'u2', await theirs.distribution('g', 'u2'));
    final content = await theirs.encrypt('g', 'u2', 'hello');
    final signal = SignalService()..useGroupCrypto(mine);
    signal.forgetDecoded();

    final both = await Future.wait([
      signal.decodeIncoming('u2', content, groupId: 'g'),
      signal.decodeIncoming('u2', content, groupId: 'g'),
    ]);
    expect(both.every((t) => !MessageEnvelope.isUnreadable(t)), isTrue);
    expect(both.first, both.last);
  });

  test(
    'an edit shows in the list though a reaction and a note are newer',
    () async {
      store('u2', _message('m1', 'old'));
      store(
        'u2',
        _message(
          'r1',
          MessagePayload.encode('reaction', {
            'target': 'm1',
            'emoji': '👍',
          }, text: 'r'),
          minute: 1,
        ),
      );
      store('u2', _message('${localNoticePrefix}1', 'note', minute: 2));
      final inbox = InboxController()
        ..inbox = [
          InboxItem(
            id: 'u2',
            title: 'U2',
            lastMessage: 'old',
            timestamp: DateTime(2026),
            isGroup: false,
          ),
        ];
      await inbox.updatePreviewForEdit('u2', 'm1', 'new');
      expect(inbox.inbox.single.lastMessage, 'new');
    },
  );

  test('a message deleted for everyone leaves no starred entry', () async {
    final stars = _Stars()
      ..messages = [
        _message('a', 'kept'),
        _message('b', '', deletedAt: DateTime(2026)),
      ];
    final entries = await StarredMessages(store: stars).entries();
    expect([for (final e in entries) e.message.id], ['a']);
  });

  test('signing out forgets mentions and the open chat', () {
    final inbox = InboxController()
      ..inbox = [
        InboxItem(
          id: 'g',
          title: 'G',
          lastMessage: '',
          timestamp: DateTime(2026),
          isGroup: true,
        ),
      ];
    inbox.updateLocalInboxState(
      'g',
      'hi',
      DateTime(2026),
      true,
      mentionsMe: true,
    );
    inbox.clearInbox();
    expect(inbox.isMentioned('g'), isFalse);

    final chat = ActiveChatController()
      ..currentChatUserId = 'g'
      ..activeChat = [_message('a', 'x')];
    chat.reset();
    expect(chat.currentChatUserId, isNull);
    expect(chat.activeChat, isEmpty);
  });

  test('accepting a request that is already accepted is done', () async {
    DioException refused(Object data) {
      final options = RequestOptions(path: '/messages/requests/u2/accept');
      return DioException(
        requestOptions: options,
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: options,
          statusCode: 404,
          data: data,
        ),
      );
    }

    final inbox = InboxController()
      ..requestAccepter = (_) async =>
          throw refused({'error': 'No message request from this user'});
    expect(await inbox.acceptRequest('u2'), isNull);

    inbox.requestAccepter = (_) async =>
        throw refused({'error': 'Route not found'});
    expect(await inbox.acceptRequest('u2'), isNotNull);
  });
}
