import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/chat/inbox_controller.dart';
import 'package:mobile/core/constants.dart';
import 'package:mobile/core/message_payload.dart';
import 'package:mobile/models/inbox_item.dart';
import 'package:mobile/models/message.dart';
import 'package:mobile/services/chat/chat_event_handler.dart';
import 'package:mobile/services/chat/direct_resender.dart';
import 'package:mobile/services/signal_service.dart';
import 'package:mobile/services/ws_service.dart';

import 'chat_harness.dart';

import 'support/direct_message.dart';

List<Map<String, Object>> copiesFor(
  Map<String, List<int>> devices,
  String tag,
) => [
  for (final e in devices.entries)
    for (final d in e.value)
      {'user_id': e.key, 'device': d, 'content': '$tag-${e.key}-$d'},
];

void main() {
  readDirectMessages();

  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  group('a chat frame', () {
    test('carries one ciphertext, or a copy for each device', () {
      final one = WebSocketService.chatFrame(
        messageId: 'm',
        receiverId: 'u2',
        content: 'ct',
      );
      expect(one['content'], 'ct');
      expect(one['copies'], isNull);

      final copies = copiesFor({
        'u2': [1, 2],
      }, 'x');
      final many = WebSocketService.chatFrame(
        messageId: 'm',
        receiverId: 'u2',
        copies: copies,
      );
      expect(many['copies'], copies);
      expect(many['content'], isNull);
    });

    test('never has both, or neither', () {
      expect(
        () => WebSocketService.chatFrame(
          messageId: 'm',
          receiverId: 'u2',
          content: 'ct',
          copies: copiesFor({
            'u2': [1],
          }, 'x'),
        ),
        throwsAssertionError,
      );
      expect(
        () => WebSocketService.chatFrame(messageId: 'm', receiverId: 'u2'),
        throwsAssertionError,
      );
    });

    test(
      'with copies may be as big as the server takes, and others may not',
      () {
        expect(
          WebSocketService.frameLimit('chat', withCopies: true),
          ServerLimits.maxCallFrameBytes,
        );
        expect(
          WebSocketService.frameLimit('chat'),
          ServerLimits.maxWsFrameBytes,
        );
        // The size is only for a chat message with copies.
        expect(
          WebSocketService.frameLimit('typing', withCopies: true),
          ServerLimits.maxWsFrameBytes,
        );
        expect(ServerLimits.maxCallFrameBytes, 64 * 1024);
      },
    );

    test('with nine copies of a full message fits the limit', () {
      // The longest message encrypts to about 3.6 KB; the most devices is 5 of
      // theirs and 4 of ours.
      final copies = [
        for (var i = 0; i < 9; i++)
          {'user_id': 'u2', 'device': i + 1, 'content': 'c' * 3700},
      ];
      final frame = WebSocketService.chatFrame(
        messageId: '00000000-0000-0000-0000-000000000000',
        receiverId: '00000000-0000-0000-0000-000000000001',
        copies: copies,
      );
      expect(
        WebSocketService.frameSize(frame),
        lessThan(WebSocketService.frameLimit('chat', withCopies: true)),
      );
    });
  });

  group('sending a message again after the devices changed', () {
    final stored = Message(
      id: 'm1',
      senderId: 'me',
      receiverId: 'u2',
      content: 'the plain text',
      createdAt: DateTime(2026),
      isRead: false,
      replyToMessageId: 'q1',
    );
    late Map<String, dynamic>? sentFrame;
    late List<(String, Map<String, dynamic>)> requeued;
    late List<(Map<String, List<int>>, String)> synced;
    late List<(String, String, String)> prepared;
    late DateTime clock;
    var canSend = true;
    DirectPayload? Function() payload = () => null;
    Message? Function(String) load = (_) => null;

    DirectResender make() => DirectResender(
      myId: () => 'me',
      loadMessage: (id) async => load(id),
      syncDevices: (devices, me) async => synced.add((devices, me)),
      prepare: (me, to, text) async {
        prepared.add((me, to, text));
        return payload();
      },
      emit: (frame) {
        if (!canSend) return false;
        sentFrame = frame;
        return true;
      },
      requeue: (id, p) async => requeued.add((id, p)),
      now: () => clock,
    );

    setUp(() {
      sentFrame = null;
      requeued = [];
      synced = [];
      prepared = [];
      clock = DateTime(2026, 5, 1, 10);
      canSend = true;
      load = (id) => id == 'm1' ? stored : null;
      payload = () => DirectPayload.fanOut(
        copiesFor({
          'u2': [1, 2],
          'me': [2],
        }, 'new'),
      );
    });

    const lists = {
      'u2': [1, 2],
      'me': [1, 2],
    };

    test(
      'encrypts the kept text for the devices there are now and sends it',
      () async {
        expect(await make().resend('m1', lists), isTrue);

        expect(synced, [(lists, 'me')]);
        expect(prepared, [('me', 'u2', 'the plain text')]);
        expect(sentFrame!['message_id'], 'm1', reason: 'the same message');
        expect(sentFrame!['receiver_id'], 'u2');
        expect(sentFrame!['reply_to_message_id'], 'q1');
        expect(sentFrame!['copies'], hasLength(3));
        expect(sentFrame!['content'], isNull);
        expect(requeued, isEmpty);
      },
    );

    test('learns the devices before it encrypts', () async {
      final order = <String>[];
      final resender = DirectResender(
        myId: () => 'me',
        loadMessage: (id) async => stored,
        syncDevices: (_, _) async => order.add('sync'),
        prepare: (_, _, _) async {
          order.add('prepare');
          return payload();
        },
        emit: (_) => true,
        requeue: (_, _) async {},
      );
      await resender.resend('m1', lists);
      expect(order, ['sync', 'prepare']);
    });

    test('sends a single ciphertext when there is one device left', () async {
      payload = () => const DirectPayload.single('only-one');
      await make().resend('m1', const {
        'u2': [1],
        'me': [1],
      });
      expect(sentFrame!['content'], 'only-one');
      expect(sentFrame!['copies'], isNull);
    });

    test(
      'keeps an action silent and a disappearing message disappearing',
      () async {
        final reaction = Message(
          id: 'm2',
          senderId: 'me',
          receiverId: 'u2',
          content: MessagePayload.encode('reaction', {
            'target': 'q1',
            'emoji': '👍',
          }, text: 'x'),
          createdAt: DateTime(2026),
          isRead: false,
          expiresAt: clock.add(const Duration(hours: 1)),
        );
        load = (_) => reaction;
        await make().resend('m2', lists);
        expect(reaction.isAction, isTrue, reason: 'a real action payload');
        expect(sentFrame!['silent'], true);
        expect(sentFrame!['expires_in'], 3600);
      },
    );

    test('leaves a message that is gone, deleted or has run out', () async {
      load = (_) => null;
      expect(await make().resend('gone', lists), isFalse);

      load = (_) => Message(
        id: 'd',
        senderId: 'me',
        receiverId: 'u2',
        content: '',
        createdAt: DateTime(2026),
        isRead: false,
        deletedAt: DateTime(2026),
      );
      expect(await make().resend('d', lists), isFalse);

      load = (_) => Message(
        id: 'e',
        senderId: 'me',
        receiverId: 'u2',
        content: 'late',
        createdAt: DateTime(2026),
        isRead: false,
        expiresAt: clock.subtract(const Duration(seconds: 1)),
      );
      expect(await make().resend('e', lists), isFalse);
      expect(sentFrame, isNull);
      expect(prepared, isEmpty);
    });

    test('leaves a message it cannot encrypt', () async {
      payload = () => null;
      expect(await make().resend('m1', lists), isFalse);
      expect(sentFrame, isNull);
    });

    test('saves what it could not send for when the socket is back', () async {
      canSend = false;
      expect(await make().resend('m1', lists), isTrue);
      expect(requeued, hasLength(1));
      final (id, saved) = requeued.single;
      expect(id, 'm1');
      expect(saved['copies'], hasLength(3));
      expect(saved['receiverId'], 'u2');
      expect(saved['replyToMessageId'], 'q1');
      expect(saved['content'], isNull);
    });

    test('gives up on a message that keeps being refused', () async {
      final resender = make();
      for (var i = 0; i < DirectResender.maxAttempts; i++) {
        expect(await resender.resend('m1', lists), isTrue, reason: 'try $i');
      }
      expect(await resender.resend('m1', lists), isFalse);
      // Another message is not held back by it.
      load = (_) => stored;
      expect(await resender.resend('m9', lists), isTrue);
    });

    test(
      'tries again after a while, as the devices can change again',
      () async {
        final resender = make();
        for (var i = 0; i < DirectResender.maxAttempts; i++) {
          await resender.resend('m1', lists);
        }
        expect(await resender.resend('m1', lists), isFalse);
        clock = clock.add(DirectResender.forgetAfter);
        expect(await resender.resend('m1', lists), isTrue);
      },
    );
  });

  group('events', () {
    Map<String, dynamic> chatFrame({
      required String sender,
      required String receiver,
      bool sync = false,
    }) => {
      'type': 'chat',
      'message_id': 'm1',
      'sender_id': sender,
      'receiver_id': receiver,
      'timestamp': DateTime(2026).toIso8601String(),
      'content': directMessage('hello'),
      if (sync) 'sync': true,
    };

    late List<List<String>> acks;
    late InboxController inbox;
    late TestChat chat;
    late ChatEventHandler handler;
    late List<(String, Map<String, List<int>>)> changed;

    setUp(() {
      acks = [];
      changed = [];
      inbox = InboxController()
        ..inbox = [
          InboxItem(
            id: 'u2',
            title: 'U2',
            lastMessage: 'before',
            timestamp: DateTime(2025),
            isGroup: false,
          ),
        ];
      chat = TestChat()
        ..currentUserIdProvider = (() => 'me')
        ..currentChatUserId = 'u2';
      handler = ChatEventHandler(
        inboxController: inbox,
        activeChatController: chat,
        currentUserIdProvider: () => 'me',
        acknowledge: acks.add,
        onDevicesChanged: (id, devices) async => changed.add((id, devices)),
      );
    });

    test(
      'a message we sent from another device appears as ours, in that chat',
      () async {
        await handler.handleIncomingEvent(
          chatFrame(sender: 'me', receiver: 'u2', sync: true),
        );

        final m = chat.activeChat.single;
        expect(m.senderId, 'me');
        expect(m.content, 'hello');
        expect(m.isRead, isFalse, reason: 'its tick is the other person\'s');
      },
    );

    test('is not acknowledged, as it did not arrive from anyone', () async {
      await handler.handleIncomingEvent(
        chatFrame(sender: 'me', receiver: 'u2', sync: true),
      );
      expect(acks, isEmpty);
    });

    test(
      'does not make the chat unread, or ours the last message read',
      () async {
        chat.currentChatUserId = null; // the chat is not open
        await handler.handleIncomingEvent(
          chatFrame(sender: 'me', receiver: 'u2', sync: true),
        );
        final item = inbox.inbox.single;
        expect(item.unreadCount, 0);
        expect(item.lastMessage, 'hello');
        expect(item.lastMessageSender, 'me');
        expect(item.lastMessageIsRead, isFalse);
      },
    );

    test(
      'is not shown as read in the chat list when that chat is open',
      () async {
        await handler.handleIncomingEvent(
          chatFrame(sender: 'me', receiver: 'u2', sync: true),
        );
        final item = inbox.inbox.single;
        expect(item.lastMessageIsRead, isFalse);
        expect(item.unreadCount, 0);
      },
    );

    test('a message from someone else still does all of that', () async {
      chat.currentChatUserId = null;
      await handler.handleIncomingEvent(
        chatFrame(sender: 'u2', receiver: 'me'),
      );
      expect(acks, [
        ['m1'],
      ]);
      expect(inbox.inbox.single.unreadCount, 1);
    });

    test(
      'a frame that says sync but is not from us is an ordinary message',
      () async {
        chat.currentChatUserId = null;
        await handler.handleIncomingEvent(
          chatFrame(sender: 'u2', receiver: 'me', sync: true),
        );
        expect(acks, [
          ['m1'],
        ]);
        expect(inbox.inbox.single.unreadCount, 1);
      },
    );

    test('devices_changed hands the message and the lists over', () async {
      await handler.handleIncomingEvent({
        'type': 'error',
        'error_code': 'devices_changed',
        'message_id': 'm1',
        'receiver_id': 'u2',
        'devices': {
          'u2': [1, 2],
          'me': [1, 3],
        },
      });
      await Future<void>.delayed(Duration.zero);

      expect(changed, hasLength(1));
      expect(changed.single.$1, 'm1');
      expect(changed.single.$2, {
        'u2': [1, 2],
        'me': [1, 3],
      });
    });

    test('devices_changed with nothing usable is ignored', () async {
      for (final frame in <Map<String, dynamic>>[
        {'type': 'error', 'error_code': 'devices_changed'},
        {'type': 'error', 'error_code': 'devices_changed', 'message_id': 'm1'},
        {
          'type': 'error',
          'error_code': 'devices_changed',
          'message_id': 'm1',
          'devices': 'nope',
        },
        {
          'type': 'error',
          'error_code': 'devices_changed',
          'devices': {
            'u2': [1],
          },
        },
      ]) {
        await handler.handleIncomingEvent(frame);
      }
      await Future<void>.delayed(Duration.zero);
      expect(changed, isEmpty);
    });

    test('a failure in sending again is not fatal', () async {
      final failing = ChatEventHandler(
        inboxController: inbox,
        activeChatController: chat,
        currentUserIdProvider: () => 'me',
        onDevicesChanged: (_, _) async => throw StateError('no'),
      );
      await failing.handleIncomingEvent({
        'type': 'error',
        'error_code': 'devices_changed',
        'message_id': 'm1',
        'devices': {
          'u2': [1],
        },
      });
      await Future<void>.delayed(Duration.zero);
    });

    test('an older refusal still works', () async {
      String? refused;
      final h = ChatEventHandler(
        inboxController: inbox,
        activeChatController: chat,
        currentUserIdProvider: () => 'me',
        onUpdateRequired: (id, reason) => refused = id,
      );
      await h.handleIncomingEvent({
        'type': 'error',
        'error_code': 'update_required',
        'message_id': 'm7',
      });
      expect(refused, 'm7');
    });
  });
}
